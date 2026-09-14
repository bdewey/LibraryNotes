// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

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

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
  static let didRequestOpenFileNotification = NSNotification.Name(rawValue: "org.brians-brain.didRequestOpenFile")

  var window: UIWindow?
  let useCloud = true
  lazy var libraryController = LibraryController(authorDescription: UIDevice.current.name)

  public static let appName = "Dogeared"

  private enum Error: String, Swift.Error {
    case noCloud = "Not signed in to iCloud"
    case unknownFormat = "Unknown file format"
  }

  // This is here to force initialization of the PromptType, which registers the class
  // with the type name. This has to be done before deserializing any prompt collections.
  private let knownPromptTypes: [PromptType] = [
    .cloze,
    .quote,
    .questionAndAnswer,
  ]

  /// The currently open database
  var database: NoteDatabase?
  /// The top-level UISplitViewController that is showing the note contents.
  var topLevelViewController: NotebookViewController?

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    Logger.shared.info("----- Launch application version \(UIApplication.versionString)")
    return true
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
            title: "Open...",
            image: UIImage(
              systemName: "arrow.up.right.square"
            ),
            action: #selector(openCommand),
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
            action: #selector(DocumentListViewController.performReview),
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
            action: #selector(DocumentListViewController.showRandomQuotes),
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
        UICommand(title: "Export Library...", image: UIImage(systemName: "books.vertical"), action: #selector(DocumentListViewController.exportLibrary)),
        UICommand(title: "Export to CSV...", action: #selector(DocumentListViewController.exportToCSV)),
        UICommand(title: "Export to Zip...", image: UIImage(systemName: "zipper.page"), action: #selector(DocumentListViewController.exportToZip)),
      ]
    )
    builder.insertChild(
      UIMenu(
        title: "",
        image: nil,
        identifier: .init("org.brians-brain.LibraryNotes.Import"),
        options: .displayInline,
        children: [
          UIKeyCommand(title: "Import...", image: UIImage(systemName: "square.and.arrow.down"), action: #selector(DocumentListViewController.importBooks), input: "i", modifierFlags: [.shift, .command]),
          exportMenu,
        ]
      ),
      atEndOfMenu: .file
    )
    builder.insertChild(UIMenu(title: "", options: .displayInline, children: [UICommand(title: "Send feedback to the developer...", action: #selector(DocumentListViewController.sendFeedback))]), atStartOfMenu: .help)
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

  @objc func openCommand() {
    let options = UIWindowScene.ActivationRequestOptions()
    options.placement = .prominent()
    UIApplication.shared.requestSceneSessionActivation(nil, userActivity: nil, options: options)
  }
}
