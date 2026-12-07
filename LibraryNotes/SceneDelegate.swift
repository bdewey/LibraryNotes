// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Algorithms
import LibraryNotesCore
import os
import UIKit

private extension Logger {
  static var sceneDelegate: Logger { Logger(subsystem: Bundle.main.bundleIdentifier!, category: "SceneDelegate") }
}

enum LibraryNotesActivityType: String {
  case legacyOpenNotebook = "org.brians-brain.GrailDiary.OpenNotebook"
  case openLibrary = "org.brians-brain.LibraryNotes.OpenLibrary"
  case studySession = "org.brians-brain.LibraryNotes.StudySession"
  case showRandomQuotes = "org.brians-brain.LibraryNotes.RandomQuotes"
  case quoteOfTheDay = "org.brians-brain.LibraryNotes.QuoteOfTheDay"
}

enum LibrarySceneRoute {
  case notebook(restorationActivity: NSUserActivity?, selection: (Note.Identifier, String)?)
  case study(NSUserActivity.StudyTarget)
  case randomQuotes([ContentIdentifier])
}

struct LibrarySceneRouteRequest {
  let route: LibrarySceneRoute
  let legacyLibraryURL: URL?
}

@MainActor
final class LibrarySceneRouteQueue {
  private var pendingRoute: LibrarySceneRoute?
  private(set) var deliveryCount = 0

  func enqueue(_ route: LibrarySceneRoute) {
    pendingRoute = route
  }

  func consume() -> LibrarySceneRoute? {
    guard let pendingRoute else { return nil }
    self.pendingRoute = nil
    deliveryCount += 1
    return pendingRoute
  }
}

extension NSUserActivity {
  private enum UserInfoKey {
    static let documentURL = "org.brians-brain.GrailDiary.OpenNotebook.URL"
    static let focusStructure = "org.brians-brain.LibraryNotes.FocusStructure"
    static let quoteIdentifiers = "org.brians-brain.LibraryNotes.QuoteIdentifiers"
    static let noteIdentifier = "org.brians-brain.LibraryNotes.NoteIdentifier"
    static let selectedText = "org.brians-brain.LibraryNotes.SelectedText"
  }

  enum StudyTarget {
    case focusStructure(NotebookStructureViewController.StructureIdentifier)
    case note(Note.Identifier)

    init?(rawValue: String) {
      if let value = rawValue.suffixIfHasPrefix("focus-structure:"),
         let structure = NotebookStructureViewController.StructureIdentifier(rawValue: value)
      {
        self = .focusStructure(structure)
      } else if let identifier = rawValue.suffixIfHasPrefix("note-identifier:") {
        self = .note(identifier)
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

  static func libraryWindow() -> NSUserActivity {
    let activity = NSUserActivity(activityType: LibraryNotesActivityType.openLibrary.rawValue)
    activity.title = "Dogeared Library"
    return activity
  }

  /// Compatibility activity used by older versions and as a first-run adoption hint.
  static func openLibrary(at url: URL) throws -> NSUserActivity {
    let activity = libraryWindow()
    try activity.addUserInfoEntries(from: [UserInfoKey.documentURL: url.bookmarkData()])
    return activity
  }

  var legacyLibraryURL: URL? {
    guard let data = userInfo?[UserInfoKey.documentURL] as? Data else { return nil }
    var isStale = false
    return try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &isStale)
  }

  var quoteIdentifiers: [ContentIdentifier] {
    get throws {
      guard let data = userInfo?[UserInfoKey.quoteIdentifiers] as? Data,
            let identifiers = try? JSONDecoder().decode([ContentIdentifier].self, from: data)
      else {
        throw GenericLocalizedError(errorDescription: "Activity does not have \(UserInfoKey.quoteIdentifiers)")
      }
      return identifiers
    }
  }

  var studyTarget: StudyTarget {
    get throws {
      guard let rawValue = userInfo?[UserInfoKey.focusStructure] as? String,
            let studyTarget = StudyTarget(rawValue: rawValue)
      else {
        throw GenericLocalizedError(errorDescription: "Could not get study target from activity")
      }
      return studyTarget
    }
  }

  static func studySession(studyTarget: StudyTarget) -> NSUserActivity {
    let activity = NSUserActivity(activityType: LibraryNotesActivityType.studySession.rawValue)
    activity.requiredUserInfoKeys = [UserInfoKey.focusStructure]
    activity.addUserInfoEntries(from: [UserInfoKey.focusStructure: studyTarget.rawValue])
    return activity
  }

  static func showRandomQuotes(quoteIdentifiers: [ContentIdentifier]) throws -> NSUserActivity {
    let activity = NSUserActivity(activityType: LibraryNotesActivityType.showRandomQuotes.rawValue)
    activity.requiredUserInfoKeys = [UserInfoKey.quoteIdentifiers]
    try activity.addUserInfoEntries(from: [
      UserInfoKey.quoteIdentifiers: JSONEncoder().encode(quoteIdentifiers),
    ])
    return activity
  }

  static func quoteOfTheDay(url: URL, store: QuoteWidgetStore = QuoteWidgetStore()) throws -> NSUserActivity {
    let deepLink = try QuoteWidgetDeepLink(url: url)
    let activity = NSUserActivity(activityType: LibraryNotesActivityType.quoteOfTheDay.rawValue)
    activity.title = "Quote of the Day"
    var userInfo: [String: Any] = [:]
    if let candidate = try? store.readCandidates().first(where: {
      $0.noteId == deepLink.noteId && $0.quoteKey == deepLink.quoteKey
    }) {
      userInfo[UserInfoKey.noteIdentifier] = candidate.noteId
      userInfo[UserInfoKey.selectedText] = candidate.selectedText
    } else {
      Logger.sceneDelegate.warning("Widget quote was not found in the local cache; opening the active library")
    }
    activity.addUserInfoEntries(from: userInfo)
    return activity
  }

  var quoteOfTheDaySelection: (noteIdentifier: Note.Identifier, selectedText: String)? {
    guard let noteIdentifier = userInfo?[UserInfoKey.noteIdentifier] as? String,
          let selectedText = userInfo?[UserInfoKey.selectedText] as? String
    else {
      return nil
    }
    return (noteIdentifier, selectedText)
  }

  var librarySceneRouteRequest: LibrarySceneRouteRequest? {
    guard let type = LibraryNotesActivityType(rawValue: activityType) else { return nil }
    switch type {
    case .legacyOpenNotebook, .openLibrary:
      return LibrarySceneRouteRequest(
        route: .notebook(restorationActivity: self, selection: nil),
        legacyLibraryURL: legacyLibraryURL
      )
    case .studySession:
      guard let target = try? studyTarget else { return nil }
      return LibrarySceneRouteRequest(route: .study(target), legacyLibraryURL: legacyLibraryURL)
    case .showRandomQuotes:
      guard let identifiers = try? quoteIdentifiers else { return nil }
      return LibrarySceneRouteRequest(route: .randomQuotes(identifiers), legacyLibraryURL: legacyLibraryURL)
    case .quoteOfTheDay:
      let selection = quoteOfTheDaySelection.map { ($0.noteIdentifier, $0.selectedText) }
      return LibrarySceneRouteRequest(
        route: .notebook(restorationActivity: nil, selection: selection),
        legacyLibraryURL: legacyLibraryURL
      )
    }
  }
}

@objc final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  private(set) var libraryController: LibraryController?
  var topLevelViewController: NotebookViewController?

  private let routeQueue = LibrarySceneRouteQueue()
  private var scenePurpose: LibrarySceneRoute = .notebook(restorationActivity: nil, selection: nil)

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
    let restoredDocumentURLs = applicationRestorationURLs(including: session)
    if let first = restoredDocumentURLs.first,
       restoredDocumentURLs.allSatisfy({ LibraryDiscoveryService.refersToSameFile(first, $0) })
    {
      libraryController?.setRestoredDocument(first)
    }

    if let request = connectionOptions.userActivities.compactMap(\.librarySceneRouteRequest).first {
      accept(request)
    } else if let restoration = session.stateRestorationActivity,
              let request = restoration.librarySceneRouteRequest
    {
      if restoration.activityType == LibraryNotesActivityType.legacyOpenNotebook.rawValue || request.legacyLibraryURL != nil {
        // An old window's document might not be the library selected during migration.
        routeQueue.enqueue(.notebook(restorationActivity: nil, selection: nil))
      } else {
        accept(request)
      }
    } else if let context = connectionOptions.urlContexts.first {
      accept(url: context.url)
    } else {
      routeQueue.enqueue(scenePurpose)
    }

    configureDefaultLibraryHost(window)
    configureToolbar(for: windowScene)
    window.makeKeyAndVisible()
    self.window = window
  }

  private func applicationRestorationURLs(including session: UISceneSession) -> [URL] {
    UIApplication.shared.openSessions.union([session]).compactMap { $0.stateRestorationActivity?.legacyLibraryURL }
  }

  private func accept(_ request: LibrarySceneRouteRequest) {
    if let legacyLibraryURL = request.legacyLibraryURL {
      libraryController?.registerLegacyCandidate(legacyLibraryURL)
    }
    scenePurpose = request.route
    routeQueue.enqueue(request.route)
  }

  func sceneDidBecomeActive(_ scene: UIScene) {
    guard libraryController != nil else { return }
    (UIApplication.shared.delegate as? AppDelegate)?.applyLibrarySyncPreference()
  }

  private func accept(url: URL) {
    if url.scheme?.lowercased() == QuoteWidgetDeepLink.scheme {
      do {
        if let request = try NSUserActivity.quoteOfTheDay(url: url).librarySceneRouteRequest {
          accept(request)
        }
      } catch {
        Logger.sceneDelegate.error("Could not handle widget URL: \(error)")
      }
    } else {
      libraryController?.registerLegacyCandidate(url)
      routeQueue.enqueue(.notebook(restorationActivity: nil, selection: nil))
    }
  }

  private func configureDefaultLibraryHost(_ window: UIWindow) {
    guard let libraryController else {
      let unavailable = UIViewController()
      unavailable.view.backgroundColor = .grailBackground
      window.rootViewController = unavailable
      return
    }
    window.rootViewController = LibraryHostViewController(libraryController: libraryController) { [weak self] session in
      guard let self else { return UIViewController() }
      let route = routeQueue.consume() ?? .notebook(restorationActivity: nil, selection: nil)
      return makeReadyViewController(session: session, route: route)
    }
  }

  func makeReadyViewController(session: LibrarySession, route: LibrarySceneRoute) -> UIViewController {
    scenePurpose = route
    topLevelViewController = nil

    switch route {
    case .notebook(let restorationActivity, let selection):
      let notebook = NotebookViewController(database: session.database)
      notebook.modalPresentationStyle = .fullScreen
      notebook.modalTransitionStyle = .crossDissolve
      notebook.view.tintColor = .systemOrange
      if let restorationActivity {
        notebook.configure(with: restorationActivity)
      }
      if let selection {
        notebook.pushNoteWhenVisible(with: selection.0, selectedText: selection.1)
      }
      topLevelViewController = notebook
      return notebook
    case .randomQuotes(let identifiers):
      let quotes = QuotesViewController(database: session.database)
      quotes.quoteIdentifiers = identifiers
      quotes.title = "Random Quotes"
      return UINavigationController(rootViewController: quotes)
    case .study(let target):
      return LibraryStudyRouteViewController(
        database: session.database,
        target: target,
        isSessionCurrent: { [weak libraryController] in
          libraryController?.isCurrent(generation: session.generation) == true
        }
      )
    }
  }

  private func configureToolbar(for windowScene: UIWindowScene) {
    #if targetEnvironment(macCatalyst)
      let toolbar = NSToolbar(identifier: "main")
      toolbar.displayMode = .iconOnly
      toolbar.delegate = toolbarDelegate
      toolbar.allowsUserCustomization = true
      windowScene.titlebar?.toolbar = toolbar
      windowScene.titlebar?.representedURL = nil
    #endif
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    guard let url = URLContexts.first?.url else { return }
    if url.scheme?.lowercased() == QuoteWidgetDeepLink.scheme,
       let notebook = topLevelViewController,
       let activity = try? NSUserActivity.quoteOfTheDay(url: url)
    {
      if let selection = activity.quoteOfTheDaySelection {
        notebook.pushNoteWhenVisible(with: selection.noteIdentifier, selectedText: selection.selectedText)
      }
      return
    }
    accept(url: url)
    if let window {
      configureDefaultLibraryHost(window)
    }
  }

  func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
    guard let request = userActivity.librarySceneRouteRequest else { return }
    accept(request)
    if let window {
      configureDefaultLibraryHost(window)
    }
  }

  func sceneWillResignActive(_ scene: UIScene) {
    scene.userActivity = makeRestorationActivity()
    Task { [weak self] in
      do {
        Logger.documentIO.info("Scene resigning active requested pending library edits be saved")
        try await self?.libraryController?.commitPendingEditsAndSave()
      } catch {
        Logger.sceneDelegate.error("Could not commit and save before backgrounding: \(error)")
      }
    }
  }

  func stateRestorationActivity(for scene: UIScene) -> NSUserActivity? {
    makeRestorationActivity()
  }

  private func makeRestorationActivity() -> NSUserActivity? {
    switch scenePurpose {
    case .notebook:
      let activity = NSUserActivity.libraryWindow()
      topLevelViewController?.updateUserActivity(activity)
      return activity
    case .study(let target):
      return NSUserActivity.studySession(studyTarget: target)
    case .randomQuotes(let identifiers):
      return try? NSUserActivity.showRandomQuotes(quoteIdentifiers: identifiers)
    }
  }
}

@MainActor
final class LibraryStudyRouteViewController: UIViewController, StudyViewControllerDelegate {
  let database: NoteDatabase

  init(
    database: NoteDatabase,
    target: NSUserActivity.StudyTarget,
    isSessionCurrent: @escaping @MainActor () -> Bool
  ) {
    self.database = database
    self.target = target
    self.isSessionCurrent = isSessionCurrent
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private let target: NSUserActivity.StudyTarget
  private let isSessionCurrent: @MainActor () -> Bool
  private var loadTask: Task<Void, Never>?
  private var activityIndicator: UIActivityIndicatorView?

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .grailBackground
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
      guard let self, children.isEmpty, isSessionCurrent() else { return }
      showLoadingIndicator()
    }
    loadTask = Task { [weak self] in await self?.loadStudySession() }
  }

  private func showLoadingIndicator() {
    let activity = UIActivityIndicatorView(style: .large)
    activity.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    activity.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
    activity.startAnimating()
    view.addSubview(activity)
    activityIndicator = activity
  }

  deinit {
    loadTask?.cancel()
  }

  private func loadStudySession() async {
    do {
      let noteIdentifiers: Set<Note.Identifier>
      switch target {
      case .note(let identifier):
        noteIdentifiers = [identifier]
      case .focusStructure(let structure):
        var identifiers = Set<Note.Identifier>()
        for try await records in database.noteIdentifiersPublisher(
          structureIdentifier: structure,
          sortOrder: .creationTimestamp,
          groupByYearRead: false,
          searchTerm: nil
        ).values {
          identifiers = Set(records.map(\.noteIdentifier))
          break
        }
        noteIdentifiers = identifiers
      }
      guard !Task.isCancelled, isSessionCurrent() else { return }
      let session = try database.studySession(noteIdentifiers: noteIdentifiers, date: .now)
        .shuffling()
        .ensuringUniquePromptCollections()
        .limiting(to: 20)
      let study = StudyViewController(studySession: session, database: database, delegate: self)
      study.view.backgroundColor = .grailBackground
      replaceContent(with: study)
    } catch {
      Logger.sceneDelegate.error("Could not create study session: \(error)")
    }
  }

  private func replaceContent(with viewController: UIViewController) {
    activityIndicator?.removeFromSuperview()
    activityIndicator = nil
    for child in children {
      child.willMove(toParent: nil)
      child.view.removeFromSuperview()
      child.removeFromParent()
    }
    addChild(viewController)
    viewController.view.frame = view.bounds
    viewController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(viewController.view)
    viewController.didMove(toParent: self)
  }

  func commitPendingResultsForLibraryTransition() throws {
    guard let studyViewController = children.first(where: { $0 is StudyViewController }) as? StudyViewController,
          let studySession = studyViewController.pendingResultsForLibraryTransition()
    else {
      return
    }
    try database.updateStudySessionResults(studySession, on: .now, buryRelatedPrompts: true)
    studyViewController.markPendingResultsSubmitted()
  }

  func studyViewController(_ studyViewController: StudyViewController, didFinishSession studySession: StudySession) {
    guard isSessionCurrent() else { return }
    do {
      try database.updateStudySessionResults(studySession, on: .now, buryRelatedPrompts: true)
      if let session = responderChainWindowScene?.session {
        UIApplication.shared.requestSceneSessionDestruction(session, options: nil)
      }
    } catch {
      Logger.sceneDelegate.error("Could not save study results: \(error)")
    }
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
      guard subIdentifier.rawValue.hasPrefix(rawValue) else { return nil }
      return Int(subIdentifier.rawValue.dropFirst(rawValue.count + 1))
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
      let groupIdentifier = NSToolbarItem.Identifier.centerItemGroups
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
      return identifiers
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
      toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
      _ toolbar: NSToolbar,
      itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
      willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
      if let index = NSToolbarItem.Identifier.centerItemGroups.subIdentifierIndex(from: itemIdentifier) {
        let groups = SavingTextEditViewController.centerItemGroups
        guard groups.indices.contains(index) else { return nil }
        return NSToolbarItemGroup(identifier: itemIdentifier, barButtonGroup: groups[index])
      }
      if itemIdentifier == .trailingItemGroups {
        let item = NotebookViewController.makeNewNoteButtonItem()
        let toolbarItem = NSToolbarItem(itemIdentifier: itemIdentifier, barButtonItem: item)
        toolbarItem.toolTip = item.title
        return toolbarItem
      }
      if itemIdentifier == .review {
        let item = UIBarButtonItem(
          title: "Review",
          image: UIImage(systemName: "sparkles.rectangle.stack"),
          target: nil,
          action: #selector(NotebookViewController.performReview)
        )
        let toolbarItem = NSToolbarItem(itemIdentifier: itemIdentifier, barButtonItem: item)
        toolbarItem.toolTip = item.title
        return toolbarItem
      }
      return nil
    }
  }
#endif
