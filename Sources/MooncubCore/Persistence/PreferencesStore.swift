import AppKit
import Foundation
import Observation

public enum TemperatureUnit: String, CaseIterable, Identifiable, Sendable {
    case celsius = "°C"
    case fahrenheit = "°F"

    public var id: String { rawValue }

    public func format(celsius: Double?) -> String {
        guard let celsius else { return "— \(rawValue)" }
        let value = self == .fahrenheit ? (celsius * 1.8 + 32.0) : celsius
        return String(format: "%.1f %@", value, rawValue)
    }
}

public enum HUDCorner: String, CaseIterable, Identifiable, Sendable {
    case topLeft = "Top left"
    case topRight = "Top right"
    case bottomLeft = "Bottom left"
    case bottomRight = "Bottom right"

    public var id: String { rawValue }

    public var menuTitle: String {
        switch self {
        case .topRight: return "Top Right"
        case .topLeft: return "Top Left"
        case .bottomRight: return "Bottom Right"
        case .bottomLeft: return "Bottom Left"
        }
    }

    public var isTop: Bool {
        self == .topLeft || self == .topRight
    }

    public var isLeft: Bool {
        self == .topLeft || self == .bottomLeft
    }

    public var horizontallyOpposite: HUDCorner {
        switch self {
        case .topLeft: return .topRight
        case .topRight: return .topLeft
        case .bottomLeft: return .bottomRight
        case .bottomRight: return .bottomLeft
        }
    }
}

public enum HUDElement: String, CaseIterable, Identifiable, Sendable {
    case route
    case temperature
    case frameTime
    case delay

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .route: return "Stream Route"
        case .temperature: return "Temperature"
        case .frameTime: return "Time"
        case .delay: return "Delay"
        }
    }

    public var defaultCorner: HUDCorner {
        switch self {
        case .route: return .topLeft
        case .temperature: return .topRight
        case .frameTime: return .bottomLeft
        case .delay: return .bottomRight
        }
    }
}

public enum MooncubConstants {
    public static let appName = "Mooncub"
    public static let minZoom: Double = 1.0
    public static let maxZoom: Double = 8.0
    public static let resizeMargin: CGFloat = 8
    public static let minWatchSize = CGSize(width: 160, height: 90)
    public static let defaultWatchSize = CGSize(width: 540, height: 304)
    public static let zoomPresets: [Double] = [1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0]
}

/// Shared @Observable preferences backed by UserDefaults with one-time legacy QSettings migration.
@MainActor
@Observable
public final class PreferencesStore {
    public static let legacyMainSuiteName = "com.ee-local.Nursery View"
    public static let legacyTempSuiteName = "com.ee-local-nursery-view.Nursery View"

    private enum Keys {
        static let didMigrate = "didMigrateLegacyQtSettings"
        static let floatOnTop = "always_on_top"
        static let cameraAudio = "camera_audio"
        static let showFrameTime = "show_frame_time"
        static let showDelay = "show_delay"
        static let showRoute = "show_route"
        static let showTemperature = "show_temperature"
        static let temperatureUnit = "temperature_unit"
        static let routeCorner = "route_corner"
        static let temperatureCorner = "temperature_corner"
        static let frameTimeCorner = "frame_time_corner"
        static let delayCorner = "delay_corner"
        static let watchZoom = "watch_zoom"
        static let watchCenterX = "watch_cx"
        static let watchCenterY = "watch_cy"
        static let watchRectX = "watch_rect_x"
        static let watchRectY = "watch_rect_y"
        static let watchRectW = "watch_rect_w"
        static let watchRectH = "watch_rect_h"
        static let hasWatchRect = "watch_rect_saved"
    }

    private let defaults: UserDefaults

    public var floatOnTop: Bool {
        didSet { defaults.set(floatOnTop, forKey: Keys.floatOnTop) }
    }

    public var cameraAudio: Bool {
        didSet { defaults.set(cameraAudio, forKey: Keys.cameraAudio) }
    }

    public var showFrameTime: Bool {
        didSet { defaults.set(showFrameTime, forKey: Keys.showFrameTime) }
    }

    public var showDelay: Bool {
        didSet { defaults.set(showDelay, forKey: Keys.showDelay) }
    }

    public var showRoute: Bool {
        didSet { defaults.set(showRoute, forKey: Keys.showRoute) }
    }

    public var showTemperature: Bool {
        didSet { defaults.set(showTemperature, forKey: Keys.showTemperature) }
    }

    public var temperatureUnit: TemperatureUnit {
        didSet { defaults.set(temperatureUnit.rawValue, forKey: Keys.temperatureUnit) }
    }

    public var routeCorner: HUDCorner {
        didSet { defaults.set(routeCorner.rawValue, forKey: Keys.routeCorner) }
    }

    public var temperatureCorner: HUDCorner {
        didSet { defaults.set(temperatureCorner.rawValue, forKey: Keys.temperatureCorner) }
    }

    public var frameTimeCorner: HUDCorner {
        didSet { defaults.set(frameTimeCorner.rawValue, forKey: Keys.frameTimeCorner) }
    }

    public var delayCorner: HUDCorner {
        didSet { defaults.set(delayCorner.rawValue, forKey: Keys.delayCorner) }
    }

    public var watchZoom: Double {
        didSet { defaults.set(watchZoom, forKey: Keys.watchZoom) }
    }

    public var watchCenterX: Double {
        didSet { defaults.set(watchCenterX, forKey: Keys.watchCenterX) }
    }

    public var watchCenterY: Double {
        didSet { defaults.set(watchCenterY, forKey: Keys.watchCenterY) }
    }

    public var watchRect: CGRect? {
        didSet {
            if let rect = watchRect {
                defaults.set(true, forKey: Keys.hasWatchRect)
                defaults.set(Double(rect.origin.x), forKey: Keys.watchRectX)
                defaults.set(Double(rect.origin.y), forKey: Keys.watchRectY)
                defaults.set(Double(rect.size.width), forKey: Keys.watchRectW)
                defaults.set(Double(rect.size.height), forKey: Keys.watchRectH)
            } else {
                defaults.set(false, forKey: Keys.hasWatchRect)
            }
        }
    }

    public init(
        defaults: UserDefaults = .standard,
        legacyMainSuite: UserDefaults? = UserDefaults(suiteName: PreferencesStore.legacyMainSuiteName),
        legacyTempSuite: UserDefaults? = UserDefaults(suiteName: PreferencesStore.legacyTempSuiteName),
        primaryScreenHeight: CGFloat? = nil,
        availableScreenFrames: [CGRect]? = nil
    ) {
        self.defaults = defaults

        if !defaults.bool(forKey: Keys.didMigrate) {
            let screenHeight = primaryScreenHeight ?? (NSScreen.screens.first?.frame.height ?? 0)
            let screenFrames = availableScreenFrames ?? NSScreen.screens.map(\.visibleFrame)
            Self.migrateLegacySettings(
                into: defaults,
                legacyMain: legacyMainSuite,
                legacyTemp: legacyTempSuite,
                primaryScreenHeight: screenHeight,
                availableScreenFrames: screenFrames
            )
            defaults.set(true, forKey: Keys.didMigrate)
        }

        self.floatOnTop = Self.readBool(defaults, key: Keys.floatOnTop, defaultValue: true)
        self.cameraAudio = Self.readBool(defaults, key: Keys.cameraAudio, defaultValue: true)
        self.showFrameTime = Self.readBool(defaults, key: Keys.showFrameTime, defaultValue: true)
        self.showDelay = Self.readBool(defaults, key: Keys.showDelay, defaultValue: true)
        self.showRoute = Self.readBool(defaults, key: Keys.showRoute, defaultValue: true)
        self.showTemperature = Self.readBool(defaults, key: Keys.showTemperature, defaultValue: true)

        if let rawUnit = defaults.string(forKey: Keys.temperatureUnit),
           let parsedUnit = TemperatureUnit(rawValue: rawUnit) {
            self.temperatureUnit = parsedUnit
        } else {
            self.temperatureUnit = .celsius
        }

        if let rawCorner = defaults.string(forKey: Keys.routeCorner),
           let parsedCorner = HUDCorner(rawValue: rawCorner) {
            self.routeCorner = parsedCorner
        } else {
            self.routeCorner = HUDElement.route.defaultCorner
        }

        if let rawCorner = defaults.string(forKey: Keys.temperatureCorner),
           let parsedCorner = HUDCorner(rawValue: rawCorner) {
            self.temperatureCorner = parsedCorner
        } else {
            self.temperatureCorner = HUDElement.temperature.defaultCorner
        }

        if let rawCorner = defaults.string(forKey: Keys.frameTimeCorner),
           let parsedCorner = HUDCorner(rawValue: rawCorner) {
            self.frameTimeCorner = parsedCorner
        } else {
            self.frameTimeCorner = HUDElement.frameTime.defaultCorner
        }

        if let rawCorner = defaults.string(forKey: Keys.delayCorner),
           let parsedCorner = HUDCorner(rawValue: rawCorner) {
            self.delayCorner = parsedCorner
        } else {
            self.delayCorner = HUDElement.delay.defaultCorner
        }

        let zoom = defaults.object(forKey: Keys.watchZoom) != nil ? defaults.double(forKey: Keys.watchZoom) : 1.0
        self.watchZoom = max(MooncubConstants.minZoom, min(MooncubConstants.maxZoom, zoom))
        self.watchCenterX = defaults.object(forKey: Keys.watchCenterX) != nil ? defaults.double(forKey: Keys.watchCenterX) : 0.5
        self.watchCenterY = defaults.object(forKey: Keys.watchCenterY) != nil ? defaults.double(forKey: Keys.watchCenterY) : 0.5

        if defaults.bool(forKey: Keys.hasWatchRect) {
            let x = defaults.double(forKey: Keys.watchRectX)
            let y = defaults.double(forKey: Keys.watchRectY)
            let w = max(Double(MooncubConstants.minWatchSize.width), defaults.double(forKey: Keys.watchRectW))
            let h = max(Double(MooncubConstants.minWatchSize.height), defaults.double(forKey: Keys.watchRectH))
            self.watchRect = CGRect(x: x, y: y, width: w, height: h)
        } else {
            self.watchRect = nil
        }
    }

    public func saveWatchState(rect: CGRect, zoom: Double, centerX: Double, centerY: Double) {
        self.watchRect = rect
        self.watchZoom = zoom
        self.watchCenterX = centerX
        self.watchCenterY = centerY
    }

    public func isHUDVisible(_ element: HUDElement) -> Bool {
        switch element {
        case .route: return showRoute
        case .temperature: return showTemperature
        case .frameTime: return showFrameTime
        case .delay: return showDelay
        }
    }

    public func setHUDVisible(_ element: HUDElement, _ visible: Bool) {
        switch element {
        case .route: showRoute = visible
        case .temperature: showTemperature = visible
        case .frameTime: showFrameTime = visible
        case .delay: showDelay = visible
        }
    }

    public func corner(for element: HUDElement) -> HUDCorner {
        switch element {
        case .route: return routeCorner
        case .temperature: return temperatureCorner
        case .frameTime: return frameTimeCorner
        case .delay: return delayCorner
        }
    }

    public func setCorner(_ corner: HUDCorner, for element: HUDElement) {
        switch element {
        case .route: routeCorner = corner
        case .temperature: temperatureCorner = corner
        case .frameTime: frameTimeCorner = corner
        case .delay: delayCorner = corner
        }
    }

    public var hasCustomHUDCorners: Bool {
        HUDElement.allCases.contains { corner(for: $0) != $0.defaultCorner }
    }

    public func resetHUDCorners() {
        for element in HUDElement.allCases {
            setCorner(element.defaultCorner, for: element)
        }
    }

    /// Parses Qt's serialized `@Rect(x y w h)` format and converts top-left primary-screen Y to AppKit bottom-left Y.
    public static func parseLegacyQtRect(
        _ value: Any?,
        primaryScreenHeight: CGFloat,
        availableScreenFrames: [CGRect]
    ) -> CGRect? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@Rect("), trimmed.hasSuffix(")") else { return nil }
        let inner = trimmed.dropFirst("@Rect(".count).dropLast()
        let parts = inner.split(whereSeparator: { $0.isWhitespace }).compactMap { Double($0) }
        guard parts.count == 4 else { return nil }

        let qtX = parts[0]
        let qtY = parts[1]
        let qtW = parts[2]
        let qtH = parts[3]
        guard qtW > 0, qtH > 0 else { return nil }

        let width = max(Double(MooncubConstants.minWatchSize.width), qtW)
        let height = max(Double(MooncubConstants.minWatchSize.height), qtH)
        let appKitY = Double(primaryScreenHeight) - qtY - qtH
        let rect = CGRect(x: qtX, y: appKitY, width: width, height: height)

        if !availableScreenFrames.isEmpty {
            let intersectsAny = availableScreenFrames.contains { $0.intersects(rect) }
            guard intersectsAny else { return nil }
        }
        return rect
    }

    private static func migrateLegacySettings(
        into defaults: UserDefaults,
        legacyMain: UserDefaults?,
        legacyTemp: UserDefaults?,
        primaryScreenHeight: CGFloat,
        availableScreenFrames: [CGRect]
    ) {
        if let legacyMain {
            for key in [Keys.floatOnTop, Keys.cameraAudio, Keys.showFrameTime, Keys.showDelay, Keys.showRoute] {
                if defaults.object(forKey: key) == nil, let value = readOptionalBool(legacyMain, key: key) {
                    defaults.set(value, forKey: key)
                }
            }
            for key in [Keys.watchZoom, Keys.watchCenterX, Keys.watchCenterY] {
                if defaults.object(forKey: key) == nil, let value = readOptionalDouble(legacyMain, key: key) {
                    defaults.set(value, forKey: key)
                }
            }
            if !defaults.bool(forKey: Keys.hasWatchRect),
               let migratedRect = parseLegacyQtRect(
                legacyMain.object(forKey: "watch_rect"),
                primaryScreenHeight: primaryScreenHeight,
                availableScreenFrames: availableScreenFrames
               ) {
                defaults.set(true, forKey: Keys.hasWatchRect)
                defaults.set(Double(migratedRect.origin.x), forKey: Keys.watchRectX)
                defaults.set(Double(migratedRect.origin.y), forKey: Keys.watchRectY)
                defaults.set(Double(migratedRect.size.width), forKey: Keys.watchRectW)
                defaults.set(Double(migratedRect.size.height), forKey: Keys.watchRectH)
            }
        }

        if let legacyTemp {
            if defaults.object(forKey: Keys.showTemperature) == nil,
               let visible = readOptionalBool(legacyTemp, key: "visible") {
                defaults.set(visible, forKey: Keys.showTemperature)
            }
            if defaults.object(forKey: Keys.temperatureUnit) == nil,
               let units = legacyTemp.string(forKey: "Units"),
               let parsed = TemperatureUnit(rawValue: units) {
                defaults.set(parsed.rawValue, forKey: Keys.temperatureUnit)
            }
            if defaults.object(forKey: Keys.temperatureCorner) == nil,
               let position = legacyTemp.string(forKey: "Position"),
               let parsed = HUDCorner(rawValue: position) {
                defaults.set(parsed.rawValue, forKey: Keys.temperatureCorner)
            }
        }
    }

    private static func readBool(_ defaults: UserDefaults, key: String, defaultValue: Bool) -> Bool {
        readOptionalBool(defaults, key: key) ?? defaultValue
    }

    private static func readOptionalBool(_ defaults: UserDefaults, key: String) -> Bool? {
        guard let raw = defaults.object(forKey: key) else { return nil }
        if let bool = raw as? Bool { return bool }
        if let number = raw as? NSNumber { return number.boolValue }
        if let str = raw as? String {
            switch str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    private static func readOptionalDouble(_ defaults: UserDefaults, key: String) -> Double? {
        guard let raw = defaults.object(forKey: key) else { return nil }
        if let double = raw as? Double { return double }
        if let number = raw as? NSNumber { return number.doubleValue }
        if let str = raw as? String { return Double(str) }
        return nil
    }
}
