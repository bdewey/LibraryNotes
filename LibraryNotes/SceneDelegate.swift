// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Algorithms
import LibraryNotesCore
import os
import UIKit
import UniformTypeIdentifiers

private extension Logger {
  static var sceneDelegate: Logger { Logger(subsystem: Bundle.main.bundleIdentifier!, category: "SceneDelegate") }
}

/// The activities that this app knows how to handle.
enum LibraryNotesActivityType: String {
  /// Open a specific library
  case openLibrary = "org.brians-brain.LibraryNotes.OpenLibrary"

  /// Start a new study session.
  case studySession = "org.brians-brain.LibraryNotes.StudySession"

  /// Show random quotes
  case showRandomQuotes = "org.brians-brain.LibraryNotes.RandomQuotes"

  /// Open the preferred library at a quote selected by the widget.
  case quoteOfTheDay = "org.brians-brain.LibraryNotes.QuoteOfTheDay"
}

extension NSUserActivity {
  private enum UserInfoKey {
    static let documentURL = "org.brians-brain.GrailDiary.OpenNotebook.URL"
    static let focusStructure = "org.brians-brain.LibraryNotes.FocusStructure"
    static let quoteIdentifiers = "org.brians-brain.LibraryNotes.QuoteIdentifiers"
    static let noteIdentifier = "org.brians-brain.LibraryNotes.NoteIdentifier"
    static let selectedText = "org.brians-brain.LibraryNotes.SelectedText"
  }

  /// A "thing" that can be studied in a notebook.
  enum StudyTarget {
    /// An entire section of a notebook.
    case focusStructure(NotebookStructureViewController.StructureIdentifier)

    /// A single note in a notebook.
    case note(Note.Identifier)

    init?(rawValue: String) {
      if let focusStructureString = rawValue.suffixIfHasPrefix("focus-structure:"), let focusStructure = NotebookStructureViewController.StructureIdentifier(rawValue: focusStructureString) {
        self = .focusStructure(focusStructure)
      } else if let noteIdentifier = rawValue.suffixIfHasPrefix("note-identifier:") {
        self = .note(noteIdentifier)
      } else {
        return nil
      }
    }

    var rawValue: String {
      switch self {
      case .note(let identifier):
        "note-identifier:\(identifier)"
      case .focusStructure(let identifier):
        "focus-structure:\(identifier.rawValue)"
      }
    }
  }

  /// Creates an ``NSUserActivity`` for opening the library at ``url``.
  static func openLibrary(at url: URL) throws -> NSUserActivity {
    let urlData = try url.bookmarkData()
    let activity = NSUserActivity(activityType: LibraryNotesActivityType.openLibrary.rawValue)
    activity.title = "Open Library"
    activity.addUserInfoEntries(from: [UserInfoKey.documentURL: urlData])
    return activity
  }

  /// Gets the URL of the library to open.
  var libraryURL: URL {
    get throws {
      guard let urlData = userInfo?[UserInfoKey.documentURL] as? Data else {
        throw GenericLocalizedError(errorDescription: "Activity does not have \(UserInfoKey.documentURL)")
      }
      var isStale = false
      return try URL(resolvingBookmarkData: urlData, bookmarkDataIsStale: &isStale)
    }
  }

  var quoteIdentifiers: [ContentIdentifier] {
    get throws {
      guard
        let data = userInfo?[UserInfoKey.quoteIdentifiers] as? Data,
        let identifiers = try? JSONDecoder().decode([ContentIdentifier].self, from: data)
      else {
        throw GenericLocalizedError(errorDescription: "Activity does not have \(UserInfoKey.quoteIdentifiers)")
      }
      return identifiers
    }
  }

  /// The "thing" this activity says we should study.
  var studyTarget: StudyTarget {
    get throws {
      guard
        let rawValue = userInfo?[UserInfoKey.focusStructure] as? String,
        let studyTarget = StudyTarget(rawValue: rawValue)
      else {
        throw GenericLocalizedError(errorDescription: "Could not get focusStructure from activity")
      }
      return studyTarget
    }
  }

  /// Constructs an `NSUserActivity` for studying a target in a database.
  static func studySession(databaseURL: URL, studyTarget: StudyTarget) throws -> NSUserActivity {
    let activity = NSUserActivity(activityType: LibraryNotesActivityType.studySession.rawValue)
    activity.requiredUserInfoKeys = [UserInfoKey.documentURL, UserInfoKey.focusStructure]
    let bookmarkData = try databaseURL.bookmarkData()
    activity.addUserInfoEntries(from: [
      UserInfoKey.documentURL: bookmarkData,
      UserInfoKey.focusStructure: studyTarget.rawValue,
    ])
    return activity
  }

  static func showRandomQuotes(databaseURL: URL, quoteIdentifiers: [ContentIdentifier]) throws -> NSUserActivity {
    let activity = NSUserActivity(activityType: LibraryNotesActivityType.showRandomQuotes.rawValue)
    activity.requiredUserInfoKeys = [UserInfoKey.documentURL, UserInfoKey.quoteIdentifiers]
    let bookmarkData = try databaseURL.bookmarkData()
    let identifierData = try JSONEncoder().encode(quoteIdentifiers)
    activity.addUserInfoEntries(from: [
      UserInfoKey.documentURL: bookmarkData,
      UserInfoKey.quoteIdentifiers: identifierData,
    ])
    return activity
  }

  static func quoteOfTheDay(url: URL, store: QuoteWidgetStore = QuoteWidgetStore()) throws -> NSUserActivity {
    let deepLink = try QuoteWidgetDeepLink(url: url)
    let bookmarkData = try store.preferredLibraryBookmarkData()
    let activity = NSUserActivity(activityType: LibraryNotesActivityType.quoteOfTheDay.rawValue)
    activity.title = "Quote of the Day"
    var userInfo: [String: Any] = [UserInfoKey.documentURL: bookmarkData]
    if let candidate = try? store.readCandidates().first(where: {
      $0.noteId == deepLink.noteId && $0.quoteKey == deepLink.quoteKey
    }) {
      Logger.sceneDelegate.info(
        "Resolved widget quote: note=\(candidate.noteId), quoteKey=\(candidate.quoteKey), selectedTextLength=\(candidate.selectedText.utf16.count)"
      )
      userInfo[UserInfoKey.noteIdentifier] = candidate.noteId
      userInfo[UserInfoKey.selectedText] = candidate.selectedText
    } else {
      Logger.sceneDelegate.warning(
        "Widget quote was not found in the cache: note=\(deepLink.noteId), quoteKey=\(deepLink.quoteKey); opening the library without a selection"
      )
    }
    activity.addUserInfoEntries(from: userInfo)
    return activity
  }

  var quoteOfTheDaySelection: (noteIdentifier: Note.Identifier, selectedText: String)? {
    guard
      let noteIdentifier = userInfo?[UserInfoKey.noteIdentifier] as? String,
      let selectedText = userInfo?[UserInfoKey.selectedText] as? String
    else {
      return nil
    }
    return (noteIdentifier, selectedText)
  }
}

@objc final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  var studyWindow: UIWindow?
  private(set) var libraryController: LibraryController?

  /// The currently open database
  var database: NoteDatabase?
  /// The top-level UISplitViewController that is showing the note contents.
  var topLevelViewController: NotebookViewController?

  #if targetEnvironment(macCatalyst)
    let toolbarDelegate = ToolbarDelegate()
  #endif

  static var isUITesting: Bool = ProcessInfo.processInfo.arguments.contains("--uitesting")
  static var isUnitTesting: Bool {
    ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
  }

  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    Logger.sceneDelegate.info("\(#function) Connecting a new scene to a scene session (self = \(String(describing: self))")
    guard let windowScene = scene as? UIWindowScene else { return }
    let window = UIWindow(windowScene: windowScene)
    if Self.isUnitTesting {
      let viewController = UIViewController()
      viewController.view.backgroundColor = .grailBackground
      window.rootViewController = viewController
      window.makeKeyAndVisible()
      self.window = window
      return
    }
    libraryController = (UIApplication.shared.delegate as? AppDelegate)?.libraryController
    var isConfigured = false

    for userActivity in connectionOptions.userActivities {
      Logger.sceneDelegate.trace("Will consider connectionOptions.userActivity \(userActivity.activityType), isConfigured = \(isConfigured)")
      isConfigured = isConfigured || configureWindow(window, userActivity: userActivity)
      Logger.sceneDelegate.debug("Did consider connectionOptions.userActivity \(userActivity.activityType), isConfigured = \(isConfigured)")
    }
    for urlContext in connectionOptions.urlContexts where !isConfigured {
      do {
        let activity = if urlContext.url.scheme?.lowercased() == QuoteWidgetDeepLink.scheme {
          try NSUserActivity.quoteOfTheDay(url: urlContext.url)
        } else {
          try NSUserActivity.openLibrary(at: urlContext.url)
        }
        isConfigured = configureWindow(window, userActivity: activity)
      } catch {
        Logger.sceneDelegate.error("Could not handle incoming URL: \(error.localizedDescription)")
      }
    }
    if !isConfigured, let stateRestorationActivity = session.stateRestorationActivity {
      Logger.sceneDelegate.debug("Attempting to restore state activity: \(stateRestorationActivity.activityType)")
      isConfigured = configureWindow(window, userActivity: stateRestorationActivity)
    }

    if !isConfigured {
      Logger.sceneDelegate.debug("Window has not yet been configured; opening the default library host")
      configureDefaultLibraryHost(window)
      #if targetEnvironment(macCatalyst)
        // Set up a custom toolbar.
        let toolbar = NSToolbar(identifier: "main")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = toolbarDelegate
        toolbar.allowsUserCustomization = true
        windowScene.titlebar?.toolbar = toolbar
      #endif
    }

    window.makeKeyAndVisible()
    self.window = window
  }

  func configureWindow(_ window: UIWindow, userActivity: NSUserActivity) -> Bool {
    guard let activityType = LibraryNotesActivityType(rawValue: userActivity.activityType) else {
      Logger.sceneDelegate.error("Unexpected activity type: \(userActivity.activityType)")
      return false
    }
    switch activityType {
    case .openLibrary:
      guard let url = try? userActivity.libraryURL else { return false }
      libraryController?.registerLegacyCandidate(url)
      configureDefaultLibraryHost(window)
      return true
    case .studySession:
      return configureStudySessionWindow(window, userActivity: userActivity)
    case .showRandomQuotes:
      return configureQuotesWindow(window, userActivity: userActivity)
    case .quoteOfTheDay:
      return configureQuoteOfTheDayWindow(window, userActivity: userActivity)
    }
  }

  private func configureDefaultLibraryHost(_ window: UIWindow) {
    guard let libraryController else {
      window.rootViewController = DocumentBrowserViewController(forOpening: [.kvcrdt, .libnotes])
      return
    }
    window.rootViewController = LibraryHostViewController(libraryController: libraryController) { [weak self] session in
      let viewController = NotebookViewController(database: session.database)
      viewController.modalPresentationStyle = .fullScreen
      viewController.modalTransitionStyle = .crossDissolve
      viewController.view.tintColor = .systemOrange
      self?.database = session.database
      self?.topLevelViewController = viewController
      return viewController
    }
  }

  func configureQuoteOfTheDayWindow(_ window: UIWindow, userActivity: NSUserActivity) -> Bool {
    guard let url = try? userActivity.libraryURL else { return false }
    configureLibraryWindow(window, url: url, selection: userActivity.quoteOfTheDaySelection)
    return true
  }

  func configureQuotesWindow(_ window: UIWindow, userActivity: NSUserActivity) -> Bool {
    guard let url = try? userActivity.libraryURL else {
      return false
    }
    Logger.sceneDelegate.info("Showing random quotes from \"\(url.path)\"")
    #if targetEnvironment(macCatalyst)
      window.windowScene?.title = "Random Quotes"
    #endif
    Task {
      do {
        let document = try await NoteDatabaseDocumentWrapper(fileURL: url, authorDescription: UIDevice.current.name)
        let quotesViewController = QuotesViewController(database: document.database)
        quotesViewController.quoteIdentifiers = try userActivity.quoteIdentifiers
        window.rootViewController = UINavigationController(rootViewController: quotesViewController)
      } catch {
        Logger.shared.error("Error creating quotes view controller: \(error)")
      }
    }
    return true
  }

  func configureLibraryWindow(_ window: UIWindow, userActivity: NSUserActivity) -> Bool {
    guard let url = try? userActivity.libraryURL else {
      return false
    }
    configureLibraryWindow(window, url: url)
    return true
  }

  private func configureLibraryWindow(
    _ window: UIWindow,
    url: URL,
    selection: (noteIdentifier: Note.Identifier, selectedText: String)? = nil
  ) {
    Logger.sceneDelegate.info("Opening document at \"\(url.path)\"")
    #if targetEnvironment(macCatalyst)
      window.windowScene?.title = url.deletingPathExtension().lastPathComponent
      window.windowScene?.titlebar?.representedURL = url

      // Set up a custom toolbar.
      let toolbar = NSToolbar(identifier: "main")
      toolbar.displayMode = .iconOnly
      toolbar.delegate = toolbarDelegate
      toolbar.allowsUserCustomization = true
      window.windowScene?.titlebar?.toolbar = toolbar
    #endif
    Task {
      do {
        let document: NoteDatabaseDocumentWrapper
        if url.pathExtension == UTType.libnotes.preferredFilenameExtension || url.pathExtension == "kvcrdt" {
          document = try await NoteDatabaseDocumentWrapper(fileURL: url, authorDescription: UIDevice.current.name)
        } else {
          throw CocoaError(CocoaError.fileReadUnsupportedScheme)
        }
        Logger.sceneDelegate.info("Using document at \(document.fileURL)")
        let properties: [String: String] = [
          "documentState": String(describing: document.documentState),
        ]
        Logger.sceneDelegate.info("In open completion handler. \(properties)")
        let viewController = NotebookViewController(database: document.database)
        viewController.modalPresentationStyle = .fullScreen
        viewController.modalTransitionStyle = .crossDissolve
        viewController.view.tintColor = .systemOrange
        window.rootViewController = viewController
        if let selection {
          viewController.pushNoteWhenVisible(
            with: selection.noteIdentifier,
            selectedText: selection.selectedText
          )
        }
      } catch {
        Logger.shared.error("Error opening window: \(error)")
      }
    }
  }

  func configureStudySessionWindow(_ window: UIWindow, userActivity: NSUserActivity) -> Bool {
    guard let databaseURL = try? userActivity.libraryURL, let studyTarget = try? userActivity.studyTarget else {
      return false
    }
    window.windowScene?.title = "Review \(databaseURL.deletingPathExtension().lastPathComponent)"
    if let sizeRestrictions = window.windowScene?.sizeRestrictions {
      sizeRestrictions.minimumSize = CGSize(width: 500, height: 400)
      sizeRestrictions.maximumSize = CGSize(width: 500, height: 400)
      if #available(macCatalyst 16.0, *) {
        sizeRestrictions.allowsFullScreen = false
      }
    }
    Task {
      do {
        let document = try await NoteDatabaseDocumentWrapper(fileURL: databaseURL, authorDescription: UIDevice.current.name)
        let database = document.database
        var noteIdentifiers: [Note.Identifier]?
        switch studyTarget {
        case .note(let identifier):
          noteIdentifiers = [identifier]
        case .focusStructure(let structureIdentifier):
          for try await noteIdentifierRecords in database.noteIdentifiersPublisher(structureIdentifier: structureIdentifier, sortOrder: .creationTimestamp, groupByYearRead: false, searchTerm: nil).values {
            noteIdentifiers = noteIdentifierRecords.map(\.noteIdentifier)
            break
          }
        }
        guard let noteIdentifiers else { return }
        let studySession = try database.studySession(noteIdentifiers: Set(noteIdentifiers), date: .now).shuffling().ensuringUniquePromptCollections().limiting(to: 20)
        let studyViewController = StudyViewController(studySession: studySession, database: database, delegate: self)
        studyViewController.view.backgroundColor = .grailBackground
        window.rootViewController = studyViewController
        self.studyWindow = window
      } catch {
        Logger.shared.error("Error configuring study session: \(error)")
      }
    }
    return true
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    guard let urlContext = URLContexts.first else {
      Logger.sceneDelegate.warning("\(#function) Nothing to open")
      return
    }
    do {
      if urlContext.url.scheme?.lowercased() == QuoteWidgetDeepLink.scheme {
        guard let window else {
          Logger.sceneDelegate.error("\(#function): The current scene does not have a window")
          return
        }
        let activity = try NSUserActivity.quoteOfTheDay(url: urlContext.url)
        Logger.sceneDelegate.info("\(#function) Opening quote in the current scene: \(urlContext.url)")
        _ = configureWindow(window, userActivity: activity)
      } else {
        Logger.sceneDelegate.info("\(#function) Offering \(urlContext.url) for import into the default library")
        libraryController?.registerLegacyCandidate(urlContext.url)
        if let window, !(window.rootViewController is LibraryHostViewController) {
          configureDefaultLibraryHost(window)
        }
      }
    } catch {
      Logger.sceneDelegate.error("\(#function): Error handling URL: \(error)")
    }
  }

  private func configureWindowScene(_ windowScene: UIWindowScene, browserConfigurationBlock: @escaping (DocumentBrowserViewController) async throws -> Void) {
    let window = UIWindow(windowScene: windowScene)
    let browser = DocumentBrowserViewController(forOpening: [.kvcrdt, .libnotes])

    window.rootViewController = browser
    window.makeKeyAndVisible()

    Task {
      do {
        try await browserConfigurationBlock(browser)
      } catch {
        Logger.sceneDelegate.error("\(#function) Error configuring browser: \(error)")
      }
      self.window = window
      UITableView.appearance().backgroundColor = .grailGroupedBackground
    }
  }

  /// A URL to open on the launch of the app.
  private var firstLaunchURL: URL? {
    if Self.isUITesting {
      return FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension(UTType.libnotes.preferredFilenameExtension ?? "kvcrdt")
    }
    if !UserDefaults.standard.hasRunBefore, let starterLibrary = Bundle.main.url(forResource: "library", withExtension: "libnotes") {
      UserDefaults.standard.hasRunBefore = true
      do {
        let documentsDirectoryURL = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let destinationURL = documentsDirectoryURL.appendingPathComponent(starterLibrary.lastPathComponent)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
          return destinationURL
        }
        try FileManager.default.copyItem(at: starterLibrary, to: destinationURL)
        return destinationURL
      } catch {
        Logger.sceneDelegate.error("Unexpected error creating starter library: \(error)")
      }
    }
    return nil
  }

  func sceneWillResignActive(_ scene: UIScene) {
    guard let browser = window?.rootViewController as? DocumentBrowserViewController else {
      Logger.sceneDelegate.debug("Taking early exit from sceneWillResignActive. Why?")
      return
    }
    Logger.sceneDelegate.info("Saving user activity for sceneWillResignActive")
    scene.userActivity = browser.makeUserActivity()
  }

  func stateRestorationActivity(for scene: UIScene) -> NSUserActivity? {
    scene.userActivity
  }
}

extension SceneDelegate: StudyViewControllerDelegate {
  func studyViewController(_ studyViewController: StudyViewController, didFinishSession studySession: StudySession) {
    guard let session = studyViewController.responderChainWindowScene?.session else { return }
    try? studyViewController.database.updateStudySessionResults(studySession, on: .now, buryRelatedPrompts: true)
    UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
  }
}

#if targetEnvironment(macCatalyst)
  extension NSToolbarItem.Identifier {
    static let centerItemGroups = NSToolbarItem.Identifier("org.brians-brain.center-item-groups")
    static let trailingItemGroups = NSToolbarItem.Identifier("org.brians-brain.trailing-item-groups")
    static let review = NSToolbarItem.Identifier("org.brians-brain.review")

    func subidentifier(index: Int) -> NSToolbarItem.Identifier {
      NSToolbarItem.Identifier("\(rawValue)-\(index)")
    }

    func subIdentifierIndex(from subIdentifier: NSToolbarItem.Identifier) -> Int? {
      guard subIdentifier.rawValue.hasPrefix(rawValue) else {
        return nil
      }
      // Remove the prefix and dash
      let suffixSubstring = subIdentifier.rawValue.dropFirst(rawValue.count + 1)
      return Int(suffixSubstring)
    }
  }

  extension NSToolbarItemGroup {
    convenience init(identifier: NSToolbarItem.Identifier, barButtonGroup: UIBarButtonItemGroup) {
      let subitems = barButtonGroup.barButtonItems.enumerated().map { index, barButtonItem -> NSToolbarItem in
        let item = NSToolbarItem(itemIdentifier: identifier.subidentifier(index: index), barButtonItem: barButtonItem)
        item.toolTip = barButtonItem.title
        return item
      }
      self.init(itemIdentifier: identifier)
      self.subitems = subitems
    }
  }

  final class ToolbarDelegate: NSObject, NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
      let groupIdentifier = NSToolbarItem.Identifier("org.brians-brain.center-item-groups")
      let groupIdentifiers = SavingTextEditViewController.centerItemGroups.indices
        .map { groupIdentifier.subidentifier(index: $0) }
        .interspersed(with: .space)
      var identifiers: [NSToolbarItem.Identifier] = [
        .toggleSidebar,
        .review,
        .supplementarySidebarTrackingSeparatorItemIdentifier,
        .flexibleSpace,
      ]
      identifiers.append(contentsOf: groupIdentifiers)
      identifiers.append(.flexibleSpace)
      identifiers.append(.trailingItemGroups)

      Logger.sceneDelegate.trace("\(#function) \(identifiers)")
      return identifiers
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
      Logger.sceneDelegate.trace("\(#function)")
      return toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
      _ toolbar: NSToolbar,
      itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
      willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
      Logger.sceneDelegate.trace("\(#function) -- \(itemIdentifier.rawValue)")
      if let centerItemGroupIndex = NSToolbarItem.Identifier.centerItemGroups.subIdentifierIndex(from: itemIdentifier) {
        let centerItemGroups = SavingTextEditViewController.centerItemGroups
        guard centerItemGroups.indices.contains(centerItemGroupIndex) else {
          return nil
        }
        return NSToolbarItemGroup(identifier: itemIdentifier, barButtonGroup: centerItemGroups[centerItemGroupIndex])
      }
      if itemIdentifier == .trailingItemGroups {
        let barButtonItem = NotebookViewController.makeNewNoteButtonItem()
        let toolbarItem = NSToolbarItem(itemIdentifier: itemIdentifier, barButtonItem: barButtonItem)
        toolbarItem.toolTip = barButtonItem.title
        return toolbarItem
      }
      if itemIdentifier == .review {
        let barButtonItem = UIBarButtonItem(title: "Review", image: UIImage(systemName: "sparkles.rectangle.stack"), target: nil, action: #selector(DocumentListViewController.performReview))
        let toolbarItem = NSToolbarItem(itemIdentifier: itemIdentifier, barButtonItem: barButtonItem)
        toolbarItem.toolTip = barButtonItem.title
        return toolbarItem
      }
      return nil
    }
  }
#endif
