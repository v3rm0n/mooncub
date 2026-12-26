import CoreGraphics
import CoreVideo
import QuartzCore
import XCTest
@testable import MooncubCore

final class VideoViewportGeometryTests: XCTestCase {
    func testResizeAllEdgesAndCornersKeepsOppositeAnchor() {
        let start = CGRect(x: 100, y: 100, width: 480, height: 270)
        let combos: [(ResizeEdge, CGPoint, CGRect)] = [
            (.left, CGPoint(x: -64, y: 0), CGRect(x: 36, y: 100, width: 544, height: 270)),
            (.right, CGPoint(x: 64, y: 0), CGRect(x: 100, y: 100, width: 544, height: 270)),
            (.bottom, CGPoint(x: 0, y: -47), CGRect(x: 100, y: 53, width: 480, height: 317)),
            (.top, CGPoint(x: 0, y: 47), CGRect(x: 100, y: 100, width: 480, height: 317)),
            ([.left, .bottom], CGPoint(x: -64, y: -47), CGRect(x: 36, y: 53, width: 544, height: 317)),
            ([.right, .bottom], CGPoint(x: 64, y: -47), CGRect(x: 100, y: 53, width: 544, height: 317)),
            ([.left, .top], CGPoint(x: -64, y: 47), CGRect(x: 36, y: 100, width: 544, height: 317)),
            ([.right, .top], CGPoint(x: 64, y: 47), CGRect(x: 100, y: 100, width: 544, height: 317)),
        ]
        for (edges, delta, expected) in combos {
            let actual = VideoViewport.resizedVideoRect(start: start, edges: edges, delta: delta)
            XCTAssertEqual(actual, expected, "Failed for edges=\(edges)")
        }
    }

    func testMinimumSizeAndAsymmetricCornerDrag() {
        let start = CGRect(x: 150, y: 100, width: 640, height: 360)
        let edges: ResizeEdge = [.left, .top]
        for delta in [CGPoint(x: 0, y: 55), CGPoint(x: -37, y: -10), CGPoint(x: 999, y: -999)] {
            let rect = VideoViewport.resizedVideoRect(start: start, edges: edges, delta: delta)
            XCTAssertEqual(rect.maxX, start.maxX, accuracy: 0.001)
            XCTAssertEqual(rect.minY, start.minY, accuracy: 0.001)
            XCTAssertEqual(rect.width, max(160, 640 - delta.x), accuracy: 0.001)
            XCTAssertEqual(rect.height, max(90, 360 + delta.y), accuracy: 0.001)
        }
        let clamped = VideoViewport.resizedVideoRect(start: start, edges: edges, delta: CGPoint(x: 999, y: -999))
        XCTAssertEqual(clamped.size, CGSize(width: 160, height: 90))
    }

    func testWindowFillsWithoutStretchingAndCroppedEdgesCanBePannedIntoView() {
        let frameSize = CGSize(width: 640, height: 360)

        var vp = VideoViewport()
        let exact = CGSize(width: 160, height: 90)
        XCTAssertFalse(vp.canPan(frameSize: frameSize, viewSize: exact))
        XCTAssertEqual(vp.normalizedCropRect(frameSize: frameSize, viewSize: exact), CGRect(x: 0, y: 0, width: 1, height: 1))

        for size in [CGSize(width: 200, height: 200), CGSize(width: 181, height: 359)] {
            vp.reset()
            XCTAssertTrue(vp.canPan(frameSize: frameSize, viewSize: size))
            let centered = vp.normalizedCropRect(frameSize: frameSize, viewSize: size)
            XCTAssertGreaterThan(centered.minX, 0)
            XCTAssertLessThan(centered.maxX, 1)
            XCTAssertEqual(centered.minY, 0, accuracy: 0.0001)
            XCTAssertEqual(centered.maxY, 1, accuracy: 0.0001)

            vp.panByPixels(dx: 5000, dy: 5000, frameSize: frameSize, viewSize: size)
            XCTAssertEqual(vp.normalizedCropRect(frameSize: frameSize, viewSize: size).minX, 0, accuracy: 0.0001)

            vp.panByPixels(dx: -5000, dy: -5000, frameSize: frameSize, viewSize: size)
            XCTAssertEqual(vp.normalizedCropRect(frameSize: frameSize, viewSize: size).maxX, 1, accuracy: 0.0001)
        }

        let wide = CGSize(width: 597, height: 119)
        vp.reset()
        let wideCrop = vp.normalizedCropRect(frameSize: frameSize, viewSize: wide)
        XCTAssertEqual(wideCrop.minX, 0, accuracy: 0.0001)
        XCTAssertEqual(wideCrop.maxX, 1, accuracy: 0.0001)
        XCTAssertGreaterThan(wideCrop.minY, 0)
        XCTAssertLessThan(wideCrop.maxY, 1)

        vp.panByPixels(dx: 0, dy: 5000, frameSize: frameSize, viewSize: wide)
        XCTAssertEqual(vp.normalizedCropRect(frameSize: frameSize, viewSize: wide).minY, 0, accuracy: 0.0001)
        vp.panByPixels(dx: 0, dy: -5000, frameSize: frameSize, viewSize: wide)
        XCTAssertEqual(vp.normalizedCropRect(frameSize: frameSize, viewSize: wide).maxY, 1, accuracy: 0.0001)
    }

    func testShowFullVideoUsesActualPictureShapeAndResetsZoom() {
        for frame in [CGSize(width: 640, height: 360), CGSize(width: 640, height: 480)] {
            let fitted = VideoViewport.showFullVideoSize(currentSize: CGSize(width: 320, height: 320), frameSize: frame)
            XCTAssertEqual(fitted, CGSize(width: frame.width / 2, height: frame.height / 2))
            let vp = VideoViewport()
            XCTAssertFalse(vp.canPan(frameSize: frame, viewSize: fitted))
        }
    }

    func testCursorAnchoredZoomKeepsAnchorPointFixed() {
        var vp = VideoViewport()
        let frameSize = CGSize(width: 640, height: 360)
        let viewSize = CGSize(width: 640, height: 360)
        let anchor = CGPoint(x: 160, y: 90)

        vp.setZoom(2.0, anchor: anchor, frameSize: frameSize, viewSize: viewSize)
        let crop = vp.normalizedCropRect(frameSize: frameSize, viewSize: viewSize)
        let imageXAtAnchor = crop.minX + (anchor.x / viewSize.width) * crop.width
        let imageYAtAnchor = crop.minY + (anchor.y / viewSize.height) * crop.height
        XCTAssertEqual(imageXAtAnchor, 0.25, accuracy: 0.001)
        XCTAssertEqual(imageYAtAnchor, 0.25, accuracy: 0.001)
    }

    func testAllHUDElementsSupportIndependentCornersStackingAndCompactCollapse() {
        let normalBounds = CGRect(x: 0, y: 0, width: 640, height: 360)

        // Default corners place each reading in its own corner.
        let defaultBadges = HUDLayoutEngine.badges(
            bounds: normalBounds,
            frameTime: "12:34:56",
            delayText: "Delay <0.5s",
            isDelayAlert: false,
            route: "Relay",
            showFrameTime: true,
            showDelay: true,
            showRoute: true,
            temperatureText: "21.0 °C",
            watchdogOffline: false
        )
        XCTAssertEqual(defaultBadges.count, 4)
        XCTAssertEqual(defaultBadges.first { $0.element == .route }?.corner, .topLeft)
        XCTAssertEqual(defaultBadges.first { $0.element == .temperature }?.corner, .topRight)
        XCTAssertEqual(defaultBadges.first { $0.element == .frameTime }?.corner, .bottomLeft)
        XCTAssertEqual(defaultBadges.first { $0.element == .delay }?.corner, .bottomRight)

        // Placing multiple elements into the same corner stacks them in deterministic order
        // while preserving independent alert states.
        for corner in HUDCorner.allCases {
            let stacked = HUDLayoutEngine.badges(
                bounds: normalBounds,
                frameTime: "12:34:56",
                delayText: "Delay 2.4s",
                isDelayAlert: true,
                route: "Relay",
                showFrameTime: true,
                showDelay: true,
                showRoute: true,
                temperatureText: "21.0 °C",
                routeCorner: corner,
                temperatureCorner: corner,
                frameTimeCorner: corner,
                delayCorner: corner,
                watchdogOffline: false
            )
            XCTAssertEqual(stacked.count, 4)
            XCTAssertTrue(stacked.allSatisfy { $0.corner == corner && $0.stackCount == 4 })
            XCTAssertEqual(stacked.map(\.stackIndex), [0, 1, 2, 3])
            XCTAssertEqual(stacked.map(\.element), [.route, .temperature, .frameTime, .delay])
            XCTAssertEqual(stacked.map(\.isAlert), [false, false, false, true])
        }

        // Compact windows (< 23 * fontSize) collapse opposing left/right corners so pills never overlap horizontally.
        let compactBounds = CGRect(x: 0, y: 0, width: 160, height: 90)
        let compactBadges = HUDLayoutEngine.badges(
            bounds: compactBounds,
            frameTime: "12:34:56",
            delayText: "Delay <0.5s",
            isDelayAlert: false,
            route: "Relay",
            showFrameTime: true,
            showDelay: true,
            showRoute: true,
            temperatureText: "21.0 °C",
            watchdogOffline: false
        )
        XCTAssertTrue(compactBadges.filter { $0.corner == .topRight }.isEmpty)
        XCTAssertTrue(compactBadges.filter { $0.corner == .bottomRight }.isEmpty)
        XCTAssertEqual(compactBadges.filter { $0.corner == .topLeft }.map(\.stackIndex), [0, 1])
        XCTAssertEqual(compactBadges.filter { $0.corner == .bottomLeft }.map(\.stackIndex), [0, 1])
    }

    func testHiddenReadingsLeaveWatchdogOfflineAlertIntact() {
        for bounds in [
            CGRect(x: 0, y: 0, width: 160, height: 90),
            CGRect(x: 0, y: 0, width: 640, height: 360),
            CGRect(x: 0, y: 0, width: 210, height: 337),
        ] {
            for showClock in [true, false] {
                for showDelay in [true, false] {
                    let badges = HUDLayoutEngine.badges(
                        bounds: bounds,
                        frameTime: "23:59:59",
                        delayText: "Delay <0.5s",
                        isDelayAlert: false,
                        route: "",
                        showFrameTime: showClock,
                        showDelay: showDelay,
                        showRoute: true,
                        temperatureText: "",
                        temperatureCorner: .topRight,
                        watchdogOffline: false
                    )
                    let joined = badges.map(\.text).joined(separator: " ")
                    XCTAssertEqual(joined.contains("23:59:59"), showClock)
                    XCTAssertEqual(joined.contains("Delay"), showDelay)
                    if !showClock && !showDelay {
                        XCTAssertTrue(badges.isEmpty)
                    }
                }
            }
        }

        let offlineOnly = HUDLayoutEngine.badges(
            bounds: CGRect(x: 0, y: 0, width: 640, height: 360),
            frameTime: "23:59:59",
            delayText: "Delay <0.5s",
            isDelayAlert: false,
            route: "",
            showFrameTime: false,
            showDelay: false,
            showRoute: false,
            temperatureText: "",
            temperatureCorner: .topRight,
            watchdogOffline: true
        )
        XCTAssertEqual(offlineOnly.count, 1)
        XCTAssertEqual(offlineOnly[0].text, "Hang alert off")
        XCTAssertTrue(offlineOnly[0].isAlert)
    }

    func testHoverTrafficLightsShiftTopLeftBadgeAndSuppressBelow120pt() {
        let small = CGRect(x: 0, y: 0, width: 160, height: 90)
        XCTAssertFalse(HUDLayoutEngine.shouldShowHoverChrome(isHovered: true, bounds: small))

        let normal = CGRect(x: 0, y: 0, width: 540, height: 304)
        XCTAssertTrue(HUDLayoutEngine.shouldShowHoverChrome(isHovered: true, bounds: normal))
        XCTAssertFalse(HUDLayoutEngine.shouldShowHoverChrome(isHovered: false, bounds: normal))

        let badges = HUDLayoutEngine.badges(
            bounds: normal,
            frameTime: "12:00:00",
            delayText: "Delay <0.5s",
            isDelayAlert: false,
            route: "Local",
            showFrameTime: true,
            showDelay: true,
            showRoute: true,
            temperatureText: "22.0 °C",
            temperatureCorner: .topRight,
            watchdogOffline: false,
            hoverChromeVisible: true
        )
        let topLeft = badges.first { $0.corner == .topLeft }
        XCTAssertEqual(topLeft?.leadingInset, HUDLayoutEngine.hoverChromeTopLeftShift)
        let topRight = badges.first { $0.corner == .topRight }
        XCTAssertEqual(topRight?.leadingInset, 0)
    }

    func testCALayerContentsRectMatchesTopLeftCropOrientation() throws {
        let width = 4
        let height = 4
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let off = (y * width + x) * 4
                pixels[off + 0] = y < 2 ? 0 : 255   // Top half green, bottom half yellow
                pixels[off + 1] = 255
                pixels[off + 2] = 0
                pixels[off + 3] = 255
            }
        }
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let srcCtx = try XCTUnwrap(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let cgImage = try XCTUnwrap(srcCtx.makeImage())

        var vp = VideoViewport()
        vp.panByPixels(dx: 0, dy: 100, frameSize: CGSize(width: 4, height: 4), viewSize: CGSize(width: 4, height: 2))
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: 4, height: 4)
        layer.contents = cgImage
        layer.contentsGravity = .resize
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .nearest
        layer.contentsRect = vp.calayerContentsRect(frameSize: CGSize(width: 4, height: 4), viewSize: CGSize(width: 4, height: 2))

        var rendered = [UInt8](repeating: 0, count: 4 * 4 * 4)
        let dstCtx = try XCTUnwrap(CGContext(
            data: &rendered,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 4 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        layer.render(in: dstCtx)
        let centerOffset = (2 * 4 + 2) * 4
        XCTAssertLessThan(rendered[centerOffset], 10, "Panning to top edge must display top half (green)")
        XCTAssertGreaterThan(rendered[centerOffset + 1], 240)

        vp.panByPixels(dx: 0, dy: -100, frameSize: CGSize(width: 4, height: 4), viewSize: CGSize(width: 4, height: 2))
        layer.contentsRect = vp.calayerContentsRect(frameSize: CGSize(width: 4, height: 4), viewSize: CGSize(width: 4, height: 2))
        layer.render(in: dstCtx)
        XCTAssertGreaterThan(rendered[centerOffset], 240, "Panning to bottom edge must display bottom half (yellow)")
        XCTAssertGreaterThan(rendered[centerOffset + 1], 240)
    }
}
