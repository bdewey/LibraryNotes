// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

@testable import Library_Notes
import LibraryNotesCore
import UIKit
import XCTest

@MainActor
final class DocumentFailureRegressionTests: XCTestCase {
  func testDocumentWrapperRejectsCorruptFileWithoutReplacingIt() async throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("libnotes")
    defer { try? FileManager.default.removeItem(at: url) }
    let corruptContents = Data("not a sqlite database".utf8)
    try corruptContents.write(to: url)

    do {
      _ = try await NoteDatabaseDocumentWrapper(fileURL: url, authorDescription: "open failure test")
      XCTFail("Expected the corrupt document to fail to open")
    } catch NoteDatabaseSnapshotValidationError.corruptDatabase {
      // Expected.
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(try Data(contentsOf: url), corruptContents)
  }

  func testDocumentSaverThrowsWhenUIDocumentReportsFailure() async {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("failed-save.libnotes")
    let saver = NoteDatabaseDocumentSaver { _, _ in false }

    do {
      try await saver.save(to: url, for: .forOverwriting)
      XCTFail("Expected the failed save to throw")
    } catch let error as NoteDatabaseDocumentSaveError {
      XCTAssertEqual(error.url, url)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
  }

  func testLocalDocumentRefreshDoesNotRequestAnICloudDownload() async throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("libnotes")
    defer { try? FileManager.default.removeItem(at: url) }
    do {
      let database = try NoteDatabase(fileURL: url, authorDescription: "local refresh fixture")
      _ = try database.createNote(.simpleTest)
    }
    let document = try await NoteDatabaseDocumentWrapper(
      fileURL: url,
      authorDescription: "local refresh test"
    )

    XCTAssertNoThrow(try document.refresh())
    XCTAssertNoThrow(try document.database.refresh())
    let didClose = await document.close()
    XCTAssertTrue(didClose)
  }

  func testEditorRetainsPendingStateAfterFailedCommit() throws {
    let databaseURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("libnotes")
    defer { try? FileManager.default.removeItem(at: databaseURL) }
    let database = try NoteDatabase(fileURL: databaseURL, authorDescription: "editor failure test")
    var saveAttempts = 0
    let viewController = SavingTextEditViewController(
      noteIdentifier: UUID().uuidString,
      note: Note(markdown: "# Original"),
      database: database,
      coverImageCache: CoverImageCache(database: database),
      containsOnlyDefaultContent: false,
      saveNoteOperation: { _ in
        saveAttempts += 1
        if saveAttempts == 1 {
          throw TestError.couldNotOpenDatabase
        }
      }
    )
    viewController.markPendingEdits()

    XCTAssertThrowsError(try viewController.commitPendingEdits())
    XCTAssertTrue(viewController.hasPendingEdits)

    XCTAssertNoThrow(try viewController.commitPendingEdits())
    XCTAssertFalse(viewController.hasPendingEdits)
    XCTAssertEqual(saveAttempts, 2)
  }
}
