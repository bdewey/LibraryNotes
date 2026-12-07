// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

@testable import LibraryNotesCore
import XCTest

final class QuoteWidgetStoreTests: XCTestCase {
  private var temporaryDirectories: [URL] = []

  override func tearDown() {
    for directory in temporaryDirectories {
      try? FileManager.default.removeItem(at: directory)
    }
    temporaryDirectories.removeAll()
  }

  func testStoreReadsOnlyRequestedCandidatesFromDatabase() throws {
    let containerURL = try makeTemporaryDirectory()
    let store = QuoteWidgetStore(containerURL: containerURL)
    let candidates = [
      QuoteWidgetCandidate(
        noteId: "note-1",
        quoteKey: "quote-1",
        quoteText: "A quote without a cover.",
        attributionText: "Book One",
        sourceTitle: "Book One"
      ),
      QuoteWidgetCandidate(
        noteId: "note-2",
        quoteKey: "quote-2",
        quoteText: "A quote with a cover.",
        attributionText: "Book Two",
        sourceTitle: "Book Two",
        thumbnailImage: Data([0x01, 0x02, 0x03]),
        selectedText: "A quote with a cover. (12)",
        tags: ["fiction"]
      ),
      QuoteWidgetCandidate(
        noteId: "note-3",
        quoteKey: "quote-3",
        quoteText: "Another quote with a cover.",
        attributionText: "Book Three",
        sourceTitle: "Book Three",
        thumbnailImage: Data([0x04, 0x05, 0x06])
      ),
    ]
    let source = makeSource()
    try store.activate(source: source)
    try store.replaceQuotes(
      source: source,
      cacheTimestamp: Date(timeIntervalSince1970: 1800000000),
      candidates: candidates
    )

    XCTAssertEqual(store.databaseURL, containerURL.appendingPathComponent(QuoteWidgetStore.databaseFileName))
    XCTAssertEqual(try store.readCandidates(limit: 1), [candidates[1]])
    XCTAssertEqual(try store.readCandidates(limit: 2), [candidates[1], candidates[2]])
    XCTAssertEqual(try store.readCandidates().count, candidates.count)
  }

  func testStoreReadsLegacyPreferredLibraryBookmarkForDiscovery() throws {
    let suiteName = "QuoteWidgetStoreTests.\(UUID().uuidString)"
    let store = try QuoteWidgetStore(appGroupIdentifier: suiteName, containerURL: makeTemporaryDirectory())
    let libraryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("Favorite Library")
      .appendingPathExtension("libnotes")
    try Data().write(to: libraryURL)
    defer { try? FileManager.default.removeItem(at: libraryURL) }

    let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    try userDefaults.set(libraryURL.bookmarkData(), forKey: QuoteWidgetStore.preferredLibraryBookmarkDataKey)

    let bookmarkData = try store.preferredLibraryBookmarkData()
    var isStale = false
    let resolvedURL = try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)
    XCTAssertEqual(resolvedURL.standardizedFileURL, libraryURL.standardizedFileURL)
    XCTAssertFalse(isStale)
    userDefaults.removePersistentDomain(forName: suiteName)
  }

  func testCandidateProjectionFromAttributedQuote() {
    let candidate = QuoteWidgetCandidate(AttributedQuote(
      noteId: "note-1",
      key: "prompt=quote:abc",
      text: " The answer is not in the back of the book. (80) ",
      title: "Thinking Fast and Slow",
      thumbnailImage: Data([0x04, 0x05, 0x06])
    ))

    XCTAssertEqual(candidate.noteId, "note-1")
    XCTAssertEqual(candidate.quoteKey, "prompt=quote:abc")
    XCTAssertEqual(candidate.quoteText, "The answer is not in the back of the book.")
    XCTAssertEqual(candidate.attributionText, "Thinking Fast and Slow, 80")
    XCTAssertEqual(candidate.sourceTitle, "Thinking Fast and Slow")
    XCTAssertEqual(candidate.thumbnailImage, Data([0x04, 0x05, 0x06]))
    XCTAssertEqual(candidate.selectedText, " The answer is not in the back of the book. (80) ")
  }

  func testPublisherProjectsQuotesFromNoteDatabase() async throws {
    let libraryURL = try makeTemporaryDirectory().appendingPathComponent("Fixture Library.libnotes")
    let database = try NoteDatabase(fileURL: libraryURL, authorDescription: "test")
    let noteID = try database.createNote(Note(markdown: "# Fixture Book\n\n> A published quote. (12)"))
    let store = try QuoteWidgetStore(containerURL: makeTemporaryDirectory())

    let source = makeSource()
    try store.activate(source: source)
    let publication = try await QuoteWidgetPublisher(store: store).publish(from: database, source: source)

    XCTAssertEqual(publication.sourceLibraryDisplayName, "Fixture Library")
    XCTAssertEqual(publication.quoteCount, 1)
    XCTAssertEqual(publication.coverCount, 0)
    XCTAssertEqual(try store.readCandidates(limit: 1).map(\.quoteText), ["> A published quote."])

    try database.updateNote(noteIdentifier: noteID) { _ in
      Note(markdown: "# Fixture Book\n\n> An edited quote. (24)")
    }
    let editedSource = makeSource(generation: UUID())
    try store.activate(source: editedSource)
    let editedPublication = try await QuoteWidgetPublisher(store: store).publish(
      from: database,
      source: editedSource
    )
    XCTAssertTrue(editedPublication.didChange)
    XCTAssertEqual(try store.readCandidates().map(\.quoteText), ["> An edited quote."])

    try database.deleteNote(noteIdentifier: noteID)
    let deletedSource = makeSource(generation: UUID())
    try store.activate(source: deletedSource)
    let deletedPublication = try await QuoteWidgetPublisher(store: store).publish(
      from: database,
      source: deletedSource
    )
    XCTAssertTrue(deletedPublication.didChange)
    XCTAssertEqual(try store.readSnapshot().state, .noQuotes)
  }

  func testMissingDatabaseThrows() throws {
    let store = try QuoteWidgetStore(containerURL: makeTemporaryDirectory())
    let databaseURL = try XCTUnwrap(store.databaseURL)

    XCTAssertThrowsError(try store.readCandidates(limit: 1)) { error in
      XCTAssertEqual(error as? QuoteWidgetStoreError, .missingDatabase(databaseURL))
    }
  }

  func testManualAdvanceSelectsAnotherQuoteWithinTheCurrentDailyInterval() throws {
    let store = try QuoteWidgetStore(containerURL: makeTemporaryDirectory())
    let candidates = (1 ... 3).map { index in
      QuoteWidgetCandidate(
        noteId: "note-\(index)",
        quoteKey: "quote-\(index)",
        quoteText: "Quote \(index)",
        attributionText: "Book \(index)",
        sourceTitle: "Book \(index)"
      )
    }
    let source = makeSource()
    try store.activate(source: source)
    try store.replaceQuotes(source: source, cacheTimestamp: .now, candidates: candidates)
    let calendar = Calendar(identifier: .gregorian)
    let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 7, day: 10, hour: 9)))

    let first = try QuoteWidgetSelection.selectedCandidate(
      from: candidates,
      schedule: .daily,
      date: date,
      manualAdvanceCount: store.manualAdvanceCount(
        widgetIdentifier: "daily-widget",
        schedule: .daily,
        date: date,
        calendar: calendar
      ),
      calendar: calendar
    )
    XCTAssertEqual(try store.advanceManualSelection(
      widgetIdentifier: "daily-widget",
      schedule: .daily,
      date: date,
      calendar: calendar
    ), 1)
    let second = try QuoteWidgetSelection.selectedCandidate(
      from: candidates,
      schedule: .daily,
      date: date,
      manualAdvanceCount: store.manualAdvanceCount(
        widgetIdentifier: "daily-widget",
        schedule: .daily,
        date: date,
        calendar: calendar
      ),
      calendar: calendar
    )

    XCTAssertNotEqual(first?.id, second?.id)
  }

  func testManualAdvanceIsIndependentForEachWidgetAndHourlyInterval() throws {
    let candidates = (1 ... 4).map { index in
      QuoteWidgetCandidate(
        noteId: "note-\(index)",
        quoteKey: "quote-\(index)",
        quoteText: "Quote \(index)",
        attributionText: "Book \(index)",
        sourceTitle: "Book \(index)"
      )
    }
    let calendar = Calendar(identifier: .gregorian)
    let firstHour = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 7, day: 10, hour: 9)))
    let nextHour = try XCTUnwrap(calendar.date(byAdding: .hour, value: 1, to: firstHour))

    let store = try QuoteWidgetStore(containerURL: makeTemporaryDirectory())
    let source = makeSource()
    try store.activate(source: source)
    try store.replaceQuotes(source: source, cacheTimestamp: .now, candidates: candidates)
    XCTAssertEqual(try store.advanceManualSelection(
      widgetIdentifier: "hourly-widget-one",
      schedule: .hourly,
      date: firstHour,
      calendar: calendar
    ), 1)
    XCTAssertEqual(QuoteWidgetRotationSchedule.hourly.slotIdentifier(for: firstHour, calendar: calendar), "2026-07-10T09")
    XCTAssertEqual(QuoteWidgetRotationSchedule.hourly.slotIdentifier(for: nextHour, calendar: calendar), "2026-07-10T10")
    XCTAssertEqual(try store.manualAdvanceCount(
      widgetIdentifier: "hourly-widget-one",
      schedule: .hourly,
      date: firstHour,
      calendar: calendar
    ), 1)
    XCTAssertEqual(try store.manualAdvanceCount(
      widgetIdentifier: "hourly-widget-two",
      schedule: .hourly,
      date: firstHour,
      calendar: calendar
    ), 0)
    XCTAssertEqual(try store.manualAdvanceCount(
      widgetIdentifier: "hourly-widget-one",
      schedule: .hourly,
      date: nextHour,
      calendar: calendar
    ), 0)
  }

  func testAutomaticRefreshPreservesManualAdvanceForSameSourceAndInterval() throws {
    let store = try QuoteWidgetStore(containerURL: makeTemporaryDirectory())
    let firstSource = makeSource(generation: UUID())
    let candidates = makeCandidates()
    let calendar = Calendar(identifier: .gregorian)
    let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 22, hour: 9)))
    try store.activate(source: firstSource)
    try store.replaceQuotes(source: firstSource, cacheTimestamp: date, candidates: candidates, calendar: calendar)
    XCTAssertEqual(try store.advanceManualSelection(
      widgetIdentifier: "widget",
      schedule: .daily,
      date: date,
      calendar: calendar
    ), 1)

    let refreshedSource = makeSource(generation: UUID())
    try store.activate(source: refreshedSource)
    try store.replaceQuotes(
      source: refreshedSource,
      cacheTimestamp: date.addingTimeInterval(60),
      candidates: Array(candidates.reversed()),
      calendar: calendar
    )

    XCTAssertEqual(try store.manualAdvanceCount(
      widgetIdentifier: "widget",
      schedule: .daily,
      date: date,
      calendar: calendar
    ), 1)
  }

  func testSourceReplacementClearsCandidatesAndManualAdvance() throws {
    let store = try QuoteWidgetStore(containerURL: makeTemporaryDirectory())
    let source = makeSource(identifier: "account-a")
    let date = Date(timeIntervalSince1970: 1800000000)
    try store.activate(source: source)
    try store.replaceQuotes(source: source, cacheTimestamp: date, candidates: makeCandidates())
    _ = try store.advanceManualSelection(widgetIdentifier: "widget", schedule: .daily, date: date)

    let replacement = makeSource(identifier: "account-b")
    XCTAssertTrue(try store.activate(source: replacement))

    XCTAssertEqual(try store.readSnapshot().state, .libraryUnavailable)
    XCTAssertTrue(try store.readCandidates().isEmpty)
    XCTAssertEqual(
      try store.manualAdvanceCount(widgetIdentifier: "widget", schedule: .daily, date: date),
      0
    )
  }

  func testOlderOverlappingPublicationCannotReplaceNewGeneration() throws {
    let store = try QuoteWidgetStore(containerURL: makeTemporaryDirectory())
    let staleSource = makeSource(generation: UUID())
    let currentSource = makeSource(generation: UUID())
    try store.activate(source: staleSource)
    try store.activate(source: currentSource)
    try store.replaceQuotes(source: currentSource, cacheTimestamp: .now, candidates: makeCandidates())

    XCTAssertThrowsError(
      try store.replaceQuotes(source: staleSource, cacheTimestamp: .now, candidates: [])
    ) { error in
      XCTAssertEqual(error as? QuoteWidgetStoreError, .stalePublicationGeneration)
    }
    XCTAssertEqual(try store.readCandidates(), makeCandidates())
  }

  func testUnchangedProjectionDoesNotRequestCacheChange() throws {
    let store = try QuoteWidgetStore(containerURL: makeTemporaryDirectory())
    let source = makeSource()
    try store.activate(source: source)

    XCTAssertTrue(try store.replaceQuotes(source: source, cacheTimestamp: .now, candidates: makeCandidates()))
    XCTAssertFalse(try store.replaceQuotes(source: source, cacheTimestamp: .now, candidates: makeCandidates()))
  }

  func testCoverChangeUpdatesProjection() throws {
    let store = try QuoteWidgetStore(containerURL: makeTemporaryDirectory())
    let source = makeSource()
    var candidates = makeCandidates()
    candidates[0].thumbnailImage = Data([1, 2, 3])
    try store.activate(source: source)
    try store.replaceQuotes(source: source, cacheTimestamp: .now, candidates: candidates)

    candidates[0].thumbnailImage = Data([4, 5, 6])
    XCTAssertTrue(try store.replaceQuotes(source: source, cacheTimestamp: .now, candidates: candidates))
    XCTAssertEqual(try store.readCandidates().first?.thumbnailImage, Data([4, 5, 6]))
    XCTAssertFalse(try store.replaceQuotes(source: source, cacheTimestamp: .now, candidates: candidates))
  }

  func testEmptyAndUnavailableStatesArePersistedForWidgetMessaging() throws {
    let store = try QuoteWidgetStore(containerURL: makeTemporaryDirectory())
    let source = makeSource()
    try store.activate(source: source)
    try store.replaceQuotes(source: source, cacheTimestamp: .now, candidates: [])

    XCTAssertEqual(try store.readSnapshot().state, .noQuotes)

    try store.invalidate(state: .setupRequired)
    let snapshot = try store.readSnapshot()
    XCTAssertEqual(snapshot.state, .setupRequired)
    XCTAssertTrue(snapshot.candidates.isEmpty)
  }

  private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    temporaryDirectories.append(directory)
    return directory
  }

  private func makeSource(
    identifier: String = "fixture-library",
    generation: UUID = UUID()
  ) -> QuoteWidgetCacheSource {
    QuoteWidgetCacheSource(
      identifier: identifier,
      generation: generation,
      displayName: "Fixture Library"
    )
  }

  private func makeCandidates() -> [QuoteWidgetCandidate] {
    (1 ... 3).map { index in
      QuoteWidgetCandidate(
        noteId: "note-\(index)",
        quoteKey: "quote-\(index)",
        quoteText: "Quote \(index)",
        attributionText: "Book \(index)",
        sourceTitle: "Book \(index)"
      )
    }
  }
}
