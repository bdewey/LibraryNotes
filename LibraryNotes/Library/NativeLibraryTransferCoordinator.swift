// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation
import LibraryNotesCore
import UIKit

struct LibraryEditorRecoveryDraft: Codable, Equatable {
  let noteIdentifier: String
  let markdown: String
}

struct NativeLibraryImportPreparation {
  let id: UUID
  let sourceURL: URL
  let sourceDisplayName: String
  let destinationDisplayName: String
  let sourceSummary: NativeLibraryContentSummary

  fileprivate let stagingDirectoryURL: URL
  fileprivate let stagedSourceURL: URL
}

@MainActor
extension UIApplication {
  func pendingLibraryEditorDrafts(for database: NoteDatabase) -> [LibraryEditorRecoveryDraft] {
    var visited = Set<ObjectIdentifier>()
    var drafts: [LibraryEditorRecoveryDraft] = []
    for case let scene as UIWindowScene in connectedScenes {
      for window in scene.windows {
        collectPendingLibraryEditorDrafts(
          in: window.rootViewController,
          database: database,
          visited: &visited,
          drafts: &drafts
        )
      }
    }
    return drafts
  }

  /// Commits pending editor buffers and partial study results before replacing the active library.
  func commitPendingLibraryState(for database: NoteDatabase) throws {
    try commitPendingLibraryEdits(for: database)
    var visited = Set<ObjectIdentifier>()
    for case let scene as UIWindowScene in connectedScenes {
      for window in scene.windows {
        try commitPendingStudyResults(
          in: window.rootViewController,
          database: database,
          visited: &visited
        )
      }
    }
  }

  /// Commits pending text buffers in every connected window that uses `database`.
  func commitPendingLibraryEdits(for database: NoteDatabase) throws {
    var visited = Set<ObjectIdentifier>()
    for case let scene as UIWindowScene in connectedScenes {
      for window in scene.windows {
        try commitPendingLibraryEdits(
          in: window.rootViewController,
          database: database,
          visited: &visited
        )
      }
    }
  }

  private func commitPendingLibraryEdits(
    in viewController: UIViewController?,
    database: NoteDatabase,
    visited: inout Set<ObjectIdentifier>
  ) throws {
    guard let viewController else { return }
    let identifier = ObjectIdentifier(viewController)
    guard visited.insert(identifier).inserted else { return }

    if let editor = viewController as? SavingTextEditViewController,
       editor.pendingEditDatabase === database
    {
      try editor.commitPendingEdits()
    }
    try commitPendingLibraryEdits(
      in: viewController.presentedViewController,
      database: database,
      visited: &visited
    )
    for child in viewController.children {
      try commitPendingLibraryEdits(in: child, database: database, visited: &visited)
    }
  }

  private func commitPendingStudyResults(
    in viewController: UIViewController?,
    database: NoteDatabase,
    visited: inout Set<ObjectIdentifier>
  ) throws {
    guard let viewController else { return }
    let identifier = ObjectIdentifier(viewController)
    guard visited.insert(identifier).inserted else { return }

    if let studyRoute = viewController as? LibraryStudyRouteViewController,
       studyRoute.database === database
    {
      try studyRoute.commitPendingResultsForLibraryTransition()
    }
    try commitPendingStudyResults(
      in: viewController.presentedViewController,
      database: database,
      visited: &visited
    )
    for child in viewController.children {
      try commitPendingStudyResults(in: child, database: database, visited: &visited)
    }
  }

  private func collectPendingLibraryEditorDrafts(
    in viewController: UIViewController?,
    database: NoteDatabase,
    visited: inout Set<ObjectIdentifier>,
    drafts: inout [LibraryEditorRecoveryDraft]
  ) {
    guard let viewController else { return }
    let identifier = ObjectIdentifier(viewController)
    guard visited.insert(identifier).inserted else { return }

    if let editor = viewController as? SavingTextEditViewController,
       editor.pendingEditDatabase === database,
       let draft = editor.pendingRecoveryDraft
    {
      drafts.append(draft)
    }
    collectPendingLibraryEditorDrafts(
      in: viewController.presentedViewController,
      database: database,
      visited: &visited,
      drafts: &drafts
    )
    for child in viewController.children {
      collectPendingLibraryEditorDrafts(
        in: child,
        database: database,
        visited: &visited,
        drafts: &drafts
      )
    }
  }
}

struct NativeLibraryImportResult {
  let sourceDisplayName: String
  let report: NativeLibraryMergeReport
  let recoverySnapshotURL: URL
}

struct NativeLibraryImportNotSavedError: Error, LocalizedError {
  let sourceDisplayName: String
  let recoverySnapshotURL: URL
  let underlyingError: any Error

  var errorDescription: String? {
    "The changes from \(sourceDisplayName) are in memory but are not yet saved. You can retry the save without importing again."
  }
}

enum NativeLibraryTransferError: Error, LocalizedError {
  case alreadyUsingLibrary
  case operationInProgress
  case pendingSaveRequiresRetry
  case unresolvedSourceVersionUnavailable
  case noPendingSave

  var errorDescription: String? {
    switch self {
    case .alreadyUsingLibrary:
      "Already using this library."
    case .operationInProgress:
      "Another library import or export is already in progress."
    case .pendingSaveRequiresRetry:
      "Finish retrying the unsaved library import before starting another import or export."
    case .unresolvedSourceVersionUnavailable:
      "A conflicting version of the source library could not be read. Resolve the file conflict and try again."
    case .noPendingSave:
      "There is no unsaved library import to retry."
    }
  }
}

/// Coordinates isolated native-library snapshots, CRDT merges, recovery copies, and full exports.
@MainActor
final class NativeLibraryTransferCoordinator {
  typealias CommitPendingEdits = @MainActor () throws -> Void

  init(
    database: NoteDatabase,
    recoveryRootURL: URL? = nil,
    exportRootURL: URL? = nil,
    commitPendingEdits: @escaping CommitPendingEdits = {},
    fileManager: FileManager = .default,
    sourceSnapshotter: NativeLibrarySourceSnapshotter? = nil
  ) {
    self.database = database
    self.commitPendingEdits = commitPendingEdits
    self.fileManager = fileManager
    self.recoveryRootURL = recoveryRootURL ?? Self.defaultRecoveryRootURL(fileManager: fileManager)
    self.exportRootURL = exportRootURL ?? fileManager.temporaryDirectory
      .appendingPathComponent("Dogeared Library Exports", isDirectory: true)
    self.sourceSnapshotter = sourceSnapshotter ?? NativeLibrarySourceSnapshotter(fileManager: fileManager)
  }

  private struct PendingSave {
    let preparation: NativeLibraryImportPreparation
    let result: NativeLibraryImportResult
  }

  private struct WeakDatabase {
    weak var value: NoteDatabase?
  }

  private let database: NoteDatabase
  private let commitPendingEdits: CommitPendingEdits
  private let fileManager: FileManager
  private let recoveryRootURL: URL
  private let exportRootURL: URL
  private let sourceSnapshotter: NativeLibrarySourceSnapshotter
  private var isPerformingCommit = false
  private var pendingSave: PendingSave?
  private static var activeDatabaseIdentifiers = Set<ObjectIdentifier>()
  private static var pendingSaveDatabases: [ObjectIdentifier: WeakDatabase] = [:]

  var hasPendingSave: Bool { pendingSave != nil }

  func prepareImport(from sourceURL: URL) throws -> NativeLibraryImportPreparation {
    guard !refersToSameFile(sourceURL, database.fileURL) else {
      throw NativeLibraryTransferError.alreadyUsingLibrary
    }

    let id = UUID()
    let stagingDirectoryURL = recoveryRootURL
      .appendingPathComponent("Staging", isDirectory: true)
      .appendingPathComponent(id.uuidString, isDirectory: true)
    try fileManager.createDirectory(at: stagingDirectoryURL, withIntermediateDirectories: true)

    do {
      let stagedSourceURL = try sourceSnapshotter.captureSourceAndConflicts(
        sourceURL,
        in: stagingDirectoryURL
      )
      let summary = try NoteDatabase(
        fileURL: stagedSourceURL,
        authorDescription: "Native import inspection",
        coordinatesFileAccess: false
      ).nativeLibraryContentSummary()
      return NativeLibraryImportPreparation(
        id: id,
        sourceURL: sourceURL,
        sourceDisplayName: sourceURL.lastPathComponent,
        destinationDisplayName: database.fileURL.lastPathComponent,
        sourceSummary: summary,
        stagingDirectoryURL: stagingDirectoryURL,
        stagedSourceURL: stagedSourceURL
      )
    } catch {
      try? fileManager.removeItem(at: stagingDirectoryURL)
      throw error
    }
  }

  func cancel(_ preparation: NativeLibraryImportPreparation) {
    try? fileManager.removeItem(at: preparation.stagingDirectoryURL)
  }

  func commit(_ preparation: NativeLibraryImportPreparation) async throws -> NativeLibraryImportResult {
    guard !isPerformingCommit else {
      throw NativeLibraryTransferError.operationInProgress
    }
    guard pendingSave == nil else {
      throw NativeLibraryTransferError.pendingSaveRequiresRetry
    }
    try beginExclusiveOperation()
    defer { endExclusiveOperation() }

    try commitPendingEdits()
    let operationDirectoryURL = recoveryRootURL
      .appendingPathComponent("Imports", isDirectory: true)
      .appendingPathComponent(preparation.id.uuidString, isDirectory: true)
    try fileManager.createDirectory(at: operationDirectoryURL, withIntermediateDirectories: true)
    let recoverySnapshotURL = operationDirectoryURL.appendingPathComponent("destination-before.libnotes")
    let retainedSourceURL = operationDirectoryURL.appendingPathComponent("source.libnotes")

    if fileManager.fileExists(atPath: recoverySnapshotURL.path) {
      try fileManager.removeItem(at: recoverySnapshotURL)
    }
    try writeDatabaseSnapshot(to: recoverySnapshotURL)
    _ = try NoteDatabaseSnapshotValidator.validate(url: recoverySnapshotURL)
    if fileManager.fileExists(atPath: retainedSourceURL.path) {
      try fileManager.removeItem(at: retainedSourceURL)
    }
    try fileManager.copyItem(at: preparation.stagedSourceURL, to: retainedSourceURL)

    let sourceDatabase = try NoteDatabase(
      fileURL: retainedSourceURL,
      authorDescription: "Native import",
      coordinatesFileAccess: false
    )
    let report = try database.mergeNativeLibrary(other: sourceDatabase)
    let result = NativeLibraryImportResult(
      sourceDisplayName: preparation.sourceDisplayName,
      report: report,
      recoverySnapshotURL: recoverySnapshotURL
    )

    do {
      try await database.flush()
      _ = try NoteDatabaseSnapshotValidator.validate(url: database.fileURL)
      pendingSave = nil
      Self.pendingSaveDatabases[ObjectIdentifier(database)] = nil
      finishSuccessfulImport(preparation)
      return result
    } catch {
      pendingSave = PendingSave(preparation: preparation, result: result)
      Self.pendingSaveDatabases[ObjectIdentifier(database)] = WeakDatabase(value: database)
      throw NativeLibraryImportNotSavedError(
        sourceDisplayName: preparation.sourceDisplayName,
        recoverySnapshotURL: recoverySnapshotURL,
        underlyingError: error
      )
    }
  }

  /// Retries only the destination save after a merge succeeded in memory.
  func retryPendingSave() async throws -> NativeLibraryImportResult {
    guard !isPerformingCommit else {
      throw NativeLibraryTransferError.operationInProgress
    }
    guard let pendingSave else {
      throw NativeLibraryTransferError.noPendingSave
    }
    try beginExclusiveOperation()
    defer { endExclusiveOperation() }

    do {
      try await database.flush()
      _ = try NoteDatabaseSnapshotValidator.validate(url: database.fileURL)
      self.pendingSave = nil
      Self.pendingSaveDatabases[ObjectIdentifier(database)] = nil
      finishSuccessfulImport(pendingSave.preparation)
      return pendingSave.result
    } catch {
      throw NativeLibraryImportNotSavedError(
        sourceDisplayName: pendingSave.preparation.sourceDisplayName,
        recoverySnapshotURL: pendingSave.result.recoverySnapshotURL,
        underlyingError: error
      )
    }
  }

  /// Saves and validates a private, complete database snapshot suitable for document export.
  func exportLibrary() async throws -> URL {
    guard !isPerformingCommit else {
      throw NativeLibraryTransferError.operationInProgress
    }
    guard pendingSave == nil else {
      throw NativeLibraryTransferError.pendingSaveRequiresRetry
    }
    try beginExclusiveOperation()
    defer { endExclusiveOperation() }

    try commitPendingEdits()
    try await database.flush()
    let exportDirectoryURL = exportRootURL
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fileManager.createDirectory(at: exportDirectoryURL, withIntermediateDirectories: true)
    let exportURL = exportDirectoryURL.appendingPathComponent("dogeared.libnotes")
    try writeDatabaseSnapshot(to: exportURL)
    _ = try NoteDatabaseSnapshotValidator.validate(url: exportURL)
    return exportURL
  }

  /// KeyValueCRDT's current `VACUUM INTO` implementation does not escape apostrophes in paths.
  /// Snapshot to a private safe name first, then copy the completed SQLite file to its user-visible path.
  private func writeDatabaseSnapshot(to destinationURL: URL) throws {
    let safeDirectoryURL = fileManager.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fileManager.createDirectory(at: safeDirectoryURL, withIntermediateDirectories: false)
    defer { try? fileManager.removeItem(at: safeDirectoryURL) }
    let safeURL = safeDirectoryURL.appendingPathComponent("snapshot.libnotes")
    try database.save(to: safeURL)
    try fileManager.copyItem(at: safeURL, to: destinationURL)
  }

  static func beginExclusiveOperation(for database: NoteDatabase) throws {
    let identifier = ObjectIdentifier(database)
    guard activeDatabaseIdentifiers.insert(identifier).inserted else {
      throw NativeLibraryTransferError.operationInProgress
    }
  }

  static func endExclusiveOperation(for database: NoteDatabase) {
    activeDatabaseIdentifiers.remove(ObjectIdentifier(database))
  }

  static func blocksWidgetPublication(for database: NoteDatabase) -> Bool {
    let identifier = ObjectIdentifier(database)
    pendingSaveDatabases = pendingSaveDatabases.filter { $0.value.value != nil }
    return activeDatabaseIdentifiers.contains(identifier) || pendingSaveDatabases[identifier]?.value != nil
  }

  private func beginExclusiveOperation() throws {
    try Self.beginExclusiveOperation(for: database)
    isPerformingCommit = true
  }

  private func endExclusiveOperation() {
    isPerformingCommit = false
    Self.endExclusiveOperation(for: database)
  }

  private func refersToSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
    if lhs.standardizedFileURL == rhs.standardizedFileURL {
      return true
    }
    let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
    guard let lhsIdentifier = try? lhs.resourceValues(forKeys: keys).fileResourceIdentifier as? NSObject,
          let rhsIdentifier = try? rhs.resourceValues(forKeys: keys).fileResourceIdentifier as? NSObject
    else {
      return false
    }
    return lhsIdentifier.isEqual(rhsIdentifier)
  }

  private func finishSuccessfulImport(_ preparation: NativeLibraryImportPreparation) {
    let completionMarkerURL = recoveryRootURL
      .appendingPathComponent("Imports", isDirectory: true)
      .appendingPathComponent(preparation.id.uuidString, isDirectory: true)
      .appendingPathComponent(".completed")
    fileManager.createFile(atPath: completionMarkerURL.path, contents: Data())
    try? fileManager.removeItem(at: preparation.stagingDirectoryURL)
    trimCompletedRecoverySnapshots()
  }

  private func trimCompletedRecoverySnapshots() {
    let importsURL = recoveryRootURL.appendingPathComponent("Imports", isDirectory: true)
    guard let directories = try? fileManager.contentsOfDirectory(
      at: importsURL,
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

  static func defaultRecoveryRootURL(fileManager: FileManager) -> URL {
    let applicationSupportURL = (try? fileManager.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true
    )) ?? fileManager.temporaryDirectory
    return applicationSupportURL
      .appendingPathComponent("Library", isDirectory: true)
      .appendingPathComponent("Recovery", isDirectory: true)
  }
}

/// Creates private, coordinated, validated source snapshots for import and initial adoption.
@MainActor
final class NativeLibrarySourceSnapshotter {
  typealias ConflictVersionURLs = (URL) -> [URL]

  init(
    fileManager: FileManager = .default,
    conflictVersionURLs: @escaping ConflictVersionURLs = {
      (NSFileVersion.unresolvedConflictVersionsOfItem(at: $0) ?? []).map(\.url)
    }
  ) {
    self.fileManager = fileManager
    self.conflictVersionURLs = conflictVersionURLs
  }

  private let fileManager: FileManager
  private let conflictVersionURLs: ConflictVersionURLs

  func captureSourceAndConflicts(_ sourceURL: URL, in directoryURL: URL) throws -> URL {
    let didAccessSecurityScopedResource = sourceURL.startAccessingSecurityScopedResource()
    defer {
      if didAccessSecurityScopedResource {
        sourceURL.stopAccessingSecurityScopedResource()
      }
    }

    let primaryURL = directoryURL.appendingPathComponent("source.libnotes")
    try coordinatedCopy(from: sourceURL, to: primaryURL)
    _ = try NoteDatabaseSnapshotValidator.validate(url: primaryURL)

    let conflictURLs = conflictVersionURLs(sourceURL)
    guard !conflictURLs.isEmpty else { return primaryURL }

    let stagedDatabase = try NoteDatabase(
      fileURL: primaryURL,
      authorDescription: "Native import conflict staging",
      coordinatesFileAccess: false
    )
    for (index, conflictURL) in conflictURLs.enumerated() {
      let stagedConflictURL = directoryURL.appendingPathComponent("conflict-\(index).libnotes")
      try coordinatedCopy(from: conflictURL, to: stagedConflictURL)
      _ = try NoteDatabaseSnapshotValidator.validate(url: stagedConflictURL)
      let conflictDatabase = try NoteDatabase(
        fileURL: stagedConflictURL,
        authorDescription: "Native import conflict",
        coordinatesFileAccess: false
      )
      try stagedDatabase.merge(other: conflictDatabase)
    }
    return primaryURL
  }

  private func coordinatedCopy(from sourceURL: URL, to destinationURL: URL) throws {
    let coordinator = NSFileCoordinator(filePresenter: nil)
    var coordinationError: NSError?
    var copyError: (any Error)?
    coordinator.coordinate(readingItemAt: sourceURL, options: .withoutChanges, error: &coordinationError) { coordinatedURL in
      do {
        try fileManager.copyItem(at: coordinatedURL, to: destinationURL)
      } catch {
        copyError = error
      }
    }
    if let coordinationError { throw coordinationError }
    if let copyError { throw copyError }
  }
}
