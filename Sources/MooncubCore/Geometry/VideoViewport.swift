import CoreGraphics
import Foundation

public struct ResizeEdge: OptionSet, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let left = ResizeEdge(rawValue: 1 << 0)
    public static let right = ResizeEdge(rawValue: 1 << 1)
    public static let top = ResizeEdge(rawValue: 1 << 2)
    public static let bottom = ResizeEdge(rawValue: 1 << 3)
}

/// Pure geometry calculations for aspect-fill video presentation, edge/corner resizing,
/// cursor-anchored zooming, panning, and Show Full Video.
public struct VideoViewport: Sendable, Equatable {
    public var zoom: Double
    public var centerX: Double
    public var centerY: Double

    public init(zoom: Double = 1.0, centerX: Double = 0.5, centerY: Double = 0.5) {
        self.zoom = zoom
        self.centerX = centerX
        self.centerY = centerY
    }

    public struct Metrics: Sendable, Equatable {
        public let frameWidth: Double
        public let frameHeight: Double
        public let viewWidth: Double
        public let viewHeight: Double
        public let baseScale: Double
        public let scale: Double
        public let displayedWidth: Double
        public let displayedHeight: Double
    }

    public func metrics(frameSize: CGSize, viewSize: CGSize) -> Metrics {
        let fw = max(1.0, Double(frameSize.width))
        let fh = max(1.0, Double(frameSize.height))
        let ww = max(1.0, Double(viewSize.width))
        let wh = max(1.0, Double(viewSize.height))
        let baseScale = max(ww / fw, wh / fh)
        let scale = baseScale * zoom
        return Metrics(
            frameWidth: fw,
            frameHeight: fh,
            viewWidth: ww,
            viewHeight: wh,
            baseScale: baseScale,
            scale: scale,
            displayedWidth: fw * scale,
            displayedHeight: fh * scale
        )
    }

    public mutating func setView(zoom: Double, centerX: Double, centerY: Double, frameSize: CGSize?, viewSize: CGSize) {
        var clampedZoom = max(MooncubConstants.minZoom, min(MooncubConstants.maxZoom, zoom))
        if abs(clampedZoom - 1.0) < 0.01 {
            clampedZoom = 1.0
        }
        self.zoom = clampedZoom
        self.centerX = centerX
        self.centerY = centerY
        if let frameSize {
            clampPan(frameSize: frameSize, viewSize: viewSize)
        }
    }

    public mutating func clampPan(frameSize: CGSize, viewSize: CGSize) {
        let m = metrics(frameSize: frameSize, viewSize: viewSize)
        let visW = m.viewWidth / m.displayedWidth
        let visH = m.viewHeight / m.displayedHeight

        if visW >= 1.0 {
            centerX = 0.5
        } else {
            let half = visW / 2.0
            centerX = max(half, min(1.0 - half, centerX))
        }

        if visH >= 1.0 {
            centerY = 0.5
        } else {
            let half = visH / 2.0
            centerY = max(half, min(1.0 - half, centerY))
        }
    }

    public func canPan(frameSize: CGSize, viewSize: CGSize) -> Bool {
        let m = metrics(frameSize: frameSize, viewSize: viewSize)
        return (m.displayedWidth > m.viewWidth + 0.5) || (m.displayedHeight > m.viewHeight + 0.5)
    }

    /// Cursor-anchored zoom where `anchor` is in top-left-origin view coordinates (`0...viewWidth`, `0...viewHeight`).
    public mutating func setZoom(
        _ newZoom: Double,
        anchor: CGPoint?,
        frameSize: CGSize,
        viewSize: CGSize,
        hasFrame: Bool = true
    ) {
        let m = metrics(frameSize: frameSize, viewSize: viewSize)
        var clamped = max(MooncubConstants.minZoom, min(MooncubConstants.maxZoom, newZoom))
        if abs(clamped - 1.0) < 0.01 {
            clamped = 1.0
        }
        let mx = anchor.map { Double($0.x) } ?? (m.viewWidth / 2.0)
        let my = anchor.map { Double($0.y) } ?? (m.viewHeight / 2.0)

        let vx = centerX + (mx - m.viewWidth / 2.0) / m.displayedWidth
        let vy = centerY + (my - m.viewHeight / 2.0) / m.displayedHeight

        zoom = clamped
        let newScale = m.baseScale * zoom
        let newDispW = m.frameWidth * newScale
        let newDispH = m.frameHeight * newScale
        centerX = vx - (mx - m.viewWidth / 2.0) / newDispW
        centerY = vy - (my - m.viewHeight / 2.0) / newDispH
        if hasFrame {
            clampPan(frameSize: frameSize, viewSize: viewSize)
        }
    }

    public mutating func zoomBy(
        _ factor: Double,
        anchor: CGPoint?,
        frameSize: CGSize,
        viewSize: CGSize,
        hasFrame: Bool = true
    ) {
        setZoom(zoom * factor, anchor: anchor, frameSize: frameSize, viewSize: viewSize, hasFrame: hasFrame)
    }

    /// Pans in top-left-origin view pixels (+dx drags content right, +dy drags content down).
    @discardableResult
    public mutating func panByPixels(
        dx: Double,
        dy: Double,
        frameSize: CGSize,
        viewSize: CGSize,
        hasFrame: Bool = true
    ) -> Bool {
        guard canPan(frameSize: frameSize, viewSize: viewSize) else { return false }
        let m = metrics(frameSize: frameSize, viewSize: viewSize)
        centerX -= dx / m.displayedWidth
        centerY -= dy / m.displayedHeight
        if hasFrame {
            clampPan(frameSize: frameSize, viewSize: viewSize)
        }
        return true
    }

    public mutating func reset() {
        zoom = 1.0
        centerX = 0.5
        centerY = 0.5
    }

    /// Normalized `[0, 1]` crop rect in top-left image space.
    public func normalizedCropRect(frameSize: CGSize, viewSize: CGSize) -> CGRect {
        let m = metrics(frameSize: frameSize, viewSize: viewSize)
        let visW = min(1.0, m.viewWidth / m.displayedWidth)
        let visH = min(1.0, m.viewHeight / m.displayedHeight)
        let originX = max(0.0, min(1.0 - visW, centerX - visW / 2.0))
        let originY = max(0.0, min(1.0 - visH, centerY - visH / 2.0))
        return CGRect(x: originX, y: originY, width: visW, height: visH)
    }

    /// Crop rect converted to macOS non-flipped `CALayer.contentsRect` coordinates (bottom-left origin).
    public func calayerContentsRect(frameSize: CGSize, viewSize: CGSize) -> CGRect {
        let normTopLeft = normalizedCropRect(frameSize: frameSize, viewSize: viewSize)
        return CGRect(
            x: normTopLeft.origin.x,
            y: 1.0 - normTopLeft.maxY,
            width: normTopLeft.size.width,
            height: normTopLeft.size.height
        )
    }

    /// Pixel-space source rect in top-left image space.
    public func sourcePixelRect(frameSize: CGSize, viewSize: CGSize) -> CGRect {
        let norm = normalizedCropRect(frameSize: frameSize, viewSize: viewSize)
        return CGRect(
            x: norm.origin.x * frameSize.width,
            y: norm.origin.y * frameSize.height,
            width: norm.size.width * frameSize.width,
            height: norm.size.height * frameSize.height
        )
    }

    /// Computes edge hit-test in AppKit view coordinates (origin at bottom-left, +Y upward).
    public static func edges(at point: CGPoint, in bounds: CGRect, margin: CGFloat = MooncubConstants.resizeMargin) -> ResizeEdge {
        var result: ResizeEdge = []
        if point.x <= margin {
            result.insert(.left)
        } else if point.x >= bounds.width - margin {
            result.insert(.right)
        }
        if point.y <= margin {
            result.insert(.bottom)
        } else if point.y >= bounds.height - margin {
            result.insert(.top)
        }
        return result
    }

    /// Resizes a window rect in AppKit screen coordinates (bottom-left origin, +Y upward)
    /// while keeping opposite edges anchored and respecting `minSize`.
    public static func resizedVideoRect(
        start: CGRect,
        edges: ResizeEdge,
        delta: CGPoint,
        minSize: CGSize = MooncubConstants.minWatchSize
    ) -> CGRect {
        var minX = start.minX
        var maxX = start.maxX
        var minY = start.minY
        var maxY = start.maxY

        if edges.contains(.left) {
            minX = min(start.minX + delta.x, start.maxX - minSize.width)
        } else if edges.contains(.right) {
            maxX = max(start.maxX + delta.x, start.minX + minSize.width)
        }

        if edges.contains(.bottom) {
            minY = min(start.minY + delta.y, start.maxY - minSize.height)
        } else if edges.contains(.top) {
            maxY = max(start.maxY + delta.y, start.minY + minSize.height)
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Computes the fitted window size for `Show Full Video`, matching camera aspect ratio
    /// without going below `minSize`.
    public static func showFullVideoSize(
        currentSize: CGSize,
        frameSize: CGSize,
        minSize: CGSize = MooncubConstants.minWatchSize
    ) -> CGSize {
        let fw = max(1.0, frameSize.width)
        let fh = max(1.0, frameSize.height)
        let fit = min(currentSize.width / fw, currentSize.height / fh)
        let minimum = max(minSize.width / fw, minSize.height / fh)
        let factor = max(fit, minimum)
        return CGSize(width: round(fw * factor), height: round(fh * factor))
    }
}

public struct HUDBadgeItem: Sendable, Equatable {
    public let element: HUDElement
    public let text: String
    public let corner: HUDCorner
    public let stackIndex: Int
    public let stackCount: Int
    public let isAlert: Bool
    public let leadingInset: CGFloat

    public init(
        element: HUDElement,
        text: String,
        corner: HUDCorner,
        stackIndex: Int = 0,
        stackCount: Int = 1,
        isAlert: Bool = false,
        leadingInset: CGFloat = 0
    ) {
        self.element = element
        self.text = text
        self.corner = corner
        self.stackIndex = stackIndex
        self.stackCount = stackCount
        self.isAlert = isAlert
        self.leadingInset = leadingInset
    }
}

/// Computes consistent HUD badge placement across all four HUD elements, supporting
/// multi-badge vertical corner stacking, compact window collision avoidance, and hover traffic-light offsets.
public enum HUDLayoutEngine {
    public static let hoverChromeMinHeight: CGFloat = 120
    public static let hoverChromeTopLeftShift: CGFloat = 58

    public static func badgeFontSize(for bounds: CGRect) -> CGFloat {
        let byHeight = floor(bounds.height / 18.0)
        let byWidth = floor(bounds.width / 13.0)
        return max(12.0, min(28.0, min(byHeight, byWidth)))
    }

    public static func badgeMargin(for bounds: CGRect) -> CGFloat {
        bounds.height < 112 ? 4 : 8
    }

    public static func badgeGap(for bounds: CGRect) -> CGFloat {
        bounds.height < 112 ? 3 : 5
    }

    public static func badgeVerticalPadding(for bounds: CGRect) -> CGFloat {
        bounds.height < 112 ? 2 : 5
    }

    public static func shouldShowHoverChrome(isHovered: Bool, bounds: CGRect) -> Bool {
        isHovered && bounds.height >= hoverChromeMinHeight
    }

    public static func badges(
        bounds: CGRect,
        frameTime: String,
        delayText: String,
        isDelayAlert: Bool,
        route: String,
        showFrameTime: Bool,
        showDelay: Bool,
        showRoute: Bool,
        temperatureText: String,
        routeCorner: HUDCorner = .topLeft,
        temperatureCorner: HUDCorner = .topRight,
        frameTimeCorner: HUDCorner = .bottomLeft,
        delayCorner: HUDCorner = .bottomRight,
        watchdogOffline: Bool,
        hoverChromeVisible: Bool = false
    ) -> [HUDBadgeItem] {
        struct PendingBadge {
            let element: HUDElement
            let text: String
            var corner: HUDCorner
            let isAlert: Bool
        }

        var pending: [PendingBadge] = []

        if showRoute && !route.isEmpty {
            pending.append(PendingBadge(
                element: .route,
                text: route,
                corner: routeCorner,
                isAlert: false
            ))
        }

        if !temperatureText.isEmpty {
            pending.append(PendingBadge(
                element: .temperature,
                text: temperatureText,
                corner: temperatureCorner,
                isAlert: false
            ))
        }

        var clockLines: [String] = []
        if showFrameTime && !frameTime.isEmpty {
            clockLines.append(frameTime)
        }
        if watchdogOffline {
            clockLines.append("Hang alert off")
        }
        if !clockLines.isEmpty {
            pending.append(PendingBadge(
                element: .frameTime,
                text: clockLines.joined(separator: "\n"),
                corner: frameTimeCorner,
                isAlert: watchdogOffline
            ))
        }

        if showDelay && !delayText.isEmpty {
            pending.append(PendingBadge(
                element: .delay,
                text: delayText,
                corner: delayCorner,
                isAlert: isDelayAlert
            ))
        }

        // In compact/narrow windows, collapse opposing left/right corners onto the left stack
        // so adjacent pills on the same horizontal edge never collide.
        let fontSize = badgeFontSize(for: bounds)
        if bounds.width < 23.0 * fontSize {
            let hasTopLeft = pending.contains { $0.corner == .topLeft }
            let hasTopRight = pending.contains { $0.corner == .topRight }
            if hasTopLeft && hasTopRight {
                for idx in pending.indices where pending[idx].corner == .topRight {
                    pending[idx].corner = .topLeft
                }
            }

            let hasBottomLeft = pending.contains { $0.corner == .bottomLeft }
            let hasBottomRight = pending.contains { $0.corner == .bottomRight }
            if hasBottomLeft && hasBottomRight {
                for idx in pending.indices where pending[idx].corner == .bottomRight {
                    pending[idx].corner = .bottomLeft
                }
            }
        }

        var countsByCorner: [HUDCorner: Int] = [:]
        for item in pending {
            countsByCorner[item.corner, default: 0] += 1
        }

        var nextIndexByCorner: [HUDCorner: Int] = [:]
        var result: [HUDBadgeItem] = []
        result.reserveCapacity(pending.count)

        for item in pending {
            let stackIndex = nextIndexByCorner[item.corner, default: 0]
            nextIndexByCorner[item.corner] = stackIndex + 1
            let stackCount = countsByCorner[item.corner, default: 1]
            let shiftForHover = hoverChromeVisible && item.corner == .topLeft && stackIndex == 0
            result.append(HUDBadgeItem(
                element: item.element,
                text: item.text,
                corner: item.corner,
                stackIndex: stackIndex,
                stackCount: stackCount,
                isAlert: item.isAlert,
                leadingInset: shiftForHover ? hoverChromeTopLeftShift : 0
            ))
        }

        return result
    }
}
