// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation

/// Device-local record identifying the selected canonical library location.
struct LibrarySelection: Codable, Equatable, Sendable {
  static let currentSchemaVersion = 1

  var schemaVersion: Int

  /// The selected local or iCloud storage location.
  var location: LibraryStorageLocation

  /// Whether setup completed successfully at the selected location.
  var isSetupComplete: Bool

  /// Archived iCloud identity token used to detect account changes and prevent cross-account library adoption.
  var iCloudIdentityTokenData: Data?

  init(
    schemaVersion: Int = Self.currentSchemaVersion,
    location: LibraryStorageLocation,
    isSetupComplete: Bool,
    iCloudIdentityTokenData: Data? = nil
  ) {
    self.schemaVersion = schemaVersion
    self.location = location
    self.isSetupComplete = isSetupComplete
    self.iCloudIdentityTokenData = iCloudIdentityTokenData
  }
}

/// The interface for persisting a ``LibrarySelection``
@MainActor
protocol LibrarySelectionStoring {
  func load() throws -> LibrarySelection?
  func save(_ selection: LibrarySelection) throws
  func clear()
}

enum LibrarySelectionStoreError: Error, LocalizedError {
  case unsupportedSchemaVersion(Int)

  var errorDescription: String? {
    switch self {
    case .unsupportedSchemaVersion(let version):
      "The saved library selection uses unsupported schema version \(version)."
    }
  }
}

/// An implementation of ``LibrarySelectionStoring`` that persists the selection in `UserDefaults`.
struct UserDefaultsLibrarySelectionStore: LibrarySelectionStoring {
  static let selectionKey = "phaseOne.librarySelection"

  let userDefaults: UserDefaults
  let key: String

  init(userDefaults: UserDefaults = .standard, key: String = Self.selectionKey) {
    self.userDefaults = userDefaults
    self.key = key
  }

  func load() throws -> LibrarySelection? {
    guard let data = userDefaults.data(forKey: key) else { return nil }
    let selection = try JSONDecoder().decode(LibrarySelection.self, from: data)
    guard selection.schemaVersion == LibrarySelection.currentSchemaVersion else {
      throw LibrarySelectionStoreError.unsupportedSchemaVersion(selection.schemaVersion)
    }
    return selection
  }

  func save(_ selection: LibrarySelection) throws {
    guard selection.schemaVersion == LibrarySelection.currentSchemaVersion else {
      throw LibrarySelectionStoreError.unsupportedSchemaVersion(selection.schemaVersion)
    }
    try userDefaults.set(JSONEncoder().encode(selection), forKey: key)
  }

  func clear() {
    userDefaults.removeObject(forKey: key)
  }
}
