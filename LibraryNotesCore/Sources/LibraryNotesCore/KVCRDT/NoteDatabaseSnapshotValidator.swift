// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation
import GRDB
import KeyValueCRDT

/// The result of validating a standalone Library Notes database snapshot.
public struct NoteDatabaseSnapshotValidation: Equatable, Sendable {
  /// The application identifier stored in the snapshot. Version-zero libraries do not have one.
  public let applicationIdentifier: ApplicationIdentifier?

  /// Whether opening the snapshot will upgrade its application data.
  public let requiresUpgrade: Bool
}

/// Errors found while validating a standalone Library Notes database snapshot.
public enum NoteDatabaseSnapshotValidationError: Error, Equatable, LocalizedError {
  case fileDoesNotExist
  case notARegularFile
  case emptyFile
  case corruptDatabase
  case missingRequiredSchema
  case multipleApplicationIdentifiers
  case incompatibleApplication
  case applicationDataTooNew

  public var errorDescription: String? {
    switch self {
    case .fileDoesNotExist:
      "The library file does not exist."
    case .notARegularFile:
      "The library URL does not identify a regular file."
    case .emptyFile:
      "The library file is empty."
    case .corruptDatabase:
      "The library is not a readable SQLite database."
    case .missingRequiredSchema:
      "The database does not contain the required Dogeared library tables."
    case .multipleApplicationIdentifiers:
      "The database contains conflicting application identifiers."
    case .incompatibleApplication:
      "The database was created by an incompatible application."
    case .applicationDataTooNew:
      "The library was created by a newer, incompatible version of Dogeared."
    }
  }
}

/// Performs read-only validation before a snapshot is opened or staged for an operation.
public enum NoteDatabaseSnapshotValidator {
  public static func validate(url: URL) throws -> NoteDatabaseSnapshotValidation {
    let resourceValues: URLResourceValues
    do {
      resourceValues = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      throw NoteDatabaseSnapshotValidationError.fileDoesNotExist
    } catch {
      throw error
    }

    guard resourceValues.isRegularFile == true else {
      throw NoteDatabaseSnapshotValidationError.notARegularFile
    }
    guard let fileSize = resourceValues.fileSize, fileSize > 0 else {
      throw NoteDatabaseSnapshotValidationError.emptyFile
    }

    var configuration = Configuration()
    configuration.readonly = true

    do {
      let databaseQueue = try DatabaseQueue(path: url.path, configuration: configuration)
      return try databaseQueue.read { database in
        let integrityResults = try String.fetchAll(database, sql: "PRAGMA quick_check")
        guard integrityResults == ["ok"] else {
          throw NoteDatabaseSnapshotValidationError.corruptDatabase
        }

        let requiredColumns: [String: Set<String>] = [
          "author": ["id", "name", "usn"],
          "entry": ["scope", "key", "authorId", "usn", "timestamp", "type"],
          "tombstone": ["scope", "key", "authorId", "usn", "deletingAuthorId", "deletingUsn"],
        ]
        for (table, columns) in requiredColumns {
          guard try database.tableExists(table) else {
            throw NoteDatabaseSnapshotValidationError.missingRequiredSchema
          }
          let actualColumns = try Set(database.columns(in: table).map(\.name))
          guard actualColumns.isSuperset(of: columns) else {
            throw NoteDatabaseSnapshotValidationError.missingRequiredSchema
          }
        }

        guard try database.tableExists("applicationIdentifier") else {
          return NoteDatabaseSnapshotValidation(applicationIdentifier: nil, requiresUpgrade: true)
        }

        let rows = try Row.fetchAll(
          database,
          sql: "SELECT id, majorVersion, minorVersion, applicationDescription FROM applicationIdentifier"
        )
        guard rows.count <= 1 else {
          throw NoteDatabaseSnapshotValidationError.multipleApplicationIdentifiers
        }
        guard let row = rows.first else {
          return NoteDatabaseSnapshotValidation(applicationIdentifier: nil, requiresUpgrade: true)
        }

        let applicationIdentifier = ApplicationIdentifier(
          id: row["id"],
          majorVersion: row["majorVersion"],
          minorVersion: row["minorVersion"],
          applicationDescription: row["applicationDescription"]
        )
        switch ApplicationIdentifier.currentLibraryNotesVersion.compare(to: applicationIdentifier) {
        case .compatible:
          return NoteDatabaseSnapshotValidation(applicationIdentifier: applicationIdentifier, requiresUpgrade: false)
        case .requiresUpgrade:
          return NoteDatabaseSnapshotValidation(applicationIdentifier: applicationIdentifier, requiresUpgrade: true)
        case .incompatible:
          throw NoteDatabaseSnapshotValidationError.incompatibleApplication
        case .currentVersionIsTooOld:
          throw NoteDatabaseSnapshotValidationError.applicationDataTooNew
        }
      }
    } catch let error as NoteDatabaseSnapshotValidationError {
      throw error
    } catch {
      throw NoteDatabaseSnapshotValidationError.corruptDatabase
    }
  }
}
