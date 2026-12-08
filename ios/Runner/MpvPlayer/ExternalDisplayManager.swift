import UIKit

final class ExternalDisplayManager {
  static let shared = ExternalDisplayManager()

  private weak var activeCore: MpvPlayerCore?
  private var externalScene: UIWindowScene?
  private var externalWindow: UIWindow?
  private var externalRootViewController: UIViewController?
  private var playbackActive = false
  private var preservingPlayback = false
  private var preservationResetWorkItem: DispatchWorkItem?
  private let preservationTimeoutSeconds: TimeInterval
  private var accessoryEnabledHandler: ((Bool) -> Void)?

  init(preservationTimeout: TimeInterval = 5.0) {
    preservationTimeoutSeconds = preservationTimeout
  }

  static func isExternalDisplayRole(_ role: UISceneSession.Role) -> Bool {
    role.rawValue == "UIWindowSceneSessionRoleExternalDisplay"
      || role.rawValue == "UIWindowSceneSessionRoleExternalDisplayNonInteractive"
  }

  static var hasActiveApplicationScene: Bool {
    applicationWindowScenes.contains { $0.activationState == .foregroundActive }
  }

  static func mainApplicationWindow() -> UIWindow? {
    let scenes = applicationWindowScenes.sorted {
      scenePriority($0.activationState) < scenePriority($1.activationState)
    }

    for scene in scenes {
      if let window = scene.windows.first(where: { $0.isKeyWindow }) {
        return window
      }
    }

    for scene in scenes {
      if let window = scene.windows.first(where: { !$0.isHidden }) {
        return window
      }
    }

    return scenes.first?.windows.first
  }

  private static var applicationWindowScenes: [UIWindowScene] {
    UIApplication.shared.connectedScenes.compactMap { scene in
      guard let windowScene = scene as? UIWindowScene,
        !isExternalDisplayRole(windowScene.session.role)
      else { return nil }
      return windowScene
    }
  }

  private static func scenePriority(_ state: UIScene.ActivationState) -> Int {
    switch state {
    case .foregroundActive:
      return 0
    case .foregroundInactive:
      return 1
    case .background:
      return 2
    case .unattached:
      return 3
    @unknown default:
      return 4
    }
  }

  /// Whether the external-display scene accessory should currently claim the
  /// external screen instead of mirroring the device UI.
  var isExternalDisplayEnabled: Bool {
    playbackActive || preservingPlayback
  }

  var videoSuperview: UIView? {
    if accessoryEnabledHandler != nil && !isExternalDisplayEnabled {
      return nil
    }
    return externalRootViewController?.view
  }

  func setAccessoryEnabledHandler(_ handler: ((Bool) -> Void)?) {
    accessoryEnabledHandler = handler
    handler?(isExternalDisplayEnabled)
  }

  func attach(core: MpvPlayerCore) {
    if activeCore != nil && activeCore !== core && playbackActive {
      playbackActive = false
      preservingPlayback = true
    }
    activeCore = core
    cancelPreservationTimeout()
    discoverExistingExternalScene()
    core.externalDisplayDidChange()
  }

  func setPlaybackActive(_ active: Bool, for core: MpvPlayerCore) {
    guard activeCore === core else { return }

    let wasEnabled = isExternalDisplayEnabled
    if active {
      cancelPreservationTimeout()
      preservingPlayback = false
      playbackActive = true
    } else {
      // Newly initialized cores call `setVisible(false)` before loading media;
      // keep a replacement's preserved display active until it shows or exits.
      guard playbackActive else { return }
      playbackActive = false
      preservingPlayback = false
      cancelPreservationTimeout()
    }

    if isExternalDisplayEnabled != wasEnabled {
      notifyAccessoryEnabledChanged()
    }
  }

  func detach(core: MpvPlayerCore, preserveExternalDisplay: Bool = false) {
    guard activeCore === core else { return }

    let wasEnabled = isExternalDisplayEnabled
    let shouldPreserve = preserveExternalDisplay && wasEnabled
    activeCore = nil
    playbackActive = false
    preservingPlayback = shouldPreserve

    if shouldPreserve {
      schedulePreservationTimeout()
    } else {
      cancelPreservationTimeout()
    }

    if isExternalDisplayEnabled != wasEnabled {
      notifyAccessoryEnabledChanged()
    }
  }

  @discardableResult
  func connect(scene: UIWindowScene) -> UIWindow? {
    guard Self.isExternalDisplayRole(scene.session.role) else { return nil }

    externalScene = scene
    let window = ensureWindow(for: scene)
    activeCore?.externalDisplayDidChange()
    MpvLog.debug("[ExternalDisplayManager] External display connected")
    return window
  }

  func activate(scene: UIWindowScene) {
    guard Self.isExternalDisplayRole(scene.session.role) else { return }
    if externalScene !== scene {
      _ = connect(scene: scene)
      return
    }
    externalWindow?.isHidden = false
    activeCore?.externalDisplayDidChange()
  }

  func disconnect(scene: UIScene) {
    guard scene === externalScene else { return }

    externalWindow?.isHidden = true
    externalWindow = nil
    externalRootViewController = nil
    externalScene = nil
    activeCore?.externalDisplayDidChange()
    MpvLog.debug("[ExternalDisplayManager] External display disconnected")
  }

  func update(scene: UIWindowScene) {
    guard scene === externalScene else { return }
    externalRootViewController?.view.frame = scene.coordinateSpace.bounds
    activeCore?.externalDisplayDidChange()
  }

  private func discoverExistingExternalScene() {
    guard externalScene == nil else { return }

    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene,
        Self.isExternalDisplayRole(windowScene.session.role)
      else { continue }
      _ = connect(scene: windowScene)
      return
    }
  }

  private func ensureWindow(for scene: UIWindowScene) -> UIWindow {
    if let existing = externalWindow, existing.windowScene === scene {
      return existing
    }

    externalWindow?.isHidden = true

    let rootViewController = UIViewController()
    rootViewController.view.frame = scene.coordinateSpace.bounds
    rootViewController.view.backgroundColor = .black

    let window = UIWindow(windowScene: scene)
    window.rootViewController = rootViewController
    window.backgroundColor = .black
    window.isHidden = false

    externalRootViewController = rootViewController
    externalWindow = window
    return window
  }

  private func schedulePreservationTimeout() {
    cancelPreservationTimeout()
    let workItem = DispatchWorkItem { [weak self] in
      guard let self, self.preservingPlayback, self.activeCore == nil else { return }
      self.preservingPlayback = false
      self.preservationResetWorkItem = nil
      self.notifyAccessoryEnabledChanged()
    }
    preservationResetWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + preservationTimeoutSeconds, execute: workItem)
  }

  private func cancelPreservationTimeout() {
    preservationResetWorkItem?.cancel()
    preservationResetWorkItem = nil
  }

  private func notifyAccessoryEnabledChanged() {
    let enabled = isExternalDisplayEnabled
    if Thread.isMainThread {
      accessoryEnabledHandler?(enabled)
    } else {
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.accessoryEnabledHandler?(self.isExternalDisplayEnabled)
      }
    }
  }
}

#if compiler(>=6.4)
  extension ExternalDisplayManager {
    /// Apps built with the iOS 27 SDK get the non-interactive external-display
    /// scene only for a registered scene accessory; without one, iOS mirrors
    /// the device (#2471). The Info.plist scene roles still serve iOS 26 and
    /// earlier, and builds made with older SDKs.
    @available(iOS 27.0, *)
    static func makeSceneAccessoryConfiguration() -> UISceneConfiguration {
      let configuration = UISceneConfiguration(
        name: "external-display", sessionRole: .windowExternalDisplayNonInteractive)
      configuration.sceneClass = UIWindowScene.self
      configuration.delegateClass = ExternalDisplaySceneDelegate.self
      return configuration
    }
  }
#endif

class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?

  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard let windowScene = scene as? UIWindowScene,
      ExternalDisplayManager.isExternalDisplayRole(session.role)
    else { return }

    window = ExternalDisplayManager.shared.connect(scene: windowScene)
  }

  func sceneDidDisconnect(_ scene: UIScene) {
    ExternalDisplayManager.shared.disconnect(scene: scene)
    window = nil
  }

  func sceneWillEnterForeground(_ scene: UIScene) {
    guard let windowScene = scene as? UIWindowScene else { return }
    ExternalDisplayManager.shared.activate(scene: windowScene)
  }

  func sceneDidBecomeActive(_ scene: UIScene) {
    guard let windowScene = scene as? UIWindowScene else { return }
    ExternalDisplayManager.shared.activate(scene: windowScene)
  }

  func windowScene(
    _ windowScene: UIWindowScene,
    didUpdate previousCoordinateSpace: UICoordinateSpace,
    interfaceOrientation previousInterfaceOrientation: UIInterfaceOrientation,
    traitCollection previousTraitCollection: UITraitCollection
  ) {
    ExternalDisplayManager.shared.update(scene: windowScene)
  }
}
