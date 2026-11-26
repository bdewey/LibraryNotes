// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation
import KeyValueCRDT
import LibraryNotesCore
import os
import UIKit

public struct NoteDatabaseDocumentSaveError: Error, LocalizedError {
  public let url: URL

  public var errorDescription: String? {
    "The library could not be saved to \(url.lastPathComponent)."
  }
}

@MainActor
struct NoteDatabaseDocumentSaver {
  let saveOperation: (URL, UIDocument.SaveOperation) async -> Bool

  func save(to url: URL, for operation: UIDocument.SaveOperation) async throws {
    guard await saveOperation(url, operation) else {
      throw NoteDatabaseDocumentSaveError(url: url)
    }
  }
}

/// UIKit document wrapper for a Library Notes database.
@MainActor
public final class NoteDatabaseDocumentWrapper: Sendable {
  public convenience init(fileURL: URL, authorDescription: String) async throws {
    try await self.init(fileURL: fileURL, authorDescription: authorDescription, conflictRecoveryDirectory: nil)
  }

  init(fileURL: URL, authorDescription: String, conflictRecoveryDirectory: URL?) async throws {
    _ = try NoteDatabaseSnapshotValidator.validate(url: fileURL)
    let keyValueDocument = try UIKeyValueDocument(
      fileURL: fileURL,
      authorDescription: authorDescription,
      upgrader: .noteDatabaseUpgrader
    )
    guard await keyValueDocument.open(), let keyValueCRDT = keyValueDocument.keyValueCRDT else {
      throw NoteDatabaseError.databaseIsNotOpen
    }
    let documentSaver = NoteDatabaseDocumentSaver { url, operation in
      await keyValueDocument.save(to: url, for: operation)
    }
    self.conflictRecoveryDirectory = conflictRecoveryDirectory
    self.document = keyValueDocument
    self.documentSaver = documentSaver
    self.database = NoteDatabase(
      keyValueCRDT: keyValueCRDT,
      fileURL: fileURL,
      documentActions: NoteDatabaseDocumentActions(
        refresh: {
          try Self.requestUbiquitousDownloadIfNeeded(for: fileURL)
        },
        flush: {
          try await documentSaver.save(to: fileURL, for: .forOverwriting)
        }
      )
    )
    keyValueDocument.delegate = self
  }

  let document: UIKeyValueDocument
  private let conflictRecoveryDirectory: URL?
  private let documentSaver: NoteDatabaseDocumentSaver

  public let database: NoteDatabase

  public var fileURL: URL { document.fileURL }

  public var documentState: UIDocument.State { document.documentState }

  public var hasUnsavedChanges: Bool { document.hasUnsavedChanges }

  public func close() async -> Bool {
    await document.close()
  }

  public func save(to url: URL, for saveOperation: UIDocument.SaveOperation) async throws {
    try await documentSaver.save(to: url, for: saveOperation)
  }

  public func refresh() throws {
    try Self.requestUbiquitousDownloadIfNeeded(for: fileURL)
  }

  public func flush() async throws {
    try await documentSaver.save(to: fileURL, for: .forOverwriting)
  }

  public func merge(other: NoteDatabaseDocumentWrapper) throws {
    try database.merge(other: other.database)
  }

  private static func requestUbiquitousDownloadIfNeeded(for url: URL) throws {
    let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey])
    guard values.isUbiquitousItem == true else { return }
    try FileManager.default.startDownloadingUbiquitousItem(at: url)
  }
}

extension NoteDatabaseDocumentWrapper: UIKeyValueDocumentDelegate {
  public nonisolated func keyValueDocument(_ document: UIKeyValueDocument, willMergeCRDT sourceCRDT: KeyValueDatabase, into destinationCRDT: KeyValueDatabase) {
    do {
      let mergeDirectoryURL = try conflictRecoveryDirectory ?? FileManager.default
        .url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        .appendingPathComponent("merge-attempts", isDirectory: true)
      let containerURL = mergeDirectoryURL.appendingPathComponent("merge-\(UUID().uuidString)", isDirectory: true)
      Logger.shared.info("Making a backup to \(containerURL)")
      try FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
      let inMemoryURL = containerURL.appendingPathComponent("memory.sqlite")
      try destinationCRDT.save(to: inMemoryURL)
      let onDiskURL = containerURL.appendingPathComponent("disk.sqlite")
      try sourceCRDT.save(to: onDiskURL)
    } catch {
      Logger.shared.error("Unexpected error making backup: \(error)")
    }
  }
}
