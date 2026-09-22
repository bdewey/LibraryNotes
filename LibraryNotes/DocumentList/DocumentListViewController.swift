// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import BookKit
import CodableCSV
import Combine
import CoreServices
import CoreSpotlight
import LibraryNotesCore
import MessageUI
import os
import SafariServices
import SnapKit
import UIKit
import UniformTypeIdentifiers
import WidgetKit
import ZIPFoundation

/// Implements a filterable list of documents in an interactive notebook.
final class DocumentListViewController: UIViewController {
  /// Designated initializer.
  init(
    database: NoteDatabase,
    coverImageCache: CoverImageCache
  ) {
    self.database = database
    self.coverImageCache = coverImageCache
    super.init(nibName: nil, bundle: nil)
    // assume we are showing "all notes" initially.
    navigationItem.title = NotebookStructureViewController.StructureIdentifier.read.description
  }

  @available(*, unavailable)
  required init?(coder aDecoder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  public let database: NoteDatabase
  private let coverImageCache: CoverImageCache
  private lazy var nativeLibraryCoordinator = NativeLibraryTransferCoordinator(
    database: database,
    commitPendingEdits: { [database] in
      try UIApplication.shared.commitPendingLibraryEdits(for: database)
    }
  )

  public var focusedStructure: NotebookStructureViewController.StructureIdentifier = .read {
    didSet {
      monitorDatabaseForFocusedStructure()
    }
  }

  var currentSortOrder = UserDefaults.standard.sortOrder {
    didSet {
      monitorDatabaseForFocusedStructure()
      UserDefaults.standard.sortOrder = currentSortOrder
    }
  }

  var currentSearchTerm: String? {
    didSet {
      monitorDatabaseForFocusedStructure()
    }
  }

  var groupByYearRead: Bool = true {
    didSet {
      monitorDatabaseForFocusedStructure()
    }
  }

  private var metadataPipeline: AnyCancellable?

  private func monitorDatabaseForFocusedStructure() {
    title = focusedStructure.longDescription
    metadataPipeline = database.noteIdentifiersPublisher(
      structureIdentifier: focusedStructure,
      sortOrder: currentSortOrder,
      groupByYearRead: groupByYearRead,
      searchTerm: currentSearchTerm
    )
    .catch { error -> Just<[NoteIdentifierRecord]> in
      Logger.shared.error("Error getting note identifiers: \(error)")
      return Just([])
    }
    .sink(receiveValue: { [weak self] noteIdentifiers in
      self?.dataSource.noteIdentifiers = noteIdentifiers
      self?.updateStudySession()
      self?.updateQuoteList()
    })
  }

  @MainActor
  private lazy var dataSource: DocumentTableController = MainActor.assumeIsolated {
    DocumentTableController(
      collectionView: collectionView,
      database: database,
      coverImageCache: coverImageCache,
      delegate: self
    )
  }

  private var databaseSubscription: AnyCancellable?
  private var dueDate: Date {
    get {
      dataSource.dueDate
    }
    set {
      dataSource.dueDate = newValue
      updateStudySession()
    }
  }

  private lazy var collectionView: UICollectionView = {
    var listConfiguration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
    listConfiguration.backgroundColor = .grailSecondaryBackground
    listConfiguration.headerMode = .firstItemInSection
    listConfiguration.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath -> UISwipeActionsConfiguration? in
      guard let self else { return nil }
      return dataSource.trailingSwipeActionsConfiguration(forRowAt: indexPath)
    }
    let layout = UICollectionViewCompositionalLayout.list(using: listConfiguration)
    let view = UICollectionView(frame: .zero, collectionViewLayout: layout)
    view.backgroundColor = .grailBackground
    view.keyboardDismissMode = .onDrag
    return view
  }()

  func showPage(with noteIdentifier: Note.Identifier, shiftFocus: Bool) {
    do {
      let note = try database.note(noteIdentifier: noteIdentifier)
      notebookViewController?.showNoteEditor(noteIdentifier: noteIdentifier, note: note, shiftFocus: shiftFocus)
    } catch {
      Logger.shared.error("Unexpected error loading page: \(error)")
    }
  }

  func selectPage(with noteIdentifier: Note.Identifier) {
    guard let indexPath = dataSource.indexPath(noteIdentifier: noteIdentifier) else {
      return
    }
    collectionView.selectItem(at: indexPath, animated: true, scrollPosition: .top)
  }

  func selectFirstNote() {
    dataSource.selectFirstNote()
  }

  // MARK: - Lifecycle

  override func viewDidLoad() {
    super.viewDidLoad()
    view.addSubview(collectionView)
    collectionView.snp.makeConstraints { make in
      make.top.bottom.left.right.equalToSuperview()
    }
    studySession = try? database.studySession(date: Date())
    dataSource.performUpdates(animated: false)

    let searchController = UISearchController(searchResultsController: nil)
    searchController.searchResultsUpdater = self
    searchController.searchBar.delegate = self
    searchController.showsSearchResultsController = true
    searchController.searchBar.searchTextField.clearButtonMode = .whileEditing
    searchController.obscuresBackgroundDuringPresentation = false
    navigationItem.searchController = searchController

    /// Update the due date as time passes, app foregrounds, etc.
    updateDueDatePipeline = Just(Date())
      .merge(with: makeForegroundDatePublisher(), Timer.publish(every: .hour, on: .main, in: .common).autoconnect())
      .map { Calendar.current.startOfDay(for: $0.addingTimeInterval(.day)) }
      .assign(to: \.dueDate, on: self)
    navigationController?.setToolbarHidden(false, animated: false)
    monitorDatabaseForFocusedStructure()
  }

  func searchBecomeFirstResponder() {
    navigationItem.searchController?.isActive = true
    navigationItem.searchController?.searchBar.becomeFirstResponder()
    Logger.shared.info("Search should be active")
  }

  private var updateDueDatePipeline: AnyCancellable?

  private func makeForegroundDatePublisher() -> AnyPublisher<Date, Never> {
    NotificationCenter.default
      .publisher(for: UIApplication.willEnterForegroundNotification)
      .map { _ in Date() }
      .eraseToAnyPublisher()
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    updateToolbarAndMenu()
  }

  // MARK: - Keyboard support

  override var canBecomeFirstResponder: Bool { true }

  @discardableResult
  override func becomeFirstResponder() -> Bool {
    if collectionView.indexPathsForSelectedItems.isEmpty {
      selectFirstNote()
    }
    return super.becomeFirstResponder()
  }

  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    var didHandleEvent = false
    for press in presses {
      guard let key = press.key else { continue }
      switch key.charactersIgnoringModifiers {
      case UIKeyCommand.inputDownArrow:
        dataSource.moveSelectionDown(in: collectionView)
        didHandleEvent = true
      case UIKeyCommand.inputUpArrow:
        dataSource.moveSelectionUp(in: collectionView)
        didHandleEvent = true
      case "\t":
        if key.modifierFlags.contains(.shift) {
          notebookViewController?.documentListViewControllerDidRequestChangeFocus(self)
          didHandleEvent = true
        }
      case "\r":
        splitViewController?.show(.secondary)
        didHandleEvent = true
      default:
        break
      }
    }

    if !didHandleEvent {
      super.pressesBegan(presses, with: event)
    }
  }

  /// Stuff we can study based on the current selected documents.
  private var studySession: StudySession? {
    didSet {
      updateToolbarAndMenu()
    }
  }

  @objc private func startStudySession() {
    guard let studySession else { return }
    presentStudySessionViewController(for: studySession)
  }

  @objc private func advanceTime() {
    dueDate = dueDate.addingTimeInterval(7 * .day)
  }

  private func updateStudySession() {
    studySession = try? database.studySession(
      noteIdentifiers: Set(dataSource.noteIdentifiers.map(\.noteIdentifier)),
      date: dueDate
    )
  }

  private var quotesSubscription: AnyCancellable?
  private var quoteIdentifiers: [ContentIdentifier] = [] {
    didSet {
      updateToolbarAndMenu()
    }
  }

  public var quotesPublisher: AnyPublisher<[ContentIdentifier], Error>? {
    willSet {
      quotesSubscription?.cancel()
      quotesSubscription = nil
    }
    didSet {
      quotesSubscription = quotesPublisher?.sink(receiveCompletion: { error in
        Logger.shared.error("Unexpected error getting quotes: \(String(describing: error))")
      }, receiveValue: { [weak self] quoteIdentifiers in
        self?.quoteIdentifiers = quoteIdentifiers
        Logger.shared.debug("Got \(quoteIdentifiers.count) quotes")
      })
    }
  }

  private func updateQuoteList() {
    Logger.shared.info("Updating quote list for hashtag \(self.focusedStructure.hashtag ?? "nil")")
    quotesPublisher = database.promptCollectionPublisher(promptType: .quote, tagged: focusedStructure.hashtag)
  }

  private var progressView: UIProgressView? {
    didSet {
      updateToolbarAndMenu()
    }
  }

  /// The trailing action item is retained while its menu contents change. Replacing an item that
  /// UIKit is in the process of presenting can interrupt its menu transition.
  private lazy var actionsBarButtonItem: UIBarButtonItem = {
    let item = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: nil)
    item.accessibilityIdentifier = "document-list-actions"
    return item
  }()

  private struct ActionsMenuState: Equatable {
    let reviewCount: Int
    let canSendMail: Bool
    let isUITesting: Bool
  }

  private var actionsMenuState: ActionsMenuState?

  private func updateActionsMenuIfNeeded() {
    let newState = ActionsMenuState(
      reviewCount: studySession?.count ?? 0,
      canSendMail: MFMailComposeViewController.canSendMail(),
      isUITesting: AppDelegate.isUITesting
    )
    guard newState != actionsMenuState else { return }
    actionsMenuState = newState
    actionsBarButtonItem.menu = UIMenu(children: [
      actionsMenu,
      Self.sortMenu,
    ])
  }

  /// A `UIBarButtonItem` to display at the bottom of the list view.
  ///
  /// If `progressView` is non-nil (indicating a long-running task is happening), this will be a `UIBarButtonItem` wrapping the progress view.
  /// Otherwise, it will be a `UIBarButtonItem` wrapping a count of the number of books.
  private var displayBarButtonItem: UIBarButtonItem {
    if let progressView {
      return UIBarButtonItem(customView: progressView)
    } else {
      let countLabel = UILabel(frame: .zero)
      let bookCount = dataSource.bookCount
      countLabel.text = bookCount == 1 ? "1 book" : "\(bookCount) books"
      countLabel.font = UIFont.preferredFont(forTextStyle: .caption1)
      countLabel.sizeToFit()
      return UIBarButtonItem(customView: countLabel)
    }
  }

  private func updateToolbarAndMenu() {
    var toolbarItems: [UIBarButtonItem] = []
    if #available(iOS 26.0, *) {
      navigationItem.subtitle = dataSource.bookCount == 1 ? "1 book" : "\(dataSource.bookCount) books"
      toolbarItems = [
        UIBarButtonItem.flexibleSpace(),
      ]
    } else {
      // Fallback on earlier versions
      toolbarItems = [
        UIBarButtonItem.flexibleSpace(),
        displayBarButtonItem,
        UIBarButtonItem.flexibleSpace(),
      ]
    }
    if splitViewController?.isCollapsed ?? false {
      toolbarItems.append(NotebookViewController.makeNewNoteButtonItem())
    }
    self.toolbarItems = toolbarItems

    #if targetEnvironment(macCatalyst)
      if #available(macCatalyst 16.0, *) {
        navigationItem.style = .editor
        let reviewItem = UIBarButtonItem(title: "Review", image: UIImage(systemName: "sparkles.rectangle.stack"), target: self, action: #selector(performReview))
        reviewItem.isEnabled = canPerformAction(reviewItem.action!, withSender: nil)
        navigationItem.trailingItemGroups = [
          reviewItem.creatingFixedGroup(),
        ]
      }
    #else
      updateActionsMenuIfNeeded()
      if navigationItem.rightBarButtonItem !== actionsBarButtonItem {
        navigationItem.rightBarButtonItem = actionsBarButtonItem
      }
    #endif
  }

  @objc func exportToCSV() {
    do {
      let url = try writeToCSV()
      let exportPicker = UIDocumentPickerViewController(forExporting: [url])
      present(exportPicker, animated: true)
    } catch {
      Logger.shared.error("Error exporting CSV: \(error)")
    }
  }

  /// Exports the selection of books in a CSV format that roughly matches the Goodreads CSV format. Opens the share sheet to determine the final disposition of the file.
  private func exportAndShare() {
    let noteIdentifiers = dataSource.noteIdentifiers
    Logger.shared.info("Exporting and sharing \(noteIdentifiers.count) books...")
    do {
      let exportURL = try writeToCSV()
      let activityViewController = UIActivityViewController(activityItems: [exportURL], applicationActivities: nil)
      let popover = activityViewController.popoverPresentationController
      popover?.barButtonItem = navigationItem.rightBarButtonItem
      present(activityViewController, animated: true)
    } catch {
      Logger.shared.error("Error exporting to CSV: \(error)")
    }
  }

  private func writeToCSV() throws -> URL {
    let noteIdentifiers = dataSource.noteIdentifiers
    Logger.shared.info("Exporting and sharing \(noteIdentifiers.count) books...")
    let listFormatter = ListFormatter()
    let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(title ?? "export").csv")
    let writer = try CSVWriter(fileURL: exportURL) {
      $0.headers = ["Title", "Authors", "ISBN", "ISBN13", "My Rating", "Number of Pages", "Year Published", "Original Publication Year", "Date Added", "Publisher", "Private Notes"]
    }
    for noteIdentifier in noteIdentifiers {
      let note = try database.note(noteIdentifier: noteIdentifier.noteIdentifier)
      guard let book = note.book else { continue }
      try writer.write(field: book.title)
      try listFormatter.string(from: book.authors).flatMap { try writer.write(field: $0) }
      try writer.write(field: book.isbn ?? "")
      try writer.write(field: book.isbn13 ?? "")
      try writer.write(field: note.rating?.description ?? "")
      try writer.write(field: book.numberOfPages?.description ?? "")
      try writer.write(field: book.yearPublished?.description ?? "")
      try writer.write(field: book.originalYearPublished?.description ?? "")
      try writer.write(field: LibraryNotesCore.DayComponents(note.metadata.creationTimestamp).description)
      try writer.write(field: book.publisher ?? "")
      try writer.write(field: note.text ?? "")
      try writer.endRow()
    }
    try writer.endEncoding()
    return exportURL
  }

  @objc func exportToZip() {
    Task {
      do {
        let url = try await exportToZip()
        let exportPicker = UIDocumentPickerViewController(forExporting: [url])
        present(exportPicker, animated: true)
      } catch {
        Logger.shared.error("Error exporting to zip: \(error)")
      }
    }
  }

  @objc func exportLibrary() {
    Task {
      do {
        let url = try await nativeLibraryCoordinator.exportLibrary()
        let exportPicker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        present(exportPicker, animated: true)
      } catch {
        Logger.shared.error("Error exporting native library: \(error)")
        showAlert(title: "Export Failed", message: error.localizedDescription)
      }
    }
  }

  private func shareExportedZip() {
    Task {
      do {
        let destinationURL = try await exportToZip()
        let activityViewController = UIActivityViewController(activityItems: [destinationURL], applicationActivities: nil)
        let popover = activityViewController.popoverPresentationController
        popover?.barButtonItem = navigationItem.rightBarButtonItem
        present(activityViewController, animated: true)
      } catch {
        Logger.shared.error("Error exporting to zip: \(error)")
      }
    }
  }

  private func exportToZip() async throws -> URL {
    let noteIdentifiers = dataSource.noteIdentifiers
    Logger.shared.info("Exporting and sharing \(noteIdentifiers.count) books...")

    let progressView = UIProgressView(progressViewStyle: .bar)
    progressView.trackTintColor = .grailGroupedBackground
    progressView.progress = 0
    self.progressView = progressView
    defer {
      self.progressView = nil
    }
    var completedBooks = 0
    await Task.yield()

    let destinationURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent(AppDelegate.appName)
    try? FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
    for noteIdentifier in noteIdentifiers {
      await Task.yield()
      let note = try database.note(noteIdentifier: noteIdentifier.noteIdentifier)
      let fileURL = fileURL(title: note.metadata.exportTitle, directory: destinationURL)
      var buffer = ""
      if let book = note.metadata.book {
        buffer = MarkdownExport.frontmatter(for: book)
      }
      let imageDirectory = fileURL.deletingPathExtension()
      if let coverImage = try? database.read(noteIdentifier: noteIdentifier.noteIdentifier, key: .coverImage).resolved(with: .lastWriterWins) {
        switch coverImage {
        case .blob(mimeType: let mimeType, blob: let data):
          try? FileManager.default.createDirectory(at: imageDirectory, withIntermediateDirectories: false)
          var imageURL = imageDirectory.appendingPathComponent("coverImage")
          if let type = UTType(mimeType: mimeType), let pathExtension = type.preferredFilenameExtension {
            imageURL.appendPathExtension(pathExtension)
          }
          do {
            try data.write(to: imageURL, options: .atomic)
            buffer.append("![Book cover](\(imageDirectory.lastPathComponent)/\(imageURL.lastPathComponent))\n\n")
            await Task.yield()
          } catch {
            Logger.shared.error("Error saving cover image: \(error)")
          }
        case .json, .null, .text: break
        }
      }
      if let text = note.text {
        text.write(to: &buffer)
      }
      if !buffer.isEmpty {
        try buffer.write(to: fileURL, atomically: true, encoding: .utf8)
      }
      completedBooks += 1
      progressView.progress = Float(completedBooks) / Float(noteIdentifiers.count)
    }
    let zipArchiveURL = destinationURL.deletingLastPathComponent().appendingPathComponent(AppDelegate.appName).appendingPathExtension("zip")
    let zipResult = await Task.detached {
      try FileManager.default.zipItem(at: destinationURL, to: zipArchiveURL, compressionMethod: .deflate)
    }.result
    switch zipResult {
    case .failure(let error):
      Logger.shared.error("Error creating zip archive: \(error)")
      throw error
    case .success: break
    }
    Logger.shared.info("Exported notes to \(destinationURL)")
    return zipArchiveURL
  }

  private func fileURL(title: String, directory: URL) -> URL {
    let sanitizedName = (title.isEmpty ? "untitled" : title)
      .lowercased()
      .whitespaceCondensed()
      .sanitized()
    var url = directory.appendingPathComponent(sanitizedName).appendingPathExtension("md")
    var uniquifier = 0
    while FileManager.default.fileExists(atPath: url.path) {
      uniquifier += 1
      url = directory.appendingPathComponent("\(sanitizedName)-\(uniquifier)").appendingPathExtension("md")
    }
    return url
  }

  @objc func performReview() {
    guard let studySession, !studySession.isEmpty else { return }
    #if targetEnvironment(macCatalyst)
      UIApplication.shared.activateStudySessionScene(studyTarget: .focusStructure(focusedStructure))
    #else
      presentStudySessionViewController(for: studySession)
    #endif
  }
}

// MARK: - Menus

extension DocumentListViewController {
  /// A menu that shows all of the available actions.
  private var actionsMenu: UIMenu {
    UIMenu(title: "", options: .displayInline, children: [
      reviewAction,
      quotesAction,
      librarySettingsAction,
      makePreferredLibraryAction,
      exportMenu,
      importLibraryThingAction,
      sendFeedbackAction,
      advanceTimeAction,
      Self.groupByYearReadCommand,
    ].compactMap { $0 })
  }

  private var librarySettingsAction: UIAction {
    UIAction(title: "Library Settings", image: UIImage(systemName: "externaldrive")) { [weak self] _ in
      self?.showLibrarySettings()
    }
  }

  @objc func showLibrarySettings() {
    guard let controller = (UIApplication.shared.delegate as? AppDelegate)?.libraryController else {
      return
    }
    let settings = LibrarySettingsViewController(libraryController: controller)
    present(UINavigationController(rootViewController: settings), animated: true)
  }

  /// A `UIAction` for importing books from LibraryThing or Goodreads
  private var importLibraryThingAction: UIAction {
    UIAction(title: "Bulk Import", image: UIImage(systemName: "arrow.down.doc")) { [weak self] _ in
      guard let self else { return }
      importBooks()
    }
  }

  private var importBooksKeyCommand: UIKeyCommand {
    UIKeyCommand(input: "I", modifierFlags: [.shift, .command], action: #selector(importBooks))
  }

  @objc func importBooks() {
    Logger.shared.info("Importing from LibraryThing")
    let bookImporterViewController = BookImporterViewController(
      database: database,
      nativeLibraryCoordinator: nativeLibraryCoordinator
    )
    bookImporterViewController.delegate = self
    present(bookImporterViewController, animated: true)
  }

  /// A `UIAction` for showing randomly selected quotes.
  private var quotesAction: UIAction {
    UIAction(title: "Random Quotes", image: UIImage(systemName: "text.quote")) { [weak self] _ in
      self?.showRandomQuotes()
    }
  }

  private var makePreferredLibraryAction: UIAction {
    UIAction(title: "Make Preferred Library", image: UIImage(systemName: "star")) { [weak self] _ in
      self?.makePreferredLibrary()
    }
  }

  private func makePreferredLibrary() {
    Task {
      do {
        let stats = try await publishPreferredLibraryForQuoteWidget()
        let title = database.fileURL.deletingPathExtension().lastPathComponent
        showAlert(
          title: "Preferred Library Set",
          message: "\(title) will be used for Quote of the Day. Cached \(stats.quoteCount) quotes and \(stats.coverCount) covers."
        )
      } catch {
        Logger.shared.error("Error setting preferred library: \(error)")
        showAlert(message: "Could not make this the preferred library: \(error.localizedDescription)")
      }
    }
  }

  private func publishPreferredLibraryForQuoteWidget() async throws -> QuoteWidgetPublication {
    let store = QuoteWidgetStore()
    let publication = try await QuoteWidgetPublisher(store: store).publish(from: database)
    let databaseByteCount = try publication.databaseURL.map { try Data(contentsOf: $0).count } ?? 0
    try store.writePreferredLibraryBookmark(for: database.fileURL, displayName: publication.sourceLibraryDisplayName)
    WidgetCenter.shared.reloadTimelines(ofKind: "QuoteOfTheDayWidget")
    Logger.shared.info(
      "Published Quote of the Day database for \(publication.sourceLibraryDisplayName, privacy: .public): quotes=\(publication.quoteCount), covers=\(publication.coverCount), firstCoverBytes=\(publication.firstCoverByteCount), databaseBytes=\(databaseByteCount), databaseURL=\(publication.databaseURL?.path ?? "nil", privacy: .public)"
    )
    return publication
  }

  @objc func showRandomQuotes() {
    #if targetEnvironment(macCatalyst)
      UIApplication.shared.activateRandomQuotesScene(quoteIdentifiers: quoteIdentifiers)
    #else
      showQuotes(quotes: quoteIdentifiers, shiftFocus: true)
    #endif
  }

  /// A `UIAction` for reviewing items in the library.
  private var reviewAction: UIAction {
    let itemsToReview = studySession?.count ?? 0
    let reviewAction = UIAction(title: "Review (\(itemsToReview))", image: UIImage(systemName: "sparkles.rectangle.stack")) { [weak self] _ in
      self?.performReview()
    }
    if itemsToReview == 0 {
      reviewAction.attributes.insert(.disabled)
    }
    return reviewAction
  }

  private var exportMenu: UIMenu {
    let libraryAction = UIAction(title: "Library…", image: UIImage(systemName: "books.vertical")) { [weak self] _ in
      self?.exportLibrary()
    }
    let zipAction = UIAction(title: "Zip") { [weak self] _ in
      self?.shareExportedZip()
    }
    let csvAction = UIAction(title: "CSV") { [weak self] _ in
      self?.exportAndShare()
    }
    return UIMenu(title: "Export", image: UIImage(systemName: "arrow.up.forward.app"), children: [libraryAction, csvAction, zipAction])
  }

  private var sendFeedbackAction: UIAction? {
    guard MFMailComposeViewController.canSendMail() else {
      return nil
    }
    return UIAction(title: "Send Feedback", image: UIImage(systemName: "envelope.open")) { [weak self] _ in
      self?.sendFeedback()
    }
  }

  override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
    if action == #selector(sendFeedback) {
      return MFMailComposeViewController.canSendMail()
    } else if action == #selector(performReview) {
      return !studySession.isEmpty
    } else {
      return super.canPerformAction(action, withSender: sender)
    }
  }

  @objc func sendFeedback() {
    Task {
      Logger.shared.info("Sending feedback")
      let mailComposer = MFMailComposeViewController()
      mailComposer.setSubject("\(AppDelegate.appName) Feedback")
      mailComposer.setToRecipients(["librarynotesapp@gmail.com"])
      mailComposer.setMessageBody("Version \(UIApplication.versionString)", isHTML: false)
      if await UIApplication.isTestFlightAsync(), let zippedData = try? LogFileDirectory.shared.makeZippedLog() {
        mailComposer.addAttachmentData(zippedData, mimeType: UTType.zip.preferredMIMEType ?? "application/zip", fileName: "log.zip")
      }
      mailComposer.mailComposeDelegate = self
      present(mailComposer, animated: true)
    }
  }

  private var advanceTimeAction: UIAction? {
    guard AppDelegate.isUITesting else { return nil }
    return UIAction(title: "Advance Time", image: UIImage(systemName: "clock"), identifier: UIAction.Identifier(rawValue: "advance-time")) { [weak self] _ in
      self?.advanceTime()
    }
  }

  static var groupByYearReadCommand: UICommand {
    UICommand(title: "Group By Year Read", image: UIImage(systemName: "calendar"), action: #selector(handleGroupByYearReadCommand), propertyList: "groupByYearRead")
  }

  @objc private func handleGroupByYearReadCommand() {
    groupByYearRead.toggle()
    UIMenuSystem.main.setNeedsRevalidate()
  }

  @objc private func handleSortCommand(_ command: UICommand) {
    guard let rawValue = command.propertyList as? String, let commandSortOrder = NoteIdentifierRecord.SortOrder(rawValue: rawValue) else {
      return
    }
    currentSortOrder = commandSortOrder
    UIMenuSystem.main.setNeedsRevalidate()
  }

  override func validate(_ command: UICommand) {
    guard let rawValue = command.propertyList as? String else {
      return
    }
    if rawValue == "groupByYearRead" {
      command.state = groupByYearRead ? .on : .off
    } else if let commandSortOrder = NoteIdentifierRecord.SortOrder(rawValue: rawValue) {
      command.state = (commandSortOrder == currentSortOrder) ? .on : .off
    }
  }

  static var sortMenu: UIMenu {
    let sortCommands = NoteIdentifierRecord.SortOrder.allCases.map { sortOrder -> UICommand in
      UICommand(title: sortOrder.rawValue, action: #selector(handleSortCommand), propertyList: sortOrder.rawValue)
    }
    return UIMenu(
      title: "Sort",
      image: UIImage(systemName: "arrow.up.arrow.down"),
      children: sortCommands
    )
  }
}

extension DocumentListViewController: MFMailComposeViewControllerDelegate {
  nonisolated func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
    Logger.shared.info("Mail composer finished with result \(result)")
    MainActor.assumeIsolated {
      controller.dismiss(animated: true)
    }
  }
}

extension MFMailComposeResult: @retroactive CustomStringConvertible {
  public var description: String {
    switch self {
    case .cancelled:
      "cancelled"
    case .saved:
      "saved"
    case .sent:
      "sent"
    case .failed:
      "failed"
    @unknown default:
      "unknown"
    }
  }
}

// MARK: - DocumentTableControllerDelegate

extension DocumentListViewController: DocumentTableControllerDelegate {
  func showQuotes(quotes: [ContentIdentifier], shiftFocus: Bool) {
    let quotesVC = QuotesViewController(database: database)
    quotesVC.quoteIdentifiers = quotes
    quotesVC.title = "Random Quotes"
    notebookViewController?.setSecondaryViewController(quotesVC, pushIfCollapsed: shiftFocus)
  }

  func presentStudySessionViewController(for studySession: StudySession) {
    let studyVC = StudyViewController(
      studySession: studySession.shuffling().ensuringUniquePromptCollections().limiting(to: 20),
      database: database,
      delegate: self
    )
    studyVC.title = navigationItem.title
    studyVC.view.tintColor = .grailTint
    studyVC.modalTransitionStyle = .crossDissolve
    studyVC.modalPresentationStyle = .overFullScreen
    present(
      studyVC,
      animated: true,
      completion: nil
    )
  }

  // TODO: This isn't actually called :-(
  func documentTableDidDeleteDocument(with noteIdentifier: Note.Identifier) {
    guard
      let splitViewController,
      splitViewController.viewControllers.count > 1,
      let navigationController = splitViewController.viewControllers.last as? UINavigationController,
      let detailViewController = navigationController.viewControllers.first as? SavingTextEditViewController
    else {
      return
    }
    if detailViewController.noteIdentifier == noteIdentifier {
      // We just deleted the current page. Show a blank document.
      let hashtag: String?
      if case .hashtag(let filteredHashtag) = focusedStructure {
        hashtag = filteredHashtag
      } else {
        hashtag = nil
      }
      let (blankText, _) = Note.makeBlankNoteText(hashtag: hashtag)
      let note = Note(markdown: blankText)
      notebookViewController?.showNoteEditor(noteIdentifier: nil, note: note, shiftFocus: false)
    }
  }

  func showAlert(_ alertMessage: String) {
    showAlert(message: alertMessage)
  }

  func showAlert(message: String) {
    showAlert(title: "Oops", message: message)
  }

  func showAlert(title: String, message: String) {
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
    present(alert, animated: true, completion: nil)
  }

  func documentTableController(_ documentTableController: DocumentTableController, didUpdateWithNoteCount noteCount: Int) {
    updateToolbarAndMenu()
  }

  var documentTableControllerShouldGroupByYearRead: Bool { groupByYearRead }
}

// MARK: - Search

/// Everything needed for search.
/// This is a bunch of little protocols and it's clearer to declare conformance in a single extension.
extension DocumentListViewController: UISearchResultsUpdating, UISearchBarDelegate {
  func updateSearchResults(for searchController: UISearchController) {
    guard searchController.isActive else {
      currentSearchTerm = nil
      updateStudySession()
      return
    }
    currentSearchTerm = searchController.searchBar.text
  }

  func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
    Logger.shared.info("searchBarTextDidEndEditing")
  }

  func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
    currentSearchTerm = nil
  }
}

extension DocumentListViewController: StudyViewControllerDelegate {
  func studyViewController(
    _ studyViewController: StudyViewController,
    didFinishSession session: StudySession
  ) {
    do {
      try database.updateStudySessionResults(session, on: dueDate, buryRelatedPrompts: true)
      updateStudySession()
    } catch {
      Logger.shared.error("Unexpected error recording study session results: \(error)")
    }
  }
}

private extension Note {
  var book: AugmentedBook? {
    metadata.book
  }

  var rating: Int? {
    for hashtag in metadata.tags where hashtag.hasPrefix("#rating/") {
      return hashtag.count - 8
    }
    return 0
  }
}

extension DocumentListViewController: BookImporterViewControllerDelegate {
  func bookImporter(_ bookImporter: BookImporterViewController, didStartImporting count: Int) {
    let progressView = UIProgressView(progressViewStyle: .bar)
    progressView.trackTintColor = .grailGroupedBackground
    progressView.progress = 0
    self.progressView = progressView
  }

  func bookImporter(_ bookImporter: BookImporterViewController, didProcess partialCount: Int, of totalCount: Int) {
    // Only fill 95% of the progress bar with book progress, saving the final 5% for saving the content
    // to the database.
    let newProgress = Float(partialCount) / (Float(totalCount) * 1.05)
    progressView?.progress = newProgress
    Logger.shared.debug("toolbar progress = \(newProgress)")
  }

  func bookImporterDidFinishImporting(_ bookImporter: BookImporterViewController) {
    progressView?.progress = 1
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
      self.progressView = nil
    }
  }
}

private extension BookNoteMetadata {
  var exportTitle: String {
    if let book {
      "\(book.title) \(book.authors.joined(separator: " "))"
    } else {
      title
    }
  }
}
