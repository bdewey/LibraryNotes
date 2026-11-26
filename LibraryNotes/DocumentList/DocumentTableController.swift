// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import BookKit
import Combine
import LibraryNotesCore
import os
import TextMarkupKit
import UIKit

/// Knows how to perform key actions with the document
@MainActor
public protocol DocumentTableControllerDelegate: AnyObject {
  /// Initiates studying.
  func presentStudySessionViewController(for studySession: StudySession)
  func documentTableDidDeleteDocument(with noteIdentifier: Note.Identifier)
  func showAlert(_ alertMessage: String)
  func showPage(with noteIdentifier: Note.Identifier, shiftFocus: Bool)
  func showQuotes(quotes: [ContentIdentifier], shiftFocus: Bool)
  func documentTableController(_ documentTableController: DocumentTableController, didUpdateWithNoteCount noteCount: Int)
  var documentTableControllerShouldGroupByYearRead: Bool { get }
}

typealias BookCollectionViewSnapshot = NSDiffableDataSourceSnapshot<BookCollectionViewSection, BookCollectionViewItem>

/// Given a notebook, this class can manage a table that displays the hashtags and pages of that notebook.
@MainActor
public final class DocumentTableController: NSObject {
  /// Designated initializer.
  public init(
    collectionView: UICollectionView,
    database: NoteDatabase,
    coverImageCache: CoverImageCache,
    delegate: DocumentTableControllerDelegate
  ) {
    self.collectionView = collectionView
    self.database = database
    let coverImageCache = coverImageCache
    self.coverImageCache = coverImageCache
    self.delegate = delegate

    self.dataSource = BookCollectionViewDataSource(collectionView: collectionView, coverImageCache: coverImageCache, database: database)

    super.init()
    collectionView.delegate = self
    if #available(macCatalyst 15.0, *) {
    } else {
      if FileManager.default.isUbiquitousItem(at: database.fileURL) {
        collectionView.refreshControl = refreshControl
      }
    }
    // Document reloads publish synchronously from the file-access queue.
    self.changedNoteSubscription = database.updatedValuesPublisher
      .receive(on: DispatchQueue.main)
      .filter { [coverImageCache] update in
        if update.0.key == NoteDatabaseKey.coverImage.rawValue {
          coverImageCache.invalidate()
          return true
        }
        return update.0.key == NoteDatabaseKey.metadata.rawValue
      }
      .map(\.0.scope)
      .sink { [weak self] noteIdentifier in
        guard let self else { return }
        var snapshot = dataSource.snapshot()
        let itemsToUpdate = snapshot.itemIdentifiers.filter { $0.matchesNoteIdentifier(noteIdentifier) }
        if !itemsToUpdate.isEmpty {
          snapshot.reconfigureItems(itemsToUpdate)
          dataSource.apply(snapshot, animatingDifferences: false)
        }
      }
  }

  public var dueDate = Date()

  public var bookCount: Int {
    var total = 0
    for section in dataSource.snapshot().sectionIdentifiers where section.includesBooksInBookCount {
      total += dataSource.snapshot(for: section).bookCount
    }
    return total
  }

  private lazy var refreshControl: UIRefreshControl = {
    let control = UIRefreshControl()
    control.addTarget(self, action: #selector(handleRefreshControl), for: .valueChanged)
    return control
  }()

  public var noteIdentifiers: [NoteIdentifierRecord] = [] {
    didSet {
      performUpdates(animated: true)
    }
  }

  /// Delegate.
  private(set) weak var delegate: DocumentTableControllerDelegate?

  private let collectionView: UICollectionView
  private let database: NoteDatabase
  private let coverImageCache: CoverImageCache

  private let dataSource: BookCollectionViewDataSource

  private var changedNoteSubscription: AnyCancellable?

  @MainActor
  public func performUpdates(animated: Bool) {
    let filteredRecordIdentifiers = noteIdentifiers
    let selectedItems = collectionView.indexPathsForSelectedItems?.compactMap { dataSource.itemIdentifier(for: $0) }
    let existingSections = dataSource.snapshot().sectionIdentifiers
    var sectionIsExpanded: [BookCollectionViewSection: Bool] = [:]
    for section in existingSections {
      let sectionSnapshot = dataSource.snapshot(for: section)
      if let firstItem = sectionSnapshot.rootItems.first {
        sectionIsExpanded[section] = sectionSnapshot.isExpanded(firstItem)
      }
    }

    let groupByYearRead = delegate?.documentTableControllerShouldGroupByYearRead ?? false
    let currentYear = Calendar.current.component(.year, from: Date())
    let displayRecords = Self.displayRecords(from: noteIdentifiers, groupByYearRead: groupByYearRead, currentYear: currentYear)
    let recordsBySection = Dictionary(grouping: displayRecords, by: \.section)
    let sections = Self.orderedSections(for: displayRecords)

    var snapshot = BookCollectionViewSnapshot()
    snapshot.appendSections(sections)
    dataSource.apply(snapshot, animatingDifferences: animated)

    for section in sections {
      let records = recordsBySection[section] ?? []
      var sectionSnapshot = sectionSnapshot(for: section, displayRecords: records)
      let isExpanded = sectionIsExpanded[section] ?? section.isExpandedByDefault(currentYear: currentYear)
      if isExpanded {
        sectionSnapshot.expand(sectionSnapshot.rootItems)
      } else {
        sectionSnapshot.collapse(sectionSnapshot.rootItems)
      }
      dataSource.apply(sectionSnapshot, to: section, animatingDifferences: animated)
    }
    selectedItems?.forEach { item in
      guard let indexPath = dataSource.indexPath(for: item) else { return }
      collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
    }
    delegate?.documentTableController(self, didUpdateWithNoteCount: filteredRecordIdentifiers.count)
  }

  func sectionSnapshot(for section: BookCollectionViewSection, displayRecords: [BookDisplayRecord]) -> NSDiffableDataSourceSectionSnapshot<BookCollectionViewItem> {
    var bookSection = NSDiffableDataSourceSectionSnapshot<BookCollectionViewItem>()
    let headerItem = BookCollectionViewItem.header(section, displayRecords.count)
    let items: [BookCollectionViewItem] = displayRecords.map { .book($0.noteIdentifier, section) }
    bookSection.append([headerItem])
    bookSection.append(items, to: headerItem)
    bookSection.expand([headerItem])
    return bookSection
  }
}

struct BookDisplayRecord: Equatable {
  var noteIdentifier: Note.Identifier
  var source: NoteIdentifierRecord
  var section: BookCollectionViewSection
}

// MARK: - Swipe & context menu actions

extension DocumentTableController {
  public func trailingSwipeActionsConfiguration(forRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
    guard let item = dataSource.itemIdentifier(for: indexPath) else {
      return nil
    }
    switch item {
    case .book(let properties, _):
      let actions = availableItemActionConfigurations(properties).reversed().compactMap { $0.asContextualAction() }
      return UISwipeActionsConfiguration(actions: actions)
    case .header:
      return nil
    }
  }

  private func availableItemActionConfigurations(_ noteIdentifier: Note.Identifier) -> [BookAction] {
    let actions: [BookAction?] = [
      .studyItem(noteIdentifier, database: database, delegate: delegate),
      .moveItemToWantToRead(noteIdentifier, in: database),
      .moveItemToCurrentlyReading(noteIdentifier, in: database),
      .moveItemToRead(noteIdentifier, in: database),
      .deleteItem(noteIdentifier, in: database),
    ]
    return actions.compactMap { $0 }
  }
}

// MARK: - Manage selection / keyboard

public extension DocumentTableController {
  func selectItemAtIndexPath(_ indexPath: IndexPath, shiftFocus: Bool) -> Bool {
    guard
      let item = dataSource.itemIdentifier(for: indexPath),
      let section = dataSource.sectionIdentifier(for: indexPath.section)
    else {
      return false
    }
    switch item {
    case .book(let noteIdentifier, _):
      delegate?.showPage(with: noteIdentifier, shiftFocus: shiftFocus)
      return true
    case .header:
      var bookSection = dataSource.snapshot(for: section)
      if bookSection.isExpanded(item) {
        bookSection.collapse([item])
      } else {
        bookSection.expand([item])
      }
      dataSource.apply(bookSection, to: section)
      return false
    }
  }

  func indexPath(noteIdentifier: Note.Identifier) -> IndexPath? {
    let item = dataSource.snapshot().itemIdentifiers.first { $0.matchesNoteIdentifier(noteIdentifier) }
    return item.flatMap { dataSource.indexPath(for: $0) }
  }

  func selectFirstNote() {
    let firstNote = dataSource.snapshot().itemIdentifiers.first(where: { if case .book = $0 { true } else { false } })
    if let firstNote, case .book(let noteIdentifier, _) = firstNote {
      delegate?.showPage(with: noteIdentifier, shiftFocus: false)
    }
  }

  func moveSelectionDown(in collectionView: UICollectionView) {
    let snapshot = dataSource.snapshot()
    guard snapshot.numberOfItems > 0 else { return }
    let nextItemIndex: Int
    if let indexPath = collectionView.indexPathsForSelectedItems?.first,
       let item = dataSource.itemIdentifier(for: indexPath),
       let itemIndex = snapshot.indexOfItem(item)
    {
      nextItemIndex = min(itemIndex + 1, snapshot.numberOfItems - 1)
    } else {
      nextItemIndex = 0
    }
    if let nextIndexPath = dataSource.indexPath(for: snapshot.itemIdentifiers[nextItemIndex]) {
      collectionView.selectItem(at: nextIndexPath, animated: true, scrollPosition: [])
      if let cell = collectionView.cellForItem(at: nextIndexPath) {
        collectionView.scrollRectToVisible(cell.frame, animated: true)
      }
      _ = selectItemAtIndexPath(nextIndexPath, shiftFocus: false)
    }
  }

  func moveSelectionUp(in collectionView: UICollectionView) {
    let snapshot = dataSource.snapshot()
    guard snapshot.numberOfItems > 0 else { return }
    let previousItemIndex: Int
    if let indexPath = collectionView.indexPathsForSelectedItems?.first,
       let item = dataSource.itemIdentifier(for: indexPath),
       let itemIndex = snapshot.indexOfItem(item)
    {
      previousItemIndex = max(itemIndex - 1, 0)
    } else {
      previousItemIndex = snapshot.numberOfItems - 1
    }
    if let previousIndexPath = dataSource.indexPath(for: snapshot.itemIdentifiers[previousItemIndex]) {
      collectionView.selectItem(at: previousIndexPath, animated: true, scrollPosition: [])
      if let cell = collectionView.cellForItem(at: previousIndexPath) {
        collectionView.scrollRectToVisible(cell.frame, animated: true)
      }
      _ = selectItemAtIndexPath(previousIndexPath, shiftFocus: false)
    }
  }
}

// MARK: - UICollectionViewDelegate

extension DocumentTableController: UICollectionViewDelegate {
  public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    if !selectItemAtIndexPath(indexPath, shiftFocus: true) {
      collectionView.deselectItem(at: indexPath, animated: false)
    }
  }

  public func collectionView(
    _ collectionView: UICollectionView,
    contextMenuConfigurationForItemAt indexPath: IndexPath,
    point: CGPoint
  ) -> UIContextMenuConfiguration? {
    guard
      let item = dataSource.itemIdentifier(for: indexPath),
      case .book(let itemProperties, _) = item
    else {
      return nil
    }
    return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
      guard let self else { return nil }
      let menuActions = availableItemActionConfigurations(itemProperties).map { $0.asAction() }
      return UIMenu(title: "", children: menuActions)
    }
  }
}

// MARK: - Display records

extension DocumentTableController {
  static func displayRecords(from noteIdentifiers: [NoteIdentifierRecord], groupByYearRead: Bool, currentYear: Int) -> [BookDisplayRecord] {
    let currentlyReadingNoteIdentifiers = Set(noteIdentifiers.filter { $0.bookSection == .currentlyReading }.map(\.noteIdentifier))
    var displayedItems: Set<BookCollectionViewItem> = []
    return noteIdentifiers.compactMap { record in
      if groupByYearRead,
         record.bookSection == .read,
         record.finishYear == currentYear,
         currentlyReadingNoteIdentifiers.contains(record.noteIdentifier)
      {
        return nil
      }
      let section = section(for: record, groupByYearRead: groupByYearRead)
      let item = BookCollectionViewItem.book(record.noteIdentifier, section)
      guard displayedItems.insert(item).inserted else {
        return nil
      }
      return BookDisplayRecord(
        noteIdentifier: record.noteIdentifier,
        source: record,
        section: section
      )
    }
  }

  static func orderedSections(for displayRecords: [BookDisplayRecord]) -> [BookCollectionViewSection] {
    var sections: [BookCollectionViewSection] = []
    append(.category(.currentlyReading), to: &sections, ifPresentIn: displayRecords)
    append(.category(.wantToRead), to: &sections, ifPresentIn: displayRecords)

    for record in displayRecords {
      switch record.section {
      case .category(.read), .readYear:
        if !sections.contains(record.section) {
          sections.append(record.section)
        }
      case .category:
        break
      }
    }

    append(.category(.other), to: &sections, ifPresentIn: displayRecords)
    return sections
  }

  static func section(for record: NoteIdentifierRecord, groupByYearRead: Bool) -> BookCollectionViewSection {
    let bookSection = record.bookSection ?? .other
    if groupByYearRead, bookSection == .read, let finishYear = record.finishYear {
      return .readYear(finishYear)
    }
    return .category(bookSection)
  }

  static func append(_ section: BookCollectionViewSection, to sections: inout [BookCollectionViewSection], ifPresentIn displayRecords: [BookDisplayRecord]) {
    if displayRecords.contains(where: { $0.section == section }) {
      sections.append(section)
    }
  }

  @objc private func handleRefreshControl() {
    do {
      try database.refresh()
    } catch {
      Logger.shared.error("Unexpected error refreshing file: \(error)")
    }
    Task {
      try? await Task.sleep(nanoseconds: 1000000000)
      refreshControl.endRefreshing()
    }
  }
}
