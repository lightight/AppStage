import AppKit
import Darwin
import Foundation

final class StageEngine: ObservableObject {
    static let shared = StageEngine()

    // Published UI state
    @Published var internalStorage = DriveManager.InternalStorageInfo()
    @Published var externalDrives: [ExternalDrive] = []
    @Published var selectedDrivePath: String = ""
    @Published var apps: [ManagedApp] = []
    @Published var cliApps: [ManagedCLIApp] = []
    @Published var installedMacApps: [InstalledAppInfo] = []
    @Published var statuses: [String: AppLiveStatus] = [:]
    @Published var cliStatuses: [String: AppLiveStatus] = [:]
    @Published var presetFolders: [PresetFolderSnapshot] = []
    @Published var managedFolders: [ManagedFolder] = []
    @Published var stagedFiles: [StagedFileRecord] = []
    @Published var activeTransfers: [ActiveTransfer] = []
    @Published var speedResults: [String: DriveSpeedResult] = [:]
    @Published var testingDrivePath: String? = nil
    @Published var lastErrorMessage: String? = nil
    @Published var lastLogLine: String = "Ready"
    @Published var isScanningApps: Bool = false

    // Settings
    @Published var defaultGraceSeconds: Int = 5
    @Published var cliGraceSeconds: Int = 180
    @Published var placementPolicy: DrivePlacementPolicy = .defaultDrive
    @Published var disabledDrivePaths: Set<String> = []
    @Published var knownDrives: [SavedDriveRecord] = []
    @Published var compressionMode: CompressionMode = .balanced
    @Published var excludeDisposableCaches: Bool = true
    @Published var autoOffloadNewApps: Bool = false
    @Published var autoStageCLITools: Bool = true
    @Published var keepToolsOnSSDWhileT3CodeOpen: Bool = true
    @Published var isT3CodeOpenNow: Bool = false
    @Published var launchAtLogin: Bool = false

    /// True whenever T3 Code is open and configured to hold staged CLI/agent tools on Mac SSD.
    var isT3CodeHoldActive: Bool {
        keepToolsOnSSDWhileT3CodeOpen && isT3CodeOpenNow
    }

    // Paths
    let supportDir: String
    let stubsDir: String
    let dataStagingDir: String
    let filesStagingDir: String
    let cliStagingDir: String
    let configPath: String
    let statePath: String
    let socketPath: String
    let logPath: String
    let launchAgentPath: String

    // Internal synchronization
    private struct SyncWaiter {
        let onProgress: (String) -> Void
        let onComplete: (Bool, [String: Any]) -> Void
    }

    private struct FileFingerprint: Codable, Equatable {
        var size: Int64
        var mtime: TimeInterval
    }

    private struct DirectoryFingerprint: Codable, Equatable {
        var rootMTime: TimeInterval
        var entryCount: Int
        var childMTimes: [String: TimeInterval]
    }

    private enum DriveIOPriority {
        case high
        case low
    }

    private final class DriveIOSlot {
        var activeHighKey: String? = nil
        var activeLowKey: String? = nil
        var lowPausedByHigh: Bool = false
        var highWaiters: [(key: String, sem: DispatchSemaphore)] = []
        var lowWaiters: [(key: String, sem: DispatchSemaphore)] = []
    }

    private var driveIOSlots: [String: DriveIOSlot] = [:]
    private let driveIOLock = NSLock()

    private var persistedState = AppStagePersistedState()
    private var configuredFolders: [ManagedFolder] = []
    private var ignoredAutoOffloadApps = Set<String>()
    private var baselineApplications = Set<String>()
    private var lastObservedMovableApps = Set<String>()
    private var pendingAutoOffloadApps = Set<String>()
    private var verifyingAutoOffloadApps = Set<String>()
    private var applicationsWatcherFD: Int32 = -1
    private var applicationsWatcher: DispatchSourceFileSystemObject?
    private var applicationsDebounceWorkItem: DispatchWorkItem?
    private var binWatcherFD: Int32 = -1
    private var binWatcher: DispatchSourceFileSystemObject?
    private var binDebounceWorkItem: DispatchWorkItem?
    private var inFlight = Set<String>()
    private var offloadingKeys = Set<String>()
    private var forcedOffloadingKeys = Set<String>()
    private var syncWaiters: [String: [SyncWaiter]] = [:]
    private var leasedAppPIDs: [String: Set<Int32>] = [:]
    private var leasedCLIPIDs: [String: Set<Int32>] = [:]
    private var pendingLaunchURLs: [String: [String]] = [:]
    private var pendingLaunchArgs: [String: [String]] = [:]
    private var activeProcesses: [String: Process] = [:]
    private var cancelledKeys = Set<String>()
    private var graceTimers: [String: DispatchSourceTimer] = [:]
    private var cliGraceTimers: [String: DispatchSourceTimer] = [:]
    private let workQueue = DispatchQueue(label: "com.appstage.app.work", qos: .userInitiated, attributes: .concurrent)
    private let socketClientQueue = DispatchQueue(label: "com.appstage.app.socket", qos: .userInitiated, attributes: .concurrent)
    private let cliScanQueue = DispatchQueue(label: "com.appstage.app.cliscan", qos: .userInitiated)
    private let stubUpgradeQueue = DispatchQueue(label: "com.appstage.app.stubupgrade", qos: .background)
    private let scanQueue = DispatchQueue(label: "com.appstage.app.scan", qos: .utility)
    private let sizeScanQueue = DispatchQueue(label: "com.appstage.app.sizescan", qos: .background, attributes: .concurrent)
    private var sizeScanGeneration: Int = 0
    private let stateLock = NSLock()
    private var reconcileTimer: Timer?
    private var cliReconcileTimer: Timer?
    private var serverSocketFD: Int32 = -1

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        supportDir = "\(home)/Library/Application Support/AppStage"
        stubsDir = "\(supportDir)/Stubs"
        dataStagingDir = "\(supportDir)/Data"
        filesStagingDir = "\(supportDir)/Files"
        cliStagingDir = "\(supportDir)/CLI"
        configPath = "\(supportDir)/config.json"
        statePath = "\(supportDir)/state.json"
        socketPath = "\(supportDir)/appstage.sock"
        logPath = "\(home)/Library/Logs/AppStage.log"
        launchAgentPath = "\(home)/Library/LaunchAgents/com.appstage.app.plist"

        try? FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: stubsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: dataStagingDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: filesStagingDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: cliStagingDir, withIntermediateDirectories: true)
    }

    // MARK: - Computed Metrics (Multi-Drive Pool)

    /// All currently connected drives enabled in the storage expansion pool.
    var activeExpansionDrives: [ExternalDrive] {
        externalDrives.filter { !disabledDrivePaths.contains($0.mountPath) }
    }

    /// Remembered drives that are currently unplugged.
    var disconnectedKnownDrives: [SavedDriveRecord] {
        let connectedPaths = Set(externalDrives.map { $0.mountPath })
        let connectedUUIDs = Set(externalDrives.map { $0.uuid })
        return knownDrives.filter { !connectedPaths.contains($0.mountPath) && !connectedUUIDs.contains($0.uuid) }
    }

    /// The primary target drive used for new moves when no specific drive is chosen.
    var selectedDrive: ExternalDrive? {
        if placementPolicy == .autoMostFree {
            return activeExpansionDrives.max(by: { $0.freeBytes < $1.freeBytes })
        }
        if let explicit = activeExpansionDrives.first(where: { $0.mountPath == selectedDrivePath }) {
            return explicit
        }
        return activeExpansionDrives.first ?? externalDrives.first
    }

    func otherActiveDrives(excluding drivePath: String) -> [ExternalDrive] {
        activeExpansionDrives.filter { $0.mountPath != drivePath }
    }

    func isDriveEnabled(_ drive: ExternalDrive) -> Bool {
        !disabledDrivePaths.contains(drive.mountPath)
    }

    func appCount(onDrive drivePath: String) -> Int {
        apps.filter { $0.drivePath == drivePath }.count
    }

    func folderCount(onDrive drivePath: String) -> Int {
        managedFolders.filter { $0.drivePath == drivePath }.count
    }

    var pooledExternalTotalBytes: Int64 {
        activeExpansionDrives.reduce(0) { $0 + $1.totalBytes }
    }

    var pooledExternalFreeBytes: Int64 {
        activeExpansionDrives.reduce(0) { $0 + $1.freeBytes }
    }

    var totalCombinedBytes: Int64 {
        internalStorage.totalBytes + pooledExternalTotalBytes
    }

    var totalAppsFreedBytes: Int64 {
        apps.reduce(0) { sum, app in
            let st = statuses[app.appFileName] ?? .offloaded
            if case .offloaded = st { return sum + app.estimatedBytes }
            return sum
        }
    }

    var totalFoldersFreedBytes: Int64 {
        var countedExternalPaths: [String] = []
        var total: Int64 = 0

        func normalize(_ p: String) -> String {
            var s = (p as NSString).standardizingPath
            while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
            return s
        }

        func isAlreadyCounted(_ extPath: String) -> Bool {
            let norm = normalize(extPath)
            for existing in countedExternalPaths {
                if norm == existing || norm.hasPrefix(existing + "/") {
                    return true
                }
            }
            return false
        }

        for p in presetFolders {
            if case .onExternalDrive(_, _, let extPath) = p.location {
                let norm = normalize(extPath)
                if !isAlreadyCounted(norm) {
                    countedExternalPaths.append(norm)
                    total += max(0, p.sizeBytes)
                }
            }
        }

        let boostedPaths = Set(stagedFiles.flatMap { rec -> [String] in
            var out = [normalize(rec.coldPath)]
            if let sym = rec.symlinkPath { out.append(normalize(sym)) }
            return out
        })

        // Sort shorter paths first so parent dirs register before any nested paths
        let customSorted = managedFolders
            .filter { $0.presetKind == nil }
            .sorted { $0.externalPath.count < $1.externalPath.count }

        for folder in customSorted {
            let normExt = normalize(folder.externalPath)
            let normLoc = normalize(folder.localPath)
            if boostedPaths.contains(normExt) || boostedPaths.contains(normLoc) { continue }
            if isAlreadyCounted(normExt) { continue }
            countedExternalPaths.append(normExt)
            total += max(0, folder.estimatedBytes)
        }

        return total
    }

    var totalSpaceFreedBytes: Int64 {
        totalAppsFreedBytes + totalFoldersFreedBytes
    }

    var unoptimizedAppCount: Int {
        apps.filter { needsArchiveOptimization($0) }.count
    }

    func needsArchiveOptimization(_ app: ManagedApp) -> Bool {
        guard DriveManager.isVolumeMounted(for: app.coldAppPath) else { return false }
        let fm = FileManager.default
        if fm.fileExists(atPath: app.coldAppPath) && !fm.fileExists(atPath: archivePath(for: app.coldAppPath)) {
            return true
        }
        for dd in app.dataDirs {
            if fm.fileExists(atPath: dd.coldPath) && !fm.fileExists(atPath: archivePath(for: dd.coldPath)) {
                // Only count non-empty raw dirs
                if let items = try? fm.contentsOfDirectory(atPath: dd.coldPath), !items.isEmpty {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Lifecycle

    func start() {
        log("AppStage 2.2.0 starting...")
        loadConfig()
        loadState()
        launchAtLogin = FileManager.default.fileExists(atPath: launchAgentPath)
        isT3CodeOpenNow = isT3CodeOpen()
        if isT3CodeHoldActive {
            log("T3 Code is open — holding staged CLI & agent tools on Mac SSD until T3 Code closes")
        }
        refreshAllAsync()
        syncInitialStatuses()
        refreshAndSyncCLIToolsAsync { [weak self] _, _ in
            guard let self else { return }
            if self.isT3CodeHoldActive {
                self.stageT3CodeDirectToolsIfNeeded()
            }
        }
        startUnixSocketServer()
        registerWorkspaceObservers()
        startApplicationsWatcher()
        startLocalBinWatcher()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.upgradeLegacyStubsAsync()
        }

        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            self?.reconcileAll()
            self?.reconcileStagedFiles()
        }

        cliReconcileTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            self?.reconcileStagedCLIs()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.reconcileAll()
            self?.reconcileStagedFiles()
            self?.reconcileStagedCLIs()
        }
    }

    func stop() {
        reconcileTimer?.invalidate()
        cliReconcileTimer?.invalidate()
        stopApplicationsWatcher()
        stopLocalBinWatcher()
        if serverSocketFD >= 0 {
            close(serverSocketFD)
            serverSocketFD = -1
        }
        unlink(socketPath)
    }

    // MARK: - Logging & Error Reporting

    func log(_ message: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(message)\n"
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logPath),
               let fh = FileHandle(forWritingAtPath: logPath) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: URL(fileURLWithPath: logPath))
            }
        }
        DispatchQueue.main.async {
            self.lastLogLine = message
        }
    }

    private func reportError(_ message: String) {
        log("ERROR: \(message)")
        DispatchQueue.main.async {
            self.lastErrorMessage = message
        }
    }

    // MARK: - Config & State Persistence

    func loadConfig() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
              let cfg = try? JSONDecoder().decode(AppStageConfig.self, from: data) else {
            log("Starting with fresh config")
            return
        }
        self.apps = cfg.apps
        self.cliApps = cfg.cliApps
        self.configuredFolders = cfg.managedFolders
        self.defaultGraceSeconds = cfg.defaultGraceSeconds
        self.cliGraceSeconds = cfg.cliGraceSeconds
        self.placementPolicy = cfg.placementPolicy
        self.disabledDrivePaths = Set(cfg.disabledDrivePaths)
        self.knownDrives = cfg.knownDrives
        self.compressionMode = cfg.compressionMode
        self.excludeDisposableCaches = cfg.excludeDisposableCaches
        self.autoOffloadNewApps = cfg.autoOffloadNewApps
        self.autoStageCLITools = cfg.autoStageCLITools
        self.keepToolsOnSSDWhileT3CodeOpen = cfg.keepToolsOnSSDWhileT3CodeOpen
        self.ignoredAutoOffloadApps = Set(cfg.ignoredAutoOffloadApps)
        if let dp = cfg.defaultDrivePath, !dp.isEmpty {
            self.selectedDrivePath = dp
        }
        log("Loaded \(cfg.apps.count) managed apps, \(cfg.cliApps.count) CLI tools, \(cfg.managedFolders.count) saved folders")
    }

    func saveConfig() {
        stateLock.lock()
        let ignoredSnapshot = Array(ignoredAutoOffloadApps).sorted()
        stateLock.unlock()

        let cfg = AppStageConfig(
            version: 4,
            defaultGraceSeconds: defaultGraceSeconds,
            cliGraceSeconds: cliGraceSeconds,
            defaultDrivePath: selectedDrivePath.isEmpty ? nil : selectedDrivePath,
            placementPolicy: placementPolicy,
            disabledDrivePaths: Array(disabledDrivePaths).sorted(),
            knownDrives: knownDrives,
            compressionMode: compressionMode,
            excludeDisposableCaches: excludeDisposableCaches,
            autoOffloadNewApps: autoOffloadNewApps,
            autoStageCLITools: autoStageCLITools,
            keepToolsOnSSDWhileT3CodeOpen: keepToolsOnSSDWhileT3CodeOpen,
            ignoredAutoOffloadApps: ignoredSnapshot,
            apps: apps,
            cliApps: cliApps,
            managedFolders: configuredFolders
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(cfg) {
            try? data.write(to: URL(fileURLWithPath: configPath))
        }
    }

    func setAutoStageCLITools(_ enabled: Bool) {
        autoStageCLITools = enabled
        saveConfig()
        if enabled {
            log("Enabled automatic NVMe staging for external terminal/CLI tools")
            refreshAndSyncCLIToolsAsync()
        } else {
            log("Disabled automatic CLI shims — restoring original symlinks")
            scanQueue.async { [weak self] in
                guard let self else { return }
                for cli in self.cliApps {
                    self.restoreShimsForCLI(cli)
                }
            }
        }
    }

    func setKeepToolsOnSSDWhileT3CodeOpen(_ enabled: Bool) {
        keepToolsOnSSDWhileT3CodeOpen = enabled
        saveConfig()
        let openNow = isT3CodeOpen()
        isT3CodeOpenNow = openNow
        if enabled && openNow {
            log("Enabled T3 Code hold — keeping staged CLI & agent tools on Mac SSD while T3 Code is open")
            applyT3CodeHoldNow()
            stageT3CodeDirectToolsIfNeeded()
        } else if !enabled {
            log("Disabled T3 Code hold — resuming normal idle offload for CLI tools")
            reconcileStagedCLIs()
        }
    }

    /// Detects whether T3 Code desktop app (Release or Beta) is currently open.
    func isT3CodeApplication(_ app: NSRunningApplication) -> Bool {
        if app.executableURL?.lastPathComponent == "AppStageStub" { return false }
        if let bid = app.bundleIdentifier?.lowercased(),
           bid == "com.t3tools.t3code" || bid.hasPrefix("com.t3tools.t3code.") {
            return true
        }
        if let fileName = app.bundleURL?.lastPathComponent.lowercased(),
           fileName == "t3 code.app" || fileName == "t3 code (beta).app" || (fileName.hasPrefix("t3 code ") && fileName.hasSuffix(".app")) {
            return true
        }
        return false
    }

    func isT3CodeOpen() -> Bool {
        for running in NSWorkspace.shared.runningApplications {
            if isT3CodeApplication(running) {
                return true
            }
        }
        return false
    }

    private func isT3CodeManagedApp(_ app: ManagedApp) -> Bool {
        let bid = app.bundleIdentifier.lowercased()
        let fn = app.appFileName.lowercased()
        return bid == "com.t3tools.t3code"
            || bid.hasPrefix("com.t3tools.t3code.")
            || fn == "t3 code.app"
            || fn == "t3 code (beta).app"
            || (fn.hasPrefix("t3 code ") && fn.hasSuffix(".app"))
    }

    /// Immediately cancels all CLI grace timers and any in-flight CLI offloads, marking staged CLIs as held for T3 Code.
    private func applyT3CodeHoldNow() {
        let applyMain = { [weak self] in
            guard let self else { return }
            let timerKeys = Array(self.cliGraceTimers.keys)
            for id in timerKeys {
                self.cancelCLIGraceTimer(for: id)
            }
            self.stateLock.lock()
            let activeOffloads = self.offloadingKeys.filter { $0.hasPrefix("cli:") && !self.forcedOffloadingKeys.contains($0) }
            let stagedIds = Set(self.persistedState.stagedCLIs.filter { $0.value.isStagedOnNVMe }.keys)
            self.stateLock.unlock()

            for key in activeOffloads {
                self.cancelTransfer(key: key)
            }
            for cli in self.cliApps where !cli.pinnedToNVMe {
                let nvmeRuntime = "\(self.cliStagingDir)/\(cli.id)/runtime"
                let isStaged = stagedIds.contains(cli.id) || FileManager.default.fileExists(atPath: nvmeRuntime)
                if isStaged {
                    self.cliStatuses[cli.id] = self.isCLIRunning(cli) ? .activeOnNVMe : .heldByHost(hostName: "T3 Code")
                }
            }
        }
        if Thread.isMainThread {
            applyMain()
        } else {
            DispatchQueue.main.async(execute: applyMain)
        }
    }

    private func handleT3CodeStateChanged(isOpen: Bool) {
        let updateMain = { [weak self] in
            guard let self else { return }
            let changed = (self.isT3CodeOpenNow != isOpen)
            self.isT3CodeOpenNow = isOpen
            if isOpen {
                if self.keepToolsOnSSDWhileT3CodeOpen {
                    if changed {
                        self.log("T3 Code opened — holding staged CLI & agent tools on Mac SSD until T3 Code closes")
                    }
                    self.applyT3CodeHoldNow()
                    self.stageT3CodeDirectToolsIfNeeded()
                }
            } else {
                if changed && self.keepToolsOnSSDWhileT3CodeOpen {
                    self.log("T3 Code closed — resuming automatic idle offload for staged CLI tools")
                }
                self.reconcileStagedCLIs()
            }
        }
        if Thread.isMainThread {
            updateMain()
        } else {
            DispatchQueue.main.async(execute: updateMain)
        }
    }

    /// Reads `~/.t3/userdata/settings.json` to check if a specific provider (e.g. `zcode`) is enabled.
    private func isT3CodeProviderEnabled(_ providerKey: String) -> Bool {
        let path = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.t3/userdata/settings.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let instances = root["providerInstances"] as? [String: Any] else {
            return false
        }
        for (k, v) in instances {
            guard let dict = v as? [String: Any] else { continue }
            let enabled = (dict["enabled"] as? Bool) ?? true
            if !enabled { continue }
            let driver = (dict["driver"] as? String)?.lowercased() ?? ""
            if k.lowercased() == providerKey.lowercased() || driver == providerKey.lowercased() {
                return true
            }
        }
        return false
    }

    /// Auto-stages T3 Code's direct-path external tools (invoked directly from `~/.t3/tools/*` or Node adapters without `~/.local/bin` shims)
    /// whenever T3 Code is open and Mac SSD has comfortable free headroom (>= 4 GB after staging).
    private func stageT3CodeDirectToolsIfNeeded() {
        guard isT3CodeHoldActive && autoStageCLITools else { return }
        stubUpgradeQueue.async { [weak self] in
            guard let self, self.isT3CodeHoldActive else { return }
            var candidateIds = ["t3-copilot", "t3-chrome-headless", "t3-expo-device-hub"]
            if self.isT3CodeProviderEnabled("zcode") {
                candidateIds.append("zcode-acp")
            }

            let minHeadroom: Int64 = 4 * 1024 * 1024 * 1024
            for id in candidateIds {
                guard self.isT3CodeHoldActive else { return }
                guard let cli = self.cliApps.first(where: { $0.id == id }) else { continue }

                self.stateLock.lock()
                let alreadyStaged = self.persistedState.stagedCLIs[id]?.isStagedOnNVMe == true
                let busy = self.inFlight.contains("cli:\(id)")
                self.stateLock.unlock()
                if alreadyStaged || busy { continue }

                let freeBytes = DriveManager.internalStorage().freeBytes
                let needed = max(cli.estimatedBytes, 256 * 1024 * 1024)
                guard freeBytes >= needed + minHeadroom else {
                    self.log("Skipped pre-staging \(cli.name) for T3 Code: low Mac SSD headroom (\(ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)) free)")
                    continue
                }

                let sem = DispatchSemaphore(value: 0)
                self.stageCLISync(
                    cliId: id,
                    requestedTarget: nil,
                    invokedAs: id,
                    callerPid: nil,
                    probeOnly: false,
                    onProgress: nil
                ) { _, _ in
                    sem.signal()
                }
                sem.wait()
            }
        }
    }

    func setAutoOffloadNewApps(_ enabled: Bool) {
        autoOffloadNewApps = enabled
        if enabled {
            // Snapshot current /Applications so enabling the toggle only moves newly installed apps going forward
            let current = currentApplicationsSnapshot()
            stateLock.lock()
            baselineApplications = current
            stateLock.unlock()
            log("Enabled Auto-Offload for newly installed apps in /Applications")
        } else {
            stateLock.lock()
            pendingAutoOffloadApps.removeAll()
            verifyingAutoOffloadApps.removeAll()
            stateLock.unlock()
            log("Disabled Auto-Offload for newly installed apps")
        }
        saveConfig()
    }

    private func loadState() {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: statePath)),
           let st = try? JSONDecoder().decode(AppStagePersistedState.self, from: data) {
            persistedState = st
            let files = Array(st.stagedFiles.values).sorted { $0.stagedAt > $1.stagedAt }
            DispatchQueue.main.async {
                self.stagedFiles = files
            }
        }
    }

    private func saveState() {
        stateLock.lock()
        let snapshot = persistedState
        let files = Array(persistedState.stagedFiles.values).sorted { $0.stagedAt > $1.stagedAt }
        stateLock.unlock()
        DispatchQueue.main.async {
            self.stagedFiles = files
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(snapshot) {
            try? data.write(to: URL(fileURLWithPath: statePath))
        }
    }

    func setDefaultDrive(_ mountPath: String) {
        selectedDrivePath = mountPath
        disabledDrivePaths.remove(mountPath)
        placementPolicy = .defaultDrive
        saveConfig()
    }

    func setPlacementPolicy(_ policy: DrivePlacementPolicy) {
        placementPolicy = policy
        saveConfig()
    }

    func toggleDriveEnabled(_ drive: ExternalDrive) {
        if disabledDrivePaths.contains(drive.mountPath) {
            disabledDrivePaths.remove(drive.mountPath)
        } else {
            disabledDrivePaths.insert(drive.mountPath)
            if selectedDrivePath == drive.mountPath {
                selectedDrivePath = activeExpansionDrives.first?.mountPath ?? ""
            }
        }
        if let idx = knownDrives.firstIndex(where: { $0.mountPath == drive.mountPath || $0.uuid == drive.uuid }) {
            knownDrives[idx].isEnabled = !disabledDrivePaths.contains(drive.mountPath)
        }
        saveConfig()
    }

    func forgetDisconnectedDrive(_ rec: SavedDriveRecord) {
        knownDrives.removeAll { $0.mountPath == rec.mountPath && $0.uuid == rec.uuid }
        disabledDrivePaths.remove(rec.mountPath)
        saveConfig()
    }

    func safelyEjectDrive(_ drive: ExternalDrive) {
        let busyTransfers = activeTransfers.contains { tr in
            tr.title.contains(drive.name) || tr.subtitle.contains(drive.name)
        }
        if busyTransfers {
            reportError("Wait for active transfers on \(drive.name) to finish before ejecting.")
            return
        }
        let runningFromDrive = apps.filter { $0.drivePath == drive.mountPath && isAppRunning($0) }
        if !runningFromDrive.isEmpty {
            let names = runningFromDrive.map(\.name).joined(separator: ", ")
            reportError("Quit \(names) before ejecting \(drive.name) so AppStage can save app data safely.")
            return
        }
        workQueue.async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            proc.arguments = ["eject", drive.mountPath]
            let errPipe = Pipe()
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = errPipe
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus != 0 {
                    let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    self?.reportError("Could not eject \(drive.name): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
                } else {
                    self?.log("Safely ejected \(drive.name)")
                    self?.refreshAllAsync()
                }
            } catch {
                self?.reportError("Could not eject \(drive.name): \(error.localizedDescription)")
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let fm = FileManager.default
        if enabled {
            let parent = (launchAgentPath as NSString).deletingLastPathComponent
            try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": "com.appstage.app",
                "ProgramArguments": ["/Applications/AppStage.app/Contents/MacOS/AppStage", "--background"],
                "RunAtLoad": true,
                "KeepAlive": ["SuccessfulExit": false],
                "ProcessType": "Interactive",
                "StandardOutPath": "\(FileManager.default.homeDirectoryForCurrentUser.path)/Library/Logs/AppStage.stdout.log",
                "StandardErrorPath": "\(FileManager.default.homeDirectoryForCurrentUser.path)/Library/Logs/AppStage.stderr.log"
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: URL(fileURLWithPath: launchAgentPath))
                launchAtLogin = true
                log("Enabled Launch at Login")
            }
        } else {
            try? fm.removeItem(atPath: launchAgentPath)
            launchAtLogin = false
            log("Disabled Launch at Login")
        }
    }

    // MARK: - Async Storage, Drive, Folder & App Scanning

    func refreshDiskSpace() {
        scanQueue.async { [weak self] in
            guard let self else { return }
            let internalInfo = DriveManager.internalStorage()
            let drives = DriveManager.discoverExternalDrives()
            DispatchQueue.main.async {
                self.internalStorage = internalInfo
                self.externalDrives = drives

                // Remember every connected external drive so we can display offline drives clearly
                var updatedKnown = self.knownDrives
                var changed = false
                for d in drives {
                    let rec = SavedDriveRecord(
                        uuid: d.uuid,
                        name: d.name,
                        mountPath: d.mountPath,
                        totalBytes: d.totalBytes,
                        protocolHint: d.protocolHint,
                        isEnabled: !self.disabledDrivePaths.contains(d.mountPath)
                    )
                    if let idx = updatedKnown.firstIndex(where: { $0.uuid == d.uuid || $0.mountPath == d.mountPath }) {
                        if updatedKnown[idx] != rec {
                            updatedKnown[idx] = rec
                            changed = true
                        }
                    } else {
                        updatedKnown.append(rec)
                        changed = true
                    }
                }
                if changed {
                    self.knownDrives = updatedKnown
                    self.saveConfig()
                }

                if self.selectedDrivePath.isEmpty || !self.activeExpansionDrives.contains(where: { $0.mountPath == self.selectedDrivePath }) {
                    if let largest = self.activeExpansionDrives.first {
                        self.selectedDrivePath = largest.mountPath
                    }
                }
            }
        }
    }

    func refreshFoldersAsync(forceSizeRefresh: Bool = false) {
        scanQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let currentStaged = Array(self.persistedState.stagedFiles.values)
            let savedFolders = self.configuredFolders
            self.sizeScanGeneration += 1
            let generation = self.sizeScanGeneration
            self.stateLock.unlock()

            // Phase 1 (<30ms): immediately publish folder cards & discovered folders with cached disk sizes
            let appDataSyms = Set(self.apps.flatMap { $0.dataDirs.map(\.symlinkPath) })
            let fastPresets = DriveManager.inspectPresetFolders(stagedFiles: currentStaged, computeSizes: false)
            let discovered = DriveManager.discoverOffloadedFolders(existing: savedFolders, appDataPaths: appDataSyms)
            DispatchQueue.main.async {
                if self.presetFolders.isEmpty {
                    self.presetFolders = fastPresets
                }
                self.managedFolders = discovered
            }

            // Phase 2a: fill in exact disk sizes for preset folders asynchronously
            let sizedPresets = DriveManager.inspectPresetFolders(stagedFiles: currentStaged, computeSizes: true)
            DispatchQueue.main.async {
                self.presetFolders = sizedPresets
            }

            // Phase 2b: progressively measure any uncached or stale offloaded custom folders,
            // running 1 serial worker per physical drive so drives scan in parallel without thrashing!
            let toMeasure = discovered.filter { folder in
                guard folder.presetKind == nil else { return false }
                if forceSizeRefresh { return true }
                return !DriveManager.isSizeFresh(for: folder.externalPath)
            }
            guard !toMeasure.isEmpty else { return }

            let groupedByDrive = Dictionary(grouping: toMeasure, by: \.drivePath)
            for (_, driveFolders) in groupedByDrive {
                self.sizeScanQueue.async { [weak self] in
                    guard let self else { return }
                    var updatesSincePersist = 0
                    for folder in driveFolders {
                        self.stateLock.lock()
                        let isCurrent = (self.sizeScanGeneration == generation)
                        self.stateLock.unlock()
                        if !isCurrent { return }

                        let bytes = ArchiveTransfer.allocatedBytes(at: folder.externalPath)
                        DriveManager.storeCachedSize(bytes, for: folder.externalPath, persist: false)
                        updatesSincePersist += 1
                        if updatesSincePersist >= 4 {
                            DriveManager.persistSizeCache()
                            updatesSincePersist = 0
                        }

                        let targetLocalPath = folder.localPath
                        DispatchQueue.main.async {
                            if let idx = self.managedFolders.firstIndex(where: { $0.localPath == targetLocalPath }) {
                                self.managedFolders[idx].estimatedBytes = bytes
                            }
                        }
                    }
                    DriveManager.persistSizeCache()
                }
            }
        }
    }

    func scanMovableAppsAsync() {
        DispatchQueue.main.async { self.isScanningApps = true }
        scanQueue.async { [weak self] in
            guard let self else { return }
            let managedNames = Set(self.apps.map { $0.appFileName })
            let existingData = self.allManagedDataPaths()
            let found = DriveManager.scanMovableMacApps(
                managedFileNames: managedNames,
                existingManagedDataPaths: existingData
            )
            let foundNames = Set(found.map(\.appFileName))
            self.stateLock.lock()
            self.lastObservedMovableApps = foundNames
            self.stateLock.unlock()
            DispatchQueue.main.async {
                self.installedMacApps = found
                self.isScanningApps = false
            }
        }
    }

    private func allManagedDataPaths() -> Set<String> {
        var paths = Set<String>()
        for app in apps {
            for dd in app.dataDirs {
                paths.insert(dd.symlinkPath)
            }
        }
        for folder in configuredFolders {
            paths.insert(folder.localPath)
        }
        for folder in managedFolders {
            paths.insert(folder.localPath)
        }
        return paths
    }

    // MARK: - Data Directory Helpers (APFS-Safe & Sandbox In-Place Safe)

    private func isRealDirectory(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private func isRealNonEmptyDirectory(_ path: String) -> Bool {
        guard isRealDirectory(path) else { return false }
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        return !items.isEmpty
    }

    /// Atomically replaces a real directory with an empty directory of the same permissions (for sandboxed in-place offload).
    private func replaceDirectoryWithEmptyDir(at path: String) -> Bool {
        let fm = FileManager.default
        var st = stat()
        let perms = (lstat(path, &st) == 0) ? (st.st_mode & 0o777) : 0o700
        let emptyTmp = "\(path).appstage_empty_\(UUID().uuidString.prefix(6))"
        let backupOld = "\(path).appstage_old_\(UUID().uuidString.prefix(6))"
        ArchiveTransfer.forceRemove(emptyTmp)
        ArchiveTransfer.forceRemove(backupOld)
        do {
            try fm.createDirectory(
                atPath: emptyTmp,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: perms)]
            )
            try fm.moveItem(atPath: path, toPath: backupOld)
            try fm.moveItem(atPath: emptyTmp, toPath: path)
            ArchiveTransfer.forceRemove(backupOld)
            return true
        } catch {
            if !fm.fileExists(atPath: path) && fm.fileExists(atPath: backupOld) {
                try? fm.moveItem(atPath: backupOld, toPath: path)
            }
            ArchiveTransfer.forceRemove(emptyTmp)
            return false
        }
    }

    /// Atomically swaps a prepared staging directory into `targetPath` (over an existing empty or old directory).
    private func swapPreparedDirectory(_ preparedTmp: String, into targetPath: String) -> Bool {
        let fm = FileManager.default
        let backupOld = "\(targetPath).appstage_swap_\(UUID().uuidString.prefix(6))"
        ArchiveTransfer.forceRemove(backupOld)
        do {
            let parent = (targetPath as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
            var existed = false
            var st = stat()
            if lstat(targetPath, &st) == 0 {
                existed = true
                try fm.moveItem(atPath: targetPath, toPath: backupOld)
            }
            try fm.moveItem(atPath: preparedTmp, toPath: targetPath)
            if existed {
                ArchiveTransfer.forceRemove(backupOld)
            }
            return true
        } catch {
            if !fm.fileExists(atPath: targetPath) && fm.fileExists(atPath: backupOld) {
                try? fm.moveItem(atPath: backupOld, toPath: targetPath)
            }
            ArchiveTransfer.forceRemove(preparedTmp)
            return false
        }
    }

    private func sanitizeSlugPart(_ raw: String) -> String {
        let s = raw.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return s.isEmpty ? "data" : s
    }

    private func uniqueDataSlug(appName: String, category: String, baseName: String, usedSlugs: inout Set<String>) -> String {
        let base = "\(sanitizeSlugPart(appName))-\(sanitizeSlugPart(category))-\(sanitizeSlugPart(baseName))"
        var candidate = base
        var n = 2
        while usedSlugs.contains(candidate.lowercased()) {
            candidate = "\(base)-\(n)"
            n += 1
        }
        usedSlugs.insert(candidate.lowercased())
        return candidate
    }

    private func uniqueColdDataPath(
        drivePath: String,
        preferredSubfolder: String,
        slug: String,
        usedColdLower: inout Set<String>
    ) -> String {
        let preferred = "\(drivePath)/\(preferredSubfolder)"
        if !usedColdLower.contains(preferred.lowercased()) {
            usedColdLower.insert(preferred.lowercased())
            return preferred
        }
        let parent = (preferred as NSString).deletingLastPathComponent
        var candidate = "\(parent)/\(slug)"
        var n = 2
        while usedColdLower.contains(candidate.lowercased()) {
            candidate = "\(parent)/\(slug)-\(n)"
            n += 1
        }
        usedColdLower.insert(candidate.lowercased())
        return candidate
    }

    private func bundleNamesForApp(_ app: ManagedApp) -> (bundleName: String?, bundleDisplayName: String?) {
        let candidatePlists = [
            "\(app.activeAppPath)/Contents/Info.plist",
            "\(stubsDir)/\(app.appFileName)/Contents/Info.plist"
        ]
        for plistPath in candidatePlists {
            if let info = NSDictionary(contentsOfFile: plistPath) {
                let bn = info["CFBundleName"] as? String
                let bdn = info["CFBundleDisplayName"] as? String
                if bn != nil || bdn != nil {
                    return (bn, bdn)
                }
            }
        }
        return (nil, nil)
    }

    /// Discovers and offloads any newly created local data directories for an already-managed app (safe to call on offload or manually).
    private func discoverAndAdoptNewDataDirs(
        for app: ManagedApp,
        transferKey: String,
        transferTitle: String,
        iconPath: String,
        isCancellable: Bool
    ) -> (addedMappings: [DataDirMapping], addedBytes: Int64) {
        let fm = FileManager.default
        let names = bundleNamesForApp(app)
        let existingPaths = allManagedDataPaths()
        let discovered = DriveManager.discoverAppDataDirectories(
            appName: app.name,
            bundleName: names.bundleName,
            bundleDisplayName: names.bundleDisplayName,
            bundleIdentifier: app.bundleIdentifier,
            existingManagedPaths: existingPaths,
            computeSizes: true
        )
        guard !discovered.isEmpty else { return ([], 0) }

        var usedSlugs = Set(apps.flatMap { $0.dataDirs.map { $0.slug.lowercased() } })
        var usedColdLower = Set(apps.flatMap { $0.dataDirs.map { $0.coldPath.lowercased() } })
        var seenIdentities = Set<DriveManager.FileIdentity>()

        var addedMappings: [DataDirMapping] = []
        var addedBytes: Int64 = 0

        for detected in discovered {
            if isCancelled(transferKey) { break }
            guard let real = DriveManager.canonicalRealDirectory(at: detected.path) else { continue }
            if seenIdentities.contains(real.identity) { continue }
            seenIdentities.insert(real.identity)

            let srcData = real.canonicalPath
            let baseName = (srcData as NSString).lastPathComponent
            let slug = uniqueDataSlug(appName: app.name, category: detected.category, baseName: baseName, usedSlugs: &usedSlugs)
            let coldDataPath = uniqueColdDataPath(
                drivePath: app.drivePath,
                preferredSubfolder: detected.coldSubfolder,
                slug: slug,
                usedColdLower: &usedColdLower
            )
            let dataAAR = archivePath(for: coldDataPath)
            let dataSize = detected.sizeBytes > 0 ? detected.sizeBytes : ArchiveTransfer.allocatedBytes(at: srcData)

            let packOK = ArchiveTransfer.packArchive(
                srcDir: srcData,
                to: dataAAR,
                compression: compressionMode,
                excludeCaches: excludeDisposableCaches,
                expectedSourceBytes: dataSize,
                registerProcess: { self.registerProcess($0, forKey: transferKey) },
                unregisterProcess: { self.unregisterProcess(forKey: transferKey) },
                isCancelled: { self.isCancelled(transferKey) },
                onProgress: { upd in
                    self.upsertTransfer(ActiveTransfer(
                        id: transferKey,
                        title: transferTitle,
                        subtitle: "Saving new \(detected.label)…",
                        detail: upd.detailText,
                        progress: upd.fraction,
                        speedBytesPerSec: upd.speedBytesPerSec,
                        iconPath: iconPath,
                        isCancellable: isCancellable
                    ))
                },
                log: { self.log($0) }
            )
            guard packOK else {
                unlink(dataAAR)
                continue
            }

            try? fm.createDirectory(atPath: coldDataPath, withIntermediateDirectories: true)
            let finalized: Bool
            if detected.stageInPlace {
                finalized = replaceDirectoryWithEmptyDir(at: srcData)
            } else {
                let backupData = "\(srcData).appstage_old"
                ArchiveTransfer.forceRemove(backupData)
                do {
                    try fm.moveItem(atPath: srcData, toPath: backupData)
                    if ArchiveTransfer.atomicSymlink(target: coldDataPath, at: srcData) {
                        ArchiveTransfer.forceRemove(backupData)
                        finalized = true
                    } else {
                        try? fm.moveItem(atPath: backupData, toPath: srcData)
                        finalized = false
                    }
                } catch {
                    log("Skipped adopting data dir \(srcData): \(error)")
                    finalized = false
                }
            }

            if finalized {
                addedBytes += dataSize
                addedMappings.append(DataDirMapping(
                    slug: slug,
                    label: detected.label,
                    symlinkPath: srcData,
                    coldPath: coldDataPath,
                    stageInPlace: detected.stageInPlace
                ))
                log("Adopted new app data for \(app.name): \(srcData) (\(ByteCountFormatter.string(fromByteCount: dataSize, countStyle: .file)))")
            } else {
                unlink(dataAAR)
            }
        }

        return (addedMappings, addedBytes)
    }

    /// Manually scans and moves any newly created local data directories for an already-managed offloaded app.
    func adoptNewDataForApp(appFileName: String) {
        guard let app = apps.first(where: { $0.appFileName == appFileName }) else { return }
        if isAppRunning(app) {
            reportError("Please quit \(app.name) before moving its app data to \(app.driveName).")
            return
        }
        guard DriveManager.isVolumeMounted(for: app.coldAppPath) else {
            reportError("Connect \(app.driveName) to move \(app.name)'s data.")
            return
        }

        stateLock.lock()
        if inFlight.contains(app.appFileName) {
            stateLock.unlock()
            return
        }
        inFlight.insert(app.appFileName)
        stateLock.unlock()
        clearCancelled(app.appFileName)

        let iconPath = FileManager.default.fileExists(atPath: app.activeAppPath)
            ? app.activeAppPath
            : "\(stubsDir)/\(app.appFileName)"

        upsertTransfer(ActiveTransfer(
            id: app.appFileName,
            title: "Scanning \(app.name) Data",
            subtitle: "Checking for local app data on Mac SSD…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: iconPath,
            isCancellable: true
        ))

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(app.appFileName)
                self.stateLock.unlock()
                self.removeTransfer(id: app.appFileName)
                self.refreshDiskSpace()
                self.refreshFoldersAsync()
            }

            let adopted = self.discoverAndAdoptNewDataDirs(
                for: app,
                transferKey: app.appFileName,
                transferTitle: "Moving \(app.name) Data to \(app.driveName)",
                iconPath: iconPath,
                isCancellable: true
            )

            if !adopted.addedMappings.isEmpty {
                DispatchQueue.main.async {
                    if let idx = self.apps.firstIndex(where: { $0.appFileName == app.appFileName }) {
                        self.apps[idx].dataDirs.append(contentsOf: adopted.addedMappings)
                        self.apps[idx].stageDataDirs = true
                        self.apps[idx].estimatedBytes += adopted.addedBytes
                        self.saveConfig()
                    }
                }
                self.log("Adopted \(adopted.addedMappings.count) new data folder(s) for \(app.name) (\(ByteCountFormatter.string(fromByteCount: adopted.addedBytes, countStyle: .file)))")
            } else {
                self.log("No new unlinked local data folders found for \(app.name)")
            }
        }
    }

    func refreshAllAsync() {
        refreshDiskSpace()
        refreshFoldersAsync()
        scanMovableAppsAsync()
    }

    func runDriveSpeedTest(_ drivePath: String) {
        guard testingDrivePath == nil else { return }
        testingDrivePath = drivePath
        workQueue.async { [weak self] in
            let result = DriveManager.benchmarkDrive(at: drivePath)
            DispatchQueue.main.async {
                self?.testingDrivePath = nil
                if let result {
                    self?.speedResults[drivePath] = result
                }
            }
        }
    }

    // MARK: - Active Transfer Tracking & Cancellation

    private func upsertTransfer(_ transfer: ActiveTransfer) {
        DispatchQueue.main.async {
            if let idx = self.activeTransfers.firstIndex(where: { $0.id == transfer.id }) {
                self.activeTransfers[idx] = transfer
            } else {
                self.activeTransfers.append(transfer)
            }
        }
    }

    private func removeTransfer(id: String) {
        DispatchQueue.main.async {
            self.activeTransfers.removeAll { $0.id == id }
        }
    }

    func cancelTransfer(key: String) {
        stateLock.lock()
        cancelledKeys.insert(key)
        let proc = activeProcesses[key]
        stateLock.unlock()
        if let proc, proc.isRunning {
            // Ensure a SIGSTOP'd background transfer is resumed before SIGTERM so it terminates immediately
            resumeProcessTree(pid: proc.processIdentifier)
            proc.terminate()
            log("Cancelled transfer for \(key)")
        }
    }

    // MARK: - Per-Drive Priority I/O Scheduler (Prevents Concurrent HDD Thrashing)

    private func childPIDs(of parentPid: Int32) -> [Int32] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-P", "\(parentPid)"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return out.split(whereSeparator: { $0.isNewline || $0.isWhitespace }).compactMap { Int32($0) }
        } catch {
            return []
        }
    }

    private func pauseProcessTree(pid: Int32) {
        guard pid > 1 else { return }
        for child in childPIDs(of: pid) {
            _ = kill(child, SIGSTOP)
        }
        _ = kill(pid, SIGSTOP)
    }

    private func resumeProcessTree(pid: Int32) {
        guard pid > 1 else { return }
        _ = kill(pid, SIGCONT)
        for child in childPIDs(of: pid) {
            _ = kill(child, SIGCONT)
        }
    }

    private func pauseActiveProcess(forKey key: String) {
        stateLock.lock()
        let proc = activeProcesses[key]
        stateLock.unlock()
        if let proc, proc.isRunning {
            pauseProcessTree(pid: proc.processIdentifier)
        }
    }

    private func resumeActiveProcess(forKey key: String) {
        stateLock.lock()
        let proc = activeProcesses[key]
        stateLock.unlock()
        if let proc, proc.isRunning {
            resumeProcessTree(pid: proc.processIdentifier)
        }
    }

    /// Serializes heavy disk I/O per physical external volume so spinning USB HDDs always stream sequentially at full speed.
    /// Foreground launches (`.high`) immediately pause (SIGSTOP) any active background offload (`.low`) on the same drive
    /// and resume (SIGCONT) it seamlessly once the foreground launch finishes.
    private func withDriveIO<T>(path: String, priority: DriveIOPriority, key: String, _ body: () -> T) -> T {
        let root = DriveManager.volumeRoot(for: path)
        guard root != "/" else { return body() }

        var waitSem: DispatchSemaphore? = nil
        var lowToPause: String? = nil

        driveIOLock.lock()
        let slot = driveIOSlots[root] ?? {
            let s = DriveIOSlot()
            driveIOSlots[root] = s
            return s
        }()

        switch priority {
        case .high:
            if slot.activeHighKey == nil {
                slot.activeHighKey = key
                if let lowKey = slot.activeLowKey, !slot.lowPausedByHigh {
                    slot.lowPausedByHigh = true
                    lowToPause = lowKey
                }
            } else {
                let sem = DispatchSemaphore(value: 0)
                slot.highWaiters.append((key, sem))
                waitSem = sem
            }

        case .low:
            if slot.activeLowKey == nil && slot.activeHighKey == nil && slot.highWaiters.isEmpty {
                slot.activeLowKey = key
            } else {
                let sem = DispatchSemaphore(value: 0)
                slot.lowWaiters.append((key, sem))
                waitSem = sem
            }
        }
        driveIOLock.unlock()

        if let lowKey = lowToPause {
            pauseActiveProcess(forKey: lowKey)
            usleep(25_000) // 25ms for kernel disk queue to drain before foreground sequential read starts
        }
        if let sem = waitSem {
            sem.wait()
        }

        defer {
            var lowToResume: String? = nil
            var nextHighSem: DispatchSemaphore? = nil
            var nextLowSem: DispatchSemaphore? = nil

            driveIOLock.lock()
            if let slot = driveIOSlots[root] {
                switch priority {
                case .high:
                    if !slot.highWaiters.isEmpty {
                        let next = slot.highWaiters.removeFirst()
                        slot.activeHighKey = next.key
                        nextHighSem = next.sem
                    } else {
                        slot.activeHighKey = nil
                        if slot.lowPausedByHigh, let lowKey = slot.activeLowKey {
                            slot.lowPausedByHigh = false
                            lowToResume = lowKey
                        } else if slot.activeLowKey == nil && !slot.lowWaiters.isEmpty {
                            let next = slot.lowWaiters.removeFirst()
                            slot.activeLowKey = next.key
                            nextLowSem = next.sem
                        }
                    }
                case .low:
                    slot.activeLowKey = nil
                    slot.lowPausedByHigh = false
                    if slot.activeHighKey == nil && slot.highWaiters.isEmpty && !slot.lowWaiters.isEmpty {
                        let next = slot.lowWaiters.removeFirst()
                        slot.activeLowKey = next.key
                        nextLowSem = next.sem
                    }
                }
            }
            driveIOLock.unlock()

            if let lowKey = lowToResume {
                resumeActiveProcess(forKey: lowKey)
            }
            nextHighSem?.signal()
            nextLowSem?.signal()
        }

        return body()
    }

    private func isCancelled(_ key: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelledKeys.contains(key)
    }

    private func clearCancelled(_ key: String) {
        stateLock.lock()
        cancelledKeys.remove(key)
        stateLock.unlock()
    }

    private func registerProcess(_ proc: Process, forKey key: String) {
        stateLock.lock()
        activeProcesses[key] = proc
        stateLock.unlock()

        // If this low-priority key is currently preempted by a foreground launch on its drive, pause immediately
        var shouldPause = false
        driveIOLock.lock()
        for slot in driveIOSlots.values {
            if slot.activeLowKey == key && slot.lowPausedByHigh {
                shouldPause = true
                break
            }
        }
        driveIOLock.unlock()
        if shouldPause && proc.isRunning {
            pauseProcessTree(pid: proc.processIdentifier)
        }
    }

    private func unregisterProcess(forKey key: String) {
        stateLock.lock()
        activeProcesses.removeValue(forKey: key)
        stateLock.unlock()
    }

    // MARK: - App Inspection Helpers

    func isStubBundle(at path: String) -> Bool {
        let plistPath = "\(path)/Contents/Info.plist"
        guard let dict = NSDictionary(contentsOfFile: plistPath) else { return false }
        return (dict["AppStageStub"] as? Bool) == true
    }

    func archivePath(for coldPath: String) -> String {
        "\(coldPath).aar"
    }

    private func coldExists(at coldPath: String) -> Bool {
        guard DriveManager.isVolumeMounted(for: coldPath) else { return false }
        let fm = FileManager.default
        return fm.fileExists(atPath: archivePath(for: coldPath)) || fm.fileExists(atPath: coldPath)
    }

    private func unavailableDriveMessage(for coldPath: String, itemName: String) -> (title: String, detail: String) {
        let drive = (DriveManager.volumeRoot(for: coldPath) as NSString).lastPathComponent
        if let renamed = DriveManager.renamedMount(for: coldPath) {
            return (
                title: "\"\(drive)\" Mounted at Wrong Path",
                detail: "\"\(drive)\" is connected at \(renamed.mountPath) because a stale folder is blocking \(DriveManager.volumeRoot(for: coldPath)). Unmount \"\(drive)\", remove the empty/stale \(DriveManager.volumeRoot(for: coldPath)) folder, and reconnect."
            )
        }
        return (
            title: "Connect \"\(drive)\" to Open \(itemName)",
            detail: "\(itemName) is stored on \(drive). Plug in the drive and try again."
        )
    }

    private func isPIDAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private func recordAppPIDLease(_ pid: Int32?, for appFileName: String) {
        guard let pid, pid > 1 else { return }
        stateLock.lock()
        var set = leasedAppPIDs[appFileName] ?? []
        set.insert(pid)
        leasedAppPIDs[appFileName] = set
        stateLock.unlock()
    }

    private func hasLiveAppPIDLease(for appFileName: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard var set = leasedAppPIDs[appFileName], !set.isEmpty else { return false }
        set = set.filter { isPIDAlive($0) }
        leasedAppPIDs[appFileName] = set
        return !set.isEmpty
    }

    private func recordCLIPIDLease(_ pid: Int32?, for cliId: String) {
        guard let pid, pid > 1 else { return }
        stateLock.lock()
        var set = leasedCLIPIDs[cliId] ?? []
        set.insert(pid)
        leasedCLIPIDs[cliId] = set
        stateLock.unlock()
    }

    private func hasLiveCLIPIDLease(for cliId: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard var set = leasedCLIPIDs[cliId], !set.isEmpty else { return false }
        set = set.filter { isPIDAlive($0) }
        leasedCLIPIDs[cliId] = set
        return !set.isEmpty
    }

    private func notifySyncProgress(key: String, message: String) {
        stateLock.lock()
        let waiters = syncWaiters[key] ?? []
        stateLock.unlock()
        for w in waiters {
            w.onProgress(message)
        }
    }

    private func completeSyncWaiters(key: String, ok: Bool, payload: [String: Any]) {
        stateLock.lock()
        let waiters = syncWaiters.removeValue(forKey: key) ?? []
        stateLock.unlock()
        for w in waiters {
            w.onComplete(ok, payload)
        }
    }

    /// True if another running or pinned app/CLI holds a lease on the same shared data directory (e.g. ~/.cursor shared by Cursor.app and cursor-agent).
    private func isSharedDataDirInUse(_ dd: DataDirMapping, excludingApp: String? = nil, excludingCLI: String? = nil) -> Bool {
        let targetSlug = dd.slug.lowercased()
        let targetSym = dd.symlinkPath.lowercased()
        for otherApp in apps where otherApp.appFileName != excludingApp {
            let uses = otherApp.dataDirs.contains { $0.slug.lowercased() == targetSlug || $0.symlinkPath.lowercased() == targetSym }
            if uses && (otherApp.pinnedToNVMe || isAppRunning(otherApp)) {
                return true
            }
        }
        for otherCLI in cliApps where otherCLI.id != excludingCLI {
            let uses = otherCLI.dataDirs.contains { $0.slug.lowercased() == targetSlug || $0.symlinkPath.lowercased() == targetSym }
            guard uses else { continue }
            if otherCLI.pinnedToNVMe || isCLIRunning(otherCLI) {
                return true
            }
            if isT3CodeHoldActive {
                stateLock.lock()
                let staged = persistedState.stagedCLIs[otherCLI.id]?.isStagedOnNVMe == true
                stateLock.unlock()
                if staged {
                    return true
                }
            }
        }
        return false
    }

    /// Automatically upgrades any older stubs to carry the real `CFBundleIdentifier`, `CFBundleURLTypes`,
    /// `CFBundleDocumentTypes`, `--args` forwarding, and mirrored `AppStageExec` CLI/direct-exec shims
    /// (`Contents/MacOS/<RealExecutable>` and embedded CLI helpers).
    func upgradeLegacyStubsAsync() {
        let currentApps = self.apps
        guard !currentApps.isEmpty else { return }
        stubUpgradeQueue.async { [weak self] in
            guard let self else { return }
            var upgradedCount = 0
            for app in currentApps {
                let masterStub = "\(self.stubsDir)/\(app.appFileName)"
                let plistPath = "\(masterStub)/Contents/Info.plist"
                guard let info = NSDictionary(contentsOfFile: plistPath) else { continue }
                let curBID = (info["CFBundleIdentifier"] as? String) ?? ""
                let stubVer = (info["AppStageStubVersion"] as? Int) ?? 1
                let hasURLTypes = info["CFBundleURLTypes"] != nil
                let needsUpgrade = curBID.hasPrefix("com.appstage.stub.")
                    || curBID != app.bundleIdentifier
                    || stubVer < ArchiveTransfer.currentStubVersion
                    || (app.appFileName == "Helium.app" && !hasURLTypes)
                if needsUpgrade && DriveManager.isVolumeMounted(for: app.coldAppPath) {
                    if ArchiveTransfer.upgradeStubFromArchiveOrApp(
                        appFileName: app.appFileName,
                        displayName: app.name,
                        bundleIdentifier: app.bundleIdentifier,
                        coldAppPath: app.coldAppPath,
                        masterStubPath: masterStub,
                        activeAppPath: app.activeAppPath,
                        log: { self.log($0) }
                    ) {
                        upgradedCount += 1
                    }
                }
            }
            if upgradedCount > 0 {
                self.log("Upgraded \(upgradedCount) app launcher stubs (v\(ArchiveTransfer.currentStubVersion): direct exec, CLI helpers & --args)")
            }
        }
    }

    /// Detects whether an app is running — including self-bootstrapped runtimes like Discord Phoenix
    /// and terminal/CLI callers holding an active PID lease.
    /// Ignores transient `AppStageStub` launcher processes even though stubs share the real bundle ID.
    func isAppRunning(_ app: ManagedApp) -> Bool {
        if hasLiveAppPIDLease(for: app.appFileName) {
            return true
        }

        for running in NSWorkspace.shared.runningApplications {
            if running.executableURL?.lastPathComponent == "AppStageStub" {
                continue
            }
            if let bid = running.bundleIdentifier, bid == app.bundleIdentifier {
                return true
            }
            if let url = running.bundleURL, url.path == app.activeAppPath {
                return true
            }
        }

        // Check activeAppPath binary (skip if currently a stub bundle)
        if !isStubBundle(at: app.activeAppPath),
           pgrepMatches("^\(NSRegularExpression.escapedPattern(for: app.activeAppPath))/Contents/") {
            return true
        }

        // First-class T3 Code safety: also keep T3 Code staged while its server child or resource monitor is active
        if isT3CodeManagedApp(app), !isStubBundle(at: app.activeAppPath) {
            if pgrepMatches("t3-resource-monitor") || pgrepMatches("T3 Code.*app\\.asar/apps/server") {
                return true
            }
        }

        // Check staged or symlinked data dirs (crucial for Discord Phoenix!)
        for dd in app.dataDirs {
            let localData = "\(dataStagingDir)/\(dd.slug)/"
            if pgrepMatches(NSRegularExpression.escapedPattern(for: localData)) {
                return true
            }
            if pgrepMatches(NSRegularExpression.escapedPattern(for: "\(dd.symlinkPath)/")) {
                return true
            }
        }
        return false
    }

    private func pgrepMatches(_ pattern: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-f", pattern]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func syncInitialStatuses() {
        var initial: [String: AppLiveStatus] = [:]
        for app in apps {
            if app.pinnedToNVMe {
                initial[app.appFileName] = .pinnedOnNVMe
            } else if FileManager.default.fileExists(atPath: app.activeAppPath) && !isStubBundle(at: app.activeAppPath) {
                initial[app.appFileName] = .activeOnNVMe
            } else {
                initial[app.appFileName] = .offloaded
            }
        }
        var initialCLI: [String: AppLiveStatus] = [:]
        for cli in cliApps {
            if cli.pinnedToNVMe {
                initialCLI[cli.id] = .pinnedOnNVMe
            } else if persistedState.stagedCLIs[cli.id]?.isStagedOnNVMe == true {
                initialCLI[cli.id] = isT3CodeHoldActive ? .heldByHost(hostName: "T3 Code") : .activeOnNVMe
            } else {
                initialCLI[cli.id] = .offloaded
            }
        }
        DispatchQueue.main.async {
            self.statuses = initial
            self.cliStatuses = initialCLI
        }
    }

    private func setStatus(_ appFileName: String, _ status: AppLiveStatus) {
        DispatchQueue.main.async {
            self.statuses[appFileName] = status
        }
    }

    private func setCLIStatus(_ cliId: String, _ status: AppLiveStatus) {
        DispatchQueue.main.async {
            self.cliStatuses[cliId] = status
        }
    }

    // MARK: - 1. Managed App Stage & Launch (GUI + Direct CLI/Binary Sync Support)

    func stageAndLaunch(
        appFileName: String,
        urls: [String] = [],
        args: [String] = [],
        launchApp: Bool = true,
        callerPid: Int32? = nil,
        onProgress: ((String) -> Void)? = nil,
        completion: ((Bool, [String: Any]) -> Void)? = nil
    ) {
        guard let app = apps.first(where: { $0.appFileName == appFileName }) else {
            log("Unknown app requested: \(appFileName)")
            completion?(false, ["ok": false, "error": "Unknown managed app: \(appFileName)"])
            return
        }

        cancelGraceTimer(for: app.appFileName)
        recordAppPIDLease(callerPid, for: app.appFileName)

        if FileManager.default.fileExists(atPath: app.activeAppPath) && !isStubBundle(at: app.activeAppPath) {
            log("\(app.name) already on Mac SSD — launching directly")
            setStatus(app.appFileName, app.pinnedToNVMe ? .pinnedOnNVMe : .activeOnNVMe)
            if launchApp {
                openRealApp(app, urls: urls, args: args)
            }
            completion?(true, ["ok": true, "activeAppPath": app.activeAppPath])
            return
        }

        let waiterKey = "app:\(app.appFileName)"
        stateLock.lock()
        if inFlight.contains(app.appFileName) {
            if launchApp {
                if !urls.isEmpty {
                    var queued = pendingLaunchURLs[app.appFileName] ?? []
                    for u in urls where !queued.contains(u) { queued.append(u) }
                    pendingLaunchURLs[app.appFileName] = queued
                }
                if !args.isEmpty {
                    pendingLaunchArgs[app.appFileName] = args
                }
            }
            if let completion {
                syncWaiters[waiterKey, default: []].append(SyncWaiter(onProgress: onProgress ?? { _ in }, onComplete: completion))
            }
            stateLock.unlock()
            return
        }
        inFlight.insert(app.appFileName)
        pendingLaunchURLs.removeValue(forKey: app.appFileName)
        pendingLaunchArgs.removeValue(forKey: app.appFileName)
        if let completion {
            syncWaiters[waiterKey, default: []].append(SyncWaiter(onProgress: onProgress ?? { _ in }, onComplete: completion))
        }
        stateLock.unlock()
        clearCancelled(app.appFileName)

        if !coldExists(at: app.coldAppPath) {
            stateLock.lock()
            inFlight.remove(app.appFileName)
            stateLock.unlock()
            let msg = unavailableDriveMessage(for: app.coldAppPath, itemName: app.name)
            log("Cannot launch \(app.name): \(msg.title)")
            completeSyncWaiters(key: waiterKey, ok: false, payload: ["ok": false, "error": "\(msg.title). \(msg.detail)"])
            if launchApp {
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = msg.title
                    alert.informativeText = msg.detail
                    alert.alertStyle = .warning
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
            }
            return
        }

        let iconPath = FileManager.default.fileExists(atPath: "\(stubsDir)/\(app.appFileName)")
            ? "\(stubsDir)/\(app.appFileName)"
            : app.activeAppPath

        setStatus(app.appFileName, .staging(detail: "Loading…"))
        upsertTransfer(ActiveTransfer(
            id: app.appFileName,
            title: "Starting \(app.name)",
            subtitle: "Loading from \(app.driveName)…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: iconPath,
            isCancellable: true
        ))
        notifySyncProgress(key: waiterKey, message: "Loading \(app.name) from \(app.driveName) to Mac SSD…")

        if launchApp {
            DispatchQueue.main.async { [weak self] in
                HUDWindowController.shared.show(
                    title: "Starting \(app.name)",
                    subtitle: "Loading from \(app.driveName) to Mac SSD…",
                    iconPath: iconPath,
                    onCancel: { [weak self] in
                        self?.cancelTransfer(key: app.appFileName)
                    }
                )
            }
        }

        workQueue.async { [weak self] in
            guard let self else { return }
            var completedOK = false
            var completionPayload: [String: Any] = ["ok": false, "error": "Failed loading \(app.name)"]
            defer {
                self.stateLock.lock()
                self.inFlight.remove(app.appFileName)
                self.stateLock.unlock()
                self.removeTransfer(id: app.appFileName)
                if launchApp {
                    DispatchQueue.main.async { HUDWindowController.shared.hide() }
                }
                self.completeSyncWaiters(key: waiterKey, ok: completedOK, payload: completionPayload)
                self.refreshDiskSpace()
            }

            let t0 = Date()
            self.log("Staging \(app.name) to Mac SSD...")

            let makeProgressHandler: (String) -> (ArchiveTransfer.ProgressUpdate) -> Void = { [weak self] subtitle in
                return { [weak self] upd in
                    guard let self else { return }
                    let pct = upd.fraction.map { "\(Int($0 * 100))%" } ?? ""
                    self.setStatus(app.appFileName, .staging(detail: pct.isEmpty ? "Loading…" : "Loading \(pct)"))
                    self.upsertTransfer(ActiveTransfer(
                        id: app.appFileName,
                        title: "Starting \(app.name)",
                        subtitle: subtitle,
                        detail: upd.detailText,
                        progress: upd.fraction,
                        speedBytesPerSec: upd.speedBytesPerSec,
                        iconPath: iconPath,
                        isCancellable: true
                    ))
                    self.notifySyncProgress(key: waiterKey, message: "\(subtitle) \(upd.detailText)")
                    if launchApp {
                        DispatchQueue.main.async {
                            HUDWindowController.shared.update(subtitle: subtitle, detail: upd.detailText, progress: upd.fraction)
                        }
                    }
                }
            }

            // 1. Stage .app bundle (streaming .aar preferred; exclusive .high drive I/O!)
            let stagingAppPath = "/Applications/.\(app.appFileName).appstage_tmp"
            ArchiveTransfer.forceRemove(stagingAppPath)
            let appAAR = self.archivePath(for: app.coldAppPath)
            let appOK: Bool = self.withDriveIO(path: app.coldAppPath, priority: .high, key: app.appFileName) {
                if FileManager.default.fileExists(atPath: appAAR) {
                    return ArchiveTransfer.extractArchiveStreaming(
                        aarPath: appAAR,
                        to: stagingAppPath,
                        registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                        unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                        isCancelled: { self.isCancelled(app.appFileName) },
                        onProgress: makeProgressHandler("Loading \(app.name)…"),
                        log: { self.log($0) }
                    )
                } else {
                    return ArchiveTransfer.copyDirectory(
                        from: app.coldAppPath,
                        to: stagingAppPath,
                        deleteExtra: false,
                        excludeCaches: false,
                        expectedTotalBytes: app.dataDirs.isEmpty ? app.estimatedBytes : 0,
                        registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                        unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                        isCancelled: { self.isCancelled(app.appFileName) },
                        onProgress: makeProgressHandler("Loading \(app.name)…"),
                        log: { self.log($0) }
                    )
                }
            }

            if !appOK {
                ArchiveTransfer.forceRemove(stagingAppPath)
                let wasCancelled = self.isCancelled(app.appFileName)
                self.setStatus(app.appFileName, wasCancelled ? .offloaded : .error(message: "Load failed"))
                completionPayload = ["ok": false, "error": wasCancelled ? "Cancelled" : "Failed loading \(app.name) from \(app.driveName)"]
                return
            }

            // 2. Stage linked data dirs (streaming .aar preferred; sandboxed containers staged in-place!)
            var stagedSlugs: [String] = []
            self.stateLock.lock()
            let prevStagedSlugs = Set(self.persistedState.apps[app.appFileName]?.stagedDataSlugs ?? [])
            self.stateLock.unlock()

            if app.stageDataDirs && !app.dataDirs.isEmpty {
                for dd in app.dataDirs {
                    if self.isCancelled(app.appFileName) {
                        ArchiveTransfer.forceRemove(stagingAppPath)
                        self.setStatus(app.appFileName, .offloaded)
                        completionPayload = ["ok": false, "error": "Cancelled"]
                        return
                    }
                    let dataAAR = self.archivePath(for: dd.coldPath)
                    let hasAAR = FileManager.default.fileExists(atPath: dataAAR)
                    let hasDir = FileManager.default.fileExists(atPath: dd.coldPath)
                    guard hasAAR || hasDir else { continue }

                    if dd.stageInPlace {
                        // Sandboxed container dir: extract directly in-place (never symlink out of container!)
                        let alreadyStaged = prevStagedSlugs.contains(dd.slug) && self.isRealNonEmptyDirectory(dd.symlinkPath)
                        if alreadyStaged {
                            stagedSlugs.append(dd.slug)
                            continue
                        }
                        let tmpInPlace = "\(dd.symlinkPath).appstage_stage_\(UUID().uuidString.prefix(6))"
                        ArchiveTransfer.forceRemove(tmpInPlace)
                        let sub = "Loading \(dd.label)…"
                        let ok: Bool = self.withDriveIO(path: dd.coldPath, priority: .high, key: app.appFileName) {
                            if hasAAR {
                                return ArchiveTransfer.extractArchiveStreaming(
                                    aarPath: dataAAR,
                                    to: tmpInPlace,
                                    registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                                    unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                                    isCancelled: { self.isCancelled(app.appFileName) },
                                    onProgress: makeProgressHandler(sub),
                                    log: { self.log($0) }
                                )
                            } else {
                                return ArchiveTransfer.copyDirectory(
                                    from: dd.coldPath,
                                    to: tmpInPlace,
                                    deleteExtra: true,
                                    excludeCaches: self.excludeDisposableCaches,
                                    expectedTotalBytes: 0,
                                    registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                                    unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                                    isCancelled: { self.isCancelled(app.appFileName) },
                                    onProgress: makeProgressHandler(sub),
                                    log: { self.log($0) }
                                )
                            }
                        }

                        if !ok {
                            ArchiveTransfer.forceRemove(tmpInPlace)
                            if self.isCancelled(app.appFileName) {
                                ArchiveTransfer.forceRemove(stagingAppPath)
                                self.setStatus(app.appFileName, .offloaded)
                                completionPayload = ["ok": false, "error": "Cancelled"]
                                return
                            }
                            continue
                        }
                        if self.swapPreparedDirectory(tmpInPlace, into: dd.symlinkPath) {
                            stagedSlugs.append(dd.slug)
                        }
                    } else {
                        let localDataPath = "\(self.dataStagingDir)/\(dd.slug)"
                        let currentDest = try? FileManager.default.destinationOfSymbolicLink(atPath: dd.symlinkPath)
                        // If a real non-symlink dir appeared at symlinkPath while offloaded, don't clobber it
                        if currentDest == nil && self.isRealDirectory(dd.symlinkPath) {
                            stagedSlugs.append(dd.slug)
                            continue
                        }
                        if currentDest != localDataPath {
                            let sub = "Loading \(dd.label)…"
                            let ok: Bool = self.withDriveIO(path: dd.coldPath, priority: .high, key: app.appFileName) {
                                if hasAAR {
                                    return ArchiveTransfer.extractArchiveStreaming(
                                        aarPath: dataAAR,
                                        to: localDataPath,
                                        registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                                        unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                                        isCancelled: { self.isCancelled(app.appFileName) },
                                        onProgress: makeProgressHandler(sub),
                                        log: { self.log($0) }
                                    )
                                } else {
                                    return ArchiveTransfer.copyDirectory(
                                        from: dd.coldPath,
                                        to: localDataPath,
                                        deleteExtra: true,
                                        excludeCaches: self.excludeDisposableCaches,
                                        expectedTotalBytes: app.estimatedBytes,
                                        registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                                        unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                                        isCancelled: { self.isCancelled(app.appFileName) },
                                        onProgress: makeProgressHandler(sub),
                                        log: { self.log($0) }
                                    )
                                }
                            }

                            if !ok {
                                ArchiveTransfer.forceRemove(localDataPath)
                                if self.isCancelled(app.appFileName) {
                                    ArchiveTransfer.forceRemove(stagingAppPath)
                                    self.setStatus(app.appFileName, .offloaded)
                                    completionPayload = ["ok": false, "error": "Cancelled"]
                                    return
                                }
                                continue
                            }
                            if ArchiveTransfer.atomicSymlink(target: localDataPath, at: dd.symlinkPath) {
                                stagedSlugs.append(dd.slug)
                            }
                        } else {
                            stagedSlugs.append(dd.slug)
                        }
                    }
                }
            }

            // 3. Swap stub out and move real app into /Applications/<App>.app
            let backupStubPath = "/Applications/.\(app.appFileName).stub_out"
            ArchiveTransfer.forceRemove(backupStubPath)
            do {
                if FileManager.default.fileExists(atPath: app.activeAppPath) {
                    try FileManager.default.moveItem(atPath: app.activeAppPath, toPath: backupStubPath)
                }
                try FileManager.default.moveItem(atPath: stagingAppPath, toPath: app.activeAppPath)
                ArchiveTransfer.forceRemove(backupStubPath)
            } catch {
                self.log("Swap failed for \(app.name): \(error)")
                if !FileManager.default.fileExists(atPath: app.activeAppPath) &&
                   FileManager.default.fileExists(atPath: backupStubPath) {
                    try? FileManager.default.moveItem(atPath: backupStubPath, toPath: app.activeAppPath)
                }
                ArchiveTransfer.forceRemove(stagingAppPath)
                self.setStatus(app.appFileName, .error(message: "Swap failed"))
                completionPayload = ["ok": false, "error": "Swap failed for \(app.name): \(error.localizedDescription)"]
                return
            }

            self.stateLock.lock()
            let extraQueuedURLs = self.pendingLaunchURLs.removeValue(forKey: app.appFileName) ?? []
            let extraQueuedArgs = self.pendingLaunchArgs.removeValue(forKey: app.appFileName) ?? []
            self.persistedState.apps[app.appFileName] = PersistedAppState(
                appFileName: app.appFileName,
                isStagedOnNVMe: true,
                stagedDataSlugs: stagedSlugs,
                lastStagedAt: Date()
            )
            self.stateLock.unlock()
            self.saveState()

            // Refresh LaunchServices registration so macOS immediately dispatches URLs to the real binary
            ArchiveTransfer.registerWithLaunchServices(app.activeAppPath, unregister: false)

            var allURLs = urls
            for u in extraQueuedURLs where !allURLs.contains(u) { allURLs.append(u) }
            let allArgs = !args.isEmpty ? args : extraQueuedArgs

            let elapsed = String(format: "%.1f", Date().timeIntervalSince(t0))
            self.log("Loaded \(app.name) to Mac SSD in \(elapsed)s (data dirs: \(stagedSlugs.count), urls: \(allURLs.count), args: \(allArgs.count), launch: \(launchApp))")
            self.setStatus(app.appFileName, app.pinnedToNVMe ? .pinnedOnNVMe : .activeOnNVMe)

            completedOK = true
            completionPayload = ["ok": true, "activeAppPath": app.activeAppPath]

            if launchApp {
                self.openRealApp(app, urls: allURLs, args: allArgs)
            }
        }
    }

    private func openRealApp(_ app: ManagedApp, urls: [String], args: [String] = []) {
        DispatchQueue.main.async {
            let appURL = URL(fileURLWithPath: app.activeAppPath)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            if !args.isEmpty {
                config.arguments = args
            }
            let parsedURLs: [URL] = urls.compactMap { raw in
                if raw.contains("://"), let u = URL(string: raw) {
                    return u
                }
                return URL(fileURLWithPath: raw)
            }
            if !parsedURLs.isEmpty {
                NSWorkspace.shared.open(parsedURLs, withApplicationAt: appURL, configuration: config)
            } else {
                NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            }
        }
    }

    // MARK: - 2. Managed App Offload (Pack Fast .aar & Free Mac SSD)

    func offloadApp(appFileName: String, force: Bool = false) {
        guard let app = apps.first(where: { $0.appFileName == appFileName }) else { return }
        if app.pinnedToNVMe && !force { return }
        if isAppRunning(app) { return }

        let appIsStub = isStubBundle(at: app.activeAppPath)
        stateLock.lock()
        let persistedSlugs = Set(persistedState.apps[app.appFileName]?.stagedDataSlugs ?? [])
        stateLock.unlock()

        let hasStagedData = app.dataDirs.contains { dd in
            if dd.stageInPlace {
                return isRealNonEmptyDirectory(dd.symlinkPath) || persistedSlugs.contains(dd.slug)
            }
            let localPath = "\(dataStagingDir)/\(dd.slug)"
            let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: dd.symlinkPath)
            return dest == localPath || FileManager.default.fileExists(atPath: localPath) || isRealDirectory(dd.symlinkPath)
        }
        if appIsStub && !hasStagedData {
            setStatus(app.appFileName, .offloaded)
            return
        }

        guard DriveManager.isVolumeMounted(for: app.coldAppPath) else {
            log("Delaying offload of \(app.name): drive not mounted")
            return
        }
        for dd in app.dataDirs where !DriveManager.isVolumeMounted(for: dd.coldPath) {
            return
        }

        stateLock.lock()
        if inFlight.contains(app.appFileName) {
            stateLock.unlock()
            return
        }
        inFlight.insert(app.appFileName)
        stateLock.unlock()
        clearCancelled(app.appFileName)

        let iconPath = FileManager.default.fileExists(atPath: app.activeAppPath)
            ? app.activeAppPath
            : "\(stubsDir)/\(app.appFileName)"

        setStatus(app.appFileName, .offloading(detail: "Saving…"))
        upsertTransfer(ActiveTransfer(
            id: app.appFileName,
            title: "Freeing Space: \(app.name)",
            subtitle: "Saving to \(app.driveName)…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: iconPath,
            isCancellable: false
        ))

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(app.appFileName)
                self.stateLock.unlock()
                self.removeTransfer(id: app.appFileName)
                self.refreshDiskSpace()
            }

            let t0 = Date()
            self.log("Offloading \(app.name) back to \(app.driveName)...")
            if self.isAppRunning(app) {
                self.setStatus(app.appFileName, .activeOnNVMe)
                return
            }

            let fm = FileManager.default

            // 1. Pack .app bundle to single-file .aar if missing or updated, then swap stub in
            if fm.fileExists(atPath: app.activeAppPath) && !self.isStubBundle(at: app.activeAppPath) {
                let appAAR = self.archivePath(for: app.coldAppPath)
                let mtime: (String) -> Date? = { p in
                    (try? fm.attributesOfItem(atPath: p)[.modificationDate]) as? Date
                }

                let needPack: Bool
                if fm.fileExists(atPath: appAAR) {
                    let aarM = mtime(appAAR) ?? .distantPast
                    let plistM = mtime("\(app.activeAppPath)/Contents/Info.plist") ?? .distantPast
                    let asarM = mtime("\(app.activeAppPath)/Contents/Resources/app.asar") ?? .distantPast
                    needPack = max(plistM, asarM) > aarM
                } else {
                    needPack = true
                }

                if needPack {
                    self.setStatus(app.appFileName, .offloading(detail: "Packing app…"))
                    let ok = self.withDriveIO(path: app.coldAppPath, priority: .low, key: app.appFileName) {
                        ArchiveTransfer.packArchive(
                            srcDir: app.activeAppPath,
                            to: appAAR,
                            compression: self.compressionMode,
                            excludeCaches: false,
                            registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                            unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                            isCancelled: { self.isCancelled(app.appFileName) },
                            onProgress: { upd in
                                self.upsertTransfer(ActiveTransfer(
                                    id: app.appFileName,
                                    title: "Freeing Space: \(app.name)",
                                    subtitle: "Packing app archive…",
                                    detail: upd.detailText,
                                    progress: upd.fraction,
                                    speedBytesPerSec: upd.speedBytesPerSec,
                                    iconPath: iconPath,
                                    isCancellable: false
                                ))
                            },
                            log: { self.log($0) }
                        )
                    }
                    if ok {
                        if fm.fileExists(atPath: app.coldAppPath) {
                            ArchiveTransfer.forceRemove(app.coldAppPath)
                        }
                    } else if !fm.fileExists(atPath: app.coldAppPath) {
                        self.setStatus(app.appFileName, .error(message: "Save failed"))
                        return
                    }
                }

                // Ensure master stub exists (regenerate if missing)
                let masterStub = "\(self.stubsDir)/\(app.appFileName)"
                if !fm.fileExists(atPath: masterStub) {
                    _ = ArchiveTransfer.buildStubBundle(
                        fromRealApp: app.activeAppPath,
                        appFileName: app.appFileName,
                        displayName: app.name,
                        bundleIdentifier: app.bundleIdentifier,
                        destinationStubPath: masterStub,
                        log: { self.log($0) }
                    )
                }

                let tmpStub = "/Applications/.\(app.appFileName).stub_tmp"
                let oldReal = "/Applications/.\(app.appFileName).old_nvme"
                ArchiveTransfer.forceRemove(tmpStub)
                ArchiveTransfer.forceRemove(oldReal)

                do {
                    try fm.copyItem(atPath: masterStub, toPath: tmpStub)
                    try fm.moveItem(atPath: app.activeAppPath, toPath: oldReal)
                    try fm.moveItem(atPath: tmpStub, toPath: app.activeAppPath)
                    ArchiveTransfer.forceRemove(oldReal)
                    ArchiveTransfer.registerWithLaunchServices(app.activeAppPath, unregister: false)
                } catch {
                    self.log("Stub swap failed for \(app.name): \(error)")
                    if !fm.fileExists(atPath: app.activeAppPath) && fm.fileExists(atPath: oldReal) {
                        try? fm.moveItem(atPath: oldReal, toPath: app.activeAppPath)
                    }
                    ArchiveTransfer.forceRemove(tmpStub)
                    self.setStatus(app.appFileName, .error(message: "Swap failed"))
                    return
                }
            }

            // 2. Pack staged data dirs as fast single-file .aar archives, flip symlinks back (or empty in-place), free Mac SSD
            for dd in app.dataDirs {
                if self.isSharedDataDirInUse(dd, excludingApp: app.appFileName) {
                    self.log("Keeping shared data dir \(dd.label) on Mac SSD (used by an active CLI/app)")
                    continue
                }
                let dataAAR = self.archivePath(for: dd.coldPath)

                if dd.stageInPlace {
                    if self.isRealNonEmptyDirectory(dd.symlinkPath) || persistedSlugs.contains(dd.slug) {
                        self.setStatus(app.appFileName, .offloading(detail: "Saving \(dd.label)…"))
                        if self.isRealDirectory(dd.symlinkPath) {
                            let ok = self.withDriveIO(path: dd.coldPath, priority: .low, key: app.appFileName) {
                                ArchiveTransfer.packArchive(
                                    srcDir: dd.symlinkPath,
                                    to: dataAAR,
                                    compression: self.compressionMode,
                                    excludeCaches: self.excludeDisposableCaches,
                                    registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                                    unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                                    isCancelled: { self.isCancelled(app.appFileName) },
                                    onProgress: { upd in
                                        self.upsertTransfer(ActiveTransfer(
                                            id: app.appFileName,
                                            title: "Freeing Space: \(app.name)",
                                            subtitle: "Saving \(dd.label)…",
                                            detail: upd.detailText,
                                            progress: upd.fraction,
                                            speedBytesPerSec: upd.speedBytesPerSec,
                                            iconPath: iconPath,
                                            isCancellable: false
                                        ))
                                    },
                                    log: { self.log($0) }
                                )
                            }
                            guard ok else {
                                self.log("ERROR: Failed packing \(dd.label) — keeping Mac SSD copy safe")
                                self.setStatus(app.appFileName, .error(message: "Data save failed"))
                                return
                            }
                            if fm.fileExists(atPath: dd.coldPath) {
                                let existingItems = (try? fm.contentsOfDirectory(atPath: dd.coldPath)) ?? []
                                if !existingItems.isEmpty {
                                    ArchiveTransfer.forceRemove(dd.coldPath)
                                }
                            }
                            try? fm.createDirectory(atPath: dd.coldPath, withIntermediateDirectories: true)
                            _ = self.replaceDirectoryWithEmptyDir(at: dd.symlinkPath)
                        }
                    }
                    continue
                }

                let localDataPath = "\(self.dataStagingDir)/\(dd.slug)"
                let currentDest = try? fm.destinationOfSymbolicLink(atPath: dd.symlinkPath)
                let replacedWithRealDir = (currentDest == nil && self.isRealDirectory(dd.symlinkPath))

                if replacedWithRealDir || currentDest == localDataPath || fm.fileExists(atPath: localDataPath) {
                    self.setStatus(app.appFileName, .offloading(detail: "Saving \(dd.label)…"))
                    let sourceToPack: String? = replacedWithRealDir
                        ? dd.symlinkPath
                        : (fm.fileExists(atPath: localDataPath) ? localDataPath : nil)

                    if let srcDir = sourceToPack {
                        let ok = self.withDriveIO(path: dd.coldPath, priority: .low, key: app.appFileName) {
                            ArchiveTransfer.packArchive(
                                srcDir: srcDir,
                                to: dataAAR,
                                compression: self.compressionMode,
                                excludeCaches: self.excludeDisposableCaches,
                                registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                                unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                                isCancelled: { self.isCancelled(app.appFileName) },
                                onProgress: { upd in
                                    self.upsertTransfer(ActiveTransfer(
                                        id: app.appFileName,
                                        title: "Freeing Space: \(app.name)",
                                        subtitle: "Saving \(dd.label)…",
                                        detail: upd.detailText,
                                        progress: upd.fraction,
                                        speedBytesPerSec: upd.speedBytesPerSec,
                                        iconPath: iconPath,
                                        isCancellable: false
                                    ))
                                },
                                log: { self.log($0) }
                            )
                        }
                        guard ok else {
                            self.log("ERROR: Failed packing \(dd.label) — keeping Mac SSD copy safe")
                            self.setStatus(app.appFileName, .error(message: "Data save failed"))
                            return
                        }
                        self.upsertTransfer(ActiveTransfer(
                            id: app.appFileName,
                            title: "Freeing Space: \(app.name)",
                            subtitle: "Cleaning up old files…",
                            detail: "Finalizing…",
                            progress: nil,
                            speedBytesPerSec: 0,
                            iconPath: iconPath,
                            isCancellable: false
                        ))
                        // Only remove old cold dir if it still has unarchived files inside
                        if fm.fileExists(atPath: dd.coldPath) {
                            let existingItems = (try? fm.contentsOfDirectory(atPath: dd.coldPath)) ?? []
                            if !existingItems.isEmpty {
                                ArchiveTransfer.forceRemove(dd.coldPath)
                            }
                        }
                    }
                    if !fm.fileExists(atPath: dd.coldPath) {
                        try? fm.createDirectory(atPath: dd.coldPath, withIntermediateDirectories: true)
                    }
                    if replacedWithRealDir {
                        let backupData = "\(dd.symlinkPath).appstage_old"
                        ArchiveTransfer.forceRemove(backupData)
                        do {
                            try fm.moveItem(atPath: dd.symlinkPath, toPath: backupData)
                            if ArchiveTransfer.atomicSymlink(target: dd.coldPath, at: dd.symlinkPath) {
                                ArchiveTransfer.forceRemove(backupData)
                                ArchiveTransfer.forceRemove(localDataPath)
                            } else {
                                try? fm.moveItem(atPath: backupData, toPath: dd.symlinkPath)
                            }
                        } catch {
                            self.log("Could not re-link \(dd.symlinkPath): \(error)")
                        }
                    } else if ArchiveTransfer.atomicSymlink(target: dd.coldPath, at: dd.symlinkPath) {
                        ArchiveTransfer.forceRemove(localDataPath)
                    }
                }
            }

            // 3. Auto-adopt any newly created app data folders on Mac SSD (e.g. from first launch or new caches/containers)
            if !self.isAppRunning(app) {
                let adopted = self.discoverAndAdoptNewDataDirs(
                    for: app,
                    transferKey: app.appFileName,
                    transferTitle: "Freeing Space: \(app.name)",
                    iconPath: iconPath,
                    isCancellable: false
                )
                if !adopted.addedMappings.isEmpty {
                    DispatchQueue.main.async {
                        if let idx = self.apps.firstIndex(where: { $0.appFileName == app.appFileName }) {
                            self.apps[idx].dataDirs.append(contentsOf: adopted.addedMappings)
                            self.apps[idx].stageDataDirs = true
                            self.apps[idx].estimatedBytes += adopted.addedBytes
                            self.saveConfig()
                        }
                    }
                }
            }

            self.stateLock.lock()
            self.persistedState.apps[app.appFileName] = PersistedAppState(
                appFileName: app.appFileName,
                isStagedOnNVMe: false,
                stagedDataSlugs: [],
                lastStagedAt: nil
            )
            self.stateLock.unlock()
            self.saveState()

            let elapsed = String(format: "%.1f", Date().timeIntervalSince(t0))
            self.log("Offloaded \(app.name) back to \(app.driveName) in \(elapsed)s")
            self.setStatus(app.appFileName, .offloaded)
        }
    }

    // MARK: - 3. Move ANY Mac App onto External Drive (1-Click, Pure Swift!)

    func moveNewAppToDrive(_ info: InstalledAppInfo, toDrive drivePath: String, includeDataDirs: Bool = true) {
        let key = "newapp:\(info.appFileName)"
        guard DriveManager.isVolumeMounted(for: drivePath) else {
            reportError("Selected external drive is not connected.")
            return
        }

        // Refuse if currently running
        if isInstalledAppRunning(info) {
            reportError("Please quit \(info.name) before moving it to your external drive.")
            return
        }

        stateLock.lock()
        if inFlight.contains(key) {
            stateLock.unlock()
            return
        }
        inFlight.insert(key)
        ignoredAutoOffloadApps.remove(info.appFileName)
        pendingAutoOffloadApps.remove(info.appFileName)
        baselineApplications.insert(info.appFileName)
        stateLock.unlock()
        clearCancelled(key)

        let driveName = (drivePath as NSString).lastPathComponent
        upsertTransfer(ActiveTransfer(
            id: key,
            title: "Moving \(info.name) to \(driveName)",
            subtitle: "Packing app archive…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: info.path,
            isCancellable: true
        ))

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(key)
                self.stateLock.unlock()
                self.removeTransfer(id: key)
                self.refreshAllAsync()
            }

            let fm = FileManager.default
            let coldAppDir = "\(drivePath)/Applications"
            try? fm.createDirectory(atPath: coldAppDir, withIntermediateDirectories: true)
            let coldAppPath = "\(coldAppDir)/\(info.appFileName)"
            let appAAR = self.archivePath(for: coldAppPath)

            // 1. Pack .app directly into single-file .aar on external drive
            let ok = ArchiveTransfer.packArchive(
                srcDir: info.path,
                to: appAAR,
                compression: self.compressionMode,
                excludeCaches: false,
                expectedSourceBytes: info.sizeBytes,
                registerProcess: { self.registerProcess($0, forKey: key) },
                unregisterProcess: { self.unregisterProcess(forKey: key) },
                isCancelled: { self.isCancelled(key) },
                onProgress: { upd in
                    self.upsertTransfer(ActiveTransfer(
                        id: key,
                        title: "Moving \(info.name) to \(driveName)",
                        subtitle: "Packing app archive…",
                        detail: upd.detailText,
                        progress: upd.fraction,
                        speedBytesPerSec: upd.speedBytesPerSec,
                        iconPath: info.path,
                        isCancellable: true
                    ))
                },
                log: { self.log($0) }
            )
            guard ok else {
                unlink(appAAR)
                if !self.isCancelled(key) {
                    self.reportError("Could not pack \(info.name) to \(driveName).")
                }
                return
            }

            // 2. Build native Swift stub bundle BEFORE touching any local Mac files
            let masterStub = "\(self.stubsDir)/\(info.appFileName)"
            guard ArchiveTransfer.buildStubBundle(
                fromRealApp: info.path,
                appFileName: info.appFileName,
                displayName: info.name,
                bundleIdentifier: info.bundleIdentifier,
                destinationStubPath: masterStub,
                log: { self.log($0) }
            ) else {
                unlink(appAAR)
                self.reportError("Could not build launcher stub for \(info.name).")
                return
            }

            // 3. Pack all detected app data dirs to .aar FIRST (canonical inode dedupe; never mutates local SSD until swap succeeds)
            struct PackedDataCandidate {
                let detected: DetectedAppDataDir
                let canonicalPath: String
                let slug: String
                let coldDataPath: String
                let dataAAR: String
                let dataSize: Int64
            }
            var packedCandidates: [PackedDataCandidate] = []

            func cleanupPackedArchives() {
                unlink(appAAR)
                for p in packedCandidates {
                    unlink(p.dataAAR)
                }
            }

            if includeDataDirs {
                // Re-discover fresh right before packing so any data created since last scan is caught too
                let freshInfo = DriveManager.inspectMovableMacApp(
                    at: info.path,
                    managedFileNames: Set(self.apps.map(\.appFileName)),
                    existingManagedDataPaths: self.allManagedDataPaths(),
                    computeSizes: true
                )
                let candidates = freshInfo?.detectedDataDirs ?? info.detectedDataDirs

                var usedSlugs = Set(self.apps.flatMap { $0.dataDirs.map { $0.slug.lowercased() } })
                var usedColdLower = Set(self.apps.flatMap { $0.dataDirs.map { $0.coldPath.lowercased() } })
                var seenIdentities = Set<DriveManager.FileIdentity>()

                for detected in candidates {
                    if self.isCancelled(key) {
                        cleanupPackedArchives()
                        return
                    }
                    // Defense in depth: re-verify real non-symlink dir + unique inode right before packing
                    guard let real = DriveManager.canonicalRealDirectory(at: detected.path) else { continue }
                    if seenIdentities.contains(real.identity) { continue }
                    seenIdentities.insert(real.identity)

                    let srcData = real.canonicalPath
                    let baseName = (srcData as NSString).lastPathComponent
                    let slug = self.uniqueDataSlug(
                        appName: info.name,
                        category: detected.category,
                        baseName: baseName,
                        usedSlugs: &usedSlugs
                    )
                    let coldDataPath = self.uniqueColdDataPath(
                        drivePath: drivePath,
                        preferredSubfolder: detected.coldSubfolder,
                        slug: slug,
                        usedColdLower: &usedColdLower
                    )
                    let dataAAR = self.archivePath(for: coldDataPath)
                    let dataSize = detected.sizeBytes > 0 ? detected.sizeBytes : ArchiveTransfer.allocatedBytes(at: srcData)

                    let dataOK = ArchiveTransfer.packArchive(
                        srcDir: srcData,
                        to: dataAAR,
                        compression: self.compressionMode,
                        excludeCaches: self.excludeDisposableCaches,
                        expectedSourceBytes: dataSize,
                        registerProcess: { self.registerProcess($0, forKey: key) },
                        unregisterProcess: { self.unregisterProcess(forKey: key) },
                        isCancelled: { self.isCancelled(key) },
                        onProgress: { upd in
                            self.upsertTransfer(ActiveTransfer(
                                id: key,
                                title: "Moving \(info.name) to \(driveName)",
                                subtitle: "Packing \(detected.label)…",
                                detail: upd.detailText,
                                progress: upd.fraction,
                                speedBytesPerSec: upd.speedBytesPerSec,
                                iconPath: info.path,
                                isCancellable: true
                            ))
                        },
                        log: { self.log($0) }
                    )
                    if self.isCancelled(key) {
                        unlink(dataAAR)
                        cleanupPackedArchives()
                        return
                    }
                    if dataOK {
                        packedCandidates.append(PackedDataCandidate(
                            detected: detected,
                            canonicalPath: srcData,
                            slug: slug,
                            coldDataPath: coldDataPath,
                            dataAAR: dataAAR,
                            dataSize: dataSize
                        ))
                    } else {
                        unlink(dataAAR)
                    }
                }
            }

            // 4. Swap stub into /Applications (if this fails, Mac data dirs remain 100% untouched!)
            let tmpStub = "/Applications/.\(info.appFileName).stub_tmp"
            let oldReal = "/Applications/.\(info.appFileName).old_nvme"
            ArchiveTransfer.forceRemove(tmpStub)
            ArchiveTransfer.forceRemove(oldReal)

            do {
                try fm.copyItem(atPath: masterStub, toPath: tmpStub)
                try fm.moveItem(atPath: info.path, toPath: oldReal)
                try fm.moveItem(atPath: tmpStub, toPath: info.path)
                ArchiveTransfer.forceRemove(oldReal)
                ArchiveTransfer.registerWithLaunchServices(info.path, unregister: false)
            } catch {
                if !fm.fileExists(atPath: info.path) && fm.fileExists(atPath: oldReal) {
                    try? fm.moveItem(atPath: oldReal, toPath: info.path)
                }
                ArchiveTransfer.forceRemove(tmpStub)
                cleanupPackedArchives()
                self.reportError("Could not replace \(info.appFileName) in /Applications: \(error.localizedDescription)")
                return
            }

            // 5. Finalize packed data dirs on Mac SSD (symlink regular dirs; empty sandboxed container dirs in-place)
            var mappedDataDirs: [DataDirMapping] = []
            var totalBytes = info.sizeBytes
            for p in packedCandidates {
                try? fm.createDirectory(atPath: p.coldDataPath, withIntermediateDirectories: true)
                let finalized: Bool
                if p.detected.stageInPlace {
                    finalized = self.replaceDirectoryWithEmptyDir(at: p.canonicalPath)
                } else {
                    let backupData = "\(p.canonicalPath).appstage_old"
                    ArchiveTransfer.forceRemove(backupData)
                    do {
                        try fm.moveItem(atPath: p.canonicalPath, toPath: backupData)
                        if ArchiveTransfer.atomicSymlink(target: p.coldDataPath, at: p.canonicalPath) {
                            ArchiveTransfer.forceRemove(backupData)
                            finalized = true
                        } else {
                            try? fm.moveItem(atPath: backupData, toPath: p.canonicalPath)
                            finalized = false
                        }
                    } catch {
                        self.log("Skipped data dir \(p.canonicalPath): \(error)")
                        finalized = false
                    }
                }
                if finalized {
                    totalBytes += p.dataSize
                    mappedDataDirs.append(DataDirMapping(
                        slug: p.slug,
                        label: p.detected.label,
                        symlinkPath: p.canonicalPath,
                        coldPath: p.coldDataPath,
                        stageInPlace: p.detected.stageInPlace
                    ))
                } else {
                    unlink(p.dataAAR)
                }
            }

            let managed = ManagedApp(
                name: info.name,
                appFileName: info.appFileName,
                bundleIdentifier: info.bundleIdentifier,
                coldAppPath: coldAppPath,
                activeAppPath: info.path,
                dataDirs: mappedDataDirs,
                pinnedToNVMe: false,
                autoOffload: true,
                stageDataDirs: !mappedDataDirs.isEmpty,
                gracePeriodSeconds: self.defaultGraceSeconds,
                estimatedBytes: totalBytes
            )

            DispatchQueue.main.async {
                self.apps.removeAll { $0.appFileName == managed.appFileName }
                self.apps.append(managed)
                self.apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                self.statuses[managed.appFileName] = .offloaded
                self.saveConfig()
            }
            self.log("Moved \(info.name) (\(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)), \(mappedDataDirs.count) data dir(s)) to \(driveName)")
        }
    }

    // MARK: - 4. Permanently Restore App Back to Mac SSD

    func restoreAppToMac(_ app: ManagedApp) {
        if isAppRunning(app) {
            reportError("Please quit \(app.name) before moving it back to your Mac.")
            return
        }
        guard DriveManager.isVolumeMounted(for: app.coldAppPath) else {
            reportError("Connect \(app.driveName) to move \(app.name) back to your Mac.")
            return
        }

        stateLock.lock()
        if inFlight.contains(app.appFileName) {
            stateLock.unlock()
            return
        }
        inFlight.insert(app.appFileName)
        // Mark restored app as user-chosen to stay on Mac so auto-offload never immediately moves it back
        baselineApplications.insert(app.appFileName)
        ignoredAutoOffloadApps.insert(app.appFileName)
        pendingAutoOffloadApps.remove(app.appFileName)
        stateLock.unlock()
        clearCancelled(app.appFileName)

        let iconPath = "\(stubsDir)/\(app.appFileName)"
        setStatus(app.appFileName, .staging(detail: "Moving back…"))
        upsertTransfer(ActiveTransfer(
            id: app.appFileName,
            title: "Moving \(app.name) Back to Mac",
            subtitle: "Restoring from \(app.driveName)…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: iconPath,
            isCancellable: true
        ))

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(app.appFileName)
                self.stateLock.unlock()
                self.removeTransfer(id: app.appFileName)
                self.refreshAllAsync()
            }

            let fm = FileManager.default

            // 1. Restore real .app if currently stubbed
            if self.isStubBundle(at: app.activeAppPath) || !fm.fileExists(atPath: app.activeAppPath) {
                let tmpRestore = "/Applications/.\(app.appFileName).restore_tmp"
                ArchiveTransfer.forceRemove(tmpRestore)
                let appAAR = self.archivePath(for: app.coldAppPath)
                let ok: Bool
                if fm.fileExists(atPath: appAAR) {
                    ok = ArchiveTransfer.extractArchiveStreaming(
                        aarPath: appAAR,
                        to: tmpRestore,
                        registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                        unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                        isCancelled: { self.isCancelled(app.appFileName) },
                        onProgress: { upd in
                            self.upsertTransfer(ActiveTransfer(
                                id: app.appFileName,
                                title: "Moving \(app.name) Back to Mac",
                                subtitle: "Restoring app…",
                                detail: upd.detailText,
                                progress: upd.fraction,
                                speedBytesPerSec: upd.speedBytesPerSec,
                                iconPath: iconPath,
                                isCancellable: true
                            ))
                        },
                        log: { self.log($0) }
                    )
                } else {
                    ok = ArchiveTransfer.copyDirectory(
                        from: app.coldAppPath,
                        to: tmpRestore,
                        deleteExtra: false,
                        excludeCaches: false,
                        expectedTotalBytes: app.estimatedBytes,
                        registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                        unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                        isCancelled: { self.isCancelled(app.appFileName) },
                        onProgress: { upd in
                            self.upsertTransfer(ActiveTransfer(
                                id: app.appFileName,
                                title: "Moving \(app.name) Back to Mac",
                                subtitle: "Restoring app…",
                                detail: upd.detailText,
                                progress: upd.fraction,
                                speedBytesPerSec: upd.speedBytesPerSec,
                                iconPath: iconPath,
                                isCancellable: true
                            ))
                        },
                        log: { self.log($0) }
                    )
                }
                guard ok else {
                    ArchiveTransfer.forceRemove(tmpRestore)
                    self.setStatus(app.appFileName, .offloaded)
                    return
                }

                let oldStub = "/Applications/.\(app.appFileName).stub_rm"
                ArchiveTransfer.forceRemove(oldStub)
                do {
                    if fm.fileExists(atPath: app.activeAppPath) {
                        try fm.moveItem(atPath: app.activeAppPath, toPath: oldStub)
                    }
                    try fm.moveItem(atPath: tmpRestore, toPath: app.activeAppPath)
                    ArchiveTransfer.forceRemove(oldStub)
                } catch {
                    if !fm.fileExists(atPath: app.activeAppPath) && fm.fileExists(atPath: oldStub) {
                        try? fm.moveItem(atPath: oldStub, toPath: app.activeAppPath)
                    }
                    ArchiveTransfer.forceRemove(tmpRestore)
                    self.reportError("Failed restoring \(app.name): \(error.localizedDescription)")
                    return
                }
            }

            // 2. Restore any symlinked or in-place data dirs back to real local folders
            for dd in app.dataDirs {
                if dd.stageInPlace && self.isRealNonEmptyDirectory(dd.symlinkPath) {
                    // Already populated locally inside sandbox container
                    unlink(self.archivePath(for: dd.coldPath))
                    ArchiveTransfer.forceRemove(dd.coldPath)
                    continue
                }

                let localStage = "\(self.dataStagingDir)/\(dd.slug)"
                let tmpData = "\(dd.symlinkPath).appstage_restore_tmp"
                ArchiveTransfer.forceRemove(tmpData)

                if !dd.stageInPlace && fm.fileExists(atPath: localStage) {
                    try? fm.moveItem(atPath: localStage, toPath: tmpData)
                } else if fm.fileExists(atPath: self.archivePath(for: dd.coldPath)) {
                    _ = ArchiveTransfer.extractArchiveStreaming(
                        aarPath: self.archivePath(for: dd.coldPath),
                        to: tmpData,
                        registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                        unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                        isCancelled: { self.isCancelled(app.appFileName) },
                        onProgress: { upd in
                            self.upsertTransfer(ActiveTransfer(
                                id: app.appFileName,
                                title: "Moving \(app.name) Back to Mac",
                                subtitle: "Restoring \(dd.label)…",
                                detail: upd.detailText,
                                progress: upd.fraction,
                                speedBytesPerSec: upd.speedBytesPerSec,
                                iconPath: iconPath,
                                isCancellable: true
                            ))
                        },
                        log: { self.log($0) }
                    )
                } else if fm.fileExists(atPath: dd.coldPath) {
                    _ = ArchiveTransfer.copyDirectory(
                        from: dd.coldPath,
                        to: tmpData,
                        deleteExtra: false,
                        excludeCaches: false,
                        expectedTotalBytes: 0,
                        registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                        unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                        isCancelled: { self.isCancelled(app.appFileName) },
                        onProgress: nil,
                        log: { self.log($0) }
                    )
                }

                if fm.fileExists(atPath: tmpData) {
                    if self.swapPreparedDirectory(tmpData, into: dd.symlinkPath) {
                        unlink(self.archivePath(for: dd.coldPath))
                        ArchiveTransfer.forceRemove(dd.coldPath)
                    }
                }
            }

            // 3. Clean up external app archive, cold dir, and master stub
            unlink(self.archivePath(for: app.coldAppPath))
            ArchiveTransfer.forceRemove(app.coldAppPath)
            ArchiveTransfer.forceRemove("\(self.stubsDir)/\(app.appFileName)")

            DispatchQueue.main.async {
                self.apps.removeAll { $0.appFileName == app.appFileName }
                self.statuses.removeValue(forKey: app.appFileName)
                self.saveConfig()
            }
            self.log("Restored \(app.name) permanently back to Mac SSD")
        }
    }

    // MARK: - 5. Optimize All Unarchived Cold Apps into Fast Single-File .aar Archives

    func optimizeAllColdApps() {
        let key = "optimize-all"
        stateLock.lock()
        if inFlight.contains(key) {
            stateLock.unlock()
            return
        }
        inFlight.insert(key)
        stateLock.unlock()
        clearCancelled(key)

        let targets = apps.filter { needsArchiveOptimization($0) }
        guard !targets.isEmpty else {
            stateLock.lock()
            inFlight.remove(key)
            stateLock.unlock()
            return
        }

        upsertTransfer(ActiveTransfer(
            id: key,
            title: "Optimizing \(targets.count) Apps for Fast Launch",
            subtitle: "Converting to sequential archives…",
            detail: "",
            progress: 0,
            speedBytesPerSec: 0,
            iconPath: nil,
            isCancellable: true
        ))

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(key)
                self.stateLock.unlock()
                self.removeTransfer(id: key)
                self.refreshDiskSpace()
            }

            let fm = FileManager.default
            for (idx, app) in targets.enumerated() {
                if self.isCancelled(key) { break }
                let label = "(\(idx + 1)/\(targets.count)) \(app.name)"

                // Pack cold .app if not yet archived
                let appAAR = self.archivePath(for: app.coldAppPath)
                if fm.fileExists(atPath: app.coldAppPath) && !fm.fileExists(atPath: appAAR) {
                    let ok = ArchiveTransfer.packArchive(
                        srcDir: app.coldAppPath,
                        to: appAAR,
                        compression: self.compressionMode,
                        excludeCaches: false,
                        registerProcess: { self.registerProcess($0, forKey: key) },
                        unregisterProcess: { self.unregisterProcess(forKey: key) },
                        isCancelled: { self.isCancelled(key) },
                        onProgress: { upd in
                            let overall = (Double(idx) + (upd.fraction ?? 0)) / Double(targets.count)
                            self.upsertTransfer(ActiveTransfer(
                                id: key,
                                title: "Optimizing Apps for Fast Launch",
                                subtitle: "Packing \(label)…",
                                detail: upd.detailText,
                                progress: overall,
                                speedBytesPerSec: upd.speedBytesPerSec,
                                iconPath: "\(self.stubsDir)/\(app.appFileName)",
                                isCancellable: true
                            ))
                        },
                        log: { self.log($0) }
                    )
                    if ok {
                        ArchiveTransfer.forceRemove(app.coldAppPath)
                    }
                }

                // Pack cold data dirs if not running and not yet archived
                if !self.isAppRunning(app) {
                    for dd in app.dataDirs {
                        if self.isCancelled(key) { break }
                        let dataAAR = self.archivePath(for: dd.coldPath)
                        if fm.fileExists(atPath: dd.coldPath) && !fm.fileExists(atPath: dataAAR),
                           let items = try? fm.contentsOfDirectory(atPath: dd.coldPath), !items.isEmpty {
                            let ok = ArchiveTransfer.packArchive(
                                srcDir: dd.coldPath,
                                to: dataAAR,
                                compression: self.compressionMode,
                                excludeCaches: self.excludeDisposableCaches,
                                registerProcess: { self.registerProcess($0, forKey: key) },
                                unregisterProcess: { self.unregisterProcess(forKey: key) },
                                isCancelled: { self.isCancelled(key) },
                                onProgress: { upd in
                                    let overall = (Double(idx) + 0.5 + (upd.fraction ?? 0) * 0.5) / Double(targets.count)
                                    self.upsertTransfer(ActiveTransfer(
                                        id: key,
                                        title: "Optimizing Apps for Fast Launch",
                                        subtitle: "Packing \(dd.label)…",
                                        detail: upd.detailText,
                                        progress: overall,
                                        speedBytesPerSec: upd.speedBytesPerSec,
                                        iconPath: "\(self.stubsDir)/\(app.appFileName)",
                                        isCancellable: true
                                    ))
                                },
                                log: { self.log($0) }
                            )
                            if ok {
                                ArchiveTransfer.forceRemove(dd.coldPath)
                                try? fm.createDirectory(atPath: dd.coldPath, withIntermediateDirectories: true)
                            }
                        }
                    }
                }
            }
            self.log("Finished optimizing cold apps into sequential archives")
            DispatchQueue.main.async {
                self.objectWillChange.send()
            }
        }
    }

    // MARK: - 6. Move Preset OR Custom Folder to External Drive

    func offloadFolder(localPath rawPath: String, toDrive drivePath: String, presetKind: PresetFolderKind? = nil) {
        let fm = FileManager.default
        let localPath = (rawPath as NSString).standardizingPath
        let home = fm.homeDirectoryForCurrentUser.path

        // Guard against unsafe paths
        let forbidden: Set<String> = ["/", "/System", "/Library", "/Applications", "/Users", "/usr", "/bin", "/sbin", "/private", home]
        if forbidden.contains(localPath) || DriveManager.isExternalPath(localPath) {
            reportError("This folder cannot be moved to an external drive.")
            return
        }
        if (try? fm.destinationOfSymbolicLink(atPath: localPath)) != nil {
            reportError("This folder is already linked to an external drive.")
            return
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: localPath, isDirectory: &isDir), isDir.boolValue else {
            reportError("Folder not found: \(localPath)")
            return
        }
        guard DriveManager.isVolumeMounted(for: drivePath), fm.isWritableFile(atPath: drivePath) else {
            reportError("External drive is not connected or writable.")
            return
        }

        let key = "folder:\(localPath)"
        stateLock.lock()
        if inFlight.contains(key) {
            stateLock.unlock()
            return
        }
        inFlight.insert(key)
        stateLock.unlock()
        clearCancelled(key)

        let displayName = presetKind?.title ?? (localPath as NSString).lastPathComponent
        let driveName = (drivePath as NSString).lastPathComponent

        upsertTransfer(ActiveTransfer(
            id: key,
            title: "Moving \(displayName) to \(driveName)",
            subtitle: "Calculating size…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: localPath,
            isCancellable: true
        ))

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(key)
                self.stateLock.unlock()
                self.removeTransfer(id: key)
                DriveManager.invalidateSizeCache()
                self.refreshAllAsync()
            }

            let srcBytes = ArchiveTransfer.allocatedBytes(at: localPath)

            // Verify external drive has enough free space (+256 MB safety margin)
            if let vals = try? URL(fileURLWithPath: drivePath).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
                let free = vals.volumeAvailableCapacityForImportantUsage ?? Int64(vals.volumeAvailableCapacity ?? 0)
                if free < srcBytes + 256 * 1024 * 1024 {
                    self.reportError("Not enough free space on \(driveName) to move \(displayName).")
                    return
                }
            }

            // Pick a clean, non-clobbering destination on the external drive
            let baseDest: String
            if let presetKind {
                baseDest = "\(drivePath)/\(presetKind.relativeHomePath)"
            } else {
                let foldersRoot = "\(drivePath)/Folders"
                try? fm.createDirectory(atPath: foldersRoot, withIntermediateDirectories: true)
                baseDest = "\(foldersRoot)/\(displayName)"
            }

            var externalPath = baseDest
            if fm.fileExists(atPath: externalPath) {
                let existingItems = (try? fm.contentsOfDirectory(atPath: externalPath)) ?? ["nonempty"]
                let nonHidden = existingItems.filter { $0 != ".DS_Store" && $0 != ".localized" }
                if !nonHidden.isEmpty {
                    externalPath = "\(baseDest)-\(UUID().uuidString.prefix(5))"
                }
            }

            self.log("Moving folder \(localPath) (\(ByteCountFormatter.string(fromByteCount: srcBytes, countStyle: .file))) -> \(externalPath)")

            // 1. Copy entire folder safely to external drive
            let ok = ArchiveTransfer.copyDirectory(
                from: localPath,
                to: externalPath,
                deleteExtra: false,
                excludeCaches: false,
                expectedTotalBytes: srcBytes,
                registerProcess: { self.registerProcess($0, forKey: key) },
                unregisterProcess: { self.unregisterProcess(forKey: key) },
                isCancelled: { self.isCancelled(key) },
                onProgress: { upd in
                    self.upsertTransfer(ActiveTransfer(
                        id: key,
                        title: "Moving \(displayName) to \(driveName)",
                        subtitle: "Copying files to \(driveName)…",
                        detail: upd.detailText,
                        progress: upd.fraction,
                        speedBytesPerSec: upd.speedBytesPerSec,
                        iconPath: localPath,
                        isCancellable: true
                    ))
                },
                log: { self.log($0) }
            )

            guard ok else {
                if self.isCancelled(key) {
                    ArchiveTransfer.forceRemove(externalPath)
                } else {
                    self.reportError("Copy failed for \(displayName). Your original folder on Mac was left untouched.")
                }
                return
            }

            // 2. Safely strip deny-delete ACL (standard on ~/Pictures, ~/Documents, ~/Desktop) and swap to symlink
            ArchiveTransfer.stripACL(at: localPath)
            let backupPath = "\(localPath).appstage_backup_\(UUID().uuidString.prefix(5))"
            do {
                try fm.moveItem(atPath: localPath, toPath: backupPath)
            } catch {
                self.reportError("macOS blocked moving \(displayName) (\(error.localizedDescription)). Check Full Disk Access or iCloud settings.")
                ArchiveTransfer.forceRemove(externalPath)
                return
            }

            guard ArchiveTransfer.atomicSymlink(target: externalPath, at: localPath) else {
                try? fm.moveItem(atPath: backupPath, toPath: localPath)
                self.reportError("Could not link \(displayName) to \(driveName). Original folder restored.")
                return
            }

            // 3. Symlink is live & verified -> remove old local backup to reclaim Mac SSD space!
            ArchiveTransfer.forceRemove(backupPath)

            let record = ManagedFolder(
                name: displayName,
                localPath: localPath,
                externalPath: externalPath,
                drivePath: drivePath,
                presetKind: presetKind,
                category: presetKind != nil ? "Mac Folder" : "Custom",
                estimatedBytes: srcBytes,
                addedAt: Date()
            )
            self.stateLock.lock()
            self.configuredFolders.removeAll { $0.localPath == localPath }
            self.configuredFolders.append(record)
            self.stateLock.unlock()

            DispatchQueue.main.async {
                self.saveConfig()
            }
            self.log("Moved \(displayName) to \(driveName) and freed \(ByteCountFormatter.string(fromByteCount: srcBytes, countStyle: .file)) on Mac")
        }
    }

    // MARK: - 7. Restore Preset OR Custom Folder Back to Mac SSD

    func restoreFolderToMac(localPath: String, externalPath: String, displayName: String) {
        let fm = FileManager.default
        guard DriveManager.isVolumeMounted(for: externalPath), fm.fileExists(atPath: externalPath) else {
            let driveName = (DriveManager.volumeRoot(for: externalPath) as NSString).lastPathComponent
            reportError("Connect \(driveName) to move \(displayName) back to your Mac.")
            return
        }

        let key = "folder:\(localPath)"
        stateLock.lock()
        if inFlight.contains(key) {
            stateLock.unlock()
            return
        }
        inFlight.insert(key)
        stateLock.unlock()
        clearCancelled(key)

        upsertTransfer(ActiveTransfer(
            id: key,
            title: "Moving \(displayName) Back to Mac",
            subtitle: "Calculating size…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: externalPath,
            isCancellable: true
        ))

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(key)
                self.stateLock.unlock()
                self.removeTransfer(id: key)
                DriveManager.invalidateSizeCache()
                self.refreshAllAsync()
            }

            // If currently boosted on SSD, offload record cleanly first
            self.stateLock.lock()
            let boosted = self.persistedState.stagedFiles.values.first { $0.symlinkPath == localPath }
            self.stateLock.unlock()
            if let boosted {
                let tmpRestore = "\(localPath).appstage_restore_\(UUID().uuidString.prefix(5))"
                try? fm.moveItem(atPath: boosted.nvmePath, toPath: tmpRestore)
                unlink(localPath)
                try? fm.moveItem(atPath: tmpRestore, toPath: localPath)
                ArchiveTransfer.forceRemove(externalPath)
                self.stateLock.lock()
                self.persistedState.stagedFiles.removeValue(forKey: boosted.nvmePath)
                self.configuredFolders.removeAll { $0.localPath == localPath }
                self.stateLock.unlock()
                self.saveState()
                DispatchQueue.main.async { self.saveConfig() }
                self.log("Restored boosted folder \(displayName) permanently back to Mac")
                return
            }

            let srcBytes = ArchiveTransfer.allocatedBytes(at: externalPath)
            let internalInfo = DriveManager.internalStorage()
            if internalInfo.freeBytes < srcBytes + 512 * 1024 * 1024 {
                self.reportError("Not enough free space on your Mac to move \(displayName) back.")
                return
            }

            let tmpRestore = "\(localPath).appstage_restore_\(UUID().uuidString.prefix(5))"
            ArchiveTransfer.forceRemove(tmpRestore)

            let ok = ArchiveTransfer.copyDirectory(
                from: externalPath,
                to: tmpRestore,
                deleteExtra: false,
                excludeCaches: false,
                expectedTotalBytes: srcBytes,
                registerProcess: { self.registerProcess($0, forKey: key) },
                unregisterProcess: { self.unregisterProcess(forKey: key) },
                isCancelled: { self.isCancelled(key) },
                onProgress: { upd in
                    self.upsertTransfer(ActiveTransfer(
                        id: key,
                        title: "Moving \(displayName) Back to Mac",
                        subtitle: "Copying files to Mac SSD…",
                        detail: upd.detailText,
                        progress: upd.fraction,
                        speedBytesPerSec: upd.speedBytesPerSec,
                        iconPath: externalPath,
                        isCancellable: true
                    ))
                },
                log: { self.log($0) }
            )

            guard ok else {
                ArchiveTransfer.forceRemove(tmpRestore)
                if !self.isCancelled(key) {
                    self.reportError("Failed moving \(displayName) back to Mac. Your copy on the external drive is safe.")
                }
                return
            }

            // Atomically swap symlink -> restored local folder
            let oldLinkTarget = try? fm.destinationOfSymbolicLink(atPath: localPath)
            unlink(localPath)
            do {
                try fm.moveItem(atPath: tmpRestore, toPath: localPath)
            } catch {
                if let oldLinkTarget {
                    _ = ArchiveTransfer.atomicSymlink(target: oldLinkTarget, at: localPath)
                }
                ArchiveTransfer.forceRemove(tmpRestore)
                self.reportError("Failed replacing link for \(displayName): \(error.localizedDescription)")
                return
            }

            // Restore succeeded -> remove external copy to free space on external drive
            ArchiveTransfer.forceRemove(externalPath)

            self.stateLock.lock()
            self.configuredFolders.removeAll { $0.localPath == localPath }
            self.stateLock.unlock()
            DispatchQueue.main.async { self.saveConfig() }
            self.log("Moved \(displayName) back to Mac SSD")
        }
    }

    // MARK: - 7B. Migrate Folder Directly Between External Drives (e.g. extra <-> extra2)

    func transferFolderBetweenDrives(
        localPath: String,
        fromExternalPath: String,
        toDrive targetDrivePath: String,
        displayName: String,
        presetKind: PresetFolderKind? = nil
    ) {
        let fm = FileManager.default
        let sourceDrive = DriveManager.volumeRoot(for: fromExternalPath)
        guard sourceDrive != targetDrivePath else { return }
        guard DriveManager.isVolumeMounted(for: fromExternalPath), fm.fileExists(atPath: fromExternalPath) else {
            reportError("Source drive is not connected for \(displayName).")
            return
        }
        guard DriveManager.isVolumeMounted(for: targetDrivePath), fm.isWritableFile(atPath: targetDrivePath) else {
            reportError("Destination drive is not connected or writable.")
            return
        }

        let key = "folder:\(localPath)"
        stateLock.lock()
        if inFlight.contains(key) {
            stateLock.unlock()
            return
        }
        inFlight.insert(key)
        stateLock.unlock()
        clearCancelled(key)

        let srcDriveName = (sourceDrive as NSString).lastPathComponent
        let dstDriveName = (targetDrivePath as NSString).lastPathComponent

        upsertTransfer(ActiveTransfer(
            id: key,
            title: "Moving \(displayName) (\(srcDriveName) → \(dstDriveName))",
            subtitle: "Calculating size…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: fromExternalPath,
            isCancellable: true
        ))

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(key)
                self.stateLock.unlock()
                self.removeTransfer(id: key)
                DriveManager.invalidateSizeCache()
                self.refreshAllAsync()
            }

            let srcBytes = ArchiveTransfer.allocatedBytes(at: fromExternalPath)
            if let vals = try? URL(fileURLWithPath: targetDrivePath).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
                let free = vals.volumeAvailableCapacityForImportantUsage ?? Int64(vals.volumeAvailableCapacity ?? 0)
                if free < srcBytes + 256 * 1024 * 1024 {
                    self.reportError("Not enough free space on \(dstDriveName) to move \(displayName).")
                    return
                }
            }

            let baseDest: String
            if let presetKind {
                baseDest = "\(targetDrivePath)/\(presetKind.relativeHomePath)"
            } else {
                let foldersRoot = "\(targetDrivePath)/Folders"
                try? fm.createDirectory(atPath: foldersRoot, withIntermediateDirectories: true)
                baseDest = "\(foldersRoot)/\(displayName)"
            }

            var newExternalPath = baseDest
            if fm.fileExists(atPath: newExternalPath) {
                let items = (try? fm.contentsOfDirectory(atPath: newExternalPath)) ?? ["nonempty"]
                let nonHidden = items.filter { $0 != ".DS_Store" && $0 != ".localized" }
                if !nonHidden.isEmpty {
                    newExternalPath = "\(baseDest)-\(UUID().uuidString.prefix(5))"
                }
            }

            self.log("Migrating folder \(displayName): \(fromExternalPath) -> \(newExternalPath)")

            let ok = ArchiveTransfer.copyDirectory(
                from: fromExternalPath,
                to: newExternalPath,
                deleteExtra: false,
                excludeCaches: false,
                expectedTotalBytes: srcBytes,
                registerProcess: { self.registerProcess($0, forKey: key) },
                unregisterProcess: { self.unregisterProcess(forKey: key) },
                isCancelled: { self.isCancelled(key) },
                onProgress: { upd in
                    self.upsertTransfer(ActiveTransfer(
                        id: key,
                        title: "Moving \(displayName) (\(srcDriveName) → \(dstDriveName))",
                        subtitle: "Copying to \(dstDriveName)…",
                        detail: upd.detailText,
                        progress: upd.fraction,
                        speedBytesPerSec: upd.speedBytesPerSec,
                        iconPath: fromExternalPath,
                        isCancellable: true
                    ))
                },
                log: { self.log($0) }
            )

            guard ok else {
                ArchiveTransfer.forceRemove(newExternalPath)
                if !self.isCancelled(key) {
                    self.reportError("Failed moving \(displayName) to \(dstDriveName). Original copy on \(srcDriveName) is untouched.")
                }
                return
            }

            // Atomically flip symlink to new drive
            guard ArchiveTransfer.atomicSymlink(target: newExternalPath, at: localPath) else {
                ArchiveTransfer.forceRemove(newExternalPath)
                self.reportError("Could not update folder link for \(displayName).")
                return
            }

            // Verified -> clean up old drive copy
            ArchiveTransfer.forceRemove(fromExternalPath)

            let record = ManagedFolder(
                name: displayName,
                localPath: localPath,
                externalPath: newExternalPath,
                drivePath: targetDrivePath,
                presetKind: presetKind,
                category: presetKind != nil ? "Mac Folder" : "Custom",
                estimatedBytes: srcBytes,
                addedAt: Date()
            )
            self.stateLock.lock()
            self.configuredFolders.removeAll { $0.localPath == localPath }
            self.configuredFolders.append(record)
            self.stateLock.unlock()

            DispatchQueue.main.async { self.saveConfig() }
            self.log("Moved \(displayName) from \(srcDriveName) to \(dstDriveName)")
        }
    }

    // MARK: - 7C. Migrate Managed App Directly Between External Drives

    func transferAppBetweenDrives(_ app: ManagedApp, toDrive targetDrivePath: String) {
        guard app.drivePath != targetDrivePath else { return }
        if isAppRunning(app) {
            reportError("Please quit \(app.name) before moving it to another drive.")
            return
        }
        guard DriveManager.isVolumeMounted(for: app.coldAppPath), DriveManager.isVolumeMounted(for: targetDrivePath) else {
            reportError("Both source and destination drives must be connected to move \(app.name).")
            return
        }

        stateLock.lock()
        if inFlight.contains(app.appFileName) {
            stateLock.unlock()
            return
        }
        inFlight.insert(app.appFileName)
        stateLock.unlock()
        clearCancelled(app.appFileName)

        let srcDriveName = app.driveName
        let dstDriveName = (targetDrivePath as NSString).lastPathComponent
        let iconPath = "\(stubsDir)/\(app.appFileName)"

        setStatus(app.appFileName, .offloading(detail: "Moving to \(dstDriveName)…"))
        upsertTransfer(ActiveTransfer(
            id: app.appFileName,
            title: "Moving \(app.name) (\(srcDriveName) → \(dstDriveName))",
            subtitle: "Transferring app bundle…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: iconPath,
            isCancellable: true
        ))

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(app.appFileName)
                self.stateLock.unlock()
                self.removeTransfer(id: app.appFileName)
                self.refreshAllAsync()
            }

            let fm = FileManager.default
            let newColdAppDir = "\(targetDrivePath)/Applications"
            try? fm.createDirectory(atPath: newColdAppDir, withIntermediateDirectories: true)
            let newColdAppPath = "\(newColdAppDir)/\(app.appFileName)"
            let oldAppAAR = self.archivePath(for: app.coldAppPath)
            let newAppAAR = self.archivePath(for: newColdAppPath)

            let onProg: (String) -> (ArchiveTransfer.ProgressUpdate) -> Void = { [weak self] sub in
                return { [weak self] upd in
                    self?.upsertTransfer(ActiveTransfer(
                        id: app.appFileName,
                        title: "Moving \(app.name) (\(srcDriveName) → \(dstDriveName))",
                        subtitle: sub,
                        detail: upd.detailText,
                        progress: upd.fraction,
                        speedBytesPerSec: upd.speedBytesPerSec,
                        iconPath: iconPath,
                        isCancellable: true
                    ))
                }
            }

            // 1. Copy .aar or pack raw cold .app directly to destination .aar!
            let appOK: Bool
            if fm.fileExists(atPath: oldAppAAR) {
                let tmpAAR = "\(newAppAAR).tmp_\(UUID().uuidString.prefix(5))"
                let ok = ArchiveTransfer.copySingleFile(
                    from: oldAppAAR,
                    to: tmpAAR,
                    registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                    unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                    isCancelled: { self.isCancelled(app.appFileName) },
                    onProgress: onProg("Copying app archive to \(dstDriveName)…"),
                    log: { self.log($0) }
                )
                if ok && Darwin.rename(tmpAAR, newAppAAR) == 0 {
                    appOK = true
                } else {
                    unlink(tmpAAR)
                    appOK = false
                }
            } else if fm.fileExists(atPath: app.coldAppPath) {
                appOK = ArchiveTransfer.packArchive(
                    srcDir: app.coldAppPath,
                    to: newAppAAR,
                    compression: self.compressionMode,
                    excludeCaches: false,
                    registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                    unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                    isCancelled: { self.isCancelled(app.appFileName) },
                    onProgress: onProg("Packing app to \(dstDriveName)…"),
                    log: { self.log($0) }
                )
            } else {
                appOK = false
            }

            guard appOK else {
                unlink(newAppAAR)
                self.setStatus(app.appFileName, .offloaded)
                if !self.isCancelled(app.appFileName) {
                    self.reportError("Failed moving \(app.name) to \(dstDriveName).")
                }
                return
            }

            // 2. Transfer any linked data dirs (preserving relative cold layout to avoid cross-category collisions)
            var newDataDirs: [DataDirMapping] = []
            var oldDataCleanups: [String] = []

            for dd in app.dataDirs {
                if self.isCancelled(app.appFileName) {
                    unlink(newAppAAR)
                    self.setStatus(app.appFileName, .offloaded)
                    return
                }
                let srcRootPrefix = DriveManager.volumeRoot(for: dd.coldPath) + "/"
                let relSubpath: String
                if dd.coldPath.hasPrefix(srcRootPrefix) {
                    relSubpath = String(dd.coldPath.dropFirst(srcRootPrefix.count))
                } else {
                    relSubpath = "AppSupport/\((dd.coldPath as NSString).lastPathComponent)"
                }
                let newColdData = "\(targetDrivePath)/\(relSubpath)"
                let newColdParent = (newColdData as NSString).deletingLastPathComponent
                try? fm.createDirectory(atPath: newColdParent, withIntermediateDirectories: true)
                let oldDataAAR = self.archivePath(for: dd.coldPath)
                let newDataAAR = self.archivePath(for: newColdData)

                let dataOK: Bool
                if fm.fileExists(atPath: oldDataAAR) {
                    let tmp = "\(newDataAAR).tmp_\(UUID().uuidString.prefix(5))"
                    let ok = ArchiveTransfer.copySingleFile(
                        from: oldDataAAR,
                        to: tmp,
                        registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                        unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                        isCancelled: { self.isCancelled(app.appFileName) },
                        onProgress: onProg("Copying \(dd.label) to \(dstDriveName)…"),
                        log: { self.log($0) }
                    )
                    if ok && Darwin.rename(tmp, newDataAAR) == 0 {
                        dataOK = true
                    } else {
                        unlink(tmp)
                        dataOK = false
                    }
                } else if fm.fileExists(atPath: dd.coldPath) {
                    dataOK = ArchiveTransfer.packArchive(
                        srcDir: dd.coldPath,
                        to: newDataAAR,
                        compression: self.compressionMode,
                        excludeCaches: self.excludeDisposableCaches,
                        registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                        unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                        isCancelled: { self.isCancelled(app.appFileName) },
                        onProgress: onProg("Packing \(dd.label) to \(dstDriveName)…"),
                        log: { self.log($0) }
                    )
                } else {
                    dataOK = true
                }

                guard dataOK else {
                    unlink(newAppAAR)
                    self.setStatus(app.appFileName, .offloaded)
                    return
                }

                try? fm.createDirectory(atPath: newColdData, withIntermediateDirectories: true)
                if !dd.stageInPlace {
                    _ = ArchiveTransfer.atomicSymlink(target: newColdData, at: dd.symlinkPath)
                }
                oldDataCleanups.append(oldDataAAR)
                oldDataCleanups.append(dd.coldPath)

                var updatedDD = dd
                updatedDD.coldPath = newColdData
                newDataDirs.append(updatedDD)
            }

            // 3. Update config first, then remove old Drive A files
            DispatchQueue.main.async {
                if let idx = self.apps.firstIndex(where: { $0.appFileName == app.appFileName }) {
                    self.apps[idx].coldAppPath = newColdAppPath
                    self.apps[idx].dataDirs = newDataDirs
                    self.saveConfig()
                }
                self.statuses[app.appFileName] = .offloaded
            }

            unlink(oldAppAAR)
            ArchiveTransfer.forceRemove(app.coldAppPath)
            for p in oldDataCleanups {
                if p.hasSuffix(".aar") { unlink(p) } else { ArchiveTransfer.forceRemove(p) }
            }
            self.log("Moved \(app.name) from \(srcDriveName) to \(dstDriveName)")
        }
    }

    // MARK: - 8. Universal ANY File / Folder Temporary SSD Boost (Works on ANY /Volumes/* Drive!)

    func stageAndOpenAnyPath(_ rawPath: String, openAfterStage: Bool = true) {
        let fm = FileManager.default
        let expanded = (rawPath as NSString).expandingTildeInPath

        var symlinkPath: String? = nil
        var coldPath = expanded
        if let dest = try? fm.destinationOfSymbolicLink(atPath: expanded) {
            let resolved = dest.hasPrefix("/")
                ? dest
                : ((expanded as NSString).deletingLastPathComponent as NSString).appendingPathComponent(dest)
            if DriveManager.isExternalPath(resolved) {
                symlinkPath = expanded
                coldPath = resolved
            }
        }

        // Route managed apps through stageAndLaunch
        if coldPath.hasSuffix(".app"),
           let matched = apps.first(where: { $0.coldAppPath == coldPath }) {
            stageAndLaunch(appFileName: matched.appFileName)
            return
        }
        if expanded.hasPrefix("/Applications/") && expanded.hasSuffix(".app") && isStubBundle(at: expanded) {
            stageAndLaunch(appFileName: (expanded as NSString).lastPathComponent)
            return
        }

        // Already staged on Mac SSD?
        stateLock.lock()
        let existing = persistedState.stagedFiles.values.first {
            $0.coldPath == coldPath || (symlinkPath != nil && $0.symlinkPath == symlinkPath)
        }
        stateLock.unlock()
        if let existing, fm.fileExists(atPath: existing.nvmePath) {
            log("\(existing.displayName) already on Mac SSD — opening directly")
            if openAfterStage {
                let target = existing.symlinkPath ?? existing.nvmePath
                DispatchQueue.main.async { NSWorkspace.shared.open(URL(fileURLWithPath: target)) }
            }
            return
        }

        guard DriveManager.isExternalPath(coldPath) else {
            if openAfterStage {
                DispatchQueue.main.async { NSWorkspace.shared.open(URL(fileURLWithPath: expanded)) }
            }
            return
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: coldPath, isDirectory: &isDir) else {
            log("Cannot stage missing path: \(coldPath)")
            return
        }

        let rel = String(coldPath.dropFirst("/Volumes/".count))
        let nvmePath = "\(filesStagingDir)/\(rel)"
        let displayName = (coldPath as NSString).lastPathComponent
        let key = "file:\(coldPath)"

        stateLock.lock()
        if inFlight.contains(key) {
            stateLock.unlock()
            return
        }
        inFlight.insert(key)
        stateLock.unlock()
        clearCancelled(key)

        let totalBytes = ArchiveTransfer.allocatedBytes(at: coldPath)
        let origMTime = ((try? fm.attributesOfItem(atPath: coldPath)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? 0

        upsertTransfer(ActiveTransfer(
            id: key,
            title: "Loading \(displayName) to Mac SSD",
            subtitle: isDir.boolValue ? "Boosting folder for fast access…" : "Loading file…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: coldPath,
            isCancellable: true
        ))

        DispatchQueue.main.async { [weak self] in
            HUDWindowController.shared.show(
                title: "Loading \(displayName)",
                subtitle: "Copying to Mac SSD for fast access…",
                iconPath: coldPath,
                onCancel: { [weak self] in self?.cancelTransfer(key: key) }
            )
        }

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(key)
                self.stateLock.unlock()
                self.removeTransfer(id: key)
                DispatchQueue.main.async { HUDWindowController.shared.hide() }
                self.refreshDiskSpace()
                self.refreshFoldersAsync()
            }

            let t0 = Date()
            try? fm.createDirectory(atPath: (nvmePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)

            let onProg: (ArchiveTransfer.ProgressUpdate) -> Void = { upd in
                self.upsertTransfer(ActiveTransfer(
                    id: key,
                    title: "Loading \(displayName) to Mac SSD",
                    subtitle: "Copying to Mac SSD…",
                    detail: upd.detailText,
                    progress: upd.fraction,
                    speedBytesPerSec: upd.speedBytesPerSec,
                    iconPath: coldPath,
                    isCancellable: true
                ))
                DispatchQueue.main.async {
                    HUDWindowController.shared.update(subtitle: "Copying to Mac SSD…", detail: upd.detailText, progress: upd.fraction)
                }
            }

            let ok: Bool
            if isDir.boolValue {
                let aar = self.archivePath(for: coldPath)
                if fm.fileExists(atPath: aar) {
                    ok = ArchiveTransfer.extractArchiveStreaming(
                        aarPath: aar,
                        to: nvmePath,
                        registerProcess: { self.registerProcess($0, forKey: key) },
                        unregisterProcess: { self.unregisterProcess(forKey: key) },
                        isCancelled: { self.isCancelled(key) },
                        onProgress: onProg,
                        log: { self.log($0) }
                    )
                } else {
                    ok = ArchiveTransfer.copyDirectory(
                        from: coldPath,
                        to: nvmePath,
                        deleteExtra: true,
                        excludeCaches: false,
                        expectedTotalBytes: totalBytes,
                        registerProcess: { self.registerProcess($0, forKey: key) },
                        unregisterProcess: { self.unregisterProcess(forKey: key) },
                        isCancelled: { self.isCancelled(key) },
                        onProgress: onProg,
                        log: { self.log($0) }
                    )
                }
            } else {
                ok = ArchiveTransfer.copySingleFile(
                    from: coldPath,
                    to: nvmePath,
                    registerProcess: { self.registerProcess($0, forKey: key) },
                    unregisterProcess: { self.unregisterProcess(forKey: key) },
                    isCancelled: { self.isCancelled(key) },
                    onProgress: onProg,
                    log: { self.log($0) }
                )
            }

            guard ok else {
                ArchiveTransfer.forceRemove(nvmePath)
                return
            }

            if let sym = symlinkPath {
                _ = ArchiveTransfer.atomicSymlink(target: nvmePath, at: sym)
            }

            let rec = StagedFileRecord(
                displayName: displayName,
                coldPath: coldPath,
                nvmePath: nvmePath,
                symlinkPath: symlinkPath,
                isDirectory: isDir.boolValue,
                sizeBytes: ArchiveTransfer.allocatedBytes(at: nvmePath),
                originalMTime: origMTime,
                stagedAt: Date(),
                idleChecksWithoutUsers: 0
            )
            self.stateLock.lock()
            self.persistedState.stagedFiles[nvmePath] = rec
            self.stateLock.unlock()
            self.saveState()

            let elapsed = String(format: "%.1f", Date().timeIntervalSince(t0))
            self.log("Boosted \(displayName) to Mac SSD in \(elapsed)s")

            if openAfterStage {
                let openTarget = symlinkPath ?? nvmePath
                DispatchQueue.main.async { NSWorkspace.shared.open(URL(fileURLWithPath: openTarget)) }
            }
        }
    }

    func offloadStagedFile(_ rec: StagedFileRecord, force: Bool = false) {
        let key = "file:\(rec.coldPath)"
        stateLock.lock()
        if inFlight.contains(key) {
            stateLock.unlock()
            return
        }
        inFlight.insert(key)
        stateLock.unlock()
        clearCancelled(key)

        guard DriveManager.isVolumeMounted(for: rec.coldPath) else {
            stateLock.lock()
            inFlight.remove(key)
            stateLock.unlock()
            return
        }

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(key)
                self.stateLock.unlock()
                self.refreshDiskSpace()
                self.refreshFoldersAsync()
            }

            if !force && self.isPathInUse(rec.nvmePath) {
                return
            }

            let fm = FileManager.default
            self.log("Syncing \(rec.displayName) back to external drive...")

            if fm.fileExists(atPath: rec.nvmePath) {
                if rec.isDirectory {
                    let ok = ArchiveTransfer.copyDirectory(
                        from: rec.nvmePath,
                        to: rec.coldPath,
                        deleteExtra: true,
                        excludeCaches: false,
                        expectedTotalBytes: rec.sizeBytes,
                        registerProcess: { self.registerProcess($0, forKey: key) },
                        unregisterProcess: { self.unregisterProcess(forKey: key) },
                        isCancelled: { self.isCancelled(key) },
                        onProgress: nil,
                        log: { self.log($0) }
                    )
                    guard ok else {
                        self.log("ERROR syncing folder \(rec.displayName) back — keeping Mac SSD copy safe")
                        return
                    }
                } else {
                    let curMTime = ((try? fm.attributesOfItem(atPath: rec.nvmePath)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? 0
                    let curSize = ArchiveTransfer.fileSizeBytes(at: rec.nvmePath)
                    if curMTime != rec.originalMTime || curSize != rec.sizeBytes {
                        let tmpCold = "\(rec.coldPath).appstage_tmp_\(UUID().uuidString.prefix(6))"
                        let ok = ArchiveTransfer.copySingleFile(
                            from: rec.nvmePath,
                            to: tmpCold,
                            registerProcess: { self.registerProcess($0, forKey: key) },
                            unregisterProcess: { self.unregisterProcess(forKey: key) },
                            isCancelled: { self.isCancelled(key) },
                            onProgress: nil,
                            log: { self.log($0) }
                        )
                        guard ok, Darwin.rename(tmpCold, rec.coldPath) == 0 else {
                            unlink(tmpCold)
                            return
                        }
                    }
                }
            }

            if let sym = rec.symlinkPath {
                _ = ArchiveTransfer.atomicSymlink(target: rec.coldPath, at: sym)
            }
            ArchiveTransfer.forceRemove(rec.nvmePath)

            self.stateLock.lock()
            self.persistedState.stagedFiles.removeValue(forKey: rec.nvmePath)
            self.stateLock.unlock()
            self.saveState()
            self.log("Saved & offloaded \(rec.displayName) back to external drive")
        }
    }

    private func isPathInUse(_ nvmePath: String) -> Bool {
        guard FileManager.default.fileExists(atPath: nvmePath) else { return false }
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: nvmePath, isDirectory: &isDir)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = isDir.boolValue ? ["-nP", "+D", nvmePath] : ["-nP", nvmePath]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return !out.split(separator: "\n").dropFirst().isEmpty
        } catch {
            return false
        }
    }

    func reconcileStagedFiles() {
        stateLock.lock()
        let records = Array(persistedState.stagedFiles.values)
        stateLock.unlock()
        guard !records.isEmpty else { return }

        workQueue.async { [weak self] in
            guard let self else { return }
            for var rec in records {
                if Date().timeIntervalSince(rec.stagedAt) < 12.0 { continue }
                if self.isPathInUse(rec.nvmePath) {
                    if rec.idleChecksWithoutUsers != 0 {
                        rec.idleChecksWithoutUsers = 0
                        self.stateLock.lock()
                        self.persistedState.stagedFiles[rec.nvmePath] = rec
                        self.stateLock.unlock()
                    }
                } else {
                    rec.idleChecksWithoutUsers += 1
                    let threshold = rec.isDirectory ? 4 : 2
                    if rec.idleChecksWithoutUsers >= threshold {
                        self.offloadStagedFile(rec)
                    } else {
                        self.stateLock.lock()
                        self.persistedState.stagedFiles[rec.nvmePath] = rec
                        self.stateLock.unlock()
                    }
                }
            }
        }
    }

    // MARK: - Pin & Bulk Controls

    func togglePin(appFileName: String) {
        guard let idx = apps.firstIndex(where: { $0.appFileName == appFileName }) else { return }
        apps[idx].pinnedToNVMe.toggle()
        let isPinned = apps[idx].pinnedToNVMe
        saveConfig()

        if isPinned {
            cancelGraceTimer(for: appFileName)
            if isStubBundle(at: apps[idx].activeAppPath) {
                stageAndLaunch(appFileName: appFileName)
            } else {
                setStatus(appFileName, .pinnedOnNVMe)
            }
        } else {
            if isAppRunning(apps[idx]) {
                setStatus(appFileName, .activeOnNVMe)
            } else {
                offloadApp(appFileName: appFileName)
            }
        }
    }

    func offloadAllIdle() {
        for app in apps where !app.pinnedToNVMe && !isAppRunning(app) {
            offloadApp(appFileName: app.appFileName)
        }
        if !isT3CodeHoldActive {
            for cli in cliApps where !cli.pinnedToNVMe && !isCLIRunning(cli) {
                offloadCLI(cliId: cli.id)
            }
        }
        stateLock.lock()
        let files = Array(persistedState.stagedFiles.values)
        stateLock.unlock()
        for rec in files {
            offloadStagedFile(rec)
        }
    }

    // MARK: - Workspace Observers

    private func registerWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let running = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if self.isT3CodeApplication(running) {
                self.handleT3CodeStateChanged(isOpen: true)
            }
        }

        nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let running = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            // Ignore transient stub launcher processes exiting right after handing off to AppStage
            if running.executableURL?.lastPathComponent == "AppStageStub" { return }
            let bid = running.bundleIdentifier
            let urlPath = running.bundleURL?.path

            if self.isT3CodeApplication(running) {
                // Brief debounce so T3 Code update/patch restarts don't trigger a spurious offload wave
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    guard let self else { return }
                    if !self.isT3CodeOpen() {
                        self.handleT3CodeStateChanged(isOpen: false)
                    }
                }
            }

            if let app = self.apps.first(where: {
                ($0.bundleIdentifier == bid) || ($0.activeAppPath == urlPath)
            }) {
                guard app.autoOffload && !app.pinnedToNVMe else { return }
                self.stateLock.lock()
                let currentlyStaging = self.inFlight.contains(app.appFileName)
                self.stateLock.unlock()
                if currentlyStaging || self.isStubBundle(at: app.activeAppPath) { return }
                // Wait 1.2s so self-bootstrapped apps (like Discord Phoenix) have their child process running
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    guard let self else { return }
                    if self.isAppRunning(app) || self.isStubBundle(at: app.activeAppPath) { return }
                    self.scheduleGraceOffload(for: app)
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.reconcileStagedFiles()
                self.processPendingAutoOffloads()
            }
        }

        nc.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.log("External drive connected — refreshing drives & reconciling")
            self?.refreshAllAsync()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                self?.refreshDiskSpace()
                self?.upgradeLegacyStubsAsync()
                self?.refreshAndSyncCLIToolsAsync()
                self?.reconcileAll()
                self?.reconcileStagedFiles()
                self?.reconcileStagedCLIs()
                self?.processPendingAutoOffloads()
            }
        }

        nc.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.log("External drive ejected — refreshing drives")
            self?.refreshAllAsync()
        }
    }

    // MARK: - Live /Applications Watcher & Auto-Offload New Apps

    private func isInstalledAppRunning(_ info: InstalledAppInfo) -> Bool {
        for running in NSWorkspace.shared.runningApplications {
            if running.executableURL?.lastPathComponent == "AppStageStub" { continue }
            if !info.bundleIdentifier.hasPrefix("com.unknown."),
               running.bundleIdentifier == info.bundleIdentifier {
                return true
            }
            if running.bundleURL?.path == info.path {
                return true
            }
        }
        return pgrepMatches("^\(NSRegularExpression.escapedPattern(for: info.path))/Contents/")
    }

    private func currentApplicationsSnapshot() -> Set<String> {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? []
        return Set(entries.filter { $0.hasSuffix(".app") && !$0.hasPrefix(".") })
    }

    private func startApplicationsWatcher() {
        stopApplicationsWatcher()
        let initial = currentApplicationsSnapshot()
        stateLock.lock()
        baselineApplications = initial
        stateLock.unlock()

        let fd = Darwin.open("/Applications", O_EVTONLY)
        guard fd >= 0 else {
            log("Could not open /Applications for live watching (errno \(errno))")
            return
        }
        applicationsWatcherFD = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .link],
            queue: scanQueue
        )
        source.setEventHandler { [weak self] in
            self?.scheduleApplicationsChangeCheck()
        }
        source.setCancelHandler { [weak self] in
            if let fdToClose = self?.applicationsWatcherFD, fdToClose >= 0 {
                Darwin.close(fdToClose)
                self?.applicationsWatcherFD = -1
            }
        }
        applicationsWatcher = source
        source.resume()
        log("Live /Applications watcher active (\(initial.count) apps indexed)")
    }

    private func stopApplicationsWatcher() {
        applicationsDebounceWorkItem?.cancel()
        applicationsDebounceWorkItem = nil
        if let watcher = applicationsWatcher {
            watcher.cancel()
            applicationsWatcher = nil
        } else if applicationsWatcherFD >= 0 {
            Darwin.close(applicationsWatcherFD)
            applicationsWatcherFD = -1
        }
    }

    private func scheduleApplicationsChangeCheck() {
        applicationsDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.handleApplicationsDirectoryChanged()
        }
        applicationsDebounceWorkItem = item
        scanQueue.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    private func handleApplicationsDirectoryChanged() {
        let currentAll = currentApplicationsSnapshot()
        let managedNames = Set(apps.map(\.appFileName))

        stateLock.lock()
        let activeInFlight = inFlight
        let prevBaseline = baselineApplications
        let prevObserved = lastObservedMovableApps
        let ignored = ignoredAutoOffloadApps
        let verifying = verifyingAutoOffloadApps
        // Drop uninstalled apps from baseline & pending sets so re-installing them counts as new
        baselineApplications = baselineApplications.intersection(currentAll)
        pendingAutoOffloadApps = pendingAutoOffloadApps.intersection(currentAll)
        stateLock.unlock()

        // Filter current unmanaged, non-stub, real third-party .app entries quickly (no `du` yet)
        var currentMovableNames = Set<String>()
        for entry in currentAll {
            if entry == "AppStage.app" || entry == "Safari.app" { continue }
            if managedNames.contains(entry) { continue }
            if activeInFlight.contains(entry) || activeInFlight.contains("newapp:\(entry)") { continue }
            let full = "/Applications/\(entry)"
            guard isRealDirectory(full) else { continue }
            if isStubBundle(at: full) { continue }
            if let info = NSDictionary(contentsOfFile: "\(full)/Contents/Info.plist"),
               let bid = info["CFBundleIdentifier"] as? String,
               bid.hasPrefix("com.apple.") && bid != "com.apple.dt.Xcode" {
                continue
            }
            currentMovableNames.insert(entry)
        }

        // Refresh UI live whenever the unmanaged apps list changed (ignores AppStage's own stub swaps!)
        if currentMovableNames != prevObserved {
            scanMovableAppsAsync()
        }

        guard autoOffloadNewApps else {
            stateLock.lock()
            baselineApplications.formUnion(currentAll)
            stateLock.unlock()
            return
        }

        let newlyAppeared = currentMovableNames
            .subtracting(prevBaseline)
            .subtracting(managedNames)
            .subtracting(ignored)
            .subtracting(verifying)

        for entry in newlyAppeared.sorted() {
            // Never surprise-offload Xcode in the background (still movable manually in the UI)
            if entry == "Xcode.app" {
                stateLock.lock()
                baselineApplications.insert(entry)
                stateLock.unlock()
                continue
            }
            stateLock.lock()
            verifyingAutoOffloadApps.insert(entry)
            stateLock.unlock()
            log("Detected newly installed app in /Applications: \(entry) — waiting for install to settle…")
            verifyAndAutoOffloadNewApp(appFileName: entry, attempt: 0, lastSize: -1, lastMTime: 0)
        }
    }

    private func bundleModificationStamp(at appPath: String) -> TimeInterval {
        let fm = FileManager.default
        let paths = [appPath, "\(appPath)/Contents", "\(appPath)/Contents/Info.plist", "\(appPath)/Contents/MacOS"]
        var latest: TimeInterval = 0
        for p in paths {
            if let d = (try? fm.attributesOfItem(atPath: p)[.modificationDate]) as? Date {
                latest = max(latest, d.timeIntervalSince1970)
            }
        }
        return latest
    }

    private func verifyAndAutoOffloadNewApp(
        appFileName: String,
        attempt: Int,
        lastSize: Int64,
        lastMTime: TimeInterval
    ) {
        let delay: TimeInterval = (attempt == 0) ? 3.5 : 4.0
        scanQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }

            func finishTracking(addToBaseline: Bool = true) {
                self.stateLock.lock()
                self.verifyingAutoOffloadApps.remove(appFileName)
                if addToBaseline {
                    self.baselineApplications.insert(appFileName)
                }
                self.stateLock.unlock()
            }

            guard self.autoOffloadNewApps else {
                finishTracking(addToBaseline: true)
                return
            }

            let fullPath = "/Applications/\(appFileName)"
            let fm = FileManager.default
            let managedNames = Set(self.apps.map(\.appFileName))
            guard !managedNames.contains(appFileName),
                  self.isRealDirectory(fullPath),
                  !self.isStubBundle(at: fullPath) else {
                finishTracking(addToBaseline: false)
                return
            }

            // Ensure Info.plist + main executable exist before considering install complete
            let plistPath = "\(fullPath)/Contents/Info.plist"
            let infoDict = NSDictionary(contentsOfFile: plistPath)
            let execName = infoDict?["CFBundleExecutable"] as? String
            let execReady: Bool = {
                guard let infoDict else { return false }
                if (infoDict["AppStageStub"] as? Bool) == true { return false }
                if let execName, !execName.isEmpty {
                    return fm.fileExists(atPath: "\(fullPath)/Contents/MacOS/\(execName)")
                }
                return true
            }()

            let curSize = execReady ? ArchiveTransfer.allocatedBytes(at: fullPath) : 0
            let curMTime = self.bundleModificationStamp(at: fullPath)

            let isStable = execReady && curSize > 0 && curSize == lastSize && curMTime == lastMTime
            if !isStable {
                if attempt < 15 {
                    self.verifyAndAutoOffloadNewApp(
                        appFileName: appFileName,
                        attempt: attempt + 1,
                        lastSize: curSize,
                        lastMTime: curMTime
                    )
                } else {
                    self.log("Skipped auto-offload for \(appFileName): bundle did not settle in time")
                    finishTracking(addToBaseline: true)
                }
                return
            }

            finishTracking(addToBaseline: true)

            // Skip root-owned bundles we cannot replace without admin privileges
            guard fm.isWritableFile(atPath: fullPath), fm.isWritableFile(atPath: "/Applications") else {
                self.log("Skipped auto-offload for \(appFileName): bundle requires admin permissions")
                return
            }

            guard let appInfo = DriveManager.inspectMovableMacApp(
                at: fullPath,
                managedFileNames: managedNames,
                existingManagedDataPaths: self.allManagedDataPaths(),
                computeSizes: true
            ) else {
                return
            }

            if self.isInstalledAppRunning(appInfo) {
                self.stateLock.lock()
                self.pendingAutoOffloadApps.insert(appFileName)
                self.stateLock.unlock()
                self.log("\(appInfo.name) is currently running — queued to auto-offload once closed")
                return
            }

            guard let drive = self.selectedDrive else {
                self.stateLock.lock()
                self.pendingAutoOffloadApps.insert(appFileName)
                self.stateLock.unlock()
                self.log("Holding auto-offload for \(appInfo.name) until an external drive is connected")
                return
            }

            let minHeadroom: Int64 = 512 * 1024 * 1024
            guard drive.freeBytes >= appInfo.totalBytes + minHeadroom else {
                self.log("Skipped auto-offload for \(appInfo.name): \(drive.name) needs more free space")
                return
            }

            self.log("Auto-offloading newly installed app \(appInfo.name) (\(ByteCountFormatter.string(fromByteCount: appInfo.totalBytes, countStyle: .file))) to \(drive.name)")
            self.moveNewAppToDrive(appInfo, toDrive: drive.mountPath, includeDataDirs: true)
        }
    }

    func processPendingAutoOffloads() {
        guard autoOffloadNewApps else { return }
        stateLock.lock()
        let pending = Array(pendingAutoOffloadApps)
        stateLock.unlock()
        guard !pending.isEmpty else { return }

        scanQueue.async { [weak self] in
            guard let self, self.autoOffloadNewApps else { return }
            guard let drive = self.selectedDrive else { return }
            let managedNames = Set(self.apps.map(\.appFileName))
            let minHeadroom: Int64 = 512 * 1024 * 1024

            for appFileName in pending {
                let fullPath = "/Applications/\(appFileName)"
                guard !managedNames.contains(appFileName),
                      self.isRealDirectory(fullPath),
                      !self.isStubBundle(at: fullPath) else {
                    self.stateLock.lock()
                    self.pendingAutoOffloadApps.remove(appFileName)
                    self.stateLock.unlock()
                    continue
                }
                guard let appInfo = DriveManager.inspectMovableMacApp(
                    at: fullPath,
                    managedFileNames: managedNames,
                    existingManagedDataPaths: self.allManagedDataPaths(),
                    computeSizes: true
                ) else { continue }

                if self.isInstalledAppRunning(appInfo) { continue }
                guard drive.freeBytes >= appInfo.totalBytes + minHeadroom else { continue }

                self.stateLock.lock()
                self.pendingAutoOffloadApps.remove(appFileName)
                self.stateLock.unlock()

                self.log("Auto-offloading queued app \(appInfo.name) to \(drive.name)")
                self.moveNewAppToDrive(appInfo, toDrive: drive.mountPath, includeDataDirs: true)
            }
        }
    }

    private func scheduleGraceOffload(for app: ManagedApp) {
        cancelGraceTimer(for: app.appFileName)
        var remaining = max(1, defaultGraceSeconds)
        setStatus(app.appFileName, .waitingGrace(secondsLeft: remaining))
        log("\(app.name) quit — freeing Mac SSD space in \(remaining)s")

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.isAppRunning(app) {
                self.cancelGraceTimer(for: app.appFileName)
                self.setStatus(app.appFileName, app.pinnedToNVMe ? .pinnedOnNVMe : .activeOnNVMe)
                return
            }
            remaining -= 1
            if remaining <= 0 {
                self.cancelGraceTimer(for: app.appFileName)
                self.offloadApp(appFileName: app.appFileName)
            } else {
                self.setStatus(app.appFileName, .waitingGrace(secondsLeft: remaining))
            }
        }
        graceTimers[app.appFileName] = timer
        timer.resume()
    }

    private func cancelGraceTimer(for appFileName: String) {
        if let t = graceTimers.removeValue(forKey: appFileName) {
            t.cancel()
        }
    }

    func reconcileAll() {
        refreshDiskSpace()
        for app in apps {
            if app.pinnedToNVMe { continue }
            if graceTimers[app.appFileName] != nil { continue }
            stateLock.lock()
            let busy = inFlight.contains(app.appFileName)
            stateLock.unlock()
            if busy { continue }

            let realOnDisk = FileManager.default.fileExists(atPath: app.activeAppPath) && !isStubBundle(at: app.activeAppPath)
            if realOnDisk {
                if isAppRunning(app) {
                    setStatus(app.appFileName, .activeOnNVMe)
                } else if app.autoOffload {
                    offloadApp(appFileName: app.appFileName)
                }
            }
        }
    }

    // MARK: - 9. Terminal / CLI App Auto-Staging Engine (Zero-HDD Execution + Self-Updater Safe)

    private func shQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func fastSidecarPaths(for coldDir: String) -> (aar: String, meta: String) {
        let std = (coldDir as NSString).standardizingPath
        let parent = (std as NSString).deletingLastPathComponent
        let base = (std as NSString).lastPathComponent
        return (
            aar: "\(parent)/.appstage_fast_\(base).aar",
            meta: "\(parent)/.appstage_fast_\(base).meta.json"
        )
    }

    private func directoryFingerprint(at dir: String) -> DirectoryFingerprint? {
        var rootSt = stat()
        guard stat(dir, &rootSt) == 0 else { return nil }
        let rootMTime = TimeInterval(rootSt.st_mtimespec.tv_sec) + TimeInterval(rootSt.st_mtimespec.tv_nsec) / 1_000_000_000.0
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        var childMTimes: [String: TimeInterval] = [:]
        // Stat up to 250 top-level entries (O(1) on directory metadata, never walks deep subtrees!)
        for name in entries.prefix(250) {
            let p = "\(dir)/\(name)"
            var st = stat()
            if lstat(p, &st) == 0 {
                childMTimes[name] = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
            }
        }
        return DirectoryFingerprint(rootMTime: rootMTime, entryCount: entries.count, childMTimes: childMTimes)
    }

    private func isFastFileSidecarFresh(for filePath: String, size: Int64, mtime: TimeInterval) -> Bool {
        let sidecar = fastSidecarPaths(for: filePath)
        let fm = FileManager.default
        guard fm.fileExists(atPath: sidecar.aar),
              fm.fileExists(atPath: sidecar.meta),
              let data = try? Data(contentsOf: URL(fileURLWithPath: sidecar.meta)),
              let saved = try? JSONDecoder().decode(FileFingerprint.self, from: data) else {
            return false
        }
        return saved.size == size && saved.mtime == mtime
    }

    private func saveFastFileSidecarMeta(for filePath: String, size: Int64, mtime: TimeInterval) {
        let sidecar = fastSidecarPaths(for: filePath)
        let fp = FileFingerprint(size: size, mtime: mtime)
        if let data = try? JSONEncoder().encode(fp) {
            try? data.write(to: URL(fileURLWithPath: sidecar.meta), options: .atomic)
        }
    }

    private func isFastSidecarFresh(for coldDir: String) -> Bool {
        let sidecar = fastSidecarPaths(for: coldDir)
        let fm = FileManager.default
        guard fm.fileExists(atPath: sidecar.aar),
              fm.fileExists(atPath: sidecar.meta),
              let data = try? Data(contentsOf: URL(fileURLWithPath: sidecar.meta)),
              let saved = try? JSONDecoder().decode(DirectoryFingerprint.self, from: data),
              let current = directoryFingerprint(at: coldDir) else {
            return false
        }
        guard abs(saved.rootMTime - current.rootMTime) < 0.001,
              saved.entryCount == current.entryCount,
              saved.childMTimes.count == current.childMTimes.count else {
            return false
        }
        for (k, v) in current.childMTimes {
            guard let sv = saved.childMTimes[k], abs(sv - v) < 0.001 else { return false }
        }
        return true
    }

    private func saveFastSidecarMeta(for coldDir: String) {
        guard let fp = directoryFingerprint(at: coldDir) else { return }
        let sidecar = fastSidecarPaths(for: coldDir)
        if let data = try? JSONEncoder().encode(fp) {
            try? data.write(to: URL(fileURLWithPath: sidecar.meta), options: .atomic)
        }
    }

    /// Streams a cold directory to NVMe using its sequential `.appstage_fast_*.aar` sidecar whenever available.
    /// If a small number of top-level entries changed while offloaded (e.g. `backups/` or `sessions/` written by a probe),
    /// extracts the full sequential `.aar` at 50+ MB/s and overlays ONLY the changed entries instead of falling back to a slow full-tree HDD `rsync`!
    private func stageDirectoryFromCold(
        coldDir: String,
        to dstDir: String,
        expectedBytes: Int64,
        key: String,
        onProgress: @escaping (ArchiveTransfer.ProgressUpdate) -> Void
    ) -> (ok: Bool, needsSidecarWarm: Bool) {
        let fm = FileManager.default
        let sidecar = fastSidecarPaths(for: coldDir)

        if fm.fileExists(atPath: sidecar.aar),
           fm.fileExists(atPath: sidecar.meta),
           let data = try? Data(contentsOf: URL(fileURLWithPath: sidecar.meta)),
           let saved = try? JSONDecoder().decode(DirectoryFingerprint.self, from: data),
           let current = directoryFingerprint(at: coldDir) {

            var changedOrAdded: [String] = []
            for (name, curM) in current.childMTimes {
                if let savedM = saved.childMTimes[name] {
                    if abs(savedM - curM) >= 0.001 {
                        changedOrAdded.append(name)
                    }
                } else {
                    changedOrAdded.append(name)
                }
            }
            let removed = saved.childMTimes.keys.filter { current.childMTimes[$0] == nil }

            // Exact match -> pure sequential .aar extract!
            if changedOrAdded.isEmpty && removed.isEmpty && abs(saved.rootMTime - current.rootMTime) < 0.001 {
                let ok = ArchiveTransfer.extractArchiveStreaming(
                    aarPath: sidecar.aar,
                    to: dstDir,
                    registerProcess: { self.registerProcess($0, forKey: key) },
                    unregisterProcess: { self.unregisterProcess(forKey: key) },
                    isCancelled: { self.isCancelled(key) },
                    onProgress: onProgress,
                    log: { self.log($0) }
                )
                return (ok, false)
            }

            // Incremental delta overlay (up to 25 top-level entries modified while offloaded -> 50× faster than full HDD rsync!)
            if current.entryCount <= 250 && changedOrAdded.count <= 25 {
                let extracted = ArchiveTransfer.extractArchiveStreaming(
                    aarPath: sidecar.aar,
                    to: dstDir,
                    registerProcess: { self.registerProcess($0, forKey: key) },
                    unregisterProcess: { self.unregisterProcess(forKey: key) },
                    isCancelled: { self.isCancelled(key) },
                    onProgress: onProgress,
                    log: { self.log($0) }
                )
                guard extracted else { return (false, false) }

                for name in removed {
                    ArchiveTransfer.forceRemove("\(dstDir)/\(name)")
                }
                for name in changedOrAdded.sorted() {
                    if self.isCancelled(key) { return (false, false) }
                    let srcItem = "\(coldDir)/\(name)"
                    let dstItem = "\(dstDir)/\(name)"
                    var st = stat()
                    guard lstat(srcItem, &st) == 0 else { continue }
                    let kind = st.st_mode & S_IFMT
                    if kind == S_IFLNK {
                        if let linkDest = try? fm.destinationOfSymbolicLink(atPath: srcItem) {
                            ArchiveTransfer.forceRemove(dstItem)
                            _ = ArchiveTransfer.atomicSymlink(target: linkDest, at: dstItem)
                        }
                    } else if kind == S_IFDIR {
                        _ = ArchiveTransfer.copyDirectory(
                            from: srcItem,
                            to: dstItem,
                            deleteExtra: true,
                            excludeCaches: false,
                            expectedTotalBytes: 0,
                            registerProcess: { self.registerProcess($0, forKey: key) },
                            unregisterProcess: { self.unregisterProcess(forKey: key) },
                            isCancelled: { self.isCancelled(key) },
                            onProgress: nil,
                            log: { self.log($0) }
                        )
                    } else if kind == S_IFREG {
                        ArchiveTransfer.forceRemove(dstItem)
                        _ = ArchiveTransfer.copySingleFile(
                            from: srcItem,
                            to: dstItem,
                            registerProcess: { self.registerProcess($0, forKey: key) },
                            unregisterProcess: { self.unregisterProcess(forKey: key) },
                            isCancelled: { self.isCancelled(key) },
                            onProgress: nil,
                            log: { self.log($0) }
                        )
                    }
                }
                self.log("Fast sidecar extract + delta overlay (\(changedOrAdded.count) updated, \(removed.count) removed) for \((coldDir as NSString).lastPathComponent)")
                return (true, true)
            }
        }

        // Cold fallback when no sidecar archive exists yet
        let ok = ArchiveTransfer.copyDirectory(
            from: coldDir,
            to: dstDir,
            deleteExtra: true,
            excludeCaches: false,
            expectedTotalBytes: expectedBytes,
            registerProcess: { self.registerProcess($0, forKey: key) },
            unregisterProcess: { self.unregisterProcess(forKey: key) },
            isCancelled: { self.isCancelled(key) },
            onProgress: onProgress,
            log: { self.log($0) }
        )
        return (ok, ok)
    }

    private func writeCLIShim(at shimPath: String, cliId: String, targetPath: String) -> Bool {
        let fm = FileManager.default
        let parent = (shimPath as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)

        // Idempotent check: skip rewriting if already identical AppStage shim
        if let meta = DriveManager.readCLIShimMetadata(at: shimPath),
           meta.cliId == cliId,
           meta.targetPath == targetPath {
            return false
        }

        // Safety: only overwrite an existing AppStage shim, a symlink resolving to /Volumes/*, or a missing path
        var st = stat()
        if lstat(shimPath, &st) == 0 {
            let isExistingShim = DriveManager.isAppStageCLIShim(at: shimPath)
            let isExternalLink: Bool = {
                guard (st.st_mode & S_IFMT) == S_IFLNK else { return false }
                let real = (shimPath as NSString).resolvingSymlinksInPath
                return DriveManager.isExternalPath(real)
            }()
            guard isExistingShim || isExternalLink else {
                log("Skipped shimming \(shimPath): existing non-external file")
                return false
            }
        }

        let execBin = "/Applications/AppStage.app/Contents/Resources/AppStageExec"
        let content = """
        #!/bin/sh
        # APPSTAGE-CLI-SHIM:\(cliId)
        # APPSTAGE-CLI-TARGET:\(targetPath)
        if [ -x \(shQuote(execBin)) ]; then
          exec \(shQuote(execBin)) --cli \(shQuote(cliId)) --target \(shQuote(targetPath)) --invoked-as "$0" -- "$@"
        fi
        exec \(shQuote(targetPath)) "$@"

        """

        let tmp = "\(shimPath).appstage_shim_\(UUID().uuidString.prefix(6))"
        unlink(tmp)
        do {
            try content.write(toFile: tmp, atomically: false, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp)
            if Darwin.rename(tmp, shimPath) != 0 {
                unlink(tmp)
                return false
            }
            return true
        } catch {
            unlink(tmp)
            return false
        }
    }

    private func installShimsForCLI(_ cli: ManagedCLIApp) -> Int {
        var updated = 0
        for shimPath in cli.shimPaths {
            let target = cli.shimTargets[shimPath] ?? cli.sourceExecutablePath
            if writeCLIShim(at: shimPath, cliId: cli.id, targetPath: target) {
                updated += 1
            }
        }
        return updated
    }

    func restoreShimsForCLI(_ cli: ManagedCLIApp) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let localBin = "\(home)/.local/bin"

        for shimPath in cli.shimPaths {
            guard let meta = DriveManager.readCLIShimMetadata(at: shimPath), meta.cliId == cli.id else {
                continue
            }
            let target = meta.targetPath ?? cli.shimTargets[shimPath] ?? cli.sourceExecutablePath
            // If this was a shadow shim created in ~/.local/bin for a binary that lives elsewhere (e.g. /opt/homebrew/bin/opencode or ~/.kimi-code/bin/kimi),
            // check whether the original tool was in another PATH dir; otherwise restore symlink to target!
            if shimPath.hasPrefix("\(localBin)/") &&
               (target.hasPrefix("/opt/homebrew/bin/") || target.hasPrefix("\(home)/.kimi-code/bin/") || target.hasPrefix("\(home)/.cargo/bin/") || target.hasPrefix("\(home)/go/bin/") || target.hasPrefix("\(home)/.grok/bin/")) {
                unlink(shimPath)
            } else {
                _ = ArchiveTransfer.atomicSymlink(target: target, at: shimPath)
            }
        }
    }

    func refreshAndSyncCLIToolsAsync(completion: ((Int, Int) -> Void)? = nil) {
        cliScanQueue.async { [weak self] in
            guard let self else { return }
            let existing = self.cliApps
            let currentApps = self.apps
            let discovered = DriveManager.discoverExternalCLITools(existing: existing, managedApps: currentApps)

            var shimsUpdated = 0
            if self.autoStageCLITools {
                for cli in discovered {
                    shimsUpdated += self.installShimsForCLI(cli)
                }
            }

            DispatchQueue.main.async {
                let changed = (self.cliApps != discovered)
                self.cliApps = discovered
                for cli in discovered {
                    if self.cliStatuses[cli.id] == nil {
                        if cli.pinnedToNVMe {
                            self.cliStatuses[cli.id] = .pinnedOnNVMe
                        } else if self.persistedState.stagedCLIs[cli.id]?.isStagedOnNVMe == true {
                            self.cliStatuses[cli.id] = self.isT3CodeHoldActive ? .heldByHost(hostName: "T3 Code") : .activeOnNVMe
                        } else {
                            self.cliStatuses[cli.id] = .offloaded
                        }
                    }
                }
                if changed {
                    self.saveConfig()
                }
                if shimsUpdated > 0 {
                    self.log("Synced \(discovered.count) external terminal/CLI tools (\(shimsUpdated) NVMe shims installed/updated)")
                }
                completion?(discovered.count, shimsUpdated)
            }
        }
    }

    private func startLocalBinWatcher() {
        stopLocalBinWatcher()
        let localBin = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin"
        try? FileManager.default.createDirectory(atPath: localBin, withIntermediateDirectories: true)

        let fd = Darwin.open(localBin, O_EVTONLY)
        guard fd >= 0 else { return }
        binWatcherFD = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .link],
            queue: cliScanQueue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.binDebounceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.autoStageCLITools else { return }
                self.refreshAndSyncCLIToolsAsync()
            }
            self.binDebounceWorkItem = item
            self.cliScanQueue.asyncAfter(deadline: .now() + 1.2, execute: item)
        }
        source.setCancelHandler { [weak self] in
            if let fdToClose = self?.binWatcherFD, fdToClose >= 0 {
                Darwin.close(fdToClose)
                self?.binWatcherFD = -1
            }
        }
        binWatcher = source
        source.resume()
        log("Live ~/.local/bin watcher active (keeps CLI NVMe shims synced across self-updates)")
    }

    private func stopLocalBinWatcher() {
        binDebounceWorkItem?.cancel()
        binDebounceWorkItem = nil
        if let watcher = binWatcher {
            watcher.cancel()
            binWatcher = nil
        } else if binWatcherFD >= 0 {
            Darwin.close(binWatcherFD)
            binWatcherFD = -1
        }
    }

    func isCLIRunning(_ cli: ManagedCLIApp) -> Bool {
        if hasLiveCLIPIDLease(for: cli.id) {
            return true
        }
        let runtimeDir = "\(cliStagingDir)/\(cli.id)/"
        if FileManager.default.fileExists(atPath: runtimeDir),
           pgrepMatches(NSRegularExpression.escapedPattern(for: runtimeDir)) {
            return true
        }
        if let sym = cli.runtimeSymlinkPath,
           let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: sym),
           dest.hasPrefix(cliStagingDir),
           pgrepMatches(NSRegularExpression.escapedPattern(for: "\(sym)/")) {
            return true
        }
        if cli.stagingMode == "dataOnly" {
            for cmd in cli.commands {
                if pgrepMatches("(^|/)\\b\(NSRegularExpression.escapedPattern(for: cmd))(\\b|$)") {
                    return true
                }
            }
        }
        return false
    }

    private func cancelCLIGraceTimer(for cliId: String) {
        if let t = cliGraceTimers.removeValue(forKey: cliId) {
            t.cancel()
        }
    }

    private func scheduleCLIGraceOffload(for cli: ManagedCLIApp) {
        cancelCLIGraceTimer(for: cli.id)
        if isT3CodeHoldActive {
            setCLIStatus(cli.id, cli.pinnedToNVMe ? .pinnedOnNVMe : (isCLIRunning(cli) ? .activeOnNVMe : .heldByHost(hostName: "T3 Code")))
            return
        }
        var remaining = max(5, cliGraceSeconds)
        setCLIStatus(cli.id, .waitingGrace(secondsLeft: remaining))
        log("\(cli.name) idle — freeing Mac SSD space in \(remaining)s")

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.isT3CodeHoldActive {
                self.cancelCLIGraceTimer(for: cli.id)
                self.setCLIStatus(cli.id, cli.pinnedToNVMe ? .pinnedOnNVMe : (self.isCLIRunning(cli) ? .activeOnNVMe : .heldByHost(hostName: "T3 Code")))
                return
            }
            if self.isCLIRunning(cli) {
                self.cancelCLIGraceTimer(for: cli.id)
                self.setCLIStatus(cli.id, cli.pinnedToNVMe ? .pinnedOnNVMe : .activeOnNVMe)
                return
            }
            remaining -= 1
            if remaining <= 0 {
                self.cancelCLIGraceTimer(for: cli.id)
                self.offloadCLI(cliId: cli.id)
            } else {
                self.setCLIStatus(cli.id, .waitingGrace(secondsLeft: remaining))
            }
        }
        cliGraceTimers[cli.id] = timer
        timer.resume()
    }

    func togglePinCLI(cliId: String) {
        guard let idx = cliApps.firstIndex(where: { $0.id == cliId }) else { return }
        cliApps[idx].pinnedToNVMe.toggle()
        let isPinned = cliApps[idx].pinnedToNVMe
        let cli = cliApps[idx]
        saveConfig()

        if isPinned {
            cancelCLIGraceTimer(for: cliId)
            stageCLISync(cliId: cliId, requestedTarget: nil, invokedAs: nil, callerPid: nil, onProgress: nil) { _, _ in }
        } else {
            if isCLIRunning(cli) {
                setCLIStatus(cliId, .activeOnNVMe)
            } else if isT3CodeHoldActive {
                setCLIStatus(cliId, .heldByHost(hostName: "T3 Code"))
            } else {
                offloadCLI(cliId: cliId)
            }
        }
    }

    /// Stages a managed CLI tool's binary/runtime bundle AND linked data directories onto Mac SSD synchronously.
    /// Safe for concurrent callers (coalesces waiters) and instant (<1ms) when already staged on NVMe!
    func stageCLISync(
        cliId: String,
        requestedTarget: String?,
        invokedAs: String?,
        callerPid: Int32?,
        probeOnly: Bool = false,
        onProgress: ((String) -> Void)?,
        completion: @escaping (Bool, [String: Any]) -> Void
    ) {
        guard let cli = cliApps.first(where: { $0.id == cliId }) else {
            // Try a quick synchronous re-discovery in case a brand-new CLI shim was just called
            if let fallback = requestedTarget, FileManager.default.isExecutableFile(atPath: fallback) {
                stageArbitraryExecutableSync(rawPath: fallback, callerPid: callerPid, onProgress: onProgress, completion: completion)
                return
            }
            completion(false, ["ok": false, "error": "Unknown CLI tool: \(cliId)"])
            return
        }

        cancelCLIGraceTimer(for: cli.id)
        recordCLIPIDLease(callerPid, for: cli.id)

        let fm = FileManager.default
        let key = "cli:\(cli.id)"
        let effectiveLogicalTarget = (requestedTarget?.isEmpty == false) ? requestedTarget! : cli.sourceExecutablePath

        // Helper to compute final NVMe execPath once runtime is staged
        func resolveStagedExecPath(nvmeRuntimeRoot: String) -> String? {
            switch cli.stagingMode {
            case "dataOnly":
                return effectiveLogicalTarget
            case "singleFile":
                let baseName = (effectiveLogicalTarget as NSString).lastPathComponent
                let candidate = "\(nvmeRuntimeRoot)/\(baseName)"
                return fm.isExecutableFile(atPath: candidate) ? candidate : nil
            case "bundleDir":
                let realTarget = (effectiveLogicalTarget as NSString).resolvingSymlinksInPath
                if let srcDir = cli.runtimeSourceDir {
                    let stdSrc = (srcDir as NSString).resolvingSymlinksInPath
                    let prefix = stdSrc.hasSuffix("/") ? stdSrc : "\(stdSrc)/"
                    if realTarget.hasPrefix(prefix) {
                        let rel = String(realTarget.dropFirst(prefix.count))
                        let cand = "\(nvmeRuntimeRoot)/\(rel)"
                        if fm.isExecutableFile(atPath: cand) { return cand }
                    }
                }
                if let rel = cli.runtimeRelativeExec {
                    let cand = "\(nvmeRuntimeRoot)/\(rel)"
                    if fm.isExecutableFile(atPath: cand) { return cand }
                }
                return nil
            case "symlinkDir":
                // Directory-only external tool bundle (e.g. ~/.t3/tools/* without ~/.local/bin shims)
                if cli.shimPaths.isEmpty && cli.runtimeRelativeExec == nil {
                    return fm.fileExists(atPath: nvmeRuntimeRoot) ? nvmeRuntimeRoot : nil
                }
                // Because runtimeSymlinkPath now points to nvmeRuntimeRoot, resolving effectiveLogicalTarget lands on NVMe!
                let resolved = (effectiveLogicalTarget as NSString).resolvingSymlinksInPath
                if resolved.hasPrefix(nvmeRuntimeRoot) && fm.isExecutableFile(atPath: resolved) {
                    return resolved
                }
                if let rel = cli.runtimeRelativeExec {
                    let cand = "\(nvmeRuntimeRoot)/\(rel)"
                    if fm.isExecutableFile(atPath: cand) { return cand }
                }
                return fm.isExecutableFile(atPath: effectiveLogicalTarget) ? effectiveLogicalTarget : nil
            default:
                return nil
            }
        }

        // Fast path: check if runtime AND all linked dataDirs are ALREADY staged & up to date on NVMe!
        let nvmeRuntimeRoot = "\(cliStagingDir)/\(cli.id)/runtime"
        stateLock.lock()
        let persisted = persistedState.stagedCLIs[cli.id]
        let isBusy = inFlight.contains(key)
        stateLock.unlock()

        if !isBusy, let persisted, persisted.isStagedOnNVMe {
            var allDataStaged = true
            if cli.stageDataDirs {
                for dd in cli.dataDirs {
                    let localDataPath = "\(dataStagingDir)/\(dd.slug)"
                    let curDest = try? fm.destinationOfSymbolicLink(atPath: dd.symlinkPath)
                    if curDest != localDataPath || !fm.fileExists(atPath: localDataPath) {
                        allDataStaged = false
                        break
                    }
                }
            }
            var runtimeStillCurrent = true
            if cli.stagingMode == "singleFile" {
                let realSrc = (effectiveLogicalTarget as NSString).resolvingSymlinksInPath
                var st = stat()
                if stat(realSrc, &st) == 0 {
                    let curM = TimeInterval(st.st_mtimespec.tv_sec)
                    let curS = Int64(st.st_size)
                    if curS != persisted.sourceSize || curM != persisted.sourceMTime {
                        runtimeStillCurrent = false
                    }
                }
            } else if cli.stagingMode == "symlinkDir", let sym = cli.runtimeSymlinkPath {
                let curDest = try? fm.destinationOfSymbolicLink(atPath: sym)
                if curDest != nvmeRuntimeRoot || !fm.fileExists(atPath: nvmeRuntimeRoot) {
                    runtimeStillCurrent = false
                }
            }

            if allDataStaged && runtimeStillCurrent, let execPath = resolveStagedExecPath(nvmeRuntimeRoot: nvmeRuntimeRoot) {
                setCLIStatus(cli.id, cli.pinnedToNVMe ? .pinnedOnNVMe : .activeOnNVMe)
                completion(true, ["ok": true, "execPath": execPath])
                return
            }
        }

        // For non-interactive headless `--version` / `--help` background health probes (e.g. T3 Code polling every 90s),
        // avoid pulling hundreds of MB off external drives when the CLI is currently offloaded.
        if probeOnly {
            let direct = (effectiveLogicalTarget as NSString).resolvingSymlinksInPath
            if fm.isExecutableFile(atPath: direct) {
                completion(true, ["ok": true, "bypassProbe": true, "execPath": direct])
                return
            }
        }

        // Coalesce concurrent requests (or cancel an in-progress offload for this same CLI!)
        let waiterKey = "cli:\(cli.id)"
        stateLock.lock()
        if inFlight.contains(key) {
            if offloadingKeys.contains(key) {
                // Cancel non-destructive offload (NVMe copy stays intact!), resuming first if SIGSTOP'd, then retry
                cancelledKeys.insert(key)
                let proc = activeProcesses[key]
                stateLock.unlock()
                if let proc, proc.isRunning {
                    resumeProcessTree(pid: proc.processIdentifier)
                    proc.terminate()
                }
                workQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.stageCLISync(
                        cliId: cliId,
                        requestedTarget: requestedTarget,
                        invokedAs: invokedAs,
                        callerPid: callerPid,
                        onProgress: onProgress,
                        completion: completion
                    )
                }
                return
            }
            syncWaiters[waiterKey, default: []].append(SyncWaiter(
                onProgress: onProgress ?? { _ in },
                onComplete: { ok, payload in
                    if ok, let exec = resolveStagedExecPath(nvmeRuntimeRoot: nvmeRuntimeRoot) {
                        var patched = payload
                        patched["execPath"] = exec
                        completion(true, patched)
                    } else {
                        completion(ok, payload)
                    }
                }
            ))
            stateLock.unlock()
            return
        }
        inFlight.insert(key)
        syncWaiters[waiterKey, default: []].append(SyncWaiter(onProgress: onProgress ?? { _ in }, onComplete: completion))
        stateLock.unlock()
        clearCancelled(key)

        // Verify external volume is genuinely mounted
        let requiredExternalPaths = ([cli.runtimeSourceDir, cli.stagingMode == "dataOnly" ? nil : (effectiveLogicalTarget as NSString).resolvingSymlinksInPath].compactMap { $0 }
            + cli.dataDirs.map(\.coldPath)).filter { DriveManager.isExternalPath($0) }
        for extPath in requiredExternalPaths {
            if !DriveManager.isVolumeMounted(for: extPath) {
                stateLock.lock()
                inFlight.remove(key)
                stateLock.unlock()
                let msg = unavailableDriveMessage(for: extPath, itemName: cli.name)
                log("Cannot stage CLI \(cli.name): \(msg.title)")
                completeSyncWaiters(key: waiterKey, ok: false, payload: ["ok": false, "error": "\(msg.title). \(msg.detail)"])
                return
            }
        }

        setCLIStatus(cli.id, .staging(detail: "Loading…"))
        upsertTransfer(ActiveTransfer(
            id: key,
            title: "Starting \(cli.name)",
            subtitle: "Loading from \(cli.driveName) to Mac SSD…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: nil,
            isCancellable: true
        ))
        notifySyncProgress(key: waiterKey, message: "Loading \(cli.name) from \(cli.driveName) to Mac SSD…")

        workQueue.async { [weak self] in
            guard let self else { return }
            var completedOK = false
            var completionPayload: [String: Any] = ["ok": false, "error": "Failed loading \(cli.name) to Mac SSD"]
            defer {
                self.stateLock.lock()
                self.inFlight.remove(key)
                self.stateLock.unlock()
                self.removeTransfer(id: key)
                self.completeSyncWaiters(key: waiterKey, ok: completedOK, payload: completionPayload)
                self.refreshDiskSpace()
            }

            let t0 = Date()
            self.log("Staging CLI \(cli.name) (\(cli.stagingMode)) to Mac SSD...")

            let makeProgress: (String) -> (ArchiveTransfer.ProgressUpdate) -> Void = { [weak self] sub in
                return { [weak self] upd in
                    guard let self else { return }
                    let pct = upd.fraction.map { "\(Int($0 * 100))%" } ?? ""
                    self.setCLIStatus(cli.id, .staging(detail: pct.isEmpty ? "Loading…" : "Loading \(pct)"))
                    self.upsertTransfer(ActiveTransfer(
                        id: key,
                        title: "Starting \(cli.name)",
                        subtitle: sub,
                        detail: upd.detailText,
                        progress: upd.fraction,
                        speedBytesPerSec: upd.speedBytesPerSec,
                        iconPath: nil,
                        isCancellable: true
                    ))
                    self.notifySyncProgress(key: waiterKey, message: "\(sub) \(upd.detailText)")
                }
            }

            var srcMTime: TimeInterval = 0
            var srcSize: Int64 = 0
            var stagedSymlinkRuntime = false
            var shouldWarmRuntimeSidecar: String? = nil
            var shouldWarmFileSidecar: (src: String, size: Int64, mtime: TimeInterval)? = nil
            var shouldWarmDataSidecars: [(coldPath: String, localPath: String)] = []

            // 1. Stage runtime binary or bundle directory
            switch cli.stagingMode {
            case "dataOnly":
                break

            case "singleFile":
                let realSrc = (effectiveLogicalTarget as NSString).resolvingSymlinksInPath
                guard fm.fileExists(atPath: realSrc) else {
                    completionPayload = ["ok": false, "error": "\(cli.name) binary not found at \(realSrc)"]
                    self.setCLIStatus(cli.id, .error(message: "Missing binary"))
                    return
                }
                var st = stat()
                if stat(realSrc, &st) == 0 {
                    srcMTime = TimeInterval(st.st_mtimespec.tv_sec)
                    srcSize = Int64(st.st_size)
                }
                let dstBin = "\(nvmeRuntimeRoot)/\((effectiveLogicalTarget as NSString).lastPathComponent)"
                var needCopy = true
                var dstSt = stat()
                if stat(dstBin, &dstSt) == 0,
                   Int64(dstSt.st_size) == srcSize,
                   TimeInterval(dstSt.st_mtimespec.tv_sec) == srcMTime {
                    needCopy = false
                }
                if needCopy {
                    try? fm.createDirectory(atPath: nvmeRuntimeRoot, withIntermediateDirectories: true)
                    let ok: Bool = self.withDriveIO(path: realSrc, priority: .high, key: key) {
                        if srcSize >= 32 * 1024 * 1024 && self.isFastFileSidecarFresh(for: realSrc, size: srcSize, mtime: srcMTime) {
                            return ArchiveTransfer.extractArchiveStreaming(
                                aarPath: self.fastSidecarPaths(for: realSrc).aar,
                                to: nvmeRuntimeRoot,
                                registerProcess: { self.registerProcess($0, forKey: key) },
                                unregisterProcess: { self.unregisterProcess(forKey: key) },
                                isCancelled: { self.isCancelled(key) },
                                onProgress: makeProgress("Loading \(cli.name) binary…"),
                                log: { self.log($0) }
                            )
                        } else {
                            let copied = ArchiveTransfer.copySingleFile(
                                from: realSrc,
                                to: dstBin,
                                registerProcess: { self.registerProcess($0, forKey: key) },
                                unregisterProcess: { self.unregisterProcess(forKey: key) },
                                isCancelled: { self.isCancelled(key) },
                                onProgress: makeProgress("Loading \(cli.name) binary…"),
                                log: { self.log($0) }
                            )
                            if copied && srcSize >= 32 * 1024 * 1024 {
                                shouldWarmFileSidecar = (realSrc, srcSize, srcMTime)
                            }
                            return copied
                        }
                    }
                    guard ok else {
                        self.setCLIStatus(cli.id, .offloaded)
                        return
                    }
                }

            case "bundleDir":
                guard let srcDir = cli.runtimeSourceDir, fm.fileExists(atPath: srcDir) else {
                    completionPayload = ["ok": false, "error": "\(cli.name) runtime folder missing"]
                    self.setCLIStatus(cli.id, .error(message: "Missing runtime"))
                    return
                }
                var st = stat()
                if stat(srcDir, &st) == 0 { srcMTime = TimeInterval(st.st_mtimespec.tv_sec) }
                let existingExec = resolveStagedExecPath(nvmeRuntimeRoot: nvmeRuntimeRoot)
                if existingExec == nil || persisted?.sourceMTime != srcMTime {
                    let expBytes = DriveManager.cachedSize(for: srcDir) ?? cli.estimatedBytes
                    let res = self.withDriveIO(path: srcDir, priority: .high, key: key) {
                        self.stageDirectoryFromCold(
                            coldDir: srcDir,
                            to: nvmeRuntimeRoot,
                            expectedBytes: expBytes,
                            key: key,
                            onProgress: makeProgress("Loading \(cli.name) bundle…")
                        )
                    }
                    if res.needsSidecarWarm {
                        shouldWarmRuntimeSidecar = srcDir
                    }
                    guard res.ok else {
                        ArchiveTransfer.forceRemove(nvmeRuntimeRoot)
                        self.setCLIStatus(cli.id, .offloaded)
                        return
                    }
                }

            case "symlinkDir":
                guard let srcDir = cli.runtimeSourceDir, let symPath = cli.runtimeSymlinkPath, fm.fileExists(atPath: srcDir) else {
                    completionPayload = ["ok": false, "error": "\(cli.name) folder missing on \(cli.driveName)"]
                    self.setCLIStatus(cli.id, .error(message: "Missing folder"))
                    return
                }
                let curDest = try? fm.destinationOfSymbolicLink(atPath: symPath)
                if curDest != nvmeRuntimeRoot || !fm.fileExists(atPath: nvmeRuntimeRoot) {
                    let expBytes = DriveManager.cachedSize(for: srcDir) ?? cli.estimatedBytes
                    let res = self.withDriveIO(path: srcDir, priority: .high, key: key) {
                        self.stageDirectoryFromCold(
                            coldDir: srcDir,
                            to: nvmeRuntimeRoot,
                            expectedBytes: expBytes,
                            key: key,
                            onProgress: makeProgress("Loading \(cli.name)…")
                        )
                    }
                    if res.needsSidecarWarm {
                        shouldWarmRuntimeSidecar = srcDir
                    }
                    guard res.ok else {
                        ArchiveTransfer.forceRemove(nvmeRuntimeRoot)
                        self.setCLIStatus(cli.id, .offloaded)
                        return
                    }
                    guard ArchiveTransfer.atomicSymlink(target: nvmeRuntimeRoot, at: symPath) else {
                        ArchiveTransfer.forceRemove(nvmeRuntimeRoot)
                        self.setCLIStatus(cli.id, .error(message: "Link failed"))
                        return
                    }
                }
                stagedSymlinkRuntime = true

            default:
                break
            }

            // 2. Stage linked data dirs (reuses ManagedApp .aar if shared like dot-cursor, or fast sidecar .aar + delta overlay!)
            var stagedSlugs: [String] = []
            if cli.stageDataDirs && !cli.dataDirs.isEmpty {
                for dd in cli.dataDirs {
                    if self.isCancelled(key) {
                        self.setCLIStatus(cli.id, .offloaded)
                        return
                    }
                    let localDataPath = "\(self.dataStagingDir)/\(dd.slug)"
                    let curDest = try? fm.destinationOfSymbolicLink(atPath: dd.symlinkPath)
                    if curDest == localDataPath && fm.fileExists(atPath: localDataPath) {
                        stagedSlugs.append(dd.slug)
                        continue
                    }
                    if curDest == nil && self.isRealDirectory(dd.symlinkPath) {
                        stagedSlugs.append(dd.slug)
                        continue
                    }

                    let managedAAR = self.archivePath(for: dd.coldPath)
                    let sub = "Loading \(dd.label)…"
                    let ok: Bool = self.withDriveIO(path: dd.coldPath, priority: .high, key: key) {
                        if fm.fileExists(atPath: managedAAR) {
                            let extracted = ArchiveTransfer.extractArchiveStreaming(
                                aarPath: managedAAR,
                                to: localDataPath,
                                registerProcess: { self.registerProcess($0, forKey: key) },
                                unregisterProcess: { self.unregisterProcess(forKey: key) },
                                isCancelled: { self.isCancelled(key) },
                                onProgress: makeProgress(sub),
                                log: { self.log($0) }
                            )
                            // Merge any stray files written directly into placeholder coldPath while offloaded
                            if extracted, let stray = try? fm.contentsOfDirectory(atPath: dd.coldPath), !stray.isEmpty {
                                _ = ArchiveTransfer.copyDirectory(
                                    from: dd.coldPath,
                                    to: localDataPath,
                                    deleteExtra: false,
                                    excludeCaches: false,
                                    expectedTotalBytes: 0,
                                    registerProcess: { self.registerProcess($0, forKey: key) },
                                    unregisterProcess: { self.unregisterProcess(forKey: key) },
                                    isCancelled: { self.isCancelled(key) },
                                    onProgress: nil,
                                    log: { self.log($0) }
                                )
                            }
                            return extracted
                        } else if fm.fileExists(atPath: dd.coldPath) {
                            let expBytes = DriveManager.cachedSize(for: dd.coldPath) ?? 0
                            let res = self.stageDirectoryFromCold(
                                coldDir: dd.coldPath,
                                to: localDataPath,
                                expectedBytes: expBytes,
                                key: key,
                                onProgress: makeProgress(sub)
                            )
                            if res.needsSidecarWarm {
                                shouldWarmDataSidecars.append((dd.coldPath, localDataPath))
                            }
                            return res.ok
                        } else {
                            return false
                        }
                    }

                    guard ok else {
                        ArchiveTransfer.forceRemove(localDataPath)
                        if self.isCancelled(key) {
                            self.setCLIStatus(cli.id, .offloaded)
                            return
                        }
                        continue
                    }

                    if ArchiveTransfer.atomicSymlink(target: localDataPath, at: dd.symlinkPath) {
                        stagedSlugs.append(dd.slug)
                    }
                }
            }

            guard let execPath = resolveStagedExecPath(nvmeRuntimeRoot: nvmeRuntimeRoot) else {
                completionPayload = ["ok": false, "error": "Could not locate staged executable for \(cli.name)"]
                self.setCLIStatus(cli.id, .error(message: "Exec missing"))
                return
            }

            self.stateLock.lock()
            self.persistedState.stagedCLIs[cli.id] = PersistedCLIState(
                cliId: cli.id,
                isStagedOnNVMe: true,
                stagedRuntimePath: cli.stagingMode == "dataOnly" ? nil : nvmeRuntimeRoot,
                stagedExecPath: execPath,
                sourceMTime: srcMTime,
                sourceSize: srcSize,
                stagedDataSlugs: stagedSlugs,
                stagedSymlinkRuntime: stagedSymlinkRuntime,
                lastStagedAt: Date()
            )
            self.stateLock.unlock()
            self.saveState()

            let elapsed = String(format: "%.1f", Date().timeIntervalSince(t0))
            self.log("Loaded CLI \(cli.name) to Mac SSD in \(elapsed)s (data dirs: \(stagedSlugs.count))")
            let postStatus: AppLiveStatus = cli.pinnedToNVMe
                ? .pinnedOnNVMe
                : ((callerPid == nil && self.isT3CodeHoldActive) ? .heldByHost(hostName: "T3 Code") : .activeOnNVMe)
            self.setCLIStatus(cli.id, postStatus)

            completedOK = true
            completionPayload = ["ok": true, "execPath": execPath]

            // Asynchronously build fast sequential sidecar archives from NVMe under .low priority (never blocks foreground launches!)
            if let warmFile = shouldWarmFileSidecar {
                self.stubUpgradeQueue.async { [weak self] in
                    guard let self, FileManager.default.fileExists(atPath: nvmeRuntimeRoot) else { return }
                    let warmKey = "warm:file:\(cli.id)"
                    let sidecar = self.fastSidecarPaths(for: warmFile.src)
                    let packed = self.withDriveIO(path: warmFile.src, priority: .low, key: warmKey) {
                        ArchiveTransfer.packArchive(
                            srcDir: nvmeRuntimeRoot,
                            to: sidecar.aar,
                            compression: self.compressionMode,
                            excludeCaches: false,
                            registerProcess: { self.registerProcess($0, forKey: warmKey) },
                            unregisterProcess: { self.unregisterProcess(forKey: warmKey) },
                            isCancelled: { false },
                            onProgress: nil,
                            log: { self.log($0) }
                        )
                    }
                    if packed {
                        self.saveFastFileSidecarMeta(for: warmFile.src, size: warmFile.size, mtime: warmFile.mtime)
                        self.log("Cached fast sequential archive for \(cli.name) binary")
                    }
                }
            }
            if let warmSrc = shouldWarmRuntimeSidecar {
                self.stubUpgradeQueue.async { [weak self] in
                    guard let self, FileManager.default.fileExists(atPath: nvmeRuntimeRoot) else { return }
                    let warmKey = "warm:runtime:\(cli.id)"
                    let sidecar = self.fastSidecarPaths(for: warmSrc)
                    let packed = self.withDriveIO(path: warmSrc, priority: .low, key: warmKey) {
                        ArchiveTransfer.packArchive(
                            srcDir: nvmeRuntimeRoot,
                            to: sidecar.aar,
                            compression: self.compressionMode,
                            excludeCaches: false,
                            registerProcess: { self.registerProcess($0, forKey: warmKey) },
                            unregisterProcess: { self.unregisterProcess(forKey: warmKey) },
                            isCancelled: { false },
                            onProgress: nil,
                            log: { self.log($0) }
                        )
                    }
                    if packed {
                        self.saveFastSidecarMeta(for: warmSrc)
                        self.log("Cached fast sequential archive for \(cli.name) runtime bundle")
                    }
                }
            }
            for item in shouldWarmDataSidecars {
                self.stubUpgradeQueue.async { [weak self] in
                    guard let self, FileManager.default.fileExists(atPath: item.localPath) else { return }
                    let warmKey = "warm:data:\(cli.id):\((item.coldPath as NSString).lastPathComponent)"
                    let sidecar = self.fastSidecarPaths(for: item.coldPath)
                    let packed = self.withDriveIO(path: item.coldPath, priority: .low, key: warmKey) {
                        ArchiveTransfer.packArchive(
                            srcDir: item.localPath,
                            to: sidecar.aar,
                            compression: self.compressionMode,
                            excludeCaches: false,
                            registerProcess: { self.registerProcess($0, forKey: warmKey) },
                            unregisterProcess: { self.unregisterProcess(forKey: warmKey) },
                            isCancelled: { false },
                            onProgress: nil,
                            log: { self.log($0) }
                        )
                    }
                    if packed {
                        self.saveFastSidecarMeta(for: item.coldPath)
                        self.log("Cached fast sequential archive for \(cli.name) data")
                    }
                }
            }
        }
    }

    /// Stages ANY arbitrary external executable binary (invoked via `appstage-exec --run <path>`) to Mac SSD.
    func stageArbitraryExecutableSync(
        rawPath: String,
        callerPid: Int32?,
        onProgress: ((String) -> Void)?,
        completion: @escaping (Bool, [String: Any]) -> Void
    ) {
        let fm = FileManager.default
        let expanded = (rawPath as NSString).expandingTildeInPath
        let realPath = (expanded as NSString).resolvingSymlinksInPath

        // If it matches an existing ManagedCLIApp, delegate straight to stageCLISync!
        if let matchedCLI = cliApps.first(where: { cli in
            cli.shimPaths.contains(expanded)
                || (cli.sourceExecutablePath as NSString).resolvingSymlinksInPath == realPath
                || cli.shimTargets.values.contains(where: { ($0 as NSString).resolvingSymlinksInPath == realPath })
        }) {
            stageCLISync(
                cliId: matchedCLI.id,
                requestedTarget: expanded,
                invokedAs: (expanded as NSString).lastPathComponent,
                callerPid: callerPid,
                onProgress: onProgress,
                completion: completion
            )
            return
        }

        // Already on internal NVMe SSD -> execute directly!
        guard DriveManager.isExternalPath(realPath) else {
            if fm.isExecutableFile(atPath: expanded) {
                completion(true, ["ok": true, "execPath": expanded])
            } else {
                completion(false, ["ok": false, "error": "Not executable: \(expanded)"])
            }
            return
        }

        guard DriveManager.isVolumeMounted(for: realPath), fm.isExecutableFile(atPath: realPath) else {
            let msg = unavailableDriveMessage(for: realPath, itemName: (realPath as NSString).lastPathComponent)
            completion(false, ["ok": false, "error": "\(msg.title). \(msg.detail)"])
            return
        }

        let rel = String(realPath.dropFirst("/Volumes/".count))
        let nvmePath = "\(filesStagingDir)/\(rel)"
        let key = "exec:\(realPath)"

        workQueue.async { [weak self] in
            guard let self else { return }
            var srcSt = stat()
            var dstSt = stat()
            let needCopy: Bool
            if stat(realPath, &srcSt) == 0, stat(nvmePath, &dstSt) == 0,
               srcSt.st_size == dstSt.st_size,
               srcSt.st_mtimespec.tv_sec == dstSt.st_mtimespec.tv_sec {
                needCopy = false
            } else {
                needCopy = true
            }

            if needCopy {
                onProgress?("Loading \((realPath as NSString).lastPathComponent) to Mac SSD…")
                let ok = self.withDriveIO(path: realPath, priority: .high, key: key) {
                    ArchiveTransfer.copySingleFile(
                        from: realPath,
                        to: nvmePath,
                        registerProcess: { self.registerProcess($0, forKey: key) },
                        unregisterProcess: { self.unregisterProcess(forKey: key) },
                        isCancelled: { self.isCancelled(key) },
                        onProgress: { upd in
                            onProgress?("Loading \((realPath as NSString).lastPathComponent)… \(upd.detailText)")
                        },
                        log: { self.log($0) }
                    )
                }
                guard ok else {
                    completion(false, ["ok": false, "error": "Failed copying \(realPath) to Mac SSD"])
                    return
                }
            }

            let origMTime = TimeInterval(srcSt.st_mtimespec.tv_sec)
            let rec = StagedFileRecord(
                displayName: (realPath as NSString).lastPathComponent,
                coldPath: realPath,
                nvmePath: nvmePath,
                symlinkPath: nil,
                isDirectory: false,
                sizeBytes: Int64(srcSt.st_size),
                originalMTime: origMTime,
                stagedAt: Date(),
                idleChecksWithoutUsers: 0
            )
            self.stateLock.lock()
            self.persistedState.stagedFiles[nvmePath] = rec
            self.stateLock.unlock()
            self.saveState()
            completion(true, ["ok": true, "execPath": nvmePath])
        }
    }

    func offloadCLI(cliId: String, force: Bool = false) {
        guard let cli = cliApps.first(where: { $0.id == cliId }) else { return }
        if cli.pinnedToNVMe && !force { return }
        if !force && isT3CodeHoldActive {
            cancelCLIGraceTimer(for: cli.id)
            setCLIStatus(cli.id, isCLIRunning(cli) ? .activeOnNVMe : .heldByHost(hostName: "T3 Code"))
            return
        }
        if isCLIRunning(cli) { return }

        let key = "cli:\(cli.id)"
        let fm = FileManager.default
        let nvmeRuntimeRoot = "\(cliStagingDir)/\(cli.id)/runtime"

        stateLock.lock()
        let persisted = persistedState.stagedCLIs[cli.id]
        if inFlight.contains(key) {
            stateLock.unlock()
            return
        }
        let hasStagedRuntime = fm.fileExists(atPath: nvmeRuntimeRoot) || (persisted?.isStagedOnNVMe == true)
        let hasStagedData = cli.dataDirs.contains { dd in
            let localData = "\(dataStagingDir)/\(dd.slug)"
            let dest = try? fm.destinationOfSymbolicLink(atPath: dd.symlinkPath)
            return dest == localData || fm.fileExists(atPath: localData)
        }
        if !hasStagedRuntime && !hasStagedData {
            stateLock.unlock()
            setCLIStatus(cli.id, .offloaded)
            return
        }
        inFlight.insert(key)
        offloadingKeys.insert(key)
        if force { forcedOffloadingKeys.insert(key) }
        stateLock.unlock()
        clearCancelled(key)

        // Ensure target external drive is genuinely mounted before syncing back
        let extTargets = ([cli.runtimeSourceDir].compactMap { $0 } + cli.dataDirs.map(\.coldPath))
            .filter { DriveManager.isExternalPath($0) }
        for ext in extTargets where !DriveManager.isVolumeMounted(for: ext) {
            stateLock.lock()
            inFlight.remove(key)
            offloadingKeys.remove(key)
            forcedOffloadingKeys.remove(key)
            stateLock.unlock()
            log("Delaying CLI offload of \(cli.name): external drive not mounted")
            return
        }

        setCLIStatus(cli.id, .offloading(detail: "Saving…"))
        upsertTransfer(ActiveTransfer(
            id: key,
            title: "Freeing Space: \(cli.name)",
            subtitle: "Syncing back to \(cli.driveName)…",
            detail: "",
            progress: nil,
            speedBytesPerSec: 0,
            iconPath: nil,
            isCancellable: false
        ))

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(key)
                self.offloadingKeys.remove(key)
                self.forcedOffloadingKeys.remove(key)
                self.stateLock.unlock()
                self.removeTransfer(id: key)
                self.refreshDiskSpace()
            }

            let t0 = Date()
            self.log("Offloading CLI \(cli.name) back to \(cli.driveName)...")

            let shouldAbortOffload: () -> Bool = {
                self.isCLIRunning(cli) || self.isCancelled(key) || (!force && self.isT3CodeHoldActive)
            }
            let abortStatus: () -> AppLiveStatus = {
                if cli.pinnedToNVMe { return .pinnedOnNVMe }
                if self.isCLIRunning(cli) { return .activeOnNVMe }
                return self.isT3CodeHoldActive ? .heldByHost(hostName: "T3 Code") : .activeOnNVMe
            }

            if shouldAbortOffload() {
                self.setCLIStatus(cli.id, abortStatus())
                return
            }

            // 1. Sync & offload symlinkDir runtime (keeps cold dir 100% live + builds fast sequential sidecar .aar!)
            if cli.stagingMode == "symlinkDir",
               let srcDir = cli.runtimeSourceDir,
               let symPath = cli.runtimeSymlinkPath,
               fm.fileExists(atPath: nvmeRuntimeRoot) {
                let synced = self.withDriveIO(path: srcDir, priority: .low, key: key) {
                    ArchiveTransfer.copyDirectory(
                        from: nvmeRuntimeRoot,
                        to: srcDir,
                        deleteExtra: true,
                        excludeCaches: false,
                        expectedTotalBytes: 0,
                        registerProcess: { self.registerProcess($0, forKey: key) },
                        unregisterProcess: { self.unregisterProcess(forKey: key) },
                        isCancelled: { self.isCancelled(key) },
                        onProgress: nil,
                        log: { self.log($0) }
                    )
                }
                guard synced, !shouldAbortOffload() else {
                    self.setCLIStatus(cli.id, abortStatus())
                    return
                }
                let sidecar = self.fastSidecarPaths(for: srcDir)
                let packed = self.withDriveIO(path: srcDir, priority: .low, key: key) {
                    ArchiveTransfer.packArchive(
                        srcDir: nvmeRuntimeRoot,
                        to: sidecar.aar,
                        compression: self.compressionMode,
                        excludeCaches: false,
                        registerProcess: { self.registerProcess($0, forKey: key) },
                        unregisterProcess: { self.unregisterProcess(forKey: key) },
                        isCancelled: { self.isCancelled(key) },
                        onProgress: nil,
                        log: { self.log($0) }
                    )
                }
                if packed {
                    self.saveFastSidecarMeta(for: srcDir)
                }
                if shouldAbortOffload() {
                    self.setCLIStatus(cli.id, abortStatus())
                    return
                }
                if ArchiveTransfer.atomicSymlink(target: srcDir, at: symPath) {
                    ArchiveTransfer.forceRemove(nvmeRuntimeRoot)
                }
            } else if cli.stagingMode == "singleFile" || cli.stagingMode == "bundleDir" {
                if !shouldAbortOffload() {
                    ArchiveTransfer.forceRemove(nvmeRuntimeRoot)
                }
            }

            // 2. Sync & offload linked data dirs (respecting shared leases like ~/.cursor with Cursor.app!)
            for dd in cli.dataDirs {
                if shouldAbortOffload() {
                    self.setCLIStatus(cli.id, abortStatus())
                    return
                }
                if self.isSharedDataDirInUse(dd, excludingCLI: cli.id) {
                    self.log("Keeping shared data dir \(dd.label) on Mac SSD (used by another app)")
                    continue
                }
                let localDataPath = "\(self.dataStagingDir)/\(dd.slug)"
                let curDest = try? fm.destinationOfSymbolicLink(atPath: dd.symlinkPath)
                guard curDest == localDataPath || fm.fileExists(atPath: localDataPath) else { continue }

                let managedAAR = self.archivePath(for: dd.coldPath)
                if fm.fileExists(atPath: managedAAR) {
                    // Shared ManagedApp .aar format (e.g. dot-cursor.aar)
                    let ok = self.withDriveIO(path: dd.coldPath, priority: .low, key: key) {
                        ArchiveTransfer.packArchive(
                            srcDir: localDataPath,
                            to: managedAAR,
                            compression: self.compressionMode,
                            excludeCaches: self.excludeDisposableCaches,
                            registerProcess: { self.registerProcess($0, forKey: key) },
                            unregisterProcess: { self.unregisterProcess(forKey: key) },
                            isCancelled: { self.isCancelled(key) },
                            onProgress: nil,
                            log: { self.log($0) }
                        )
                    }
                    guard ok, !shouldAbortOffload() else {
                        self.setCLIStatus(cli.id, abortStatus())
                        return
                    }
                    try? fm.createDirectory(atPath: dd.coldPath, withIntermediateDirectories: true)
                    if ArchiveTransfer.atomicSymlink(target: dd.coldPath, at: dd.symlinkPath) {
                        ArchiveTransfer.forceRemove(localDataPath)
                    }
                } else {
                    // Live external CLI data folder: rsync back so coldPath stays 100% readable when idle + build fast sidecar .aar!
                    let synced = self.withDriveIO(path: dd.coldPath, priority: .low, key: key) {
                        ArchiveTransfer.copyDirectory(
                            from: localDataPath,
                            to: dd.coldPath,
                            deleteExtra: true,
                            excludeCaches: false,
                            expectedTotalBytes: 0,
                            registerProcess: { self.registerProcess($0, forKey: key) },
                            unregisterProcess: { self.unregisterProcess(forKey: key) },
                            isCancelled: { self.isCancelled(key) },
                            onProgress: nil,
                            log: { self.log($0) }
                        )
                    }
                    guard synced, !shouldAbortOffload() else {
                        self.setCLIStatus(cli.id, abortStatus())
                        return
                    }
                    let sidecar = self.fastSidecarPaths(for: dd.coldPath)
                    let packed = self.withDriveIO(path: dd.coldPath, priority: .low, key: key) {
                        ArchiveTransfer.packArchive(
                            srcDir: localDataPath,
                            to: sidecar.aar,
                            compression: self.compressionMode,
                            excludeCaches: false,
                            registerProcess: { self.registerProcess($0, forKey: key) },
                            unregisterProcess: { self.unregisterProcess(forKey: key) },
                            isCancelled: { self.isCancelled(key) },
                            onProgress: nil,
                            log: { self.log($0) }
                        )
                    }
                    if packed {
                        self.saveFastSidecarMeta(for: dd.coldPath)
                    }
                    if shouldAbortOffload() {
                        self.setCLIStatus(cli.id, abortStatus())
                        return
                    }
                    if ArchiveTransfer.atomicSymlink(target: dd.coldPath, at: dd.symlinkPath) {
                        ArchiveTransfer.forceRemove(localDataPath)
                    }
                }
            }

            self.stateLock.lock()
            self.persistedState.stagedCLIs.removeValue(forKey: cli.id)
            self.stateLock.unlock()
            self.saveState()

            let elapsed = String(format: "%.1f", Date().timeIntervalSince(t0))
            self.log("Offloaded CLI \(cli.name) back to \(cli.driveName) in \(elapsed)s")
            self.setCLIStatus(cli.id, .offloaded)
        }
    }

    func reconcileStagedCLIs() {
        let openNow = isT3CodeOpen()
        if openNow != isT3CodeOpenNow {
            isT3CodeOpenNow = openNow
            if openNow && keepToolsOnSSDWhileT3CodeOpen {
                log("Detected T3 Code open — holding staged CLI & agent tools on Mac SSD")
                applyT3CodeHoldNow()
                stageT3CodeDirectToolsIfNeeded()
            }
        }

        let holdActive = isT3CodeHoldActive
        let currentCLIs = cliApps
        guard !currentCLIs.isEmpty else { return }

        for cli in currentCLIs {
            if cli.pinnedToNVMe { continue }

            let key = "cli:\(cli.id)"
            stateLock.lock()
            let busy = inFlight.contains(key)
            let isOffloading = offloadingKeys.contains(key)
            let isForcedOffload = forcedOffloadingKeys.contains(key)
            let stagedRec = persistedState.stagedCLIs[cli.id]
            stateLock.unlock()

            if holdActive {
                if cliGraceTimers[cli.id] != nil {
                    cancelCLIGraceTimer(for: cli.id)
                }
                if isOffloading && !isForcedOffload {
                    cancelTransfer(key: key)
                    continue
                }
                if busy { continue }
                let nvmeRuntime = "\(cliStagingDir)/\(cli.id)/runtime"
                let hasStaged = (stagedRec?.isStagedOnNVMe == true) || FileManager.default.fileExists(atPath: nvmeRuntime)
                if hasStaged {
                    setCLIStatus(cli.id, isCLIRunning(cli) ? .activeOnNVMe : .heldByHost(hostName: "T3 Code"))
                }
                continue
            }

            if cliGraceTimers[cli.id] != nil { continue }
            if busy { continue }

            let nvmeRuntime = "\(cliStagingDir)/\(cli.id)/runtime"
            let hasStaged = (stagedRec?.isStagedOnNVMe == true) || FileManager.default.fileExists(atPath: nvmeRuntime)
            guard hasStaged else { continue }

            if isCLIRunning(cli) {
                setCLIStatus(cli.id, .activeOnNVMe)
            } else if cli.autoOffload {
                scheduleCLIGraceOffload(for: cli)
            }
        }
    }

    // MARK: - Unix Domain Socket Server (Concurrent Sync + Async NDJSON Protocol)

    private func sendJSONLine(_ dict: [String: Any], to fd: Int32) {
        guard var data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    return
                }
                sent += n
            }
        }
    }

    private func startUnixSocketServer() {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < maxLen else { close(fd); return }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { cPtr in
                for (i, b) in bytes.enumerated() { cPtr[i] = CChar(bitPattern: b) }
                cPtr[bytes.count] = 0
            }
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard bindRC == 0, listen(fd, 64) == 0 else {
            close(fd)
            return
        }

        serverSocketFD = fd
        log("Listening on \(socketPath)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let self, self.serverSocketFD >= 0 {
                let clientFD = accept(self.serverSocketFD, nil, nil)
                if clientFD < 0 { continue }
                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                self.socketClientQueue.async { [weak self] in
                    self?.handleClient(fd: clientFD)
                }
            }
        }
    }

    private func handleClient(fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.contains(0x0A) { break }
        }
        guard let req = try? JSONDecoder().decode(StubRequest.self, from: buffer) else {
            close(fd)
            return
        }

        switch req.action {
        case "launch":
            defer { close(fd) }
            if let appName = req.app {
                stageAndLaunch(appFileName: appName, urls: req.urls ?? [], args: req.args ?? [], launchApp: true)
            }

        case "stage-app-sync":
            guard let appName = req.app else {
                sendJSONLine(["ok": false, "error": "Missing app name"], to: fd)
                close(fd)
                return
            }
            let sem = DispatchSemaphore(value: 0)
            var finalPayload: [String: Any] = ["ok": false, "error": "Timeout"]
            stageAndLaunch(
                appFileName: appName,
                urls: req.urls ?? [],
                args: req.args ?? [],
                launchApp: req.launch ?? false,
                callerPid: req.callerPid,
                onProgress: { [weak self] msg in
                    self?.sendJSONLine(["status": "progress", "message": msg], to: fd)
                },
                completion: { _, payload in
                    finalPayload = payload
                    sem.signal()
                }
            )
            sem.wait()
            sendJSONLine(finalPayload, to: fd)
            close(fd)

        case "stage-cli-sync":
            guard let cliId = req.cliId else {
                sendJSONLine(["ok": false, "error": "Missing cliId"], to: fd)
                close(fd)
                return
            }
            let sem = DispatchSemaphore(value: 0)
            var finalPayload: [String: Any] = ["ok": false, "error": "Failed staging CLI"]
            stageCLISync(
                cliId: cliId,
                requestedTarget: req.path,
                invokedAs: req.invokedAs,
                callerPid: req.callerPid,
                probeOnly: req.probeOnly ?? false,
                onProgress: { [weak self] msg in
                    self?.sendJSONLine(["status": "progress", "message": msg], to: fd)
                },
                completion: { _, payload in
                    finalPayload = payload
                    sem.signal()
                }
            )
            sem.wait()
            sendJSONLine(finalPayload, to: fd)
            close(fd)

        case "stage-exec-sync":
            guard let targetPath = req.path else {
                sendJSONLine(["ok": false, "error": "Missing path"], to: fd)
                close(fd)
                return
            }
            let sem = DispatchSemaphore(value: 0)
            var finalPayload: [String: Any] = ["ok": false, "error": "Failed staging executable"]
            stageArbitraryExecutableSync(
                rawPath: targetPath,
                callerPid: req.callerPid,
                onProgress: { [weak self] msg in
                    self?.sendJSONLine(["status": "progress", "message": msg], to: fd)
                },
                completion: { _, payload in
                    finalPayload = payload
                    sem.signal()
                }
            )
            sem.wait()
            sendJSONLine(finalPayload, to: fd)
            close(fd)

        case "sync-clis":
            let sem = DispatchSemaphore(value: 0)
            var count = 0
            var updated = 0
            refreshAndSyncCLIToolsAsync { c, u in
                count = c
                updated = u
                sem.signal()
            }
            sem.wait()
            sendJSONLine([
                "ok": true,
                "cliCount": count,
                "shimsUpdated": updated,
                "message": "Synced \(count) external CLI tools (\(updated) shims updated)."
            ], to: fd)
            close(fd)

        case "status":
            let activeAppNames = apps.filter {
                FileManager.default.fileExists(atPath: $0.activeAppPath) && !isStubBundle(at: $0.activeAppPath)
            }.map(\.name)
            stateLock.lock()
            let activeCLIs = Array(persistedState.stagedCLIs.keys).sorted()
            let activeFiles = Array(persistedState.stagedFiles.values).map(\.displayName).sorted()
            stateLock.unlock()
            let cliSummary = cliApps.map { cli -> [String: Any] in
                [
                    "id": cli.id,
                    "name": cli.name,
                    "commands": cli.commands,
                    "mode": cli.stagingMode,
                    "drive": cli.driveName,
                    "status": (cliStatuses[cli.id] ?? .offloaded).label
                ]
            }
            sendJSONLine([
                "ok": true,
                "version": "2.2.0",
                "t3CodeOpen": isT3CodeOpenNow,
                "t3CodeHoldActive": isT3CodeHoldActive,
                "activeApps": activeAppNames,
                "activeCLIs": activeCLIs,
                "stagedFiles": activeFiles,
                "cliTools": cliSummary
            ], to: fd)
            close(fd)

        case "stage-path":
            defer { close(fd) }
            let shouldOpen = req.openAfterStage ?? true
            if let p = req.path {
                stageAndOpenAnyPath(p, openAfterStage: shouldOpen)
            }
            for u in (req.urls ?? []) {
                stageAndOpenAnyPath(u, openAfterStage: shouldOpen)
            }

        case "offload":
            defer { close(fd) }
            if let appName = req.app {
                offloadApp(appFileName: appName, force: true)
            }
            if let cliId = req.cliId {
                offloadCLI(cliId: cliId, force: true)
            }

        case "offload-all":
            defer { close(fd) }
            offloadAllIdle()

        case "open-ui":
            defer { close(fd) }
            DispatchQueue.main.async {
                AppWindowController.shared.showMainWindow()
            }

        default:
            close(fd)
        }
    }
}
