// Copyright (c) 2018-2026  Brian Dewey. Covered by the Apache 2.0 license.

import Combine
import UIKit
import UniformTypeIdentifiers

@MainActor
final class LibraryHostViewController: UIViewController {
  typealias ReadyViewControllerBuilder = @MainActor (LibrarySession) -> UIViewController

  private let libraryController: LibraryController
  private let makeReadyViewController: ReadyViewControllerBuilder
  private var stateSubscription: AnyCancellable?
  private var openTask: Task<Void, Never>?
  private var contentViewController: UIViewController?
  private var delaysOpeningStatus = true
  private var readyGeneration: UUID?
  private var selectedRecoveryLocation: LibraryStorageLocation = .local
  private var presentedRecoveryCandidateIDs = Set<String>()
  private var presentedMoveFailureDescription: String?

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
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
      guard let self, delaysOpeningStatus else { return }
      delaysOpeningStatus = false
      render(libraryController.state)
    }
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
      showOpeningStatus(title: "Opening Library…")
    case .discoveringCloud:
      showOpeningStatus(title: "Looking for Your Library…", message: "Checking iCloud Drive.")
    case .downloadingCloud:
      showOpeningStatus(title: "Downloading Library…", message: "Waiting for iCloud Drive to make the library available.")
    case .initializing:
      showOpeningStatus(title: "Creating Library…")
    case .movingToICloud:
      showStatus(
        title: "Moving Library to iCloud…",
        message: "Dogeared is preserving recovery copies and verifying the iCloud library.",
        showsActivity: true
      )
    case .movingToLocal:
      showStatus(
        title: "Moving Library to This Device…",
        message: "Dogeared is backing up any previous local library and verifying the replacement.",
        showsActivity: true
      )
    case .ready(let session):
      presentedMoveFailureDescription = nil
      if readyGeneration != session.generation {
        show(makeReadyViewController(session))
        readyGeneration = session.generation
      }
      presentNextRecoveryCandidate(from: session)
    case .moveFailed(let session, let error):
      if readyGeneration != session.generation {
        show(makeReadyViewController(session))
        readyGeneration = session.generation
      }
      presentMoveFailure(error, location: session.location)
    case .recoveryRequired(let failure):
      showRecovery(failure)
    }
  }

  private func presentMoveFailure(_ error: any Error, location: LibraryStorageLocation) {
    let description = error.localizedDescription
    guard presentedMoveFailureDescription != description, presentedViewController == nil else { return }
    presentedMoveFailureDescription = description
    let alert = UIAlertController(
      title: location == .iCloud ? "Library Still in iCloud" : "Library Still on This Device",
      message: "The move did not finish. Your selected library remains active.\n\n\(description)",
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: "OK", style: .default))
    present(alert, animated: true)
  }

  private func showRecovery(_ failure: LibraryOpenFailure) {
    let location = recoveryLocation(for: failure)
    var actions = failure.candidates.map { candidate in
      (
        "Recover from \(candidate.displayName)",
        { [weak self] in
          guard let self else { return }
          initializeLibrary(from: [candidate.url], at: location)
        }
      )
    }
    actions.append(("Retry", { [weak self] in
      guard let self else { return }
      openLibrary()
    }))
    actions.append(("Recover from File…", { [weak self] in
      guard let self else { return }
      chooseRecoveryFiles(for: location)
    }))
    showStatus(
      title: "Library Unavailable",
      message: failure.error.localizedDescription,
      showsActivity: false,
      actions: actions
    )
  }

  private func recoveryLocation(for failure: LibraryOpenFailure) -> LibraryStorageLocation {
    if failure.error is LibraryLocationError { return .local }
    if let discoveryError = failure.error as? LibraryDiscoveryError,
       case .iCloudIdentityUnavailable = discoveryError
    {
      return .local
    }
    return failure.selection?.location ?? .local
  }

  private func chooseRecoveryFiles(for location: LibraryStorageLocation) {
    selectedRecoveryLocation = location
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.libnotes, .kvcrdt], asCopy: true)
    picker.allowsMultipleSelection = true
    picker.delegate = self
    present(picker, animated: true)
  }

  private func initializeLibrary(from urls: [URL], at location: LibraryStorageLocation) {
    openTask?.cancel()
    openTask = Task { [weak self] in
      do {
        _ = try await self?.libraryController.initializeLibrary(from: urls, at: location)
      } catch {
        if self?.libraryController.currentSession != nil {
          self?.showError(error)
        }
      }
    }
  }

  private func presentNextRecoveryCandidate(from session: LibrarySession) {
    guard presentedViewController == nil,
          let candidate = session.recoveryCandidates.first(where: {
            !presentedRecoveryCandidateIDs.contains($0.id)
          })
    else {
      return
    }
    presentedRecoveryCandidateIDs.insert(candidate.id)
    let noteCount = candidate.summary.noteCount
    let alert = UIAlertController(
      title: "Another Library Copy Was Found",
      message: "\(candidate.displayName) contains \(noteCount) notes. Import it into the active library? The other copy will be kept.",
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: "Not Now", style: .cancel))
    alert.addAction(UIAlertAction(title: "Import", style: .default) { [weak self] _ in
      Task { [weak self] in
        do {
          _ = try await self?.libraryController.importRecoveryCandidate(candidate)
        } catch {
          self?.showError(error)
        }
      }
    })
    present(alert, animated: true)
  }

  private func showError(_ error: any Error) {
    let alert = UIAlertController(title: "Library Operation Failed", message: error.localizedDescription, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "OK", style: .default))
    present(alert, animated: true)
  }

  private func showOpeningStatus(title: String, message: String? = nil) {
    guard !delaysOpeningStatus else { return }
    showStatus(title: title, message: message, showsActivity: true)
  }

  private func showStatus(
    title: String,
    message: String? = nil,
    showsActivity: Bool,
    actions: [(String, () -> Void)] = []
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

    for (title, action) in actions {
      stackView.addArrangedSubview(UIButton(type: .system, primaryAction: UIAction(title: title) { _ in
        action()
      }))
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
    delaysOpeningStatus = false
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

extension LibraryHostViewController: UIDocumentPickerDelegate {
  nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      initializeLibrary(from: urls, at: selectedRecoveryLocation)
    }
  }
}
