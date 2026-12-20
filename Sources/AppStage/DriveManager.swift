import AppKit
import Foundation

/// Discovers mounted external drives, inspects internal Mac storage, preset folders, iCloud flags, and movable apps.
enum DriveManager {

    struct InternalStorageInfo: Equatable {
        var totalBytes: Int64 = 0
        var freeBytes: Int64 = 0
        var usedBytes: Int64 { max(0, totalBytes - freeBytes) }
        var usedFraction: Double {
            guard totalBytes > 0 else { return 0 }
            return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
        }
    }

    static func internalStorage() -> InternalStorageInfo {
        let rootURL = URL(fileURLWithPath: "/")
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]
        if let vals = try? rootURL.resourceValues(forKeys: keys) {
            let total = Int64(vals.volumeTotalCapacity ?? 0)
            let free = vals.volumeAvailableCapacityForImportantUsage
                ?? Int64(vals.volumeAvailableCapacity ?? 0)
            return InternalStorageInfo(totalBytes: total, freeBytes: free)
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/") {
            let total = (attrs[.systemSize] as? NSNumber)?.int64Value ?? 0
            let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
            return InternalStorageInfo(totalBytes: total, freeBytes: free)
        }
        return InternalStorageInfo()
    }

    /// Returns all mounted writable external/expansion volumes (USB drives, SSDs, HDDs, SD cards).
    static func discoverExternalDrives() -> [ExternalDrive] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeUUIDStringKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsReadOnlyKey,
            .volumeIsLocalKey,
            .volumeIsBrowsableKey
        ]
        guard let urls = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            return []
        }

        var drives: [ExternalDrive] = []
        for url in urls {
            let path = url.path
            if path == "/" || path.hasPrefix("/System/Volumes/") { continue }
            guard path.hasPrefix("/Volumes/") else { continue }
            guard let vals = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if vals.volumeIsReadOnly == true { continue }
            if vals.volumeIsInternal == true { continue }
            if vals.volumeIsLocal == false { continue }
            guard fm.isWritableFile(atPath: path) else { continue }

            let total = Int64(vals.volumeTotalCapacity ?? 0)
            // Skip tiny boot/EFI/recovery/VM partitions under 4 GB
            if total < 4 * 1024 * 1024 * 1024 { continue }

            let free = vals.volumeAvailableCapacityForImportantUsage
                ?? Int64(vals.volumeAvailableCapacity ?? 0)
            let name = vals.volumeName ?? url.lastPathComponent
            let uuid = vals.volumeUUIDString ?? path
            let isRemovable = vals.volumeIsRemovable ?? false
            let hint = isRemovable ? "SD / Removable" : "External USB"

            drives.append(ExternalDrive(
                uuid: uuid,
                name: name,
                mountPath: path,
                totalBytes: total,
                freeBytes: free,
                isRemovable: isRemovable,
                isExternal: true,
                protocolHint: hint,
                isConnected: true
            ))
        }

        // Largest free capacity first
        return drives.sorted { $0.freeBytes > $1.freeBytes }
    }

    static func volumeRoot(for path: String) -> String {
        let comps = path.split(separator: "/")
        if comps.count >= 2 && comps[0] == "Volumes" {
            return "/Volumes/\(comps[1])"
        }
        return "/"
    }

    static func isExternalPath(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/") && volumeRoot(for: path) != "/"
    }

    static func isVolumeMounted(for path: String) -> Bool {
        let root = volumeRoot(for: path)
        if root == "/" { return true }
        return FileManager.default.fileExists(atPath: root)
    }

    // MARK: - iCloud Detection

    static func isICloudDesktopEnabled() -> Bool {
        let defaults = UserDefaults(suiteName: "com.apple.finder")
        return defaults?.bool(forKey: "FXICloudDriveDesktop") ?? false
    }

    static func isICloudDocumentsEnabled() -> Bool {
        let defaults = UserDefaults(suiteName: "com.apple.finder")
        return defaults?.bool(forKey: "FXICloudDriveDocuments") ?? false
    }

    // MARK: - Preset Folder Inspection

    static func inspectPresetFolders(stagedFiles: [StagedFileRecord], computeSizes: Bool = true) -> [PresetFolderSnapshot] {
        let fm = FileManager.default
        let icloudDesktop = isICloudDesktopEnabled()
        let icloudDocs = isICloudDocumentsEnabled()

        return PresetFolderKind.allCases.map { kind in
            let localPath = kind.localPath
            let isICloud = (kind == .desktop && icloudDesktop) || (kind == .documents && icloudDocs)

            if let dest = try? fm.destinationOfSymbolicLink(atPath: localPath) {
                let resolved = dest.hasPrefix("/")
                    ? dest
                    : ((localPath as NSString).deletingLastPathComponent as NSString).appendingPathComponent(dest)

                if let staged = stagedFiles.first(where: { $0.symlinkPath == localPath }) {
                    let drive = volumeRoot(for: staged.coldPath)
                    let dName = (drive as NSString).lastPathComponent
                    let sz = computeSizes ? ArchiveTransfer.allocatedBytes(at: staged.nvmePath) : 0
                    return PresetFolderSnapshot(
                        kind: kind,
                        localPath: localPath,
                        location: .boostedOnSSD(driveName: dName, externalPath: staged.coldPath),
                        sizeBytes: sz,
                        isICloudSynced: false,
                        exists: true
                    )
                }

                if isExternalPath(resolved) {
                    let drive = volumeRoot(for: resolved)
                    let dName = (drive as NSString).lastPathComponent
                    let exists = fm.fileExists(atPath: resolved)
                    return PresetFolderSnapshot(
                        kind: kind,
                        localPath: localPath,
                        location: .onExternalDrive(driveName: dName, drivePath: drive, externalPath: resolved),
                        sizeBytes: (exists && computeSizes) ? fastShallowOrCachedSize(at: resolved) : 0,
                        isICloudSynced: false,
                        exists: exists
                    )
                }
            }

            let exists = fm.fileExists(atPath: localPath)
            let size = (exists && computeSizes) ? ArchiveTransfer.allocatedBytes(at: localPath) : 0
            return PresetFolderSnapshot(
                kind: kind,
                localPath: localPath,
                location: exists ? .onMac : .missing,
                sizeBytes: size,
                isICloudSynced: isICloud,
                exists: exists
            )
        }
    }

    /// Fast non-stalling size lookup for external folders (caches results in memory to avoid thrashing HDDs).
    private static let sizeCacheLock = NSLock()
    private static var sizeCache: [String: (bytes: Int64, ts: Date)] = [:]

    static func fastShallowOrCachedSize(at path: String, maxAge: TimeInterval = 300) -> Int64 {
        sizeCacheLock.lock()
        if let entry = sizeCache[path], Date().timeIntervalSince(entry.ts) < maxAge {
            sizeCacheLock.unlock()
            return entry.bytes
        }
        sizeCacheLock.unlock()

        // For paths on NVMe, compute immediately; for external paths, compute once and cache for 5 min
        let bytes = ArchiveTransfer.allocatedBytes(at: path)
        sizeCacheLock.lock()
        sizeCache[path] = (bytes, Date())
        sizeCacheLock.unlock()
        return bytes
    }

    static func invalidateSizeCache(for path: String? = nil) {
        sizeCacheLock.lock()
        if let path {
            sizeCache.removeValue(forKey: path)
        } else {
            sizeCache.removeAll()
        }
        sizeCacheLock.unlock()
    }

    // MARK: - Auto-Discover Existing Offloaded Folders Across ALL Connected Drives

    static func discoverOffloadedFolders(existing: [ManagedFolder], appDataPaths: Set<String> = []) -> [ManagedFolder] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fm = FileManager.default
        var byLocalPath: [String: ManagedFolder] = [:]

        // Start with explicitly configured folders that still exist as symlinks to external volumes
        for folder in existing {
            if let dest = try? fm.destinationOfSymbolicLink(atPath: folder.localPath),
               isExternalPath(dest) || dest.contains("/Application Support/AppStage/Files/") {
                byLocalPath[folder.localPath] = folder
            }
        }

        // Scan common roots for existing symlinks pointing to ANY mounted /Volumes/<drive>/...
        // (covers extra, extra2, and any additional SD cards / external SSDs!)
        let scanRoots: [(dir: String, category: String)] = [
            (home, "Home"),
            ("\(home)/Movies", "Media"),
            ("\(home)/Projects", "Projects"),
            ("\(home)/Library/Application Support", "App Data"),
            ("\(home)/Library/Developer/CoreSimulator", "Developer")
        ]

        let presetByPath = Dictionary(uniqueKeysWithValues: PresetFolderKind.allCases.map { ($0.localPath, $0) })

        for (root, cat) in scanRoots {
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for name in items.sorted() {
                // Skip dotfiles in home dir (dev caches) and skip app data dirs already managed by an app entry
                if cat == "Home" && name.hasPrefix(".") { continue }
                let full = "\(root)/\(name)"
                if appDataPaths.contains(full) { continue }
                if byLocalPath[full] != nil { continue }
                guard let dest = try? fm.destinationOfSymbolicLink(atPath: full) else { continue }
                let resolved = dest.hasPrefix("/")
                    ? dest
                    : (root as NSString).appendingPathComponent(dest)
                guard isExternalPath(resolved) else { continue }
                // Skip stale broken symlinks pointing to long-gone volumes that don't exist
                let drivePath = volumeRoot(for: resolved)
                guard fm.fileExists(atPath: drivePath) else { continue }
                let preset = presetByPath[full]
                let resolvedCategory: String
                if preset != nil {
                    resolvedCategory = "Mac Folder"
                } else if cat == "Home" {
                    resolvedCategory = (name == "go") ? "Developer" : "Repos"
                } else {
                    resolvedCategory = cat
                }
                let folder = ManagedFolder(
                    name: preset?.title ?? name,
                    localPath: full,
                    externalPath: resolved,
                    drivePath: drivePath,
                    presetKind: preset,
                    category: resolvedCategory,
                    estimatedBytes: 0,
                    addedAt: Date()
                )
                byLocalPath[full] = folder
            }
        }

        return Array(byLocalPath.values).sorted { lhs, rhs in
            if (lhs.presetKind != nil) != (rhs.presetKind != nil) {
                return lhs.presetKind != nil
            }
            if lhs.driveName != rhs.driveName {
                return lhs.driveName.localizedCaseInsensitiveCompare(rhs.driveName) == .orderedAscending
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    // MARK: - Scan Movable Apps on Mac SSD

    static func scanMovableMacApps(managedFileNames: Set<String>) -> [InstalledAppInfo] {
        let fm = FileManager.default
        let appsDir = "/Applications"
        guard let entries = try? fm.contentsOfDirectory(atPath: appsDir) else { return [] }
        let home = fm.homeDirectoryForCurrentUser.path

        var results: [InstalledAppInfo] = []
        for entry in entries.sorted() {
            guard entry.hasSuffix(".app") else { continue }
            if entry == "AppStage.app" { continue }
            if managedFileNames.contains(entry) { continue }

            let fullPath = "\(appsDir)/\(entry)"
            // Skip symlinks or stubs
            if (try? fm.destinationOfSymbolicLink(atPath: fullPath)) != nil { continue }
            let plistPath = "\(fullPath)/Contents/Info.plist"
            guard let info = NSDictionary(contentsOfFile: plistPath) else { continue }
            if (info["AppStageStub"] as? Bool) == true { continue }

            let bid = (info["CFBundleIdentifier"] as? String) ?? ""
            // Protect Apple built-in / App Store system apps & Xcode
            if bid.hasPrefix("com.apple.") && bid != "com.apple.dt.Xcode" { continue }
            if entry == "Safari.app" { continue }

            let displayName = String(entry.dropLast(4))
            let size = ArchiveTransfer.allocatedBytes(at: fullPath)

            // Detect matching Application Support data dir (non-symlinked, on Mac SSD)
            var dataPaths: [String] = []
            let candidates = [
                "\(home)/Library/Application Support/\(displayName)",
                "\(home)/Library/Application Support/\(displayName.lowercased())",
                "\(home)/Library/Application Support/\(bid)"
            ]
            var seen = Set<String>()
            for c in candidates where !c.hasSuffix("/") {
                if seen.contains(c) { continue }
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: c, isDirectory: &isDir),
                   isDir.boolValue,
                   (try? fm.destinationOfSymbolicLink(atPath: c)) == nil {
                    seen.insert(c)
                    dataPaths.append(c)
                }
            }

            results.append(InstalledAppInfo(
                name: displayName,
                appFileName: entry,
                bundleIdentifier: bid.isEmpty ? "com.unknown.\(displayName.lowercased())" : bid,
                path: fullPath,
                sizeBytes: size,
                detectedDataPaths: dataPaths
            ))
        }

        return results.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    // MARK: - Sequential Drive Speed Test

    static func benchmarkDrive(at drivePath: String) -> DriveSpeedResult? {
        let testFile = "\(drivePath)/.appstage_speedtest_\(UUID().uuidString.prefix(6))"
        let blockSize = 4 * 1024 * 1024 // 4 MB
        let blockCount = 32             // 128 MB total
        let totalBytes = Double(blockSize * blockCount)

        let buf = UnsafeMutableRawPointer.allocate(byteCount: blockSize, alignment: 4096)
        defer {
            buf.deallocate()
            unlink(testFile)
        }
        memset(buf, 0x5A, blockSize)

        // Uncached sequential write
        let wFD = Darwin.open(testFile, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard wFD >= 0 else { return nil }
        _ = fcntl(wFD, F_NOCACHE, 1)
        let t0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<blockCount {
            if Darwin.write(wFD, buf, blockSize) != blockSize {
                Darwin.close(wFD)
                return nil
            }
        }
        Darwin.close(wFD)
        let t1 = CFAbsoluteTimeGetCurrent()

        // Uncached sequential read
        let rFD = Darwin.open(testFile, O_RDONLY)
        guard rFD >= 0 else { return nil }
        _ = fcntl(rFD, F_NOCACHE, 1)
        _ = fcntl(rFD, F_RDAHEAD, 1)
        let t2 = CFAbsoluteTimeGetCurrent()
        var remain = blockSize * blockCount
        while remain > 0 {
            let n = Darwin.read(rFD, buf, min(blockSize, remain))
            if n <= 0 { break }
            remain -= n
        }
        Darwin.close(rFD)
        let t3 = CFAbsoluteTimeGetCurrent()

        let writeSpeed = (totalBytes / max(0.05, t1 - t0)) / 1_000_000.0
        let readSpeed = (totalBytes / max(0.05, t3 - t2)) / 1_000_000.0
        return DriveSpeedResult(
            drivePath: drivePath,
            writeMBPerSec: writeSpeed,
            readMBPerSec: readSpeed,
            testedAt: Date()
        )
    }
}
