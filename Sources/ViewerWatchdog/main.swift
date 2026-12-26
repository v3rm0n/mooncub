// Separate process so a stalled main app event loop cannot also stall this warning.
// stdin carries only the viewer's AppKit screen rectangle ("x y width height\n").
// A blank line ("\n") disarms it; EOF terminates.
import AppKit

@MainActor
final class WatchdogApp {
    private let timeout: TimeInterval
    private let panel: NSPanel
    private let label: NSTextField
    private var alarm: Timer?

    init(timeout: TimeInterval) {
        self.timeout = timeout

        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear

        let container = NSView(frame: .zero)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(srgbRed: 0.58, green: 0.11, blue: 0.19, alpha: 1).cgColor
        container.layer?.cornerRadius = 10
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        panel.contentView = container

        let label = NSTextField(labelWithString: "Mooncub\nisn’t responding\nCheck on your baby.")
        label.alignment = .center
        label.textColor = .white
        label.maximumNumberOfLines = 3
        container.addSubview(label)

        self.panel = panel
        self.label = label
    }

    func handleHeartbeat(_ line: String) {
        alarm?.invalidate()
        alarm = nil
        if panel.isVisible {
            panel.orderOut(nil)
        }

        let parts = line.split(whereSeparator: { $0.isWhitespace }).compactMap { Double($0) }
        guard parts.count == 4, parts[2] > 0, parts[3] > 0 else { return }
        let frame = NSRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])

        let timer = Timer(timeInterval: timeout, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.showWarning(frame: frame)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        alarm = timer
    }

    private func showWarning(frame: NSRect) {
        panel.setFrame(frame, display: false)
        panel.contentView?.frame = NSRect(origin: .zero, size: frame.size)
        let fontSize = max(11, min(32, min(frame.width / 12.0, frame.height / 6.0)))
        label.font = .boldSystemFont(ofSize: fontSize)
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(
            x: (frame.width - label.frame.width) / 2.0,
            y: (frame.height - label.frame.height) / 2.0
        ))
        panel.orderFrontRegardless()
    }
}

guard let argument = CommandLine.arguments.dropFirst().first,
      let timeout = Double(argument),
      timeout > 0 else {
    exit(1)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let watchdog = WatchdogApp(timeout: timeout)

DispatchQueue.global(qos: .userInitiated).async {
    while let line = readLine() {
        Task { @MainActor in
            watchdog.handleHeartbeat(line)
        }
    }
    Task { @MainActor in
        app.terminate(nil)
    }
}

app.run()
