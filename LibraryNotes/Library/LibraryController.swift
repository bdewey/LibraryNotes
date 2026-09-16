// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Combine
import Foundation
import LibraryNotesCore
import UIKit

@MainActor
protocol LibraryDocument: AnyObject, Sendable {
  var database: NoteDatabase { get }
  var fileURL: URL { get }

  func close() async -> Bool
}

extension NoteDatabaseDocumentWrapper: LibraryDocument {}

struct LibrarySession {
  let database: NoteDatabase
  let fileURL: URL
  let location: LibraryStorageLocation
  let generation: UUID
  let recoveryCandidates: [LibraryCandidate]
}

struct LibrarySetupContext {
  enum CloudAvailability {
    case available
    case unavailable(String)
  }

  let cloudAvailability: CloudAvailability
  let suggestedLocation: LibraryStorageLocation
  let candidates: [LibraryCandidate]
}

struct LibraryOpenFailure {
  let selection: LibrarySelection?
  let error: any Error
  let candidates: [LibraryCandidate]
}

enum LibraryOpenState {
  case idle
  case discoveringCloud
  case downloadingCloud
  case opening(LibrarySelection)
  case initializing(LibraryStorageLocation)
  case setupRequired(LibrarySetupContext)
  case ready(LibrarySession)
  case recoveryRequired(LibraryOpenFailure)
}

enum LibraryControllerError: Error, LocalizedError {
  case setupRequired
  case supersededOpen
  case selectedLibraryMissing
  case starterLibraryMissing
  case setupNotAvailable

  var errorDescription: String? {
    switch self {
    case .setupRequired:
      "Library setup has not been completed."
    case .supersededOpen:
      "The library open request was replaced by a newer request."
    case .selectedLibraryMissing:
      "The selected library is missing. Dogeared will not create a replacement without your permission."
    case .starterLibraryMissing:
      "The bundled starter library could not be found."
    case .setupNotAvailable:
      "Library setup is not currently available."
    }
  }
}

/// Manages discovery, setup, and the single library used by the application.
@MainActor
final class LibraryController {
  typealias DocumentOpener = @MainActor (URL, String) async throws -> any LibraryDocument

  @Published private(set) var state: LibraryOpenState = .idle

  private struct LaunchAttempt {
    let id: UUID
    let task: Task<LibrarySession, any Error>
  }

  private struct InitializationAttempt {
    let id: UUID
    let task: Task<LibrarySession, any Error>
  }

  private struct ActiveLibrary {
    let document: any LibraryDocument
    let session: LibrarySession
  }

  private let selectionStore: any LibrarySelectionStoring
  private let locationResolver: LibraryLocationResolver
  private let discoveryService: LibraryDiscoveryService
  private let setupCoordinator: any LibrarySetupCoordinating
  private let candidateHistoryStore: any LibraryCandidateHistoryStoring
  private let authorDescription: String
  private let documentOpener: DocumentOpener
  private let starterLibraryURL: () -> URL?

  private var launchAttempt: LaunchAttempt?
  private var initializationAttempt: InitializationAttempt?
  private var activeLibrary: ActiveLibrary?
  private var registeredCandidateURLs: [URL] = []

  init(
    selectionStore: any LibrarySelectionStoring,
    locationResolver: LibraryLocationResolver,
    discoveryService: LibraryDiscoveryService,
    setupCoordinator: any LibrarySetupCoordinating,
    candidateHistoryStore: any LibraryCandidateHistoryStoring,
    authorDescription: String,
    starterLibraryURL: @escaping () -> URL?,
    documentOpener: @escaping DocumentOpener
  ) {
    self.selectionStore = selectionStore
    self.locationResolver = locationResolver
    self.discoveryService = discoveryService
    self.setupCoordinator = setupCoordinator
    self.candidateHistoryStore = candidateHistoryStore
    self.authorDescription = authorDescription
    self.starterLibraryURL = starterLibraryURL
    self.documentOpener = documentOpener
  }

  convenience init(
    selectionStore: any LibrarySelectionStoring,
    locationResolver: LibraryLocationResolver,
    authorDescription: String,
    documentOpener: @escaping DocumentOpener
  ) {
    self.init(
      selectionStore: selectionStore,
      locationResolver: locationResolver,
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in true },
        discoverCloud: { canonicalURL, _, _ in
          LibraryCloudDiscovery(canonicalURL: canonicalURL, duplicateURLs: [])
        },
        currentICloudIdentityTokenData: { nil },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: UnavailableLibrarySetupCoordinator(),
      candidateHistoryStore: InMemoryLibraryCandidateHistoryStore(),
      authorDescription: authorDescription,
      starterLibraryURL: { nil },
      documentOpener: documentOpener
    )
  }

  convenience init(
    selectionStore: any LibrarySelectionStoring = UserDefaultsLibrarySelectionStore(),
    locationResolver: LibraryLocationResolver = .live,
    discoveryService: LibraryDiscoveryService = .live,
    candidateHistoryStore: any LibraryCandidateHistoryStoring = UserDefaultsLibraryCandidateHistoryStore(),
    authorDescription: String
  ) {
    let documentOpener: DocumentOpener = { url, authorDescription in
      try await NoteDatabaseDocumentWrapper(fileURL: url, authorDescription: authorDescription)
    }
    self.init(
      selectionStore: selectionStore,
      locationResolver: locationResolver,
      discoveryService: discoveryService,
      setupCoordinator: LibrarySetupCoordinator(
        authorDescription: authorDescription,
        documentOpener: documentOpener
      ),
      candidateHistoryStore: candidateHistoryStore,
      authorDescription: authorDescription,
      starterLibraryURL: { Bundle.main.url(forResource: "library", withExtension: "libnotes") },
      documentOpener: documentOpener
    )
  }

  var currentSession: LibrarySession? { activeLibrary?.session }

  func selectedLibrary() throws -> LibrarySelection? { try selectionStore.load() }

  func recordSelection(_ selection: LibrarySelection) throws { try selectionStore.save(selection) }

  func clearSelection() { selectionStore.clear() }

  func registerLegacyCandidate(_ url: URL) {
    guard !registeredCandidateURLs.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }) else {
      return
    }
    registeredCandidateURLs.append(url)
    if let activeLibrary,
       let candidate = discoveryCandidates([url], excluding: activeLibrary.session.fileURL).first
    {
      let session = LibrarySession(
        database: activeLibrary.session.database,
        fileURL: activeLibrary.session.fileURL,
        location: activeLibrary.session.location,
        generation: activeLibrary.session.generation,
        recoveryCandidates: activeLibrary.session.recoveryCandidates + [candidate]
      )
      self.activeLibrary = ActiveLibrary(document: activeLibrary.document, session: session)
      state = .ready(session)
      return
    }
    if case .setupRequired(let context) = state {
      state = .setupRequired(LibrarySetupContext(
        cloudAvailability: context.cloudAvailability,
        suggestedLocation: context.suggestedLocation,
        candidates: setupCandidates(additional: [])
      ))
      return
    }
    if case .recoveryRequired(let failure) = state {
      state = .recoveryRequired(LibraryOpenFailure(
        selection: failure.selection,
        error: failure.error,
        candidates: setupCandidates(additional: [])
      ))
    }
  }

  func openSelectedLibrary() async throws -> LibrarySession {
    if let activeLibrary { return activeLibrary.session }
    if let launchAttempt { return try await launchAttempt.task.value }

    let id = UUID()
    let task = Task { @MainActor [weak self] in
      guard let self else { throw LibraryControllerError.supersededOpen }
      return try await performLaunch(attemptID: id)
    }
    launchAttempt = LaunchAttempt(id: id, task: task)
    do {
      let session = try await task.value
      if launchAttempt?.id == id { launchAttempt = nil }
      return session
    } catch {
      if launchAttempt?.id == id { launchAttempt = nil }
      throw error
    }
  }

  func retryOpen() async throws -> LibrarySession { try await openSelectedLibrary() }

  func createNewLibrary(at location: LibraryStorageLocation) async throws -> LibrarySession {
    guard let sourceURL = starterLibraryURL() else { throw LibraryControllerError.starterLibraryMissing }
    return try await initializeLibrary(from: [sourceURL], at: location)
  }

  func initializeLibrary(from sourceURLs: [URL], at location: LibraryStorageLocation) async throws -> LibrarySession {
    if let initializationAttempt { return try await initializationAttempt.task.value }
    let id = UUID()
    let task = Task { @MainActor [weak self] in
      guard let self else { throw LibraryControllerError.supersededOpen }
      return try await performInitialization(from: sourceURLs, at: location)
    }
    initializationAttempt = InitializationAttempt(id: id, task: task)
    do {
      let session = try await task.value
      if initializationAttempt?.id == id { initializationAttempt = nil }
      return session
    } catch {
      if initializationAttempt?.id == id { initializationAttempt = nil }
      throw error
    }
  }

  private func performInitialization(
    from sourceURLs: [URL],
    at location: LibraryStorageLocation
  ) async throws -> LibrarySession {
    guard let firstSourceURL = sourceURLs.first else { throw LibraryControllerError.setupNotAvailable }
    guard activeLibrary == nil, launchAttempt == nil else { throw LibrarySetupError.operationAlreadyInProgress }
    state = .initializing(location)
    do {
      let destinationURL = try locationResolver.url(for: location)
      let operation: LibrarySetupOperation
      if let pendingOperation = try setupCoordinator.pendingOperation() {
        try validateIdentity(
          expectedTokenData: pendingOperation.iCloudIdentityTokenData,
          for: pendingOperation.location
        )
        do {
          operation = try await setupCoordinator.resume(pendingOperation)
        } catch LibrarySetupError.missingStagedSource {
          // Choosing a new recovery source explicitly replaces an unusable interrupted operation.
          setupCoordinator.complete(pendingOperation)
          let identityTokenData = try identityTokenData(for: location)
          operation = try await setupCoordinator.initialize(
            from: firstSourceURL,
            at: destinationURL,
            location: location,
            iCloudIdentityTokenData: identityTokenData
          )
        }
      } else {
        let identityTokenData = try identityTokenData(for: location)
        operation = try await setupCoordinator.initialize(
          from: firstSourceURL,
          at: destinationURL,
          location: location,
          iCloudIdentityTokenData: identityTokenData
        )
      }
      let selection = LibrarySelection(
        location: operation.location,
        isSetupComplete: true,
        iCloudIdentityTokenData: operation.iCloudIdentityTokenData
      )
      let session = try await openAndActivate(
        url: operation.destinationURL,
        selection: selection,
        recoveryCandidates: discoveryCandidates(
          registeredCandidateURLs,
          excluding: operation.destinationURL
        )
      )
      do {
        try selectionStore.save(selection)
      } catch {
        _ = await tearDown()
        throw error
      }
      setupCoordinator.complete(operation)

      if sourceURLs.count > 1 {
        let coordinator = NativeLibraryTransferCoordinator(database: session.database)
        for sourceURL in sourceURLs.dropFirst() {
          let preparation = try coordinator.prepareImport(from: sourceURL)
          _ = try await coordinator.commit(preparation)
        }
      }
      return session
    } catch {
      if let activeLibrary {
        state = .ready(activeLibrary.session)
        throw error
      }
      state = .recoveryRequired(LibraryOpenFailure(
        selection: try? selectionStore.load(),
        error: error,
        candidates: setupCandidates(additional: sourceURLs)
      ))
      throw error
    }
  }

  func importRecoveryCandidate(_ candidate: LibraryCandidate) async throws -> NativeLibraryImportResult {
    guard let activeLibrary else { throw LibraryControllerError.setupNotAvailable }
    let database = activeLibrary.session.database
    let coordinator = NativeLibraryTransferCoordinator(
      database: database,
      commitPendingEdits: {
        try UIApplication.shared.commitPendingLibraryEdits(for: database)
      }
    )
    let preparation = try coordinator.prepareImport(from: candidate.url)
    let result = try await coordinator.commit(preparation)
    candidateHistoryStore.markHandled(candidate.id)
    let session = LibrarySession(
      database: database,
      fileURL: activeLibrary.session.fileURL,
      location: activeLibrary.session.location,
      generation: activeLibrary.session.generation,
      recoveryCandidates: activeLibrary.session.recoveryCandidates.filter { $0.id != candidate.id }
    )
    self.activeLibrary = ActiveLibrary(document: activeLibrary.document, session: session)
    state = .ready(session)
    return result
  }

  func commitPendingEditsAndSave() async throws {
    guard let activeLibrary else { throw LibraryControllerError.setupNotAvailable }
    try UIApplication.shared.commitPendingLibraryEdits(for: activeLibrary.session.database)
    try await activeLibrary.session.database.flush()
  }

  @discardableResult
  func tearDown() async -> Bool {
    launchAttempt?.task.cancel()
    launchAttempt = nil
    initializationAttempt?.task.cancel()
    initializationAttempt = nil
    let document = activeLibrary?.document
    activeLibrary = nil
    state = .idle
    return await document?.close() ?? true
  }

  func isCurrent(generation: UUID) -> Bool {
    activeLibrary?.session.generation == generation
  }

  private func performLaunch(attemptID: UUID) async throws -> LibrarySession {
    let selection: LibrarySelection?
    do {
      selection = try selectionStore.load()
    } catch {
      return try failLaunch(selection: nil, error: error)
    }

    if let selection, selection.isSetupComplete {
      return try await openExistingSelection(selection, attemptID: attemptID)
    }
    if let pendingOperation = try setupCoordinator.pendingOperation() {
      state = .initializing(pendingOperation.location)
      do {
        try validateIdentity(
          expectedTokenData: pendingOperation.iCloudIdentityTokenData,
          for: pendingOperation.location
        )
        let operation = try await setupCoordinator.resume(pendingOperation)
        let resumedSelection = LibrarySelection(
          location: operation.location,
          isSetupComplete: true,
          iCloudIdentityTokenData: operation.iCloudIdentityTokenData
        )
        let session = try await openAndActivate(
          url: operation.destinationURL,
          selection: resumedSelection,
          recoveryCandidates: discoveryCandidates(
            registeredCandidateURLs,
            excluding: operation.destinationURL
          )
        )
        try selectionStore.save(resumedSelection)
        setupCoordinator.complete(operation)
        return session
      } catch {
        return try failLaunch(selection: selection, error: error)
      }
    }

    let cloudURL: URL
    do {
      cloudURL = try locationResolver.url(for: .iCloud)
    } catch LibraryLocationError.iCloudUnavailable {
      state = .setupRequired(LibrarySetupContext(
        cloudAvailability: .unavailable("iCloud Drive is unavailable. You can create a library on this device."),
        suggestedLocation: .local,
        candidates: setupCandidates(additional: [])
      ))
      throw LibraryControllerError.setupRequired
    } catch {
      return try failLaunch(selection: nil, error: error)
    }

    state = .discoveringCloud
    do {
      let discovery = try await discoveryService.discoverCloud(
        cloudURL,
        { [weak self] in self?.state = .downloadingCloud },
        { [weak self] url in self?.registerLegacyCandidate(url) }
      )
      if let canonicalURL = discovery.canonicalURL {
        let selection = try LibrarySelection(
          location: .iCloud,
          isSetupComplete: true,
          iCloudIdentityTokenData: identityTokenData(for: .iCloud)
        )
        let session = try await openAndActivate(
          url: canonicalURL,
          selection: selection,
          recoveryCandidates: discoveryCandidates(
            discovery.duplicateURLs + registeredCandidateURLs,
            excluding: canonicalURL
          )
        )
        do {
          try selectionStore.save(selection)
        } catch {
          _ = await tearDown()
          throw error
        }
        return session
      }
      state = .setupRequired(LibrarySetupContext(
        cloudAvailability: .available,
        suggestedLocation: .iCloud,
        candidates: setupCandidates(additional: discovery.duplicateURLs)
      ))
      throw LibraryControllerError.setupRequired
    } catch LibraryControllerError.setupRequired {
      throw LibraryControllerError.setupRequired
    } catch {
      return try failLaunch(selection: nil, error: error)
    }
  }

  private func openExistingSelection(
    _ selection: LibrarySelection,
    attemptID: UUID
  ) async throws -> LibrarySession {
    let canonicalURL: URL
    do {
      canonicalURL = try locationResolver.url(for: selection.location)
      try validateIdentity(for: selection)
    } catch {
      return try failLaunch(selection: selection, error: error)
    }

    var recoveryCandidates: [LibraryCandidate] = []
    switch selection.location {
    case .local:
      guard discoveryService.fileExists(canonicalURL) else {
        return try failLaunch(selection: selection, error: LibraryControllerError.selectedLibraryMissing)
      }
      recoveryCandidates = discoveryCandidates(registeredCandidateURLs, excluding: canonicalURL)
    case .iCloud:
      state = .discoveringCloud
      do {
        let discovery = try await discoveryService.discoverCloud(
          canonicalURL,
          { [weak self] in self?.state = .downloadingCloud },
          { [weak self] url in self?.registerLegacyCandidate(url) }
        )
        guard let discoveredURL = discovery.canonicalURL else {
          return try failLaunch(
            selection: selection,
            error: LibraryControllerError.selectedLibraryMissing,
            additionalCandidateURLs: discovery.duplicateURLs
          )
        }
        recoveryCandidates = discoveryCandidates(
          discovery.duplicateURLs + registeredCandidateURLs,
          excluding: discoveredURL
        )
      } catch {
        return try failLaunch(selection: selection, error: error)
      }
    }
    guard launchAttempt?.id == attemptID else { throw LibraryControllerError.supersededOpen }
    do {
      return try await openAndActivate(
        url: canonicalURL,
        selection: selection,
        recoveryCandidates: recoveryCandidates
      )
    } catch LibraryControllerError.supersededOpen {
      throw LibraryControllerError.supersededOpen
    } catch {
      return try failLaunch(selection: selection, error: error)
    }
  }

  private func openAndActivate(
    url: URL,
    selection: LibrarySelection,
    recoveryCandidates: [LibraryCandidate]
  ) async throws -> LibrarySession {
    state = .opening(selection)
    let document = try await documentOpener(url, authorDescription)
    guard !Task.isCancelled else {
      _ = await document.close()
      throw LibraryControllerError.supersededOpen
    }
    let session = LibrarySession(
      database: document.database,
      fileURL: document.fileURL,
      location: selection.location,
      generation: UUID(),
      recoveryCandidates: recoveryCandidates
    )
    activeLibrary = ActiveLibrary(document: document, session: session)
    state = .ready(session)
    return session
  }

  private func setupCandidates(additional: [URL]) -> [LibraryCandidate] {
    discoveryCandidates(
      discoveryService.legacyCandidateURLs() + registeredCandidateURLs + additional,
      excluding: nil
    )
  }

  private func discoveryCandidates(_ urls: [URL], excluding excludedURL: URL?) -> [LibraryCandidate] {
    discoveryService.candidates(from: urls, excluding: excludedURL)
      .filter { !candidateHistoryStore.contains($0.id) }
  }

  private func identityTokenData(for location: LibraryStorageLocation) throws -> Data? {
    switch location {
    case .local:
      return nil
    case .iCloud:
      guard let tokenData = try discoveryService.currentICloudIdentityTokenData() else {
        throw LibraryDiscoveryError.iCloudIdentityUnavailable
      }
      return tokenData
    }
  }

  private func validateIdentity(for selection: LibrarySelection) throws {
    try validateIdentity(expectedTokenData: selection.iCloudIdentityTokenData, for: selection.location)
  }

  private func validateIdentity(
    expectedTokenData: Data?,
    for location: LibraryStorageLocation
  ) throws {
    guard location == .iCloud else { return }
    guard let expectedTokenData else {
      throw LibraryDiscoveryError.iCloudIdentityUnavailable
    }
    guard try discoveryService.currentICloudIdentityTokenData() == expectedTokenData else {
      throw LibraryDiscoveryError.iCloudAccountChanged
    }
  }

  private func failLaunch<T>(
    selection: LibrarySelection?,
    error: any Error,
    additionalCandidateURLs: [URL] = []
  ) throws -> T {
    state = .recoveryRequired(LibraryOpenFailure(
      selection: selection,
      error: error,
      candidates: setupCandidates(additional: additionalCandidateURLs)
    ))
    throw error
  }
}

@MainActor
private final class UnavailableLibrarySetupCoordinator: LibrarySetupCoordinating {
  func pendingOperation() throws -> LibrarySetupOperation? { nil }

  func initialize(
    from sourceURL: URL,
    at destinationURL: URL,
    location: LibraryStorageLocation,
    iCloudIdentityTokenData: Data?
  ) async throws -> LibrarySetupOperation {
    throw LibraryControllerError.setupNotAvailable
  }

  func resume(_ operation: LibrarySetupOperation) async throws -> LibrarySetupOperation {
    throw LibraryControllerError.setupNotAvailable
  }

  func complete(_ operation: LibrarySetupOperation) {}
}

@MainActor
private final class InMemoryLibraryCandidateHistoryStore: LibraryCandidateHistoryStoring {
  private var identifiers = Set<String>()

  func contains(_ identifier: String) -> Bool { identifiers.contains(identifier) }

  func markHandled(_ identifier: String) { identifiers.insert(identifier) }
}
