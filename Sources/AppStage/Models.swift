import Foundation

// MARK: - External Drives & Settings

struct ExternalDrive: Identifiable, Hashable {
    var id: String { mountPath }
    var uuid: String
    var name: String
    var mountPath: String
    var totalBytes: Int64
    var freeBytes: Int64
    var isRemovable: Bool
    var isExternal: Bool
    var protocolHint: String
    var isConnected: Bool = true

    var usedBytes: Int64 { max(0, totalBytes - freeBytes) }
    var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }
}

struct SavedDriveRecord: Codable, Hashable, Identifiable {
    var id: String { mountPath }
    var uuid: String
    var name: String
    var mountPath: String
    var totalBytes: Int64
    var protocolHint: String
    var isEnabled: Bool
}

enum DrivePlacementPolicy: String, Codable, CaseIterable, Identifiable {
    case defaultDrive = "default"
    case autoMostFree = "autoMostFree"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .defaultDrive: return "Use Default Drive"
        case .autoMostFree: return "Auto (Most Free Space)"
        }
    }

    var subtitle: String {
        switch self {
        case .defaultDrive: return "New moves go to your selected default drive unless you pick another"
        case .autoMostFree: return "Automatically picks whichever active expansion drive has the most free space"
        }
    }
}

enum CompressionMode: String, Codable, CaseIterable, Identifiable {
    case balanced = "lzfse"
    case ultraFast = "lz4"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .balanced: return "Balanced (LZFSE)"
        case .ultraFast: return "Ultra Fast (LZ4)"
        }
    }

    var subtitle: String {
        switch self {
        case .balanced: return "Smaller archives & fastest launch on USB drives and SD cards"
        case .ultraFast: return "Minimal CPU usage, best for Thunderbolt NVMe drives"
        }
    }
}

// MARK: - Preset & Custom Folders

enum PresetFolderKind: String, Codable, CaseIterable, Identifiable {
    case downloads
    case documents
    case pictures
    case movies
    case music
    case desktop
    case projects

    var id: String { rawValue }

    var title: String {
        switch self {
        case .downloads: return "Downloads"
        case .documents: return "Documents"
        case .pictures: return "Pictures"
        case .movies: return "Movies"
        case .music: return "Music"
        case .desktop: return "Desktop"
        case .projects: return "Projects"
        }
    }

    var subtitle: String {
        switch self {
        case .downloads: return "Installers, archives, and browser downloads"
        case .documents: return "Work files, PDFs, and personal documents"
        case .pictures: return "Photos library, screenshots, and images"
        case .movies: return "Videos, recordings, and media projects"
        case .music: return "Music libraries and audio files"
        case .desktop: return "Files and screenshots kept on Desktop"
        case .projects: return "Code repositories and local projects"
        }
    }

    var symbolName: String {
        switch self {
        case .downloads: return "arrow.down.circle.fill"
        case .documents: return "doc.text.fill"
        case .pictures: return "photo.fill"
        case .movies: return "film.fill"
        case .music: return "music.note"
        case .desktop: return "menubar.dock.rectangle"
        case .projects: return "hammer.fill"
        }
    }

    var tintName: String {
        switch self {
        case .downloads: return "blue"
        case .documents: return "indigo"
        case .pictures: return "pink"
        case .movies: return "purple"
        case .music: return "red"
        case .desktop: return "teal"
        case .projects: return "orange"
        }
    }

    var relativeHomePath: String {
        switch self {
        case .downloads: return "Downloads"
        case .documents: return "Documents"
        case .pictures: return "Pictures"
        case .movies: return "Movies"
        case .music: return "Music"
        case .desktop: return "Desktop"
        case .projects: return "Projects"
        }
    }

    var localPath: String {
        "\(FileManager.default.homeDirectoryForCurrentUser.path)/\(relativeHomePath)"
    }
}

enum FolderLocation: Equatable {
    case onMac
    case onExternalDrive(driveName: String, drivePath: String, externalPath: String)
    case boostedOnSSD(driveName: String, externalPath: String)
    case missing
}

struct PresetFolderSnapshot: Identifiable, Equatable {
    var id: String { kind.id }
    var kind: PresetFolderKind
    var localPath: String
    var location: FolderLocation
    var sizeBytes: Int64
    var isICloudSynced: Bool
    var exists: Bool

    var isOnExternal: Bool {
        switch location {
        case .onExternalDrive, .boostedOnSSD: return true
        default: return false
        }
    }
}

struct ManagedFolder: Codable, Hashable, Identifiable {
    var id: String { localPath }
    var name: String
    var localPath: String         // Symlink location on Mac (e.g. ~/Downloads)
    var externalPath: String      // Real directory on external drive
    var drivePath: String         // e.g. /Volumes/ExpansionDrive
    var presetKind: PresetFolderKind?
    var category: String          // "Mac Folder", "Custom", "Projects", "Repos", "Developer"
    var estimatedBytes: Int64
    var addedAt: Date

    var driveName: String {
        (drivePath as NSString).lastPathComponent
    }
}

// MARK: - Apps

struct DataDirMapping: Codable, Hashable, Identifiable {
    var id: String { slug }
    var slug: String
    var label: String
    var symlinkPath: String       // e.g. ~/Library/Application Support/discord (or in-place container path)
    var coldPath: String          // e.g. /Volumes/ExpansionDrive/AppSupport/discord
    var stageInPlace: Bool = false // true for sandboxed Containers subdirs (extract/pack in place, no external symlink)

    enum CodingKeys: String, CodingKey {
        case slug
        case label
        case symlinkPath
        case coldPath
        case stageInPlace
    }

    init(slug: String, label: String, symlinkPath: String, coldPath: String, stageInPlace: Bool = false) {
        self.slug = slug
        self.label = label
        self.symlinkPath = symlinkPath
        self.coldPath = coldPath
        self.stageInPlace = stageInPlace
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        slug = try c.decode(String.self, forKey: .slug)
        label = try c.decode(String.self, forKey: .label)
        symlinkPath = try c.decode(String.self, forKey: .symlinkPath)
        coldPath = try c.decode(String.self, forKey: .coldPath)
        stageInPlace = try c.decodeIfPresent(Bool.self, forKey: .stageInPlace) ?? false
    }
}

struct DetectedAppDataDir: Identifiable, Hashable {
    var id: String { path }
    var path: String              // Canonical real directory path on Mac SSD
    var category: String          // "App Support", "Caches", "Container", "WebKit", "HTTP Storage", "Logs", "Home Config", "Library"
    var coldSubfolder: String     // Relative path under <drive>, e.g. "AppSupport/Spotify" or "AppData/Caches/com.spotify.client"
    var label: String             // Human-readable label, e.g. "Spotify caches"
    var sizeBytes: Int64
    var stageInPlace: Bool        // true for sandboxed ~/Library/Containers/<bid>/Data/Library/*
}

struct ManagedApp: Codable, Hashable, Identifiable {
    var id: String { appFileName }
    var name: String              // e.g. Discord
    var appFileName: String       // e.g. Discord.app
    var bundleIdentifier: String  // e.g. com.hnc.Discord
    var coldAppPath: String       // e.g. /Volumes/ExpansionDrive/Applications/Discord.app
    var activeAppPath: String     // e.g. /Applications/Discord.app
    var dataDirs: [DataDirMapping]
    var pinnedToNVMe: Bool
    var autoOffload: Bool
    var stageDataDirs: Bool
    var gracePeriodSeconds: Int
    var estimatedBytes: Int64

    var drivePath: String {
        let comps = coldAppPath.split(separator: "/")
        if comps.count >= 2 && comps[0] == "Volumes" {
            return "/Volumes/\(comps[1])"
        }
        return "/"
    }

    var driveName: String {
        (drivePath as NSString).lastPathComponent
    }
}

struct InstalledAppInfo: Identifiable, Hashable {
    var id: String { appFileName }
    var name: String
    var appFileName: String
    var bundleIdentifier: String
    var bundleName: String? = nil
    var path: String
    var sizeBytes: Int64
    var detectedDataDirs: [DetectedAppDataDir]

    var detectedDataPaths: [String] { detectedDataDirs.map(\.path) }
    var detectedDataBytes: Int64 { detectedDataDirs.reduce(0) { $0 + $1.sizeBytes } }
    var totalBytes: Int64 { sizeBytes + detectedDataBytes }
}

struct ManagedCLIApp: Codable, Hashable, Identifiable {
    /// Stable identifier (typically command name, e.g. "claude", "codex", "cursor-agent")
    var id: String
    /// Human-readable display name (e.g. "Claude Code", "Codex CLI", "Cursor Agent")
    var name: String
    /// Primary command names routed to this CLI tool (e.g. ["claude"], ["cursor-agent", "agent"])
    var commands: [String]
    /// Absolute shim paths on Mac SSD where AppStage maintains the executable shim (e.g. ~/.local/bin/claude)
    var shimPaths: [String]
    /// Per-shim original executable target path (e.g. ~/.local/bin/idb -> .../pipx/venvs/fb-idb/bin/idb)
    var shimTargets: [String: String] = [:]
    /// Resolved executable path (may contain symlinks like ~/.local/share/claude/versions/2.1.347 or real /Volumes/... path)
    var sourceExecutablePath: String
    /// Staging mode: "singleFile", "bundleDir", "symlinkDir", or "dataOnly"
    var stagingMode: String
    /// Directory to stage for "bundleDir" or "symlinkDir" (e.g. version dir or ~/.kimi-code); nil for "singleFile"/"dataOnly"
    var runtimeSourceDir: String?
    /// Optional symlink path pointing to `runtimeSourceDir` for "symlinkDir" mode (e.g. ~/.kimi-code, ~/Library/Application Support/pipx)
    var runtimeSymlinkPath: String?
    /// Relative executable path inside `runtimeSourceDir` when staging a directory (e.g. "bin/codex", "cursor-agent")
    var runtimeRelativeExec: String?
    /// Associated mutable data directories (e.g. ~/.claude -> /Volumes/extra2/DevTools/dot-claude)
    var dataDirs: [DataDirMapping]
    /// Whether to automatically stage linked dataDirs alongside the binary
    var stageDataDirs: Bool
    /// Keep staged on Mac SSD permanently until unpinned
    var pinnedToNVMe: Bool
    /// Automatically offload back to external drive after idle grace period
    var autoOffload: Bool
    /// Estimated total size in bytes (binary/runtime + data)
    var estimatedBytes: Int64

    enum CodingKeys: String, CodingKey {
        case id, name, commands, shimPaths, shimTargets, sourceExecutablePath, stagingMode
        case runtimeSourceDir, runtimeSymlinkPath, runtimeRelativeExec
        case dataDirs, stageDataDirs, pinnedToNVMe, autoOffload, estimatedBytes
    }

    init(
        id: String,
        name: String,
        commands: [String],
        shimPaths: [String],
        shimTargets: [String: String] = [:],
        sourceExecutablePath: String,
        stagingMode: String,
        runtimeSourceDir: String?,
        runtimeSymlinkPath: String?,
        runtimeRelativeExec: String?,
        dataDirs: [DataDirMapping],
        stageDataDirs: Bool,
        pinnedToNVMe: Bool,
        autoOffload: Bool,
        estimatedBytes: Int64
    ) {
        self.id = id
        self.name = name
        self.commands = commands
        self.shimPaths = shimPaths
        self.shimTargets = shimTargets
        self.sourceExecutablePath = sourceExecutablePath
        self.stagingMode = stagingMode
        self.runtimeSourceDir = runtimeSourceDir
        self.runtimeSymlinkPath = runtimeSymlinkPath
        self.runtimeRelativeExec = runtimeRelativeExec
        self.dataDirs = dataDirs
        self.stageDataDirs = stageDataDirs
        self.pinnedToNVMe = pinnedToNVMe
        self.autoOffload = autoOffload
        self.estimatedBytes = estimatedBytes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        commands = try c.decodeIfPresent([String].self, forKey: .commands) ?? [id]
        shimPaths = try c.decodeIfPresent([String].self, forKey: .shimPaths) ?? []
        shimTargets = try c.decodeIfPresent([String: String].self, forKey: .shimTargets) ?? [:]
        sourceExecutablePath = try c.decode(String.self, forKey: .sourceExecutablePath)
        stagingMode = try c.decodeIfPresent(String.self, forKey: .stagingMode) ?? "singleFile"
        runtimeSourceDir = try c.decodeIfPresent(String.self, forKey: .runtimeSourceDir)
        runtimeSymlinkPath = try c.decodeIfPresent(String.self, forKey: .runtimeSymlinkPath)
        runtimeRelativeExec = try c.decodeIfPresent(String.self, forKey: .runtimeRelativeExec)
        dataDirs = try c.decodeIfPresent([DataDirMapping].self, forKey: .dataDirs) ?? []
        stageDataDirs = try c.decodeIfPresent(Bool.self, forKey: .stageDataDirs) ?? !dataDirs.isEmpty
        pinnedToNVMe = try c.decodeIfPresent(Bool.self, forKey: .pinnedToNVMe) ?? false
        autoOffload = try c.decodeIfPresent(Bool.self, forKey: .autoOffload) ?? true
        estimatedBytes = try c.decodeIfPresent(Int64.self, forKey: .estimatedBytes) ?? 0
    }

    var drivePath: String {
        for candidate in [runtimeSourceDir, sourceExecutablePath].compactMap({ $0 }) + dataDirs.map(\.coldPath) {
            let resolved = (candidate as NSString).resolvingSymlinksInPath
            let comps = resolved.split(separator: "/")
            if comps.count >= 2 && comps[0] == "Volumes" {
                return "/Volumes/\(comps[1])"
            }
        }
        return "/"
    }

    var driveName: String {
        (drivePath as NSString).lastPathComponent
    }
}

struct PersistedCLIState: Codable {
    var cliId: String
    var isStagedOnNVMe: Bool
    var stagedRuntimePath: String?
    var stagedExecPath: String?
    var sourceMTime: TimeInterval
    var sourceSize: Int64
    var stagedDataSlugs: [String]
    var stagedSymlinkRuntime: Bool
    var lastStagedAt: Date?

    enum CodingKeys: String, CodingKey {
        case cliId, isStagedOnNVMe, stagedRuntimePath, stagedExecPath, sourceMTime, sourceSize, stagedDataSlugs, stagedSymlinkRuntime, lastStagedAt
    }

    init(
        cliId: String,
        isStagedOnNVMe: Bool,
        stagedRuntimePath: String? = nil,
        stagedExecPath: String? = nil,
        sourceMTime: TimeInterval = 0,
        sourceSize: Int64 = 0,
        stagedDataSlugs: [String] = [],
        stagedSymlinkRuntime: Bool = false,
        lastStagedAt: Date? = nil
    ) {
        self.cliId = cliId
        self.isStagedOnNVMe = isStagedOnNVMe
        self.stagedRuntimePath = stagedRuntimePath
        self.stagedExecPath = stagedExecPath
        self.sourceMTime = sourceMTime
        self.sourceSize = sourceSize
        self.stagedDataSlugs = stagedDataSlugs
        self.stagedSymlinkRuntime = stagedSymlinkRuntime
        self.lastStagedAt = lastStagedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cliId = try c.decode(String.self, forKey: .cliId)
        isStagedOnNVMe = try c.decodeIfPresent(Bool.self, forKey: .isStagedOnNVMe) ?? false
        stagedRuntimePath = try c.decodeIfPresent(String.self, forKey: .stagedRuntimePath)
        stagedExecPath = try c.decodeIfPresent(String.self, forKey: .stagedExecPath)
        sourceMTime = try c.decodeIfPresent(TimeInterval.self, forKey: .sourceMTime) ?? 0
        sourceSize = try c.decodeIfPresent(Int64.self, forKey: .sourceSize) ?? 0
        stagedDataSlugs = try c.decodeIfPresent([String].self, forKey: .stagedDataSlugs) ?? []
        stagedSymlinkRuntime = try c.decodeIfPresent(Bool.self, forKey: .stagedSymlinkRuntime) ?? false
        lastStagedAt = try c.decodeIfPresent(Date.self, forKey: .lastStagedAt)
    }
}

// MARK: - Config & Persisted State (Backward-Compatible with v1-v3)

struct AppStageConfig: Codable {
    var version: Int = 4
    var defaultGraceSeconds: Int = 5
    var cliGraceSeconds: Int = 180
    var defaultDrivePath: String? = nil
    var placementPolicy: DrivePlacementPolicy = .defaultDrive
    var disabledDrivePaths: [String] = []
    var knownDrives: [SavedDriveRecord] = []
    var compressionMode: CompressionMode = .balanced
    var excludeDisposableCaches: Bool = true
    var autoOffloadNewApps: Bool = false
    var autoStageCLITools: Bool = true
    var keepToolsOnSSDWhileT3CodeOpen: Bool = true
    var ignoredAutoOffloadApps: [String] = []
    var apps: [ManagedApp] = []
    var cliApps: [ManagedCLIApp] = []
    var managedFolders: [ManagedFolder] = []

    enum CodingKeys: String, CodingKey {
        case version
        case defaultGraceSeconds
        case cliGraceSeconds
        case defaultDrivePath
        case placementPolicy
        case disabledDrivePaths
        case knownDrives
        case compressionMode
        case excludeDisposableCaches
        case autoOffloadNewApps
        case autoStageCLITools
        case keepToolsOnSSDWhileT3CodeOpen
        case ignoredAutoOffloadApps
        case apps
        case cliApps
        case managedFolders
    }

    init(
        version: Int = 4,
        defaultGraceSeconds: Int = 5,
        cliGraceSeconds: Int = 180,
        defaultDrivePath: String? = nil,
        placementPolicy: DrivePlacementPolicy = .defaultDrive,
        disabledDrivePaths: [String] = [],
        knownDrives: [SavedDriveRecord] = [],
        compressionMode: CompressionMode = .balanced,
        excludeDisposableCaches: Bool = true,
        autoOffloadNewApps: Bool = false,
        autoStageCLITools: Bool = true,
        keepToolsOnSSDWhileT3CodeOpen: Bool = true,
        ignoredAutoOffloadApps: [String] = [],
        apps: [ManagedApp] = [],
        cliApps: [ManagedCLIApp] = [],
        managedFolders: [ManagedFolder] = []
    ) {
        self.version = version
        self.defaultGraceSeconds = defaultGraceSeconds
        self.cliGraceSeconds = cliGraceSeconds
        self.defaultDrivePath = defaultDrivePath
        self.placementPolicy = placementPolicy
        self.disabledDrivePaths = disabledDrivePaths
        self.knownDrives = knownDrives
        self.compressionMode = compressionMode
        self.excludeDisposableCaches = excludeDisposableCaches
        self.autoOffloadNewApps = autoOffloadNewApps
        self.autoStageCLITools = autoStageCLITools
        self.keepToolsOnSSDWhileT3CodeOpen = keepToolsOnSSDWhileT3CodeOpen
        self.ignoredAutoOffloadApps = ignoredAutoOffloadApps
        self.apps = apps
        self.cliApps = cliApps
        self.managedFolders = managedFolders
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        defaultGraceSeconds = try c.decodeIfPresent(Int.self, forKey: .defaultGraceSeconds) ?? 5
        cliGraceSeconds = try c.decodeIfPresent(Int.self, forKey: .cliGraceSeconds) ?? 180
        defaultDrivePath = try c.decodeIfPresent(String.self, forKey: .defaultDrivePath)
        placementPolicy = try c.decodeIfPresent(DrivePlacementPolicy.self, forKey: .placementPolicy) ?? .defaultDrive
        disabledDrivePaths = try c.decodeIfPresent([String].self, forKey: .disabledDrivePaths) ?? []
        knownDrives = try c.decodeIfPresent([SavedDriveRecord].self, forKey: .knownDrives) ?? []
        compressionMode = try c.decodeIfPresent(CompressionMode.self, forKey: .compressionMode) ?? .balanced
        excludeDisposableCaches = try c.decodeIfPresent(Bool.self, forKey: .excludeDisposableCaches) ?? true
        autoOffloadNewApps = try c.decodeIfPresent(Bool.self, forKey: .autoOffloadNewApps) ?? false
        autoStageCLITools = try c.decodeIfPresent(Bool.self, forKey: .autoStageCLITools) ?? true
        keepToolsOnSSDWhileT3CodeOpen = try c.decodeIfPresent(Bool.self, forKey: .keepToolsOnSSDWhileT3CodeOpen) ?? true
        ignoredAutoOffloadApps = try c.decodeIfPresent([String].self, forKey: .ignoredAutoOffloadApps) ?? []
        apps = try c.decodeIfPresent([ManagedApp].self, forKey: .apps) ?? []
        cliApps = try c.decodeIfPresent([ManagedCLIApp].self, forKey: .cliApps) ?? []
        managedFolders = try c.decodeIfPresent([ManagedFolder].self, forKey: .managedFolders) ?? []
    }
}

struct PersistedAppState: Codable {
    var appFileName: String
    var isStagedOnNVMe: Bool
    var stagedDataSlugs: [String]
    var lastStagedAt: Date?
}

struct StagedFileRecord: Codable, Hashable, Identifiable {
    var id: String { nvmePath }
    var displayName: String
    var coldPath: String          // Real path on external drive
    var nvmePath: String          // Local SSD staging path under AppStage/Files/...
    var symlinkPath: String?      // Optional symlink on Mac (e.g. ~/Projects/lightlink)
    var isDirectory: Bool
    var sizeBytes: Int64
    var originalMTime: TimeInterval
    var stagedAt: Date
    var idleChecksWithoutUsers: Int
}

struct AppStagePersistedState: Codable {
    var apps: [String: PersistedAppState] = [:]
    var stagedFiles: [String: StagedFileRecord] = [:]
    var stagedCLIs: [String: PersistedCLIState] = [:]

    enum CodingKeys: String, CodingKey {
        case apps, stagedFiles, stagedCLIs
    }

    init(
        apps: [String: PersistedAppState] = [:],
        stagedFiles: [String: StagedFileRecord] = [:],
        stagedCLIs: [String: PersistedCLIState] = [:]
    ) {
        self.apps = apps
        self.stagedFiles = stagedFiles
        self.stagedCLIs = stagedCLIs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        apps = try c.decodeIfPresent([String: PersistedAppState].self, forKey: .apps) ?? [:]
        stagedFiles = try c.decodeIfPresent([String: StagedFileRecord].self, forKey: .stagedFiles) ?? [:]
        stagedCLIs = try c.decodeIfPresent([String: PersistedCLIState].self, forKey: .stagedCLIs) ?? [:]
    }
}

// MARK: - Live UI Statuses

struct ActiveTransfer: Identifiable, Equatable {
    var id: String
    var title: String
    var subtitle: String
    var detail: String
    var progress: Double?         // nil = indeterminate, 0...1 = determinate
    var speedBytesPerSec: Double
    var iconPath: String?
    var isCancellable: Bool
}

enum AppLiveStatus: Equatable {
    case offloaded
    case staging(detail: String)
    case activeOnNVMe
    case heldByHost(hostName: String)
    case waitingGrace(secondsLeft: Int)
    case offloading(detail: String)
    case pinnedOnNVMe
    case error(message: String)

    var label: String {
        switch self {
        case .offloaded: return "On Drive"
        case .staging(let d): return d.isEmpty ? "Loading…" : d
        case .activeOnNVMe: return "Running on Mac"
        case .heldByHost(let host): return "Held for \(host)"
        case .waitingGrace(let s): return "Freeing space in \(s)s"
        case .offloading(let d): return d.isEmpty ? "Saving…" : d
        case .pinnedOnNVMe: return "Kept on Mac"
        case .error(let m): return m
        }
    }

    var isBusy: Bool {
        switch self {
        case .staging, .offloading: return true
        default: return false
        }
    }
}

struct DriveSpeedResult: Equatable {
    var drivePath: String
    var writeMBPerSec: Double
    var readMBPerSec: Double
    var testedAt: Date
}

struct StubRequest: Codable {
    var action: String
    var app: String?
    var cliId: String?
    var path: String?
    var invokedAs: String?
    var urls: [String]?
    var args: [String]?
    var callerPid: Int32?
    var openAfterStage: Bool?
    var launch: Bool?
    var probeOnly: Bool?
}
