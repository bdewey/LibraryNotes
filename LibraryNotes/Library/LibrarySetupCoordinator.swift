// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation
import LibraryNotesCore

struct LibrarySetupOperation: Codable, Equatable {
  enum Phase: String, Codable {
    case staged
    case published
    case verified
  }

  let id: UUID
  let location: LibraryStorageLocation
  let destinationURL: URL
  let stagingDirectoryURL: URL
  let stagedSourceURL: URL
  let iCloudIdentityTokenData: Data?
  var phase: Phase
  // Older persisted setup operations used the manual import behavior.
  var adoptExistingDestination: Bool? = nil
}

@MainActor
protocol LibrarySetupOperationStoring {
  func load() throws -> LibrarySetupOperation?
  func save(_ operation: LibrarySetupOperation) throws
  func clear()
}

struct UserDefaultsLibrarySetupOperationStore: LibrarySetupOperationStoring {
  static let operationKey = "phaseOne.pendingLibrarySetup"

  let userDefaults: UserDefaults
  let key: String

  init(userDefaults: UserDefaults = .standard, key: String = Self.operationKey) {
    self.userDefaults = userDefaults
    self.key = key
  }

  func load() throws -> LibrarySetupOperation? {
    guard let data = userDefaults.data(forKey: key) else { return nil }
    return try JSONDecoder().decode(LibrarySetupOperation.self, from: data)
  }

  func save(_ operation: LibrarySetupOperation) throws {
    try userDefaults.set(JSONEncoder().encode(operation), forKey: key)
  }

  func clear() {
    userDefaults.removeObject(forKey: key)
  }
}

enum LibrarySetupError: Error, LocalizedError {
  case operationAlreadyInProgress
  case missingStagedSource
  case documentCouldNotClose
  case sourceUnavailable(any Error)

  var errorDescription: String? {
    switch self {
    case .operationAlreadyInProgress:
      "Another library setup operation is already in progress."
    case .missingStagedSource:
      "The interrupted setup no longer has its recovery copy. Choose a library to recover from."
    case .documentCouldNotClose:
      "The new library could not be closed for its final reopen check."
    case .sourceUnavailable(let error):
      error.localizedDescription
    }
  }
}

@MainActor
protocol LibrarySetupCoordinating {
  func pendingOperation() throws -> LibrarySetupOperation?
  func initialize(
    from sourceURL: URL,
    at destinationURL: URL,
    location: LibraryStorageLocation,
    iCloudIdentityTokenData: Data?,
    adoptExistingDestination: Bool
  ) async throws -> LibrarySetupOperation
  func resume(_ operation: LibrarySetupOperation) async throws -> LibrarySetupOperation
  func complete(_ operation: LibrarySetupOperation)
}

/// Stages and validates setup sources, publishes with a destination recheck, and performs save/reopen verification.
@MainActor
final class LibrarySetupCoordinator: LibrarySetupCoordinating {
  typealias DocumentOpener = LibraryController.DocumentOpener
  typealias PublishIfAbsent = @MainActor (URL, URL) throws -> Bool

  init(
    operationStore: any LibrarySetupOperationStoring = UserDefaultsLibrarySetupOperationStore(),
    recoveryRootURL: URL? = nil,
    authorDescription: String,
    documentOpener: @escaping DocumentOpener,
    fileManager: FileManager = .default,
    sourceSnapshotter: NativeLibrarySourceSnapshotter? = nil,
    publishIfAbsent: PublishIfAbsent? = nil
  ) {
    self.operationStore = operationStore
    self.recoveryRootURL = recoveryRootURL ?? NativeLibraryTransferCoordinator.defaultRecoveryRootURL(fileManager: fileManager)
    self.authorDescription = authorDescription
    self.documentOpener = documentOpener
    self.fileManager = fileManager
    self.sourceSnapshotter = sourceSnapshotter ?? NativeLibrarySourceSnapshotter(fileManager: fileManager)
    self.publishIfAbsent = publishIfAbsent ?? { stagedURL, destinationURL in
      try Self.publishCoordinatedIfAbsent(
        stagedURL: stagedURL,
        destinationURL: destinationURL,
        fileManager: fileManager
      )
    }
  }

  private let operationStore: any LibrarySetupOperationStoring
  private let recoveryRootURL: URL
  private let authorDescription: String
  private let documentOpener: DocumentOpener
  private let fileManager: FileManager
  private let sourceSnapshotter: NativeLibrarySourceSnapshotter
  private let publishIfAbsent: PublishIfAbsent

  func pendingOperation() throws -> LibrarySetupOperation? {
    try operationStore.load()
  }

  func initialize(
    from sourceURL: URL,
    at destinationURL: URL,
    location: LibraryStorageLocation,
    iCloudIdentityTokenData: Data?,
    adoptExistingDestination: Bool = false
  ) async throws -> LibrarySetupOperation {
    guard try operationStore.load() == nil else {
      throw LibrarySetupError.operationAlreadyInProgress
    }
    let id = UUID()
    let stagingDirectoryURL = recoveryRootURL
      .appendingPathComponent("Setup", isDirectory: true)
      .appendingPathComponent(id.uuidString, isDirectory: true)
    try fileManager.createDirectory(at: stagingDirectoryURL, withIntermediateDirectories: true)
    let stagedSourceURL: URL
    do {
      stagedSourceURL = try sourceSnapshotter.captureSourceAndConflicts(
        sourceURL,
        in: stagingDirectoryURL
      )
    } catch {
      try? fileManager.removeItem(at: stagingDirectoryURL)
      throw LibrarySetupError.sourceUnavailable(error)
    }
    var operation = LibrarySetupOperation(
      id: id,
      location: location,
      destinationURL: destinationURL,
      stagingDirectoryURL: stagingDirectoryURL,
      stagedSourceURL: stagedSourceURL,
      iCloudIdentityTokenData: iCloudIdentityTokenData,
      phase: .staged,
      adoptExistingDestination: adoptExistingDestination
    )
    try operationStore.save(operation)
    operation = try await publishAndVerify(operation)
    return operation
  }

  func resume(_ operation: LibrarySetupOperation) async throws -> LibrarySetupOperation {
    guard fileManager.fileExists(atPath: operation.stagedSourceURL.path) else {
      throw LibrarySetupError.missingStagedSource
    }
    return try await publishAndVerify(operation)
  }

  func complete(_ operation: LibrarySetupOperation) {
    guard (try? operationStore.load())?.id == operation.id else { return }
    operationStore.clear()
    try? fileManager.removeItem(at: operation.stagingDirectoryURL)
  }

  private func publishAndVerify(_ originalOperation: LibrarySetupOperation) async throws -> LibrarySetupOperation {
    var operation = originalOperation
    try fileManager.createDirectory(
      at: operation.destinationURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    let didPublish = try publishIfAbsent(operation.stagedSourceURL, operation.destinationURL)
    if !didPublish, operation.adoptExistingDestination != true {
      let destinationDocument = try await documentOpener(operation.destinationURL, authorDescription)
      do {
        let coordinator = NativeLibraryTransferCoordinator(
          database: destinationDocument.database,
          recoveryRootURL: recoveryRootURL,
          fileManager: fileManager,
          sourceSnapshotter: sourceSnapshotter
        )
        let preparation = try coordinator.prepareImport(from: operation.stagedSourceURL)
        _ = try await coordinator.commit(preparation)
      } catch {
        _ = await destinationDocument.close()
        throw error
      }
      guard await destinationDocument.close() else {
        throw LibrarySetupError.documentCouldNotClose
      }
    }
    operation.phase = .published
    try operationStore.save(operation)

    let saveDocument = try await documentOpener(operation.destinationURL, authorDescription)
    do {
      try await saveDocument.database.flush()
      _ = try NoteDatabaseSnapshotValidator.validate(url: operation.destinationURL)
    } catch {
      _ = await saveDocument.close()
      throw error
    }
    guard await saveDocument.close() else {
      throw LibrarySetupError.documentCouldNotClose
    }

    let reopenDocument = try await documentOpener(operation.destinationURL, authorDescription)
    guard await reopenDocument.close() else {
      throw LibrarySetupError.documentCouldNotClose
    }
    operation.phase = .verified
    try operationStore.save(operation)
    return operation
  }

  private static func publishCoordinatedIfAbsent(
    stagedURL: URL,
    destinationURL: URL,
    fileManager: FileManager
  ) throws -> Bool {
    let coordinator = NSFileCoordinator(filePresenter: nil)
    var coordinationError: NSError?
    var publicationError: (any Error)?
    var didPublish = false
    coordinator.coordinate(
      writingItemAt: destinationURL,
      options: .forReplacing,
      error: &coordinationError
    ) { coordinatedURL in
      guard !fileManager.fileExists(atPath: coordinatedURL.path) else { return }
      do {
        try fileManager.copyItem(at: stagedURL, to: coordinatedURL)
        didPublish = true
      } catch {
        publicationError = error
      }
    }
    if let coordinationError { throw coordinationError }
    if let publicationError { throw publicationError }
    return didPublish
  }
}
