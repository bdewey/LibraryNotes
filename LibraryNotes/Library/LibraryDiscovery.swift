// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Foundation
import LibraryNotesCore

struct LibraryCandidate: Equatable, Identifiable {
  let id: String
  let url: URL
  let displayName: String
  let summary: NativeLibraryContentSummary
}

struct LibraryCloudDiscovery {
  let canonicalURL: URL?
  let duplicateURLs: [URL]
}

@MainActor
protocol LibraryCandidateHistoryStoring {
  func contains(_ identifier: String) -> Bool
  func markHandled(_ identifier: String)
}

struct UserDefaultsLibraryCandidateHistoryStore: LibraryCandidateHistoryStoring {
  static let handledKey = "phaseOne.handledLibraryCandidates"

  let userDefaults: UserDefaults
  let key: String

  init(userDefaults: UserDefaults = .standard, key: String = Self.handledKey) {
    self.userDefaults = userDefaults
    self.key = key
  }

  func contains(_ identifier: String) -> Bool {
    Set(userDefaults.stringArray(forKey: key) ?? []).contains(identifier)
  }

  func markHandled(_ identifier: String) {
    var identifiers = Set(userDefaults.stringArray(forKey: key) ?? [])
    identifiers.insert(identifier)
    userDefaults.set(Array(identifiers).sorted(), forKey: key)
  }
}

enum LibraryDiscoveryError: Error, LocalizedError {
  case metadataQueryCouldNotStart
  case metadataQueryTimedOut
  case downloadTimedOut(String)
  case iCloudIdentityUnavailable
  case iCloudAccountChanged

  var errorDescription: String? {
    switch self {
    case .metadataQueryCouldNotStart:
      "Dogeared could not search iCloud Drive for your library."
    case .metadataQueryTimedOut:
      "Dogeared could not determine whether your iCloud library exists. Try again when iCloud Drive is available."
    case .downloadTimedOut(let filename):
      "\(filename) was found in iCloud, but its contents are not available yet. Try downloading it again."
    case .iCloudIdentityUnavailable:
      "Dogeared could not verify the current iCloud account."
    case .iCloudAccountChanged:
      "The iCloud account is different from the account selected for this library."
    }
  }
}

@MainActor
struct LibraryDiscoveryService {
  typealias CloudDiscovery = @MainActor (
    URL,
    @escaping @MainActor () -> Void,
    @escaping @MainActor (URL) -> Void
  ) async throws -> LibraryCloudDiscovery

  var fileExists: (URL) -> Bool
  var discoverCloud: CloudDiscovery
  var currentICloudIdentityTokenData: () throws -> Data?
  var legacyCandidateURLs: () -> [URL]
  var automaticMigrationSource: (URL?) -> URL? = { $0 }

  func candidates(from urls: [URL], excluding excludedURL: URL? = nil) -> [LibraryCandidate] {
    var identities = Set<String>()
    return urls.compactMap { url in
      guard excludedURL.map({ !Self.refersToSameFile(url, $0) }) ?? true else { return nil }
      let stagingDirectoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("Library Candidate \(UUID().uuidString)", isDirectory: true)
      guard (try? FileManager.default.createDirectory(
        at: stagingDirectoryURL,
        withIntermediateDirectories: false
      )) != nil else {
        return nil
      }
      defer { try? FileManager.default.removeItem(at: stagingDirectoryURL) }
      let snapshotter = NativeLibrarySourceSnapshotter()
      guard let stagedURL = try? snapshotter.captureSourceAndConflicts(url, in: stagingDirectoryURL),
            let summary = try? NoteDatabase(
              fileURL: stagedURL,
              authorDescription: "Library discovery",
              coordinatesFileAccess: false
            ).nativeLibraryContentSummary()
      else {
        return nil
      }
      let identity = Self.fileIdentity(for: url)
      guard identities.insert(identity).inserted else { return nil }
      return LibraryCandidate(
        id: identity,
        url: url,
        displayName: url.lastPathComponent,
        summary: summary
      )
    }
  }

  private static func fileIdentity(for url: URL) -> String {
    let keys: Set<URLResourceKey> = [
      .fileResourceIdentifierKey,
      .contentModificationDateKey,
      .fileSizeKey,
    ]
    if let values = try? url.resourceValues(forKeys: keys) {
      let resourceIdentifier = (values.fileResourceIdentifier as? NSObject)?.description ?? url.standardizedFileURL.path
      let modificationDate = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
      return "\(resourceIdentifier)|\(values.fileSize ?? 0)|\(modificationDate)"
    }
    return url.standardizedFileURL.path
  }

  static func refersToSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
    if lhs.standardizedFileURL == rhs.standardizedFileURL { return true }
    let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
    guard let lhsIdentifier = try? lhs.resourceValues(forKeys: keys).fileResourceIdentifier as? NSObject,
          let rhsIdentifier = try? rhs.resourceValues(forKeys: keys).fileResourceIdentifier as? NSObject
    else {
      return false
    }
    return lhsIdentifier.isEqual(rhsIdentifier)
  }
}

extension LibraryDiscoveryService {
  static var live: Self {
    Self(
      fileExists: { FileManager.default.fileExists(atPath: $0.path) },
      discoverCloud: { canonicalURL, downloadStarted, duplicateAvailable in
        try await LiveCloudLibraryDiscovery.discover(
          canonicalURL: canonicalURL,
          downloadStarted: downloadStarted,
          duplicateAvailable: duplicateAvailable
        )
      },
      currentICloudIdentityTokenData: {
        guard let token = FileManager.default.ubiquityIdentityToken else { return nil }
        return try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
      },
      legacyCandidateURLs: {
        var urls: [URL] = []
        if let bookmarkData = try? QuoteWidgetStore().preferredLibraryBookmarkData(),
           let url = Self.resolveBookmark(bookmarkData)
        {
          urls.append(url)
        }
        if let bookmarkData = UserDefaults.standard.data(forKey: "documentURLBookmarkData"),
           let url = Self.resolveBookmark(bookmarkData)
        {
          urls.append(url)
        }
        return urls
      },
      automaticMigrationSource: { restoredURL in
        if let bookmark = UserDefaults.standard.data(forKey: "documentURLBookmarkData") {
          return Self.resolveBookmark(bookmark)
        }
        if let bookmark = try? QuoteWidgetStore().preferredLibraryBookmarkData() {
          return Self.resolveBookmark(bookmark)
        }
        return restoredURL
      }
    )
  }

  private static func resolveBookmark(_ data: Data) -> URL? {
    var isStale = false
    return try? URL(
      resolvingBookmarkData: data,
      options: [.withoutUI],
      relativeTo: nil,
      bookmarkDataIsStale: &isStale
    )
  }
}

@MainActor
private final class LiveCloudLibraryDiscovery {
  private struct CloudItem: Sendable {
    let url: URL
    let downloadingStatus: String?
  }

  private let query = NSMetadataQuery()
  private static var monitoredDuplicateURLs = Set<URL>()
  private var observers: [NSObjectProtocol] = []
  private var continuation: CheckedContinuation<[CloudItem], any Error>?
  private var timeoutTask: Task<Void, Never>?

  static func discover(
    canonicalURL: URL,
    downloadStarted: @escaping @MainActor () -> Void,
    duplicateAvailable: @escaping @MainActor (URL) -> Void
  ) async throws -> LibraryCloudDiscovery {
    let items = try await LiveCloudLibraryDiscovery().queryItems()
    let matchingItems = items.filter { Self.isPlausibleCanonicalSibling($0.url.lastPathComponent) }
    let canonicalItem = matchingItems.first(where: { $0.url.lastPathComponent == LibraryLocationResolver.canonicalFilename })
    var duplicateURLs: [URL] = []
    for duplicateItem in matchingItems where duplicateItem.url.lastPathComponent != LibraryLocationResolver.canonicalFilename {
      if Self.isDownloaded(status: duplicateItem.downloadingStatus, url: duplicateItem.url) {
        duplicateURLs.append(duplicateItem.url)
      } else {
        try? FileManager.default.startDownloadingUbiquitousItem(at: duplicateItem.url)
        monitorDownload(of: duplicateItem.url, completion: duplicateAvailable)
      }
    }

    guard let canonicalItem else {
      return LibraryCloudDiscovery(canonicalURL: nil, duplicateURLs: duplicateURLs)
    }
    let canonicalItemURL = canonicalItem.url
    if !Self.isDownloaded(status: canonicalItem.downloadingStatus, url: canonicalItemURL) {
      downloadStarted()
      try FileManager.default.startDownloadingUbiquitousItem(at: canonicalItemURL)
      let deadline = ContinuousClock.now.advanced(by: .seconds(20))
      while ContinuousClock.now < deadline {
        try Task.checkCancellation()
        if Self.isDownloaded(status: nil, url: canonicalItemURL) { break }
        try await Task.sleep(for: .milliseconds(250))
      }
      guard Self.isDownloaded(status: nil, url: canonicalItemURL) else {
        throw LibraryDiscoveryError.downloadTimedOut(canonicalItemURL.lastPathComponent)
      }
    }
    return LibraryCloudDiscovery(canonicalURL: canonicalURL, duplicateURLs: duplicateURLs)
  }

  private func queryItems() async throws -> [CloudItem] {
    query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
    query.predicate = NSPredicate(
      format: "%K BEGINSWITH[c] %@ AND %K ENDSWITH[c] %@",
      NSMetadataItemFSNameKey,
      "dogeared",
      NSMetadataItemFSNameKey,
      ".libnotes"
    )
    return try await withCheckedThrowingContinuation { continuation in
      self.continuation = continuation
      let center = NotificationCenter.default
      observers.append(center.addObserver(
        forName: .NSMetadataQueryDidFinishGathering,
        object: query,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor in self?.finishQuery() }
      })
      guard query.start() else {
        complete(.failure(LibraryDiscoveryError.metadataQueryCouldNotStart))
        return
      }
      timeoutTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(12))
        guard !Task.isCancelled else { return }
        self?.complete(.failure(LibraryDiscoveryError.metadataQueryTimedOut))
      }
    }
  }

  private func finishQuery() {
    query.disableUpdates()
    let items = query.results.compactMap { result -> CloudItem? in
      guard let item = result as? NSMetadataItem,
            let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL
      else {
        return nil
      }
      return CloudItem(
        url: url,
        downloadingStatus: item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
      )
    }
    complete(.success(items))
  }

  private func complete(_ result: Result<[CloudItem], any Error>) {
    guard let continuation else { return }
    self.continuation = nil
    timeoutTask?.cancel()
    timeoutTask = nil
    query.stop()
    let center = NotificationCenter.default
    observers.forEach(center.removeObserver)
    observers.removeAll()
    continuation.resume(with: result)
  }

  private static func isPlausibleCanonicalSibling(_ filename: String) -> Bool {
    filename.range(
      of: #"^dogeared(?: [0-9]+)?\.libnotes$"#,
      options: [.regularExpression, .caseInsensitive]
    ) != nil
  }

  private static func isDownloaded(status: String?, url: URL) -> Bool {
    if status == NSMetadataUbiquitousItemDownloadingStatusCurrent {
      return true
    }
    let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
    return values?.ubiquitousItemDownloadingStatus == .current
  }

  private static func monitorDownload(
    of url: URL,
    completion: @escaping @MainActor (URL) -> Void
  ) {
    guard monitoredDuplicateURLs.insert(url).inserted else { return }
    Task { @MainActor in
      defer { monitoredDuplicateURLs.remove(url) }
      while !Task.isCancelled {
        if isDownloaded(status: nil, url: url) {
          completion(url)
          return
        }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }
}
