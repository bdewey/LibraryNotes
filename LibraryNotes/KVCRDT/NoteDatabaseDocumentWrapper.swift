// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation
import KeyValueCRDT
import LibraryNotesCore
import os
import UIKit

extension Logger {
  static let documentIO = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "DocumentIO")
}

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
    Logger.documentIO.info("Validating library snapshot file=\(fileURL.path, privacy: .private)")
    do {
      _ = try NoteDatabaseSnapshotValidator.validate(url: fileURL)
    } catch {
      Logger.documentIO.error("Library snapshot validation failed file=\(fileURL.path, privacy: .private) error=\(String(describing: error), privacy: .private)")
      throw error
    }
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
          try Self.requestUbiquitousDownloadIfNeeded(for: fileURL, document: keyValueDocument)
        },
        flush: {
          Logger.documentIO.info("App requested library flush dirty=\(keyValueDocument.hasUnsavedChanges)")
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
    try Self.requestUbiquitousDownloadIfNeeded(for: fileURL, document: document)
  }

  public func flush() async throws {
    try await documentSaver.save(to: fileURL, for: .forOverwriting)
  }

  public func merge(other: NoteDatabaseDocumentWrapper) throws {
    try database.merge(other: other.database)
  }

  private static func requestUbiquitousDownloadIfNeeded(for url: URL, document: UIKeyValueDocument) throws {
    do {
      let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey])
      guard values.isUbiquitousItem == true else {
        Logger.documentIO.info("iCloud refresh skipped for local file=\(url.path, privacy: .private)")
        return
      }

      let requestID = UUID().uuidString
      logRefreshMetadata(phase: "before request", requestID: requestID, url: url, document: document)
      try FileManager.default.startDownloadingUbiquitousItem(at: url)
      Logger.documentIO.info("iCloud refresh request accepted request=\(requestID, privacy: .public) file=\(url.path, privacy: .private)")
      document.checkForExternalChanges()
      Task { @MainActor [weak document] in
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled, let document, !document.documentState.contains(.closed), document.fileURL == url else { return }
        logRefreshMetadata(phase: "2s after request", requestID: requestID, url: url, document: document)
      }
    } catch {
      let nsError = error as NSError
      Logger.documentIO.error("iCloud refresh failed file=\(url.path, privacy: .private) domain=\(nsError.domain, privacy: .public) code=\(nsError.code) error=\(nsError.localizedDescription, privacy: .private)")
      throw error
    }
  }

  private static func logRefreshMetadata(phase: String, requestID: String, url: URL, document: UIKeyValueDocument) {
    // Use a fresh URL so the second sample does not reuse cached resource values.
    let freshURL = URL(fileURLWithPath: url.path)
    do {
      let values = try freshURL.resourceValues(forKeys: [
        .contentModificationDateKey, .fileSizeKey,
        .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
        .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey,
        .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemDownloadingErrorKey, .ubiquitousItemUploadingErrorKey,
      ])
      let diskModified = values.contentModificationDate?.timeIntervalSince1970.description ?? "unknown"
      let documentModified = document.fileModificationDate?.timeIntervalSince1970.description ?? "unknown"
      let bytes = values.fileSize.map(String.init) ?? "unknown"
      let downloadStatus = values.ubiquitousItemDownloadingStatus?.rawValue ?? "unknown"
      let isDownloading = values.ubiquitousItemIsDownloading.map(String.init) ?? "unknown"
      let isUploaded = values.ubiquitousItemIsUploaded.map(String.init) ?? "unknown"
      let isUploading = values.ubiquitousItemIsUploading.map(String.init) ?? "unknown"
      let hasConflicts = values.ubiquitousItemHasUnresolvedConflicts.map(String.init) ?? "unknown"
      Logger.documentIO.info("iCloud refresh metadata request=\(requestID, privacy: .public) phase=\(phase, privacy: .public) diskModified=\(diskModified, privacy: .public) documentModified=\(documentModified, privacy: .public) bytes=\(bytes, privacy: .public) dirty=\(document.hasUnsavedChanges) file=\(url.path, privacy: .private)")
      Logger.documentIO.info("iCloud refresh status request=\(requestID, privacy: .public) phase=\(phase, privacy: .public) downloadStatus=\(downloadStatus, privacy: .public) downloading=\(isDownloading, privacy: .public) uploaded=\(isUploaded, privacy: .public) uploading=\(isUploading, privacy: .public) hasConflicts=\(hasConflicts, privacy: .public)")
      for (direction, error) in [("download", values.ubiquitousItemDownloadingError), ("upload", values.ubiquitousItemUploadingError)] {
        if let error {
          let nsError = error as NSError
          Logger.documentIO.error("iCloud transfer error request=\(requestID, privacy: .public) direction=\(direction, privacy: .public) domain=\(nsError.domain, privacy: .public) code=\(nsError.code)")
        }
      }
    } catch {
      let nsError = error as NSError
      Logger.documentIO.error("iCloud refresh metadata unavailable request=\(requestID, privacy: .public) phase=\(phase, privacy: .public) domain=\(nsError.domain, privacy: .public) code=\(nsError.code)")
    }
  }
}

extension NoteDatabaseDocumentWrapper: UIKeyValueDocumentDelegate {
  public nonisolated func keyValueDocument(_ document: UIKeyValueDocument, willMergeCRDT sourceCRDT: KeyValueDatabase, into destinationCRDT: KeyValueDatabase) {
    do {
      let mergeDirectoryURL = try conflictRecoveryDirectory ?? FileManager.default
        .url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        .appendingPathComponent("merge-attempts", isDirectory: true)
      let containerURL = mergeDirectoryURL.appendingPathComponent("merge-\(UUID().uuidString)", isDirectory: true)
      Logger.documentIO.info("Backing up conflict snapshots directory=\(containerURL.path, privacy: .private)")
      try FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
      let inMemoryURL = containerURL.appendingPathComponent("memory.sqlite")
      try destinationCRDT.save(to: inMemoryURL)
      let onDiskURL = containerURL.appendingPathComponent("disk.sqlite")
      try sourceCRDT.save(to: onDiskURL)
      Logger.documentIO.info("Conflict snapshots backed up directory=\(containerURL.path, privacy: .private)")
    } catch {
      let nsError = error as NSError
      Logger.documentIO.error("Conflict snapshot backup failed domain=\(nsError.domain, privacy: .public) code=\(nsError.code) error=\(nsError.localizedDescription, privacy: .private)")
    }
  }
}
