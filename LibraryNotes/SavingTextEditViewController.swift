// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import BookKit
import Combine
import Foundation
import KeyValueCRDT
import LibraryNotesCore
import LibraryNotesUI
import LinkPresentation
import ObjectiveCTextStorageWrapper
import os
import SnapKit
import SwiftUI
import TextMarkupKit
import UIKit
import UniformTypeIdentifiers

private extension Logger {
  static var textSaving: Logger {
    Logger(subsystem: Bundle.main.bundleIdentifier!, category: "SavingTextEditViewController")
  }
}

extension AugmentedBook {
  func preservingPersonalMetadata(from existingBook: AugmentedBook?) -> AugmentedBook {
    guard let existingBook else { return self }
    var mergedBook = self
    mergedBook.review = existingBook.review
    mergedBook.rating = existingBook.rating
    mergedBook.dateAdded = existingBook.dateAdded
    mergedBook.readingHistory = existingBook.readingHistory
    return mergedBook
  }
}

/// Creates and wraps a TextEditViewController, then watches for changes and saves them to a database.
/// Changes are autosaved on a periodic interval and flushed when this VC closes.
final class SavingTextEditViewController: UIViewController, TextEditViewControllerDelegate {
  /// Holds configuration settings for the view controller.
  private struct RestorationState: Codable {
    var noteIdentifier: String

    /// If true, the initial contents are some sort of placeholder, with no real user value.
    ///
    /// This value determines if this view controller is initially visible in compact environments.
    /// As soon as the user edits anything in this view controller, this will be set to false.
    var containsOnlyDefaultContent: Bool
  }

  /// Designated initializer.
  ///
  /// - Parameters:
  ///   - noteIdentifier: The note identifier we are editing. Defaults to a new UUID.
  ///   - note: The note to edit. Defaults to a new, single-heading Markdown note.
  ///   - database: The database that the note is in.
  ///   - containsOnlyDefaultContent: If true, the initial contents are some sort of placeholder, with no real user value. This value determines if this view controller is initially visible in compact environments.
  ///   - initialSelectedRange: Initial range of selected text. Defaults to nil.
  ///   - autoFirstResponder: If true, this view will become the first responder upon appearing.
  init(
    noteIdentifier: Note.Identifier = UUID().uuidString,
    note: Note = Note(markdown: "# \n"),
    database: NoteDatabase,
    coverImageCache: CoverImageCache,
    containsOnlyDefaultContent: Bool,
    initialSelectedRange: NSRange? = nil,
    autoFirstResponder: Bool = false,
    saveNoteOperation: ((Note) throws -> Void)? = nil
  ) {
    let savedNoteIdentifier = noteIdentifier
    self.noteIdentifier = noteIdentifier
    self.note = note
    self.noteStorage = database
    self.coverImageCache = coverImageCache
    self.initialSelectedRange = initialSelectedRange
    self.autoFirstResponder = autoFirstResponder
    self.imageStorage = NoteScopedImageStorage(identifier: noteIdentifier, database: database)
    self.saveNoteOperation = saveNoteOperation ?? { note in
      try database.updateNote(noteIdentifier: savedNoteIdentifier, updateBlock: { oldNote in
        var mergedNote = note
        mergedNote.copyContentKeysForMatchingContent(from: oldNote)
        mergedNote.metadata.folder = note.metadata.folder
        return mergedNote
      })
    }
    self.restorationState = RestorationState(noteIdentifier: noteIdentifier, containsOnlyDefaultContent: containsOnlyDefaultContent)
    self.textEditViewController = Self.makeTextEditViewController(imageStorage: imageStorage, note: note, initialSelectedRange: initialSelectedRange, autoFirstResponder: autoFirstResponder)
    super.init(nibName: nil, bundle: nil)
    textEditViewController.delegate = self
    let observedNoteIdentifier = noteIdentifier
    self.noteVersionCancellable = database.updatedValuesPublisher
      .receive(on: DispatchQueue.main)
      .filter { scopedKey, _ in scopedKey.scope == observedNoteIdentifier }
      .sink { [weak self] _, _ in
        self?.reloadNoteIfPossible()
      }
    if #available(iOS 16.0, *) {
      self.navigationItem.style = .editor
      let metadata = LPLinkMetadata()
      if let coverImage {
        metadata.imageProvider = NSItemProvider(object: coverImage)
      }
      self.navigationItem.documentProperties = UIDocumentProperties(metadata: metadata)
    }
    setTitleMarkdown(note.metadata.preferredTitle)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private var note: Note
  private let noteStorage: NoteDatabase
  var pendingEditDatabase: NoteDatabase { noteStorage }
  private let saveNoteOperation: (Note) throws -> Void
  private let coverImageCache: CoverImageCache
  private let imageStorage: NoteScopedImageStorage

  private var coverImage: UIImage? {
    get {
      coverImageCache.coverImage(bookID: noteIdentifier, maxSize: 250)
    }
    set {
      if let imageData = newValue?.jpegData(compressionQuality: 0.8) {
        try? noteStorage.writeValue(
          .blob(mimeType: UTType.jpeg.preferredMIMEType!, blob: imageData),
          noteIdentifier: noteIdentifier,
          key: .coverImage
        )
      } else {
        try? noteStorage.writeValue(
          .null,
          noteIdentifier: noteIdentifier,
          key: .coverImage
        )
      }
      coverImageCache.invalidate()
    }
  }

  private var restorationState: RestorationState
  private let initialSelectedRange: NSRange?
  private let autoFirstResponder: Bool
  private let textEditViewController: TextEditViewController
  private var bookHeaderView: BookHeader?

  private static func makeTextEditViewController(
    imageStorage: NoteScopedImageStorage,
    note: Note,
    initialSelectedRange: NSRange?,
    autoFirstResponder: Bool
  ) -> TextEditViewController {
    let viewController = TextEditViewController(imageStorage: imageStorage)
    viewController.markdown = note.text ?? ""
    if let initialSelectedRange {
      viewController.selectedRawTextRange = initialSelectedRange
    }
    viewController.autoFirstResponder = autoFirstResponder
    return viewController
  }

  private var hasUnsavedChanges = false
  var hasPendingEdits: Bool { hasUnsavedChanges }
  private var autosaveTimer: Timer?

  var displayedMarkdown: String { textEditViewController.parsedAttributedString.rawString.string }

  var pendingRecoveryDraft: LibraryEditorRecoveryDraft? {
    guard hasUnsavedChanges else { return nil }
    return LibraryEditorRecoveryDraft(noteIdentifier: noteIdentifier, markdown: displayedMarkdown)
  }

  func replacePendingMarkdown(_ markdown: String) {
    textEditViewController.markdown = markdown
    markPendingEdits()
  }

  private var noteVersionCancellable: AnyCancellable?

  private func reloadNoteIfPossible() {
    let identifier = noteIdentifier
    guard !hasUnsavedChanges else {
      Logger.textSaving.info("Preserving pending edits while a database update is available")
      return
    }
    do {
      try applyDatabaseNote(noteStorage.note(noteIdentifier: identifier))
    } catch NoteDatabaseError.noSuchNote {
      Logger.textSaving.warning("The displayed note \(identifier) is no longer in the active library")
    } catch {
      Logger.textSaving.error("Could not refresh note \(identifier): \(error)")
    }
  }

  private func applyDatabaseNote(_ updatedNote: Note) {
    note = updatedNote
    let updatedMarkdown = updatedNote.text ?? ""
    if textEditViewController.parsedAttributedString.rawString.string != updatedMarkdown {
      textEditViewController.markdown = updatedMarkdown
    }
    setTitleMarkdown(updatedNote.metadata.preferredTitle)
    updateBookHeader(for: updatedNote)
    coverImageCache.invalidate()
    hasUnsavedChanges = false
  }

  private func updateBookHeader(for updatedNote: Note) {
    guard isViewLoaded else { return }
    if let book = updatedNote.metadata.book {
      if let bookHeaderView {
        bookHeaderView.update(book: book)
      } else {
        let bookHeader = BookHeader(
          book: book,
          coverImage: coverImageCache.coverImage(bookID: noteIdentifier, maxSize: 250)
        )
        bookHeader.delegate = self
        bookHeaderView = bookHeader
        textEditViewController.extendedNavigationHeaderView = bookHeader
      }
    } else {
      bookHeaderView = nil
      textEditViewController.extendedNavigationHeaderView = nil
    }
  }

  /// The identifier for the displayed note; nil if the note is not yet saved to the database.
  let noteIdentifier: Note.Identifier

  func setTitleMarkdown(_ markdown: String) {
    let label = UILabel(frame: .zero)
    label.attributedText = ParsedAttributedString(string: markdown, style: .plainText(textStyle: .headline))
    navigationItem.titleView = label
    textEditViewController.navigationTitleView = label
    if #available(iOS 16.0, *) {
      if let metadata = navigationItem.documentProperties?.metadata {
        metadata.title = label.attributedText?.string
        navigationItem.documentProperties?.metadata = metadata
      }
    }
  }

  override var isEditing: Bool {
    get { textEditViewController.isEditing }
    set { textEditViewController.isEditing = newValue }
  }

  func editEndOfDocument() { textEditViewController.editEndOfDocument() }

  override func viewDidLoad() {
    super.viewDidLoad()
    if let book = note.metadata.book {
      let bookHeader = BookHeader(
        book: book,
        coverImage: coverImageCache.coverImage(bookID: noteIdentifier, maxSize: 250)
      )
      bookHeader.delegate = self
      bookHeaderView = bookHeader
      textEditViewController.extendedNavigationHeaderView = bookHeader
    }
    view.addSubview(textEditViewController.view)
    textEditViewController.view.snp.makeConstraints { make in
      make.edges.equalToSuperview()
    }
    addChild(textEditViewController)
    textEditViewController.didMove(toParent: self)
    autosaveTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true, block: { [weak self] _ in
      guard let self else { return }
      MainActor.assumeIsolated {
        if self.hasUnsavedChanges { Logger.textSaving.debug("SavingTextEditViewController: autosave") }
        self.saveIfNeeded()
      }
    })
    navigationItem.largeTitleDisplayMode = .never
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    configureToolbar()
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    configureToolbar()
  }

  @objc private func closeModal() {
    dismiss(animated: true, completion: nil)
  }

  func editBookDetails(book: AugmentedBook, sender: UIBarButtonItem) {
    guard let apiKey = ApiKey.googleBooks else { return }
    let bookViewController = BookEditDetailsViewController(apiKey: apiKey, book: book, coverImage: coverImage, showSkipButton: false)
    bookViewController.delegate = self
    bookViewController.title = "Edit Book Details"
    let navigationController = UINavigationController(rootViewController: bookViewController)
    navigationController.navigationBar.tintColor = .grailTint
    navigationController.modalPresentationStyle = .formSheet
    if #available(iOS 26.0, *) {
      navigationController.preferredTransition = .zoom { _ in
        sender
      }
    }
    present(navigationController, animated: true, completion: nil)
  }

  func insertBookDetails(apiKey: String, sender: UIBarButtonItem) {
    let bookViewController = BookEditDetailsViewController(apiKey: apiKey, showSkipButton: false)
    bookViewController.delegate = self
    bookViewController.title = "Insert Book Details"
    let navigationController = UINavigationController(rootViewController: bookViewController)
    navigationController.navigationBar.tintColor = .grailTint
    navigationController.modalPresentationStyle = .formSheet
    if #available(iOS 26.0, *) {
      navigationController.preferredTransition = .zoom { _ in
        sender
      }
    }
    present(navigationController, animated: true, completion: nil)
  }

  @objc func editOrInsertBookDetails(sender: UIBarButtonItem) {
    if let book = note.metadata.book {
      editBookDetails(book: book, sender: sender)
    } else if let apiKey = ApiKey.googleBooks {
      insertBookDetails(apiKey: apiKey, sender: sender)
    }
  }

  @MainActor
  private func presentReadingHistoryEditor() {
    guard let book = note.metadata.book else { return }
    let editor = ReadingHistoryEditorView(
      history: book.readingHistory,
      onSave: { [weak self] updatedHistory in
        guard let self else { return }
        guard var currentBook = note.metadata.book else { return }
        currentBook.readingHistory = updatedHistory
        note.metadata.book = currentBook
        note.metadata.modifiedTimestamp = Date()
        bookHeaderView?.update(book: currentBook)
        tryUpdateNote()
      },
      onDismiss: { [weak self] in
        self?.dismiss(animated: true, completion: nil)
      }
    )
    let hostingController = UIHostingController(rootView: editor)
    hostingController.title = "Reading History"
    let navigationController = UINavigationController(rootViewController: hostingController)
    navigationController.navigationBar.tintColor = .grailTint
    navigationController.modalPresentationStyle = .formSheet
    present(navigationController, animated: true, completion: nil)
  }

  private static let infoButton = UIBarButtonItem(
    title: "Info",
    image: UIImage(systemName: "info.circle"),
    target: nil,
    action: #selector(editOrInsertBookDetails)
  ).creatingFixedGroup()

  static var centerItemGroups: [UIBarButtonItemGroup] {
    let blockFormatItems: [UIBarButtonItem] = [
      UIBarButtonItem(title: "Heading", image: UIImage(systemName: "number"), target: nil, action: #selector(TextEditingFormattingActions.toggleHeading)),
      UIBarButtonItem(title: "Quote", image: UIImage(systemName: "text.quote"), target: nil, action: #selector(TextEditingFormattingActions.toggleQuote)),
      UIBarButtonItem(title: "Bulleted list", image: UIImage(systemName: "list.bullet"), target: nil, action: #selector(TextEditingFormattingActions.toggleBulletList)),
      UIBarButtonItem(title: "Numbered list", image: UIImage(systemName: "list.number"), target: nil, action: #selector(TextEditingFormattingActions.toggleNumberedList)),
      UIBarButtonItem(title: "Summary", image: UIImage(systemName: "text.insert"), target: nil, action: #selector(TextEditingFormattingActions.toggleSummaryParagraph)),
    ]
    return [
      infoButton,
      .optionalGroup(
        customizationIdentifier: "block-format",
        representativeItem: UIBarButtonItem(title: "Paragraph", image: UIImage(systemName: "paragraphsign")),
        items: blockFormatItems
      ),
      .optionalGroup(
        customizationIdentifier: "format",
        representativeItem: UIBarButtonItem(title: "Format", image: UIImage(systemName: "bold.italic.underline")),
        items: [
          TextEditViewController.toggleBoldfaceBarButtonItem,
          TextEditViewController.toggleItalicsBarButtonItem,
        ]
      ),
    ]
  }

  private static let newNoteButtonItem = NotebookViewController.makeNewNoteButtonItem().creatingFixedGroup()

  private func configureToolbar() {
    navigationItem.customizationIdentifier = "savingTextEditViewController"
    navigationItem.centerItemGroups = Self.centerItemGroups
    if splitViewController?.isCollapsed ?? false {
      navigationController?.isToolbarHidden = false
      toolbarItems = [UIBarButtonItem.flexibleSpace(), NotebookViewController.makeNewNoteButtonItem()]
    } else {
      navigationItem.pinnedTrailingGroup = Self.newNoteButtonItem
    }
  }

  /// Writes a note to storage.
  @MainActor
  private func saveNote() throws {
    Logger.textSaving.debug("SavingTextEditViewController: Updating note \(self.noteIdentifier)")
    try saveNoteOperation(note)
  }

  @MainActor
  private func tryUpdateNote() {
    do {
      try forceSave(preservingBookMetadata: true)
    } catch {
      Logger.textSaving.error("SavingTextEditViewController: Unexpected error saving page: \(error)")
      let alert = UIAlertController(title: "Oops", message: "There was an error saving this note: \(error)", preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
      present(alert, animated: true, completion: nil)
    }
  }

  /// If there is updated markdown, creates a new Note in the background then saves it to storage.
  /// - parameter completion: A block to call after processing changes.
  @MainActor
  func commitPendingEdits() throws {
    assert(Thread.isMainThread)
    guard hasUnsavedChanges else {
      return
    }
    note = try noteForSavingCurrentText()
    try saveNote()
    hasUnsavedChanges = false
  }

  @MainActor
  private func saveIfNeeded() {
    do {
      try commitPendingEdits()
    } catch {
      Logger.textSaving.error("SavingTextEditViewController: Unexpected error saving page: \(error)")
      guard presentedViewController == nil else { return }
      let alert = UIAlertController(title: "Oops", message: "There was an error saving this note: \(error)", preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
      present(alert, animated: true, completion: nil)
    }
  }

  /// Saves the current contents to the database, whether or not hasUnsavedChanges is true.
  private func forceSave(preservingBookMetadata: Bool = false) throws {
    let updatedBook = note.metadata.book
    note = try noteForSavingCurrentText()
    if preservingBookMetadata {
      note.metadata.book = updatedBook
    }
    try saveNote()
    hasUnsavedChanges = false
  }

  private func noteForSavingCurrentText() throws -> Note {
    var refreshedNote: Note
    do {
      refreshedNote = try noteStorage.note(noteIdentifier: noteIdentifier)
    } catch NoteDatabaseError.noSuchNote {
      refreshedNote = note
    }
    refreshedNote.updateMarkdown(textEditViewController.parsedAttributedString.rawString.string)
    return refreshedNote
  }

  /// Inserts an image at the current insertion point.
  private func insertImageData(_ imageData: Data, type: UTType) {
    do {
      try forceSave()
      let reference: String = try imageStorage.storeImageData(imageData, type: type)
      let markdown = "\n\n\(reference)\n\n"
      let initialRange = textEditViewController.selectedRange
      var rawRange = textEditViewController.parsedAttributedString.rawStringRange(forRange: initialRange)
      rawRange.location += markdown.utf16.count
      rawRange.length = 0
      textEditViewController.textView.textStorage.replaceCharacters(in: initialRange, with: markdown)
      textEditViewController.selectedRange = textEditViewController.parsedAttributedString.range(forRawStringRange: rawRange)
    } catch {
      Logger.textSaving.error("Could not save initial image: \(error)")
    }
  }

  func textEditViewControllerDidChangeContents(_ viewController: TextEditViewController) {
    markPendingEdits()
  }

  func markPendingEdits() {
    hasUnsavedChanges = true
    restorationState.containsOnlyDefaultContent = false
  }

  func textEditViewControllerDidClose(_ viewController: TextEditViewController) {
    saveIfNeeded()
    Logger.textSaving.info("SavingTextEditViewController: Flushing and canceling timer")
    Task {
      do {
        Logger.documentIO.info("Closing note editor requested library flush")
        try await noteStorage.flush()
      } catch {
        Logger.textSaving.error("Error saving changes: \(error)")
      }
      autosaveTimer?.invalidate()
      autosaveTimer = nil
    }
  }

  func textEditViewController(_ viewController: TextEditViewController, shareText text: String, sourceRect: CGRect) {
    let title = note.metadata.book?.title ?? note.metadata.title
    let thumbnailImage = try? noteStorage.read(noteIdentifier: noteIdentifier, key: .coverImage).blob
    let quote = AttributedQuote(
      noteId: noteIdentifier,
      key: "selection",
      text: text,
      title: title,
      thumbnailImage: thumbnailImage
    )
    QuoteSharing.present(
      QuoteDisplayModel(quote),
      from: self,
      sourceView: viewController.textView,
      sourceRect: sourceRect
    )
  }

  func testEditViewController(_ viewController: TextEditViewController, hashtagSuggestionsFor hashtag: String) -> [String] {
    let hashtags = (try? noteStorage.allTags) ?? []
    let existingHashtags = hashtags.filter { $0.hasPrefix(hashtag) }

    // Make sure that "hashtag" is in the suggested results
    if existingHashtags.first == hashtag {
      return existingHashtags
    } else {
      return Array([[hashtag], existingHashtags].joined())
    }
  }

  func textEditViewController(_ viewController: TextEditViewController, didAttach book: AugmentedBook) {
    Logger.textSaving.info("Attaching book: \(book.title)")
    note.metadata.book = book
    note.metadata.modifiedTimestamp = Date()
    tryUpdateNote()
  }
}

extension SavingTextEditViewController: NotebookSecondaryViewController {
  nonisolated static var notebookDetailType: String { "SavingTextEditViewController" }

  func userActivityData() throws -> Data {
    try JSONEncoder().encode(restorationState)
  }

  var shouldShowWhenCollapsed: Bool { !restorationState.containsOnlyDefaultContent }

  static func makeFromUserActivityData(data: Data, database: NoteDatabase, coverImageCache: CoverImageCache) throws -> SavingTextEditViewController {
    let restorationState = try JSONDecoder().decode(RestorationState.self, from: data)
    let note = try database.note(noteIdentifier: restorationState.noteIdentifier)

    return SavingTextEditViewController(
      noteIdentifier: restorationState.noteIdentifier,
      note: note,
      database: database,
      coverImageCache: coverImageCache,
      containsOnlyDefaultContent: restorationState.containsOnlyDefaultContent
    )
  }
}

extension SavingTextEditViewController: BookHeaderDelegate {
  func bookHeader(_ bookHeader: BookHeader, didUpdate book: AugmentedBook) {
    Logger.textSaving.info("Updating book: \(book.title)")
    note.metadata.book = book
    note.metadata.modifiedTimestamp = Date()
    tryUpdateNote()
  }

  func bookHeaderDidRequestReadingHistory(_ bookHeader: BookHeader) {
    presentReadingHistoryEditor()
  }
}

extension SavingTextEditViewController: BookEditDetailsViewControllerDelegate {
  public func bookSearchViewController(_ viewController: BookEditDetailsViewController, didSelect book: AugmentedBook, coverImage: UIImage?) {
    self.coverImage = coverImage
    let bookForSaving = book.preservingPersonalMetadata(from: note.metadata.book)
    textEditViewController(textEditViewController, didAttach: bookForSaving)
    let bookHeader = BookHeader(book: bookForSaving, coverImage: coverImage)
    bookHeader.delegate = self
    bookHeaderView = bookHeader
    textEditViewController.extendedNavigationHeaderView = bookHeader
    dismiss(animated: true, completion: nil)
  }

  public func bookSearchViewControllerDidSkip(_ viewController: BookEditDetailsViewController) {
    // NOTHING
  }

  public func bookSearchViewControllerDidCancel(_ viewController: BookEditDetailsViewController) {
    dismiss(animated: true, completion: nil)
  }
}
