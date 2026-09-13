// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Combine
import UIKit

@MainActor
final class LibraryHostViewController: UIViewController {
  typealias ReadyViewControllerBuilder = @MainActor (LibrarySession) -> UIViewController

  private let libraryController: LibraryController
  private let makeReadyViewController: ReadyViewControllerBuilder
  private var stateSubscription: AnyCancellable?
  private var openTask: Task<Void, Never>?
  private var contentViewController: UIViewController?

  init(
    libraryController: LibraryController,
    makeReadyViewController: @escaping ReadyViewControllerBuilder
  ) {
    self.libraryController = libraryController
    self.makeReadyViewController = makeReadyViewController
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .grailBackground
    stateSubscription = libraryController.$state.sink { [weak self] state in
      self?.render(state)
    }
    openLibrary()
  }

  deinit {
    openTask?.cancel()
  }

  private func openLibrary() {
    openTask?.cancel()
    openTask = Task { [weak self] in
      do {
        _ = try await self?.libraryController.openSelectedLibrary()
      } catch {
        // The controller publishes setup and recovery states for presentation.
      }
    }
  }

  private func render(_ state: LibraryOpenState) {
    switch state {
    case .idle, .opening:
      showStatus(title: "Opening Library…", showsActivity: true)
    case .setupRequired:
      showStatus(title: "Library Setup Required", showsActivity: false)
    case .ready(let session):
      show(makeReadyViewController(session))
    case .recoveryRequired(let failure):
      showStatus(
        title: "Library Unavailable",
        message: failure.error.localizedDescription,
        showsActivity: false,
        retryAction: { [weak self] in self?.openLibrary() }
      )
    }
  }

  private func showStatus(
    title: String,
    message: String? = nil,
    showsActivity: Bool,
    retryAction: (() -> Void)? = nil
  ) {
    let stackView = UIStackView()
    stackView.axis = .vertical
    stackView.alignment = .center
    stackView.spacing = 16

    if showsActivity {
      let activityIndicator = UIActivityIndicatorView(style: .large)
      activityIndicator.startAnimating()
      stackView.addArrangedSubview(activityIndicator)
    }

    let titleLabel = UILabel()
    titleLabel.font = .preferredFont(forTextStyle: .headline)
    titleLabel.text = title
    stackView.addArrangedSubview(titleLabel)

    if let message {
      let messageLabel = UILabel()
      messageLabel.font = .preferredFont(forTextStyle: .body)
      messageLabel.numberOfLines = 0
      messageLabel.text = message
      messageLabel.textAlignment = .center
      stackView.addArrangedSubview(messageLabel)
    }

    if let retryAction {
      let retryButton = UIButton(type: .system, primaryAction: UIAction(title: "Retry") { _ in
        retryAction()
      })
      stackView.addArrangedSubview(retryButton)
    }

    let statusViewController = UIViewController()
    statusViewController.view.backgroundColor = .grailBackground
    statusViewController.view.addSubview(stackView)
    stackView.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      stackView.centerXAnchor.constraint(equalTo: statusViewController.view.centerXAnchor),
      stackView.centerYAnchor.constraint(equalTo: statusViewController.view.centerYAnchor),
      stackView.leadingAnchor.constraint(greaterThanOrEqualTo: statusViewController.view.layoutMarginsGuide.leadingAnchor),
      stackView.trailingAnchor.constraint(lessThanOrEqualTo: statusViewController.view.layoutMarginsGuide.trailingAnchor),
    ])
    show(statusViewController)
  }

  private func show(_ viewController: UIViewController) {
    guard contentViewController !== viewController else { return }
    if let contentViewController {
      contentViewController.willMove(toParent: nil)
      contentViewController.view.removeFromSuperview()
      contentViewController.removeFromParent()
    }

    addChild(viewController)
    viewController.view.frame = view.bounds
    viewController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(viewController.view)
    viewController.didMove(toParent: self)
    contentViewController = viewController
  }
}
