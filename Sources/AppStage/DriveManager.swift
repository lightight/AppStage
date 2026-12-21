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

    /// Returns real available capacity in bytes without falling for macOS returning `Optional(0)`
    /// from `volumeAvailableCapacityForImportantUsageKey` on freshly mounted external APFS volumes
    /// before CacheDelete has indexed the volume.
    private static func accurateFreeBytes(at path: String, vals: URLResourceValues?) -> Int64 {
        let important = vals?.volumeAvailableCapacityForImportantUsage ?? 0
        let standard = Int64(vals?.volumeAvailableCapacity ?? 0)

        var sfsFree: Int64 = 0
        var sfs = statfs()
        if statfs(path, &sfs) == 0 {
            sfsFree = Int64(sfs.f_bavail) * Int64(sfs.f_bsize)
        }

        var fsAttrFree: Int64 = 0
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path),
           let n = attrs[.systemFreeSize] as? NSNumber {
            fsAttrFree = n.int64Value
        }

        // Prefer important-usage when valid (>0) so purgeable APFS space is included,
        // but never let a bogus 0 override real free space from volumeAvailableCapacity / statfs.
        let baseline = max(standard, max(sfsFree, fsAttrFree))
        return important > 0 ? max(important, baseline) : baseline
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
            let free = accurateFreeBytes(at: "/", vals: vals)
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
            var freshURL = url
            freshURL.removeAllCachedResourceValues()
            guard let vals = try? freshURL.resourceValues(forKeys: Set(keys)) else { continue }
            if vals.volumeIsReadOnly == true { continue }
            if vals.volumeIsInternal == true { continue }
            if vals.volumeIsLocal == false { continue }
            guard fm.isWritableFile(atPath: path) else { continue }

            let total = Int64(vals.volumeTotalCapacity ?? 0)
            // Skip tiny boot/EFI/recovery/VM partitions under 4 GB
            if total < 4 * 1024 * 1024 * 1024 { continue }

            let free = accurateFreeBytes(at: path, vals: vals)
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
                    let size: Int64
                    if !exists {
                        size = 0
                    } else if computeSizes {
                        size = fastShallowOrCachedSize(at: resolved)
                    } else {
                        size = cachedSize(for: resolved) ?? 0
                    }
                    return PresetFolderSnapshot(
                        kind: kind,
                        localPath: localPath,
                        location: .onExternalDrive(driveName: dName, drivePath: drive, externalPath: resolved),
                        sizeBytes: size,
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

    /// Persistent disk-backed size cache for external folders (avoids thrashing USB HDDs/SD cards across launches).
    private struct DiskSizeCacheEntry: Codable {
        var bytes: Int64
        var updatedAt: Date
    }

    private static let sizeCacheLock = NSLock()
    private static var sizeCacheLoaded = false
    private static var sizeCache: [String: DiskSizeCacheEntry] = [:]

    private static var sizeCacheURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: "\(home)/Library/Application Support/AppStage/folder_sizes.json")
    }

    private static func loadSizeCacheLocked() {
        guard !sizeCacheLoaded else { return }
        sizeCacheLoaded = true
        if let data = try? Data(contentsOf: sizeCacheURL),
           let decoded = try? JSONDecoder().decode([String: DiskSizeCacheEntry].self, from: data) {
            sizeCache = decoded
        }
    }

    static func cachedSize(for path: String) -> Int64? {
        sizeCacheLock.lock()
        loadSizeCacheLocked()
        let val = sizeCache[path]?.bytes
        sizeCacheLock.unlock()
        return val
    }

    static func isSizeFresh(for path: String, maxAge: TimeInterval = 1800) -> Bool {
        sizeCacheLock.lock()
        loadSizeCacheLocked()
        defer { sizeCacheLock.unlock() }
        guard let entry = sizeCache[path] else { return false }
        return Date().timeIntervalSince(entry.updatedAt) < maxAge
    }

    static func storeCachedSize(_ bytes: Int64, for path: String, persist: Bool = false) {
        sizeCacheLock.lock()
        loadSizeCacheLocked()
        sizeCache[path] = DiskSizeCacheEntry(bytes: bytes, updatedAt: Date())
        let snapshot = persist ? sizeCache : nil
        sizeCacheLock.unlock()
        if let snapshot {
            writeSizeCache(snapshot)
        }
    }

    static func persistSizeCache() {
        sizeCacheLock.lock()
        loadSizeCacheLocked()
        let snapshot = sizeCache
        sizeCacheLock.unlock()
        writeSizeCache(snapshot)
    }

    private static func writeSizeCache(_ snapshot: [String: DiskSizeCacheEntry]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let data = try? enc.encode(snapshot) {
            try? FileManager.default.createDirectory(at: sizeCacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: sizeCacheURL, options: .atomic)
        }
    }

    static func fastShallowOrCachedSize(at path: String, maxAge: TimeInterval = 1800) -> Int64 {
        sizeCacheLock.lock()
        loadSizeCacheLocked()
        if let entry = sizeCache[path], Date().timeIntervalSince(entry.updatedAt) < maxAge {
            sizeCacheLock.unlock()
            return entry.bytes
        }
        sizeCacheLock.unlock()

        let bytes = ArchiveTransfer.allocatedBytes(at: path)
        storeCachedSize(bytes, for: path, persist: true)
        return bytes
    }

    static func invalidateSizeCache(for path: String? = nil) {
        sizeCacheLock.lock()
        loadSizeCacheLocked()
        if let path {
            sizeCache.removeValue(forKey: path)
        } else {
            sizeCache.removeAll()
        }
        let snapshot = sizeCache
        sizeCacheLock.unlock()
        writeSizeCache(snapshot)
    }

    // MARK: - Auto-Discover Existing Offloaded Folders Across ALL Connected Drives

    static func discoverOffloadedFolders(existing: [ManagedFolder], appDataPaths: Set<String> = []) -> [ManagedFolder] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fm = FileManager.default
        var byLocalPath: [String: ManagedFolder] = [:]

        // Start with explicitly configured folders that still exist as symlinks to external volumes
        for var folder in existing {
            if let dest = try? fm.destinationOfSymbolicLink(atPath: folder.localPath),
               isExternalPath(dest) || dest.contains("/Application Support/AppStage/Files/") {
                if let cached = cachedSize(for: folder.externalPath), cached > 0 {
                    folder.estimatedBytes = cached
                }
                byLocalPath[folder.localPath] = folder
            }
        }

        let presetByPath = Dictionary(uniqueKeysWithValues: PresetFolderKind.allCases.map { ($0.localPath, $0) })
        let skipNames: Set<String> = [".", "..", ".Trash", ".git", "node_modules", ".venv", "venv", "__pycache__"]

        func isDirectoryNotSymlink(_ path: String) -> Bool {
            var st = stat()
            guard lstat(path, &st) == 0 else { return false }
            return (st.st_mode & S_IFMT) == S_IFDIR
        }

        func registerIfExternalSymlink(full: String, parentDir: String, name: String, category: String, displayNameOverride: String? = nil) {
            if appDataPaths.contains(full) { return }
            if byLocalPath[full] != nil { return }
            guard let dest = try? fm.destinationOfSymbolicLink(atPath: full) else { return }
            let resolved = dest.hasPrefix("/")
                ? dest
                : (parentDir as NSString).appendingPathComponent(dest)
            guard isExternalPath(resolved) else { return }
            let drivePath = volumeRoot(for: resolved)
            guard fm.fileExists(atPath: drivePath), fm.fileExists(atPath: resolved) else { return }

            let preset = presetByPath[full]
            let resolvedCategory: String
            if preset != nil {
                resolvedCategory = "Mac Folder"
            } else {
                resolvedCategory = category
            }
            let displayName = preset?.title ?? displayNameOverride ?? name
            let cachedBytes = cachedSize(for: resolved) ?? 0
            let folder = ManagedFolder(
                name: displayName,
                localPath: full,
                externalPath: resolved,
                drivePath: drivePath,
                presetKind: preset,
                category: resolvedCategory,
                estimatedBytes: cachedBytes,
                addedAt: Date()
            )
            byLocalPath[full] = folder
        }

        // 1. Scan top-level Home directory (including dotfiles like ~/.bun, ~/.cargo, ~/.claude, ~/.codex)
        var homeDotDirs: [String] = []
        if let homeItems = try? fm.contentsOfDirectory(atPath: home) {
            for name in homeItems.sorted() {
                if skipNames.contains(name) { continue }
                let full = "\(home)/\(name)"
                if (try? fm.destinationOfSymbolicLink(atPath: full)) != nil {
                    let cat: String
                    if name.hasPrefix(".") || name == "go" {
                        cat = "Dev & Caches"
                    } else {
                        cat = "Repos"
                    }
                    registerIfExternalSymlink(full: full, parentDir: home, name: name, category: cat)
                } else if name.hasPrefix(".") && isDirectoryNotSymlink(full) {
                    homeDotDirs.append(full)
                }
            }
        }

        // 2. Scan curated standard, project, media, app support, caches & developer roots (never descending into symlinks)
        let directRoots: [(dir: String, category: String, scanOneLevelDeeper: Bool)] = [
            ("\(home)/Desktop", "Desktop", false),
            ("\(home)/Documents", "Documents", false),
            ("\(home)/Downloads", "Downloads", false),
            ("\(home)/Movies", "Media", false),
            ("\(home)/Music", "Media", false),
            ("\(home)/Pictures", "Media", false),
            ("\(home)/Projects", "Projects", false),
            ("\(home)/Library/Application Support", "App Data", true),
            ("\(home)/Library/Caches", "Caches", false),
            ("\(home)/Library/Developer/CoreSimulator", "Developer", false),
            ("\(home)/Library/Developer/Xcode", "Developer", false)
        ]

        for (root, cat, deeper) in directRoots {
            guard isDirectoryNotSymlink(root) else { continue }
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for name in items.sorted() {
                if skipNames.contains(name) { continue }
                let full = "\(root)/\(name)"
                if (try? fm.destinationOfSymbolicLink(atPath: full)) != nil {
                    registerIfExternalSymlink(full: full, parentDir: root, name: name, category: cat)
                } else if deeper && isDirectoryNotSymlink(full) {
                    if let subItems = try? fm.contentsOfDirectory(atPath: full) {
                        for sub in subItems.sorted() {
                            if skipNames.contains(sub) { continue }
                            let subFull = "\(full)/\(sub)"
                            registerIfExternalSymlink(
                                full: subFull,
                                parentDir: full,
                                name: sub,
                                category: cat,
                                displayNameOverride: "\(name)/\(sub)"
                            )
                        }
                    }
                }
            }
        }

        // 3. Scan up to 2 levels inside non-symlink dotdirs under ~ (catches ~/.cache/*, ~/.npm/_cacache, ~/.ollama/models, ~/.local/share/*, ~/.t3/*, ~/.grok/*, ~/.gemini/*)
        let genericSubNames: Set<String> = ["cache", "_cacache", "models", "tools", "downloads", "sessions", "backups", "worktrees", "data", "share"]
        func scanDotDir(_ dir: String, depth: Int, rootTag: String) {
            guard depth <= 2, isDirectoryNotSymlink(dir) else { return }
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return }
            // Avoid scanning huge non-config directories if a dotdir happens to hold thousands of entries
            if items.count > 250 { return }
            for name in items.sorted() {
                if skipNames.contains(name) { continue }
                let full = "\(dir)/\(name)"
                if (try? fm.destinationOfSymbolicLink(atPath: full)) != nil {
                    let parentName = (dir as NSString).lastPathComponent
                    let isCache = dir.contains("/.cache") || dir.contains("/.npm") || name.localizedCaseInsensitiveContains("cache")
                    let cat = isCache ? "Caches" : "Dev & Tools"
                    let display: String
                    if genericSubNames.contains(name.lowercased()) {
                        let cleanParent = parentName.hasPrefix(".") ? String(parentName.dropFirst()) : parentName
                        display = "\(cleanParent)/\(name)"
                    } else if rootTag == ".t3" && parentName == "scratch" {
                        display = "t3/\(name)"
                    } else {
                        display = name
                    }
                    registerIfExternalSymlink(full: full, parentDir: dir, name: name, category: cat, displayNameOverride: display)
                } else if depth < 2 && isDirectoryNotSymlink(full) {
                    scanDotDir(full, depth: depth + 1, rootTag: rootTag)
                }
            }
        }

        for dotDir in homeDotDirs {
            let tag = (dotDir as NSString).lastPathComponent
            scanDotDir(dotDir, depth: 0, rootTag: tag)
        }

        return Array(byLocalPath.values).sorted { lhs, rhs in
            if (lhs.presetKind != nil) != (rhs.presetKind != nil) {
                return lhs.presetKind != nil
            }
            if lhs.driveName != rhs.driveName {
                return lhs.driveName.localizedCaseInsensitiveCompare(rhs.driveName) == .orderedAscending
            }
            if lhs.estimatedBytes != rhs.estimatedBytes {
                return lhs.estimatedBytes > rhs.estimatedBytes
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
