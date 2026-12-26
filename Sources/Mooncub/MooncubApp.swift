import AppKit
import Darwin
import MooncubCore
import SwiftUI

@main
@MainActor
final class MooncubAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let preferences = PreferencesStore()
    private let sessionStore = KeychainStore()
    private let apiClient = TuyaAPIClient()
    private lazy var supervisor = StreamSupervisor(preferences: preferences, apiClient: apiClient)
    private lazy var videoWindowController = VideoWindowController(preferences: preferences)

    private var signInWindow: NSWindow?
    private var signInModel: SignInViewModel?
    private let settingsAccountState = SettingsAccountState()
    private var settingsWindowController: SettingsWindowController?
    private var safetyGuideWindow: NSWindow?

    private var activeConfig: BridgeConfig?
    private var currentCameraIndex: Int = 0

    // Dynamic Menu Bar references
    private var cameraMenu: NSMenu!
    private var viewMenu: NSMenu!
    private var signOutMenuItem: NSMenuItem!

    static func main() {
        umask(0o077)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = MooncubAppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        loadFallbackAppIconIfNeeded()
        setupMainMenu()
        wireSupervisorAndVideoWindow()
        restoreSessionOrShowSignIn()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if activeConfig != nil {
            videoWindowController.saveWatchStateNow()
        }
        supervisor.stopStream(reconnecting: false)
    }

    // MARK: - Wiring

    private func wireSupervisorAndVideoWindow() {
        videoWindowController.onContextMenuRequested = { [weak self] in
            self?.buildContextMenu()
        }
        videoWindowController.onWindowClosed = { [weak self] in
            self?.supervisor.stopStream(reconnecting: false)
        }

        supervisor.onFrameAccepted = { [weak self] pixelBuffer, receivedMonotonic, frameTime in
            guard let self else { return }
            self.videoWindowController.canvasView.setFrame(
                pixelBuffer,
                receivedMonotonic: receivedMonotonic,
                frameTime: frameTime
            )
            self.videoWindowController.syncHUDPreferences(
                temperatureCelsius: self.supervisor.temperatureCelsius,
                route: self.supervisor.route
            )
        }

        supervisor.onFrameCleared = { [weak self] placeholder, warning in
            self?.videoWindowController.canvasView.clearFrame(placeholder: placeholder, warning: warning)
        }

        supervisor.onHudRefreshNeeded = { [weak self] in
            guard let self else { return }
            self.videoWindowController.syncHUDPreferences(
                temperatureCelsius: self.supervisor.temperatureCelsius,
                route: self.supervisor.route
            )
        }

        supervisor.onWatchdogPulse = { [weak self] in
            self?.videoWindowController.pulseWatchdog()
        }

        supervisor.onWatchdogDisarm = { [weak self] in
            self?.videoWindowController.watchdog.disarm()
        }

        supervisor.onWatchdogClose = { [weak self] in
            self?.videoWindowController.watchdog.close()
        }
    }

    private func loadFallbackAppIconIfNeeded() {
        if let bundled = Bundle.main.image(forResource: "Mooncub") {
            NSApp.applicationIconImage = bundled
            return
        }
        let devPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("assets/mooncub.png")
        if let image = NSImage(contentsOf: devPath) {
            NSApp.applicationIconImage = image
        }
    }

    // MARK: - Session & Window Flow

    private func restoreSessionOrShowSignIn() {
        do {
            if let saved = try sessionStore.load(), !saved.cameras.isEmpty {
                startWatching(config: saved)
                return
            }
        } catch {
            showSignInWindow(initialError: "Saved session unavailable. You can sign in again.")
            return
        }
        showSignInWindow(initialError: nil)
    }

    private func showSignInWindow(initialError: String?) {
        videoWindowController.dismiss()
        if signInWindow == nil {
            let model = SignInViewModel(apiClient: apiClient) { [weak self] config, remember in
                self?.handleCompletedSignIn(config: config, rememberInKeychain: remember)
            }
            self.signInModel = model
            let hosting = NSHostingController(rootView: SignInView(model: model))
            let window = NSWindow(contentViewController: hosting)
            window.title = MooncubConstants.appName
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            self.signInWindow = window
        }
        signInModel?.reset()
        signInModel?.errorMessage = initialError
        signInWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updateMenuState()
    }

    private func handleCompletedSignIn(config: BridgeConfig, rememberInKeychain: Bool) {
        if rememberInKeychain {
            try? sessionStore.save(config)
        }
        signInWindow?.orderOut(nil)
        startWatching(config: config)
    }

    private func startWatching(config: BridgeConfig) {
        activeConfig = config
        currentCameraIndex = 0
        syncSettingsAccountState()
        videoWindowController.present()
        supervisor.configure(config: config, cameraIndex: 0)
        updateMenuState()
    }

    private func selectCamera(at index: Int) {
        guard let config = activeConfig, index >= 0, index < config.cameras.count else { return }
        currentCameraIndex = index
        syncSettingsAccountState()
        supervisor.selectCamera(at: index)
        updateMenuState()
    }

    // MARK: - Sign Out Confirmation Alert (Apple HIG)

    @objc private func requestSignOut(_ sender: Any?) {
        guard activeConfig != nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Sign out of Mooncub?"
        alert.informativeText = "Your saved Philips Avent Baby Monitor+ session will be removed from Keychain."
        let signOutButton = alert.addButton(withTitle: "Sign Out")
        signOutButton.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        performSignOut()
    }

    private func performSignOut() {
        videoWindowController.saveWatchStateNow()
        supervisor.stopStream(reconnecting: false)
        do {
            try sessionStore.delete()
        } catch {
            videoWindowController.canvasView.clearFrame(
                placeholder: "Could not remove saved session from Keychain.\nRight-click to retry Sign Out.",
                warning: ""
            )
            return
        }
        activeConfig = nil
        currentCameraIndex = 0
        syncSettingsAccountState()
        showSignInWindow(initialError: nil)
    }

    // MARK: - Menu Bar (Apple HIG: Mooncub, Camera, View, Window, Help)

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // 1. Mooncub (App) Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: MooncubConstants.appName)
        appMenu.addItem(withTitle: "About \(MooncubConstants.appName)", action: #selector(showAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",")
        appMenu.addItem(settingsItem)

        signOutMenuItem = NSMenuItem(title: "Sign Out…", action: #selector(requestSignOut(_:)), keyEquivalent: "")
        appMenu.addItem(signOutMenuItem)
        appMenu.addItem(.separator())

        let servicesMenu = NSMenu(title: "Services")
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(servicesItem)
        appMenu.addItem(.separator())

        appMenu.addItem(withTitle: "Hide \(MooncubConstants.appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(MooncubConstants.appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // 2. Edit Menu (so Copy/Paste/Select All work in Sign-In email/password/code fields!)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // 3. Camera Menu
        let cameraMenuItem = NSMenuItem()
        cameraMenu = NSMenu(title: "Camera")
        cameraMenu.delegate = self
        cameraMenuItem.submenu = cameraMenu
        mainMenu.addItem(cameraMenuItem)

        // 4. View Menu
        let viewMenuItem = NSMenuItem()
        viewMenu = NSMenu(title: "View")
        viewMenu.delegate = self
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // 5. Window Menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: "Center", action: #selector(centerActiveWindow(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windowMenu
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        // 6. Help Menu
        let helpMenuItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(withTitle: "Mooncub Safety & Delay Guide", action: #selector(openSafetyGuide(_:)), keyEquivalent: "?")
        NSApp.helpMenu = helpMenu
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)

        NSApp.mainMenu = mainMenu
        rebuildCameraMenu()
        rebuildViewMenu()
        updateMenuState()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === cameraMenu {
            rebuildCameraMenu()
        } else if menu === viewMenu {
            rebuildViewMenu()
        }
    }

    private func updateMenuState() {
        signOutMenuItem?.isEnabled = (activeConfig != nil)
        rebuildCameraMenu()
        rebuildViewMenu()
    }

    private func rebuildCameraMenu() {
        cameraMenu.removeAllItems()
        let isWatching = activeConfig != nil

        if let cameras = activeConfig?.cameras, cameras.count > 1 {
            for (index, camera) in cameras.enumerated() {
                let item = NSMenuItem(title: camera.cameraName, action: #selector(handleSelectCamera(_:)), keyEquivalent: "")
                item.tag = index
                item.state = (index == currentCameraIndex) ? .on : .off
                cameraMenu.addItem(item)
            }
            cameraMenu.addItem(.separator())
        }

        let audioItem = NSMenuItem(title: "Camera Audio", action: #selector(toggleCameraAudio(_:)), keyEquivalent: "m")
        audioItem.keyEquivalentModifierMask = [.command, .option]
        audioItem.state = preferences.cameraAudio ? .on : .off
        cameraMenu.addItem(audioItem)

        let reconnectItem = NSMenuItem(title: "Reconnect", action: #selector(reconnectCamera(_:)), keyEquivalent: "r")
        reconnectItem.isEnabled = isWatching
        cameraMenu.addItem(reconnectItem)
    }

    private func rebuildViewMenu() {
        viewMenu.removeAllItems()
        let isWatching = activeConfig != nil

        let zoomIn = NSMenuItem(title: "Zoom In", action: #selector(zoomInAction(_:)), keyEquivalent: "+")
        zoomIn.isEnabled = isWatching
        viewMenu.addItem(zoomIn)

        let zoomOut = NSMenuItem(title: "Zoom Out", action: #selector(zoomOutAction(_:)), keyEquivalent: "-")
        zoomOut.isEnabled = isWatching
        viewMenu.addItem(zoomOut)

        let actualSize = NSMenuItem(title: "Actual Size", action: #selector(resetZoomAction(_:)), keyEquivalent: "0")
        actualSize.isEnabled = isWatching
        viewMenu.addItem(actualSize)

        let zoomLevelItem = NSMenuItem(title: "Set Zoom Level", action: nil, keyEquivalent: "")
        zoomLevelItem.submenu = buildZoomLevelSubmenu(enabled: isWatching)
        viewMenu.addItem(zoomLevelItem)

        let fullVideo = NSMenuItem(title: "Show Full Video", action: #selector(showFullVideoAction(_:)), keyEquivalent: "0")
        fullVideo.keyEquivalentModifierMask = [.command, .shift]
        fullVideo.isEnabled = isWatching
        viewMenu.addItem(fullVideo)

        viewMenu.addItem(.separator())

        let hudItem = NSMenuItem(title: "HUD", action: nil, keyEquivalent: "")
        hudItem.submenu = buildHUDSubmenu()
        viewMenu.addItem(hudItem)

        viewMenu.addItem(.separator())

        let floatItem = NSMenuItem(title: "Float on Top", action: #selector(toggleFloatOnTop(_:)), keyEquivalent: "")
        floatItem.state = preferences.floatOnTop ? .on : .off
        viewMenu.addItem(floatItem)

        let fullScreen = NSMenuItem(title: "Enter Full Screen", action: #selector(toggleFullScreenAction(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        fullScreen.isEnabled = isWatching
        viewMenu.addItem(fullScreen)
    }

    private func buildZoomLevelSubmenu(enabled: Bool) -> NSMenu {
        let submenu = NSMenu(title: "Set Zoom Level")
        let currentZoom = videoWindowController.canvasView.viewport.zoom
        for preset in MooncubConstants.zoomPresets {
            let pct = Int(preset * 100)
            let item = NSMenuItem(title: "\(pct)%", action: #selector(selectZoomPreset(_:)), keyEquivalent: "")
            item.representedObject = preset
            item.state = abs(currentZoom - preset) < 0.05 ? .on : .off
            item.isEnabled = enabled
            submenu.addItem(item)
        }
        return submenu
    }

    private func buildHUDSubmenu() -> NSMenu {
        let submenu = NSMenu(title: "HUD")

        for element in HUDElement.allCases {
            let item = NSMenuItem(title: element.title, action: #selector(toggleHUDElement(_:)), keyEquivalent: "")
            item.representedObject = element
            item.state = preferences.isHUDVisible(element) ? .on : .off
            submenu.addItem(item)
        }

        submenu.addItem(.separator())

        let positionsItem = NSMenuItem(title: "Position", action: nil, keyEquivalent: "")
        let positionsMenu = NSMenu(title: "Position")
        for element in HUDElement.allCases {
            let elementItem = NSMenuItem(title: element.title, action: nil, keyEquivalent: "")
            let cornerMenu = NSMenu(title: element.title)
            let activeCorner = preferences.corner(for: element)
            for corner in HUDCorner.allCases {
                let cornerItem = NSMenuItem(title: corner.menuTitle, action: #selector(selectHUDElementCorner(_:)), keyEquivalent: "")
                cornerItem.representedObject = HUDElementCornerSelection(element: element, corner: corner)
                cornerItem.state = (activeCorner == corner) ? .on : .off
                cornerMenu.addItem(cornerItem)
            }
            elementItem.submenu = cornerMenu
            positionsMenu.addItem(elementItem)
        }
        positionsMenu.addItem(.separator())
        let resetPositionsItem = NSMenuItem(title: "Reset Positions", action: #selector(resetHUDPositions(_:)), keyEquivalent: "")
        resetPositionsItem.isEnabled = preferences.hasCustomHUDCorners
        positionsMenu.addItem(resetPositionsItem)
        positionsItem.submenu = positionsMenu
        submenu.addItem(positionsItem)

        let unitsItem = NSMenuItem(title: "Temperature Units", action: nil, keyEquivalent: "")
        let unitsMenu = NSMenu(title: "Temperature Units")
        for unit in TemperatureUnit.allCases {
            let item = NSMenuItem(title: unit.rawValue, action: #selector(selectTemperatureUnit(_:)), keyEquivalent: "")
            item.representedObject = unit
            item.state = (preferences.temperatureUnit == unit) ? .on : .off
            unitsMenu.addItem(item)
        }
        unitsItem.submenu = unitsMenu
        submenu.addItem(unitsItem)

        return submenu
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        let zoomPct = Int(round(videoWindowController.canvasView.viewport.zoom * 100))

        let zoomHeader = NSMenuItem(title: "Zoom: \(zoomPct)%", action: nil, keyEquivalent: "")
        zoomHeader.isEnabled = false
        menu.addItem(zoomHeader)

        menu.addItem(withTitle: "Zoom In", action: #selector(zoomInAction(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Zoom Out", action: #selector(zoomOutAction(_:)), keyEquivalent: "")
        let resetItem = NSMenuItem(title: "Actual Size (100%)", action: #selector(resetZoomAction(_:)), keyEquivalent: "")
        resetItem.isEnabled = videoWindowController.canvasView.viewport.zoom > 1.0
        menu.addItem(resetItem)

        let zoomLevel = NSMenuItem(title: "Set Zoom Level", action: nil, keyEquivalent: "")
        zoomLevel.submenu = buildZoomLevelSubmenu(enabled: true)
        menu.addItem(zoomLevel)

        menu.addItem(withTitle: "Show Full Video", action: #selector(showFullVideoAction(_:)), keyEquivalent: "")
        menu.addItem(.separator())

        let audioItem = NSMenuItem(title: "Camera Audio", action: #selector(toggleCameraAudio(_:)), keyEquivalent: "")
        audioItem.state = preferences.cameraAudio ? .on : .off
        menu.addItem(audioItem)

        let hudItem = NSMenuItem(title: "HUD", action: nil, keyEquivalent: "")
        hudItem.submenu = buildHUDSubmenu()
        menu.addItem(hudItem)

        if let cameras = activeConfig?.cameras, cameras.count > 1 {
            menu.addItem(.separator())
            let camItem = NSMenuItem(title: "Camera", action: nil, keyEquivalent: "")
            let camSub = NSMenu(title: "Camera")
            for (index, camera) in cameras.enumerated() {
                let item = NSMenuItem(title: camera.cameraName, action: #selector(handleSelectCamera(_:)), keyEquivalent: "")
                item.tag = index
                item.state = (index == currentCameraIndex) ? .on : .off
                camSub.addItem(item)
            }
            camItem.submenu = camSub
            menu.addItem(camItem)
        }

        menu.addItem(.separator())
        menu.addItem(withTitle: "Reconnect", action: #selector(reconnectCamera(_:)), keyEquivalent: "")

        let floatItem = NSMenuItem(title: "Float on Top", action: #selector(toggleFloatOnTop(_:)), keyEquivalent: "")
        floatItem.state = preferences.floatOnTop ? .on : .off
        menu.addItem(floatItem)

        menu.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Sign Out…", action: #selector(requestSignOut(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Quit \(MooncubConstants.appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")

        return menu
    }

    // MARK: - Actions

    @objc private func showAboutPanel(_ sender: Any?) {
        let credits = NSAttributedString(
            string: "Native macOS viewer for Philips Avent Baby Monitor+ cameras.\n\nMIT License © 2026 Maido Käära\nUses AventProxy & avent-webrtc-bridge (MIT).",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    @objc private func openSettings(_ sender: Any?) {
        syncSettingsAccountState()
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(
                preferences: preferences,
                accountState: settingsAccountState,
                onFloatOnTopChanged: { [weak self] enabled in
                    self?.videoWindowController.applyFloatOnTop(enabled)
                    self?.updateMenuState()
                },
                onAudioChanged: { [weak self] enabled in
                    self?.supervisor.setAudioEnabled(enabled)
                    self?.updateMenuState()
                },
                onHUDChanged: { [weak self] in
                    guard let self else { return }
                    self.videoWindowController.syncHUDPreferences(
                        temperatureCelsius: self.supervisor.temperatureCelsius,
                        route: self.supervisor.route
                    )
                    self.updateMenuState()
                },
                onTemperatureToggleChanged: { [weak self] _ in
                    guard let self else { return }
                    self.supervisor.refreshTemperaturePreference()
                    self.videoWindowController.syncHUDPreferences(
                        temperatureCelsius: self.supervisor.temperatureCelsius,
                        route: self.supervisor.route
                    )
                    self.updateMenuState()
                },
                onSelectCamera: { [weak self] index in
                    self?.selectCamera(at: index)
                },
                onSignOutRequested: { [weak self] in
                    self?.requestSignOut(nil)
                }
            )
        }
        settingsWindowController?.present()
    }

    private func syncSettingsAccountState() {
        settingsAccountState.activeConfig = activeConfig
        settingsAccountState.currentCameraIndex = currentCameraIndex
    }

    @objc private func openSafetyGuide(_ sender: Any?) {
        if let existing = safetyGuideWindow {
            existing.makeKeyAndOrderFront(nil)
        } else {
            let hosting = NSHostingController(rootView: SafetyGuideView())
            let window = NSWindow(contentViewController: hosting)
            window.title = "Mooncub Safety & Delay Guide"
            window.styleMask = [.titled, .closable, .resizable]
            window.isReleasedWhenClosed = false
            window.center()
            safetyGuideWindow = window
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func centerActiveWindow(_ sender: Any?) {
        NSApp.keyWindow?.center()
    }

    @objc private func handleSelectCamera(_ sender: NSMenuItem) {
        selectCamera(at: sender.tag)
    }

    @objc private func toggleCameraAudio(_ sender: Any?) {
        preferences.cameraAudio.toggle()
        supervisor.setAudioEnabled(preferences.cameraAudio)
        updateMenuState()
    }

    @objc private func reconnectCamera(_ sender: Any?) {
        guard activeConfig != nil else { return }
        supervisor.connectCamera()
    }

    @objc private func zoomInAction(_ sender: Any?) {
        videoWindowController.canvasView.zoomBy(1.25)
    }

    @objc private func zoomOutAction(_ sender: Any?) {
        videoWindowController.canvasView.zoomBy(1.0 / 1.25)
    }

    @objc private func resetZoomAction(_ sender: Any?) {
        videoWindowController.canvasView.resetView()
    }

    @objc private func selectZoomPreset(_ sender: NSMenuItem) {
        guard let preset = sender.representedObject as? Double else { return }
        videoWindowController.canvasView.setZoom(preset)
    }

    @objc private func showFullVideoAction(_ sender: Any?) {
        videoWindowController.showFullVideo()
    }

    @objc private func toggleFloatOnTop(_ sender: Any?) {
        preferences.floatOnTop.toggle()
        videoWindowController.applyFloatOnTop(preferences.floatOnTop)
        updateMenuState()
    }

    @objc private func toggleFullScreenAction(_ sender: Any?) {
        videoWindowController.toggleFullScreenMode()
    }

    @objc private func toggleHUDElement(_ sender: NSMenuItem) {
        guard let element = sender.representedObject as? HUDElement else { return }
        let newValue = !preferences.isHUDVisible(element)
        preferences.setHUDVisible(element, newValue)
        if element == .temperature {
            supervisor.refreshTemperaturePreference()
        }
        videoWindowController.syncHUDPreferences(
            temperatureCelsius: supervisor.temperatureCelsius,
            route: supervisor.route
        )
        updateMenuState()
    }

    @objc private func selectHUDElementCorner(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? HUDElementCornerSelection else { return }
        preferences.setCorner(selection.corner, for: selection.element)
        videoWindowController.syncHUDPreferences(
            temperatureCelsius: supervisor.temperatureCelsius,
            route: supervisor.route
        )
        updateMenuState()
    }

    @objc private func resetHUDPositions(_ sender: Any?) {
        preferences.resetHUDCorners()
        videoWindowController.syncHUDPreferences(
            temperatureCelsius: supervisor.temperatureCelsius,
            route: supervisor.route
        )
        updateMenuState()
    }

    @objc private func selectTemperatureUnit(_ sender: NSMenuItem) {
        guard let unit = sender.representedObject as? TemperatureUnit else { return }
        preferences.temperatureUnit = unit
        videoWindowController.syncHUDPreferences(
            temperatureCelsius: supervisor.temperatureCelsius,
            route: supervisor.route
        )
        updateMenuState()
    }
}

private final class HUDElementCornerSelection: NSObject {
    let element: HUDElement
    let corner: HUDCorner

    init(element: HUDElement, corner: HUDCorner) {
        self.element = element
        self.corner = corner
    }
}
