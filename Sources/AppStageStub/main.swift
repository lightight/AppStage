import AppKit
import Darwin
import Foundation

final class StubDelegate: NSObject, NSApplicationDelegate {
    private var collectedURLs: [String] = []
    private var dispatched = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Explicit Apple Event handler for URL schemes (http://, https://, discord://, spotify://, etc.)
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        if let urlStr = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue, !urlStr.isEmpty {
            appendUnique(urlStr)
            scheduleDispatch(delay: 0.06)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            // Preserve full URL string for web/custom schemes (https://, discord://, cursor://) AND file:// URLs!
            appendUnique(url.absoluteString)
        }
        scheduleDispatch(delay: 0.06)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Also collect non-flag CLI args (skip -psn_... from LaunchServices)
        for arg in CommandLine.arguments.dropFirst() {
            if arg.hasPrefix("-psn_") || arg.hasPrefix("-") { continue }
            if arg.contains("://") {
                appendUnique(arg)
            } else {
                appendUnique(URL(fileURLWithPath: arg).absoluteString)
            }
        }
        // Small grace window so LaunchServices open-URL / open-file Apple Events arrive before we forward
        scheduleDispatch(delay: 0.14)
    }

    private func appendUnique(_ value: String) {
        if !collectedURLs.contains(value) {
            collectedURLs.append(value)
        }
    }

    private func scheduleDispatch(delay: TimeInterval) {
        if dispatched { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.dispatched else { return }
            self.dispatched = true
            self.sendLaunchRequest()
            NSApp.terminate(nil)
        }
    }

    private func socketPath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Application Support/AppStage/appstage.sock"
    }

    private func connectAndSend(payload: Data) -> Bool {
        let path = socketPath()
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(path.utf8)
        guard pathBytes.count < maxLen else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { cPtr in
                for (i, b) in pathBytes.enumerated() {
                    cPtr[i] = CChar(bitPattern: b)
                }
                cPtr[pathBytes.count] = 0
            }
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, len)
            }
        }
        guard rc == 0 else { return false }

        var toSend = payload
        toSend.append(0x0A) // newline delimiter
        let written = toSend.withUnsafeBytes { raw in
            write(fd, raw.baseAddress, toSend.count)
        }
        return written == toSend.count
    }

    private func sendLaunchRequest() {
        let targetApp = (Bundle.main.infoDictionary?["AppStageTargetApp"] as? String)
            ?? Bundle.main.bundleURL.lastPathComponent

        let req: [String: Any] = [
            "action": "launch",
            "app": targetApp,
            "urls": collectedURLs
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: req) else { return }

        if connectAndSend(payload: payload) {
            return
        }

        // Daemon not running yet -> launch /Applications/AppStage.app silently in background and retry
        let daemonURL = URL(fileURLWithPath: "/Applications/AppStage.app")
        if FileManager.default.fileExists(atPath: daemonURL.path) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.arguments = ["--background"]
            NSWorkspace.shared.openApplication(at: daemonURL, configuration: config)
            for _ in 0..<60 {
                usleep(100_000) // 100ms
                if connectAndSend(payload: payload) {
                    return
                }
            }
        }

        // Fallback alert if daemon couldn't start
        let alert = NSAlert()
        alert.messageText = "AppStage is not running"
        alert.informativeText = "Could not connect to AppStage to launch \(targetApp). Open /Applications/AppStage.app and try again."
        alert.alertStyle = .warning
        alert.runModal()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let delegate = StubDelegate()
app.delegate = delegate
app.run()
