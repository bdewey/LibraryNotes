// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Combine
import Foundation
import LibraryNotesCore
import os
import UIKit
import WidgetKit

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
  case movingToICloud
  case movingToLocal
  case ready(LibrarySession)
  case moveFailed(LibrarySession, any Error)
  case recoveryRequired(LibraryOpenFailure)
}

enum LibraryControllerError: Error, LocalizedError {
  case supersededOpen
  case selectedLibraryMissing
  case starterLibraryMissing
  case setupNotAvailable
  case localLibraryRequired
  case cloudLibraryRequired

  var errorDescription: String? {
    switch self {
    case .supersededOpen:
      "The library open request was replaced by a newer request."
    case .selectedLibraryMissing:
      "The selected library is missing. Dogeared will not create a replacement without your permission."
    case .starterLibraryMissing:
      "The bundled starter library could not be found."
    case .setupNotAvailable:
      "Library setup is not currently available."
    case .localLibraryRequired:
      "Only a library stored on this device can be moved to iCloud."
    case .cloudLibraryRequired:
      "Only a library stored in iCloud can be moved to this device."
    }
  }
}

@MainActor
protocol LibraryWidgetProjectionManaging: AnyObject {
  func activate(database: NoteDatabase, sourceIdentifier: String, sessionGeneration: UUID)
  func refresh()
  func showSetupRequired()
  func showLibraryUnavailable()
  func stop()
}

@MainActor
private final class LiveLibraryWidgetProjectionManager: LibraryWidgetProjectionManaging {
  private let store: QuoteWidgetStore
  private let reloadTimelines: () -> Void
  private var database: NoteDatabase?
  private var sourceIdentifier: String?
  private var sessionGeneration: UUID?
  private var activePublicationSource: QuoteWidgetCacheSource?
  private var databaseSubscription: AnyCancellable?
  private var foregroundSubscription: AnyCancellable?
  private var publicationTask: Task<Void, Never>?

  init(
    store: QuoteWidgetStore = QuoteWidgetStore(),
    reloadTimelines: @escaping () -> Void = {
      WidgetCenter.shared.reloadTimelines(ofKind: "QuoteOfTheDayWidget")
    }
  ) {
    self.store = store
    self.reloadTimelines = reloadTimelines
  }

  func activate(database: NoteDatabase, sourceIdentifier: String, sessionGeneration: UUID) {
    guard self.sessionGeneration != sessionGeneration else { return }
    stopSubscriptions()
    self.database = database
    self.sourceIdentifier = sourceIdentifier
    self.sessionGeneration = sessionGeneration

    let source = makePublicationSource()
    activePublicationSource = source
    do {
      if try store.activate(source: source) {
        reloadTimelines()
      }
    } catch {
      Logger.shared.error("Could not activate the quote widget projection: \(error)")
    }

    databaseSubscription = database.notesDidChange
      .debounce(for: .milliseconds(750), scheduler: RunLoop.main)
      .sink { [weak self] in self?.refresh() }
    foregroundSubscription = NotificationCenter.default
      .publisher(for: UIApplication.willEnterForegroundNotification)
      .sink { [weak self] _ in self?.refresh() }
    refresh()
  }

  func refresh() {
    guard let database, sourceIdentifier != nil, sessionGeneration != nil else { return }
    guard !NativeLibraryTransferCoordinator.blocksWidgetPublication(for: database) else { return }
    publicationTask?.cancel()
    let source = makePublicationSource()
    activePublicationSource = source
    do {
      _ = try store.activate(source: source)
    } catch {
      Logger.shared.error("Could not prepare the quote widget projection: \(error)")
      return
    }
    publicationTask = Task { [weak self, database, source] in
      guard let self else { return }
      do {
        let publication = try await QuoteWidgetPublisher(store: store).publish(from: database, source: source)
        if publication.didChange {
          reloadTimelines()
        }
        guard !Task.isCancelled, activePublicationSource == source else { return }
        Logger.shared.info(
          "Published Quote of the Day cache: quotes=\(publication.quoteCount), covers=\(publication.coverCount)"
        )
      } catch QuoteWidgetStoreError.stalePublicationGeneration {
        // A newer refresh or library session superseded this publication.
      } catch {
        Logger.shared.error("Could not refresh the quote widget projection: \(error)")
      }
    }
  }

  func showSetupRequired() {
    show(state: .setupRequired)
  }

  func showLibraryUnavailable() {
    show(state: .libraryUnavailable)
  }

  func stop() {
    stopSubscriptions()
    database = nil
    sourceIdentifier = nil
    sessionGeneration = nil
    activePublicationSource = nil
  }

  private func show(state: QuoteWidgetCacheState) {
    stop()
    do {
      try store.invalidate(state: state)
      reloadTimelines()
    } catch {
      Logger.shared.error("Could not update the quote widget state: \(error)")
    }
  }

  private func makePublicationSource() -> QuoteWidgetCacheSource {
    QuoteWidgetCacheSource(
      identifier: sourceIdentifier!,
      generation: UUID(),
      displayName: "Dogeared"
    )
  }

  private func stopSubscriptions() {
    databaseSubscription?.cancel()
    databaseSubscription = nil
    foregroundSubscription?.cancel()
    foregroundSubscription = nil
    publicationTask?.cancel()
    publicationTask = nil
  }
}

@MainActor
final class NoOpLibraryWidgetProjectionManager: LibraryWidgetProjectionManaging {
  func activate(database: NoteDatabase, sourceIdentifier: String, sessionGeneration: UUID) {}
  func refresh() {}
  func showSetupRequired() {}
  func showLibraryUnavailable() {}
  func stop() {}
}

/// Manages discovery, setup, and the single library used by the application.
@MainActor
final class LibraryController {
  typealias DocumentOpener = @MainActor (URL, String) async throws -> any LibraryDocument

  @Published private(set) var state: LibraryOpenState = .idle {
    didSet { updateWidgetProjection(for: state) }
  }

  private struct LaunchAttempt {
    let id: UUID
    let task: Task<LibrarySession, any Error>
  }

  private struct InitializationAttempt {
    let id: UUID
    let task: Task<LibrarySession, any Error>
  }

  private struct MoveAttempt {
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
  private let moveCoordinator: any LibraryMoveCoordinating
  private let moveToLocalCoordinator: any LibraryMoveToLocalCoordinating
  private let candidateHistoryStore: any LibraryCandidateHistoryStoring
  private let authorDescription: String
  private let documentOpener: DocumentOpener
  private let starterLibraryURL: () -> URL?
  private let widgetProjectionManager: any LibraryWidgetProjectionManaging

  private var launchAttempt: LaunchAttempt?
  private var initializationAttempt: InitializationAttempt?
  private var moveAttempt: MoveAttempt?
  private var activeLibrary: ActiveLibrary?
  private var registeredCandidateURLs: [URL] = []
  private var restoredDocumentURL: URL?

  init(
    selectionStore: any LibrarySelectionStoring,
    locationResolver: LibraryLocationResolver,
    discoveryService: LibraryDiscoveryService,
    setupCoordinator: any LibrarySetupCoordinating,
    moveCoordinator: (any LibraryMoveCoordinating)? = nil,
    moveToLocalCoordinator: (any LibraryMoveToLocalCoordinating)? = nil,
    candidateHistoryStore: any LibraryCandidateHistoryStoring,
    authorDescription: String,
    starterLibraryURL: @escaping () -> URL?,
    widgetProjectionManager: any LibraryWidgetProjectionManaging = NoOpLibraryWidgetProjectionManager(),
    documentOpener: @escaping DocumentOpener
  ) {
    self.selectionStore = selectionStore
    self.locationResolver = locationResolver
    self.discoveryService = discoveryService
    self.setupCoordinator = setupCoordinator
    self.moveCoordinator = moveCoordinator ?? LibraryMoveCoordinator(
      authorDescription: authorDescription,
      documentOpener: documentOpener
    )
    self.moveToLocalCoordinator = moveToLocalCoordinator ?? LibraryMoveToLocalCoordinator(
      authorDescription: authorDescription,
      documentOpener: documentOpener
    )
    self.candidateHistoryStore = candidateHistoryStore
    self.authorDescription = authorDescription
    self.starterLibraryURL = starterLibraryURL
    self.widgetProjectionManager = widgetProjectionManager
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
      widgetProjectionManager: LiveLibraryWidgetProjectionManager(),
      documentOpener: documentOpener
    )
  }

  var currentSession: LibrarySession? { activeLibrary?.session }

  func selectedLibrary() throws -> LibrarySelection? { try selectionStore.load() }

  func recordSelection(_ selection: LibrarySelection) throws { try selectionStore.save(selection) }

  func clearSelection() { selectionStore.clear() }

  func setRestoredDocument(_ url: URL?) {
    guard launchAttempt == nil, activeLibrary == nil else { return }
    restoredDocumentURL = url
  }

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
            iCloudIdentityTokenData: identityTokenData,
            adoptExistingDestination: false
          )
        }
      } else {
        let identityTokenData = try identityTokenData(for: location)
        operation = try await setupCoordinator.initialize(
          from: firstSourceURL,
          at: destinationURL,
          location: location,
          iCloudIdentityTokenData: identityTokenData,
          adoptExistingDestination: false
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
      activateWidgetProjection(for: session)
      setupCoordinator.complete(operation)

      if sourceURLs.count > 1 {
        let coordinator = NativeLibraryTransferCoordinator(database: session.database)
        for sourceURL in sourceURLs.dropFirst() {
          let preparation = try coordinator.prepareImport(from: sourceURL)
          _ = try await coordinator.commit(preparation)
        }
      }
      widgetProjectionManager.refresh()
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
    widgetProjectionManager.refresh()
    return result
  }

  func commitPendingEditsAndSave() async throws {
    guard let activeLibrary else { throw LibraryControllerError.setupNotAvailable }
    try UIApplication.shared.commitPendingLibraryEdits(for: activeLibrary.session.database)
    try await activeLibrary.session.database.flush()
  }

  func refreshWidgetProjection() {
    widgetProjectionManager.refresh()
  }

  func applySyncPreference(_ sync: Bool) async throws {
    guard let session = currentSession, (session.location == .iCloud) != sync else { return }
    do {
      if sync {
        _ = try await moveLocalLibraryToICloud()
      } else {
        _ = try await moveICloudLibraryToLocal()
      }
    } catch {
      // Preparation can fail before the move publishes a state of its own.
      if isCurrent(generation: session.generation), let currentSession {
        state = .moveFailed(currentSession, error)
      }
      throw error
    }
  }

  func moveLocalLibraryToICloud() async throws -> LibrarySession {
    if let moveAttempt { return try await moveAttempt.task.value }
    let id = UUID()
    let task = Task { @MainActor [weak self] in
      guard let self else { throw LibraryControllerError.supersededOpen }
      return try await performMoveToICloud()
    }
    moveAttempt = MoveAttempt(id: id, task: task)
    do {
      let session = try await task.value
      if moveAttempt?.id == id { moveAttempt = nil }
      return session
    } catch {
      if moveAttempt?.id == id { moveAttempt = nil }
      throw error
    }
  }

  func moveICloudLibraryToLocal() async throws -> LibrarySession {
    if let moveAttempt { return try await moveAttempt.task.value }
    let id = UUID()
    let task = Task { @MainActor [weak self] in
      guard let self else { throw LibraryControllerError.supersededOpen }
      return try await performMoveToLocal()
    }
    moveAttempt = MoveAttempt(id: id, task: task)
    do {
      let session = try await task.value
      if moveAttempt?.id == id { moveAttempt = nil }
      return session
    } catch {
      if moveAttempt?.id == id { moveAttempt = nil }
      throw error
    }
  }

  /// Suspends a cloud library immediately when the signed-in iCloud identity changes.
  func handleICloudIdentityChange() async {
    guard let activeLibrary else { return }
    guard activeLibrary.session.location == .iCloud else {
      state = .ready(activeLibrary.session)
      return
    }
    let selection = try? selectionStore.load()
    guard let selection, (try? discoveryService.currentICloudIdentityTokenData()) != selection.iCloudIdentityTokenData else {
      return
    }

    let failure = LibraryOpenFailure(
      selection: selection,
      error: LibraryDiscoveryError.iCloudAccountChanged,
      candidates: []
    )
    do {
      try UIApplication.shared.commitPendingLibraryState(for: activeLibrary.session.database)
    } catch {
      preserveAccountTransitionRecovery(database: activeLibrary.session.database)
    }
    let quiescedSession = LibrarySession(
      database: activeLibrary.session.database,
      fileURL: activeLibrary.session.fileURL,
      location: .iCloud,
      generation: UUID(),
      recoveryCandidates: []
    )
    self.activeLibrary = ActiveLibrary(document: activeLibrary.document, session: quiescedSession)
    state = .recoveryRequired(failure)
    do {
      try await activeLibrary.session.database.flush()
    } catch {
      preserveAccountTransitionRecovery(database: activeLibrary.session.database)
    }
    self.activeLibrary = nil
    _ = await activeLibrary.document.close()
    state = .recoveryRequired(failure)
  }

  @discardableResult
  func tearDown() async -> Bool {
    launchAttempt?.task.cancel()
    launchAttempt = nil
    initializationAttempt?.task.cancel()
    initializationAttempt = nil
    moveAttempt?.task.cancel()
    moveAttempt = nil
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

    if let selection, selection.isSetupComplete,
       let pendingMove = try moveCoordinator.pendingOperation()
    {
      return try await resumeMoveDuringLaunch(pendingMove, selection: selection, attemptID: attemptID)
    }
    if let selection, selection.isSetupComplete,
       let pendingMove = try moveToLocalCoordinator.pendingOperation()
    {
      return try await resumeMoveToLocalDuringLaunch(pendingMove, selection: selection, attemptID: attemptID)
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
        return try await finishAutomaticSetup(operation)
      } catch {
        return try failLaunch(selection: selection, error: error)
      }
    }

    do {
      let cloudURL: URL?
      do {
        cloudURL = try locationResolver.url(for: .iCloud)
      } catch LibraryLocationError.iCloudUnavailable {
        cloudURL = nil
      }

      if let cloudURL {
        state = .discoveringCloud
        let discovery = try await discoveryService.discoverCloud(
          cloudURL,
          { [weak self] in self?.state = .downloadingCloud },
          { [weak self] url in self?.registerLegacyCandidate(url) }
        )
        try Task.checkCancellation()
        if let canonicalURL = discovery.canonicalURL {
          let selection = try LibrarySelection(
            location: .iCloud,
            isSetupComplete: true,
            iCloudIdentityTokenData: identityTokenData(for: .iCloud)
          )
          return try await adoptLibrary(
            at: canonicalURL,
            selection: selection,
            additionalCandidates: discovery.duplicateURLs
          )
        }
      }

      let localURL = try locationResolver.url(for: .local)
      if discoveryService.fileExists(localURL) {
        return try await adoptLibrary(
          at: localURL,
          selection: LibrarySelection(location: .local, isSetupComplete: true)
        )
      }

      let location: LibraryStorageLocation = cloudURL == nil ? .local : .iCloud
      let destination = cloudURL ?? localURL
      let identity = try identityTokenData(for: location)
      state = .initializing(location)

      if let legacyURL = discoveryService.automaticMigrationSource(restoredDocumentURL) {
        do {
          let operation = try await setupCoordinator.initialize(
            from: legacyURL,
            at: destination,
            location: location,
            iCloudIdentityTokenData: identity,
            adoptExistingDestination: true
          )
          return try await finishAutomaticSetup(operation)
        } catch LibrarySetupError.sourceUnavailable(let error) {
          Logger.shared.notice("Could not read legacy library for automatic migration: \(error.localizedDescription, privacy: .private)")
        }
      }

      try Task.checkCancellation()
      guard let starter = starterLibraryURL() else { throw LibraryControllerError.starterLibraryMissing }
      let operation = try await setupCoordinator.initialize(
        from: starter,
        at: destination,
        location: location,
        iCloudIdentityTokenData: identity,
        adoptExistingDestination: true
      )
      return try await finishAutomaticSetup(operation)
    } catch is CancellationError {
      throw LibraryControllerError.supersededOpen
    } catch LibraryControllerError.supersededOpen {
      throw LibraryControllerError.supersededOpen
    } catch {
      return try failLaunch(selection: nil, error: error)
    }
  }

  private func finishAutomaticSetup(_ operation: LibrarySetupOperation) async throws -> LibrarySession {
    let selection = LibrarySelection(
      location: operation.location,
      isSetupComplete: true,
      iCloudIdentityTokenData: operation.iCloudIdentityTokenData
    )
    try validateIdentity(for: selection)
    let session = try await adoptLibrary(at: operation.destinationURL, selection: selection)
    setupCoordinator.complete(operation)
    return session
  }

  private func adoptLibrary(
    at url: URL,
    selection: LibrarySelection,
    additionalCandidates: [URL] = []
  ) async throws -> LibrarySession {
    let session = try await openAndActivate(
      url: url,
      selection: selection,
      recoveryCandidates: discoveryCandidates(additionalCandidates + registeredCandidateURLs, excluding: url)
    )
    do {
      try selectionStore.save(selection)
    } catch {
      _ = await tearDown()
      throw error
    }
    activateWidgetProjection(for: session)
    return session
  }

  private func performMoveToICloud() async throws -> LibrarySession {
    guard let activeLibrary, activeLibrary.session.location == .local else {
      throw LibraryControllerError.localLibraryRequired
    }

    let destinationURL = try locationResolver.url(for: .iCloud)
    guard let identityTokenData = try identityTokenData(for: .iCloud) else {
      throw LibraryDiscoveryError.iCloudIdentityUnavailable
    }
    _ = try await discoveryService.discoverCloud(destinationURL, {}, { [weak self] url in
      self?.registerLegacyCandidate(url)
    })

    try NativeLibraryTransferCoordinator.beginExclusiveOperation(for: activeLibrary.session.database)
    defer { NativeLibraryTransferCoordinator.endExclusiveOperation(for: activeLibrary.session.database) }
    try UIApplication.shared.commitPendingLibraryState(for: activeLibrary.session.database)
    try await activeLibrary.session.database.flush()
    let localSelection = LibrarySelection(location: .local, isSetupComplete: true)
    let quiescedSession = LibrarySession(
      database: activeLibrary.session.database,
      fileURL: activeLibrary.session.fileURL,
      location: .local,
      generation: UUID(),
      recoveryCandidates: activeLibrary.session.recoveryCandidates
    )
    self.activeLibrary = ActiveLibrary(document: activeLibrary.document, session: quiescedSession)
    state = .movingToICloud

    do {
      let operation: LibraryMoveOperation
      if let pendingOperation = try moveCoordinator.pendingOperation() {
        try validateIdentity(
          expectedTokenData: pendingOperation.iCloudIdentityTokenData,
          for: .iCloud
        )
        operation = try await moveCoordinator.resume(pendingOperation)
      } else {
        operation = try await moveCoordinator.move(
          database: activeLibrary.session.database,
          to: destinationURL,
          iCloudIdentityTokenData: identityTokenData
        )
      }
      let cloudSelection = LibrarySelection(
        location: .iCloud,
        isSetupComplete: true,
        iCloudIdentityTokenData: operation.iCloudIdentityTokenData
      )
      let cloudDocument = try await documentOpener(operation.destinationURL, authorDescription)
      let cloudSession = LibrarySession(
        database: cloudDocument.database,
        fileURL: cloudDocument.fileURL,
        location: .iCloud,
        generation: UUID(),
        recoveryCandidates: discoveryCandidates(registeredCandidateURLs, excluding: operation.destinationURL)
      )
      do {
        try selectionStore.save(cloudSelection)
        guard await activeLibrary.document.close() else {
          try selectionStore.save(localSelection)
          _ = await cloudDocument.close()
          throw LibraryMoveError.documentCouldNotClose
        }
      } catch {
        _ = await cloudDocument.close()
        throw error
      }
      self.activeLibrary = ActiveLibrary(document: cloudDocument, session: cloudSession)
      state = .ready(cloudSession)
      moveCoordinator.complete(operation)
      return cloudSession
    } catch {
      self.activeLibrary = ActiveLibrary(document: activeLibrary.document, session: quiescedSession)
      state = .moveFailed(quiescedSession, error)
      throw error
    }
  }

  private func performMoveToLocal() async throws -> LibrarySession {
    guard let activeLibrary, activeLibrary.session.location == .iCloud else {
      throw LibraryControllerError.cloudLibraryRequired
    }
    guard let cloudSelection = try selectionStore.load(), cloudSelection.location == .iCloud else {
      throw LibraryControllerError.cloudLibraryRequired
    }
    try validateIdentity(for: cloudSelection)
    guard let identityTokenData = cloudSelection.iCloudIdentityTokenData else {
      throw LibraryDiscoveryError.iCloudIdentityUnavailable
    }
    let destinationURL = try locationResolver.url(for: .local)
    try NativeLibraryTransferCoordinator.beginExclusiveOperation(for: activeLibrary.session.database)
    defer { NativeLibraryTransferCoordinator.endExclusiveOperation(for: activeLibrary.session.database) }
    try UIApplication.shared.commitPendingLibraryState(for: activeLibrary.session.database)
    try await activeLibrary.session.database.flush()
    let quiescedSession = LibrarySession(
      database: activeLibrary.session.database,
      fileURL: activeLibrary.session.fileURL,
      location: .iCloud,
      generation: UUID(),
      recoveryCandidates: activeLibrary.session.recoveryCandidates
    )
    self.activeLibrary = ActiveLibrary(document: activeLibrary.document, session: quiescedSession)
    state = .movingToLocal

    do {
      let operation: LibraryMoveToLocalOperation
      if let pending = try moveToLocalCoordinator.pendingOperation() {
        try validateIdentity(expectedTokenData: pending.iCloudIdentityTokenData, for: .iCloud)
        operation = try await moveToLocalCoordinator.resume(pending)
      } else {
        operation = try await moveToLocalCoordinator.move(
          database: activeLibrary.session.database,
          to: destinationURL,
          iCloudIdentityTokenData: identityTokenData
        )
      }
      try validateIdentity(expectedTokenData: operation.iCloudIdentityTokenData, for: .iCloud)
      let localDocument = try await documentOpener(operation.destinationURL, authorDescription)
      let localSession = LibrarySession(
        database: localDocument.database,
        fileURL: localDocument.fileURL,
        location: .local,
        generation: UUID(),
        recoveryCandidates: discoveryCandidates(registeredCandidateURLs, excluding: operation.destinationURL)
      )
      do {
        try selectionStore.save(LibrarySelection(location: .local, isSetupComplete: true))
        guard await activeLibrary.document.close() else {
          try selectionStore.save(cloudSelection)
          _ = await localDocument.close()
          throw LibraryMoveError.documentCouldNotClose
        }
      } catch {
        _ = await localDocument.close()
        throw error
      }
      self.activeLibrary = ActiveLibrary(document: localDocument, session: localSession)
      state = .ready(localSession)
      moveToLocalCoordinator.complete(operation)
      return localSession
    } catch {
      self.activeLibrary = ActiveLibrary(document: activeLibrary.document, session: quiescedSession)
      state = .moveFailed(quiescedSession, error)
      throw error
    }
  }

  private func resumeMoveToLocalDuringLaunch(
    _ pendingMove: LibraryMoveToLocalOperation,
    selection: LibrarySelection,
    attemptID: UUID
  ) async throws -> LibrarySession {
    do {
      if selection.location == .iCloud {
        try validateIdentity(expectedTokenData: pendingMove.iCloudIdentityTokenData, for: .iCloud)
      }
      state = .movingToLocal
      let operation = try await moveToLocalCoordinator.resume(pendingMove)
      guard launchAttempt?.id == attemptID else { throw LibraryControllerError.supersededOpen }
      let localSelection = LibrarySelection(location: .local, isSetupComplete: true)
      let session = try await openAndActivate(
        url: operation.destinationURL,
        selection: localSelection,
        recoveryCandidates: discoveryCandidates(registeredCandidateURLs, excluding: operation.destinationURL)
      )
      do {
        try selectionStore.save(localSelection)
      } catch {
        _ = await tearDown()
        throw error
      }
      activateWidgetProjection(for: session)
      moveToLocalCoordinator.complete(operation)
      return session
    } catch {
      guard selection.location == .iCloud else { return try failLaunch(selection: selection, error: error) }
      let session = try await openExistingSelection(selection, attemptID: attemptID)
      state = .moveFailed(session, error)
      return session
    }
  }

  private func resumeMoveDuringLaunch(
    _ pendingMove: LibraryMoveOperation,
    selection: LibrarySelection,
    attemptID: UUID
  ) async throws -> LibrarySession {
    do {
      try validateIdentity(
        expectedTokenData: pendingMove.iCloudIdentityTokenData,
        for: .iCloud
      )
      state = .movingToICloud
      let operation = try await moveCoordinator.resume(pendingMove)
      let cloudSelection = LibrarySelection(
        location: .iCloud,
        isSetupComplete: true,
        iCloudIdentityTokenData: operation.iCloudIdentityTokenData
      )
      guard launchAttempt?.id == attemptID else { throw LibraryControllerError.supersededOpen }
      let session = try await openAndActivate(
        url: operation.destinationURL,
        selection: cloudSelection,
        recoveryCandidates: discoveryCandidates(registeredCandidateURLs, excluding: operation.destinationURL)
      )
      do {
        try selectionStore.save(cloudSelection)
      } catch {
        _ = await tearDown()
        throw error
      }
      activateWidgetProjection(for: session)
      moveCoordinator.complete(operation)
      return session
    } catch {
      guard selection.location == .local else {
        return try failLaunch(selection: selection, error: error)
      }
      let session = try await openExistingSelection(selection, attemptID: attemptID)
      state = .moveFailed(session, error)
      return session
    }
  }

  private func preserveAccountTransitionRecovery(database: NoteDatabase) {
    let directoryURL = NativeLibraryTransferCoordinator.defaultRecoveryRootURL(fileManager: .default)
      .appendingPathComponent("Account Transitions", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
      let recoveryURL = directoryURL.appendingPathComponent("library.libnotes")
      try database.save(to: recoveryURL)
      _ = try NoteDatabaseSnapshotValidator.validate(url: recoveryURL)
      let drafts = UIApplication.shared.pendingLibraryEditorDrafts(for: database)
      if !drafts.isEmpty {
        try JSONEncoder().encode(drafts).write(
          to: directoryURL.appendingPathComponent("pending-editor-drafts.json"),
          options: .atomic
        )
      }
    } catch {
      Logger.shared.error("Could not preserve account-transition recovery snapshot: \(error)")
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

  private func updateWidgetProjection(for state: LibraryOpenState) {
    switch state {
    case .ready(let session), .moveFailed(let session, _):
      guard hasPersistedSelection(for: session) else { return }
      activateWidgetProjection(for: session)
    case .initializing:
      widgetProjectionManager.showSetupRequired()
    case .recoveryRequired:
      widgetProjectionManager.showLibraryUnavailable()
    case .idle:
      widgetProjectionManager.stop()
    case .discoveringCloud, .downloadingCloud, .opening, .movingToICloud, .movingToLocal:
      break
    }
  }

  private func activateWidgetProjection(for session: LibrarySession) {
    widgetProjectionManager.activate(
      database: session.database,
      sourceIdentifier: widgetSourceIdentifier(for: session.location),
      sessionGeneration: session.generation
    )
  }

  private func hasPersistedSelection(for session: LibrarySession) -> Bool {
    do {
      guard let selection = try selectionStore.load() else { return false }
      return selection.isSetupComplete && selection.location == session.location
    } catch {
      return false
    }
  }

  private func widgetSourceIdentifier(for location: LibraryStorageLocation) -> String {
    switch location {
    case .local:
      "default-library:local"
    case .iCloud:
      "default-library:iCloud:\((try? discoveryService.currentICloudIdentityTokenData())?.base64EncodedString() ?? "unavailable")"
    }
  }
}

@MainActor
private final class UnavailableLibrarySetupCoordinator: LibrarySetupCoordinating {
  func pendingOperation() throws -> LibrarySetupOperation? { nil }

  func initialize(
    from sourceURL: URL,
    at destinationURL: URL,
    location: LibraryStorageLocation,
    iCloudIdentityTokenData: Data?,
    adoptExistingDestination: Bool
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
