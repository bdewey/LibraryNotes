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
      message: "The move did not finish. Your selected library remains active, and Dogeared kept the recovery material needed to retry.\n\n\(description)",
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

@MainActor
final class LibrarySettingsViewController: UIViewController {
  init(libraryController: LibraryController) {
    self.libraryController = libraryController
    super.init(nibName: nil, bundle: nil)
    title = "Library"
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private let libraryController: LibraryController
  private let storageValueLabel = UILabel()
  private let storageDetailLabel = UILabel()
  private let moveButton = UIButton(type: .system)
  private let activityIndicator = UIActivityIndicatorView(style: .medium)
  private var stateSubscription: AnyCancellable?
  private var moveTask: Task<Void, Never>?

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .grailBackground
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      systemItem: .done,
      primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) }
    )

    let storageTitleLabel = UILabel()
    storageTitleLabel.text = "Storage Location"
    storageTitleLabel.font = .preferredFont(forTextStyle: .headline)
    storageValueLabel.font = .preferredFont(forTextStyle: .title3)
    storageDetailLabel.font = .preferredFont(forTextStyle: .footnote)
    storageDetailLabel.textColor = .secondaryLabel
    storageDetailLabel.numberOfLines = 0
    moveButton.configuration = .borderedProminent()
    moveButton.configuration?.title = "Move Library to iCloud"
    moveButton.addAction(UIAction { [weak self] _ in self?.prepareMove() }, for: .touchUpInside)

    let buttonRow = UIStackView(arrangedSubviews: [moveButton, activityIndicator])
    buttonRow.axis = .horizontal
    buttonRow.spacing = 12
    buttonRow.alignment = .center
    let stack = UIStackView(arrangedSubviews: [
      storageTitleLabel,
      storageValueLabel,
      storageDetailLabel,
      buttonRow,
    ])
    stack.axis = .vertical
    stack.spacing = 12
    view.addSubview(stack)
    stack.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 32),
      stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.layoutMarginsGuide.leadingAnchor),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: view.layoutMarginsGuide.trailingAnchor),
      stack.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
    ])

    stateSubscription = libraryController.$state.sink { [weak self] _ in self?.updateState() }
    updateState()
  }

  deinit {
    moveTask?.cancel()
  }

  private func updateState() {
    switch libraryController.currentSession?.location {
    case .local:
      storageValueLabel.text = "On This Device"
      moveButton.configuration?.title = "Move Library to iCloud"
      if libraryController.canMoveLocalLibraryToICloud() {
        storageDetailLabel.text = "This library is stored locally. Moving it retains the local file as a recovery copy; it will no longer be edited after the switch."
        moveButton.isHidden = false
      } else {
        storageDetailLabel.text = "This library is stored locally. Sign in to iCloud Drive to make cloud storage available."
        moveButton.isHidden = true
      }
    case .iCloud:
      storageValueLabel.text = "iCloud Drive"
      storageDetailLabel.text = "Dogeared is using iCloud storage. Moving to this device replaces the local library after saving a backup of any previous local file. The iCloud library is left intact."
      #if targetEnvironment(macCatalyst)
        moveButton.configuration?.title = "Move Library to This Mac"
      #else
        moveButton.configuration?.title = "Move Library to This Device"
      #endif
      moveButton.isHidden = false
    case nil:
      storageValueLabel.text = "Unavailable"
      storageDetailLabel.text = "Open the library before changing its storage location."
      moveButton.isHidden = true
    }
  }

  private func prepareMove() {
    setBusy(true)
    moveTask = Task { [weak self] in
      guard let self else { return }
      do {
        let destination: LibraryMoveDestination = if libraryController.currentSession?.location == .iCloud {
          try libraryController.inspectLocalMoveDestination()
        } else {
          try await libraryController.inspectICloudMoveDestination()
        }
        setBusy(false)
        if libraryController.currentSession?.location == .iCloud {
          confirmMoveToLocal(destination: destination)
        } else {
          confirmMove(destination: destination)
        }
      } catch {
        setBusy(false)
        showError(error)
      }
    }
  }

  private func confirmMove(destination: LibraryMoveDestination) {
    let message = switch destination {
    case .empty:
      "Dogeared will copy and verify this library in iCloud, then keep the local file as a recovery copy."
    case .existing:
      "An iCloud library already exists. Dogeared will merge it with this local library using the normal library import rules, preserve both recovery copies, and verify the result before switching."
    }
    let alert = UIAlertController(title: "Move Library to iCloud?", message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
    alert.addAction(UIAlertAction(title: "Move", style: .default) { [weak self] _ in
      self?.performMove()
    })
    present(alert, animated: true)
  }

  private func confirmMoveToLocal(destination: LibraryMoveDestination) {
    let message = switch destination {
    case .empty:
      "Dogeared will copy and verify the iCloud library on this device, then switch to it. The iCloud library will remain intact."
    case .existing:
      "The existing local library will be replaced, not merged. Dogeared will first back it up in the app's Application Support/Library/Recovery folder, then copy and verify the iCloud library. The backup is not automatically visible in Finder, and the iCloud library remains intact."
    }
    let alert = UIAlertController(title: "Move Library to This Device?", message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
    alert.addAction(UIAlertAction(title: "Replace Local Library", style: .destructive) { [weak self] _ in
      self?.performMoveToLocal()
    })
    present(alert, animated: true)
  }

  private func performMoveToLocal() {
    setBusy(true)
    moveTask = Task { [weak self] in
      guard let self else { return }
      do {
        _ = try await libraryController.moveICloudLibraryToLocal()
        setBusy(false)
      } catch {
        if viewIfLoaded?.window != nil {
          setBusy(false)
          showError(error)
        }
      }
    }
  }

  private func performMove() {
    setBusy(true)
    moveTask = Task { [weak self] in
      guard let self else { return }
      do {
        _ = try await libraryController.moveLocalLibraryToICloud()
      } catch {
        if viewIfLoaded?.window != nil {
          setBusy(false)
          showError(error)
        }
      }
    }
  }

  private func setBusy(_ isBusy: Bool) {
    moveButton.isEnabled = !isBusy
    if isBusy {
      activityIndicator.startAnimating()
    } else {
      activityIndicator.stopAnimating()
    }
  }

  private func showError(_ error: any Error) {
    let alert = UIAlertController(title: "Could Not Move Library", message: error.localizedDescription, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "OK", style: .default))
    present(alert, animated: true)
  }
}
