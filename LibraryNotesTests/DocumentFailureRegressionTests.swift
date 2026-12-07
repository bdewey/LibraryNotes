// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import BookKit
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

  func testEditorObservesAnotherWindowUsingTheSameDatabaseInstance() async throws {
    let database = try makeDatabase()
    defer { try? FileManager.default.removeItem(at: database.fileURL) }
    let identifier = try database.createNote(.simpleTest)
    let editor = try makeEditor(identifier: identifier, database: database)

    try database.updateNote(noteIdentifier: identifier) { note in
      var note = note
      note.updateMarkdown("# Updated in another window")
      return note
    }
    await drainMainQueue()

    XCTAssertEqual(editor.displayedMarkdown, "# Updated in another window")
  }

  func testDirtyEditorPreservesItsBufferAndFreshMetadata() async throws {
    let database = try makeDatabase()
    defer { try? FileManager.default.removeItem(at: database.fileURL) }
    let identifier = try database.createNote(.simpleTest)
    let editor = try makeEditor(identifier: identifier, database: database)
    editor.replacePendingMarkdown("# Buffered locally")

    try database.updateNote(noteIdentifier: identifier) { note in
      var note = note
      note.metadata.folder = "updated-metadata"
      note.updateMarkdown("# Incoming text")
      return note
    }
    await drainMainQueue()

    XCTAssertEqual(editor.displayedMarkdown, "# Buffered locally")
    XCTAssertTrue(editor.hasPendingEdits)

    try editor.commitPendingEdits()
    let saved = try database.note(noteIdentifier: identifier)
    XCTAssertEqual(saved.text, "# Buffered locally")
    XCTAssertEqual(saved.metadata.folder, "updated-metadata")
  }

  func testTwoEditorsCommitWithoutDroppingEitherPendingBuffer() throws {
    let database = try makeDatabase()
    defer { try? FileManager.default.removeItem(at: database.fileURL) }
    let identifier = try database.createNote(.simpleTest)
    let first = try makeEditor(identifier: identifier, database: database)
    let second = try makeEditor(identifier: identifier, database: database)
    first.replacePendingMarkdown("# First window")
    second.replacePendingMarkdown("# Second window")

    try first.commitPendingEdits()
    XCTAssertTrue(second.hasPendingEdits)
    XCTAssertEqual(second.displayedMarkdown, "# Second window")
    try second.commitPendingEdits()

    XCTAssertEqual(try database.note(noteIdentifier: identifier).text, "# Second window")
  }

  func testRefreshingBookHeaderDoesNotReportAnEdit() {
    let header = BookHeader(book: AugmentedBook(title: "Test Book", authors: []))
    let delegate = BookHeaderDelegateSpy()
    header.delegate = delegate

    header.update(book: AugmentedBook(title: "Test Book", authors: [], rating: 4))

    XCTAssertEqual(delegate.updateCount, 0)
  }

  func testBookEditPreservesRatingAndPendingText() throws {
    let database = try makeDatabase()
    defer { try? FileManager.default.removeItem(at: database.fileURL) }
    var note = Note(markdown: "# Test Book")
    let book = AugmentedBook(title: "Test Book", authors: [])
    note.metadata.book = book
    let identifier = try database.createNote(note)
    let editor = try makeEditor(identifier: identifier, database: database)
    editor.replacePendingMarkdown("# Test Book\n\nAn added thought")
    var ratedBook = book
    ratedBook.rating = 4

    editor.bookHeader(BookHeader(book: book), didUpdate: ratedBook)

    let saved = try database.note(noteIdentifier: identifier)
    XCTAssertEqual(saved.metadata.book?.rating, 4)
    XCTAssertEqual(saved.text, "# Test Book\n\nAn added thought")
  }

  func testMissingRestoredNoteDoesNotCreateAnEditableReplacement() throws {
    let database = try makeDatabase()
    defer { try? FileManager.default.removeItem(at: database.fileURL) }
    let missingIdentifier = UUID().uuidString
    let editor = SavingTextEditViewController(
      noteIdentifier: missingIdentifier,
      note: .simpleTest,
      database: database,
      coverImageCache: CoverImageCache(database: database),
      containsOnlyDefaultContent: false
    )
    let restorationData = try editor.userActivityData()

    XCTAssertThrowsError(try SavingTextEditViewController.makeFromUserActivityData(
      data: restorationData,
      database: database,
      coverImageCache: CoverImageCache(database: database)
    )) { error in
      XCTAssertEqual(error as? NoteDatabaseError, .noSuchNote)
    }
    XCTAssertEqual(database.noteCount, 0)
  }

  private func makeDatabase() throws -> NoteDatabase {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("libnotes")
    return try NoteDatabase(fileURL: url, authorDescription: "editor observation test")
  }

  private func makeEditor(identifier: Note.Identifier, database: NoteDatabase) throws -> SavingTextEditViewController {
    try SavingTextEditViewController(
      noteIdentifier: identifier,
      note: database.note(noteIdentifier: identifier),
      database: database,
      coverImageCache: CoverImageCache(database: database),
      containsOnlyDefaultContent: false
    )
  }

  private func drainMainQueue() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
  }
}

@MainActor
private final class BookHeaderDelegateSpy: BookHeaderDelegate {
  private(set) var updateCount = 0

  func bookHeader(_ bookHeader: BookHeader, didUpdate book: AugmentedBook) {
    updateCount += 1
  }

  func bookHeaderDidRequestReadingHistory(_ bookHeader: BookHeader) {}
}
