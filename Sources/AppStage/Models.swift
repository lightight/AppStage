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

// MARK: - Config & Persisted State (Backward-Compatible with v1)

struct AppStageConfig: Codable {
    var version: Int = 3
    var defaultGraceSeconds: Int = 5
    var defaultDrivePath: String? = nil
    var placementPolicy: DrivePlacementPolicy = .defaultDrive
    var disabledDrivePaths: [String] = []
    var knownDrives: [SavedDriveRecord] = []
    var compressionMode: CompressionMode = .balanced
    var excludeDisposableCaches: Bool = true
    var autoOffloadNewApps: Bool = false
    var ignoredAutoOffloadApps: [String] = []
    var apps: [ManagedApp] = []
    var managedFolders: [ManagedFolder] = []

    enum CodingKeys: String, CodingKey {
        case version
        case defaultGraceSeconds
        case defaultDrivePath
        case placementPolicy
        case disabledDrivePaths
        case knownDrives
        case compressionMode
        case excludeDisposableCaches
        case autoOffloadNewApps
        case ignoredAutoOffloadApps
        case apps
        case managedFolders
    }

    init(
        version: Int = 3,
        defaultGraceSeconds: Int = 5,
        defaultDrivePath: String? = nil,
        placementPolicy: DrivePlacementPolicy = .defaultDrive,
        disabledDrivePaths: [String] = [],
        knownDrives: [SavedDriveRecord] = [],
        compressionMode: CompressionMode = .balanced,
        excludeDisposableCaches: Bool = true,
        autoOffloadNewApps: Bool = false,
        ignoredAutoOffloadApps: [String] = [],
        apps: [ManagedApp] = [],
        managedFolders: [ManagedFolder] = []
    ) {
        self.version = version
        self.defaultGraceSeconds = defaultGraceSeconds
        self.defaultDrivePath = defaultDrivePath
        self.placementPolicy = placementPolicy
        self.disabledDrivePaths = disabledDrivePaths
        self.knownDrives = knownDrives
        self.compressionMode = compressionMode
        self.excludeDisposableCaches = excludeDisposableCaches
        self.autoOffloadNewApps = autoOffloadNewApps
        self.ignoredAutoOffloadApps = ignoredAutoOffloadApps
        self.apps = apps
        self.managedFolders = managedFolders
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        defaultGraceSeconds = try c.decodeIfPresent(Int.self, forKey: .defaultGraceSeconds) ?? 5
        defaultDrivePath = try c.decodeIfPresent(String.self, forKey: .defaultDrivePath)
        placementPolicy = try c.decodeIfPresent(DrivePlacementPolicy.self, forKey: .placementPolicy) ?? .defaultDrive
        disabledDrivePaths = try c.decodeIfPresent([String].self, forKey: .disabledDrivePaths) ?? []
        knownDrives = try c.decodeIfPresent([SavedDriveRecord].self, forKey: .knownDrives) ?? []
        compressionMode = try c.decodeIfPresent(CompressionMode.self, forKey: .compressionMode) ?? .balanced
        excludeDisposableCaches = try c.decodeIfPresent(Bool.self, forKey: .excludeDisposableCaches) ?? true
        autoOffloadNewApps = try c.decodeIfPresent(Bool.self, forKey: .autoOffloadNewApps) ?? false
        ignoredAutoOffloadApps = try c.decodeIfPresent([String].self, forKey: .ignoredAutoOffloadApps) ?? []
        apps = try c.decodeIfPresent([ManagedApp].self, forKey: .apps) ?? []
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
    case waitingGrace(secondsLeft: Int)
    case offloading(detail: String)
    case pinnedOnNVMe
    case error(message: String)

    var label: String {
        switch self {
        case .offloaded: return "On Drive"
        case .staging(let d): return d.isEmpty ? "Loading…" : d
        case .activeOnNVMe: return "Running on Mac"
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
    var path: String?
    var urls: [String]?
    var openAfterStage: Bool?
}
