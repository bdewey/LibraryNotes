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
  private var readyGeneration: UUID?
  private var selectedSetupLocation: LibraryStorageLocation = .local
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
    case .discoveringCloud:
      showStatus(title: "Looking for Your Library…", message: "Checking iCloud Drive.", showsActivity: true)
    case .downloadingCloud:
      showStatus(title: "Downloading Library…", message: "Waiting for iCloud Drive to make the library available.", showsActivity: true)
    case .initializing:
      showStatus(title: "Creating Library…", message: "Validating and reopening your library.", showsActivity: true)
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
    case .setupRequired(let context):
      showSetup(context)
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

  private func showSetup(_ context: LibrarySetupContext) {
    selectedSetupLocation = context.suggestedLocation
    let setupViewController = LibrarySetupViewController(
      context: context,
      locationChanged: { [weak self] location in self?.selectedSetupLocation = location },
      createAction: { [weak self] location in self?.createLibrary(at: location) },
      candidateAction: { [weak self] candidate, location in
        self?.initializeLibrary(from: [candidate.url], at: location)
      },
      chooseFileAction: { [weak self] location in self?.chooseSetupFiles(for: location) }
    )
    show(setupViewController)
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
      chooseSetupFiles(for: location)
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

  private func chooseSetupFiles(for location: LibraryStorageLocation) {
    selectedSetupLocation = location
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.libnotes, .kvcrdt], asCopy: true)
    picker.allowsMultipleSelection = true
    picker.delegate = self
    present(picker, animated: true)
  }

  private func createLibrary(at location: LibraryStorageLocation) {
    openTask?.cancel()
    openTask = Task { [weak self] in
      do {
        _ = try await self?.libraryController.createNewLibrary(at: location)
      } catch {
        // The controller publishes the recoverable failure.
      }
    }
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
      initializeLibrary(from: urls, at: selectedSetupLocation)
    }
  }
}

@MainActor
private final class LibrarySetupViewController: UIViewController {
  init(
    context: LibrarySetupContext,
    locationChanged: @escaping (LibraryStorageLocation) -> Void,
    createAction: @escaping (LibraryStorageLocation) -> Void,
    candidateAction: @escaping (LibraryCandidate, LibraryStorageLocation) -> Void,
    chooseFileAction: @escaping (LibraryStorageLocation) -> Void
  ) {
    self.context = context
    self.locationChanged = locationChanged
    self.createAction = createAction
    self.candidateAction = candidateAction
    self.chooseFileAction = chooseFileAction
    self.selectedLocation = context.suggestedLocation
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private let context: LibrarySetupContext
  private let locationChanged: (LibraryStorageLocation) -> Void
  private let createAction: (LibraryStorageLocation) -> Void
  private let candidateAction: (LibraryCandidate, LibraryStorageLocation) -> Void
  private let chooseFileAction: (LibraryStorageLocation) -> Void
  private var selectedLocation: LibraryStorageLocation

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .grailBackground

    let stack = UIStackView()
    stack.axis = .vertical
    stack.spacing = 16
    stack.alignment = .fill

    let titleLabel = UILabel()
    titleLabel.text = "Set Up Your Dogeared Library"
    titleLabel.font = .preferredFont(forTextStyle: .title2)
    titleLabel.textAlignment = .center
    stack.addArrangedSubview(titleLabel)

    if case .unavailable(let message) = context.cloudAvailability {
      let label = UILabel()
      label.text = message
      label.numberOfLines = 0
      label.textAlignment = .center
      stack.addArrangedSubview(label)
    }

    let locationControl = UISegmentedControl(items: ["iCloud Drive", "On This Device"])
    locationControl.selectedSegmentIndex = selectedLocation == .iCloud ? 0 : 1
    if case .unavailable = context.cloudAvailability {
      locationControl.setEnabled(false, forSegmentAt: 0)
    }
    locationControl.addAction(UIAction { [weak self] action in
      guard let self, let control = action.sender as? UISegmentedControl else { return }
      selectedLocation = control.selectedSegmentIndex == 0 ? .iCloud : .local
      locationChanged(selectedLocation)
    }, for: .valueChanged)
    stack.addArrangedSubview(locationControl)

    for candidate in context.candidates {
      let count = candidate.summary.noteCount
      let title = "Use \(candidate.displayName) (\(count) notes)"
      stack.addArrangedSubview(UIButton(type: .system, primaryAction: UIAction(title: title) { [weak self] _ in
        guard let self else { return }
        candidateAction(candidate, selectedLocation)
      }))
    }

    stack.addArrangedSubview(UIButton(type: .system, primaryAction: UIAction(title: "Choose Library File…") { [weak self] _ in
      guard let self else { return }
      chooseFileAction(selectedLocation)
    }))
    stack.addArrangedSubview(UIButton(type: .system, primaryAction: UIAction(title: "Create New Library") { [weak self] _ in
      guard let self else { return }
      createAction(selectedLocation)
    }))

    let noteLabel = UILabel()
    noteLabel.text = "Imported libraries are copied into Dogeared. The original files are not changed."
    noteLabel.font = .preferredFont(forTextStyle: .footnote)
    noteLabel.textColor = .secondaryLabel
    noteLabel.numberOfLines = 0
    noteLabel.textAlignment = .center
    stack.addArrangedSubview(noteLabel)

    view.addSubview(stack)
    stack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
      stack.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
    ])
  }
}
