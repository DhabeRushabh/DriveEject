import DiskArbitration
import Foundation
import OSLog

struct MountedDrive: Equatable {
    let volumeURL: URL
    let name: String
    let wholeDiskBSD: String
}

enum DriveManager {
    private static let excludedVolumeTokens = ["developerdiskimage", "apple mobile device"]
    private static let logger = Logger(subsystem: AppConfig.bundleID, category: "disk")

    static func shouldExcludeVolume(name: String) -> Bool {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty { return true }
        return excludedVolumeTokens.contains { normalized.contains($0) }
    }

    static func uniquePhysicalDrives(_ drives: [MountedDrive]) -> [MountedDrive] {
        var seenBSD = Set<String>()
        return drives.filter { seenBSD.insert($0.wholeDiskBSD).inserted }
    }

    static func mountedExternalDrives() -> [MountedDrive] {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let volumeURLs = FileManager.default.mountedVolumeURLs(
                  includingResourceValuesForKeys: [.volumeIsLocalKey, .volumeNameKey],
                  options: [.skipHiddenVolumes]
              )
        else { return [] }

        var drives: [MountedDrive] = []
        for url in volumeURLs {
            guard url.path.hasPrefix("/Volumes/"),
                  let resourceValues = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeNameKey]),
                  resourceValues.volumeIsLocal == true,
                  let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
                  let description = DADiskCopyDescription(disk) as? [NSString: Any]
            else { continue }

            // USB enclosures often report Removable Media: Fixed, so match external devices instead of removable flags.
            if (description[kDADiskDescriptionDeviceInternalKey] as? Bool) == true { continue }
            if (description[kDADiskDescriptionDeviceModelKey] as? String) == "Disk Image" { continue }
            if ["Virtual Interface", "Disk Image"].contains(description[kDADiskDescriptionDeviceProtocolKey] as? String ?? "") { continue }

            let name = (description[kDADiskDescriptionVolumeNameKey] as? String)
                ?? resourceValues.volumeName
                ?? url.lastPathComponent
            if shouldExcludeVolume(name: name) { continue }

            guard let mediaBSD = description[kDADiskDescriptionMediaBSDNameKey] as? String,
                  !mediaBSD.isEmpty
            else { continue }

            let wholeDiskBSD = resolveWholeDiskBSD(for: disk, fallbackBSD: mediaBSD)
            drives.append(MountedDrive(volumeURL: url, name: name, wholeDiskBSD: wholeDiskBSD))
        }
        return uniquePhysicalDrives(drives).sorted { $0.wholeDiskBSD < $1.wholeDiskBSD }
    }

    // launchd wakes on /Volumes directory creation before mount finishes; ignore boot symlinks and Recovery.
    private static func hasPendingVolumeDirectory() -> Bool {
        let mountedPaths = Set(
            (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []).map(\.path)
        )
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []
        return entries.contains { entry in
            guard !entry.hasPrefix("."), entry != "Recovery" else { return false }
            let path = "/Volumes/\(entry)"
            let url = URL(fileURLWithPath: path)
            let isSymlink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
            return !isSymlink && !mountedPaths.contains(path)
        }
    }

    private static func stopRunLoopIfResolved(_ context: UnsafeMutableRawPointer?) {
        guard let context else { return }
        if !mountedExternalDrives().isEmpty || !hasPendingVolumeDirectory() {
            let targetLoop = Unmanaged<CFRunLoop>.fromOpaque(context).takeUnretainedValue()
            CFRunLoopStop(targetLoop)
        }
    }

    static func waitForPendingMountIfNeeded(timeoutSeconds: TimeInterval = 2.5) -> [MountedDrive] {
        let immediate = mountedExternalDrives()
        if !immediate.isEmpty { return immediate }
        guard hasPendingVolumeDirectory() else { return [] }

        guard
            let session = DASessionCreate(kCFAllocatorDefault),
            let runLoop = CFRunLoopGetCurrent()
        else {
            return mountedExternalDrives()
        }

        DASessionScheduleWithRunLoop(session, runLoop, CFRunLoopMode.defaultMode.rawValue)
        defer {
            DASessionUnscheduleFromRunLoop(session, runLoop, CFRunLoopMode.defaultMode.rawValue)
        }

        let onAppeared: DADiskAppearedCallback = { _, context in
            DriveManager.stopRunLoopIfResolved(context)
        }
        let onDescChanged: DADiskDescriptionChangedCallback = { _, _, context in
            DriveManager.stopRunLoopIfResolved(context)
        }
        // DiskAppeared fires on partition node creation; DiskDescriptionChanged fires once DAVolumePath attaches.
        let loopPtr = Unmanaged.passUnretained(runLoop).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, onAppeared, loopPtr)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, onDescChanged, loopPtr)
        defer {
            DAUnregisterCallback(session, unsafeBitCast(onAppeared, to: UnsafeMutableRawPointer.self), loopPtr)
            DAUnregisterCallback(session, unsafeBitCast(onDescChanged, to: UnsafeMutableRawPointer.self), loopPtr)
        }

        let afterRegister = mountedExternalDrives()
        if !afterRegister.isEmpty || !hasPendingVolumeDirectory() { return afterRegister }

        CFRunLoopRunInMode(.defaultMode, timeoutSeconds, false)
        return mountedExternalDrives()
    }

    // Non-forced whole-disk eject flushes filesystem caches cleanly and returns blocking PIDs on dissent.
    static func eject(_ drive: MountedDrive, timeoutSeconds: TimeInterval = 15.0) -> String? {
        logger.info("Ejecting \(drive.name, privacy: .public) (/dev/\(drive.wholeDiskBSD, privacy: .public))")
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        proc.arguments = ["eject", "/dev/\(drive.wholeDiskBSD)"]
        proc.standardOutput = pipe
        proc.standardError = pipe

        let finished = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in finished.signal() }

        do {
            try proc.run()
        } catch {
            logger.error("Failed to launch diskutil for \(drive.wholeDiskBSD, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return error.localizedDescription
        }

        if finished.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            proc.terminate()
            _ = finished.wait(timeout: .now() + 2.0)
            logger.error("Timed out ejecting \(drive.wholeDiskBSD, privacy: .public)")
            return "Timed out ejecting \(drive.name). Do not unplug the drive yet."
        }

        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        if proc.terminationStatus == 0 {
            logger.info("Ejected /dev/\(drive.wholeDiskBSD, privacy: .public) cleanly")
            return nil
        }

        let message = String(data: outputData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = (message?.isEmpty == false)
            ? message!
            : "diskutil eject exited with status \(proc.terminationStatus)"
        logger.warning("Eject blocked for /dev/\(drive.wholeDiskBSD, privacy: .public): \(detail, privacy: .public)")
        return detail
    }

    private static func resolveWholeDiskBSD(for disk: DADisk, fallbackBSD: String) -> String {
        guard let wholeDisk = DADiskCopyWholeDisk(disk),
              let wholeInfo = DADiskCopyDescription(wholeDisk) as? [NSString: Any],
              let parentBSD = wholeInfo[kDADiskDescriptionMediaBSDNameKey] as? String,
              !parentBSD.isEmpty
        else { return fallbackBSD }
        return parentBSD
    }
}
