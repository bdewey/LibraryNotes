// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import BookKit
import LibraryNotesCore
import os
import SnapKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
protocol BookImporterViewControllerDelegate: AnyObject {
  func bookImporter(_ bookImporter: BookImporterViewController, didStartImporting count: Int)
  func bookImporter(_ bookImporter: BookImporterViewController, didProcess partialCount: Int, of totalCount: Int)
  func bookImporterDidFinishImporting(_ bookImporter: BookImporterViewController)
}

/// Displays a form that lets the user pick a file with book data to import and set parameters for the import job.
final class BookImporterViewController: UIViewController {
  init(
    database: NoteDatabase,
    nativeLibraryCoordinator: NativeLibraryTransferCoordinator? = nil
  ) {
    self.bookImporter = BookImporter(database: database, apiKey: ApiKey.googleBooks)
    self.nativeLibraryCoordinator = nativeLibraryCoordinator ?? NativeLibraryTransferCoordinator(
      database: database,
      commitPendingEdits: {
        try UIApplication.shared.commitPendingLibraryEdits(for: database)
      }
    )
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  weak var delegate: BookImporterViewControllerDelegate?
  private lazy var importForm = UIHostingController(rootView: ImportForm(importAction: importBooks))
  private let bookImporter: BookImporter
  private let nativeLibraryCoordinator: NativeLibraryTransferCoordinator

  override func viewDidLoad() {
    super.viewDidLoad()
    addChild(importForm)
    importForm.didMove(toParent: self)
    view.addSubview(importForm.view)
    importForm.view.snp.makeConstraints { make in
      make.edges.equalToSuperview()
    }
  }

  private func importBooks(importRequests: [BookImportRequest<URL>]) {
    Task {
      do {
        for importRequest in importRequests {
          let url = importRequest.item
          Logger.shared.info("Importing from \(url)")
          guard let importSource = try importRequest.importSource else {
            throw CocoaError(.fileReadUnknown)
          }
          switch importSource {
          case .augmentedBooks(let books):
            await importBooks(books, importRequest: importRequest)
          case .database(let url):
            guard try await importDatabase(at: url) else {
              return
            }
          }
        }
        dismiss(animated: true)
      } catch {
        Logger.shared.error("Import error: \(error)")
        await showMessage(title: "Import Failed", message: error.localizedDescription)
      }
    }
  }

  private func importBooks(_ bookInfo: [AugmentedBook], importRequest: BookImportRequest<some Any>) async {
    delegate?.bookImporter(self, didStartImporting: bookInfo.count)
    await bookImporter.importBooks(request: importRequest.replacingItem(bookInfo)) { [self] processed, total in
      if processed == total || processed % 5 == 0 {
        Logger.shared.info("Processed \(processed) of \(total) books")
      }
      delegate?.bookImporter(self, didProcess: processed, of: total)
    }
    Logger.shared.info("Done with import")
    delegate?.bookImporterDidFinishImporting(self)
  }

  private func importDatabase(at url: URL) async throws -> Bool {
    let preparation = try nativeLibraryCoordinator.prepareImport(from: url)
    let summary = preparation.sourceSummary
    let noteDescription = summary.noteCount == 1 ? "1 note" : "\(summary.noteCount) notes"
    let confirmed = await askForConfirmation(
      title: "Import \(preparation.sourceDisplayName)?",
      message: "Merge \(noteDescription) (\(summary.trashedNoteCount) in Trash) into \(preparation.destinationDisplayName)? Existing records may be updated or deleted. The source file will not be changed.",
      confirmTitle: "Import"
    )
    guard confirmed else {
      nativeLibraryCoordinator.cancel(preparation)
      return false
    }

    delegate?.bookImporter(self, didStartImporting: 1)
    let result: NativeLibraryImportResult
    do {
      result = try await nativeLibraryCoordinator.commit(preparation)
    } catch is NativeLibraryImportNotSavedError {
      let shouldRetry = await askForConfirmation(
        title: "Import Not Yet Saved",
        message: "The merge is in memory and its recovery files were retained. Retry saving without importing again?",
        confirmTitle: "Retry Save"
      )
      guard shouldRetry else { return false }
      result = try await nativeLibraryCoordinator.retryPendingSave()
    }
    delegate?.bookImporter(self, didProcess: 1, of: 1)
    delegate?.bookImporterDidFinishImporting(self)

    let report = result.report
    let message = if report.hasChanges {
      "Added \(report.addedNoteCount), changed \(report.changedNoteCount), and removed \(report.removedNoteCount) notes. \(report.changedRecordCount) stored records changed."
    } else {
      "No changes were needed. This library was already up to date."
    }
    await showMessage(title: "Import Complete", message: message)
    return true
  }

  private func askForConfirmation(title: String, message: String, confirmTitle: String) async -> Bool {
    await withCheckedContinuation { continuation in
      let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
        continuation.resume(returning: false)
      })
      alert.addAction(UIAlertAction(title: confirmTitle, style: .default) { _ in
        continuation.resume(returning: true)
      })
      present(alert, animated: true)
    }
  }

  private func showMessage(title: String, message: String) async {
    await withCheckedContinuation { continuation in
      let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
        continuation.resume()
      })
      present(alert, animated: true)
    }
  }
}

private enum ImportSource {
  case augmentedBooks([AugmentedBook])
  case database(URL)
}

private extension BookImportRequest where Item == URL {
  /// What are we importing?
  var importSource: ImportSource? {
    get throws {
      let values = try item.resourceValues(forKeys: [.contentTypeKey])
      switch values.contentType {
      case .none:
        return nil
      case .some(.libnotes):
        return .database(item)
      case .some(.kvcrdt):
        return .database(item)
      case .some(.json):
        return try .augmentedBooks(loadJSON(url: item))
      case .some(.commaSeparatedText):
        return try .augmentedBooks(AugmentedBook.loadGoodreadsCSV(url: item))
      default:
        return nil
      }
    }
  }

  private func loadJSON(url: URL) throws -> [AugmentedBook] {
    let data = try Data(contentsOf: url)
    let libraryThingBooks = try Array(JSONDecoder().decode([Int: LibraryThingBook].self, from: data).values)
    return libraryThingBooks.map { AugmentedBook($0) }
  }
}
