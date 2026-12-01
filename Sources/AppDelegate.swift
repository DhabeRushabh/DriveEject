import AppKit
import Foundation
import IOKit
import IOKit.pwr_mgt
import OSLog

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let ejectQueue = DispatchQueue(label: "\(AppConfig.bundleID).eject")
    private static let logger = Logger(subsystem: AppConfig.bundleID, category: "app")

    private var statusItem: NSStatusItem?
    private var rootPowerPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0

    private var isEjecting = false
    private var isShowingAlert = false
    private var pendingSleepToken: Int?
    private var blockedSleepDrives: [String] = []

    static func displayLabel(for name: String, maxLength: Int = 18) -> String {
        guard name.count > maxLength, maxLength > 1 else { return name }
        return String(name.prefix(maxLength - 1)) + "…"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let activeOthers = NSRunningApplication.runningApplications(withBundleIdentifier: AppConfig.bundleID)
            .filter { $0.processIdentifier != currentPID && !$0.isTerminated }
        if !activeOthers.isEmpty || DriveManager.mountedExternalDrives().isEmpty {
            NSApp.terminate(nil)
            return
        }

        // Clear Control Center persisted visibility flag so mounted drives always surface the icon.
        UserDefaults.standard.removeObject(forKey: "NSStatusItem VisibleCC Item-0")
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.isVisible = true
        statusItem = item

        if let button = item.button {
            button.target = self
            button.action = #selector(statusBarButtonClicked(_:))
            // Route left-click directly to eject; attach menu only during right/Control-click.
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
        }

        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification
        ] {
            center.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(handleSystemWake), name: NSWorkspace.didWakeNotification, object: nil)

        startSleepObserver()
        refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        if notifier != 0 {
            IOObjectRelease(notifier)
            notifier = 0
        }
        if let notifyPort {
            IONotificationPortDestroy(notifyPort)
            self.notifyPort = nil
        }
        if rootPowerPort != 0 {
            IOServiceClose(rootPowerPort)
            rootPowerPort = 0
        }
    }

    @objc private func refresh() {
        let drives = DriveManager.mountedExternalDrives()
        guard !drives.isEmpty else {
            // Delay exit while ejectDrives is still running so multi-drive ejects finish cleanly.
            if !isEjecting { NSApp.terminate(nil) }
            return
        }
        guard let button = statusItem?.button else { return }
        statusItem?.isVisible = true

        if isEjecting {
            button.title = (button.image == nil) ? "⏏ Ejecting…" : " Ejecting…"
            return
        }

        if let symbol = NSImage(systemSymbolName: "eject.circle.fill", accessibilityDescription: "Eject") {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            let configured = symbol.withSymbolConfiguration(config)
            configured?.isTemplate = true
            button.image = configured
        }
        let prefix = (button.image == nil) ? "⏏ " : " "
        button.title = drives.count == 1
            ? "\(prefix)\(Self.displayLabel(for: drives[0].name))"
            : "\(prefix)(\(drives.count))"

        let fullNames = drives.map(\.name).joined(separator: ", ")
        button.toolTip = "Click to safely eject \(fullNames) (Right-click for menu)"
    }

    @objc private func handleSystemWake() {
        // Show any blocked sleep-eject warning before refresh() exits if the drive was unplugged while asleep.
        if !blockedSleepDrives.isEmpty {
            let names = blockedSleepDrives.joined(separator: ", ")
            blockedSleepDrives.removeAll()
            showWarningAlert(
                title: "Drive stayed mounted during sleep",
                message: "\(names) could not be ejected before sleep because files were in use. Eject before unplugging."
            )
        }
        refresh()
    }

    @objc private func statusBarButtonClicked(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control),
           let statusItem {
            let menu = NSMenu()
            let drives = DriveManager.mountedExternalDrives()
            let ejectTitle: String
            if isEjecting {
                ejectTitle = "Ejecting…"
            } else if drives.count == 1 {
                ejectTitle = "Eject \(drives[0].name)"
            } else {
                ejectTitle = "Eject All (\(drives.count))"
            }
            let ejectItem = NSMenuItem(title: ejectTitle, action: #selector(ejectClicked), keyEquivalent: "")
            ejectItem.target = self
            ejectItem.isEnabled = !isEjecting
            menu.addItem(ejectItem)
            menu.addItem(.separator())

            let quitItem = NSMenuItem(title: "Quit", action: #selector(quitClicked), keyEquivalent: "q")
            quitItem.target = self
            menu.addItem(quitItem)

            statusItem.menu = menu
            sender.performClick(nil)
            statusItem.menu = nil
        } else {
            ejectClicked()
        }
    }

    @objc private func ejectClicked() {
        guard !isEjecting else { return }
        let drives = DriveManager.mountedExternalDrives()
        guard !drives.isEmpty else {
            NSApp.terminate(nil)
            return
        }

        isEjecting = true
        refresh()

        Self.ejectQueue.async { [weak self] in
            let failures = Self.ejectDrives(drives)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isEjecting = false
                self.refresh()
                if !failures.isEmpty {
                    let details = failures
                        .map { "\($0.0): \($0.1)" }
                        .joined(separator: "\n")
                    self.showWarningAlert(title: "Do not unplug drive yet", message: details)
                }
            }
        }
    }

    @objc private func quitClicked() {
        NSApp.terminate(nil)
    }

    private func showWarningAlert(title: String, message: String) {
        guard !isShowingAlert else { return }
        isShowingAlert = true
        defer { isShowingAlert = false }

        NSSound.beep()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private static func ejectDrives(_ drives: [MountedDrive]) -> [(String, String)] {
        var failures: [(String, String)] = []
        for drive in drives {
            if let error = DriveManager.eject(drive) {
                failures.append((drive.name, error))
            }
        }
        return failures
    }

    private func startSleepObserver() {
        let refCon = Unmanaged.passUnretained(self).toOpaque()
        var port: IONotificationPortRef?
        let root = IORegisterForSystemPower(refCon, &port, Self.sleepCallback, &notifier)
        guard root != 0, let port,
              let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue()
        else {
            Self.logger.error("Failed to register for IOKit system sleep notifications")
            return
        }
        rootPowerPort = root
        notifyPort = port
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    // Track only the current sleep token because IOPMrootDomain can reuse tokens across sleep cycles.
    private func allowSleepOnce(token: Int) {
        guard rootPowerPort != 0, pendingSleepToken == token else { return }
        pendingSleepToken = nil
        IOAllowPowerChange(rootPowerPort, token)
    }

    private static let sleepCallback: IOServiceInterestCallback = { refCon, _, msgType, msgArg in
        guard let refCon else { return }
        let app = Unmanaged<AppDelegate>.fromOpaque(refCon).takeUnretainedValue()
        let token = Int(bitPattern: msgArg)

        if msgType == driveEjectMsgCanSystemSleep() {
            if app.rootPowerPort != 0 {
                IOAllowPowerChange(app.rootPowerPort, token)
            }
        } else if msgType == driveEjectMsgSystemWillSleep() {
            app.pendingSleepToken = token
            let mounted = DriveManager.mountedExternalDrives()
            guard !mounted.isEmpty else {
                app.allowSleepOnce(token: token)
                return
            }

            // Stay well under macOS's sleep response watchdog so a stalled USB bus cannot hang sleep.
            let timeoutWork = DispatchWorkItem { [weak app] in
                AppDelegate.logger.warning("Sleep eject hit 8s safety ceiling; allowing sleep")
                app?.allowSleepOnce(token: token)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: timeoutWork)

            AppDelegate.ejectQueue.async { [weak app] in
                let current = DriveManager.mountedExternalDrives()
                let failures = AppDelegate.ejectDrives(current)
                DispatchQueue.main.async {
                    timeoutWork.cancel()
                    if !failures.isEmpty {
                        app?.blockedSleepDrives = failures.map(\.0)
                    }
                    app?.allowSleepOnce(token: token)
                }
            }
        }
    }
}
