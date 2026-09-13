// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation
import GRDB
import KeyValueCRDT
@testable import LibraryNotesCore
import Testing

struct NoteDatabaseSnapshotValidatorTests {
  @Test func acceptsCurrentLibrary() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    _ = try NoteDatabase(fileURL: url, authorDescription: "snapshot test")

    let validation = try NoteDatabaseSnapshotValidator.validate(url: url)

    #expect(validation.applicationIdentifier == .currentLibraryNotesVersion)
    #expect(!validation.requiresUpgrade)
  }

  @Test func acceptsVersionZeroLibraryForUpgrade() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    _ = try KeyValueDatabase(fileURL: url, authorDescription: "snapshot test")

    let validation = try NoteDatabaseSnapshotValidator.validate(url: url)

    #expect(validation.applicationIdentifier == nil)
    #expect(validation.requiresUpgrade)
  }

  @Test func rejectsMissingFileWithoutCreatingIt() throws {
    let url = temporaryURL()

    #expect(throws: NoteDatabaseSnapshotValidationError.fileDoesNotExist) {
      try NoteDatabaseSnapshotValidator.validate(url: url)
    }
    #expect(!FileManager.default.fileExists(atPath: url.path))
  }

  @Test func rejectsEmptyFile() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try Data().write(to: url)

    #expect(throws: NoteDatabaseSnapshotValidationError.emptyFile) {
      try NoteDatabaseSnapshotValidator.validate(url: url)
    }
  }

  @Test func rejectsCorruptFile() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("not a sqlite database".utf8).write(to: url)

    #expect(throws: NoteDatabaseSnapshotValidationError.corruptDatabase) {
      try NoteDatabaseSnapshotValidator.validate(url: url)
    }
  }

  @Test func rejectsSQLiteDatabaseWithoutCRDTSchema() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let databaseQueue = try DatabaseQueue(path: url.path)
    try databaseQueue.write { database in
      try database.create(table: "unrelated") { table in
        table.autoIncrementedPrimaryKey("id")
      }
    }

    #expect(throws: NoteDatabaseSnapshotValidationError.missingRequiredSchema) {
      try NoteDatabaseSnapshotValidator.validate(url: url)
    }
  }

  @Test func rejectsIncompatibleApplication() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let database = try KeyValueDatabase(fileURL: url, authorDescription: "snapshot test")
    try database.setApplicationIdentifier(
      ApplicationIdentifier(id: "com.example.OtherApp", majorVersion: 1, minorVersion: 0)
    )

    #expect(throws: NoteDatabaseSnapshotValidationError.incompatibleApplication) {
      try NoteDatabaseSnapshotValidator.validate(url: url)
    }
  }

  @Test func rejectsNewerApplicationData() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let database = try KeyValueDatabase(fileURL: url, authorDescription: "snapshot test")
    try database.setApplicationIdentifier(
      ApplicationIdentifier(
        id: ApplicationIdentifier.currentLibraryNotesVersion.id,
        majorVersion: ApplicationIdentifier.currentLibraryNotesVersion.majorVersion + 1,
        minorVersion: 0
      )
    )

    #expect(throws: NoteDatabaseSnapshotValidationError.applicationDataTooNew) {
      try NoteDatabaseSnapshotValidator.validate(url: url)
    }
  }

  private func temporaryURL() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("libnotes")
  }
}
