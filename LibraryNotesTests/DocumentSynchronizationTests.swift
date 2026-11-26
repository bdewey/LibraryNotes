// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Combine
import KeyValueCRDT
@testable import Library_Notes
import LibraryNotesCore
import UIKit
import XCTest

@MainActor
final class DocumentSynchronizationTests: XCTestCase {
  func testBackgroundDocumentReloadUpdatesLiveNotebookAndPersistsBothNotes() async throws {
    let directory = try makeDirectory()
    let localURL = directory.appendingPathComponent("phone.libnotes")
    let remoteURL = directory.appendingPathComponent("mac.libnotes")
    let shared = try forkLibrary(at: localURL, to: [remoteURL])
    let local = try await open(at: localURL, author: "phone")
    let remote = try await open(at: remoteURL, author: "Mac")
    let localID = try local.database.createNote(Note(markdown: "# Created on iPhone"))
    let remoteID = try remote.database.createNote(Note(markdown: "# Created on Mac"))
    try await remote.flush()
    let remoteClosed = await remote.close()
    XCTAssertTrue(remoteClosed)

    let initialDisplay = expectation(description: "The notebook lists the shared and iPhone notes")
    let mergedDisplay = expectation(description: "The same notebook lists all three notes")
    let initialIDs: Set = [shared, localID]
    let allIDs: Set = [shared, localID, remoteID]
    var displayedInitialNotes = false
    let delegate = NotebookListObserver()
    let collectionView = UICollectionView(
      frame: CGRect(x: 0, y: 0, width: 320, height: 600),
      collectionViewLayout: UICollectionViewCompositionalLayout.list(using: .init(appearance: .insetGrouped))
    )
    let table = DocumentTableController(
      collectionView: collectionView,
      database: local.database,
      coverImageCache: CoverImageCache(database: local.database),
      delegate: delegate
    )
    let dataSource = try XCTUnwrap(collectionView.dataSource as? BookCollectionViewDataSource)
    delegate.didUpdate = { [weak delegate] in
      XCTAssertTrue(Thread.isMainThread)
      let items = dataSource.snapshot().itemIdentifiers.compactMap { item -> Note.Identifier? in
        guard case .book(let identifier, _) = item else { return nil }
        return identifier
      }
      if !displayedInitialNotes, Set(items) == initialIDs, items.count == initialIDs.count {
        displayedInitialNotes = true
        initialDisplay.fulfill()
      } else if Set(items) == allIDs, items.count == allIDs.count {
        delegate?.didUpdate = nil
        mergedDisplay.fulfill()
      }
    }
    // The real controller owns the synchronous per-value subscription. Feed its list
    // through the same database observation the notebook screen uses for insertions.
    let listObservation = local.database.noteIdentifiersPublisher(
      structureIdentifier: .read,
      sortOrder: .title,
      groupByYearRead: false,
      searchTerm: nil
    )
    .sink(receiveCompletion: { completion in
      if case .failure(let error) = completion { XCTFail("Notebook list observation failed: \(error)") }
    }, receiveValue: { table.noteIdentifiers = $0 })
    defer { listObservation.cancel() }

    let editor = try SavingTextEditViewController(
      noteIdentifier: localID,
      note: local.database.note(noteIdentifier: localID),
      database: local.database,
      coverImageCache: CoverImageCache(database: local.database),
      containsOnlyDefaultContent: false
    )
    await fulfillment(of: [initialDisplay], timeout: 5)
    try await reload(local, from: remoteURL)
    await fulfillment(of: [mergedDisplay], timeout: 5)
    XCTAssertEqual(editor.displayedMarkdown, "# Created on iPhone")

    let expected = [shared: "# Shared note", localID: "# Created on iPhone", remoteID: "# Created on Mac"]
    assertNotes(in: local.database, expected: expected)
    try await saveCloseAndVerify(local, expected: expected)
  }

  func testDivergentVersionFixturesLeaveRecoverableCopiesWhenSaveFails() async throws {
    let directory = try makeDirectory()
    let localURL = directory.appendingPathComponent("open.libnotes")
    let firstURL = directory.appendingPathComponent("conflict-one.libnotes")
    let secondURL = directory.appendingPathComponent("conflict-two.libnotes")
    let recovery = directory.appendingPathComponent("recovery", isDirectory: true)
    let shared = try forkLibrary(at: localURL, to: [firstURL, secondURL])
    let local = try await open(at: localURL, author: "local", recovery: recovery)
    let localID = try local.database.createNote(Note(markdown: "# Unsaved local note"))
    let first = try KeyValueDatabase(fileURL: firstURL, authorDescription: "first version")
    let second = try KeyValueDatabase(fileURL: secondURL, authorDescription: "second version")
    let firstID = try NoteDatabase(keyValueCRDT: first, fileURL: firstURL).createNote(Note(markdown: "# First conflict"))
    let secondID = try NoteDatabase(keyValueCRDT: second, fileURL: secondURL).createNote(Note(markdown: "# Second conflict"))
    let localNotes = [shared: "# Shared note", localID: "# Unsaved local note"]
    let firstNotes = [shared: "# Shared note", firstID: "# First conflict"]
    let secondNotes = [shared: "# Shared note", secondID: "# Second conflict"]
    let destination = try XCTUnwrap(local.document.keyValueCRDT)
    let conflictDelegate = try XCTUnwrap(local.document.delegate)

    // Supply local versions at the production delegate boundary, then read each
    // through the open document's serialized reload path.
    conflictDelegate.keyValueDocument(local.document, willMergeCRDT: first, into: destination)
    try await reload(local, from: firstURL)
    let firstMerged = localNotes.merging(firstNotes) { left, _ in left }
    assertNotes(in: local.database, expected: firstMerged)
    conflictDelegate.keyValueDocument(local.document, willMergeCRDT: second, into: destination)
    try await reload(local, from: secondURL)
    let combined = firstMerged.merging(secondNotes) { left, _ in left }

    let invalidURL = localURL.appendingPathComponent("cannot-save-under-a-file.libnotes")
    do {
      try await local.save(to: invalidURL, for: .forCreating)
      XCTFail("Expected UIDocument to report a failed save")
    } catch let error as NoteDatabaseDocumentSaveError {
      XCTAssertEqual(error.url, invalidURL)
    }
    assertNotes(in: local.database, expected: combined)

    let backups = try FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
    XCTAssertEqual(backups.count, 2)
    var verifiedIncomingIDs = Set<Note.Identifier>()
    for backup in backups {
      let incoming = try readBackup(at: backup.appendingPathComponent("disk.sqlite"))
      let memory = try readBackup(at: backup.appendingPathComponent("memory.sqlite"))
      if (try? incoming.note(noteIdentifier: firstID)) != nil {
        verifiedIncomingIDs.insert(firstID)
        assertNotes(in: incoming, expected: firstNotes)
        assertNotes(in: memory, expected: localNotes)
      } else {
        verifiedIncomingIDs.insert(secondID)
        assertNotes(in: incoming, expected: secondNotes)
        assertNotes(in: memory, expected: firstMerged)
      }
    }
    XCTAssertEqual(verifiedIncomingIDs, [firstID, secondID])
    try await saveCloseAndVerify(local, expected: combined)
  }

  private func makeDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: url) }
    return url
  }

  private func forkLibrary(at url: URL, to copies: [URL]) throws -> Note.Identifier {
    let seed = try NoteDatabase(fileURL: url, authorDescription: "shared", coordinatesFileAccess: false)
    let identifier = try seed.createNote(Note(markdown: "# Shared note"))
    for copy in copies {
      try seed.save(to: copy)
    }
    return identifier
  }

  private func open(at url: URL, author: String, recovery: URL? = nil) async throws -> NoteDatabaseDocumentWrapper {
    let document = try await NoteDatabaseDocumentWrapper(
      fileURL: url,
      authorDescription: author,
      conflictRecoveryDirectory: recovery
    )
    addTeardownBlock { @MainActor in
      if !document.documentState.contains(.closed) {
        _ = await document.close()
      }
    }
    return document
  }

  private func reload(_ wrapper: NoteDatabaseDocumentWrapper, from url: URL) async throws {
    try await withCheckedThrowingContinuation { continuation in
      Self.read(wrapper.document, from: url) { result in
        continuation.resume(with: result)
      }
    }
  }

  private nonisolated static func read(
    _ document: UIKeyValueDocument,
    from url: URL,
    completion: @escaping @Sendable (Result<Void, Error>) -> Void
  ) {
    document.performAsynchronousFileAccess {
      XCTAssertFalse(Thread.isMainThread)
      completion(Result { try document.read(from: url) })
    }
  }

  private func saveCloseAndVerify(_ document: NoteDatabaseDocumentWrapper, expected: [Note.Identifier: String]) async throws {
    let url = document.fileURL
    try await document.flush()
    let didClose = await document.close()
    XCTAssertTrue(didClose)
    let reopened = try await open(at: url, author: "reopened")
    assertNotes(in: reopened.database, expected: expected)
  }

  private func readBackup(at url: URL) throws -> NoteDatabase {
    _ = try NoteDatabaseSnapshotValidator.validate(url: url)
    return try NoteDatabase(fileURL: url, authorDescription: "recovery verification", coordinatesFileAccess: false)
  }

  private func assertNotes(
    in database: NoteDatabase,
    expected: [Note.Identifier: String],
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertEqual(database.noteCount, expected.count, file: file, line: line)
    for (identifier, markdown) in expected {
      XCTAssertEqual(try database.note(noteIdentifier: identifier).text, markdown, file: file, line: line)
    }
  }
}

@MainActor
private final class NotebookListObserver: DocumentTableControllerDelegate {
  var didUpdate: (() -> Void)?
  let documentTableControllerShouldGroupByYearRead = false

  func documentTableController(_ documentTableController: DocumentTableController, didUpdateWithNoteCount noteCount: Int) {
    didUpdate?()
  }

  func presentStudySessionViewController(for studySession: StudySession) {}
  func documentTableDidDeleteDocument(with noteIdentifier: Note.Identifier) {}
  func showAlert(_ alertMessage: String) {}
  func showPage(with noteIdentifier: Note.Identifier, shiftFocus: Bool) {}
  func showQuotes(quotes: [ContentIdentifier], shiftFocus: Bool) {}
}
