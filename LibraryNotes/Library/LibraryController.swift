// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Combine
import Foundation
import LibraryNotesCore

/// Interface to the open document that stores the library.
@MainActor
protocol LibraryDocument: AnyObject, Sendable {
  var database: NoteDatabase { get }
  var fileURL: URL { get }

  func close() async -> Bool
}

extension NoteDatabaseDocumentWrapper: LibraryDocument {}

struct LibrarySession {
  let database: NoteDatabase
  let fileURL: URL
  let location: LibraryStorageLocation
  let generation: UUID
}

struct LibraryOpenFailure {
  let selection: LibrarySelection?
  let error: any Error
}

enum LibraryOpenState {
  case idle
  case opening(LibrarySelection)
  case setupRequired
  case ready(LibrarySession)
  case recoveryRequired(LibraryOpenFailure)
}

enum LibraryControllerError: Error, LocalizedError {
  case setupRequired
  case supersededOpen

  var errorDescription: String? {
    switch self {
    case .setupRequired:
      "Library setup has not been completed."
    case .supersededOpen:
      "The library open request was replaced by a newer request."
    }
  }
}

/// Manages the single library used by the application.
@MainActor
final class LibraryController {
  typealias DocumentOpener = @MainActor (URL, String) async throws -> any LibraryDocument

  @Published private(set) var state: LibraryOpenState = .idle

  private struct OpenAttempt {
    let id: UUID
    let selection: LibrarySelection
    let generation: UUID
    let task: Task<any LibraryDocument, any Error>
  }

  private struct ActiveLibrary {
    let document: any LibraryDocument
    let session: LibrarySession
  }

  private let selectionStore: any LibrarySelectionStoring
  private let locationResolver: LibraryLocationResolver
  private let authorDescription: String
  private let documentOpener: DocumentOpener

  private var openAttempt: OpenAttempt?
  private var activeLibrary: ActiveLibrary?

  init(
    selectionStore: any LibrarySelectionStoring,
    locationResolver: LibraryLocationResolver,
    authorDescription: String,
    documentOpener: @escaping DocumentOpener
  ) {
    self.selectionStore = selectionStore
    self.locationResolver = locationResolver
    self.authorDescription = authorDescription
    self.documentOpener = documentOpener
  }

  /// Initializes a controller with production defaults.
  /// - Parameters:
  ///   - authorDescription: Human-readable description of the device or process authoring CRDT changes.
  convenience init(
    selectionStore: any LibrarySelectionStoring = UserDefaultsLibrarySelectionStore(),
    locationResolver: LibraryLocationResolver = .live,
    authorDescription: String
  ) {
    self.init(
      selectionStore: selectionStore,
      locationResolver: locationResolver,
      authorDescription: authorDescription,
      documentOpener: { url, authorDescription in
        try await NoteDatabaseDocumentWrapper(fileURL: url, authorDescription: authorDescription)
      }
    )
  }

  var currentSession: LibrarySession? {
    activeLibrary?.session
  }

  func selectedLibrary() throws -> LibrarySelection? {
    try selectionStore.load()
  }

  func recordSelection(_ selection: LibrarySelection) throws {
    try selectionStore.save(selection)
  }

  func clearSelection() {
    selectionStore.clear()
  }

  /// Opens the selected library.
  /// - Returns: The active ``LibrarySession``.
  /// - Throws: ``LibraryControllerError.setupRequired`` if library setup has not finished, or
  ///   ``LibraryControllerError.supersededOpen`` if teardown or a newer transition invalidates the open operation.
  func openSelectedLibrary() async throws -> LibrarySession {
    if let activeLibrary {
      return activeLibrary.session
    }

    let attempt: OpenAttempt
    if let openAttempt {
      attempt = openAttempt
    } else {
      let selection: LibrarySelection?
      do {
        selection = try selectionStore.load()
      } catch {
        state = .recoveryRequired(LibraryOpenFailure(selection: nil, error: error))
        throw error
      }
      guard let selection, selection.isSetupComplete else {
        state = .setupRequired
        throw LibraryControllerError.setupRequired
      }
      let url: URL
      do {
        url = try locationResolver.url(for: selection.location)
      } catch {
        state = .recoveryRequired(LibraryOpenFailure(selection: selection, error: error))
        throw error
      }
      let id = UUID()
      let generation = UUID()
      let documentOpener = documentOpener
      let authorDescription = authorDescription
      let task = Task { @MainActor in
        try await documentOpener(url, authorDescription)
      }
      attempt = OpenAttempt(
        id: id,
        selection: selection,
        generation: generation,
        task: task
      )
      openAttempt = attempt
      state = .opening(selection)
    }

    do {
      let document = try await attempt.task.value
      if let activeLibrary, activeLibrary.document === document {
        return activeLibrary.session
      }
      guard openAttempt?.id == attempt.id else {
        // Cancellation is cooperative, so an invalidated open may still return a document that must be closed.
        _ = await document.close()
        throw LibraryControllerError.supersededOpen
      }

      let session = LibrarySession(
        database: document.database,
        fileURL: document.fileURL,
        location: attempt.selection.location,
        generation: attempt.generation
      )
      activeLibrary = ActiveLibrary(document: document, session: session)
      openAttempt = nil
      state = .ready(session)
      return session
    } catch {
      if openAttempt?.id == attempt.id {
        openAttempt = nil
        state = .recoveryRequired(LibraryOpenFailure(selection: attempt.selection, error: error))
      }
      throw error
    }
  }

  func retryOpen() async throws -> LibrarySession {
    try await openSelectedLibrary()
  }

  /// Cancels an in-progress open and closes the active library, if any.
  /// - Returns: The document's close result, or `true` when no active document needed closing.
  @discardableResult
  func tearDown() async -> Bool {
    openAttempt?.task.cancel()
    openAttempt = nil
    let document = activeLibrary?.document
    activeLibrary = nil
    state = .idle
    return await document?.close() ?? true
  }

  func isCurrent(generation: UUID) -> Bool {
    activeLibrary?.session.generation == generation
  }
}
