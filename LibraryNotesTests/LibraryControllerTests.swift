// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

@testable import Library_Notes
import LibraryNotesCore
import XCTest

@MainActor
final class LibraryControllerTests: XCTestCase {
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

  func testIncompleteSelectionShowsSetupWithoutOpeningDocument() async {
    let store = InMemoryLibrarySelectionStore(
      selection: LibrarySelection(location: .local, isSetupComplete: false)
    )
    var didOpen = false
    let controller = LibraryController(
      selectionStore: store,
      locationResolver: testResolver(url: URL(fileURLWithPath: "/tmp/incomplete.libnotes")),
      authorDescription: "test",
      documentOpener: { _, _ in
        didOpen = true
        throw TestError.couldNotOpenDatabase
      }
    )

    do {
      _ = try await controller.openSelectedLibrary()
      XCTFail("Expected setup to be required")
    } catch LibraryControllerError.setupRequired {
      // Expected.
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertFalse(didOpen)
    guard case .setupRequired = controller.state else {
      return XCTFail("Expected setup-required state")
    }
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
