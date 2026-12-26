import AppKit
import MooncubCore
import Observation
import SwiftUI

@MainActor
@Observable
final class SettingsAccountState {
    var activeConfig: BridgeConfig?
    var currentCameraIndex: Int = 0
}

@MainActor
final class SettingsWindowController: NSWindowController {
    private let tabController: SettingsTabViewController

    init(
        preferences: PreferencesStore,
        accountState: SettingsAccountState,
        onFloatOnTopChanged: @escaping (Bool) -> Void,
        onAudioChanged: @escaping (Bool) -> Void,
        onHUDChanged: @escaping () -> Void,
        onTemperatureToggleChanged: @escaping (Bool) -> Void,
        onSelectCamera: @escaping (Int) -> Void,
        onSignOutRequested: @escaping () -> Void
    ) {
        let generalView = GeneralSettingsTab(
            preferences: preferences,
            onFloatOnTopChanged: onFloatOnTopChanged,
            onAudioChanged: onAudioChanged
        )
        let hudView = HUDSettingsTab(
            preferences: preferences,
            onHUDChanged: onHUDChanged,
            onTemperatureToggleChanged: onTemperatureToggleChanged
        )
        let accountView = AccountSettingsTab(
            accountState: accountState,
            onSelectCamera: onSelectCamera,
            onSignOutRequested: onSignOutRequested
        )

        let tabController = SettingsTabViewController(tabs: [
            .init(
                id: "general",
                title: "General",
                symbol: "gearshape",
                size: CGSize(width: 480, height: 240),
                viewController: NSHostingController(rootView: generalView)
            ),
            .init(
                id: "hud",
                title: "HUD",
                symbol: "viewfinder",
                size: CGSize(width: 480, height: 344),
                viewController: NSHostingController(rootView: hudView)
            ),
            .init(
                id: "account",
                title: "Account",
                symbol: "person.crop.circle",
                size: CGSize(width: 480, height: 228),
                viewController: NSHostingController(rootView: accountView)
            ),
        ])
        self.tabController = tabController

        let window = NSWindow(contentViewController: tabController)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.toolbar?.displayMode = .iconAndLabel
        window.isReleasedWhenClosed = false
        window.title = "General"

        super.init(window: window)
        tabController.applyCurrentTabSize(animated: false)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present() {
        guard let window else { return }
        if !window.isVisible {
            tabController.applyCurrentTabSize(animated: false)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
private final class SettingsTabViewController: NSTabViewController {
    struct TabSpec {
        let id: String
        let title: String
        let symbol: String
        let size: CGSize
        let viewController: NSViewController
    }

    private var sizesByIndex: [Int: CGSize] = [:]

    init(tabs: [TabSpec]) {
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        canPropagateSelectedChildViewControllerTitle = true

        for (index, spec) in tabs.enumerated() {
            spec.viewController.title = spec.title
            spec.viewController.preferredContentSize = spec.size
            let item = NSTabViewItem(viewController: spec.viewController)
            item.identifier = spec.id
            item.label = spec.title
            item.image = NSImage(systemSymbolName: spec.symbol, accessibilityDescription: spec.title)
            sizesByIndex[index] = spec.size
            addTabViewItem(item)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        applyCurrentTabSize(animated: view.window?.isVisible == true)
    }

    func applyCurrentTabSize(animated: Bool) {
        guard let window = view.window else { return }
        let index = selectedTabViewItemIndex
        guard index >= 0, index < tabViewItems.count else { return }
        let item = tabViewItems[index]
        window.title = item.label

        guard let targetContentSize = sizesByIndex[index] else { return }
        let currentContentRect = window.contentRect(forFrameRect: window.frame)
        let targetFrameSize = window.frameRect(
            forContentRect: NSRect(origin: .zero, size: targetContentSize)
        ).size

        var newFrame = window.frame
        let deltaHeight = targetFrameSize.height - newFrame.height
        newFrame.origin.y -= deltaHeight
        newFrame.size = NSSize(
            width: max(targetFrameSize.width, currentContentRect.width),
            height: targetFrameSize.height
        )
        window.setFrame(newFrame, display: true, animate: animated)
    }
}

private struct GeneralSettingsTab: View {
    @Bindable var preferences: PreferencesStore
    let onFloatOnTopChanged: (Bool) -> Void
    let onAudioChanged: (Bool) -> Void

    var body: some View {
        Form {
            Section("Window") {
                Toggle("Float on Top", isOn: Binding(
                    get: { preferences.floatOnTop },
                    set: { value in
                        preferences.floatOnTop = value
                        onFloatOnTopChanged(value)
                    }
                ))
            }

            Section("Audio") {
                Toggle("Camera Audio", isOn: Binding(
                    get: { preferences.cameraAudio },
                    set: { value in
                        preferences.cameraAudio = value
                        onAudioChanged(value)
                    }
                ))
                Text("Audio plays through your Mac’s default sound output. Adjust volume with macOS sound controls.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 480, height: 240)
    }
}

private struct HUDSettingsTab: View {
    @Bindable var preferences: PreferencesStore
    let onHUDChanged: () -> Void
    let onTemperatureToggleChanged: (Bool) -> Void

    var body: some View {
        Form {
            Section {
                ForEach(HUDElement.allCases) { element in
                    hudElementRow(element)
                }
            } header: {
                HStack {
                    Text("Overlays & Positions")
                    Spacer()
                    if preferences.hasCustomHUDCorners {
                        Button("Reset Positions") {
                            preferences.resetHUDCorners()
                            onHUDChanged()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            }

            Section("Temperature Units") {
                Picker("Units", selection: Binding(
                    get: { preferences.temperatureUnit },
                    set: { value in
                        preferences.temperatureUnit = value
                        onHUDChanged()
                    }
                )) {
                    Text("Celsius (°C)").tag(TemperatureUnit.celsius)
                    Text("Fahrenheit (°F)").tag(TemperatureUnit.fahrenheit)
                }
                .pickerStyle(.segmented)
                .disabled(!preferences.showTemperature)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 480, height: 344)
    }

    private func hudElementRow(_ element: HUDElement) -> some View {
        let isVisible = preferences.isHUDVisible(element)
        return HStack(spacing: 12) {
            Toggle(element.title, isOn: Binding(
                get: { preferences.isHUDVisible(element) },
                set: { value in
                    preferences.setHUDVisible(element, value)
                    if element == .temperature {
                        onTemperatureToggleChanged(value)
                    } else {
                        onHUDChanged()
                    }
                }
            ))
            .toggleStyle(.checkbox)

            Spacer()

            Picker("", selection: Binding(
                get: { preferences.corner(for: element) },
                set: { corner in
                    preferences.setCorner(corner, for: element)
                    onHUDChanged()
                }
            )) {
                ForEach(HUDCorner.allCases) { corner in
                    Text(corner.menuTitle).tag(corner)
                }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(!isVisible)
        }
    }
}

private struct AccountSettingsTab: View {
    @Bindable var accountState: SettingsAccountState
    let onSelectCamera: (Int) -> Void
    let onSignOutRequested: () -> Void

    var body: some View {
        Form {
            if let config = accountState.activeConfig {
                Section("Philips Avent Baby Monitor+") {
                    LabeledContent("Data Center") {
                        Text(config.apiHost)
                            .foregroundStyle(.secondary)
                            .monospaced()
                    }

                    if !config.cameras.isEmpty {
                        Picker("Active Camera", selection: Binding(
                            get: { accountState.currentCameraIndex },
                            set: { onSelectCamera($0) }
                        )) {
                            ForEach(Array(config.cameras.enumerated()), id: \.offset) { index, cam in
                                Text(cam.cameraName).tag(index)
                            }
                        }
                        .disabled(config.cameras.count <= 1)
                    }
                }

                Section {
                    HStack {
                        Spacer()
                        Button("Sign Out…", role: .destructive) {
                            onSignOutRequested()
                        }
                    }
                }
            } else {
                Section {
                    Text("Not currently signed in.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 480, height: 228)
    }
}

struct SafetyGuideView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                    Text("Mooncub Safety & Delay Guide")
                        .font(.title2.bold())
                }

                guideSection(
                    title: "Clock & Delay Readout",
                    body: "The clock shows when a different picture last reached the video bridge on your Mac. Delay measures the time from the bridge to the viewer, including buffering and decoding. Once a second, the HUD shows the average delay of new frames; delays below half a second appear as Delay <0.5s."
                )

                guideSection(
                    title: "Freeze Detection (2 Seconds)",
                    body: "Every decoded frame is compared pixel-for-pixel across the entire picture—even outside the zoomed viewport. If video stops or the same picture repeats for two seconds, a crimson warning replaces the picture and all overlays. A different picture restores the view."
                )

                guideSection(
                    title: "Automatic Reconnect (8 Seconds)",
                    body: "After eight seconds without a changing picture, Mooncub reconnects automatically, alternating direct and cloud-relay routes across HD and SD with exponential backoff up to 30 seconds. The warning stays up across retries if the same picture returns."
                )

                guideSection(
                    title: "Independent Hang Watchdog",
                    body: "A separate macOS helper covers the viewer with a warning if the main app stops responding for about two seconds. It receives only window coordinates and dimensions. “Hang alert off” means this helper is unavailable. After Mac sleep or a long pause, Mooncub discards queued video and reconnects."
                )

                guideSection(
                    title: "Important Limitation",
                    body: "The camera stream lacks a reliable capture timestamp. A picture may already be delayed when it reaches your Mac, even if the displayed delay is small. Use Mooncub as an aid to supervision and check on your baby directly whenever unsure."
                )
            }
            .padding(24)
        }
        .frame(width: 480, height: 420)
    }

    private func guideSection(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.headline)
            Text(body)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
