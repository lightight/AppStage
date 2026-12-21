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
        let appDataPathsLower = Set(appDataPaths.map { $0.lowercased() })
        let skipNames: Set<String> = [".", "..", ".Trash", ".git", "node_modules", ".venv", "venv", "__pycache__"]

        func isDirectoryNotSymlink(_ path: String) -> Bool {
            var st = stat()
            guard lstat(path, &st) == 0 else { return false }
            return (st.st_mode & S_IFMT) == S_IFDIR
        }

        func registerIfExternalSymlink(full: String, parentDir: String, name: String, category: String, displayNameOverride: String? = nil) {
            if appDataPathsLower.contains(full.lowercased()) { return }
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

    // MARK: - Canonical App Data Discovery (APFS Case-Insensitive Safe)

    struct FileIdentity: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    static func fileIdentity(at path: String) -> FileIdentity? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return FileIdentity(dev: st.st_dev, ino: st.st_ino)
    }

    /// Verifies `path` is a real, writable, non-symlink directory and returns its true on-disk canonical path + inode.
    static func canonicalRealDirectory(at path: String) -> (canonicalPath: String, identity: FileIdentity)? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return nil }

        let fm = FileManager.default
        let url = URL(fileURLWithPath: path)
        let canonical = (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
            ?? (path as NSString).standardizingPath
        let parent = (canonical as NSString).deletingLastPathComponent
        guard fm.isWritableFile(atPath: canonical), fm.isWritableFile(atPath: parent) else { return nil }

        return (canonical, FileIdentity(dev: st.st_dev, ino: st.st_ino))
    }

    /// Discovers real local Mac SSD data folders belonging to an app across Application Support
    /// (including vendor-nested folders), Caches, WebKit, HTTPStorages, Logs, ~/Library/<App>,
    /// sandboxed Containers data subdirs (staged in-place), and exact ~/.<app> config dotdirs.
    /// Deduplicates by both inode (dev, ino) and case-insensitive canonical path so case-insensitive
    /// APFS volumes never register the same folder twice.
    static func discoverAppDataDirectories(
        appName: String,
        bundleName: String? = nil,
        bundleDisplayName: String? = nil,
        bundleIdentifier: String,
        existingManagedPaths: Set<String> = [],
        computeSizes: Bool = true
    ) -> [DetectedAppDataDir] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let libraryDir = "\(home)/Library"

        // Protected folders that must never be moved or symlinked
        let protectedLowerPaths: Set<String> = [
            "\(libraryDir)/application support/appstage",
            "\(libraryDir)/preferences",
            "\(libraryDir)/keychains",
            "\(libraryDir)/cookies"
        ]

        var seenIdentities = Set<FileIdentity>()
        var seenLowerPaths = protectedLowerPaths

        for existing in existingManagedPaths {
            let norm = (existing as NSString).standardizingPath
            seenLowerPaths.insert(norm.lowercased())
            if let fid = fileIdentity(at: norm) {
                seenIdentities.insert(fid)
            }
        }

        // Build exact matching token sets (never loose substring matching)
        let genericStopWords: Set<String> = [
            "app", "client", "mac", "macos", "desktop", "helper", "agent", "service",
            "player", "studio", "beta", "alpha", "pro", "lite", "free", "core", "data",
            "cache", "caches", "config", "cloud", "sync", "files", "drive", "code",
            "chat", "notes", "music", "video", "browser", "launcher", "viewer", "editor",
            "reader", "manager", "updater", "installer", "uninstaller", "apple", "system",
            "library", "application", "support", "containers", "preferences", "logs"
        ]

        let rawPrimaryNames = [appName, bundleName ?? "", bundleDisplayName ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var primaryLower = Set<String>()
        var expandedNameTokensLower = Set<String>()

        func addVariants(for raw: String, isPrimary: Bool) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let low = trimmed.lowercased()
            if isPrimary { primaryLower.insert(low) }
            expandedNameTokensLower.insert(low)

            // Spaceless and hyphenated variants (e.g. "Brave Browser" -> "brave-browser", "bravebrowser"; "Modrinth App" -> "modrinthapp")
            if trimmed.contains(" ") {
                let noSpaces = trimmed.replacingOccurrences(of: " ", with: "").lowercased()
                let hyphenated = trimmed.replacingOccurrences(of: " ", with: "-").lowercased()
                let underscored = trimmed.replacingOccurrences(of: " ", with: "_").lowercased()
                if noSpaces.count >= 4 && !genericStopWords.contains(noSpaces) {
                    expandedNameTokensLower.insert(noSpaces)
                }
                if hyphenated.count >= 4 && !genericStopWords.contains(hyphenated) {
                    expandedNameTokensLower.insert(hyphenated)
                }
                if underscored.count >= 4 && !genericStopWords.contains(underscored) {
                    expandedNameTokensLower.insert(underscored)
                }
            }

            // Strip common trailing edition/version tags like " (Beta)", " v2", " 20" if base name is specific enough
            let stripped = trimmed
                .replacingOccurrences(of: #"\s*\((Beta|Alpha|Canary|Nightly|Preview)\)$"#, with: "", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\s+(v?\d+(\.\d+)*|Beta|Alpha|Desktop|App)$"#, with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty && stripped.lowercased() != low {
                let sLow = stripped.lowercased()
                if sLow.count >= 4 && !genericStopWords.contains(sLow) {
                    expandedNameTokensLower.insert(sLow)
                    if stripped.contains(" ") {
                        let sNoSpace = stripped.replacingOccurrences(of: " ", with: "").lowercased()
                        let sHyphen = stripped.replacingOccurrences(of: " ", with: "-").lowercased()
                        if sNoSpace.count >= 4 && !genericStopWords.contains(sNoSpace) { expandedNameTokensLower.insert(sNoSpace) }
                        if sHyphen.count >= 4 && !genericStopWords.contains(sHyphen) { expandedNameTokensLower.insert(sHyphen) }
                    }
                }
            }
        }

        for name in rawPrimaryNames {
            addVariants(for: name, isPrimary: true)
        }

        let bidClean = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let bidLower = (!bidClean.isEmpty && !bidClean.hasPrefix("com.unknown.")) ? bidClean.lowercased() : ""

        // Extract reverse-DNS vendor hint (e.g. "brave" from "com.brave.Browser", "kalkman" from "uk.co.kalkman.beamer")
        let vendorHint: String? = {
            guard !bidLower.isEmpty else { return nil }
            let comps = bidLower.split(separator: ".").map(String.init)
            let tlds: Set<String> = ["com", "org", "net", "io", "app", "dev", "co", "uk", "me", "ai", "gg", "tv", "ch", "de", "fr", "jp", "ca", "au", "eu", "info"]
            let genericVendors: Set<String> = ["apple", "todesktop", "electron", "github", "unknown", "local", "macos", "desktop"]
            var idx = 0
            while idx < comps.count - 1 && tlds.contains(comps[idx]) {
                idx += 1
            }
            guard idx < comps.count - 1 else { return nil }
            let candidate = comps[idx]
            guard candidate.count >= 4, !genericVendors.contains(candidate) else { return nil }
            return candidate
        }()

        var results: [DetectedAppDataDir] = []

        func overlapsExisting(_ canonicalLower: String) -> Bool {
            for r in results {
                let existingLower = r.path.lowercased()
                if canonicalLower == existingLower
                    || canonicalLower.hasPrefix(existingLower + "/")
                    || existingLower.hasPrefix(canonicalLower + "/") {
                    return true
                }
            }
            return false
        }

        func tryRegister(
            path: String,
            category: String,
            coldSubfolder: String,
            label: String,
            stageInPlace: Bool,
            requireNonEmpty: Bool = false
        ) {
            guard let info = canonicalRealDirectory(at: path) else { return }
            let lower = info.canonicalPath.lowercased()
            if seenIdentities.contains(info.identity) || seenLowerPaths.contains(lower) { return }
            if overlapsExisting(lower) { return }

            let contents = (try? fm.contentsOfDirectory(atPath: info.canonicalPath)) ?? []
            if requireNonEmpty && contents.isEmpty { return }

            let size: Int64
            if !computeSizes || contents.isEmpty {
                size = 0
            } else {
                size = ArchiveTransfer.allocatedBytes(at: info.canonicalPath)
            }

            seenIdentities.insert(info.identity)
            seenLowerPaths.insert(lower)
            results.append(DetectedAppDataDir(
                path: info.canonicalPath,
                category: category,
                coldSubfolder: coldSubfolder,
                label: label,
                sizeBytes: size,
                stageInPlace: stageInPlace
            ))
        }

        func matchesNameOrBID(_ entry: String, allowNameMatch: Bool = true) -> Bool {
            let low = entry.lowercased()
            if !bidLower.isEmpty && low == bidLower { return true }
            if allowNameMatch && expandedNameTokensLower.contains(low) { return true }
            return false
        }

        // 1. ~/Library/Application Support (top-level + 1-level vendor-nested folders like BraveSoftware/Brave-Browser)
        let appSupportRoot = "\(libraryDir)/Application Support"
        let skipSupportVendors: Set<String> = [
            "appstage", "apple", "clouddocs", "mobilesync", "crashreporter",
            "addressbook", "syncservices", "fileprovider", "knowledge", "icloud",
            "com.apple.sharedfilelist", "com.apple.tcc", "callhistorydb", "dock"
        ]
        if let entries = try? fm.contentsOfDirectory(atPath: appSupportRoot) {
            for entry in entries.sorted() {
                if entry.hasPrefix(".") { continue }
                let low = entry.lowercased()
                if low == "appstage" || low.hasPrefix("com.apple.") && low != bidLower { continue }
                let full = "\(appSupportRoot)/\(entry)"

                if matchesNameOrBID(entry, allowNameMatch: true) {
                    tryRegister(
                        path: full,
                        category: "App Support",
                        coldSubfolder: "AppSupport/\(entry)",
                        label: "\(appName) data",
                        stageInPlace: false
                    )
                } else if !skipSupportVendors.contains(low),
                          let vHint = vendorHint,
                          low.contains(vHint),
                          canonicalRealDirectory(at: full) != nil,
                          let subEntries = try? fm.contentsOfDirectory(atPath: full) {
                    for sub in subEntries.sorted() where !sub.hasPrefix(".") {
                        if matchesNameOrBID(sub, allowNameMatch: true) {
                            tryRegister(
                                path: "\(full)/\(sub)",
                                category: "App Support",
                                coldSubfolder: "AppSupport/\(entry)-\(sub)",
                                label: "\(appName) data",
                                stageInPlace: false
                            )
                        }
                    }
                }
            }
        }

        // 2. ~/Library/Caches
        let cachesRoot = "\(libraryDir)/Caches"
        if let entries = try? fm.contentsOfDirectory(atPath: cachesRoot) {
            for entry in entries.sorted() {
                if entry.hasPrefix(".") { continue }
                let low = entry.lowercased()
                if low.hasPrefix("com.apple.") && low != bidLower { continue }
                if matchesNameOrBID(entry, allowNameMatch: true) {
                    tryRegister(
                        path: "\(cachesRoot)/\(entry)",
                        category: "Caches",
                        coldSubfolder: "AppData/Caches/\(entry)",
                        label: "\(appName) caches",
                        stageInPlace: false
                    )
                }
            }
        }

        // 3. ~/Library/WebKit
        let webKitRoot = "\(libraryDir)/WebKit"
        if let entries = try? fm.contentsOfDirectory(atPath: webKitRoot) {
            for entry in entries.sorted() {
                if entry.hasPrefix(".") { continue }
                let low = entry.lowercased()
                if low.hasPrefix("com.apple.") && low != bidLower { continue }
                if matchesNameOrBID(entry, allowNameMatch: true) {
                    tryRegister(
                        path: "\(webKitRoot)/\(entry)",
                        category: "WebKit",
                        coldSubfolder: "AppData/WebKit/\(entry)",
                        label: "\(appName) WebKit",
                        stageInPlace: false
                    )
                }
            }
        }

        // 4. ~/Library/HTTPStorages (exact bundle identifier match)
        let httpRoot = "\(libraryDir)/HTTPStorages"
        if !bidLower.isEmpty, let entries = try? fm.contentsOfDirectory(atPath: httpRoot) {
            for entry in entries.sorted() {
                if entry.lowercased() == bidLower {
                    tryRegister(
                        path: "\(httpRoot)/\(entry)",
                        category: "HTTP Storage",
                        coldSubfolder: "AppData/HTTPStorages/\(entry)",
                        label: "\(appName) HTTP storage",
                        stageInPlace: false
                    )
                }
            }
        }

        // 5. ~/Library/Logs
        let logsRoot = "\(libraryDir)/Logs"
        if let entries = try? fm.contentsOfDirectory(atPath: logsRoot) {
            for entry in entries.sorted() {
                if entry.hasPrefix(".") { continue }
                if matchesNameOrBID(entry, allowNameMatch: true) {
                    tryRegister(
                        path: "\(logsRoot)/\(entry)",
                        category: "Logs",
                        coldSubfolder: "AppData/Logs/\(entry)",
                        label: "\(appName) logs",
                        stageInPlace: false
                    )
                }
            }
        }

        // 6. Direct ~/Library/<AppName> (e.g. ~/Library/Roblox), strictly guarding all Apple ~/Library folders
        let systemLibraryDirs: Set<String> = [
            "accounts", "application scripts", "application support", "assistant", "audio",
            "autosave information", "biome", "caches", "calendars", "callservices",
            "colorpickers", "colors", "colorsync", "compositions", "containers", "cookies",
            "coredata", "corefollowup", "daemon containers", "developer", "dictionaries",
            "favorites", "fontcollections", "fonts", "frameworks", "frontboard", "gamekit",
            "group containers", "homekit", "httpstorages", "identityservices", "input methods",
            "internet plug-ins", "keyboard", "keyboard layouts", "keyboardservices", "keychains",
            "languagemodeling", "launchagents", "logs", "mail", "maps", "mediastream",
            "messages", "metadata", "mobile documents", "passkit", "pdf services",
            "personalizationportrait", "preferencepanes", "preferences", "printers", "quicklook",
            "receipts", "reminders", "safari", "safarisafebrowsing", "saved application state",
            "screen savers", "screenrecordings", "scripts", "search", "services", "sharing",
            "siri", "sounds", "speech", "spelling", "spotlight", "staging", "suggestions",
            "syncedpreferences", "syncservices", "translation", "trial", "voices", "weather",
            "webkit", "workflows"
        ]
        if let entries = try? fm.contentsOfDirectory(atPath: libraryDir) {
            for entry in entries.sorted() {
                if entry.hasPrefix(".") { continue }
                let low = entry.lowercased()
                guard low.count >= 4, !systemLibraryDirs.contains(low), !genericStopWords.contains(low) else { continue }
                if primaryLower.contains(low) {
                    tryRegister(
                        path: "\(libraryDir)/\(entry)",
                        category: "Library",
                        coldSubfolder: "AppData/Library/\(entry)",
                        label: "\(appName) library data",
                        stageInPlace: false
                    )
                }
            }
        }

        // 7. Sandboxed App Containers (~/Library/Containers/<bundleID>/Data/Library/*)
        // Staged IN-PLACE (stageInPlace = true) so macOS App Sandbox never rejects cross-container symlinks!
        if !bidLower.isEmpty && !bidLower.hasPrefix("com.apple.") {
            let containerLibRoot = "\(libraryDir)/Containers/\(bidClean)/Data/Library"
            if canonicalRealDirectory(at: containerLibRoot) != nil {
                let containerSubdirs: [(sub: String, slugTag: String, desc: String)] = [
                    ("Application Support", "ApplicationSupport", "container data"),
                    ("Caches", "Caches", "container caches"),
                    ("WebKit", "WebKit", "container WebKit"),
                    ("HTTPStorages", "HTTPStorages", "container HTTP storage"),
                    ("Logs", "Logs", "container logs")
                ]
                for item in containerSubdirs {
                    let subPath = "\(containerLibRoot)/\(item.sub)"
                    tryRegister(
                        path: subPath,
                        category: "Container",
                        coldSubfolder: "AppData/Containers/\(bidClean)/\(item.slugTag)",
                        label: "\(appName) \(item.desc)",
                        stageInPlace: true,
                        requireNonEmpty: true
                    )
                }
            }
        }

        // 8. Exact Home dotfiles ~/.<app> (e.g. ~/.cursor), guarding system/toolchain/shell dotdirs
        let protectedDotDirs: Set<String> = [
            "ssh", "gnupg", "aws", "kube", "git", "config", "cache", "local", "npm",
            "yarn", "pnpm", "cargo", "rustup", "bun", "pyenv", "nvm", "rbenv", "conda",
            "docker", "trash", "zsh_sessions", "bash_sessions", "oh-my-zsh", "t3",
            "gemini", "antigravity", "swiftpm", "gradle", "m2", "cocoapods", "android"
        ]
        for primary in primaryLower {
            guard primary.count >= 4,
                  !primary.contains(" "),
                  !protectedDotDirs.contains(primary),
                  !genericStopWords.contains(primary),
                  primary.range(of: #"^[a-z0-9][a-z0-9_-]*$"#, options: .regularExpression) != nil else {
                continue
            }
            let dotPath = "\(home)/.\(primary)"
            tryRegister(
                path: dotPath,
                category: "Home Config",
                coldSubfolder: "AppData/HomeConfig/dot-\(primary)",
                label: "\(appName) config",
                stageInPlace: false
            )
        }

        return results.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    // MARK: - Scan Movable Apps on Mac SSD

    static func inspectMovableMacApp(
        at fullPath: String,
        managedFileNames: Set<String>,
        existingManagedDataPaths: Set<String> = [],
        computeSizes: Bool = true
    ) -> InstalledAppInfo? {
        let entry = (fullPath as NSString).lastPathComponent
        guard entry.hasSuffix(".app"), !entry.hasPrefix(".") else { return nil }
        if entry == "AppStage.app" || entry == "Safari.app" { return nil }
        if managedFileNames.contains(entry) { return nil }

        // Skip symlinks or stubs
        var st = stat()
        guard lstat(fullPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let plistPath = "\(fullPath)/Contents/Info.plist"
        guard let info = NSDictionary(contentsOfFile: plistPath) else { return nil }
        if (info["AppStageStub"] as? Bool) == true { return nil }

        let bid = (info["CFBundleIdentifier"] as? String) ?? ""
        // Protect Apple built-in / App Store system apps (allow Xcode)
        if bid.hasPrefix("com.apple.") && bid != "com.apple.dt.Xcode" { return nil }

        let displayName = String(entry.dropLast(4))
        let bundleName = info["CFBundleName"] as? String
        let bundleDisplayName = info["CFBundleDisplayName"] as? String
        let size = computeSizes ? ArchiveTransfer.allocatedBytes(at: fullPath) : 0
        let resolvedBid = bid.isEmpty ? "com.unknown.\(displayName.lowercased())" : bid

        let dataDirs = discoverAppDataDirectories(
            appName: displayName,
            bundleName: bundleName,
            bundleDisplayName: bundleDisplayName,
            bundleIdentifier: resolvedBid,
            existingManagedPaths: existingManagedDataPaths,
            computeSizes: computeSizes
        )

        return InstalledAppInfo(
            name: displayName,
            appFileName: entry,
            bundleIdentifier: resolvedBid,
            bundleName: bundleName,
            path: fullPath,
            sizeBytes: size,
            detectedDataDirs: dataDirs
        )
    }

    static func scanMovableMacApps(
        managedFileNames: Set<String>,
        existingManagedDataPaths: Set<String> = []
    ) -> [InstalledAppInfo] {
        let fm = FileManager.default
        let appsDir = "/Applications"
        guard let entries = try? fm.contentsOfDirectory(atPath: appsDir) else { return [] }

        var results: [InstalledAppInfo] = []
        for entry in entries.sorted() {
            guard entry.hasSuffix(".app"), !entry.hasPrefix(".") else { continue }
            let fullPath = "\(appsDir)/\(entry)"
            if let info = inspectMovableMacApp(
                at: fullPath,
                managedFileNames: managedFileNames,
                existingManagedDataPaths: existingManagedDataPaths,
                computeSizes: true
            ) {
                results.append(info)
            }
        }

        return results.sorted { $0.totalBytes > $1.totalBytes }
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
