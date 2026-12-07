// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Combine
import CoreSpotlight
import LibraryNotesCore
import os
import UIKit

extension Logger {
  static var shared: Logger { Logger(subsystem: Bundle.main.bundleIdentifier!, category: "LibraryNotes") }
}

extension UIMenu.Identifier {
  static let openMenu = UIMenu.Identifier("org.brians-brain.LibraryNotes.Open")
}

private extension UserDefaults {
  // The Objective-C getter name matches the Settings.bundle key for cross-process observation.
  @objc dynamic var syncLibraryWithICloud: Bool {
    bool(forKey: #keyPath(UserDefaults.syncLibraryWithICloud))
  }
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
  var window: UIWindow?
  lazy var libraryController = LibraryController(authorDescription: UIDevice.current.name)

  private var syncPreferenceSubscription: AnyCancellable?
  private var libraryStateSubscription: AnyCancellable?
  private var syncPreferenceTask: Task<Void, Never>?

  public static let appName = "Dogeared"

  // This is here to force initialization of the PromptType, which registers the class
  // with the type name. This has to be done before deserializing any prompt collections.
  private let knownPromptTypes: [PromptType] = [
    .cloze,
    .quote,
    .questionAndAnswer,
  ]

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    Logger.shared.info("----- Launch application version \(UIApplication.versionString)")
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(iCloudIdentityDidChange),
      name: NSNotification.Name.NSUbiquityIdentityDidChange,
      object: nil
    )
    if !SceneDelegate.isUnitTesting {
      observeLibrarySyncPreference()
    }
    return true
  }

  private func observeLibrarySyncPreference() {
    let defaults = UserDefaults.standard
    let key = #keyPath(UserDefaults.syncLibraryWithICloud)
    if defaults.object(forKey: key) == nil,
       let selection = try? libraryController.selectedLibrary(),
       selection.isSetupComplete
    {
      defaults.set(selection.location == .iCloud, forKey: key)
    }
    syncPreferenceSubscription = defaults.publisher(for: \.syncLibraryWithICloud, options: [.new])
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.applyLibrarySyncPreference() }
    libraryStateSubscription = libraryController.$state
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.applyLibrarySyncPreference() }
  }

  func applyLibrarySyncPreference() {
    guard syncPreferenceTask == nil else { return }
    syncPreferenceTask = Task { [weak self] in
      guard let self else { return }
      defer { syncPreferenceTask = nil }
      let defaults = UserDefaults.standard
      let key = #keyPath(UserDefaults.syncLibraryWithICloud)

      while UIApplication.shared.applicationState == .active {
        let session: LibrarySession
        switch libraryController.state {
        case .ready(let current), .moveFailed(let current, _):
          session = current
        default:
          return
        }
        let isSyncing = session.location == .iCloud
        guard defaults.object(forKey: key) != nil else {
          defaults.set(isSyncing, forKey: key)
          return
        }
        let requested = defaults.syncLibraryWithICloud
        guard requested != isSyncing else { return }
        do {
          try await libraryController.applySyncPreference(requested)
        } catch {
          // Keep a newer setting if the user changed the switch during the move.
          if defaults.syncLibraryWithICloud == requested,
             let current = libraryController.currentSession
          {
            defaults.set(current.location == .iCloud, forKey: key)
          }
        }
      }
    }
  }

  @objc private func iCloudIdentityDidChange() {
    Task { await libraryController.handleICloudIdentityChange() }
  }

  @MainActor
  static var isUITesting: Bool = ProcessInfo.processInfo.arguments.contains("--uitesting")

  override func buildMenu(with builder: UIMenuBuilder) {
    builder.remove(menu: .newScene)
    builder.insertChild(
      UIMenu(options: .displayInline, children: [
        UIKeyCommand(
          title: "New Book",
          image: UIImage(systemName: "plus"),
          action: #selector(NotebookViewController.makeNewNote),
          input: "n",
          modifierFlags: [.command]
        ),
        UIKeyCommand(
          title: "New Window",
          image: UIImage(systemName: "macwindow.badge.plus"),
          action: #selector(newWindowCommand),
          input: "n",
          modifierFlags: [.command, .shift]
        ),
      ]),
      atStartOfMenu: .file
    )
    builder.replace(
      menu: .open,
      with: UIMenu(
        title: "",
        image: nil,
        identifier: .openMenu,
        options: .displayInline,
        children: [
          UIKeyCommand(
            title: "Import Library...",
            image: UIImage(
              systemName: "arrow.up.right.square"
            ),
            action: #selector(NotebookViewController.importLibrary),
            input: "o",
            modifierFlags: [.command]
          ),
        ]
      )
    )
    builder.insertSibling(
      UIMenu(
        options: .displayInline,
        children: [
          UIKeyCommand(
            title: "Review",
            image: UIImage(systemName: "sparkles.rectangle.stack"),
            action: #selector(NotebookViewController.performReview),
            input: "r",
            modifierFlags: [.command, .shift]
          ),
        ]
      ),
      afterMenu: .openMenu
    )
    builder.insertSibling(
      UIMenu(
        options: .displayInline,
        children: [
          UIKeyCommand(
            title: "Random Quotes",
            image: UIImage(systemName: "text.quote"),
            action: #selector(NotebookViewController.showRandomQuotes),
            input: "1",
            modifierFlags: [.command]
          ),
        ]
      ),
      beforeMenu: .bringAllToFront
    )
    builder.insertChild(
      UIMenu(options: .displayInline, children: [DocumentListViewController.groupByYearReadCommand]),
      atStartOfMenu: .view
    )
    builder.insertChild(DocumentListViewController.sortMenu, atStartOfMenu: .view)
    if #available(macCatalyst 16.0, iOS 16.0, *) {
      builder.remove(menu: .document)
    }
    let exportMenu = UIMenu(
      title: "Export",
      image: UIImage(systemName: "square.and.arrow.up"),
      identifier: .init("org.brians-brain.LibraryNotes.Export"),
      options: [],
      children: [
        UICommand(title: "Export Library...", image: UIImage(systemName: "books.vertical"), action: #selector(NotebookViewController.exportLibrary)),
        UICommand(title: "Export to CSV...", action: #selector(NotebookViewController.exportToCSV)),
        UICommand(title: "Export to Zip...", image: UIImage(systemName: "zipper.page"), action: #selector(NotebookViewController.exportToZip)),
      ]
    )
    builder.insertChild(
      UIMenu(
        title: "",
        image: nil,
        identifier: .init("org.brians-brain.LibraryNotes.Import"),
        options: .displayInline,
        children: [
          UICommand(
            title: "Check for iCloud Changes",
            image: UIImage(systemName: "icloud.and.arrow.down"),
            action: #selector(NotebookViewController.checkForICloudChanges)
          ),
          exportMenu,
        ]
      ),
      atEndOfMenu: .file
    )
    builder.insertChild(UIMenu(title: "", options: .displayInline, children: [UICommand(title: "Send feedback to the developer...", action: #selector(NotebookViewController.sendFeedback))]), atStartOfMenu: .help)
    builder.replace(menu: .format, with: UIMenu(title: "Format", children: [
      UIMenu(title: "Block formatting", identifier: .init("org.brians-brain.block-format"), options: .displayInline, children: [
        UIKeyCommand(title: "Heading", action: #selector(TextEditingFormattingActions.toggleHeading), input: "h", modifierFlags: [.shift, .command]),
        UIKeyCommand(title: "Subheading", action: #selector(TextEditingFormattingActions.toggleSubheading), input: "j", modifierFlags: [.shift, .command]),
        UIKeyCommand(title: "Bulleted list", action: #selector(TextEditingFormattingActions.toggleBulletList), input: "7", modifierFlags: [.shift, .command]),
        UIKeyCommand(title: "Numbered list", action: #selector(TextEditingFormattingActions.toggleNumberedList), input: "9", modifierFlags: [.shift, .command]),
        UIKeyCommand(title: "Quote", action: #selector(TextEditingFormattingActions.toggleQuote), input: "u", modifierFlags: [.shift, .command]),
        UIKeyCommand(title: "Summary", action: #selector(TextEditingFormattingActions.toggleSummaryParagraph), input: "s", modifierFlags: [.shift, .command]),
      ]),
      UIKeyCommand(title: "Bold", action: #selector(toggleBoldface), input: "b", modifierFlags: .command),
      UIKeyCommand(title: "Italic", action: #selector(toggleItalics), input: "i", modifierFlags: .command),
    ]))
  }

  @objc func newWindowCommand() {
    let options = UIWindowScene.ActivationRequestOptions()
    options.placement = .prominent()
    UIApplication.shared.requestSceneSessionActivation(nil, userActivity: nil, options: options)
  }
}
