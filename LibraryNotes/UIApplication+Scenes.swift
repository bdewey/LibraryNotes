// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import LibraryNotesCore
import UIKit

extension UIApplication {
  /// Returns the first connected window scene that matches a predicate.
  /// - Parameter predicate: The predicate condition for the window scene.
  /// - Returns: The first windowScene where `predicate` returns true, or `nil` if no window scenes match the predicate.
  func firstConnectedWindowScene(where predicate: (UIWindowScene) -> Bool) -> UIWindowScene? {
    for scene in connectedScenes {
      guard let windowScene = scene as? UIWindowScene else {
        continue
      }
      if predicate(windowScene) {
        return windowScene
      }
    }
    return nil
  }

  /// Returns the first window scene that has a root view controller that matches a predicate.
  /// - Parameters:
  ///   - type: The type of root view controller to look for.
  ///   - predicate: A closure that takes a `ViewController` as its argument and returns a Boolean indicating if the view controller is a match.
  /// - Returns: The matching view controller, if found; otherwise nil.
  func firstConnectedWindowSceneContaining<ViewController: UIViewController>(
    type: ViewController.Type,
    predicate: (ViewController) -> Bool
  ) -> UIWindowScene? {
    firstConnectedWindowScene { windowScene in
      windowScene.windows.contains { window in
        window.rootViewController?.firstDescendant(ofType: type, matching: predicate) != nil
      }
    }
  }

  /// Activates or creates a study session scene.
  ///
  /// If there is currently a study session scene for this database, that scene will be activated without modification. Otherwise, this function will request the creation of a new
  /// scene to study the specified target.
  /// - Parameters:
  ///   - studyTarget: The content to study.
  func activateStudySessionScene(studyTarget: NSUserActivity.StudyTarget) {
    let options = UIScene.ActivationRequestOptions()
    #if targetEnvironment(macCatalyst)
      options.collectionJoinBehavior = .disallowed
    #endif
    if let existingScene = firstConnectedWindowSceneContaining(type: StudyViewController.self, predicate: { _ in true }) {
      requestSceneSessionActivation(existingScene.session, userActivity: nil, options: options)
    } else {
      UIApplication.shared.requestSceneSessionActivation(
        nil,
        userActivity: .studySession(studyTarget: studyTarget),
        options: options
      )
    }
  }

  /// Activates or creates a Random Quotes scene.
  ///
  /// If there is currently a Random Quotes scene for this database, that scene will be activated without modification.
  /// - Parameters:
  ///   - quoteIdentifiers: The eligible quote identifiers.
  func activateRandomQuotesScene(quoteIdentifiers: [ContentIdentifier]) {
    let options = UIScene.ActivationRequestOptions()
    #if targetEnvironment(macCatalyst)
      options.collectionJoinBehavior = .disallowed
    #endif
    if let existingScene = firstConnectedWindowSceneContaining(type: QuotesViewController.self, predicate: { _ in true }) {
      requestSceneSessionActivation(existingScene.session, userActivity: nil, options: options)
    } else if let activity = try? NSUserActivity.showRandomQuotes(quoteIdentifiers: quoteIdentifiers) {
      UIApplication.shared.requestSceneSessionActivation(nil, userActivity: activity, options: options)
    }
  }
}

private extension UIViewController {
  func firstDescendant<ViewController: UIViewController>(
    ofType type: ViewController.Type,
    matching predicate: (ViewController) -> Bool
  ) -> ViewController? {
    if let viewController = self as? ViewController, predicate(viewController) {
      return viewController
    }
    if let presentedViewController,
       let match = presentedViewController.firstDescendant(ofType: type, matching: predicate)
    {
      return match
    }
    for child in children {
      if let match = child.firstDescendant(ofType: type, matching: predicate) {
        return match
      }
    }
    return nil
  }
}
