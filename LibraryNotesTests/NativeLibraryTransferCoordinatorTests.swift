// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import KeyValueCRDT
@testable import Library_Notes
import LibraryNotesCore
import UniformTypeIdentifiers
import XCTest

@MainActor
final class NativeLibraryTransferCoordinatorTests: XCTestCase {
  func testPendingSetupFromOlderBuildDecodesWithoutIdentityToken() throws {
    let operation = LibrarySetupOperation(
      id: UUID(),
      location: .local,
      destinationURL: URL(fileURLWithPath: "/local/dogeared.libnotes"),
      stagingDirectoryURL: URL(fileURLWithPath: "/recovery/setup"),
      stagedSourceURL: URL(fileURLWithPath: "/recovery/setup/source.libnotes"),
      iCloudIdentityTokenData: nil,
      phase: .staged
    )
    let encoded = try JSONEncoder().encode(operation)
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    object.removeValue(forKey: "iCloudIdentityTokenData")
    let oldRecord = try JSONSerialization.data(withJSONObject: object)

    let decoded = try JSONDecoder().decode(LibrarySetupOperation.self, from: oldRecord)

    XCTAssertNil(decoded.iCloudIdentityTokenData)
    XCTAssertEqual(decoded.id, operation.id)
  }

  func testUnrelatedLibraryImportPreservesSourceAndDistinctNoteIDs() async throws {
    let directory = try TestDirectory(name: "Import O'Brien 資料")
    addTeardownBlock { directory.remove() }
    let destinationURL = directory.url.appendingPathComponent("Current Library.libnotes")
    let sourceURL = directory.url.appendingPathComponent("Other Library.libnotes")
    let destination = try NoteDatabase(fileURL: destinationURL, authorDescription: "destination")
    let source = try NoteDatabase(fileURL: sourceURL, authorDescription: "source")
    let destinationID = try destination.createNote(.simpleTest)
    let sourceID = try source.createNote(.simpleTest)
    let sourceBytes = try Data(contentsOf: sourceURL)
    let coordinator = NativeLibraryTransferCoordinator(
      database: destination,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery")
    )

    let preparation = try coordinator.prepareImport(from: sourceURL)
    XCTAssertEqual(preparation.sourceSummary.activeNoteCount, 1)
    let result = try await coordinator.commit(preparation)

    XCTAssertEqual(result.report.addedNoteCount, 1)
    XCTAssertEqual(result.report.changedNoteCount, 0)
    XCTAssertTrue(result.report.hasChanges)
    XCTAssertEqual(try destination.note(noteIdentifier: destinationID), .simpleTest)
    XCTAssertEqual(try destination.note(noteIdentifier: sourceID), .simpleTest)
    XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes)
    XCTAssertTrue(FileManager.default.fileExists(atPath: result.recoverySnapshotURL.path))
  }

  func testImportStagesEveryUnresolvedSourceVersionWithoutChangingOriginals() async throws {
    let directory = try TestDirectory(name: "Versioned Import")
    addTeardownBlock { directory.remove() }
    let sourceURL = directory.url.appendingPathComponent("source.libnotes")
    let firstVersionURL = directory.url.appendingPathComponent("first version.libnotes")
    let secondVersionURL = directory.url.appendingPathComponent("second version.libnotes")
    let destinationURL = directory.url.appendingPathComponent("destination.libnotes")
    let source = try NoteDatabase(fileURL: sourceURL, authorDescription: "source")
    let originalID = try source.createNote(.simpleTest)
    try source.save(to: firstVersionURL)
    try source.save(to: secondVersionURL)
    let firstVersion = try NoteDatabase(fileURL: firstVersionURL, authorDescription: "first version")
    let firstID = try firstVersion.createNote(.withChallenges)
    let secondVersion = try NoteDatabase(fileURL: secondVersionURL, authorDescription: "second version")
    let secondID = try secondVersion.createNote(.simpleTest)
    let versionURLs = [sourceURL, firstVersionURL, secondVersionURL]
    let originalBytes = try versionURLs.map { try Data(contentsOf: $0) }
    let destination = try NoteDatabase(fileURL: destinationURL, authorDescription: "destination")
    let coordinator = NativeLibraryTransferCoordinator(
      database: destination,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
      sourceSnapshotter: NativeLibrarySourceSnapshotter(conflictVersionURLs: { url in
        XCTAssertEqual(url, sourceURL)
        return [firstVersionURL, secondVersionURL]
      })
    )

    let preparation = try coordinator.prepareImport(from: sourceURL)
    XCTAssertEqual(preparation.sourceSummary.activeNoteCount, 3)
    let result = try await coordinator.commit(preparation)

    XCTAssertEqual(result.report.addedNoteCount, 3)
    XCTAssertEqual(try destination.note(noteIdentifier: originalID), .simpleTest)
    XCTAssertEqual(try destination.note(noteIdentifier: firstID), .withChallenges)
    XCTAssertEqual(try destination.note(noteIdentifier: secondID), .simpleTest)
    let bytesAfterImport = try versionURLs.map { try Data(contentsOf: $0) }
    XCTAssertEqual(bytesAfterImport, originalBytes)
  }

  func testUnavailableSourceVersionAbortsImportBeforeDestinationChanges() throws {
    let directory = try TestDirectory(name: "Unavailable Version")
    addTeardownBlock { directory.remove() }
    let sourceURL = directory.url.appendingPathComponent("source.libnotes")
    let destinationURL = directory.url.appendingPathComponent("destination.libnotes")
    let source = try NoteDatabase(fileURL: sourceURL, authorDescription: "source")
    _ = try source.createNote(.simpleTest)
    let sourceBytes = try Data(contentsOf: sourceURL)
    let destination = try NoteDatabase(fileURL: destinationURL, authorDescription: "destination")
    let coordinator = NativeLibraryTransferCoordinator(
      database: destination,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
      sourceSnapshotter: NativeLibrarySourceSnapshotter(conflictVersionURLs: { _ in
        [directory.url.appendingPathComponent("missing version.libnotes")]
      })
    )

    XCTAssertThrowsError(try coordinator.prepareImport(from: sourceURL))
    XCTAssertEqual(destination.noteCount, 0)
    XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes)
    let stagingURL = directory.url.appendingPathComponent("Recovery/Staging", isDirectory: true)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagingURL.path), [])
  }

  func testDeletionOnlyImportAndRepeatedImportAreReportedTruthfully() async throws {
    let directory = try TestDirectory(name: "Deletion Import")
    addTeardownBlock { directory.remove() }
    let destinationURL = directory.url.appendingPathComponent("destination.libnotes")
    let sourceURL = directory.url.appendingPathComponent("source.libnotes")
    let destination = try NoteDatabase(fileURL: destinationURL, authorDescription: "destination")
    let noteID = try destination.createNote(.withChallenges)
    try destination.save(to: sourceURL)
    let source = try NoteDatabase(fileURL: sourceURL, authorDescription: "source")
    try source.deleteNote(noteIdentifier: noteID)
    let sourceBytes = try Data(contentsOf: sourceURL)
    let coordinator = NativeLibraryTransferCoordinator(
      database: destination,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery")
    )

    let firstResult = try await coordinator.commit(coordinator.prepareImport(from: sourceURL))
    XCTAssertEqual(firstResult.report.removedNoteCount, 1)
    XCTAssertGreaterThan(firstResult.report.changedRecordCount, 0)
    XCTAssertThrowsError(try destination.note(noteIdentifier: noteID))

    let repeatedResult = try await coordinator.commit(coordinator.prepareImport(from: sourceURL))
    XCTAssertFalse(repeatedResult.report.hasChanges)
    XCTAssertEqual(repeatedResult.report.addedNoteCount, 0)
    XCTAssertEqual(repeatedResult.report.removedNoteCount, 0)
    XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes)
  }

  func testFailedSaveRetainsSnapshotsAndRetriesWithoutAnotherMerge() async throws {
    let directory = try TestDirectory(name: "Retry Import")
    addTeardownBlock { directory.remove() }
    let destinationURL = directory.url.appendingPathComponent("destination.libnotes")
    let sourceURL = directory.url.appendingPathComponent("source.libnotes")
    var saveAttemptCount = 0
    let keyValueDatabase = try KeyValueDatabase(
      fileURL: destinationURL,
      authorDescription: "destination",
      upgrader: .noteDatabaseUpgrader
    )
    let destination = NoteDatabase(
      keyValueCRDT: keyValueDatabase,
      fileURL: destinationURL,
      documentActions: NoteDatabaseDocumentActions(flush: {
        saveAttemptCount += 1
        if saveAttemptCount == 1 {
          throw TestError.couldNotOpenDatabase
        }
      })
    )
    let source = try NoteDatabase(fileURL: sourceURL, authorDescription: "source")
    let sourceID = try source.createNote(.simpleTest)
    let coordinator = NativeLibraryTransferCoordinator(
      database: destination,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery")
    )
    let preparation = try coordinator.prepareImport(from: sourceURL)
    var retainedRecoveryURL: URL?

    do {
      _ = try await coordinator.commit(preparation)
      XCTFail("Expected the document save to fail")
    } catch let error as NativeLibraryImportNotSavedError {
      retainedRecoveryURL = error.recoverySnapshotURL
    }

    XCTAssertTrue(coordinator.hasPendingSave)
    XCTAssertTrue(NativeLibraryTransferCoordinator.blocksWidgetPublication(for: destination))
    XCTAssertEqual(destination.noteCount, 1)
    XCTAssertEqual(try destination.note(noteIdentifier: sourceID), .simpleTest)
    let recoveryURL = try XCTUnwrap(retainedRecoveryURL)
    XCTAssertTrue(FileManager.default.fileExists(atPath: recoveryURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: recoveryURL.deletingLastPathComponent().appendingPathComponent("source.libnotes").path))

    let blockedPreparation = try coordinator.prepareImport(from: sourceURL)
    do {
      _ = try await coordinator.commit(blockedPreparation)
      XCTFail("Expected the pending save to block another merge")
    } catch NativeLibraryTransferError.pendingSaveRequiresRetry {
      coordinator.cancel(blockedPreparation)
    }
    XCTAssertEqual(saveAttemptCount, 1)

    let result = try await coordinator.retryPendingSave()
    XCTAssertEqual(saveAttemptCount, 2)
    XCTAssertEqual(result.report.addedNoteCount, 1)
    XCTAssertEqual(destination.noteCount, 1)
    XCTAssertFalse(coordinator.hasPendingSave)
    XCTAssertFalse(NativeLibraryTransferCoordinator.blocksWidgetPublication(for: destination))
  }

  func testFullExportCommitsPendingEditsAndReopensWithArbitraryAssets() async throws {
    let directory = try TestDirectory(name: "Export O'Brien 資料")
    addTeardownBlock { directory.remove() }
    let databaseURL = directory.url.appendingPathComponent("Active Library.libnotes")
    let database = try NoteDatabase(fileURL: databaseURL, authorDescription: "export")
    let noteID = try database.createNote(.withChallenges)
    let assetKey = NoteDatabaseKey.asset(assetKey: "inline image", assetType: .png)
    try database.writeValue(
      .blob(mimeType: "image/png", blob: Data([0, 1, 2, 3])),
      noteIdentifier: noteID,
      key: assetKey
    )
    let expectedNote = try database.note(noteIdentifier: noteID)
    var didCommitPendingEdits = false
    let coordinator = NativeLibraryTransferCoordinator(
      database: database,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
      exportRootURL: directory.url.appendingPathComponent("Native Exports O'Brien 資料"),
      commitPendingEdits: { didCommitPendingEdits = true }
    )

    let exportURL = try await coordinator.exportLibrary()
    let reopened = try NoteDatabase(fileURL: exportURL, authorDescription: "reopen export")

    XCTAssertTrue(didCommitPendingEdits)
    XCTAssertEqual(try reopened.note(noteIdentifier: noteID), expectedNote)
    XCTAssertEqual(
      try reopened.read(noteIdentifier: noteID, key: assetKey).resolved(with: .lastWriterWins)?.blob,
      Data([0, 1, 2, 3])
    )
    XCTAssertEqual(
      try reopened.nativeLibraryContentSummary(),
      try database.nativeLibraryContentSummary()
    )
  }

  func testFullExportSucceedsFromCleanUIDocumentBackedLibrary() async throws {
    let directory = try TestDirectory(name: "Clean Document Export")
    addTeardownBlock { directory.remove() }
    let databaseURL = directory.url.appendingPathComponent("Active Library.libnotes")
    let noteID: Note.Identifier
    do {
      let fixture = try NoteDatabase(fileURL: databaseURL, authorDescription: "export fixture")
      noteID = try fixture.createNote(.simpleTest)
    }
    let document = try await NoteDatabaseDocumentWrapper(
      fileURL: databaseURL,
      authorDescription: "clean document export"
    )
    XCTAssertFalse(document.hasUnsavedChanges)
    let coordinator = NativeLibraryTransferCoordinator(
      database: document.database,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
      exportRootURL: directory.url.appendingPathComponent("Exports")
    )

    let exportURL = try await coordinator.exportLibrary()
    let exported = try NoteDatabase(fileURL: exportURL, authorDescription: "export verification")

    XCTAssertEqual(try exported.note(noteIdentifier: noteID), .simpleTest)
    let didClose = await document.close()
    XCTAssertTrue(didClose)
  }

  func testSetupMergesWhenDestinationAppearsBeforePublicationAndPreservesSource() async throws {
    let directory = try TestDirectory(name: "Setup Destination Race")
    addTeardownBlock { directory.remove() }
    let sourceURL = directory.url.appendingPathComponent("Legacy Library.libnotes")
    let destinationURL = directory.url.appendingPathComponent("Library/dogeared.libnotes")
    try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let sourceID: Note.Identifier
    let destinationID: Note.Identifier
    do {
      let source = try NoteDatabase(fileURL: sourceURL, authorDescription: "source")
      sourceID = try source.createNote(.simpleTest)
      let destination = try NoteDatabase(fileURL: destinationURL, authorDescription: "destination")
      destinationID = try destination.createNote(.withChallenges)
    }
    let sourceBytes = try Data(contentsOf: sourceURL)
    let store = InMemorySetupOperationStore()
    var openCount = 0
    let coordinator = LibrarySetupCoordinator(
      operationStore: store,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
      authorDescription: "setup",
      documentOpener: { url, author in
        openCount += 1
        return try DirectLibraryDocument(fileURL: url, authorDescription: author)
      },
      publishIfAbsent: { _, _ in false }
    )

    let operation = try await coordinator.initialize(
      from: sourceURL,
      at: destinationURL,
      location: .local,
      iCloudIdentityTokenData: nil
    )

    XCTAssertEqual(operation.phase, .verified)
    XCTAssertEqual(openCount, 3)
    XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes)
    let reopened = try NoteDatabase(fileURL: destinationURL, authorDescription: "verification")
    XCTAssertEqual(try reopened.note(noteIdentifier: sourceID), .simpleTest)
    XCTAssertEqual(try reopened.note(noteIdentifier: destinationID), .withChallenges)
    XCTAssertEqual(store.operation, operation)

    coordinator.complete(operation)
    XCTAssertNil(store.operation)
    XCTAssertFalse(FileManager.default.fileExists(atPath: operation.stagingDirectoryURL.path))
  }

  func testInterruptedSetupRetainsStagingAndCanResume() async throws {
    let directory = try TestDirectory(name: "Interrupted Setup")
    addTeardownBlock { directory.remove() }
    let sourceURL = directory.url.appendingPathComponent("Starter.libnotes")
    let destinationURL = directory.url.appendingPathComponent("Library/dogeared.libnotes")
    do {
      let source = try NoteDatabase(fileURL: sourceURL, authorDescription: "source")
      _ = try source.createNote(.simpleTest)
    }
    let store = InMemorySetupOperationStore()
    let interrupted = LibrarySetupCoordinator(
      operationStore: store,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
      authorDescription: "setup",
      documentOpener: { url, author in
        try DirectLibraryDocument(fileURL: url, authorDescription: author)
      },
      publishIfAbsent: { _, _ in throw TestError.couldNotOpenDatabase }
    )

    do {
      _ = try await interrupted.initialize(
        from: sourceURL,
        at: destinationURL,
        location: .iCloud,
        iCloudIdentityTokenData: Data([7])
      )
      XCTFail("Expected publication to be interrupted")
    } catch TestError.couldNotOpenDatabase {
      // Expected.
    }
    let pending = try XCTUnwrap(store.operation)
    XCTAssertEqual(pending.phase, .staged)
    XCTAssertEqual(pending.iCloudIdentityTokenData, Data([7]))
    XCTAssertTrue(FileManager.default.fileExists(atPath: pending.stagedSourceURL.path))

    let resumed = LibrarySetupCoordinator(
      operationStore: store,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
      authorDescription: "setup",
      documentOpener: { url, author in
        try DirectLibraryDocument(fileURL: url, authorDescription: author)
      },
      publishIfAbsent: { stagedURL, destinationURL in
        try FileManager.default.createDirectory(
          at: destinationURL.deletingLastPathComponent(),
          withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: stagedURL, to: destinationURL)
        return true
      }
    )
    let completed = try await resumed.resume(pending)

    XCTAssertEqual(completed.phase, .verified)
    XCTAssertNoThrow(try NoteDatabaseSnapshotValidator.validate(url: destinationURL))
  }
}

private struct TestDirectory {
  let url: URL

  init(name: String) throws {
    self.url = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
  }

  func remove() {
    try? FileManager.default.removeItem(at: url)
  }
}

@MainActor
private final class InMemorySetupOperationStore: LibrarySetupOperationStoring {
  var operation: LibrarySetupOperation?

  func load() throws -> LibrarySetupOperation? { operation }

  func save(_ operation: LibrarySetupOperation) throws { self.operation = operation }

  func clear() { operation = nil }
}

@MainActor
private final class DirectLibraryDocument: LibraryDocument {
  let database: NoteDatabase
  let fileURL: URL

  init(fileURL: URL, authorDescription: String) throws {
    self.fileURL = fileURL
    self.database = try NoteDatabase(fileURL: fileURL, authorDescription: authorDescription)
  }

  func close() async -> Bool { true }
}
