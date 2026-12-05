import AppKit
import MacdisseyClient
import OSLog
import OdysseyConversion
import OdysseyCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private let logger = Logger(subsystem: "local.odyssey3d.research", category: "session")
  private var statusItem: NSStatusItem!
  private let threeD = ThreeDSession()
  private var threeDStatus = "3D is off"
  private var shortcutModifiers = ShortcutModifiers.load()
  private var stereoInput = StereoInputSettings.load()
  private lazy var stereoOptions = StereoInputSettingsWindowController(
    current: { [weak self] in self?.stereoInput ?? StereoInputSettings() },
    apply: { [weak self] value in self?.applyStereoInput(value) })
  private let depthLibrary = DepthModelLibrary.shared
  private lazy var depthModels = DepthModelsWindowController(
    library: depthLibrary,
    performChange: { [weak self] action in self?.presentAfterStopping(action) })
  private var hotKeys: AppHotKeys?
  private var running = false
  private var changing = false
  private var stopping = false
  private var startTask: Task<Void, Never>?
  private var terminationPending = false
  private var afterStop: (() -> Void)?
  private let alerts = AlertPresenter()
  private var factoryProfile: FactoryProfile?
  private var factoryLoading = false
  private var directHost: DirectStereoHost?
  private var directAppName: String?
  private var allowsAppConnections: Bool {
    UserDefaults.standard.object(forKey: "allowAppConnections") as? Bool ?? false
  }
  private var allowsStereoURLCommands: Bool {
    UserDefaults.standard.bool(forKey: "allowStereoURLCommands")
  }
  private var pendingURLInput: StereoInputSettings?
  private var factoryStatus = "Connect the Odyssey video and USB cables."
  private lazy var settings = SettingsWindowController(
    currentModifiers: { [weak self] in self?.shortcutModifiers ?? .standard },
    applyModifiers: { [weak self] value in try self?.changeShortcuts(to: value) },
    currentLayout: { [weak self] in
      guard let self, self.stereoInput.format.isSBS else { return nil }
      return self.stereoInput.format == .fullSBS ? .fullWidth : .halfWidth
    },
    applyLayout: { [weak self] layout in self?.selectLayout(layout) },
    showStereoInput: { [weak self] in self?.showStereoOptions() },
    showDepthModels: { [weak self] in self?.showDepthModels() })

  func applicationDidFinishLaunching(_ notification: Notification) {
    depthLibrary.prepareSelectedModel()
    if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
      let icon = NSImage(contentsOf: iconURL)
    {
      NSApp.applicationIconImage = icon
    }
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let menuIconURL = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"),
      let menuIcon = NSImage(contentsOf: menuIconURL)
    {
      menuIcon.size = NSSize(width: 20, height: 20)
      menuIcon.isTemplate = true
      statusItem.button?.image = menuIcon
      statusItem.button?.imageScaling = .scaleProportionallyDown
    }
    statusItem.button?.setAccessibilityLabel("macdissey 3d")
    let menu = NSMenu()
    menu.autoenablesItems = false
    menu.delegate = self
    statusItem.menu = menu
    rebuildMenu()
    loadFactoryProfile()
    configureAppConnections()
    do { try changeShortcuts(to: shortcutModifiers) } catch { show(error.localizedDescription) }
    threeD.failure = { [weak self] error in
      self?.stop3D(message: error.localizedDescription, reason: "pipeline error")
    }
    threeD.status = { [weak self] status in
      self?.threeDStatus = status
      self?.refreshStatus()
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(displayChanged),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    for name in [
      NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification,
    ] {
      NSWorkspace.shared.notificationCenter.addObserver(
        self, selector: #selector(displayChanged), name: name, object: nil)
    }
    if CommandLine.arguments.contains("--stereo-options") { showStereoOptions() }
    if CommandLine.arguments.contains("--depth-models") { showDepthModels() }
    if CommandLine.arguments.contains("--settings") { showSettings() }
    if CommandLine.arguments.contains("--about") { showAbout() }
    startPendingURLSession()
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    guard allowsStereoURLCommands, !terminationPending else { return }
    for url in urls {
      switch StereoURLCommand(url) {
      case .start(let format):
        guard !running, !changing, !stopping else { continue }
        var input = stereoInput
        if let format { input.format = format }
        pendingURLInput = input
        if statusItem != nil, factoryProfile == nil { loadFactoryProfile() }
        startPendingURLSession()
      case .stop:
        stop3D(reason: "3D URL command")
      case nil:
        continue
      }
    }
  }

  private func startPendingURLSession() {
    guard statusItem != nil, !factoryLoading, let input = pendingURLInput else { return }
    pendingURLInput = nil
    guard allowsStereoURLCommands, !terminationPending, !running, !changing else { return }
    activate3D(mode: .video, stereoOverride: input) { [weak self] result in
      if case .failure(let error) = result, !(error is CancellationError) {
        self?.logger.error("3D URL start: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  func menuWillOpen(_ menu: NSMenu) {
    if running || changing {
      // Our own windows are excluded from capture, so this menu would be
      // invisible underneath the 3D overlay. Exit tracking before awaiting
      // shutdown, then reopen it after the real desktop is visible.
      afterStop = { [weak self] in self?.statusItem.button?.performClick(nil) }
      DispatchQueue.main.async { [weak self, weak menu] in
        menu?.cancelTracking()
        self?.stop3D()
      }
      return
    }
    loadFactoryProfile()
    rebuildMenu()
  }

  private func loadFactoryProfile() {
    guard !factoryLoading, !running, !changing else { return }
    guard
      let port = Hardware.devices().first(where: { $0.vendorID == 0x354b && $0.productID == 0x0116 }
      )?.serialPort
    else {
      factoryProfile = nil
      factoryStatus = "Connect the Odyssey video and USB cables."
      refreshStatus()
      return
    }
    factoryLoading = true
    factoryStatus = "Loading the monitor's factory calibration…"
    Task {
      do {
        factoryProfile = try await Task.detached { try FactoryProfile.retrieve(port: port) }.value
        factoryStatus = "Ready for 3D"
      } catch {
        factoryProfile = nil
        factoryStatus = "Could not load factory calibration: " + error.localizedDescription
      }
      factoryLoading = false
      refreshStatus()
      startPendingURLSession()
    }
  }

  private func item(_ title: String, _ action: Selector) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = self
    return item
  }

  private func rebuildMenu() {
    guard let menu = statusItem.menu else { return }
    menu.removeAllItems()
    menu.addItem(item("About macdissey 3d…", #selector(showAbout)))
    menu.addItem(item("Settings…", #selector(showSettings)))
    let connections = item("Allow App Connections", #selector(toggleAppConnections))
    connections.state = allowsAppConnections ? .on : .off
    connections.toolTip =
      "Let integrated apps on this Mac start 3D automatically and receive tracking positions."
    menu.addItem(connections)
    if allowsAppConnections,
      let status = directAppName.map({ "Connected app: " + $0 })
        ?? (directHost == nil ? "App connections unavailable" : nil)
    {
      menu.addItem(NSMenuItem(title: status, action: nil, keyEquivalent: ""))
    }
    let urlCommands = item("Allow 3D URL Commands", #selector(toggleStereoURLCommands))
    urlCommands.state = allowsStereoURLCommands ? .on : .off
    urlCommands.toolTip = "Let apps and websites start or stop 3D by opening macdissey links."
    menu.addItem(urlCommands)
    menu.addItem(.separator())
    let toggle = item(
      changing
        ? (stopping ? "Deactivating 3D…" : "Activating 3D…")
        : (running ? "Deactivate 3D" : "Activate 3D"), #selector(toggle3D))
    toggle.isEnabled = !changing
    toggle.toolTip =
      running
      ? "Stop 3D and restore the desktop. Press \(shortcutModifiers.displayName(for: .exit))."
      : "Show a fullscreen stereo video in 3D. Press \(shortcutModifiers.displayName(for: .stereo)) to activate; \(shortcutModifiers.displayName(for: .exit)) stops 3D."
    menu.addItem(toggle)
    let conversion = item("Convert 2D Video to 3D (Experimental)", #selector(toggleConversion))
    conversion.isEnabled = !running && !changing
    conversion.toolTip =
      "\(shortcutModifiers.displayName(for: .conversion)). Converts a fullscreen ordinary video; \(shortcutModifiers.displayName(for: .exit)) exits."
    menu.addItem(conversion)
    menu.addItem(.separator())
    let inputMenu = NSMenu()
    inputMenu.autoenablesItems = false
    for format in StereoInputFormat.allCases {
      let option = item(format.title, #selector(selectStereoInput(_:)))
      option.tag = format.rawValue
      option.state = stereoInput.format == format ? .on : .off
      inputMenu.addItem(option)
    }
    inputMenu.addItem(.separator())
    let swap = item("Swap Left and Right Eyes", #selector(swapStereoEyes))
    swap.state = stereoInput.swapEyes ? .on : .off
    inputMenu.addItem(swap)
    inputMenu.addItem(item("Input Options…", #selector(showStereoOptions)))
    let input = NSMenuItem(
      title: "Stereo Input: " + stereoInput.format.title, action: nil, keyEquivalent: "")
    input.submenu = inputMenu
    menu.addItem(input)
    menu.addItem(.separator())
    menu.addItem(item("Quit macdissey 3d", #selector(quit)))
    refreshStatus()
  }

  private func refreshStatus() {
    let status = directAppName.map { $0 + " · " + threeDStatus } ?? threeDStatus
    statusItem.button?.toolTip =
      "macdissey 3d — " + (running || changing ? status : factoryStatus)
  }

  private func selectLayout(_ layout: SBSLayout) {
    var value = stereoInput
    value.format = layout == .fullWidth ? .fullSBS : .halfSBS
    applyStereoInput(value)
  }

  private func applyStereoInput(_ value: StereoInputSettings) {
    if running || changing {
      presentAfterStopping { [weak self] in self?.applyStereoInput(value) }
      return
    }
    stereoInput = value.validated
    stereoInput.save()
    if stereoInput.format.isSBS {
      let layout: SBSLayout = stereoInput.format == .fullSBS ? .fullWidth : .halfWidth
      UserDefaults.standard.set(layout.rawValue, forKey: "videoLayout")
    }
    rebuildMenu()
  }

  @objc private func selectStereoInput(_ sender: NSMenuItem) {
    guard let format = StereoInputFormat(rawValue: sender.tag) else { return }
    var value = stereoInput
    value.format = format
    applyStereoInput(value)
  }

  @objc private func swapStereoEyes() {
    var value = stereoInput
    value.swapEyes.toggle()
    applyStereoInput(value)
  }

  @objc private func showStereoOptions() {
    presentAfterStopping { [weak self] in self?.stereoOptions.present() }
  }

  private func changeShortcuts(to value: ShortcutModifiers) throws {
    if let hotKeys {
      try hotKeys.setModifiers(value)
    } else {
      hotKeys = try AppHotKeys(modifiers: value) { [weak self] in self?.handleShortcut($0) }
    }
    shortcutModifiers = value
    value.save()
    rebuildMenu()
  }

  private func handleShortcut(_ action: ShortcutAction) {
    switch action {
    case .stereo: toggle3D()
    case .conversion: toggleConversion()
    case .exit: stop3D()
    default:
      guard running, threeD.mode == .conversion, let adjustment = action.adjustment else { return }
      threeD.adjustConversion(depth: adjustment.depth, popOut: adjustment.popOut)
    }
  }

  private func setShortcutContext(_ context: AppHotKeys.Context) throws {
    if let hotKeys {
      try hotKeys.setContext(context)
    } else {
      hotKeys = try AppHotKeys(modifiers: shortcutModifiers, context: context) {
        [weak self] in self?.handleShortcut($0)
      }
    }
  }

  @objc private func toggle3D() {
    activate3D(mode: .video)
  }

  @objc private func toggleConversion() {
    if running || changing {
      stop3D()
      return
    }
    if !running && !changing
      && Bundle.main.url(forResource: "model", withExtension: "onnx", subdirectory: "Conversion")
        == nil
    {
      show("This build does not include the private 2D conversion assets.")
      return
    }
    do { threeD.depthModel = try depthLibrary.configuration() } catch {
      show(error.localizedDescription)
      return
    }
    activate3D(mode: .conversion)
  }

  private func activate3D(
    mode: PresentationMode, stereoOverride: StereoInputSettings? = nil,
    completion: ((Result<Void, Error>) -> Void)? = nil
  ) {
    guard !stopping else {
      completion?(.failure(AppError.unavailable("3D is busy.")))
      return
    }
    if running || changing {
      if let completion {
        completion(.failure(AppError.unavailable("3D is already active.")))
      } else {
        stop3D()
      }
      return
    }
    let screens = NSScreen.screens.filter(Hardware.isOdyssey)
    guard screens.count == 1, let screen = screens.first, let profile = factoryProfile else {
      if let completion {
        completion(.failure(AppError.unavailable(factoryStatus)))
      } else {
        show(factoryStatus)
      }
      return
    }
    do {
      try setShortcutContext(mode == .conversion ? .conversion : .active)
    } catch {
      try? setShortcutContext(.idle)
      if let completion { completion(.failure(error)) } else { show(error.localizedDescription) }
      return
    }
    settings.close()
    if mode == .video {
      let input = stereoOverride ?? stereoInput
      threeD.stereoSettings = input
      threeD.layout = input.format == .fullSBS ? .fullWidth : .halfWidth
    }
    threeD.mode = mode
    changing = true
    threeDStatus = "Starting 3D…"
    rebuildMenu()
    startTask = Task { [weak self] in
      guard let self else { return }
      var failureMessage: String?
      do {
        try await threeD.start(on: screen, profile: profile)
        running = true
        completion?(.success(()))
      } catch {
        running = false
        try? setShortcutContext(.idle)
        threeDStatus = "3D is off"
        if !(error is CancellationError) { failureMessage = error.localizedDescription }
        completion?(.failure(error))
      }
      if !stopping { changing = false }
      startTask = nil
      rebuildMenu()
      if completion == nil, let failureMessage, !stopping, !terminationPending {
        show(failureMessage)
      }
    }
  }

  private func stop3D(message: String? = nil, reason: String = "user request") {
    pendingURLInput = nil
    guard (running || changing) && !stopping else { return }
    logger.notice("Stopping 3D: \(reason, privacy: .public)")
    stopping = true
    if threeD.mode == .direct {
      directAppName = nil
      directHost?.endSession()
    }
    let pendingStart = startTask
    pendingStart?.cancel()
    changing = true
    rebuildMenu()
    Task {
      await pendingStart?.value
      await threeD.stop()
      running = false
      changing = false
      stopping = false
      threeDStatus = "3D is off"
      try? setShortcutContext(.idle)
      rebuildMenu()
      if terminationPending {
        NSApp.reply(toApplicationShouldTerminate: true)
        return
      }
      if let message { show(message) }
      let action = afterStop
      afterStop = nil
      action?()
    }
  }

  @objc private func toggleAppConnections() {
    UserDefaults.standard.set(!allowsAppConnections, forKey: "allowAppConnections")
    configureAppConnections()
    rebuildMenu()
  }

  @objc private func toggleStereoURLCommands() {
    UserDefaults.standard.set(!allowsStereoURLCommands, forKey: "allowStereoURLCommands")
    if !allowsStereoURLCommands { pendingURLInput = nil }
    rebuildMenu()
  }

  private func configureAppConnections() {
    guard allowsAppConnections else {
      directHost?.stop()
      directHost = nil
      directAppName = nil
      return
    }
    guard directHost == nil else { return }
    do {
      let host = try makeDirectHost()
      directHost = host
      if !host.serviceAliasRegistered {
        logger.error("Could not register the fixed DirectStereo service name.")
      }
    } catch { logger.error("App connections: \(error.localizedDescription, privacy: .public)") }
  }

  private func makeDirectHost() throws
    -> DirectStereoHost
  {
    try DirectStereoHost(
      serviceAlias: StereoSession.fixedServiceName,
      begin: { [weak self] configuration, input, reply in
        Task { @MainActor in
          guard let self else {
            reply(.failure(AppError.unavailable("macdissey is closing.")))
            return
          }
          self.startDirect(
            configuration, input: input, reply: reply)
        }
      },
      end: { [weak self] input in
        Task { @MainActor in
          guard let self, self.threeD.directInput === input else { return }
          self.directAppName = nil
          if self.threeD.mode == .direct {
            self.stop3D(reason: "direct stereo client ended")
          }
          self.rebuildMenu()
        }
      })
  }

  private func startDirect(
    _ configuration: DirectStereoConfiguration, input: DirectStereoInput,
    reply: @escaping (Result<DirectStereoOutput, Error>) -> Void
  ) {
    Task { @MainActor in
      do {
        while stopping {
          guard input.isOpen, self.allowsAppConnections else { throw CancellationError() }
          try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard !running, !changing, !stopping else {
          throw AppError.unavailable("3D is already active.")
        }
        if factoryProfile == nil { loadFactoryProfile() }
        while factoryLoading {
          guard input.isOpen, self.allowsAppConnections else { throw CancellationError() }
          try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard input.isOpen, self.allowsAppConnections, !running, !changing, !stopping else {
          throw AppError.unavailable("The direct stereo request was cancelled or 3D is busy.")
        }
        threeD.directInput = input
        activate3D(mode: .direct) { [weak self = self] result in
          guard let self else {
            reply(.failure(CancellationError()))
            return
          }
          switch result {
          case .failure(let error):
            if self.threeD.directInput === input { self.threeD.directInput = nil }
            reply(.failure(error))
          case .success:
            guard let output = self.threeD.directOutput else {
              reply(.failure(AppError.unavailable("Direct output did not initialize.")))
              self.stop3D()
              return
            }
            self.directAppName =
              NSRunningApplication(processIdentifier: configuration.processID)?.localizedName
              ?? configuration.name
            self.threeDStatus = "Connected: " + (self.directAppName ?? configuration.name)
            self.rebuildMenu()
            reply(.success(output))
          }
        }
      } catch { reply(.failure(error)) }
    }
  }

  @objc private func displayChanged(_ notification: Notification) {
    // A native-mode switch during startup generates this notification.
    if notification.name == NSApplication.didChangeScreenParametersNotification {
      if changing || threeD.outputDisplayIsUnchanged { return }
    }
    stop3D(reason: notification.name.rawValue)
  }

  private func presentAfterStopping(_ action: @escaping () -> Void) {
    if running || changing {
      afterStop = action
      stop3D()
    } else {
      action()
    }
  }

  @objc private func showDepthModels() {
    presentAfterStopping { [weak self] in self?.depthModels.present() }
  }

  @objc private func showSettings() {
    presentAfterStopping { [weak self] in self?.settings.present() }
  }

  @objc private func showAbout() {
    presentAfterStopping { [weak self] in
      guard let self else { return }
      let version =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
      let alert = NSAlert()
      alert.messageText = "macdissey 3d"
      alert.informativeText =
        "Watch fullscreen stereo videos in glasses-free 3D on your Samsung Odyssey 3D monitor. The app uses the monitor’s factory calibration and tracks your eyes to align the 3D image as you move.\n\nPlay a stereo video fullscreen, choose its Stereo Input format, then select Activate 3D or press \(self.shortcutModifiers.displayName(for: .stereo)). Press \(self.shortcutModifiers.displayName(for: .exit)) to stop.\n\nConvert ordinary fullscreen 2D video with \(self.shortcutModifiers.displayName(for: .conversion)) (Experimental). During conversion, \(self.shortcutModifiers.displayName(for: .decreaseDepth))/5 adjusts Depth and \(self.shortcutModifiers.displayName(for: .decreasePopOut))/7 adjusts Pop-Out. Change the shared modifiers for every shortcut in Settings.\n\nVersion \(version)\nLicense: MIT (app source; third-party components retain their own licenses)."
      alert.icon = NSApp.applicationIconImage
      alert.addButton(withTitle: "OK")
      alerts.present(alert)
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    alerts.dismiss()
    guard running || changing else { return .terminateNow }
    terminationPending = true
    afterStop = nil
    stop3D()
    return .terminateLater
  }

  @objc private func quit() { NSApp.terminate(nil) }

  private func show(_ message: String) {
    let alert = NSAlert()
    alert.messageText = "macdissey 3d"
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    alerts.present(alert)
  }
}
