import AppKit
import SwiftUI

@main
struct AppStageApp: App {
    @NSApplicationDelegateAdaptor(AppStageDelegate.self) var delegate
    @ObservedObject var engine = StageEngine.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(engine: engine)
        } label: {
            let anyBusy = !engine.activeTransfers.isEmpty
                || engine.statuses.values.contains { $0.isBusy }
                || engine.cliStatuses.values.contains { $0.isBusy }
            let activeCount = engine.statuses.values.filter {
                if case .activeOnNVMe = $0 { return true }
                return false
            }.count + engine.cliStatuses.values.filter {
                if case .activeOnNVMe = $0 { return true }
                return false
            }.count + engine.stagedFiles.count
            Image(systemName: anyBusy ? "arrow.triangle.2.circlepath.circle.fill"
                  : (activeCount > 0 ? "bolt.fill" : "externaldrive.fill"))
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppWindowController: NSObject, NSWindowDelegate {
    static let shared = AppWindowController()
    private var window: NSWindow?

    func showMainWindow() {
        if let w = window {
            NSApp.setActivationPolicy(.regular)
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: MainWindowView())
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        w.title = "AppStage"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.toolbarStyle = .unified
        w.minSize = NSSize(width: 860, height: 600)
        w.isReleasedWhenClosed = false
        w.contentViewController = hosting
        w.setContentSize(NSSize(width: 980, height: 700))
        w.center()
        w.delegate = self
        self.window = w

        NSApp.setActivationPolicy(.regular)
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        // Stay quietly in Menu Bar when main window is closed
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if self.window?.isVisible != true {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }
}

final class AppStageDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let isBackgroundLaunch = CommandLine.arguments.contains("--background")
        NSApp.setActivationPolicy(isBackgroundLaunch ? .accessory : .regular)
        setupMainMenu()
        StageEngine.shared.start()
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        if !isBackgroundLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                AppWindowController.shared.showMainWindow()
            }
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "AppStage")
        appMenu.addItem(withTitle: "Open AppStage", action: #selector(openMainWindowAction), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit AppStage", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func openMainWindowAction() {
        DispatchQueue.main.async {
            AppWindowController.shared.showMainWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        DispatchQueue.main.async {
            AppWindowController.shared.showMainWindow()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        StageEngine.shared.stop()
    }

    // Drag-and-drop ANY file/folder onto AppStage.app
    func application(_ application: NSApplication, open urls: [URL]) {
        for u in urls {
            if DriveManager.isExternalPath(u.path) {
                StageEngine.shared.stageAndOpenAnyPath(u.path, openAfterStage: true)
            } else {
                // Dropping a local Mac folder onto AppStage opens the UI and offers/moves it
                DispatchQueue.main.async {
                    AppWindowController.shared.showMainWindow()
                }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir),
                   isDir.boolValue,
                   let drive = StageEngine.shared.selectedDrive {
                    StageEngine.shared.offloadFolder(localPath: u.path, toDrive: drive.mountPath, presetKind: nil)
                }
            }
        }
    }

    // macOS Finder Services menu ("Open on NVMe (AppStage)")
    @objc func openOnNVMeService(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for u in urls {
                StageEngine.shared.stageAndOpenAnyPath(u.path, openAfterStage: true)
            }
        }
    }
}
