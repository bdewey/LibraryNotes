// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

@testable import Library_Notes
import LibraryNotesCore
import XCTest

@MainActor
final class LibraryMoveCoordinatorTests: XCTestCase {
  func testCloudToLocalReplacesExistingLibraryAndRetainsPreviousLocalBackup() async throws {
    let directory = try MoveTestDirectory(name: "Replace Local")
    addTeardownBlock { directory.remove() }
    let cloudURL = directory.url.appendingPathComponent("Cloud/dogeared.libnotes")
    let localURL = directory.url.appendingPathComponent("Local/dogeared.libnotes")
    try FileManager.default.createDirectory(at: cloudURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let cloud = try NoteDatabase(fileURL: cloudURL, authorDescription: "cloud")
    let oldLocal = try NoteDatabase(fileURL: localURL, authorDescription: "local")
    let cloudID = try cloud.createNote(.simpleTest)
    let oldLocalID = try oldLocal.createNote(.withChallenges)
    let store = InMemoryMoveToLocalOperationStore()
    let coordinator = LibraryMoveToLocalCoordinator(
      operationStore: store,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
      authorDescription: "test",
      documentOpener: MoveTestDocument.open
    )

    let operation = try await coordinator.move(database: cloud, to: localURL, iCloudIdentityTokenData: Data([1]))

    XCTAssertEqual(operation.phase, .verified)
    let backupURL = try XCTUnwrap(operation.localBackupURL)
    let replacement = try NoteDatabase(fileURL: localURL, authorDescription: "verify")
    XCTAssertEqual(try replacement.note(noteIdentifier: cloudID), .simpleTest)
    XCTAssertThrowsError(try replacement.note(noteIdentifier: oldLocalID))
    let backup = try NoteDatabase(fileURL: backupURL, authorDescription: "verify")
    XCTAssertEqual(try backup.note(noteIdentifier: oldLocalID), .withChallenges)
    XCTAssertThrowsError(try backup.note(noteIdentifier: cloudID))
    XCTAssertEqual(try cloud.note(noteIdentifier: cloudID), .simpleTest)
    coordinator.complete(operation)
    XCTAssertNil(store.operation)
    XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
  }

  func testCloudToLocalInterruptedAfterBackupResumesWithoutOverwritingBackup() async throws {
    let directory = try MoveTestDirectory(name: "Resume Local")
    addTeardownBlock { directory.remove() }
    let cloudURL = directory.url.appendingPathComponent("Cloud/dogeared.libnotes")
    let localURL = directory.url.appendingPathComponent("Local/dogeared.libnotes")
    try FileManager.default.createDirectory(at: cloudURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let cloud = try NoteDatabase(fileURL: cloudURL, authorDescription: "cloud")
    let local = try NoteDatabase(fileURL: localURL, authorDescription: "local")
    let cloudID = try cloud.createNote(.simpleTest)
    let oldLocalID = try local.createNote(.withChallenges)
    let store = InMemoryMoveToLocalOperationStore()
    let recoveryRootURL = directory.url.appendingPathComponent("Recovery")
    let interrupted = LibraryMoveToLocalCoordinator(
      operationStore: store,
      recoveryRootURL: recoveryRootURL,
      authorDescription: "test",
      documentOpener: MoveTestDocument.open,
      replace: { _, _ in throw MoveTestError.interrupted }
    )
    do {
      _ = try await interrupted.move(database: cloud, to: localURL, iCloudIdentityTokenData: Data([2]))
      XCTFail("Expected interrupted replacement")
    } catch MoveTestError.interrupted {}
    let pending = try XCTUnwrap(store.operation)
    XCTAssertEqual(pending.phase, .backedUp)
    let backupURL = try XCTUnwrap(pending.localBackupURL)
    let resumed = LibraryMoveToLocalCoordinator(
      operationStore: store,
      recoveryRootURL: recoveryRootURL,
      authorDescription: "test",
      documentOpener: MoveTestDocument.open
    )

    let operation = try await resumed.resume(pending)

    XCTAssertEqual(operation.phase, .verified)
    XCTAssertEqual(try NoteDatabase(fileURL: backupURL, authorDescription: "verify").note(noteIdentifier: oldLocalID), .withChallenges)
    XCTAssertEqual(try NoteDatabase(fileURL: localURL, authorDescription: "verify").note(noteIdentifier: cloudID), .simpleTest)
    XCTAssertThrowsError(try NoteDatabase(fileURL: localURL, authorDescription: "verify").note(noteIdentifier: oldLocalID))
  }

  func testCloudToLocalWithoutPreviousLocalLibraryNeedsNoBackup() async throws {
    let directory = try MoveTestDirectory(name: "Empty Local")
    addTeardownBlock { directory.remove() }
    let cloudURL = directory.url.appendingPathComponent("Cloud/dogeared.libnotes")
    let localURL = directory.url.appendingPathComponent("Local/dogeared.libnotes")
    try FileManager.default.createDirectory(at: cloudURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let cloud = try NoteDatabase(fileURL: cloudURL, authorDescription: "cloud")
    let cloudID = try cloud.createNote(.simpleTest)
    let coordinator = LibraryMoveToLocalCoordinator(
      operationStore: InMemoryMoveToLocalOperationStore(),
      recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
      authorDescription: "test",
      documentOpener: MoveTestDocument.open
    )

    let operation = try await coordinator.move(database: cloud, to: localURL, iCloudIdentityTokenData: Data([3]))

    XCTAssertNil(operation.localBackupURL)
    XCTAssertEqual(try NoteDatabase(fileURL: localURL, authorDescription: "verify").note(noteIdentifier: cloudID), .simpleTest)
  }

  func testControllerSwitchesFromCloudOnlyAfterVerifiedLocalReplacement() async throws {
    let directory = try MoveTestDirectory(name: "Controller Cloud to Local")
    addTeardownBlock { directory.remove() }
    let cloudRoot = directory.url.appendingPathComponent("Cloud")
    let localRoot = directory.url.appendingPathComponent("Local")
    let cloudURL = cloudRoot.appendingPathComponent("Documents/dogeared.libnotes")
    let localURL = localRoot.appendingPathComponent("Library/dogeared.libnotes")
    try FileManager.default.createDirectory(at: cloudURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let cloud = try NoteDatabase(fileURL: cloudURL, authorDescription: "fixture")
    let local = try NoteDatabase(fileURL: localURL, authorDescription: "fixture")
    let cloudID = try cloud.createNote(.simpleTest)
    let localID = try local.createNote(.withChallenges)
    let selectionStore = MoveTestSelectionStore(selection: LibrarySelection(
      location: .iCloud, isSetupComplete: true, iCloudIdentityTokenData: Data([4])
    ))
    let operationStore = InMemoryMoveToLocalOperationStore()
    let opener: LibraryController.DocumentOpener = MoveTestDocument.open
    let controller = LibraryController(
      selectionStore: selectionStore,
      locationResolver: LibraryLocationResolver(
        applicationSupportDirectory: { localRoot },
        ubiquityContainerURL: { _ in cloudRoot }
      ),
      discoveryService: LibraryDiscoveryService(
        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
        discoverCloud: { url, _, _ in LibraryCloudDiscovery(canonicalURL: url, duplicateURLs: []) },
        currentICloudIdentityTokenData: { Data([4]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: MoveUnavailableSetupCoordinator(),
      moveToLocalCoordinator: LibraryMoveToLocalCoordinator(
        operationStore: operationStore,
        recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
        authorDescription: "test",
        documentOpener: opener
      ),
      candidateHistoryStore: MoveCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { nil },
      documentOpener: opener
    )
    let cloudSession = try await controller.openSelectedLibrary()

    let localSession = try await controller.moveICloudLibraryToLocal()

    XCTAssertEqual(localSession.location, .local)
    XCTAssertEqual(selectionStore.selection?.location, .local)
    XCTAssertFalse(controller.isCurrent(generation: cloudSession.generation))
    XCTAssertNil(operationStore.operation)
    XCTAssertEqual(try localSession.database.note(noteIdentifier: cloudID), .simpleTest)
    XCTAssertThrowsError(try localSession.database.note(noteIdentifier: localID))
    XCTAssertEqual(try cloud.note(noteIdentifier: cloudID), .simpleTest)
  }

  func testFailedCloudToLocalReplacementKeepsCloudSelected() async throws {
    let directory = try MoveTestDirectory(name: "Failed Cloud to Local")
    addTeardownBlock { directory.remove() }
    let cloudRoot = directory.url.appendingPathComponent("Cloud")
    let localRoot = directory.url.appendingPathComponent("Local")
    let cloudURL = cloudRoot.appendingPathComponent("Documents/dogeared.libnotes")
    let localURL = localRoot.appendingPathComponent("Library/dogeared.libnotes")
    try FileManager.default.createDirectory(at: cloudURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    _ = try NoteDatabase(fileURL: cloudURL, authorDescription: "fixture")
    _ = try NoteDatabase(fileURL: localURL, authorDescription: "fixture")
    let selectionStore = MoveTestSelectionStore(selection: LibrarySelection(
      location: .iCloud, isSetupComplete: true, iCloudIdentityTokenData: Data([5])
    ))
    let operationStore = InMemoryMoveToLocalOperationStore()
    let opener: LibraryController.DocumentOpener = MoveTestDocument.open
    let controller = LibraryController(
      selectionStore: selectionStore,
      locationResolver: LibraryLocationResolver(
        applicationSupportDirectory: { localRoot },
        ubiquityContainerURL: { _ in cloudRoot }
      ),
      discoveryService: LibraryDiscoveryService(
        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
        discoverCloud: { url, _, _ in LibraryCloudDiscovery(canonicalURL: url, duplicateURLs: []) },
        currentICloudIdentityTokenData: { Data([5]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: MoveUnavailableSetupCoordinator(),
      moveToLocalCoordinator: LibraryMoveToLocalCoordinator(
        operationStore: operationStore,
        recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
        authorDescription: "test",
        documentOpener: opener,
        replace: { _, _ in throw MoveTestError.interrupted }
      ),
      candidateHistoryStore: MoveCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { nil },
      documentOpener: opener
    )
    _ = try await controller.openSelectedLibrary()

    do {
      _ = try await controller.moveICloudLibraryToLocal()
      XCTFail("Expected replacement failure")
    } catch MoveTestError.interrupted {}

    XCTAssertEqual(controller.currentSession?.location, .iCloud)
    XCTAssertEqual(selectionStore.selection?.location, .iCloud)
    XCTAssertEqual(operationStore.operation?.phase, .backedUp)
  }

  func testLaunchResumesInterruptedCloudToLocalReplacement() async throws {
    let directory = try MoveTestDirectory(name: "Relaunch Cloud to Local")
    addTeardownBlock { directory.remove() }
    let cloudRoot = directory.url.appendingPathComponent("Cloud")
    let localRoot = directory.url.appendingPathComponent("Local")
    let cloudURL = cloudRoot.appendingPathComponent("Documents/dogeared.libnotes")
    let localURL = localRoot.appendingPathComponent("Library/dogeared.libnotes")
    try FileManager.default.createDirectory(at: cloudURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let cloud = try NoteDatabase(fileURL: cloudURL, authorDescription: "fixture")
    let oldLocal = try NoteDatabase(fileURL: localURL, authorDescription: "fixture")
    let cloudID = try cloud.createNote(.simpleTest)
    let oldLocalID = try oldLocal.createNote(.withChallenges)
    let operationStore = InMemoryMoveToLocalOperationStore()
    let recoveryRootURL = directory.url.appendingPathComponent("Recovery")
    let opener: LibraryController.DocumentOpener = MoveTestDocument.open
    let interrupted = LibraryMoveToLocalCoordinator(
      operationStore: operationStore,
      recoveryRootURL: recoveryRootURL,
      authorDescription: "test",
      documentOpener: opener,
      replace: { _, _ in throw MoveTestError.interrupted }
    )
    do {
      _ = try await interrupted.move(database: cloud, to: localURL, iCloudIdentityTokenData: Data([6]))
      XCTFail("Expected interruption")
    } catch MoveTestError.interrupted {}
    let backupURL = try XCTUnwrap(operationStore.operation?.localBackupURL)
    let selectionStore = MoveTestSelectionStore(selection: LibrarySelection(
      location: .iCloud, isSetupComplete: true, iCloudIdentityTokenData: Data([6])
    ))
    let controller = LibraryController(
      selectionStore: selectionStore,
      locationResolver: LibraryLocationResolver(
        applicationSupportDirectory: { localRoot },
        ubiquityContainerURL: { _ in cloudRoot }
      ),
      discoveryService: LibraryDiscoveryService(
        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
        discoverCloud: { url, _, _ in LibraryCloudDiscovery(canonicalURL: url, duplicateURLs: []) },
        currentICloudIdentityTokenData: { Data([6]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: MoveUnavailableSetupCoordinator(),
      moveToLocalCoordinator: LibraryMoveToLocalCoordinator(
        operationStore: operationStore,
        recoveryRootURL: recoveryRootURL,
        authorDescription: "test",
        documentOpener: opener
      ),
      candidateHistoryStore: MoveCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { nil },
      documentOpener: opener
    )

    let session = try await controller.openSelectedLibrary()

    XCTAssertEqual(session.location, .local)
    XCTAssertEqual(selectionStore.selection?.location, .local)
    XCTAssertNil(operationStore.operation)
    XCTAssertEqual(try session.database.note(noteIdentifier: cloudID), .simpleTest)
    XCTAssertThrowsError(try session.database.note(noteIdentifier: oldLocalID))
    XCTAssertEqual(try NoteDatabase(fileURL: backupURL, authorDescription: "verify").note(noteIdentifier: oldLocalID), .withChallenges)
  }

  func testMoveToEmptyCloudPublishesVerifiedCopyAndRetainsRecovery() async throws {
    let directory = try MoveTestDirectory(name: "Empty Cloud Move")
    addTeardownBlock { directory.remove() }
    let localURL = directory.url.appendingPathComponent("Local/dogeared.libnotes")
    let cloudURL = directory.url.appendingPathComponent("Cloud/Documents/dogeared.libnotes")
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let local = try NoteDatabase(fileURL: localURL, authorDescription: "local")
    let noteID = try local.createNote(.simpleTest)
    let store = InMemoryMoveOperationStore()
    let coordinator = makeCoordinator(store: store, recoveryRootURL: directory.url.appendingPathComponent("Recovery"))

    let operation = try await coordinator.move(
      database: local,
      to: cloudURL,
      iCloudIdentityTokenData: Data([1])
    )

    XCTAssertEqual(operation.phase, .verified)
    XCTAssertNil(operation.cloudRecoveryURL)
    XCTAssertTrue(FileManager.default.fileExists(atPath: localURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: operation.localRecoveryURL.path))
    XCTAssertEqual(try NoteDatabase(fileURL: cloudURL, authorDescription: "verify").note(noteIdentifier: noteID), .simpleTest)
    XCTAssertEqual(store.operation, operation)

    coordinator.complete(operation)
    XCTAssertNil(store.operation)
    XCTAssertTrue(FileManager.default.fileExists(atPath: operation.localRecoveryURL.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: operation.recoveryDirectoryURL.appendingPathComponent(".completed").path))
  }

  func testMoveToExistingCloudMergesBothLibrariesAndCapturesRecovery() async throws {
    let directory = try MoveTestDirectory(name: "Existing Cloud Move")
    addTeardownBlock { directory.remove() }
    let localURL = directory.url.appendingPathComponent("Local/dogeared.libnotes")
    let cloudURL = directory.url.appendingPathComponent("Cloud/Documents/dogeared.libnotes")
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: cloudURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let local = try NoteDatabase(fileURL: localURL, authorDescription: "local")
    let cloud = try NoteDatabase(fileURL: cloudURL, authorDescription: "cloud")
    let localID = try local.createNote(.simpleTest)
    let cloudID = try cloud.createNote(.withChallenges)
    let store = InMemoryMoveOperationStore()
    let coordinator = makeCoordinator(store: store, recoveryRootURL: directory.url.appendingPathComponent("Recovery"))

    let operation = try await coordinator.move(
      database: local,
      to: cloudURL,
      iCloudIdentityTokenData: Data([2])
    )

    let cloudRecoveryURL = try XCTUnwrap(operation.cloudRecoveryURL)
    XCTAssertNoThrow(try NoteDatabaseSnapshotValidator.validate(url: cloudRecoveryURL))
    let reopened = try NoteDatabase(fileURL: cloudURL, authorDescription: "verify")
    XCTAssertEqual(try reopened.note(noteIdentifier: localID), .simpleTest)
    XCTAssertEqual(try reopened.note(noteIdentifier: cloudID), .withChallenges)
  }

  func testInterruptedMoveRetainsOperationAndResumesWithoutDuplicatingContent() async throws {
    let directory = try MoveTestDirectory(name: "Interrupted Move")
    addTeardownBlock { directory.remove() }
    let localURL = directory.url.appendingPathComponent("Local/dogeared.libnotes")
    let cloudURL = directory.url.appendingPathComponent("Cloud/Documents/dogeared.libnotes")
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let local = try NoteDatabase(fileURL: localURL, authorDescription: "local")
    let noteID = try local.createNote(.simpleTest)
    let store = InMemoryMoveOperationStore()
    let interrupted = LibraryMoveCoordinator(
      operationStore: store,
      recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
      authorDescription: "move",
      documentOpener: MoveTestDocument.open,
      publishIfAbsent: { _, _ in throw MoveTestError.interrupted }
    )

    do {
      _ = try await interrupted.move(
        database: local,
        to: cloudURL,
        iCloudIdentityTokenData: Data([3])
      )
      XCTFail("Expected the publication to be interrupted")
    } catch MoveTestError.interrupted {
      // Expected.
    }
    let pending = try XCTUnwrap(store.operation)
    XCTAssertEqual(pending.phase, .staged)
    XCTAssertTrue(FileManager.default.fileExists(atPath: pending.localRecoveryURL.path))

    let resumed = makeCoordinator(store: store, recoveryRootURL: directory.url.appendingPathComponent("Recovery"))
    let completed = try await resumed.resume(pending)

    XCTAssertEqual(completed.phase, .verified)
    let reopened = try NoteDatabase(fileURL: cloudURL, authorDescription: "verify")
    XCTAssertEqual(try reopened.note(noteIdentifier: noteID), .simpleTest)
    XCTAssertEqual(reopened.noteCount, 1)
  }

  func testLaunchResumesPendingMoveAndPersistsCloudSelection() async throws {
    let directory = try MoveTestDirectory(name: "Relaunch Move")
    addTeardownBlock { directory.remove() }
    let localRoot = directory.url.appendingPathComponent("Local")
    let cloudRoot = directory.url.appendingPathComponent("Cloud")
    let localURL = localRoot.appendingPathComponent("Library/dogeared.libnotes")
    let cloudURL = cloudRoot.appendingPathComponent("Documents/dogeared.libnotes")
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let local = try NoteDatabase(fileURL: localURL, authorDescription: "local")
    let noteID = try local.createNote(.simpleTest)
    let operationStore = InMemoryMoveOperationStore()
    let recoveryRootURL = directory.url.appendingPathComponent("Recovery")
    let interrupted = LibraryMoveCoordinator(
      operationStore: operationStore,
      recoveryRootURL: recoveryRootURL,
      authorDescription: "move",
      documentOpener: MoveTestDocument.open,
      publishIfAbsent: { _, _ in throw MoveTestError.interrupted }
    )
    do {
      _ = try await interrupted.move(
        database: local,
        to: cloudURL,
        iCloudIdentityTokenData: Data([9])
      )
      XCTFail("Expected the first process to stop mid-move")
    } catch MoveTestError.interrupted {
      // Expected.
    }
    XCTAssertNotNil(operationStore.operation)

    let selectionStore = MoveTestSelectionStore(selection: LibrarySelection(location: .local, isSetupComplete: true))
    let documentOpener: LibraryController.DocumentOpener = MoveTestDocument.open
    let controller = LibraryController(
      selectionStore: selectionStore,
      locationResolver: LibraryLocationResolver(
        applicationSupportDirectory: { localRoot },
        ubiquityContainerURL: { _ in cloudRoot }
      ),
      discoveryService: LibraryDiscoveryService(
        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
        discoverCloud: { url, _, _ in LibraryCloudDiscovery(canonicalURL: url, duplicateURLs: []) },
        currentICloudIdentityTokenData: { Data([9]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: MoveUnavailableSetupCoordinator(),
      moveCoordinator: makeCoordinator(store: operationStore, recoveryRootURL: recoveryRootURL),
      candidateHistoryStore: MoveCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { nil },
      documentOpener: documentOpener
    )

    let session = try await controller.openSelectedLibrary()

    XCTAssertEqual(session.location, .iCloud)
    XCTAssertEqual(selectionStore.selection?.location, .iCloud)
    XCTAssertNil(operationStore.operation)
    XCTAssertEqual(try session.database.note(noteIdentifier: noteID), .simpleTest)
    XCTAssertTrue(FileManager.default.fileExists(atPath: localURL.path))
  }

  func testControllerSwitchesOnlyAfterVerifiedMoveAndSuspendsChangedAccount() async throws {
    let directory = try MoveTestDirectory(name: "Controller Move")
    addTeardownBlock { directory.remove() }
    let localRoot = directory.url.appendingPathComponent("Local")
    let cloudRoot = directory.url.appendingPathComponent("Cloud")
    let localURL = localRoot.appendingPathComponent("Library/dogeared.libnotes")
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fixture = try NoteDatabase(fileURL: localURL, authorDescription: "fixture")
    let noteID = try fixture.createNote(.simpleTest)
    let selectionStore = MoveTestSelectionStore(selection: LibrarySelection(location: .local, isSetupComplete: true))
    let operationStore = InMemoryMoveOperationStore()
    var identity = Data([4])
    let documentOpener: LibraryController.DocumentOpener = MoveTestDocument.open
    let controller = LibraryController(
      selectionStore: selectionStore,
      locationResolver: LibraryLocationResolver(
        applicationSupportDirectory: { localRoot },
        ubiquityContainerURL: { _ in cloudRoot }
      ),
      discoveryService: LibraryDiscoveryService(
        fileExists: { FileManager.default.fileExists(atPath: $0.path) },
        discoverCloud: { url, _, _ in
          LibraryCloudDiscovery(
            canonicalURL: FileManager.default.fileExists(atPath: url.path) ? url : nil,
            duplicateURLs: []
          )
        },
        currentICloudIdentityTokenData: { identity },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: MoveUnavailableSetupCoordinator(),
      moveCoordinator: LibraryMoveCoordinator(
        operationStore: operationStore,
        recoveryRootURL: directory.url.appendingPathComponent("Recovery"),
        authorDescription: "move",
        documentOpener: documentOpener
      ),
      candidateHistoryStore: MoveCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { nil },
      documentOpener: documentOpener
    )
    let localSession = try await controller.openSelectedLibrary()

    let cloudSession = try await controller.moveLocalLibraryToICloud()

    XCTAssertFalse(controller.isCurrent(generation: localSession.generation))
    XCTAssertEqual(cloudSession.location, .iCloud)
    XCTAssertEqual(selectionStore.selection?.location, .iCloud)
    XCTAssertNil(operationStore.operation)
    XCTAssertTrue(FileManager.default.fileExists(atPath: localURL.path))
    XCTAssertEqual(try cloudSession.database.note(noteIdentifier: noteID), .simpleTest)

    identity = Data([5])
    await controller.handleICloudIdentityChange()

    XCTAssertNil(controller.currentSession)
    XCTAssertEqual(selectionStore.selection?.iCloudIdentityTokenData, Data([4]))
    guard case .recoveryRequired(let failure) = controller.state else {
      return XCTFail("Expected an account change to suspend the cloud session")
    }
    XCTAssertTrue(failure.error is LibraryDiscoveryError)
  }

  func testFailedMoveKeepsLocalSelectionAndSession() async throws {
    let directory = try MoveTestDirectory(name: "Failed Controller Move")
    addTeardownBlock { directory.remove() }
    let localRoot = directory.url.appendingPathComponent("Local")
    let cloudRoot = directory.url.appendingPathComponent("Cloud")
    let localURL = localRoot.appendingPathComponent("Library/dogeared.libnotes")
    try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    _ = try NoteDatabase(fileURL: localURL, authorDescription: "fixture")
    let selectionStore = MoveTestSelectionStore(selection: LibrarySelection(location: .local, isSetupComplete: true))
    let documentOpener: LibraryController.DocumentOpener = MoveTestDocument.open
    let controller = LibraryController(
      selectionStore: selectionStore,
      locationResolver: LibraryLocationResolver(
        applicationSupportDirectory: { localRoot },
        ubiquityContainerURL: { _ in cloudRoot }
      ),
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in true },
        discoverCloud: { _, _, _ in LibraryCloudDiscovery(canonicalURL: nil, duplicateURLs: []) },
        currentICloudIdentityTokenData: { Data([6]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: MoveUnavailableSetupCoordinator(),
      moveCoordinator: FailingMoveCoordinator(),
      candidateHistoryStore: MoveCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { nil },
      documentOpener: documentOpener
    )
    _ = try await controller.openSelectedLibrary()

    do {
      _ = try await controller.moveLocalLibraryToICloud()
      XCTFail("Expected move failure")
    } catch MoveTestError.interrupted {
      // Expected.
    }

    XCTAssertEqual(controller.currentSession?.location, .local)
    XCTAssertEqual(selectionStore.selection?.location, .local)
    guard case .moveFailed(let session, _) = controller.state else {
      return XCTFail("Expected the local session to remain active with a retryable failure")
    }
    XCTAssertEqual(session.location, .local)
  }

  private func makeCoordinator(
    store: InMemoryMoveOperationStore,
    recoveryRootURL: URL
  ) -> LibraryMoveCoordinator {
    LibraryMoveCoordinator(
      operationStore: store,
      recoveryRootURL: recoveryRootURL,
      authorDescription: "move",
      documentOpener: MoveTestDocument.open
    )
  }
}

private enum MoveTestError: Error {
  case interrupted
}

private struct MoveTestDirectory {
  let url: URL

  init(name: String) throws {
    self.url = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
  }

  func remove() {
    try? FileManager.default.removeItem(at: url)
  }
}

@MainActor
private final class InMemoryMoveOperationStore: LibraryMoveOperationStoring {
  var operation: LibraryMoveOperation?

  func load() throws -> LibraryMoveOperation? { operation }
  func save(_ operation: LibraryMoveOperation) throws { self.operation = operation }
  func clear() { operation = nil }
}

@MainActor
private final class InMemoryMoveToLocalOperationStore: LibraryMoveToLocalOperationStoring {
  var operation: LibraryMoveToLocalOperation?

  func load() throws -> LibraryMoveToLocalOperation? { operation }
  func save(_ operation: LibraryMoveToLocalOperation) throws { self.operation = operation }
  func clear() { operation = nil }
}

@MainActor
private final class MoveTestDocument: LibraryDocument {
  let database: NoteDatabase
  let fileURL: URL

  init(fileURL: URL, authorDescription: String) throws {
    self.fileURL = fileURL
    self.database = try NoteDatabase(fileURL: fileURL, authorDescription: authorDescription)
  }

  static func open(_ url: URL, _ authorDescription: String) async throws -> any LibraryDocument {
    try MoveTestDocument(fileURL: url, authorDescription: authorDescription)
  }

  func close() async -> Bool { true }
}

@MainActor
private final class MoveTestSelectionStore: LibrarySelectionStoring {
  var selection: LibrarySelection?

  init(selection: LibrarySelection?) {
    self.selection = selection
  }

  func load() throws -> LibrarySelection? { selection }
  func save(_ selection: LibrarySelection) throws { self.selection = selection }
  func clear() { selection = nil }
}

@MainActor
private final class MoveCandidateHistoryStore: LibraryCandidateHistoryStoring {
  func contains(_ identifier: String) -> Bool { false }
  func markHandled(_ identifier: String) {}
}

@MainActor
private final class MoveUnavailableSetupCoordinator: LibrarySetupCoordinating {
  func pendingOperation() throws -> LibrarySetupOperation? { nil }

  func initialize(
    from sourceURL: URL,
    at destinationURL: URL,
    location: LibraryStorageLocation,
    iCloudIdentityTokenData: Data?,
    adoptExistingDestination: Bool
  ) async throws -> LibrarySetupOperation {
    throw LibraryControllerError.setupNotAvailable
  }

  func resume(_ operation: LibrarySetupOperation) async throws -> LibrarySetupOperation {
    throw LibraryControllerError.setupNotAvailable
  }

  func complete(_ operation: LibrarySetupOperation) {}
}

@MainActor
private final class FailingMoveCoordinator: LibraryMoveCoordinating {
  func pendingOperation() throws -> LibraryMoveOperation? { nil }

  func move(
    database: NoteDatabase,
    to destinationURL: URL,
    iCloudIdentityTokenData: Data
  ) async throws -> LibraryMoveOperation {
    throw MoveTestError.interrupted
  }

  func resume(_ operation: LibraryMoveOperation) async throws -> LibraryMoveOperation {
    throw MoveTestError.interrupted
  }

  func complete(_ operation: LibraryMoveOperation) {}
}
