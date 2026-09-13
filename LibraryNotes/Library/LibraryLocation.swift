// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation

enum LibraryStorageLocation: String, Codable, Sendable {
  case local
  case iCloud
}

enum LibraryLocationError: Error, LocalizedError {
  case iCloudUnavailable

  var errorDescription: String? {
    switch self {
    case .iCloudUnavailable:
      "iCloud Drive is not currently available."
    }
  }
}

/// Resolves a ``LibraryStorageLocation`` to its canonical URL without creating or validating the library.
@MainActor
struct LibraryLocationResolver {
  static let canonicalFilename = "dogeared.libnotes"
  static let ubiquityContainerIdentifier = "iCloud.org.brians-brain.CommonplaceBookApp"

  var applicationSupportDirectory: () throws -> URL
  var ubiquityContainerURL: (String?) -> URL?

  init(
    applicationSupportDirectory: @escaping () throws -> URL,
    ubiquityContainerURL: @escaping (String?) -> URL?
  ) {
    self.applicationSupportDirectory = applicationSupportDirectory
    self.ubiquityContainerURL = ubiquityContainerURL
  }

  func url(for location: LibraryStorageLocation) throws -> URL {
    switch location {
    case .local:
      return try applicationSupportDirectory()
        .appendingPathComponent("Library", isDirectory: true)
        .appendingPathComponent(Self.canonicalFilename)
    case .iCloud:
      guard let containerURL = ubiquityContainerURL(Self.ubiquityContainerIdentifier) else {
        throw LibraryLocationError.iCloudUnavailable
      }
      return containerURL
        .appendingPathComponent("Documents", isDirectory: true)
        .appendingPathComponent(Self.canonicalFilename)
    }
  }
}

extension LibraryLocationResolver {
  /// The production resolver backed by the application-support directory and iCloud ubiquity container.
  static var live: Self {
    Self(
      applicationSupportDirectory: {
        try FileManager.default.url(
          for: .applicationSupportDirectory,
          in: .userDomainMask,
          appropriateFor: nil,
          create: false
        )
      },
      ubiquityContainerURL: { identifier in
        FileManager.default.url(forUbiquityContainerIdentifier: identifier)
      }
    )
  }
}
