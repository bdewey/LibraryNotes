// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import KeyValueCRDT
@testable import Library_Notes
import LibraryNotesCore
import UniformTypeIdentifiers
import XCTest

@MainActor
final class NativeLibraryTransferCoordinatorTests: XCTestCase {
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
