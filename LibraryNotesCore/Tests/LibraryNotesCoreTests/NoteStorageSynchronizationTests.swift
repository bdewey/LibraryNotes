// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import LibraryNotesCore
import XCTest

/// The adapter owns the on-disk layout of each replica and of its delivery snapshots.
/// Snapshot writing and incorporation return after the state is ready to read.
private protocol NoteReplica: AnyObject {
  init(directory: URL) throws
  func writeSnapshot(to directory: URL) throws
  func incorporateSnapshot(from directory: URL) throws
  func create(_ markdown: String) throws -> String
  func read(_ identifier: String) throws -> String?
  func update(_ identifier: String, markdown: String) throws
  func delete(_ identifier: String) throws
  func list() throws -> [String]
}

final class NoteStorageSynchronizationTests: XCTestCase {
  func testIndependentCreationConvergesAndSurvivesRepeatedDeliveryAndReopen() throws {
    try checkIndependentCreation(KeyValueNoteReplica.self)
  }

  func testEditingDifferentNotesPreservesBothChanges() throws {
    try checkIndependentEdits(KeyValueNoteReplica.self)
  }

  func testDeletionSurvivesReplayOfAnOlderSnapshotAndReopen() throws {
    try checkDeletionAndReplay(KeyValueNoteReplica.self)
  }

  private func checkIndependentCreation(_ backend: (some NoteReplica).Type) throws {
    let pair = try makePair(backend) { replica in
      try replica.create("# Shared starting note")
    }
    let localID = try pair.local.create("# Created locally")
    let remoteID = try pair.remote.create("# Created remotely")
    let local = try pair.snapshot(of: pair.local)
    let remote = try pair.snapshot(of: pair.remote)
    XCTAssertNotEqual(localID, remoteID)
    XCTAssertEqual(try Set(pair.local.list()), [pair.initial, localID])
    XCTAssertEqual(try Set(pair.remote.list()), [pair.initial, remoteID])

    let expected = [pair.initial: "# Shared starting note", localID: "# Created locally", remoteID: "# Created remotely"]
    try pair.local.incorporateSnapshot(from: remote)
    try pair.remote.incorporateSnapshot(from: local)
    try assertConverged(pair, expected: expected)

    try pair.local.incorporateSnapshot(from: remote)
    try pair.remote.incorporateSnapshot(from: local)
    try assertConverged(pair, expected: expected)

    try pair.reopen()
    try assertConverged(pair, expected: expected)
  }

  private func checkIndependentEdits(_ backend: (some NoteReplica).Type) throws {
    let pair = try makePair(backend) { replica in
      try (replica.create("# First note"), replica.create("# Second note"))
    }
    let (first, second) = pair.initial
    try pair.local.update(first, markdown: "# Edited locally")
    try pair.remote.update(second, markdown: "# Edited remotely")
    let local = try pair.snapshot(of: pair.local)
    let remote = try pair.snapshot(of: pair.remote)

    try pair.local.incorporateSnapshot(from: remote)
    try pair.remote.incorporateSnapshot(from: local)
    let expected = [first: "# Edited locally", second: "# Edited remotely"]
    try assertConverged(pair, expected: expected)

    try pair.reopen()
    try assertConverged(pair, expected: expected)
  }

  private func checkDeletionAndReplay(_ backend: (some NoteReplica).Type) throws {
    let pair = try makePair(backend) { replica in
      try (replica.create("# Deleted note"), replica.create("# Unrelated note"))
    }
    let (deleted, kept) = pair.initial
    let older = try pair.snapshot(of: pair.remote)
    try pair.local.delete(deleted)
    try pair.remote.update(kept, markdown: "# Unrelated edit")
    let local = try pair.snapshot(of: pair.local)
    let remote = try pair.snapshot(of: pair.remote)

    try pair.local.incorporateSnapshot(from: remote)
    try pair.remote.incorporateSnapshot(from: local)
    let expected = [kept: "# Unrelated edit"]
    try assertConverged(pair, expected: expected)
    XCTAssertNil(try pair.remote.read(deleted))

    try pair.reopen()
    try assertConverged(pair, expected: expected)
    try pair.local.incorporateSnapshot(from: older)
    try pair.remote.incorporateSnapshot(from: older)
    try assertConverged(pair, expected: expected)
    XCTAssertNil(try pair.local.read(deleted))
    XCTAssertNil(try pair.remote.read(deleted))
  }

  private func makePair<Replica: NoteReplica, Initial>(
    _: Replica.Type,
    seed: (Replica) throws -> Initial
  ) throws -> ReplicaPair<Replica, Initial> {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return try ReplicaPair(root: root, seed: seed)
  }

  private func assertConverged<Replica: NoteReplica>(
    _ pair: ReplicaPair<Replica, some Any>,
    expected: [String: String],
    file: StaticString = #filePath,
    line: UInt = #line
  ) throws {
    let replicas: [Replica] = [pair.local, pair.remote]
    for replica in replicas {
      XCTAssertEqual(try replica.list().sorted(), expected.keys.sorted(), file: file, line: line)
      for (identifier, markdown) in expected {
        XCTAssertEqual(try replica.read(identifier), markdown, file: file, line: line)
      }
    }
  }
}

private final class ReplicaPair<Replica: NoteReplica, Initial> {
  let initial: Initial
  private(set) var local: Replica!
  private(set) var remote: Replica!

  private let root: URL
  private let localDirectory: URL
  private let remoteDirectory: URL

  init(root: URL, seed: (Replica) throws -> Initial) throws {
    self.root = root
    self.localDirectory = root.appendingPathComponent("local", isDirectory: true)
    self.remoteDirectory = root.appendingPathComponent("remote", isDirectory: true)
    for directory in [localDirectory, remoteDirectory] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let local = try Replica(directory: localDirectory)
    self.initial = try seed(local)
    try local.writeSnapshot(to: remoteDirectory)
    self.local = local
    self.remote = try Replica(directory: remoteDirectory)
  }

  func snapshot(of replica: Replica) throws -> URL {
    let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    try replica.writeSnapshot(to: directory)
    return directory
  }

  func reopen() throws {
    local = nil
    remote = nil
    local = try Replica(directory: localDirectory)
    remote = try Replica(directory: remoteDirectory)
  }
}

private final class KeyValueNoteReplica: NoteReplica {
  private let database: NoteDatabase

  init(directory: URL) throws {
    self.database = try Self.open(in: directory)
  }

  func writeSnapshot(to directory: URL) throws {
    try database.save(to: Self.libraryURL(in: directory))
  }

  func incorporateSnapshot(from directory: URL) throws {
    try database.merge(other: Self.open(in: directory))
  }

  func create(_ markdown: String) throws -> String {
    try database.createNote(Note(markdown: markdown))
  }

  func read(_ identifier: String) throws -> String? {
    do {
      return try database.note(noteIdentifier: identifier).text
    } catch NoteDatabaseError.noSuchNote {
      return nil
    }
  }

  func update(_ identifier: String, markdown: String) throws {
    try database.updateNote(noteIdentifier: identifier) { note in
      var note = note
      note.updateMarkdown(markdown)
      return note
    }
  }

  func delete(_ identifier: String) throws {
    try database.deleteNote(noteIdentifier: identifier)
  }

  func list() throws -> [String] {
    let metadata = try database.bulkRead { _, key in key == NoteDatabaseKey.metadata.rawValue }
    return metadata.keys.map(\.scope).filter { database.bookMetadata(identifier: $0) != nil }
  }

  private static func open(in directory: URL) throws -> NoteDatabase {
    try NoteDatabase(fileURL: libraryURL(in: directory), authorDescription: directory.lastPathComponent, coordinatesFileAccess: false)
  }

  private static func libraryURL(in directory: URL) -> URL {
    directory.appendingPathComponent("library.libnotes")
  }
}
