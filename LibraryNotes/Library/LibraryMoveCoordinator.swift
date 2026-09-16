// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation
import LibraryNotesCore

struct LibraryMoveOperation: Codable, Equatable {
  enum Phase: String, Codable {
    case staged
    case published
    case verified
  }

  let id: UUID
  let destinationURL: URL
  let recoveryDirectoryURL: URL
  let localRecoveryURL: URL
  var cloudRecoveryURL: URL?
  let iCloudIdentityTokenData: Data
  var phase: Phase
}

@MainActor
protocol LibraryMoveOperationStoring {
  func load() throws -> LibraryMoveOperation?
  func save(_ operation: LibraryMoveOperation) throws
  func clear()
}

struct UserDefaultsLibraryMoveOperationStore: LibraryMoveOperationStoring {
  static let operationKey = "phaseOne.pendingLibraryMove"

  let userDefaults: UserDefaults
  let key: String

  init(userDefaults: UserDefaults = .standard, key: String = Self.operationKey) {
    self.userDefaults = userDefaults
    self.key = key
  }

  func load() throws -> LibraryMoveOperation? {
    guard let data = userDefaults.data(forKey: key) else { return nil }
    return try JSONDecoder().decode(LibraryMoveOperation.self, from: data)
  }

  func save(_ operation: LibraryMoveOperation) throws {
    try userDefaults.set(JSONEncoder().encode(operation), forKey: key)
  }

  func clear() {
    userDefaults.removeObject(forKey: key)
  }
}

enum LibraryMoveError: Error, LocalizedError {
  case operationAlreadyInProgress
  case missingLocalRecoveryCopy
  case documentCouldNotClose

  var errorDescription: String? {
    switch self {
    case .operationAlreadyInProgress:
      "Another library move is already in progress."
    case .missingLocalRecoveryCopy:
      "The interrupted move no longer has its local recovery copy. The local library is still selected."
    case .documentCouldNotClose:
      "A library document could not be closed safely during the move."
    }
  }
}

@MainActor
protocol LibraryMoveCoordinating {
  func pendingOperation() throws -> LibraryMoveOperation?
  func move(
    database: NoteDatabase,
    to destinationURL: URL,
    iCloudIdentityTokenData: Data
  ) async throws -> LibraryMoveOperation
  func resume(_ operation: LibraryMoveOperation) async throws -> LibraryMoveOperation
  func complete(_ operation: LibraryMoveOperation)
}

/// Persists and verifies a local-to-iCloud move while retaining recovery material.
@MainActor
final class LibraryMoveCoordinator: LibraryMoveCoordinating {
  typealias DocumentOpener = LibraryController.DocumentOpener
  typealias PublishIfAbsent = @MainActor (URL, URL) throws -> Bool

  init(
    operationStore: any LibraryMoveOperationStoring = UserDefaultsLibraryMoveOperationStore(),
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
    self.publishIfAbsent = publishIfAbsent ?? { sourceURL, destinationURL in
      try Self.publishCoordinatedIfAbsent(
        sourceURL: sourceURL,
        destinationURL: destinationURL,
        fileManager: fileManager
      )
    }
  }

  private let operationStore: any LibraryMoveOperationStoring
  private let recoveryRootURL: URL
  private let authorDescription: String
  private let documentOpener: DocumentOpener
  private let fileManager: FileManager
  private let sourceSnapshotter: NativeLibrarySourceSnapshotter
  private let publishIfAbsent: PublishIfAbsent

  func pendingOperation() throws -> LibraryMoveOperation? {
    try operationStore.load()
  }

  func move(
    database: NoteDatabase,
    to destinationURL: URL,
    iCloudIdentityTokenData: Data
  ) async throws -> LibraryMoveOperation {
    guard try operationStore.load() == nil else {
      throw LibraryMoveError.operationAlreadyInProgress
    }

    let id = UUID()
    let recoveryDirectoryURL = recoveryRootURL
      .appendingPathComponent("Moves", isDirectory: true)
      .appendingPathComponent(id.uuidString, isDirectory: true)
    try fileManager.createDirectory(at: recoveryDirectoryURL, withIntermediateDirectories: true)
    let localRecoveryURL = recoveryDirectoryURL.appendingPathComponent("local-library.libnotes")
    do {
      try database.save(to: localRecoveryURL)
      _ = try NoteDatabaseSnapshotValidator.validate(url: localRecoveryURL)
    } catch {
      try? fileManager.removeItem(at: recoveryDirectoryURL)
      throw error
    }

    var operation = LibraryMoveOperation(
      id: id,
      destinationURL: destinationURL,
      recoveryDirectoryURL: recoveryDirectoryURL,
      localRecoveryURL: localRecoveryURL,
      cloudRecoveryURL: nil,
      iCloudIdentityTokenData: iCloudIdentityTokenData,
      phase: .staged
    )
    try operationStore.save(operation)
    operation = try await publishAndVerify(operation)
    return operation
  }

  func resume(_ operation: LibraryMoveOperation) async throws -> LibraryMoveOperation {
    guard fileManager.fileExists(atPath: operation.localRecoveryURL.path) else {
      throw LibraryMoveError.missingLocalRecoveryCopy
    }
    _ = try NoteDatabaseSnapshotValidator.validate(url: operation.localRecoveryURL)
    return try await publishAndVerify(operation)
  }

  func complete(_ operation: LibraryMoveOperation) {
    guard (try? operationStore.load())?.id == operation.id else { return }
    let completionMarkerURL = operation.recoveryDirectoryURL.appendingPathComponent(".completed")
    fileManager.createFile(atPath: completionMarkerURL.path, contents: Data())
    operationStore.clear()
    trimCompletedRecoverySnapshots()
  }

  private func publishAndVerify(_ originalOperation: LibraryMoveOperation) async throws -> LibraryMoveOperation {
    var operation = originalOperation
    try fileManager.createDirectory(
      at: operation.destinationURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    let didPublish = try publishIfAbsent(operation.localRecoveryURL, operation.destinationURL)
    if !didPublish {
      if operation.cloudRecoveryURL == nil {
        let cloudRecoveryDirectoryURL = operation.recoveryDirectoryURL
          .appendingPathComponent("cloud-before", isDirectory: true)
        try fileManager.createDirectory(at: cloudRecoveryDirectoryURL, withIntermediateDirectories: true)
        operation.cloudRecoveryURL = try sourceSnapshotter.captureSourceAndConflicts(
          operation.destinationURL,
          in: cloudRecoveryDirectoryURL
        )
        try operationStore.save(operation)
      }

      let destinationDocument = try await documentOpener(operation.destinationURL, authorDescription)
      do {
        let coordinator = NativeLibraryTransferCoordinator(
          database: destinationDocument.database,
          recoveryRootURL: recoveryRootURL,
          fileManager: fileManager,
          sourceSnapshotter: sourceSnapshotter
        )
        let preparation = try coordinator.prepareImport(from: operation.localRecoveryURL)
        _ = try await coordinator.commit(preparation)
      } catch {
        _ = await destinationDocument.close()
        throw error
      }
      guard await destinationDocument.close() else {
        throw LibraryMoveError.documentCouldNotClose
      }
    }

    operation.phase = .published
    try operationStore.save(operation)
    let verificationDocument = try await documentOpener(operation.destinationURL, authorDescription)
    do {
      try await verificationDocument.database.flush()
      _ = try NoteDatabaseSnapshotValidator.validate(url: operation.destinationURL)
    } catch {
      _ = await verificationDocument.close()
      throw error
    }
    guard await verificationDocument.close() else {
      throw LibraryMoveError.documentCouldNotClose
    }

    let reopenedDocument = try await documentOpener(operation.destinationURL, authorDescription)
    guard await reopenedDocument.close() else {
      throw LibraryMoveError.documentCouldNotClose
    }
    operation.phase = .verified
    try operationStore.save(operation)
    return operation
  }

  private func trimCompletedRecoverySnapshots() {
    let movesURL = recoveryRootURL.appendingPathComponent("Moves", isDirectory: true)
    guard let directories = try? fileManager.contentsOfDirectory(
      at: movesURL,
      includingPropertiesForKeys: [.contentModificationDateKey],
      options: .skipsHiddenFiles
    ) else {
      return
    }
    let completedDirectories = directories.filter {
      fileManager.fileExists(atPath: $0.appendingPathComponent(".completed").path)
    }
    let sorted = completedDirectories.sorted {
      let lhsDate = try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      let rhsDate = try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
      return (lhsDate ?? .distantPast) > (rhsDate ?? .distantPast)
    }
    for expiredURL in sorted.dropFirst(5) {
      try? fileManager.removeItem(at: expiredURL)
    }
  }

  private static func publishCoordinatedIfAbsent(
    sourceURL: URL,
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
        try fileManager.copyItem(at: sourceURL, to: coordinatedURL)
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
