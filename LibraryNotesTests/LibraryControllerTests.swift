// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

@testable import Library_Notes
import LibraryNotesCore
import XCTest

@MainActor
final class LibraryControllerTests: XCTestCase {
  func testOpeningLibraryActivatesWidgetProjectionAndExplicitRefresh() async throws {
    let expectedURL = URL(fileURLWithPath: "/tmp/widget-projection.libnotes")
    let document = try FakeLibraryDocument(fileURL: expectedURL)
    let projection = TestLibraryWidgetProjectionManager()
    let controller = LibraryController(
      selectionStore: InMemoryLibrarySelectionStore(
        selection: LibrarySelection(location: .local, isSetupComplete: true)
      ),
      locationResolver: testResolver(url: expectedURL),
      discoveryService: testDiscoveryService(),
      setupCoordinator: TestLibrarySetupCoordinator(),
      candidateHistoryStore: TestCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { nil },
      widgetProjectionManager: projection,
      documentOpener: { _, _ in document }
    )

    let session = try await controller.openSelectedLibrary()
    controller.refreshWidgetProjection()

    XCTAssertTrue(projection.activatedDatabase === session.database)
    XCTAssertEqual(projection.sourceIdentifier, "default-library:local")
    XCTAssertEqual(projection.sessionGeneration, session.generation)
    XCTAssertEqual(projection.refreshCount, 1)
  }

  func testSetupAndRecoveryPublishWidgetMessages() async {
    let setupProjection = TestLibraryWidgetProjectionManager()
    let setupController = LibraryController(
      selectionStore: InMemoryLibrarySelectionStore(selection: nil),
      locationResolver: LibraryLocationResolver(
        applicationSupportDirectory: { URL(fileURLWithPath: "/local") },
        ubiquityContainerURL: { _ in nil }
      ),
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { _, _, _ in LibraryCloudDiscovery(canonicalURL: nil, duplicateURLs: []) },
        currentICloudIdentityTokenData: { nil },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: TestLibrarySetupCoordinator(),
      candidateHistoryStore: TestCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { URL(fileURLWithPath: "/bundle/library.libnotes") },
      widgetProjectionManager: setupProjection,
      documentOpener: { _, _ in throw TestError.couldNotOpenDatabase }
    )
    _ = try? await setupController.openSelectedLibrary()
    XCTAssertEqual(setupProjection.setupRequiredCount, 1)

    let recoveryProjection = TestLibraryWidgetProjectionManager()
    let recoveryController = LibraryController(
      selectionStore: InMemoryLibrarySelectionStore(
        selection: LibrarySelection(location: .local, isSetupComplete: true)
      ),
      locationResolver: testResolver(url: URL(fileURLWithPath: "/tmp/missing-widget-library.libnotes")),
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { url, _, _ in LibraryCloudDiscovery(canonicalURL: url, duplicateURLs: []) },
        currentICloudIdentityTokenData: { Data([1]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: TestLibrarySetupCoordinator(),
      candidateHistoryStore: TestCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { nil },
      widgetProjectionManager: recoveryProjection,
      documentOpener: { _, _ in throw TestError.couldNotOpenDatabase }
    )
    _ = try? await recoveryController.openSelectedLibrary()
    XCTAssertEqual(recoveryProjection.libraryUnavailableCount, 1)
  }

  func testUnitTestHostIsDetected() {
    XCTAssertTrue(SceneDelegate.isUnitTesting)
  }

  func testSelectionRoundTripsAllPersistedState() throws {
    let suiteName = "LibraryControllerTests.\(UUID().uuidString)"
    let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { userDefaults.removePersistentDomain(forName: suiteName) }
    let store = UserDefaultsLibrarySelectionStore(userDefaults: userDefaults)
    let selection = LibrarySelection(
      location: .iCloud,
      isSetupComplete: true,
      iCloudIdentityTokenData: Data([1, 2, 3])
    )

    try store.save(selection)

    XCTAssertEqual(try store.load(), selection)
  }

  func testLocationResolverUsesCanonicalLocalAndCloudLocations() throws {
    let localRoot = URL(fileURLWithPath: "/application-support")
    let cloudRoot = URL(fileURLWithPath: "/ubiquity-container")
    var requestedContainerIdentifier: String?
    let resolver = LibraryLocationResolver(
      applicationSupportDirectory: { localRoot },
      ubiquityContainerURL: { identifier in
        requestedContainerIdentifier = identifier
        return cloudRoot
      }
    )

    XCTAssertEqual(
      try resolver.url(for: .local),
      localRoot.appendingPathComponent("Library/dogeared.libnotes")
    )
    XCTAssertEqual(
      try resolver.url(for: .iCloud),
      cloudRoot.appendingPathComponent("Documents/dogeared.libnotes")
    )
    XCTAssertEqual(
      requestedContainerIdentifier,
      LibraryLocationResolver.ubiquityContainerIdentifier
    )
  }

  func testConcurrentOpenRequestsShareOneDocumentOpen() async throws {
    let expectedURL = URL(fileURLWithPath: "/tmp/shared-open.libnotes")
    let document = try FakeLibraryDocument(fileURL: expectedURL)
    let openStarted = expectation(description: "document open started")
    let gate = DocumentOpenGate(onWait: { openStarted.fulfill() })
    let controller = makeController(url: expectedURL) { _, _ in
      try await gate.wait()
    }

    let firstRequest = Task { @MainActor in try await controller.openSelectedLibrary() }
    await fulfillment(of: [openStarted])
    let secondRequest = Task { @MainActor in try await controller.openSelectedLibrary() }
    await Task.yield()

    XCTAssertEqual(gate.waitCount, 1)
    gate.resumeFirst(returning: document)
    let firstSession = try await firstRequest.value
    let secondSession = try await secondRequest.value

    XCTAssertEqual(firstSession.generation, secondSession.generation)
    XCTAssertTrue(firstSession.database === secondSession.database)
    XCTAssertEqual(document.closeCount, 0)
  }

  func testFailedOpenCanBeRetried() async throws {
    let expectedURL = URL(fileURLWithPath: "/tmp/retry.libnotes")
    let document = try FakeLibraryDocument(fileURL: expectedURL)
    var openCount = 0
    let controller = makeController(url: expectedURL) { _, _ in
      openCount += 1
      if openCount == 1 {
        throw TestError.couldNotOpenDatabase
      }
      return document
    }

    do {
      _ = try await controller.openSelectedLibrary()
      XCTFail("Expected the first open to fail")
    } catch TestError.couldNotOpenDatabase {
      guard case .recoveryRequired = controller.state else {
        return XCTFail("Expected recovery state after failed open")
      }
    }

    let session = try await controller.retryOpen()

    XCTAssertEqual(openCount, 2)
    XCTAssertTrue(session.database === document.database)
    guard case .ready = controller.state else {
      return XCTFail("Expected ready state after retry")
    }
  }

  func testTeardownClosesDocumentAndInvalidatesGeneration() async throws {
    let expectedURL = URL(fileURLWithPath: "/tmp/teardown.libnotes")
    let document = try FakeLibraryDocument(fileURL: expectedURL)
    let controller = makeController(url: expectedURL) { _, _ in document }
    let session = try await controller.openSelectedLibrary()

    XCTAssertTrue(controller.isCurrent(generation: session.generation))
    let didClose = await controller.tearDown()
    XCTAssertTrue(didClose)

    XCTAssertEqual(document.closeCount, 1)
    XCTAssertFalse(controller.isCurrent(generation: session.generation))
    XCTAssertNil(controller.currentSession)
    guard case .idle = controller.state else {
      return XCTFail("Expected idle state after teardown")
    }
  }

  func testSupersededOpenCannotReplaceNewerLibrary() async throws {
    let expectedURL = URL(fileURLWithPath: "/tmp/superseded.libnotes")
    let staleDocument = try FakeLibraryDocument(fileURL: expectedURL)
    let currentDocument = try FakeLibraryDocument(fileURL: expectedURL)
    let firstOpenStarted = expectation(description: "first open started")
    let secondOpenStarted = expectation(description: "second open started")
    var openStartCount = 0
    let gate = DocumentOpenGate(onWait: {
      openStartCount += 1
      if openStartCount == 1 {
        firstOpenStarted.fulfill()
      } else {
        secondOpenStarted.fulfill()
      }
    })
    let controller = makeController(url: expectedURL) { _, _ in
      try await gate.wait()
    }

    let staleRequest = Task { @MainActor in try await controller.openSelectedLibrary() }
    await fulfillment(of: [firstOpenStarted])
    let didCloseBeforeOpening = await controller.tearDown()
    XCTAssertTrue(didCloseBeforeOpening)

    let currentRequest = Task { @MainActor in try await controller.openSelectedLibrary() }
    await fulfillment(of: [secondOpenStarted])
    XCTAssertEqual(gate.waitCount, 2)
    gate.resume(at: 1, returning: currentDocument)
    let currentSession = try await currentRequest.value
    gate.resume(at: 0, returning: staleDocument)

    do {
      _ = try await staleRequest.value
      XCTFail("Expected the stale open to be rejected")
    } catch LibraryControllerError.supersededOpen {
      // Expected.
    }

    XCTAssertTrue(controller.isCurrent(generation: currentSession.generation))
    XCTAssertTrue(currentSession.database === currentDocument.database)
    XCTAssertEqual(currentDocument.closeCount, 0)
    XCTAssertEqual(staleDocument.closeCount, 1)
  }

  func testFirstLaunchCreatesLocalStarterLibraryWithoutICloud() async throws {
    let starter = URL(fileURLWithPath: "/bundle/library.libnotes")
    let destination = URL(fileURLWithPath: "/local/Library/dogeared.libnotes")
    let setup = TestLibrarySetupCoordinator()
    let document = try FakeLibraryDocument(fileURL: destination)
    let store = InMemoryLibrarySelectionStore(selection: nil)
    let controller = LibraryController(
      selectionStore: store,
      locationResolver: LibraryLocationResolver(
        applicationSupportDirectory: { URL(fileURLWithPath: "/local") },
        ubiquityContainerURL: { _ in nil }
      ),
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { _, _, _ in throw TestError.couldNotOpenDatabase },
        currentICloudIdentityTokenData: { nil },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: setup,
      candidateHistoryStore: TestCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { starter },
      documentOpener: { _, _ in document }
    )

    let session = try await controller.openSelectedLibrary()

    XCTAssertEqual(session.location, .local)
    XCTAssertEqual(setup.initializedSources, [starter])
    XCTAssertEqual(store.selection, LibrarySelection(location: .local, isSetupComplete: true))
  }

  func testFirstLaunchImportsRestoredDocumentIntoICloud() async throws {
    let restored = URL(fileURLWithPath: "/legacy/notes.libnotes")
    let setup = TestLibrarySetupCoordinator()
    let controller = makeAutomaticSetupController(setup: setup)
    controller.setRestoredDocument(restored)

    let session = try await controller.openSelectedLibrary()

    XCTAssertEqual(session.location, .iCloud)
    XCTAssertEqual(setup.initializedSources, [restored])
    XCTAssertTrue(session.recoveryCandidates.isEmpty)
  }

  func testUnreadableLegacyDocumentFallsBackToStarterContent() async throws {
    let restored = URL(fileURLWithPath: "/legacy/missing.libnotes")
    let setup = TestLibrarySetupCoordinator(unreadableSource: restored)
    let controller = makeAutomaticSetupController(setup: setup)
    controller.setRestoredDocument(restored)

    let session = try await controller.openSelectedLibrary()

    XCTAssertEqual(session.location, .iCloud)
    XCTAssertEqual(setup.initializedSources, [restored, URL(fileURLWithPath: "/bundle/library.libnotes")])
    XCTAssertTrue(session.recoveryCandidates.isEmpty)
  }

  private func makeAutomaticSetupController(setup: TestLibrarySetupCoordinator) -> LibraryController {
    makeLaunchController(
      selectionStore: InMemoryLibrarySelectionStore(selection: nil),
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { _, _, _ in LibraryCloudDiscovery(canonicalURL: nil, duplicateURLs: []) },
        currentICloudIdentityTokenData: { Data([1]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: setup,
      documentOpener: { url, _ in try FakeLibraryDocument(fileURL: url) }
    )
  }

  func testUnavailableSelectedLocationShowsRecoveryWithoutOpeningDocument() async {
    let store = InMemoryLibrarySelectionStore(
      selection: LibrarySelection(location: .iCloud, isSetupComplete: true)
    )
    var didOpen = false
    let controller = LibraryController(
      selectionStore: store,
      locationResolver: LibraryLocationResolver(
        applicationSupportDirectory: { URL(fileURLWithPath: "/tmp") },
        ubiquityContainerURL: { _ in nil }
      ),
      authorDescription: "test",
      documentOpener: { _, _ in
        didOpen = true
        throw TestError.couldNotOpenDatabase
      }
    )

    do {
      _ = try await controller.openSelectedLibrary()
      XCTFail("Expected the unavailable location to fail")
    } catch LibraryLocationError.iCloudUnavailable {
      // Expected.
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertFalse(didOpen)
    guard case .recoveryRequired(let failure) = controller.state else {
      return XCTFail("Expected recovery state")
    }
    XCTAssertEqual(failure.selection?.location, .iCloud)
    XCTAssertTrue(failure.error is LibraryLocationError)
  }

  func testFreshInstallAdoptsDiscoveredCloudLibraryAndPersistsAccount() async throws {
    let cloudURL = URL(fileURLWithPath: "/cloud/Documents/dogeared.libnotes")
    let identity = Data([4, 2])
    let store = InMemoryLibrarySelectionStore(selection: nil)
    let setup = TestLibrarySetupCoordinator()
    let document = try FakeLibraryDocument(fileURL: cloudURL)
    var discoveryCount = 0
    let controller = makeLaunchController(
      selectionStore: store,
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { requestedURL, _, _ in
          discoveryCount += 1
          XCTAssertEqual(requestedURL, cloudURL)
          return LibraryCloudDiscovery(canonicalURL: requestedURL, duplicateURLs: [])
        },
        currentICloudIdentityTokenData: { identity },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: setup,
      documentOpener: { _, _ in document }
    )

    let session = try await controller.openSelectedLibrary()

    XCTAssertEqual(session.location, .iCloud)
    XCTAssertEqual(session.fileURL, cloudURL)
    XCTAssertEqual(discoveryCount, 1)
    XCTAssertEqual(
      store.selection,
      LibrarySelection(location: .iCloud, isSetupComplete: true, iCloudIdentityTokenData: identity)
    )
    XCTAssertEqual(setup.initializeCount, 0)
  }

  func testLegacyCandidateInspectionUsesAPrivateSnapshot() throws {
    let directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("Legacy Candidate \(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directoryURL) }
    let sourceURL = directoryURL.appendingPathComponent("Old Library.libnotes")
    do {
      let database = try NoteDatabase(fileURL: sourceURL, authorDescription: "candidate")
      _ = try database.createNote(.simpleTest)
    }
    let sourceBytes = try Data(contentsOf: sourceURL)
    let service = testDiscoveryService()

    let candidates = service.candidates(from: [sourceURL, sourceURL])

    XCTAssertEqual(candidates.count, 1)
    XCTAssertEqual(candidates.first?.summary.activeNoteCount, 1)
    XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes)
  }

  func testMetadataBeforeContentShowsDownloadStateBeforeOpening() async throws {
    let cloudURL = URL(fileURLWithPath: "/cloud/Documents/dogeared.libnotes")
    let downloadStarted = expectation(description: "download started")
    let gate = CloudDiscoveryGate(onWait: downloadStarted.fulfill)
    let document = try FakeLibraryDocument(fileURL: cloudURL)
    var didOpen = false
    let controller = makeLaunchController(
      selectionStore: InMemoryLibrarySelectionStore(selection: nil),
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { url, onDownload, _ in
          onDownload()
          return try await gate.wait(canonicalURL: url)
        },
        currentICloudIdentityTokenData: { Data([1]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: TestLibrarySetupCoordinator(),
      documentOpener: { _, _ in
        didOpen = true
        return document
      }
    )

    let open = Task { @MainActor in try await controller.openSelectedLibrary() }
    await fulfillment(of: [downloadStarted])
    guard case .downloadingCloud = controller.state else {
      return XCTFail("Expected a visible download state")
    }
    XCTAssertFalse(didOpen)

    gate.resume()
    _ = try await open.value
    XCTAssertTrue(didOpen)
  }

  func testMetadataTimeoutDoesNotCreateOrPersistALibrary() async {
    let store = InMemoryLibrarySelectionStore(selection: nil)
    let setup = TestLibrarySetupCoordinator()
    var didOpen = false
    let controller = makeLaunchController(
      selectionStore: store,
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { _, _, _ in throw LibraryDiscoveryError.metadataQueryTimedOut },
        currentICloudIdentityTokenData: { Data([1]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: setup,
      documentOpener: { _, _ in
        didOpen = true
        throw TestError.couldNotOpenDatabase
      }
    )

    do {
      _ = try await controller.openSelectedLibrary()
      XCTFail("Expected discovery to time out")
    } catch LibraryDiscoveryError.metadataQueryTimedOut {
      // Expected.
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertNil(store.selection)
    XCTAssertEqual(setup.initializeCount, 0)
    XCTAssertFalse(didOpen)
    guard case .recoveryRequired = controller.state else {
      return XCTFail("An indeterminate cloud result must be recoverable, not empty setup")
    }
  }

  func testMissingSelectedLibraryDoesNotCreateAReplacement() async {
    let selection = LibrarySelection(location: .local, isSetupComplete: true)
    let store = InMemoryLibrarySelectionStore(selection: selection)
    let setup = TestLibrarySetupCoordinator()
    var didOpen = false
    let controller = makeLaunchController(
      selectionStore: store,
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { _, _, _ in LibraryCloudDiscovery(canonicalURL: nil, duplicateURLs: []) },
        currentICloudIdentityTokenData: { nil },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: setup,
      documentOpener: { _, _ in
        didOpen = true
        throw TestError.couldNotOpenDatabase
      }
    )

    do {
      _ = try await controller.openSelectedLibrary()
      XCTFail("Expected the selected library to be missing")
    } catch LibraryControllerError.selectedLibraryMissing {
      // Expected.
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(store.selection, selection)
    XCTAssertEqual(setup.initializeCount, 0)
    XCTAssertFalse(didOpen)
  }

  func testChangedICloudAccountDoesNotDiscoverOrOpenOldLibrary() async {
    let selection = LibrarySelection(
      location: .iCloud,
      isSetupComplete: true,
      iCloudIdentityTokenData: Data([1])
    )
    var didDiscover = false
    var didOpen = false
    let controller = makeLaunchController(
      selectionStore: InMemoryLibrarySelectionStore(selection: selection),
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { _, _, _ in
          didDiscover = true
          return LibraryCloudDiscovery(canonicalURL: nil, duplicateURLs: [])
        },
        currentICloudIdentityTokenData: { Data([2]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: TestLibrarySetupCoordinator(),
      documentOpener: { _, _ in
        didOpen = true
        throw TestError.couldNotOpenDatabase
      }
    )

    do {
      _ = try await controller.openSelectedLibrary()
      XCTFail("Expected account isolation to stop the open")
    } catch LibraryDiscoveryError.iCloudAccountChanged {
      // Expected.
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertFalse(didDiscover)
    XCTAssertFalse(didOpen)
  }

  func testInterruptedICloudSetupDoesNotResumeUnderDifferentAccount() async {
    let operation = LibrarySetupOperation(
      id: UUID(),
      location: .iCloud,
      destinationURL: URL(fileURLWithPath: "/cloud/Documents/dogeared.libnotes"),
      stagingDirectoryURL: URL(fileURLWithPath: "/recovery/setup"),
      stagedSourceURL: URL(fileURLWithPath: "/recovery/setup/source.libnotes"),
      iCloudIdentityTokenData: Data([1]),
      phase: .staged
    )
    let setup = TestLibrarySetupCoordinator(pending: operation)
    let controller = makeLaunchController(
      selectionStore: InMemoryLibrarySelectionStore(selection: nil),
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { _, _, _ in LibraryCloudDiscovery(canonicalURL: nil, duplicateURLs: []) },
        currentICloudIdentityTokenData: { Data([2]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: setup,
      documentOpener: { _, _ in throw TestError.couldNotOpenDatabase }
    )

    do {
      _ = try await controller.openSelectedLibrary()
      XCTFail("Expected account isolation to stop setup resume")
    } catch LibraryDiscoveryError.iCloudAccountChanged {
      // Expected.
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(setup.resumeCount, 0)
  }

  func testInterruptedSetupResumesBeforeCloudDiscovery() async throws {
    let destinationURL = URL(fileURLWithPath: "/local/Library/dogeared.libnotes")
    let operation = LibrarySetupOperation(
      id: UUID(),
      location: .local,
      destinationURL: destinationURL,
      stagingDirectoryURL: URL(fileURLWithPath: "/recovery/setup"),
      stagedSourceURL: URL(fileURLWithPath: "/recovery/setup/source.libnotes"),
      iCloudIdentityTokenData: nil,
      phase: .published
    )
    let store = InMemoryLibrarySelectionStore(selection: nil)
    let setup = TestLibrarySetupCoordinator(pending: operation)
    let document = try FakeLibraryDocument(fileURL: destinationURL)
    var didDiscover = false
    let controller = makeLaunchController(
      selectionStore: store,
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { _, _, _ in
          didDiscover = true
          return LibraryCloudDiscovery(canonicalURL: nil, duplicateURLs: [])
        },
        currentICloudIdentityTokenData: { nil },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: setup,
      documentOpener: { _, _ in document }
    )

    let session = try await controller.openSelectedLibrary()

    XCTAssertEqual(session.location, .local)
    XCTAssertEqual(setup.resumeCount, 1)
    XCTAssertEqual(setup.completedOperationID, operation.id)
    XCTAssertFalse(didDiscover)
    XCTAssertEqual(store.selection, LibrarySelection(location: .local, isSetupComplete: true))
  }

  func testDownloadedDuplicateIsAddedToReadySession() async throws {
    let directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("Downloaded Duplicate \(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directoryURL) }
    let duplicateURL = directoryURL.appendingPathComponent("dogeared 2.libnotes")
    do {
      let database = try NoteDatabase(fileURL: duplicateURL, authorDescription: "duplicate")
      _ = try database.createNote(.simpleTest)
    }

    let cloudURL = URL(fileURLWithPath: "/cloud/Documents/dogeared.libnotes")
    let document = try FakeLibraryDocument(fileURL: cloudURL)
    var duplicateAvailable: (@MainActor (URL) -> Void)?
    let controller = makeLaunchController(
      selectionStore: InMemoryLibrarySelectionStore(
        selection: LibrarySelection(
          location: .iCloud,
          isSetupComplete: true,
          iCloudIdentityTokenData: Data([1])
        )
      ),
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { url, _, onDuplicateAvailable in
          duplicateAvailable = onDuplicateAvailable
          return LibraryCloudDiscovery(canonicalURL: url, duplicateURLs: [])
        },
        currentICloudIdentityTokenData: { Data([1]) },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: TestLibrarySetupCoordinator(),
      documentOpener: { _, _ in document }
    )

    let initialSession = try await controller.openSelectedLibrary()
    XCTAssertTrue(initialSession.recoveryCandidates.isEmpty)

    let announceDuplicate = try XCTUnwrap(duplicateAvailable)
    announceDuplicate(duplicateURL)

    let updatedSession = try XCTUnwrap(controller.currentSession)
    XCTAssertEqual(updatedSession.recoveryCandidates.map(\.url), [duplicateURL])
    XCTAssertEqual(updatedSession.recoveryCandidates.first?.summary.activeNoteCount, 1)
  }

  func testRegisteringCandidateRefreshesRecoveryState() async throws {
    let directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("Recovery Candidate \(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directoryURL) }
    let candidateURL = directoryURL.appendingPathComponent("Backup.libnotes")
    do {
      let database = try NoteDatabase(fileURL: candidateURL, authorDescription: "recovery")
      _ = try database.createNote(.simpleTest)
    }
    let controller = makeLaunchController(
      selectionStore: InMemoryLibrarySelectionStore(
        selection: LibrarySelection(location: .local, isSetupComplete: true)
      ),
      discoveryService: LibraryDiscoveryService(
        fileExists: { _ in false },
        discoverCloud: { _, _, _ in LibraryCloudDiscovery(canonicalURL: nil, duplicateURLs: []) },
        currentICloudIdentityTokenData: { nil },
        legacyCandidateURLs: { [] }
      ),
      setupCoordinator: TestLibrarySetupCoordinator(),
      documentOpener: { _, _ in throw TestError.couldNotOpenDatabase }
    )
    do {
      _ = try await controller.openSelectedLibrary()
      XCTFail("Expected the selected library to be missing")
    } catch LibraryControllerError.selectedLibraryMissing {
      // Expected.
    }

    controller.registerLegacyCandidate(candidateURL)

    guard case .recoveryRequired(let failure) = controller.state else {
      return XCTFail("Expected recovery to remain visible")
    }
    XCTAssertEqual(failure.candidates.map(\.url), [candidateURL])
  }

  func testConcurrentInitializationRequestsShareOneSetupOperation() async throws {
    let sourceURL = URL(fileURLWithPath: "/imports/legacy.libnotes")
    let destinationURL = URL(fileURLWithPath: "/local/Library/dogeared.libnotes")
    let initializeStarted = expectation(description: "initialization started")
    let gate = SetupOperationGate(
      operation: LibrarySetupOperation(
        id: UUID(),
        location: .local,
        destinationURL: destinationURL,
        stagingDirectoryURL: URL(fileURLWithPath: "/recovery/setup"),
        stagedSourceURL: URL(fileURLWithPath: "/recovery/setup/source.libnotes"),
        iCloudIdentityTokenData: nil,
        phase: .verified
      ),
      onWait: initializeStarted.fulfill
    )
    let setup = TestLibrarySetupCoordinator(initializeGate: gate)
    let document = try FakeLibraryDocument(fileURL: destinationURL)
    let controller = makeLaunchController(
      selectionStore: InMemoryLibrarySelectionStore(selection: nil),
      discoveryService: testDiscoveryService(),
      setupCoordinator: setup,
      documentOpener: { _, _ in document }
    )

    let first = Task { @MainActor in try await controller.initializeLibrary(from: [sourceURL], at: .local) }
    await fulfillment(of: [initializeStarted])
    let second = Task { @MainActor in try await controller.initializeLibrary(from: [sourceURL], at: .local) }
    await Task.yield()
    XCTAssertEqual(setup.initializeCount, 1)

    gate.resume()
    let firstSession = try await first.value
    let secondSession = try await second.value
    XCTAssertEqual(firstSession.generation, secondSession.generation)
    XCTAssertEqual(setup.initializeCount, 1)
  }

  func testPendingSceneRouteIsDeliveredOnlyOnce() {
    let queue = LibrarySceneRouteQueue()
    queue.enqueue(.notebook(restorationActivity: nil, selection: nil))

    XCTAssertNotNil(queue.consume())
    XCTAssertNil(queue.consume())
    XCTAssertEqual(queue.deliveryCount, 1)
  }

  func testNewSceneActivitiesDoNotEmbedALibraryBookmark() throws {
    let study = NSUserActivity.studySession(studyTarget: .note("note-id"))
    let quotes = try NSUserActivity.showRandomQuotes(quoteIdentifiers: [])

    XCTAssertNil(study.legacyLibraryURL)
    XCTAssertNil(quotes.legacyLibraryURL)
    XCTAssertNotNil(study.librarySceneRouteRequest)
    XCTAssertNotNil(quotes.librarySceneRouteRequest)
  }

  func testLegacySceneActivityRemainsANotebookRoute() throws {
    let legacyActivity = NSUserActivity(activityType: LibraryNotesActivityType.legacyOpenNotebook.rawValue)

    let request = try XCTUnwrap(legacyActivity.librarySceneRouteRequest)
    guard case .notebook = request.route else {
      return XCTFail("Expected the legacy activity to restore the notebook")
    }
  }

  func testWidgetLinkWithoutCachedQuoteFallsBackToTheActiveLibrary() throws {
    let directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("Missing Widget Cache \(UUID().uuidString)", isDirectory: true)
    let store = QuoteWidgetStore(containerURL: directoryURL)
    let deepLink = try QuoteWidgetDeepLink(noteId: "missing-note", quoteKey: "missing-quote")

    let activity = try NSUserActivity.quoteOfTheDay(url: deepLink.url, store: store)
    let request = try XCTUnwrap(activity.librarySceneRouteRequest)

    XCTAssertNil(request.legacyLibraryURL)
    guard case .notebook(_, let selection) = request.route else {
      return XCTFail("Expected a widget cache miss to open the active notebook")
    }
    XCTAssertNil(selection)
  }

  func testNotebookQuoteAndStudyRoutesUseTheControllerSessionDatabase() throws {
    let url = URL(fileURLWithPath: "/tmp/scene-routes.libnotes")
    let document = try FakeLibraryDocument(fileURL: url)
    let session = LibrarySession(
      database: document.database,
      fileURL: url,
      location: .local,
      generation: UUID(),
      recoveryCandidates: []
    )
    let sceneDelegate = SceneDelegate()

    let notebook = try XCTUnwrap(sceneDelegate.makeReadyViewController(
      session: session,
      route: .notebook(restorationActivity: nil, selection: nil)
    ) as? NotebookViewController)
    let quoteNavigation = try XCTUnwrap(sceneDelegate.makeReadyViewController(
      session: session,
      route: .randomQuotes([])
    ) as? UINavigationController)
    let quotes = try XCTUnwrap(quoteNavigation.viewControllers.first as? QuotesViewController)
    let study = try XCTUnwrap(sceneDelegate.makeReadyViewController(
      session: session,
      route: .study(.note("note-id"))
    ) as? LibraryStudyRouteViewController)

    XCTAssertTrue(notebook.database === document.database)
    XCTAssertTrue(quotes.database === document.database)
    XCTAssertTrue(study.database === document.database)
  }

  private func makeLaunchController(
    selectionStore: InMemoryLibrarySelectionStore,
    discoveryService: LibraryDiscoveryService,
    setupCoordinator: TestLibrarySetupCoordinator,
    documentOpener: @escaping LibraryController.DocumentOpener
  ) -> LibraryController {
    LibraryController(
      selectionStore: selectionStore,
      locationResolver: LibraryLocationResolver(
        applicationSupportDirectory: { URL(fileURLWithPath: "/local") },
        ubiquityContainerURL: { _ in URL(fileURLWithPath: "/cloud") }
      ),
      discoveryService: discoveryService,
      setupCoordinator: setupCoordinator,
      candidateHistoryStore: TestCandidateHistoryStore(),
      authorDescription: "test",
      starterLibraryURL: { URL(fileURLWithPath: "/bundle/library.libnotes") },
      documentOpener: documentOpener
    )
  }

  private func testDiscoveryService() -> LibraryDiscoveryService {
    LibraryDiscoveryService(
      fileExists: { _ in true },
      discoverCloud: { url, _, _ in LibraryCloudDiscovery(canonicalURL: url, duplicateURLs: []) },
      currentICloudIdentityTokenData: { Data([1]) },
      legacyCandidateURLs: { [] }
    )
  }

  private func makeController(
    url: URL,
    documentOpener: @escaping LibraryController.DocumentOpener
  ) -> LibraryController {
    LibraryController(
      selectionStore: InMemoryLibrarySelectionStore(
        selection: LibrarySelection(location: .local, isSetupComplete: true)
      ),
      locationResolver: testResolver(url: url),
      authorDescription: "test",
      documentOpener: documentOpener
    )
  }

  private func testResolver(url: URL) -> LibraryLocationResolver {
    LibraryLocationResolver(
      applicationSupportDirectory: { url.deletingLastPathComponent().deletingLastPathComponent() },
      ubiquityContainerURL: { _ in nil }
    )
  }
}

@MainActor
private final class InMemoryLibrarySelectionStore: LibrarySelectionStoring {
  var selection: LibrarySelection?

  init(selection: LibrarySelection?) {
    self.selection = selection
  }

  func load() throws -> LibrarySelection? {
    selection
  }

  func save(_ selection: LibrarySelection) throws {
    self.selection = selection
  }

  func clear() {
    selection = nil
  }
}

@MainActor
private final class FakeLibraryDocument: LibraryDocument {
  let database: NoteDatabase
  let fileURL: URL
  private(set) var closeCount = 0

  init(fileURL: URL) throws {
    self.fileURL = fileURL
    let databaseURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("libnotes")
    self.database = try NoteDatabase(fileURL: databaseURL, authorDescription: "fake document")
  }

  func close() async -> Bool {
    closeCount += 1
    return true
  }
}

@MainActor
private final class DocumentOpenGate {
  private let onWait: () -> Void
  private var continuations: [CheckedContinuation<any LibraryDocument, any Error>] = []

  init(onWait: @escaping () -> Void) {
    self.onWait = onWait
  }

  var waitCount: Int {
    continuations.count
  }

  func wait() async throws -> any LibraryDocument {
    onWait()
    return try await withCheckedThrowingContinuation { continuation in
      continuations.append(continuation)
    }
  }

  func resumeFirst(returning document: any LibraryDocument) {
    resume(at: 0, returning: document)
  }

  func resume(at index: Int, returning document: any LibraryDocument) {
    continuations[index].resume(returning: document)
  }
}

@MainActor
private final class TestCandidateHistoryStore: LibraryCandidateHistoryStoring {
  private var identifiers = Set<String>()

  func contains(_ identifier: String) -> Bool { identifiers.contains(identifier) }

  func markHandled(_ identifier: String) { identifiers.insert(identifier) }
}

@MainActor
private final class TestLibraryWidgetProjectionManager: LibraryWidgetProjectionManaging {
  private(set) var activatedDatabase: NoteDatabase?
  private(set) var sourceIdentifier: String?
  private(set) var sessionGeneration: UUID?
  private(set) var refreshCount = 0
  private(set) var setupRequiredCount = 0
  private(set) var libraryUnavailableCount = 0
  private(set) var stopCount = 0

  func activate(database: NoteDatabase, sourceIdentifier: String, sessionGeneration: UUID) {
    activatedDatabase = database
    self.sourceIdentifier = sourceIdentifier
    self.sessionGeneration = sessionGeneration
  }

  func refresh() {
    refreshCount += 1
  }

  func showSetupRequired() {
    setupRequiredCount += 1
  }

  func showLibraryUnavailable() {
    libraryUnavailableCount += 1
  }

  func stop() {
    stopCount += 1
  }
}

@MainActor
private final class TestLibrarySetupCoordinator: LibrarySetupCoordinating {
  init(
    pending: LibrarySetupOperation? = nil,
    initializeGate: SetupOperationGate? = nil,
    unreadableSource: URL? = nil
  ) {
    self.pending = pending
    self.initializeGate = initializeGate
    self.unreadableSource = unreadableSource
  }

  private var pending: LibrarySetupOperation?
  private let initializeGate: SetupOperationGate?
  private let unreadableSource: URL?
  private(set) var initializedSources: [URL] = []
  private(set) var initializeCount = 0
  private(set) var resumeCount = 0
  private(set) var completedOperationID: UUID?

  func pendingOperation() throws -> LibrarySetupOperation? { pending }

  func initialize(
    from sourceURL: URL,
    at destinationURL: URL,
    location: LibraryStorageLocation,
    iCloudIdentityTokenData: Data?,
    adoptExistingDestination: Bool
  ) async throws -> LibrarySetupOperation {
    initializeCount += 1
    initializedSources.append(sourceURL)
    if sourceURL == unreadableSource {
      throw LibrarySetupError.sourceUnavailable(CocoaError(.fileReadNoSuchFile))
    }
    if let initializeGate {
      return try await initializeGate.wait()
    }
    return LibrarySetupOperation(
      id: UUID(),
      location: location,
      destinationURL: destinationURL,
      stagingDirectoryURL: URL(fileURLWithPath: "/recovery/setup"),
      stagedSourceURL: sourceURL,
      iCloudIdentityTokenData: iCloudIdentityTokenData,
      phase: .verified
    )
  }

  func resume(_ operation: LibrarySetupOperation) async throws -> LibrarySetupOperation {
    resumeCount += 1
    var resumed = operation
    resumed.phase = .verified
    return resumed
  }

  func complete(_ operation: LibrarySetupOperation) {
    completedOperationID = operation.id
    pending = nil
  }
}

@MainActor
private final class CloudDiscoveryGate {
  private let onWait: () -> Void
  private var continuation: CheckedContinuation<LibraryCloudDiscovery, any Error>?
  private var canonicalURL: URL?

  init(onWait: @escaping () -> Void) {
    self.onWait = onWait
  }

  func wait(canonicalURL: URL) async throws -> LibraryCloudDiscovery {
    self.canonicalURL = canonicalURL
    onWait()
    return try await withCheckedThrowingContinuation { continuation in
      self.continuation = continuation
    }
  }

  func resume() {
    continuation?.resume(returning: LibraryCloudDiscovery(canonicalURL: canonicalURL, duplicateURLs: []))
    continuation = nil
  }
}

@MainActor
private final class SetupOperationGate {
  private let operation: LibrarySetupOperation
  private let onWait: () -> Void
  private var continuation: CheckedContinuation<LibrarySetupOperation, any Error>?

  init(operation: LibrarySetupOperation, onWait: @escaping () -> Void) {
    self.operation = operation
    self.onWait = onWait
  }

  func wait() async throws -> LibrarySetupOperation {
    onWait()
    return try await withCheckedThrowingContinuation { continuation in
      self.continuation = continuation
    }
  }

  func resume() {
    continuation?.resume(returning: operation)
    continuation = nil
  }
}
