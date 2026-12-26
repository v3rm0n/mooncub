import AppKit
import MooncubCore

/// Borderless NSWindow subclass that can become key and main for keyboard shortcuts and menus.
final class FloatingVideoWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Owns the frameless floating video window, persistence, full-screen transitions, and watchdog heartbeats.
@MainActor
public final class VideoWindowController: NSWindowController, NSWindowDelegate {
    public let canvasView: VideoCanvasView
    public let preferences: PreferencesStore
    public let watchdog: WatchdogController

    private var saveTimer: Timer?
    private var isInFullScreen = false

    public var onContextMenuRequested: (() -> NSMenu?)? {
        get { canvasView.onContextMenuRequested }
        set { canvasView.onContextMenuRequested = newValue }
    }

    public var onWindowClosed: (() -> Void)?

    public init(preferences: PreferencesStore, watchdog: WatchdogController = WatchdogController()) {
        self.preferences = preferences
        self.watchdog = watchdog
        self.canvasView = VideoCanvasView(frame: NSRect(origin: .zero, size: MooncubConstants.defaultWatchSize))

        let window = FloatingVideoWindow(
            contentRect: NSRect(origin: .zero, size: MooncubConstants.defaultWatchSize),
            styleMask: [.borderless, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = MooncubConstants.appName
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovable = false
        window.minSize = MooncubConstants.minWatchSize
        window.contentView = canvasView
        window.isReleasedWhenClosed = false

        super.init(window: window)
        window.delegate = self

        applyFloatOnTop(preferences.floatOnTop)
        syncHUDPreferences()

        canvasView.onViewChanged = { [weak self] in
            self?.scheduleSaveWatchState()
        }
        canvasView.onCloseRequested = { [weak self] in
            self?.window?.performClose(nil)
        }
        canvasView.onMinimizeRequested = { [weak self] in
            self?.window?.miniaturize(nil)
        }
        watchdog.onOfflineChanged = { [weak self] offline in
            self?.canvasView.watchdogOffline = offline
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func present() {
        restoreWatchState()
        applyFloatOnTop(preferences.floatOnTop)
        syncHUDPreferences()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(canvasView)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func dismiss() {
        saveWatchStateNow()
        watchdog.disarm()
        window?.orderOut(nil)
    }

    public func applyFloatOnTop(_ enabled: Bool) {
        guard let window else { return }
        if isInFullScreen { return }
        window.level = enabled ? .floating : .normal
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    public func syncHUDPreferences(temperatureCelsius: Double? = nil, route: String? = nil) {
        canvasView.showFrameTime = preferences.showFrameTime
        canvasView.showDelay = preferences.showDelay
        canvasView.showRoute = preferences.showRoute
        canvasView.routeCorner = preferences.routeCorner
        canvasView.temperatureCorner = preferences.temperatureCorner
        canvasView.frameTimeCorner = preferences.frameTimeCorner
        canvasView.delayCorner = preferences.delayCorner
        if let route {
            canvasView.route = route
        }
        if preferences.showTemperature {
            canvasView.temperatureText = preferences.temperatureUnit.format(celsius: temperatureCelsius)
        } else {
            canvasView.temperatureText = ""
        }
        canvasView.refreshHUD()
    }

    public func pulseWatchdog() {
        guard let window else { return }
        let viewRectInWindow = canvasView.convert(canvasView.bounds, to: nil)
        let screenRect = window.convertToScreen(viewRectInWindow)
        watchdog.pulse(
            screenRect: screenRect,
            isVisible: window.isVisible,
            isMinimized: window.isMiniaturized
        )
    }

    public func showFullVideo() {
        guard let window, !isInFullScreen else { return }
        let targetSize = VideoViewport.showFullVideoSize(
            currentSize: window.frame.size,
            frameSize: canvasView.frameSize
        )
        var newFrame = window.frame
        let dy = targetSize.height - newFrame.height
        newFrame.origin.y -= dy
        newFrame.size = targetSize
        window.setFrame(newFrame, display: true)
        canvasView.resetView()
        scheduleSaveWatchState()
    }

    public func toggleFullScreenMode() {
        guard let window else { return }
        if !isInFullScreen {
            window.collectionBehavior = [.fullScreenPrimary]
            window.level = .normal
        }
        window.toggleFullScreen(nil)
    }

    public func saveWatchStateNow() {
        saveTimer?.invalidate()
        saveTimer = nil
        guard let window, !isInFullScreen else { return }
        preferences.saveWatchState(
            rect: window.frame,
            zoom: canvasView.viewport.zoom,
            centerX: canvasView.viewport.centerX,
            centerY: canvasView.viewport.centerY
        )
    }

    private func scheduleSaveWatchState() {
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.saveWatchStateNow()
            }
        }
    }

    private func restoreWatchState() {
        guard let window else { return }
        canvasView.setView(
            zoom: preferences.watchZoom,
            centerX: preferences.watchCenterX,
            centerY: preferences.watchCenterY
        )

        if var saved = preferences.watchRect {
            saved.size.width = max(MooncubConstants.minWatchSize.width, saved.size.width)
            saved.size.height = max(MooncubConstants.minWatchSize.height, saved.size.height)
            let visibleFrames = NSScreen.screens.map(\.visibleFrame)
            let onScreen = visibleFrames.isEmpty || visibleFrames.contains { $0.intersects(saved) }
            if onScreen {
                window.setFrame(saved, display: true)
                return
            }
        }

        window.setContentSize(MooncubConstants.defaultWatchSize)
        window.center()
    }

    // MARK: - NSWindowDelegate

    public func windowDidMove(_ notification: Notification) {
        scheduleSaveWatchState()
    }

    public func windowDidResize(_ notification: Notification) {
        scheduleSaveWatchState()
    }

    public func windowWillMiniaturize(_ notification: Notification) {
        watchdog.disarm()
    }

    public func windowDidEnterFullScreen(_ notification: Notification) {
        isInFullScreen = true
        canvasView.layer?.cornerRadius = 0
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        isInFullScreen = false
        canvasView.layer?.cornerRadius = 10
        applyFloatOnTop(preferences.floatOnTop)
    }

    public func windowWillClose(_ notification: Notification) {
        saveWatchStateNow()
        watchdog.close()
        onWindowClosed?()
    }
}
