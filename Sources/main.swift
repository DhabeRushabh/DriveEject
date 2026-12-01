import AppKit
import Foundation

enum AppConfig {
    static let bundleID = "io.driveeject.app"
    static let appPath = "/Applications/DriveEject.app"
}

// Built-in unit checks run automatically during `make build`.
private func runSelfTest() {
    assert(DriveManager.shouldExcludeVolume(name: "") == true)
    assert(DriveManager.shouldExcludeVolume(name: "   ") == true)
    assert(DriveManager.shouldExcludeVolume(name: "DeveloperDiskImage") == true)
    assert(DriveManager.shouldExcludeVolume(name: "Apple Mobile Device") == true)
    assert(DriveManager.shouldExcludeVolume(name: "BIOS_UPDATE") == false)
    assert(DriveManager.shouldExcludeVolume(name: "Photos_iOS") == false)
    assert(DriveManager.shouldExcludeVolume(name: "HDD") == false)

    let p1 = MountedDrive(volumeURL: URL(fileURLWithPath: "/Volumes/Part1"), name: "Part1", wholeDiskBSD: "disk6")
    let p2 = MountedDrive(volumeURL: URL(fileURLWithPath: "/Volumes/Part2"), name: "Part2", wholeDiskBSD: "disk6")
    let d2 = MountedDrive(volumeURL: URL(fileURLWithPath: "/Volumes/USB2"), name: "USB2", wholeDiskBSD: "disk7")
    let deduped = DriveManager.uniquePhysicalDrives([p1, p2, d2])
    assert(deduped == [p1, d2])

    assert(AppDelegate.displayLabel(for: "HDD") == "HDD")
    assert(AppDelegate.displayLabel(for: "ExactlyEighteenCh!") == "ExactlyEighteenCh!")
    assert(AppDelegate.displayLabel(for: "VeryLongExternalBackupDriveName") == "VeryLongExternalB…")

    assert(DriveManager.mountedExternalDrives().allSatisfy { $0.volumeURL.path.hasPrefix("/Volumes/") })
    let nonexistent = MountedDrive(volumeURL: URL(fileURLWithPath: "/Volumes/__missing_test__"), name: "Missing", wholeDiskBSD: "disk999")
    assert(DriveManager.eject(nonexistent, timeoutSeconds: 5.0) != nil)

    assert(driveEjectMsgCanSystemSleep() == 0xE000_0270)
    assert(driveEjectMsgSystemWillSleep() == 0xE000_0280)
    print("SELFTEST_OK")
}

private func runWatchCheck() {
    let drives = DriveManager.waitForPendingMountIfNeeded()
    guard !drives.isEmpty else { return }

    let isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: AppConfig.bundleID)
        .filter { !$0.isTerminated }
        .isEmpty
    guard !isRunning else { return }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    proc.arguments = ["-g", "-a", AppConfig.appPath]
    try? proc.run()
    proc.waitUntilExit()
}

let args = CommandLine.arguments
if args.contains("--self-test") {
    runSelfTest()
} else if args.contains("--watch") {
    runWatchCheck()
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
