// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation
import KeyValueCRDT

/// Counts useful content in a native Dogeared library without treating metadata keys as active notes.
public struct NativeLibraryContentSummary: Equatable, Sendable {
  public let activeNoteCount: Int
  public let trashedNoteCount: Int
  public let recordCount: Int

  public var noteCount: Int { activeNoteCount + trashedNoteCount }
}

/// Describes the actual before/after effect of a native CRDT merge.
public struct NativeLibraryMergeReport: Equatable, Sendable {
  public let addedNoteCount: Int
  public let changedNoteCount: Int
  public let removedNoteCount: Int
  public let changedRecordCount: Int
  public let conflictingRecordCount: Int

  public var hasChanges: Bool { changedRecordCount > 0 }
}

public extension NoteDatabase {
  /// Inspects the resolved note metadata and all CRDT records in the library.
  func nativeLibraryContentSummary() throws -> NativeLibraryContentSummary {
    let snapshot = try nativeLibrarySnapshot()
    return snapshot.summary
  }

  /// Merges every CRDT record from `other` and reports the resulting content changes.
  @discardableResult
  func mergeNativeLibrary(other: NoteDatabase) throws -> NativeLibraryMergeReport {
    let before = try nativeLibrarySnapshot()
    try merge(other: other)
    let after = try nativeLibrarySnapshot()

    let beforeNoteIDs = Set(before.noteStates.keys)
    let afterNoteIDs = Set(after.noteStates.keys)
    let commonNoteIDs = beforeNoteIDs.intersection(afterNoteIDs)
    let allRecordKeys = Set(before.records.keys).union(after.records.keys)
    let changedRecordKeys = allRecordKeys.filter { key in
      before.records[key] != after.records[key]
    }
    let changedRecordCount = changedRecordKeys.count
    let changedNotes = Set(changedRecordKeys.map(\.scope)).intersection(commonNoteIDs)

    return NativeLibraryMergeReport(
      addedNoteCount: afterNoteIDs.subtracting(beforeNoteIDs).count,
      changedNoteCount: changedNotes.count,
      removedNoteCount: beforeNoteIDs.subtracting(afterNoteIDs).count,
      changedRecordCount: changedRecordCount,
      conflictingRecordCount: after.records.values.count(where: { $0.count > 1 })
    )
  }
}

private extension NoteDatabase {
  struct NativeLibrarySnapshot {
    enum NoteState: Equatable {
      case active(BookNoteMetadata)
      case trashed(BookNoteMetadata)
    }

    let records: [ScopedKey: [Version]]
    let noteStates: [Note.Identifier: NoteState]

    var summary: NativeLibraryContentSummary {
      NativeLibraryContentSummary(
        activeNoteCount: noteStates.values.count(where: {
          if case .active = $0 { true } else { false }
        }),
        trashedNoteCount: noteStates.values.count(where: {
          if case .trashed = $0 { true } else { false }
        }),
        recordCount: records.count
      )
    }
  }

  func nativeLibrarySnapshot() throws -> NativeLibrarySnapshot {
    let records = try bulkRead { _, _ in true }
    let noteStates = records.reduce(into: [Note.Identifier: NativeLibrarySnapshot.NoteState]()) { result, entry in
      guard entry.key.key == NoteDatabaseKey.metadata.rawValue,
            let metadata = entry.value.resolved(with: .lastWriterWins)?.decodeJSON(BookNoteMetadata.self)
      else {
        return
      }
      if metadata.folder == PredefinedFolder.recentlyDeleted.rawValue {
        result[entry.key.scope] = .trashed(metadata)
      } else {
        result[entry.key.scope] = .active(metadata)
      }
    }
    return NativeLibrarySnapshot(records: records, noteStates: noteStates)
  }
}
