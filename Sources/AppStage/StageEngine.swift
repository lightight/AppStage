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
    @Published var installedMacApps: [InstalledAppInfo] = []
    @Published var statuses: [String: AppLiveStatus] = [:]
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
    @Published var placementPolicy: DrivePlacementPolicy = .defaultDrive
    @Published var disabledDrivePaths: Set<String> = []
    @Published var knownDrives: [SavedDriveRecord] = []
    @Published var compressionMode: CompressionMode = .balanced
    @Published var excludeDisposableCaches: Bool = true
    @Published var launchAtLogin: Bool = false

    // Paths
    let supportDir: String
    let stubsDir: String
    let dataStagingDir: String
    let filesStagingDir: String
    let configPath: String
    let statePath: String
    let socketPath: String
    let logPath: String
    let launchAgentPath: String

    // Internal synchronization
    private var persistedState = AppStagePersistedState()
    private var configuredFolders: [ManagedFolder] = []
    private var inFlight = Set<String>()
    private var pendingLaunchURLs: [String: [String]] = [:]
    private var activeProcesses: [String: Process] = [:]
    private var cancelledKeys = Set<String>()
    private var graceTimers: [String: DispatchSourceTimer] = [:]
    private let workQueue = DispatchQueue(label: "com.appstage.app.work", qos: .userInitiated, attributes: .concurrent)
    private let scanQueue = DispatchQueue(label: "com.appstage.app.scan", qos: .utility)
    private let sizeScanQueue = DispatchQueue(label: "com.appstage.app.sizescan", qos: .background, attributes: .concurrent)
    private var sizeScanGeneration: Int = 0
    private let stateLock = NSLock()
    private var reconcileTimer: Timer?
    private var serverSocketFD: Int32 = -1

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        supportDir = "\(home)/Library/Application Support/AppStage"
        stubsDir = "\(supportDir)/Stubs"
        dataStagingDir = "\(supportDir)/Data"
        filesStagingDir = "\(supportDir)/Files"
        configPath = "\(supportDir)/config.json"
        statePath = "\(supportDir)/state.json"
        socketPath = "\(supportDir)/appstage.sock"
        logPath = "\(home)/Library/Logs/AppStage.log"
        launchAgentPath = "\(home)/Library/LaunchAgents/com.appstage.app.plist"

        try? FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: stubsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: dataStagingDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: filesStagingDir, withIntermediateDirectories: true)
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
        log("AppStage 2.0 starting...")
        loadConfig()
        loadState()
        launchAtLogin = FileManager.default.fileExists(atPath: launchAgentPath)
        refreshAllAsync()
        syncInitialStatuses()
        upgradeLegacyStubsAsync()
        startUnixSocketServer()
        registerWorkspaceObservers()

        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            self?.reconcileAll()
            self?.reconcileStagedFiles()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.reconcileAll()
            self?.reconcileStagedFiles()
        }
    }

    func stop() {
        reconcileTimer?.invalidate()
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
        self.configuredFolders = cfg.managedFolders
        self.defaultGraceSeconds = cfg.defaultGraceSeconds
        self.placementPolicy = cfg.placementPolicy
        self.disabledDrivePaths = Set(cfg.disabledDrivePaths)
        self.knownDrives = cfg.knownDrives
        self.compressionMode = cfg.compressionMode
        self.excludeDisposableCaches = cfg.excludeDisposableCaches
        if let dp = cfg.defaultDrivePath, !dp.isEmpty {
            self.selectedDrivePath = dp
        }
        log("Loaded \(cfg.apps.count) managed apps, \(cfg.managedFolders.count) saved folders")
    }

    func saveConfig() {
        let cfg = AppStageConfig(
            version: 3,
            defaultGraceSeconds: defaultGraceSeconds,
            defaultDrivePath: selectedDrivePath.isEmpty ? nil : selectedDrivePath,
            placementPolicy: placementPolicy,
            disabledDrivePaths: Array(disabledDrivePaths).sorted(),
            knownDrives: knownDrives,
            compressionMode: compressionMode,
            excludeDisposableCaches: excludeDisposableCaches,
            apps: apps,
            managedFolders: configuredFolders
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(cfg) {
            try? data.write(to: URL(fileURLWithPath: configPath))
        }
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
            let found = DriveManager.scanMovableMacApps(managedFileNames: managedNames)
            DispatchQueue.main.async {
                self.installedMacApps = found
                self.isScanningApps = false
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
            proc.terminate()
            log("Cancelled transfer for \(key)")
        }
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
        let fm = FileManager.default
        return fm.fileExists(atPath: archivePath(for: coldPath)) || fm.fileExists(atPath: coldPath)
    }

    /// Automatically upgrades any older stubs (which used synthetic `com.appstage.stub.*` bundle IDs)
    /// to carry the real `CFBundleIdentifier`, `CFBundleURLTypes`, and `CFBundleDocumentTypes`,
    /// so macOS routes web links, custom URL schemes, Spotlight, and Open With straight to `/Applications/<App>.app`.
    func upgradeLegacyStubsAsync() {
        let currentApps = self.apps
        guard !currentApps.isEmpty else { return }
        scanQueue.async { [weak self] in
            guard let self else { return }
            var upgradedCount = 0
            for app in currentApps {
                let masterStub = "\(self.stubsDir)/\(app.appFileName)"
                let plistPath = "\(masterStub)/Contents/Info.plist"
                guard let info = NSDictionary(contentsOfFile: plistPath) else { continue }
                let curBID = (info["CFBundleIdentifier"] as? String) ?? ""
                let hasURLTypes = info["CFBundleURLTypes"] != nil
                let needsUpgrade = curBID.hasPrefix("com.appstage.stub.") || curBID != app.bundleIdentifier || (app.appFileName == "Helium.app" && !hasURLTypes)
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
                self.log("Upgraded \(upgradedCount) app launcher stubs with real bundle IDs & URL scheme handlers")
            }
        }
    }

    /// Detects whether an app is running — including self-bootstrapped runtimes like Discord Phoenix
    /// whose real binary launches from `~/Library/Application Support/discord/phoenix-*/Discord.app`.
    /// Ignores transient `AppStageStub` launcher processes even though stubs share the real bundle ID.
    func isAppRunning(_ app: ManagedApp) -> Bool {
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
        DispatchQueue.main.async {
            self.statuses = initial
        }
    }

    private func setStatus(_ appFileName: String, _ status: AppLiveStatus) {
        DispatchQueue.main.async {
            self.statuses[appFileName] = status
        }
    }

    // MARK: - 1. Managed App Stage & Launch (Fixed: Full Sequential Streaming .aar!)

    func stageAndLaunch(appFileName: String, urls: [String] = []) {
        guard let app = apps.first(where: { $0.appFileName == appFileName }) else {
            log("Unknown app requested: \(appFileName)")
            return
        }

        cancelGraceTimer(for: app.appFileName)

        if FileManager.default.fileExists(atPath: app.activeAppPath) && !isStubBundle(at: app.activeAppPath) {
            log("\(app.name) already on Mac SSD — launching directly")
            openRealApp(app, urls: urls)
            return
        }

        stateLock.lock()
        if inFlight.contains(app.appFileName) {
            if !urls.isEmpty {
                var queued = pendingLaunchURLs[app.appFileName] ?? []
                for u in urls where !queued.contains(u) { queued.append(u) }
                pendingLaunchURLs[app.appFileName] = queued
            }
            stateLock.unlock()
            return
        }
        inFlight.insert(app.appFileName)
        pendingLaunchURLs.removeValue(forKey: app.appFileName)
        stateLock.unlock()
        clearCancelled(app.appFileName)

        if !coldExists(at: app.coldAppPath) {
            stateLock.lock()
            inFlight.remove(app.appFileName)
            stateLock.unlock()
            let drive = app.driveName
            log("Cannot launch \(app.name): drive \(drive) not connected")
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "Connect \"\(drive)\" to Open \(app.name)"
                alert.informativeText = "\(app.name) is stored on \(drive). Plug in the drive and try again."
                alert.alertStyle = .warning
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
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

        workQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.inFlight.remove(app.appFileName)
                self.stateLock.unlock()
                self.removeTransfer(id: app.appFileName)
                DispatchQueue.main.async { HUDWindowController.shared.hide() }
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
                    DispatchQueue.main.async {
                        HUDWindowController.shared.update(subtitle: subtitle, detail: upd.detailText, progress: upd.fraction)
                    }
                }
            }

            // 1. Stage .app bundle (streaming .aar preferred!)
            let stagingAppPath = "/Applications/.\(app.appFileName).appstage_tmp"
            ArchiveTransfer.forceRemove(stagingAppPath)
            let appAAR = self.archivePath(for: app.coldAppPath)
            let appOK: Bool
            if FileManager.default.fileExists(atPath: appAAR) {
                appOK = ArchiveTransfer.extractArchiveStreaming(
                    aarPath: appAAR,
                    to: stagingAppPath,
                    registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                    unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                    isCancelled: { self.isCancelled(app.appFileName) },
                    onProgress: makeProgressHandler("Loading \(app.name)…"),
                    log: { self.log($0) }
                )
            } else {
                appOK = ArchiveTransfer.copyDirectory(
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

            if !appOK {
                ArchiveTransfer.forceRemove(stagingAppPath)
                self.setStatus(app.appFileName, self.isCancelled(app.appFileName) ? .offloaded : .error(message: "Load failed"))
                return
            }

            // 2. Stage linked data dirs (streaming .aar preferred!)
            var stagedSlugs: [String] = []
            if app.stageDataDirs && !app.dataDirs.isEmpty {
                for dd in app.dataDirs {
                    if self.isCancelled(app.appFileName) {
                        ArchiveTransfer.forceRemove(stagingAppPath)
                        self.setStatus(app.appFileName, .offloaded)
                        return
                    }
                    let dataAAR = self.archivePath(for: dd.coldPath)
                    let hasAAR = FileManager.default.fileExists(atPath: dataAAR)
                    let hasDir = FileManager.default.fileExists(atPath: dd.coldPath)
                    guard hasAAR || hasDir else { continue }

                    let localDataPath = "\(self.dataStagingDir)/\(dd.slug)"
                    let currentDest = try? FileManager.default.destinationOfSymbolicLink(atPath: dd.symlinkPath)
                    if currentDest != localDataPath {
                        let sub = "Loading \(dd.label)…"
                        let ok: Bool
                        if hasAAR {
                            ok = ArchiveTransfer.extractArchiveStreaming(
                                aarPath: dataAAR,
                                to: localDataPath,
                                registerProcess: { self.registerProcess($0, forKey: app.appFileName) },
                                unregisterProcess: { self.unregisterProcess(forKey: app.appFileName) },
                                isCancelled: { self.isCancelled(app.appFileName) },
                                onProgress: makeProgressHandler(sub),
                                log: { self.log($0) }
                            )
                        } else {
                            ok = ArchiveTransfer.copyDirectory(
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

                        if !ok {
                            ArchiveTransfer.forceRemove(localDataPath)
                            if self.isCancelled(app.appFileName) {
                                ArchiveTransfer.forceRemove(stagingAppPath)
                                self.setStatus(app.appFileName, .offloaded)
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
                return
            }

            self.stateLock.lock()
            let extraQueuedURLs = self.pendingLaunchURLs.removeValue(forKey: app.appFileName) ?? []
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

            let elapsed = String(format: "%.1f", Date().timeIntervalSince(t0))
            self.log("Loaded \(app.name) to Mac SSD in \(elapsed)s (data dirs: \(stagedSlugs.count), urls: \(allURLs.count))")
            self.setStatus(app.appFileName, app.pinnedToNVMe ? .pinnedOnNVMe : .activeOnNVMe)
            self.openRealApp(app, urls: allURLs)
        }
    }

    private func openRealApp(_ app: ManagedApp, urls: [String]) {
        DispatchQueue.main.async {
            let appURL = URL(fileURLWithPath: app.activeAppPath)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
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
        let hasStagedData = app.dataDirs.contains { dd in
            let localPath = "\(dataStagingDir)/\(dd.slug)"
            let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: dd.symlinkPath)
            return dest == localPath || FileManager.default.fileExists(atPath: localPath)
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
                    needPack = plistM > aarM
                } else {
                    needPack = true
                }

                if needPack {
                    self.setStatus(app.appFileName, .offloading(detail: "Packing app…"))
                    let ok = ArchiveTransfer.packArchive(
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

            // 2. Pack staged data dirs as fast single-file .aar archives, flip symlinks back, free Mac SSD
            for dd in app.dataDirs {
                let localDataPath = "\(self.dataStagingDir)/\(dd.slug)"
                let currentDest = try? fm.destinationOfSymbolicLink(atPath: dd.symlinkPath)
                if currentDest == localDataPath || fm.fileExists(atPath: localDataPath) {
                    self.setStatus(app.appFileName, .offloading(detail: "Saving \(dd.label)…"))
                    let dataAAR = self.archivePath(for: dd.coldPath)
                    if fm.fileExists(atPath: localDataPath) {
                        let ok = ArchiveTransfer.packArchive(
                            srcDir: localDataPath,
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
                    if ArchiveTransfer.atomicSymlink(target: dd.coldPath, at: dd.symlinkPath) {
                        ArchiveTransfer.forceRemove(localDataPath)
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
        for running in NSWorkspace.shared.runningApplications {
            if running.bundleIdentifier == info.bundleIdentifier || running.bundleURL?.path == info.path {
                reportError("Please quit \(info.name) before moving it to your external drive.")
                return
            }
        }

        stateLock.lock()
        if inFlight.contains(key) {
            stateLock.unlock()
            return
        }
        inFlight.insert(key)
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
                if !self.isCancelled(key) {
                    self.reportError("Could not pack \(info.name) to \(driveName).")
                }
                return
            }

            // 2. Optionally pack detected AppSupport data dirs
            var mappedDataDirs: [DataDirMapping] = []
            var totalBytes = info.sizeBytes
            if includeDataDirs {
                let coldSupportRoot = "\(drivePath)/AppSupport"
                try? fm.createDirectory(atPath: coldSupportRoot, withIntermediateDirectories: true)
                for srcData in info.detectedDataPaths {
                    if self.isCancelled(key) {
                        unlink(appAAR)
                        return
                    }
                    let baseName = (srcData as NSString).lastPathComponent
                    let slug = "\(info.name.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression))-\(baseName.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression))"
                    let coldDataPath = "\(coldSupportRoot)/\(baseName)"
                    let dataAAR = self.archivePath(for: coldDataPath)
                    let dataSize = ArchiveTransfer.allocatedBytes(at: srcData)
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
                                subtitle: "Packing app data…",
                                detail: upd.detailText,
                                progress: upd.fraction,
                                speedBytesPerSec: upd.speedBytesPerSec,
                                iconPath: info.path,
                                isCancellable: true
                            ))
                        },
                        log: { self.log($0) }
                    )
                    if dataOK {
                        try? fm.createDirectory(atPath: coldDataPath, withIntermediateDirectories: true)
                        let backupData = "\(srcData).appstage_old"
                        ArchiveTransfer.forceRemove(backupData)
                        do {
                            try fm.moveItem(atPath: srcData, toPath: backupData)
                            if ArchiveTransfer.atomicSymlink(target: coldDataPath, at: srcData) {
                                ArchiveTransfer.forceRemove(backupData)
                                totalBytes += dataSize
                                mappedDataDirs.append(DataDirMapping(
                                    slug: slug,
                                    label: "\(info.name) data",
                                    symlinkPath: srcData,
                                    coldPath: coldDataPath
                                ))
                            } else {
                                try? fm.moveItem(atPath: backupData, toPath: srcData)
                            }
                        } catch {
                            self.log("Skipped data dir \(srcData): \(error)")
                        }
                    }
                }
            }

            // 3. Build native Swift stub bundle & swap into /Applications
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
                self.reportError("Could not replace \(info.appFileName) in /Applications: \(error.localizedDescription)")
                return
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
            self.log("Moved \(info.name) (\(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))) to \(driveName)")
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

            // 2. Restore any symlinked data dirs back to real local folders
            for dd in app.dataDirs {
                let localStage = "\(self.dataStagingDir)/\(dd.slug)"
                let tmpData = "\(dd.symlinkPath).appstage_restore_tmp"
                ArchiveTransfer.forceRemove(tmpData)

                if fm.fileExists(atPath: localStage) {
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
                    unlink(dd.symlinkPath)
                    try? fm.moveItem(atPath: tmpData, toPath: dd.symlinkPath)
                    unlink(self.archivePath(for: dd.coldPath))
                    ArchiveTransfer.forceRemove(dd.coldPath)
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

            // 2. Transfer any linked data dirs
            var newDataDirs: [DataDirMapping] = []
            var oldDataCleanups: [String] = []
            let newSupportRoot = "\(targetDrivePath)/AppSupport"
            if !app.dataDirs.isEmpty {
                try? fm.createDirectory(atPath: newSupportRoot, withIntermediateDirectories: true)
            }

            for dd in app.dataDirs {
                if self.isCancelled(app.appFileName) {
                    unlink(newAppAAR)
                    self.setStatus(app.appFileName, .offloaded)
                    return
                }
                let baseName = (dd.coldPath as NSString).lastPathComponent
                let newColdData = "\(newSupportRoot)/\(baseName)"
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
                _ = ArchiveTransfer.atomicSymlink(target: newColdData, at: dd.symlinkPath)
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
            }
        }

        nc.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.log("External drive connected — refreshing drives & reconciling")
            self?.refreshAllAsync()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self?.refreshDiskSpace()
                self?.reconcileAll()
                self?.reconcileStagedFiles()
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

    // MARK: - Unix Domain Socket Server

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
        guard bindRC == 0, listen(fd, 16) == 0 else {
            close(fd)
            return
        }

        serverSocketFD = fd
        log("Listening on \(socketPath)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let self, self.serverSocketFD >= 0 {
                let clientFD = accept(self.serverSocketFD, nil, nil)
                if clientFD < 0 { continue }
                self.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.contains(0x0A) { break }
        }
        guard let req = try? JSONDecoder().decode(StubRequest.self, from: buffer) else { return }
        switch req.action {
        case "launch":
            if let appName = req.app {
                stageAndLaunch(appFileName: appName, urls: req.urls ?? [])
            }
        case "stage-path":
            let shouldOpen = req.openAfterStage ?? true
            if let p = req.path {
                stageAndOpenAnyPath(p, openAfterStage: shouldOpen)
            }
            for u in (req.urls ?? []) {
                stageAndOpenAnyPath(u, openAfterStage: shouldOpen)
            }
        case "offload":
            if let appName = req.app {
                offloadApp(appFileName: appName, force: true)
            }
        case "offload-all":
            offloadAllIdle()
        case "open-ui":
            DispatchQueue.main.async {
                AppWindowController.shared.showMainWindow()
            }
        default:
            break
        }
    }
}
