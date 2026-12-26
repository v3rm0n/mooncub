// Separate process so a stalled Qt event loop cannot also stall this warning.
// stdin carries only the viewer's screen rectangle. A blank line disarms it.
import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
guard let argument = CommandLine.arguments.dropFirst().first, let timeout = Double(argument),
      timeout > 0 else { exit(1) }
let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered, defer: true)
panel.level = .statusBar
panel.hidesOnDeactivate = false
panel.ignoresMouseEvents = true
panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
panel.backgroundColor = NSColor(srgbRed: 0.58, green: 0.11, blue: 0.19, alpha: 1)
let label = NSTextField(labelWithString: "Nursery View\nisn’t responding\nCheck on your baby.")
label.alignment = .center
label.textColor = .white
label.maximumNumberOfLines = 3
panel.contentView?.addSubview(label)

var alarm: Timer?
@MainActor
func heartbeat(_ line: String) {
    alarm?.invalidate()
    if panel.isVisible { panel.orderOut(nil) }
    let rect = line.split(separator: " ").compactMap { Double($0) }
    guard rect.count == 4 else { return }
    alarm = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { _ in
        // Qt measures from the top left of the primary screen, AppKit from the bottom left.
        let height = NSScreen.screens.first?.frame.height ?? 0
        let frame = NSRect(x: rect[0], y: height - rect[1] - rect[3], width: rect[2], height: rect[3])
        panel.setFrame(frame, display: false)
        label.font = .boldSystemFont(ofSize: min(32, frame.width / 12, frame.height / 6))
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: (frame.width - label.frame.width) / 2,
                                     y: (frame.height - label.frame.height) / 2))
        panel.orderFrontRegardless()
    }
}

DispatchQueue.global().async {
    while let line = readLine() {
        DispatchQueue.main.async { heartbeat(line) }
    }
    // The viewer quit or crashed. Its window has gone away too.
    DispatchQueue.main.async { app.terminate(nil) }
}
app.run()
