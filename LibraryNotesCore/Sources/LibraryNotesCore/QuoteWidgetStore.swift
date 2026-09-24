// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation
import GRDB

public struct QuoteWidgetCacheSource: Equatable, Sendable {
  public let identifier: String
  public let generation: UUID
  public let displayName: String

  public init(identifier: String, generation: UUID, displayName: String) {
    self.identifier = identifier
    self.generation = generation
    self.displayName = displayName
  }
}

public enum QuoteWidgetCacheState: String, Sendable {
  case ready
  case noQuotes
  case setupRequired
  case libraryUnavailable
}

public struct QuoteWidgetCacheSnapshot: Equatable, Sendable {
  public let state: QuoteWidgetCacheState
  public let sourceLibraryDisplayName: String?
  public let candidates: [QuoteWidgetCandidate]

  public init(
    state: QuoteWidgetCacheState,
    sourceLibraryDisplayName: String?,
    candidates: [QuoteWidgetCandidate]
  ) {
    self.state = state
    self.sourceLibraryDisplayName = sourceLibraryDisplayName
    self.candidates = candidates
  }
}

/// The app-group database that projects the active library for the quote widget.
///
/// This database is intentionally separate from the user's `.libnotes` document.
/// The app refreshes it as a single transaction, while the widget reads only the
/// quote rows needed for its timeline.
public struct QuoteWidgetStore: @unchecked Sendable {
  public static let appGroupIdentifier = "group.org.brians-brain.grail-diary"
  public static let databaseFileName = "QuoteOfTheDay.sqlite"
  public static let preferredLibraryBookmarkDataKey = "preferredLibraryBookmarkData"

  private let fileManager: FileManager
  private let appGroupIdentifier: String
  private let explicitContainerURL: URL?

  public init(
    fileManager: FileManager = .default,
    appGroupIdentifier: String = Self.appGroupIdentifier,
    containerURL: URL? = nil
  ) {
    self.fileManager = fileManager
    self.appGroupIdentifier = appGroupIdentifier
    self.explicitContainerURL = containerURL
  }

  public var databaseURL: URL? {
    containerURL?.appendingPathComponent(Self.databaseFileName, isDirectory: false)
  }

  /// Selects the source allowed to publish this generation's projection.
  ///
  /// Existing candidates and manual selection state survive a new generation of
  /// the same source. Changing sources invalidates both immediately.
  @discardableResult
  public func activate(source: QuoteWidgetCacheSource) throws -> Bool {
    let databaseQueue = try writableDatabaseQueue()
    return try databaseQueue.write { database in
      try createSchema(in: database)
      let metadata = try readMetadata(in: database)
      let isSourceReplacement = metadata.map { $0.sourceIdentifier != source.identifier } ?? false
      if isSourceReplacement {
        try database.execute(sql: "DELETE FROM quoteWidgetCandidate")
        try database.execute(sql: "DELETE FROM quoteWidgetManualAdvance")
      }
      let retainedState = if isSourceReplacement {
        QuoteWidgetCacheState.libraryUnavailable
      } else {
        metadata?.state ?? .libraryUnavailable
      }
      try writeMetadata(
        source: source,
        state: retainedState,
        cacheTimestamp: metadata?.cacheTimestamp ?? .distantPast,
        in: database
      )
      return metadata == nil || isSourceReplacement
    }
  }

  /// Replaces the projection only when `source` is still the activated generation.
  /// Returns whether widget-visible content or state changed.
  @discardableResult
  public func replaceQuotes(
    source: QuoteWidgetCacheSource,
    cacheTimestamp: Date,
    candidates: [QuoteWidgetCandidate],
    calendar: Calendar = .current
  ) throws -> Bool {
    let candidates = canonicalCandidates(candidates)
    let databaseQueue = try writableDatabaseQueue()
    return try databaseQueue.write { database in
      try createSchema(in: database)
      guard let metadata = try readMetadata(in: database),
            metadata.sourceIdentifier == source.identifier,
            metadata.sourceGeneration == source.generation.uuidString
      else {
        throw QuoteWidgetStoreError.stalePublicationGeneration
      }
      let state: QuoteWidgetCacheState = candidates.isEmpty ? .noQuotes : .ready
      let existingCandidates = try readCandidates(in: database, limit: .max)
      try expireManualAdvances(in: database, date: cacheTimestamp, calendar: calendar)
      guard existingCandidates != candidates || metadata.state != state || metadata.sourceLibraryDisplayName != source.displayName else {
        return false
      }
      try writeMetadata(source: source, state: state, cacheTimestamp: cacheTimestamp, in: database)
      try database.execute(sql: "DELETE FROM quoteWidgetCandidate")
      for (sortOrder, candidate) in candidates.enumerated() {
        try insert(candidate, sortOrder: sortOrder, into: database)
      }
      return true
    }
  }

  /// Publishes a non-content state and removes any projection that may belong to
  /// another library or iCloud account.
  public func invalidate(state: QuoteWidgetCacheState) throws {
    precondition(state == .setupRequired || state == .libraryUnavailable)
    let databaseQueue = try writableDatabaseQueue()
    try databaseQueue.write { database in
      try createSchema(in: database)
      try database.execute(sql: "DELETE FROM quoteWidgetCandidate")
      try database.execute(sql: "DELETE FROM quoteWidgetManualAdvance")
      try writeMetadata(source: nil, state: state, cacheTimestamp: .now, in: database)
    }
  }

  public func readSnapshot() throws -> QuoteWidgetCacheSnapshot {
    let databaseQueue = try readableDatabaseQueue()
    return try databaseQueue.read { database in
      let metadata = try readMetadata(in: database)
      guard let metadata else { throw QuoteWidgetStoreError.missingQuoteData }
      return try QuoteWidgetCacheSnapshot(
        state: metadata.state,
        sourceLibraryDisplayName: metadata.sourceLibraryDisplayName,
        candidates: readCandidates(in: database, limit: .max)
      )
    }
  }

  public func readCandidates(limit: Int) throws -> [QuoteWidgetCandidate] {
    guard limit > 0 else { return [] }
    let databaseQueue = try readableDatabaseQueue()
    return try databaseQueue.read { database in
      try validateSchema(in: database)
      return try readCandidates(in: database, limit: limit)
    }
  }

  /// Reads the complete quote pool used to build a deterministic shuffle order.
  public func readCandidates() throws -> [QuoteWidgetCandidate] {
    try readCandidates(limit: .max)
  }

  /// Returns the number of manually requested quotes for the interval containing `date`.
  public func manualAdvanceCount(
    widgetIdentifier: String,
    schedule: QuoteWidgetRotationSchedule,
    date: Date,
    calendar: Calendar = .current
  ) throws -> Int {
    guard let databaseURL else {
      throw QuoteWidgetStoreError.missingAppGroupContainer(appGroupIdentifier)
    }
    guard fileManager.fileExists(atPath: databaseURL.path) else {
      throw QuoteWidgetStoreError.missingDatabase(databaseURL)
    }
    let slotIdentifier = schedule.slotIdentifier(for: date, calendar: calendar)
    let databaseQueue = try DatabaseQueue(path: databaseURL.path, configuration: readOnlyConfiguration)
    return try databaseQueue.read { database in
      try validateSchema(in: database)
      return try Int.fetchOne(
        database,
        sql: """
        SELECT advanceCount
        FROM quoteWidgetManualAdvance
        WHERE widgetIdentifier = ? AND schedule = ? AND slotIdentifier = ?
        """,
        arguments: [widgetIdentifier, schedule.rawValue, slotIdentifier]
      ) ?? 0
    }
  }

  /// Advances to the next quote for the interval containing `date`.
  @discardableResult
  public func advanceManualSelection(
    widgetIdentifier: String,
    schedule: QuoteWidgetRotationSchedule,
    date: Date,
    calendar: Calendar = .current
  ) throws -> Int {
    guard let databaseURL else {
      throw QuoteWidgetStoreError.missingAppGroupContainer(appGroupIdentifier)
    }
    guard fileManager.fileExists(atPath: databaseURL.path) else {
      throw QuoteWidgetStoreError.missingDatabase(databaseURL)
    }
    let slotIdentifier = schedule.slotIdentifier(for: date, calendar: calendar)
    let databaseQueue = try DatabaseQueue(path: databaseURL.path)
    return try databaseQueue.write { database in
      try createSchema(in: database)
      try validateSchema(in: database)
      try database.execute(
        sql: """
        INSERT INTO quoteWidgetManualAdvance (widgetIdentifier, schedule, slotIdentifier, advanceCount)
        VALUES (?, ?, ?, 1)
        ON CONFLICT (widgetIdentifier, schedule, slotIdentifier)
        DO UPDATE SET advanceCount = advanceCount + 1
        """,
        arguments: [widgetIdentifier, schedule.rawValue, slotIdentifier]
      )
      return try Int.fetchOne(
        database,
        sql: """
        SELECT advanceCount
        FROM quoteWidgetManualAdvance
        WHERE widgetIdentifier = ? AND schedule = ? AND slotIdentifier = ?
        """,
        arguments: [widgetIdentifier, schedule.rawValue, slotIdentifier]
      ) ?? 0
    }
  }

  /// Reads the former preferred-library bookmark as a first-run adoption hint.
  public func preferredLibraryBookmarkData() throws -> Data {
    guard let userDefaults = UserDefaults(suiteName: appGroupIdentifier) else {
      throw QuoteWidgetStoreError.missingAppGroupUserDefaults(appGroupIdentifier)
    }
    guard let bookmarkData = userDefaults.data(forKey: Self.preferredLibraryBookmarkDataKey) else {
      throw QuoteWidgetStoreError.missingPreferredLibraryBookmark
    }
    return bookmarkData
  }

  private var containerURL: URL? {
    explicitContainerURL ?? fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
  }

  private var readOnlyConfiguration: Configuration {
    var configuration = Configuration()
    configuration.readonly = true
    return configuration
  }

  private func writableDatabaseQueue() throws -> DatabaseQueue {
    guard let databaseURL else {
      throw QuoteWidgetStoreError.missingAppGroupContainer(appGroupIdentifier)
    }
    try fileManager.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    return try DatabaseQueue(path: databaseURL.path)
  }

  private func readableDatabaseQueue() throws -> DatabaseQueue {
    guard let databaseURL else {
      throw QuoteWidgetStoreError.missingAppGroupContainer(appGroupIdentifier)
    }
    guard fileManager.fileExists(atPath: databaseURL.path) else {
      throw QuoteWidgetStoreError.missingDatabase(databaseURL)
    }
    return try DatabaseQueue(path: databaseURL.path, configuration: readOnlyConfiguration)
  }

  private func createSchema(in database: Database) throws {
    try database.execute(sql: """
    CREATE TABLE IF NOT EXISTS quoteWidgetMetadata (
      schemaVersion INTEGER NOT NULL,
      sourceLibraryDisplayName TEXT NOT NULL,
      cacheTimestamp REAL NOT NULL,
      sourceIdentifier TEXT,
      sourceGeneration TEXT,
      cacheState TEXT NOT NULL DEFAULT 'ready'
    )
    """)
    try migrateMetadataSchema(in: database)
    try database.execute(sql: """
    CREATE TABLE IF NOT EXISTS quoteWidgetCandidate (
      noteId TEXT NOT NULL,
      quoteKey TEXT NOT NULL,
      quoteText TEXT NOT NULL,
      attributionText TEXT NOT NULL,
      sourceTitle TEXT NOT NULL,
      thumbnailImage BLOB,
      selectedText TEXT NOT NULL,
      tags BLOB NOT NULL,
      sortOrder INTEGER NOT NULL,
      PRIMARY KEY (noteId, quoteKey)
    )
    """)
    try migrateManualAdvanceSchema(in: database)
  }

  private func migrateMetadataSchema(in database: Database) throws {
    let columnNames = try Row.fetchAll(database, sql: "PRAGMA table_info(quoteWidgetMetadata)")
      .map { row in row["name"] as String }
    if !columnNames.contains("sourceIdentifier") {
      try database.execute(sql: "ALTER TABLE quoteWidgetMetadata ADD COLUMN sourceIdentifier TEXT")
    }
    if !columnNames.contains("sourceGeneration") {
      try database.execute(sql: "ALTER TABLE quoteWidgetMetadata ADD COLUMN sourceGeneration TEXT")
    }
    if !columnNames.contains("cacheState") {
      try database.execute(sql: "ALTER TABLE quoteWidgetMetadata ADD COLUMN cacheState TEXT NOT NULL DEFAULT 'ready'")
    }
  }

  private func migrateManualAdvanceSchema(in database: Database) throws {
    let columnNames = try Row.fetchAll(database, sql: "PRAGMA table_info(quoteWidgetManualAdvance)")
      .map { row in row["name"] as String }
    if !columnNames.isEmpty, !columnNames.contains("widgetIdentifier") {
      try database.execute(sql: "DROP TABLE quoteWidgetManualAdvance")
    }
    try database.execute(sql: """
    CREATE TABLE IF NOT EXISTS quoteWidgetManualAdvance (
      widgetIdentifier TEXT NOT NULL,
      schedule TEXT NOT NULL,
      slotIdentifier TEXT NOT NULL,
      advanceCount INTEGER NOT NULL,
      PRIMARY KEY (widgetIdentifier, schedule, slotIdentifier)
    )
    """)
  }

  private func validateSchema(in database: Database) throws {
    let metadata = try Row.fetchOne(
      database,
      sql: "SELECT schemaVersion FROM quoteWidgetMetadata LIMIT 1"
    )
    guard let metadata else {
      throw QuoteWidgetStoreError.missingQuoteData
    }
    let schemaVersion: Int = metadata["schemaVersion"]
    guard QuoteWidgetDatabaseSchema.supportedVersions.contains(schemaVersion) else {
      throw QuoteWidgetStoreError.unsupportedSchemaVersion(schemaVersion)
    }
  }

  private struct Metadata {
    let sourceLibraryDisplayName: String?
    let cacheTimestamp: Date
    let sourceIdentifier: String?
    let sourceGeneration: String?
    let state: QuoteWidgetCacheState
  }

  private func readMetadata(in database: Database) throws -> Metadata? {
    guard try database.tableExists("quoteWidgetMetadata") else { return nil }
    let columns = try Row.fetchAll(database, sql: "PRAGMA table_info(quoteWidgetMetadata)")
      .map { row in row["name"] as String }
    guard let row = try Row.fetchOne(database, sql: "SELECT * FROM quoteWidgetMetadata LIMIT 1") else { return nil }
    let schemaVersion: Int = row["schemaVersion"]
    guard QuoteWidgetDatabaseSchema.supportedVersions.contains(schemaVersion) else {
      throw QuoteWidgetStoreError.unsupportedSchemaVersion(schemaVersion)
    }
    let state = columns.contains("cacheState")
      ? QuoteWidgetCacheState(rawValue: row["cacheState"] as String) ?? .libraryUnavailable
      : .ready
    return Metadata(
      sourceLibraryDisplayName: row["sourceLibraryDisplayName"],
      cacheTimestamp: row["cacheTimestamp"],
      sourceIdentifier: columns.contains("sourceIdentifier") ? row["sourceIdentifier"] : nil,
      sourceGeneration: columns.contains("sourceGeneration") ? row["sourceGeneration"] : nil,
      state: state
    )
  }

  private func writeMetadata(
    source: QuoteWidgetCacheSource?,
    state: QuoteWidgetCacheState,
    cacheTimestamp: Date,
    in database: Database
  ) throws {
    try database.execute(sql: "DELETE FROM quoteWidgetMetadata")
    try database.execute(
      sql: """
      INSERT INTO quoteWidgetMetadata
      (schemaVersion, sourceLibraryDisplayName, cacheTimestamp, sourceIdentifier, sourceGeneration, cacheState)
      VALUES (?, ?, ?, ?, ?, ?)
      """,
      arguments: [
        QuoteWidgetDatabaseSchema.currentVersion,
        source?.displayName ?? "Dogeared",
        cacheTimestamp,
        source?.identifier,
        source?.generation.uuidString,
        state.rawValue,
      ]
    )
  }

  private func readCandidates(in database: Database, limit: Int) throws -> [QuoteWidgetCandidate] {
    let rows = try Row.fetchAll(
      database,
      sql: """
      SELECT noteId, quoteKey, quoteText, attributionText, sourceTitle, thumbnailImage, selectedText, tags
      FROM quoteWidgetCandidate
      ORDER BY thumbnailImage IS NULL, sortOrder
      LIMIT ?
      """,
      arguments: [limit]
    )
    return try rows.map(QuoteWidgetCandidate.init(row:))
  }

  private func canonicalCandidates(_ candidates: [QuoteWidgetCandidate]) -> [QuoteWidgetCandidate] {
    candidates.sorted { lhs, rhs in
      if (lhs.thumbnailImage != nil) != (rhs.thumbnailImage != nil) {
        return lhs.thumbnailImage != nil
      }
      return (lhs.noteId, lhs.quoteKey) < (rhs.noteId, rhs.quoteKey)
    }
  }

  private func expireManualAdvances(in database: Database, date: Date, calendar: Calendar) throws {
    for schedule in [QuoteWidgetRotationSchedule.daily, .hourly] {
      try database.execute(
        sql: "DELETE FROM quoteWidgetManualAdvance WHERE schedule = ? AND slotIdentifier != ?",
        arguments: [schedule.rawValue, schedule.slotIdentifier(for: date, calendar: calendar)]
      )
    }
  }

  private func insert(_ candidate: QuoteWidgetCandidate, sortOrder: Int, into database: Database) throws {
    let tags = try JSONEncoder().encode(candidate.tags)
    let arguments: [(any DatabaseValueConvertible)?] = [
      candidate.noteId,
      candidate.quoteKey,
      candidate.quoteText,
      candidate.attributionText,
      candidate.sourceTitle,
      candidate.thumbnailImage,
      candidate.selectedText,
      tags,
      sortOrder,
    ]
    try database.execute(
      sql: """
      INSERT INTO quoteWidgetCandidate
      (noteId, quoteKey, quoteText, attributionText, sourceTitle, thumbnailImage, selectedText, tags, sortOrder)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      """,
      arguments: StatementArguments(arguments)
    )
  }
}

private enum QuoteWidgetDatabaseSchema {
  static let currentVersion = 4
  static let supportedVersions = 1 ... currentVersion
}

private extension QuoteWidgetCandidate {
  init(row: Row) throws {
    let tagsData: Data = row["tags"]
    try self.init(
      noteId: row["noteId"],
      quoteKey: row["quoteKey"],
      quoteText: row["quoteText"],
      attributionText: row["attributionText"],
      sourceTitle: row["sourceTitle"],
      thumbnailImage: row["thumbnailImage"],
      selectedText: row["selectedText"],
      tags: JSONDecoder().decode([String].self, from: tagsData)
    )
  }
}

public enum QuoteWidgetStoreError: LocalizedError, Equatable {
  case missingAppGroupContainer(String)
  case missingAppGroupUserDefaults(String)
  case missingDatabase(URL)
  case missingQuoteData
  case missingPreferredLibraryBookmark
  case stalePublicationGeneration
  case unsupportedSchemaVersion(Int)

  public var errorDescription: String? {
    switch self {
    case .missingAppGroupContainer(let identifier):
      "Could not find the app group container for \(identifier)."
    case .missingAppGroupUserDefaults(let identifier):
      "Could not open app group defaults for \(identifier)."
    case .missingDatabase(let url):
      "Could not find the quote widget database at \(url.path)."
    case .missingQuoteData:
      "The quote widget database does not contain any published quotes."
    case .missingPreferredLibraryBookmark:
      "No preferred library bookmark has been saved."
    case .stalePublicationGeneration:
      "A newer library session replaced this widget publication."
    case .unsupportedSchemaVersion(let version):
      "Quote widget database schema version \(version) is not supported."
    }
  }
}
