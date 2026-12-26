import AppKit
import CoreVideo
import MooncubCore
import VideoToolbox

/// Vibrant dark HUD pill with SF Pro Bold `.monospacedDigit()`, Reduce Transparency fallback,
/// and semantic alert icon for Differentiate Without Color.
@MainActor
final class HUDBadgeView: NSView {
    private let effectView = NSVisualEffectView()
    private let solidLayer = CALayer()
    private let stackView = NSStackView()
    private let iconView = NSImageView()
    private let textLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        effectView.material = .hudWindow
        effectView.blendingMode = .withinWindow
        effectView.state = .active
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.autoresizingMask = [.width, .height]
        addSubview(effectView)

        solidLayer.cornerRadius = 7
        solidLayer.cornerCurve = .continuous
        layer?.addSublayer(solidLayer)

        iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Alert")
        iconView.contentTintColor = .white
        iconView.imageScaling = .scaleProportionallyDown
        iconView.isHidden = true

        textLabel.textColor = .white
        textLabel.alignment = .center
        textLabel.maximumNumberOfLines = 4
        textLabel.lineBreakMode = .byWordWrapping
        textLabel.drawsBackground = false
        textLabel.isBezeled = false

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 5
        stackView.addArrangedSubview(iconView)
        stackView.addArrangedSubview(textLabel)
        addSubview(stackView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(text: String, fontSize: CGFloat, isAlert: Bool, reduceTransparency: Bool, verticalPadding: CGFloat) -> CGSize {
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
        textLabel.font = font
        textLabel.stringValue = text

        iconView.isHidden = !isAlert
        if isAlert {
            let symbolConfig = NSImage.SymbolConfiguration(pointSize: max(11, fontSize * 0.88), weight: .bold)
            iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Alert")?
                .withSymbolConfiguration(symbolConfig)
        }

        if isAlert {
            effectView.isHidden = true
            solidLayer.isHidden = false
            solidLayer.backgroundColor = NSColor(srgbRed: 0.58, green: 0.11, blue: 0.19, alpha: 0.96).cgColor
        } else if reduceTransparency {
            effectView.isHidden = true
            solidLayer.isHidden = false
            solidLayer.backgroundColor = NSColor(white: 0, alpha: 0.78).cgColor
        } else {
            effectView.isHidden = false
            solidLayer.isHidden = true
        }

        textLabel.sizeToFit()
        let iconSize: CGFloat = isAlert ? ceil(fontSize * 1.05) : 0
        iconView.setFrameSize(NSSize(width: iconSize, height: iconSize))

        let contentWidth = textLabel.frame.width + (isAlert ? (iconSize + stackView.spacing) : 0)
        let contentHeight = max(textLabel.frame.height, iconSize)
        let horizontalPadding: CGFloat = 10
        let totalSize = CGSize(
            width: ceil(contentWidth + horizontalPadding * 2),
            height: ceil(contentHeight + verticalPadding * 2)
        )

        self.frame.size = totalSize
        effectView.frame = bounds
        solidLayer.frame = bounds
        stackView.frame = NSRect(
            x: horizontalPadding,
            y: verticalPadding,
            width: contentWidth,
            height: contentHeight
        )
        return totalSize
    }
}

/// Subtle QuickTime-style hover traffic-light buttons (Close / Minimize),
/// inset clear of the 8 pt edge/corner resize perimeter.
@MainActor
final class HoverTrafficLightsView: NSView {
    private let effectView = NSVisualEffectView()
    private let closeButton = NSButton()
    private let minimizeButton = NSButton()
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    var onClose: (() -> Void)?
    var onMinimize: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        effectView.material = .hudWindow
        effectView.blendingMode = .withinWindow
        effectView.state = .active
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.autoresizingMask = [.width, .height]
        addSubview(effectView)

        configureDotButton(
            closeButton,
            color: NSColor(srgbRed: 1.0, green: 0.37, blue: 0.34, alpha: 1.0),
            symbol: "xmark",
            tooltip: "Close",
            action: #selector(handleClose)
        )
        configureDotButton(
            minimizeButton,
            color: NSColor(srgbRed: 0.99, green: 0.74, blue: 0.18, alpha: 1.0),
            symbol: "minus",
            tooltip: "Minimize",
            action: #selector(handleMinimize)
        )

        closeButton.frame = NSRect(x: 7, y: 5, width: 12, height: 12)
        minimizeButton.frame = NSRect(x: 25, y: 5, width: 12, height: 12)
        addSubview(closeButton)
        addSubview(minimizeButton)
        updateSymbols()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureDotButton(
        _ button: NSButton,
        color: NSColor,
        symbol: String,
        tooltip: String,
        action: Selector
    ) {
        button.isBordered = false
        button.title = ""
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.wantsLayer = true
        button.layer?.backgroundColor = color.cgColor
        button.layer?.cornerRadius = 6
        button.contentTintColor = NSColor(white: 0, alpha: 0.65)
        button.imagePosition = .imageOnly
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateSymbols()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateSymbols()
    }

    private func updateSymbols() {
        let cfg = NSImage.SymbolConfiguration(pointSize: 7.5, weight: .bold)
        closeButton.image = isHovered
            ? NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")?.withSymbolConfiguration(cfg)
            : nil
        minimizeButton.image = isHovered
            ? NSImage(systemSymbolName: "minus", accessibilityDescription: "Minimize")?.withSymbolConfiguration(cfg)
            : nil
    }

    @objc private func handleClose() {
        onClose?()
    }

    @objc private func handleMinimize() {
        onMinimize?()
    }
}

/// Native AppKit video canvas rendering zero-copy IOSurface frames via CALayer,
/// handling aspect-fill pan/zoom, trackpad gestures, 8 pt edge/corner resize,
/// vibrant HUD pills, hover traffic lights, and full-window crimson freeze/unavailable warnings.
@MainActor
public final class VideoCanvasView: NSView {
    private enum DragMode {
        case resize(edges: ResizeEdge, startScreenPoint: CGPoint, startWindowFrame: CGRect)
        case pan(lastViewPoint: CGPoint)
    }

    // MARK: - Public Callbacks
    public var onViewChanged: (() -> Void)?
    public var onContextMenuRequested: (() -> NSMenu?)?
    public var onCloseRequested: (() -> Void)?
    public var onMinimizeRequested: (() -> Void)?

    // MARK: - Public State
    public private(set) var viewport = VideoViewport()
    public private(set) var frameSize = CGSize(width: 1920, height: 1080)
    public private(set) var hasFrame = false
    public private(set) var frameTime = ""
    public private(set) var frameReceivedMonotonic: Double?
    public private(set) var warningTitle = ""
    public private(set) var placeholderText = ""
    public var route = ""
    public var temperatureText = ""
    public var routeCorner: HUDCorner = .topLeft
    public var temperatureCorner: HUDCorner = .topRight
    public var frameTimeCorner: HUDCorner = .bottomLeft
    public var delayCorner: HUDCorner = .bottomRight
    public var showFrameTime = true
    public var showDelay = true
    public var showRoute = true
    public var watchdogOffline = false {
        didSet {
            if oldValue != watchdogOffline {
                refreshHUD()
            }
        }
    }

    // MARK: - Private Layers & Views
    private let videoLayer = CALayer()
    private let placeholderLabel = NSTextField(wrappingLabelWithString: "")
    private let warningOverlay = NSView()
    private let warningStack = NSStackView()
    private let warningIcon = NSImageView()
    private let warningHeadingLabel = NSTextField(labelWithString: "")
    private let warningBodyLabel = NSTextField(wrappingLabelWithString: "")
    private let hoverTrafficLights = HoverTrafficLightsView(frame: NSRect(x: 0, y: 0, width: 44, height: 22))
    private var badgeViews: [HUDBadgeView] = []
    private var delayReadout = DelayReadout()
    private var dragMode: DragMode?
    private var pointerInside = false
    private var trackingArea: NSTrackingArea?
    private var reduceTransparencyObserver: NSObjectProtocol?
    private var lastAnnouncedWarning = ""

    public override var acceptsFirstResponder: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayersAndSubviews()
        reduceTransparencyObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshHUD()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayersAndSubviews() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        videoLayer.contentsGravity = .resize
        videoLayer.magnificationFilter = .trilinear
        videoLayer.minificationFilter = .trilinear
        videoLayer.isHidden = true
        layer?.addSublayer(videoLayer)

        placeholderLabel.textColor = NSColor(white: 0.82, alpha: 1)
        placeholderLabel.alignment = .center
        placeholderLabel.font = .systemFont(ofSize: 13, weight: .medium)
        placeholderLabel.isHidden = true
        addSubview(placeholderLabel)

        warningOverlay.wantsLayer = true
        warningOverlay.layer?.backgroundColor = NSColor(srgbRed: 0.58, green: 0.11, blue: 0.19, alpha: 1).cgColor
        warningOverlay.isHidden = true
        addSubview(warningOverlay)

        warningIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning")
        warningIcon.contentTintColor = .white

        warningHeadingLabel.textColor = .white
        warningHeadingLabel.alignment = .center
        warningHeadingLabel.maximumNumberOfLines = 2

        warningBodyLabel.textColor = NSColor(white: 1.0, alpha: 0.94)
        warningBodyLabel.alignment = .center

        warningStack.orientation = .vertical
        warningStack.alignment = .centerX
        warningStack.spacing = 6
        warningStack.addArrangedSubview(warningIcon)
        warningStack.addArrangedSubview(warningHeadingLabel)
        warningStack.addArrangedSubview(warningBodyLabel)
        warningOverlay.addSubview(warningStack)

        hoverTrafficLights.alphaValue = 0
        hoverTrafficLights.isHidden = true
        hoverTrafficLights.onClose = { [weak self] in self?.onCloseRequested?() }
        hoverTrafficLights.onMinimize = { [weak self] in self?.onMinimizeRequested?() }
        addSubview(hoverTrafficLights)
    }

    // MARK: - Frame & State Updates

    public func setFrame(_ pixelBuffer: CVPixelBuffer, receivedMonotonic: Double?, frameTime: String) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        if width > 0 && height > 0 {
            frameSize = CGSize(width: width, height: height)
        }
        hasFrame = true
        self.frameTime = frameTime
        self.frameReceivedMonotonic = receivedMonotonic
        if let receivedMonotonic {
            _ = delayReadout.update(
                now: ProcessInfo.processInfo.systemUptime,
                received: receivedMonotonic,
                newFrame: true
            )
        }
        warningTitle = ""
        placeholderText = ""
        lastAnnouncedWarning = ""
        setAccessibilityLabel("Live camera video")

        viewport.clampPan(frameSize: frameSize, viewSize: bounds.size)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() {
            videoLayer.contents = surface
        } else {
            var cgImage: CGImage?
            VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
            videoLayer.contents = cgImage
        }
        videoLayer.isHidden = false
        updateVideoCropLayer()
        CATransaction.commit()

        warningOverlay.isHidden = true
        placeholderLabel.isHidden = true
        refreshHUD()
        updateHoverChromeVisibility(animated: false)
    }

    public func clearFrame(placeholder: String = "", warning: String = "") {
        hasFrame = false
        frameTime = ""
        frameReceivedMonotonic = nil
        delayReadout = DelayReadout()
        placeholderText = placeholder
        warningTitle = warning

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contents = nil
        videoLayer.isHidden = true
        CATransaction.commit()

        for badge in badgeViews {
            badge.isHidden = true
        }

        if !warning.isEmpty {
            placeholderLabel.isHidden = true
            warningOverlay.isHidden = false
            warningHeadingLabel.stringValue = warning
            warningBodyLabel.stringValue = placeholder
            let announcement = "\(warning). \(placeholder.replacingOccurrences(of: "\n", with: " "))"
            setAccessibilityLabel(announcement)
            if lastAnnouncedWarning != announcement {
                lastAnnouncedWarning = announcement
                NSAccessibility.post(
                    element: NSApp as Any,
                    notification: .announcementRequested,
                    userInfo: [
                        .announcement: announcement,
                        .priority: NSAccessibilityPriorityLevel.high.rawValue,
                    ]
                )
            }
            layoutWarningOverlay()
        } else {
            warningOverlay.isHidden = true
            lastAnnouncedWarning = ""
            placeholderLabel.isHidden = placeholder.isEmpty
            placeholderLabel.stringValue = placeholder
            setAccessibilityLabel(placeholder.isEmpty ? "Camera view" : placeholder)
            layoutPlaceholder()
        }
        updateHoverChromeVisibility(animated: false)
    }

    public func setView(zoom: Double, centerX: Double, centerY: Double) {
        viewport.setView(
            zoom: zoom,
            centerX: centerX,
            centerY: centerY,
            frameSize: hasFrame ? frameSize : nil,
            viewSize: bounds.size
        )
        updateVideoCropLayer()
    }

    public func setZoom(_ newZoom: Double, anchor: CGPoint? = nil) {
        viewport.setZoom(
            newZoom,
            anchor: anchor,
            frameSize: frameSize,
            viewSize: bounds.size,
            hasFrame: hasFrame
        )
        updateVideoCropLayer()
        onViewChanged?()
    }

    public func zoomBy(_ factor: Double, anchor: CGPoint? = nil) {
        viewport.zoomBy(
            factor,
            anchor: anchor,
            frameSize: frameSize,
            viewSize: bounds.size,
            hasFrame: hasFrame
        )
        updateVideoCropLayer()
        onViewChanged?()
    }

    public func panByPixels(dx: Double, dy: Double) {
        if viewport.panByPixels(
            dx: dx,
            dy: dy,
            frameSize: frameSize,
            viewSize: bounds.size,
            hasFrame: hasFrame
        ) {
            updateVideoCropLayer()
            onViewChanged?()
        }
    }

    public func resetView() {
        viewport.reset()
        updateVideoCropLayer()
        onViewChanged?()
    }

    public func canPan() -> Bool {
        viewport.canPan(frameSize: frameSize, viewSize: bounds.size)
    }

    public func currentDelayLabel(now: Double = ProcessInfo.processInfo.systemUptime) -> (text: String, alert: Bool) {
        guard let received = frameReceivedMonotonic else {
            delayReadout = DelayReadout()
            return ("Delay —", false)
        }
        let (value, alert) = delayReadout.update(now: now, received: received, newFrame: false)
        return (DelayReadout.format(delay: value), alert)
    }

    public func refreshHUD() {
        guard hasFrame && warningTitle.isEmpty else {
            for badge in badgeViews {
                badge.isHidden = true
            }
            return
        }

        let (delayText, delayAlert) = showDelay ? currentDelayLabel() : ("", false)
        let hoverVisible = HUDLayoutEngine.shouldShowHoverChrome(isHovered: pointerInside, bounds: bounds)
        let items = HUDLayoutEngine.badges(
            bounds: bounds,
            frameTime: frameTime,
            delayText: delayText,
            isDelayAlert: delayAlert,
            route: route,
            showFrameTime: showFrameTime,
            showDelay: showDelay,
            showRoute: showRoute,
            temperatureText: temperatureText,
            routeCorner: routeCorner,
            temperatureCorner: temperatureCorner,
            frameTimeCorner: frameTimeCorner,
            delayCorner: delayCorner,
            watchdogOffline: watchdogOffline,
            hoverChromeVisible: hoverVisible
        )

        while badgeViews.count < items.count {
            let badge = HUDBadgeView()
            addSubview(badge, positioned: .below, relativeTo: hoverTrafficLights)
            badgeViews.append(badge)
        }

        let fontSize = HUDLayoutEngine.badgeFontSize(for: bounds)
        let margin = HUDLayoutEngine.badgeMargin(for: bounds)
        let gap = HUDLayoutEngine.badgeGap(for: bounds)
        let vPadding = HUDLayoutEngine.badgeVerticalPadding(for: bounds)
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency

        var sizes: [CGSize] = []
        sizes.reserveCapacity(items.count)

        for (index, badge) in badgeViews.enumerated() {
            guard index < items.count else {
                badge.isHidden = true
                continue
            }
            let item = items[index]
            badge.isHidden = false
            let size = badge.configure(
                text: item.text,
                fontSize: fontSize,
                isAlert: item.isAlert,
                reduceTransparency: reduceTransparency,
                verticalPadding: vPadding
            )
            sizes.append(size)
        }

        // Stack badges assigned to the same corner vertically without overlapping.
        for corner in HUDCorner.allCases {
            let indices = items.indices.filter { items[$0].corner == corner }
            guard !indices.isEmpty else { continue }

            if corner.isTop {
                var currentTop = bounds.height - margin
                for idx in indices {
                    let item = items[idx]
                    let size = sizes[idx]
                    let y = max(margin, currentTop - size.height)
                    let overlapsHoverTrafficLights = hoverVisible
                        && corner == .topLeft
                        && (y + size.height) > (bounds.height - 38)
                    let leading = overlapsHoverTrafficLights
                        ? max(item.leadingInset, HUDLayoutEngine.hoverChromeTopLeftShift)
                        : item.leadingInset
                    let x = corner.isLeft
                        ? (margin + leading)
                        : (bounds.width - size.width - margin)
                    badgeViews[idx].frame.origin = CGPoint(x: max(margin, x), y: y)
                    currentTop = y - gap
                }
            } else {
                // Lay out bottom stacks from bottom upward in reverse so top-to-bottom reading order is preserved.
                var currentBottom = margin
                for idx in indices.reversed() {
                    let size = sizes[idx]
                    let y = currentBottom
                    let x = corner.isLeft
                        ? margin
                        : (bounds.width - size.width - margin)
                    badgeViews[idx].frame.origin = CGPoint(x: max(margin, x), y: max(margin, y))
                    currentBottom = y + size.height + gap
                }
            }
        }
    }

    // MARK: - Layout

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        if hasFrame {
            viewport.clampPan(frameSize: frameSize, viewSize: bounds.size)
            updateVideoCropLayer()
        }
        CATransaction.commit()

        warningOverlay.frame = bounds
        layoutWarningOverlay()
        layoutPlaceholder()
        layoutHoverTrafficLights()
        refreshHUD()
        updateHoverChromeVisibility(animated: false)
    }

    private func updateVideoCropLayer() {
        let calayerRect = viewport.calayerContentsRect(frameSize: frameSize, viewSize: bounds.size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.contentsRect = calayerRect
        CATransaction.commit()
    }

    private func layoutPlaceholder() {
        let inset: CGFloat = 16
        let width = max(40, bounds.width - inset * 2)
        placeholderLabel.preferredMaxLayoutWidth = width
        let fitting = placeholderLabel.sizeThatFits(NSSize(width: width, height: bounds.height - inset * 2))
        placeholderLabel.frame = NSRect(
            x: (bounds.width - width) / 2.0,
            y: (bounds.height - fitting.height) / 2.0,
            width: width,
            height: fitting.height
        )
    }

    private func layoutWarningOverlay() {
        guard !warningOverlay.isHidden else { return }
        let headingSize = max(12, min(bounds.width / 12.0, bounds.height / 6.0, 40.0))
        let bodySize = max(11, headingSize * 0.62)
        let iconSize = max(14, headingSize * 0.9)

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .bold)
        warningIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning")?
            .withSymbolConfiguration(symbolConfig)
        warningIcon.isHidden = bounds.height < 115

        warningHeadingLabel.font = .boldSystemFont(ofSize: headingSize)
        warningBodyLabel.font = .systemFont(ofSize: bodySize)
        let maxTextWidth = max(40, bounds.width - 16)
        warningBodyLabel.preferredMaxLayoutWidth = maxTextWidth
        warningStack.spacing = max(3, headingSize / 4.0)

        let stackSize = warningStack.fittingSize
        warningStack.frame = NSRect(
            x: (bounds.width - min(maxTextWidth, stackSize.width)) / 2.0,
            y: (bounds.height - stackSize.height) / 2.0,
            width: min(maxTextWidth, stackSize.width),
            height: stackSize.height
        )
    }

    private func layoutHoverTrafficLights() {
        // Inset 12 pt from top-left so it never overlaps the 8 pt resize perimeter.
        hoverTrafficLights.frame = NSRect(
            x: 12,
            y: bounds.height - 22 - 12,
            width: 44,
            height: 22
        )
    }

    private func updateHoverChromeVisibility(animated: Bool) {
        let shouldShow = warningTitle.isEmpty
            && HUDLayoutEngine.shouldShowHoverChrome(isHovered: pointerInside, bounds: bounds)
        if shouldShow {
            hoverTrafficLights.isHidden = false
        }
        let apply = { [weak self] in
            self?.hoverTrafficLights.alphaValue = shouldShow ? 1.0 : 0.0
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.15
                self.hoverTrafficLights.animator().alphaValue = shouldShow ? 1.0 : 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.hoverTrafficLights.alphaValue < 0.01 {
                        self.hoverTrafficLights.isHidden = true
                    }
                }
            })
        } else {
            apply()
            hoverTrafficLights.isHidden = !shouldShow
        }
        refreshHUD()
    }

    // MARK: - Pointer Tracking & Cursors

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func mouseEntered(with event: NSEvent) {
        pointerInside = true
        updateHoverChromeVisibility(animated: true)
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseExited(with event: NSEvent) {
        pointerInside = false
        updateHoverChromeVisibility(animated: true)
        NSCursor.arrow.set()
    }

    public override func mouseMoved(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    private func updateCursor(at point: CGPoint) {
        if case .pan = dragMode {
            NSCursor.closedHand.set()
            return
        }
        let edges = VideoViewport.edges(at: point, in: bounds)
        let left = edges.contains(.left)
        let right = edges.contains(.right)
        let top = edges.contains(.top)
        let bottom = edges.contains(.bottom)

        if (left && top) || (right && bottom) {
            if #available(macOS 15.0, *) {
                NSCursor.frameResize(position: .topLeft, directions: .all).set()
            } else {
                NSCursor.crosshair.set()
            }
        } else if (right && top) || (left && bottom) {
            if #available(macOS 15.0, *) {
                NSCursor.frameResize(position: .topRight, directions: .all).set()
            } else {
                NSCursor.crosshair.set()
            }
        } else if left || right {
            NSCursor.resizeLeftRight.set()
        } else if top || bottom {
            NSCursor.resizeUpDown.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    // MARK: - Mouse, Trackpad & Keyboard Events

    private func topLeftAnchor(from event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)

        if event.clickCount == 2 {
            if viewport.zoom > 1.0 {
                resetView()
            } else {
                setZoom(2.0, anchor: topLeftAnchor(from: event))
            }
            return
        }

        let mods = event.modifierFlags
        let forceMove = mods.contains(.command) || mods.contains(.option)
        let edges = VideoViewport.edges(at: point, in: bounds)

        if !edges.isEmpty && !forceMove, let win = window {
            dragMode = .resize(
                edges: edges,
                startScreenPoint: NSEvent.mouseLocation,
                startWindowFrame: win.frame
            )
            return
        }

        if !forceMove && viewport.zoom > 1.0 && canPan() {
            dragMode = .pan(lastViewPoint: point)
            NSCursor.closedHand.set()
            return
        }

        // Native macOS window drag for multi-display, snapping, and Stage Manager.
        window?.performDrag(with: event)
        onViewChanged?()
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let mode = dragMode else { return }
        switch mode {
        case .pan(let lastPoint):
            let current = convert(event.locationInWindow, from: nil)
            let dx = Double(current.x - lastPoint.x)
            // AppKit +Y is up; viewport top-left +dy drags content down.
            let dy = Double(lastPoint.y - current.y)
            dragMode = .pan(lastViewPoint: current)
            panByPixels(dx: dx, dy: dy)

        case .resize(let edges, let startScreen, let startFrame):
            let nowScreen = NSEvent.mouseLocation
            let delta = CGPoint(x: nowScreen.x - startScreen.x, y: nowScreen.y - startScreen.y)
            let newFrame = VideoViewport.resizedVideoRect(start: startFrame, edges: edges, delta: delta)
            window?.setFrame(newFrame, display: true)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        if let mode = dragMode {
            dragMode = nil
            updateCursor(at: convert(event.locationInWindow, from: nil))
            if case .resize = mode {
                onViewChanged?()
            }
        }
    }

    public override func magnify(with event: NSEvent) {
        let factor = exp(Double(event.magnification))
        zoomBy(factor, anchor: topLeftAnchor(from: event))
    }

    public override func scrollWheel(with event: NSEvent) {
        let mods = event.modifierFlags
        let zoomMod = mods.contains(.command) || mods.contains(.option) || mods.contains(.control)
        if zoomMod || !event.hasPreciseScrollingDeltas {
            let delta = Double(event.scrollingDeltaY)
            if delta != 0 {
                let base = event.hasPreciseScrollingDeltas ? 1.005 : 1.04
                zoomBy(pow(base, delta), anchor: topLeftAnchor(from: event))
            }
            return
        }

        if canPan() {
            panByPixels(dx: Double(event.scrollingDeltaX), dy: Double(event.scrollingDeltaY))
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers == "=" {
            zoomBy(1.25)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        if let chars = event.charactersIgnoringModifiers {
            switch chars {
            case "+", "=":
                zoomBy(1.25)
                return
            case "-", "_":
                zoomBy(1.0 / 1.25)
                return
            case "0":
                resetView()
                return
            default:
                break
            }
        }

        switch event.keyCode {
        case 123: // Left arrow
            panByPixels(dx: 40, dy: 0)
        case 124: // Right arrow
            panByPixels(dx: -40, dy: 0)
        case 126: // Up arrow
            panByPixels(dx: 0, dy: 40)
        case 125: // Down arrow
            panByPixels(dx: 0, dy: -40)
        default:
            super.keyDown(with: event)
        }
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenuRequested?()
    }
}
