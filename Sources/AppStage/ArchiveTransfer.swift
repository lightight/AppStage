import AppKit
import Darwin
import Foundation

/// High-speed sequential Apple Archive (.aar) & directory transfer primitives + native Swift stub builder.
enum ArchiveTransfer {

    // Disposable browser/Electron/GPU caches safely excluded when archiving AppSupport directories
    static let cacheExcludeNames: [String] = [
        "Cache",
        "Code Cache",
        "GPUCache",
        "GraphiteDawnCache",
        "DawnWebGPUCache",
        "DawnGraphiteCache",
        "ShaderCache",
        "GrShaderCache",
        "Crashpad",
        "blob_storage",
        "CacheStorage",
        "Shared Dictionary",
        "notification-icons",
        "crashes",
        "CachedData",
        "CachedExtensionVSIXs",
        "CachedProfilesData"
    ]

    // Subpaths known to hold thousands of disposable CDN/log files (e.g. Discord Phoenix media cache)
    static let cacheExcludePaths: [String] = [
        "phoenix/media",
        "phoenix/logs",
        "logs"
    ]

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        func stop() { lock.lock(); stopped = true; lock.unlock() }
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    struct ProgressUpdate {
        let bytesCompleted: Int64
        let totalBytes: Int64
        let speedBytesPerSec: Double
        let fraction: Double?
        let detailText: String
    }

    // MARK: - Fast File / Directory Size Helpers

    static func fileSizeBytes(at path: String) -> Int64 {
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        return Int64(st.st_size)
    }

    static func allocatedBytes(at path: String) -> Int64 {
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        if (st.st_mode & S_IFMT) != S_IFDIR {
            return Int64(st.st_size)
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        proc.arguments = ["-sk", path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let str = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if let kb = Int64(str.split(whereSeparator: { $0.isWhitespace }).first ?? "") {
                return kb * 1024
            }
        } catch {}
        return 0
    }

    static func forceRemove(_ path: String) {
        let fm = FileManager.default
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            unlink(path)
            return
        }
        // Fast path: try direct removal first (avoids 2 expensive recursive chmod walks on USB drives!)
        do {
            try fm.removeItem(atPath: path)
            return
        } catch {
            // Only strip ACLs & read-only bits if direct removal was blocked
        }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            let chmod = Process()
            chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
            chmod.arguments = ["-RN", path]
            chmod.standardOutput = FileHandle.nullDevice
            chmod.standardError = FileHandle.nullDevice
            try? chmod.run()
            chmod.waitUntilExit()

            let chmodW = Process()
            chmodW.executableURL = URL(fileURLWithPath: "/bin/chmod")
            chmodW.arguments = ["-R", "u+w", path]
            chmodW.standardOutput = FileHandle.nullDevice
            chmodW.standardError = FileHandle.nullDevice
            try? chmodW.run()
            chmodW.waitUntilExit()
        }
        try? fm.removeItem(atPath: path)
    }

    static func stripACL(at path: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
        proc.arguments = ["-N", path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    static func atomicSymlink(target: String, at linkPath: String) -> Bool {
        let parent = (linkPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let tmpLink = "\(linkPath).appstage_lnk_\(UUID().uuidString.prefix(8))"
        unlink(tmpLink)
        guard symlink(target, tmpLink) == 0 else { return false }
        if Darwin.rename(tmpLink, linkPath) != 0 {
            unlink(tmpLink)
            return false
        }
        return true
    }

    // MARK: - Streaming Sequential Extract (.aar -> NVMe) with F_RDAHEAD + Exact Progress

    /// Streams a single-file `.aar` archive sequentially off the external drive using 4 MB chunks + `F_RDAHEAD`
    /// directly into `aa extract -d <dstDir> -t 8`, delivering exact byte-for-byte progress & smooth real-time MB/s.
    static func extractArchiveStreaming(
        aarPath: String,
        to dstDir: String,
        registerProcess: (Process) -> Void,
        unregisterProcess: () -> Void,
        isCancelled: () -> Bool,
        onProgress: @escaping (ProgressUpdate) -> Void,
        log: (String) -> Void
    ) -> Bool {
        let totalArchiveBytes = fileSizeBytes(at: aarPath)
        guard totalArchiveBytes > 0 else {
            log("Archive missing or empty: \(aarPath)")
            return false
        }

        forceRemove(dstDir)
        do {
            try FileManager.default.createDirectory(atPath: dstDir, withIntermediateDirectories: true)
        } catch {
            log("Failed creating extract destination \(dstDir): \(error)")
            return false
        }

        let inFD = Darwin.open(aarPath, O_RDONLY)
        guard inFD >= 0 else {
            log("Failed opening archive \(aarPath): errno \(errno)")
            return false
        }
        defer { Darwin.close(inFD) }

        // Enable aggressive kernel sequential read-ahead on external USB/SD drives
        _ = fcntl(inFD, F_RDAHEAD, 1)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/aa")
        proc.arguments = ["extract", "-d", dstDir, "-t", "8"]

        let inPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe

        registerProcess(proc)
        defer { unregisterProcess() }

        do {
            try proc.run()
        } catch {
            log("Failed launching aa extract: \(error)")
            return false
        }

        let pipeFD = inPipe.fileHandleForWriting.fileDescriptor
        // Ignore SIGPIPE when writing to pipe in case aa exits early on cancellation
        var noSigPipe: Int32 = 1
        setsockopt(pipeFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let chunkSize = 4 * 1024 * 1024 // 4 MB sequential reads
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 4096)
        defer { buffer.deallocate() }

        var bytesReadTotal: Int64 = 0
        var windowSamples: [(time: Double, bytes: Int64)] = [(CFAbsoluteTimeGetCurrent(), 0)]
        var lastEmitTime = CFAbsoluteTimeGetCurrent()
        var writeFailed = false

        while !isCancelled() {
            let n = Darwin.read(inFD, buffer, chunkSize)
            if n < 0 {
                if errno == EINTR { continue }
                writeFailed = true
                log("Read error on \(aarPath): errno \(errno)")
                break
            }
            if n == 0 {
                break // EOF
            }

            var written = 0
            while written < n {
                if isCancelled() {
                    writeFailed = true
                    break
                }
                let w = Darwin.write(pipeFD, buffer.advanced(by: written), n - written)
                if w < 0 {
                    if errno == EINTR { continue }
                    writeFailed = true
                    break
                }
                written += w
            }
            if writeFailed { break }

            bytesReadTotal += Int64(n)
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastEmitTime >= 0.18 || bytesReadTotal >= totalArchiveBytes {
                lastEmitTime = now
                windowSamples.append((now, bytesReadTotal))
                // Keep 1.8s sliding window for smooth, accurate live speed
                while windowSamples.count > 2, now - windowSamples[0].time > 1.8 {
                    windowSamples.removeFirst()
                }
                let dt = max(0.08, now - windowSamples[0].time)
                let db = max(0, bytesReadTotal - windowSamples[0].bytes)
                let speed = Double(db) / dt
                let frac = min(0.99, Double(bytesReadTotal) / Double(totalArchiveBytes))
                let doneStr = ByteCountFormatter.string(fromByteCount: bytesReadTotal, countStyle: .file)
                let totStr = ByteCountFormatter.string(fromByteCount: totalArchiveBytes, countStyle: .file)
                let speedStr = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file)
                let pct = Int(frac * 100)
                onProgress(ProgressUpdate(
                    bytesCompleted: bytesReadTotal,
                    totalBytes: totalArchiveBytes,
                    speedBytesPerSec: speed,
                    fraction: frac,
                    detailText: "\(doneStr) / \(totStr) (\(pct)%) · \(speedStr)/s"
                ))
            }
        }

        try? inPipe.fileHandleForWriting.close()
        if isCancelled() && proc.isRunning {
            proc.terminate()
        }
        proc.waitUntilExit()

        if isCancelled() {
            return false
        }

        if writeFailed || proc.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            log("aa extract failed (rc=\(proc.terminationStatus)): \(errStr.prefix(300))")
            return false
        }
        return true
    }

    // MARK: - Fast Single-File Archive Packing (NVMe -> External Drive .aar)

    static func packArchive(
        srcDir: String,
        to aarPath: String,
        compression: CompressionMode,
        excludeCaches: Bool,
        expectedSourceBytes: Int64? = nil,
        registerProcess: (Process) -> Void,
        unregisterProcess: () -> Void,
        isCancelled: () -> Bool,
        onProgress: ((ProgressUpdate) -> Void)?,
        log: (String) -> Void
    ) -> Bool {
        let parent = (aarPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)

        let tmpPath = "\(aarPath).tmp_\(UUID().uuidString.prefix(6))"
        unlink(tmpPath)

        var args = [
            "archive",
            "-d", srcDir,
            "-o", tmpPath,
            "-a", compression.rawValue,
            "-b", "4m",
            "-t", "8",
            "-exclude-type", "spbc"  // Never choke on leftover Unix sockets / FIFOs / device nodes
        ]
        if excludeCaches {
            for name in cacheExcludeNames {
                args.append("-exclude-name")
                args.append(name)
            }
            for subpath in cacheExcludePaths {
                args.append("-exclude-path")
                args.append(subpath)
            }
        }

        let srcBytes = expectedSourceBytes ?? allocatedBytes(at: srcDir)
        let ratio: Double = {
            switch (compression, excludeCaches) {
            case (.balanced, true): return 0.38
            case (.balanced, false): return 0.48
            case (.ultraFast, true): return 0.50
            case (.ultraFast, false): return 0.62
            }
        }()
        let expectedCompressed = max(Int64(1), Int64(Double(srcBytes) * ratio))

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/aa")
        proc.arguments = args
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe

        registerProcess(proc)
        defer { unregisterProcess() }

        do {
            try proc.run()
        } catch {
            log("Failed launching aa archive: \(error)")
            return false
        }

        let stopFlag = StopFlag()
        if let onProgress {
            DispatchQueue.global(qos: .utility).async {
                var samples: [(Double, Int64)] = [(CFAbsoluteTimeGetCurrent(), 0)]
                while !stopFlag.isStopped && proc.isRunning {
                    usleep(250_000)
                    if stopFlag.isStopped { break }
                    let written = fileSizeBytes(at: tmpPath)
                    let now = CFAbsoluteTimeGetCurrent()
                    samples.append((now, written))
                    while samples.count > 2, now - samples[0].0 > 2.0 {
                        samples.removeFirst()
                    }
                    let dt = max(0.15, now - samples[0].0)
                    let db = max(0, written - samples[0].1)
                    let speed = Double(db) / dt
                    let frac = min(0.98, Double(written) / Double(expectedCompressed))
                    let doneStr = ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
                    let speedStr = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file)
                    onProgress(ProgressUpdate(
                        bytesCompleted: written,
                        totalBytes: expectedCompressed,
                        speedBytesPerSec: speed,
                        fraction: frac,
                        detailText: "\(doneStr) packed · \(speedStr)/s"
                    ))
                }
            }
        }

        proc.waitUntilExit()
        stopFlag.stop()

        guard proc.terminationStatus == 0 && !isCancelled(), FileManager.default.fileExists(atPath: tmpPath) else {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            if !isCancelled() {
                log("aa archive failed (rc=\(proc.terminationStatus)) for \(srcDir): \(errStr.prefix(300))")
            }
            unlink(tmpPath)
            return false
        }

        if Darwin.rename(tmpPath, aarPath) != 0 {
            log("Failed renaming archive \(tmpPath) -> \(aarPath): errno \(errno)")
            unlink(tmpPath)
            return false
        }
        if let onProgress {
            let finalSize = fileSizeBytes(at: aarPath)
            let finalStr = ByteCountFormatter.string(fromByteCount: finalSize, countStyle: .file)
            onProgress(ProgressUpdate(
                bytesCompleted: finalSize,
                totalBytes: finalSize,
                speedBytesPerSec: 0,
                fraction: 1.0,
                detailText: "\(finalStr) saved · Finalizing…"
            ))
        }
        return true
    }

    // MARK: - Fast Directory Copy (rsync without xattr overhead + smooth windowed speed)

    static func copyDirectory(
        from srcDir: String,
        to dstDir: String,
        deleteExtra: Bool,
        excludeCaches: Bool,
        expectedTotalBytes: Int64,
        registerProcess: (Process) -> Void,
        unregisterProcess: () -> Void,
        isCancelled: () -> Bool,
        onProgress: ((ProgressUpdate) -> Void)?,
        log: (String) -> Void
    ) -> Bool {
        do {
            try FileManager.default.createDirectory(atPath: dstDir, withIntermediateDirectories: true)
        } catch {
            log("Failed creating destination \(dstDir): \(error)")
            return false
        }

        var args = ["-a", "--no-specials", "--no-devices"]
        if deleteExtra { args.append("--delete") }
        if excludeCaches {
            for name in cacheExcludeNames {
                args.append("--exclude")
                args.append(name)
            }
            for subpath in cacheExcludePaths {
                args.append("--exclude")
                args.append(subpath)
            }
        }
        let cleanSrc = srcDir.hasSuffix("/") ? srcDir : "\(srcDir)/"
        let cleanDst = dstDir.hasSuffix("/") ? dstDir : "\(dstDir)/"
        args.append(cleanSrc)
        args.append(cleanDst)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
        proc.arguments = args
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe

        registerProcess(proc)
        defer { unregisterProcess() }

        do {
            try proc.run()
        } catch {
            log("Failed launching rsync: \(error)")
            return false
        }

        let stopFlag = StopFlag()
        if let onProgress {
            DispatchQueue.global(qos: .utility).async {
                var samples: [(Double, Int64)] = [(CFAbsoluteTimeGetCurrent(), 0)]
                while !stopFlag.isStopped && proc.isRunning {
                    usleep(500_000)
                    if stopFlag.isStopped { break }
                    let done = allocatedBytes(at: dstDir)
                    let now = CFAbsoluteTimeGetCurrent()
                    samples.append((now, done))
                    while samples.count > 2, now - samples[0].0 > 2.5 {
                        samples.removeFirst()
                    }
                    let dt = max(0.2, now - samples[0].0)
                    let db = max(0, done - samples[0].1)
                    let speed = Double(db) / dt
                    let frac: Double? = expectedTotalBytes > 0
                        ? min(0.99, Double(done) / Double(expectedTotalBytes))
                        : nil
                    let doneStr = ByteCountFormatter.string(fromByteCount: done, countStyle: .file)
                    let speedStr = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file)
                    let detail: String
                    if expectedTotalBytes > 0 {
                        let totStr = ByteCountFormatter.string(fromByteCount: expectedTotalBytes, countStyle: .file)
                        let pct = Int((frac ?? 0) * 100)
                        detail = "\(doneStr) / \(totStr) (\(pct)%) · \(speedStr)/s"
                    } else {
                        detail = "\(doneStr) copied · \(speedStr)/s"
                    }
                    onProgress(ProgressUpdate(
                        bytesCompleted: done,
                        totalBytes: expectedTotalBytes,
                        speedBytesPerSec: speed,
                        fraction: frac,
                        detailText: detail
                    ))
                }
            }
        }

        proc.waitUntilExit()
        stopFlag.stop()

        if proc.terminationStatus != 0 && proc.terminationStatus != 24 && !isCancelled() {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            log("rsync exit \(proc.terminationStatus) (\(srcDir) -> \(dstDir)): \(errStr.prefix(300))")
            return false
        }
        return !isCancelled()
    }

    // MARK: - Single File Sequential Copy (F_RDAHEAD + 4 MB Chunks + Smooth Progress)

    static func copySingleFile(
        from srcPath: String,
        to dstPath: String,
        registerProcess: (Process) -> Void,
        unregisterProcess: () -> Void,
        isCancelled: () -> Bool,
        onProgress: ((ProgressUpdate) -> Void)?,
        log: (String) -> Void
    ) -> Bool {
        var srcSt = stat()
        guard stat(srcPath, &srcSt) == 0 else {
            log("copySingleFile: source missing \(srcPath)")
            return false
        }
        let totalBytes = Int64(srcSt.st_size)
        let perms = srcSt.st_mode & 0o777

        let parent = (dstPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)

        let tmpPath = "\(dstPath).appstage_cp_\(UUID().uuidString.prefix(6))"
        unlink(tmpPath)

        let inFD = Darwin.open(srcPath, O_RDONLY)
        guard inFD >= 0 else {
            log("copySingleFile: cannot open \(srcPath): errno \(errno)")
            return false
        }
        defer { Darwin.close(inFD) }
        _ = fcntl(inFD, F_RDAHEAD, 1)

        let outFD = Darwin.open(tmpPath, O_CREAT | O_WRONLY | O_TRUNC, perms)
        guard outFD >= 0 else {
            log("copySingleFile: cannot create \(tmpPath): errno \(errno)")
            return false
        }

        let chunkSize = 4 * 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 4096)
        defer { buffer.deallocate() }

        var copied: Int64 = 0
        var samples: [(Double, Int64)] = [(CFAbsoluteTimeGetCurrent(), 0)]
        var lastEmit = CFAbsoluteTimeGetCurrent()
        var failed = false

        while !isCancelled() {
            let n = Darwin.read(inFD, buffer, chunkSize)
            if n < 0 {
                if errno == EINTR { continue }
                failed = true
                log("copySingleFile read error on \(srcPath): errno \(errno)")
                break
            }
            if n == 0 { break }

            var written = 0
            while written < n {
                if isCancelled() { failed = true; break }
                let w = Darwin.write(outFD, buffer.advanced(by: written), n - written)
                if w < 0 {
                    if errno == EINTR { continue }
                    failed = true
                    log("copySingleFile write error on \(tmpPath): errno \(errno)")
                    break
                }
                written += w
            }
            if failed { break }

            copied += Int64(n)
            if let onProgress, totalBytes > 0 {
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastEmit >= 0.16 || copied >= totalBytes {
                    lastEmit = now
                    samples.append((now, copied))
                    while samples.count > 2, now - samples[0].0 > 1.8 {
                        samples.removeFirst()
                    }
                    let dt = max(0.08, now - samples[0].0)
                    let db = max(0, copied - samples[0].1)
                    let speed = Double(db) / dt
                    let frac = min(0.99, Double(copied) / Double(totalBytes))
                    let doneStr = ByteCountFormatter.string(fromByteCount: copied, countStyle: .file)
                    let totStr = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
                    let speedStr = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file)
                    onProgress(ProgressUpdate(
                        bytesCompleted: copied,
                        totalBytes: totalBytes,
                        speedBytesPerSec: speed,
                        fraction: frac,
                        detailText: "\(doneStr) / \(totStr) (\(Int(frac * 100))%) · \(speedStr)/s"
                    ))
                }
            }
        }

        _ = fchmod(outFD, perms)
        Darwin.close(outFD)

        guard !failed && !isCancelled() else {
            unlink(tmpPath)
            return false
        }

        // Preserve mtime so cache freshness checks work cleanly
        var times = [
            timespec(tv_sec: srcSt.st_atimespec.tv_sec, tv_nsec: srcSt.st_atimespec.tv_nsec),
            timespec(tv_sec: srcSt.st_mtimespec.tv_sec, tv_nsec: srcSt.st_mtimespec.tv_nsec)
        ]
        _ = utimensat(AT_FDCWD, tmpPath, &times, 0)

        if Darwin.rename(tmpPath, dstPath) != 0 {
            unlink(tmpPath)
            log("copySingleFile rename failed \(tmpPath) -> \(dstPath): errno \(errno)")
            return false
        }
        return true
    }

    // MARK: - Native Swift Stub Bundle Generator (Zero Python Dependency)

    static let currentStubVersion = 3

    private static func appStageExecBinaryPath() -> String? {
        let fm = FileManager.default
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("AppStageExec").path ?? "",
            "/Applications/AppStage.app/Contents/Resources/AppStageExec"
        ].filter { !$0.isEmpty }
        return candidates.first(where: { fm.isExecutableFile(atPath: $0) })
    }

    /// Discovers external CLI symlinks in standard PATH bin dirs pointing inside `/Applications/<appFileName>/...`.
    private static func externalSymlinkRelativePaths(forAppFileName appFileName: String) -> [String] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let prefix = "/Applications/\(appFileName)/"
        let binDirs = ["\(home)/.local/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        var found: [String] = []
        for dir in binDirs {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in entries {
                let full = "\(dir)/\(name)"
                guard let dest = try? fm.destinationOfSymbolicLink(atPath: full) else { continue }
                let resolved = dest.hasPrefix("/")
                    ? (dest as NSString).standardizingPath
                    : (((dir as NSString).appendingPathComponent(dest)) as NSString).standardizingPath
                if resolved.hasPrefix(prefix) {
                    let rel = String(resolved.dropFirst(prefix.count))
                    if !rel.isEmpty && !found.contains(rel) {
                        found.append(rel)
                    }
                }
            }
        }
        return found
    }

    /// Collects bundle-relative paths of main executable + CLI helper binaries inside a real `.app` bundle
    /// so invoking `/Applications/<App>.app/Contents/MacOS/<Exec>` or `Contents/Resources/app/bin/cursor`
    /// triggers AppStage NVMe staging transparently instead of failing with ENOENT.
    private static func discoverMirrorableBundleBinaries(inRealApp realAppPath: String, appFileName: String, realInfo: [String: Any]) -> [String] {
        let fm = FileManager.default
        var relPaths = Set<String>()

        if let mainExec = realInfo["CFBundleExecutable"] as? String, !mainExec.isEmpty, mainExec != "AppStageStub" {
            relPaths.insert("Contents/MacOS/\(mainExec)")
        }

        let helperSubdirs = [
            "Contents/MacOS",
            "Contents/Resources/app/bin",
            "Contents/SharedSupport/bin",
            "Contents/Resources/bin"
        ]
        for sub in helperSubdirs {
            let fullSub = "\(realAppPath)/\(sub)"
            guard let items = try? fm.contentsOfDirectory(atPath: fullSub) else { continue }
            for item in items {
                if item.hasPrefix(".") || item == "AppStageStub" { continue }
                if item.hasSuffix(".dylib") || item.hasSuffix(".so") || item.hasSuffix(".framework") { continue }
                let itemPath = "\(fullSub)/\(item)"
                var st = stat()
                guard lstat(itemPath, &st) == 0 else { continue }
                let kind = st.st_mode & S_IFMT
                if kind == S_IFDIR { continue }
                if fm.isExecutableFile(atPath: itemPath) {
                    relPaths.insert("\(sub)/\(item)")
                }
            }
        }

        for extRel in externalSymlinkRelativePaths(forAppFileName: appFileName) {
            if fm.fileExists(atPath: "\(realAppPath)/\(extRel)") {
                relPaths.insert(extRel)
            }
        }

        return Array(relPaths).sorted()
    }

    /// Installs `AppStageExec` shims at every mirrorable binary path inside `stubRoot`.
    private static func installMirroredExecShims(inStub stubRoot: String, relativePaths: [String]) -> [String] {
        guard let execSrc = appStageExecBinaryPath() else { return [] }
        let fm = FileManager.default
        var installed: [String] = []
        for rel in relativePaths {
            if rel.isEmpty || rel == "Contents/MacOS/AppStageStub" || rel.contains("..") { continue }
            let dst = "\(stubRoot)/\(rel)"
            let parent = (dst as NSString).deletingLastPathComponent
            do {
                try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
                forceRemove(dst)
                try fm.copyItem(atPath: execSrc, toPath: dst)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dst)
                installed.append(rel)
            } catch {
                continue
            }
        }
        return installed
    }

    static func buildStubBundle(
        fromRealApp realAppPath: String,
        appFileName: String,
        displayName: String,
        bundleIdentifier: String,
        destinationStubPath: String,
        log: (String) -> Void
    ) -> Bool {
        let fm = FileManager.default
        let stubBinaryCandidates: [String] = [
            Bundle.main.resourceURL?.appendingPathComponent("AppStageStub").path ?? "",
            "/Applications/AppStage.app/Contents/Resources/AppStageStub"
        ].filter { !$0.isEmpty }

        guard let stubBinSrc = stubBinaryCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            log("Missing AppStageStub binary in app bundle resources")
            return false
        }

        forceRemove(destinationStubPath)
        let macosDir = "\(destinationStubPath)/Contents/MacOS"
        let resDir = "\(destinationStubPath)/Contents/Resources"
        do {
            try fm.createDirectory(atPath: macosDir, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: resDir, withIntermediateDirectories: true)
            let stubBinDst = "\(macosDir)/AppStageStub"
            try fm.copyItem(atPath: stubBinSrc, toPath: stubBinDst)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubBinDst)
        } catch {
            log("Failed creating stub skeleton for \(appFileName): \(error)")
            return false
        }

        // Read real Info.plist for icon keys & main executable name
        let realInfoPath = "\(realAppPath)/Contents/Info.plist"
        let realInfo = NSDictionary(contentsOfFile: realInfoPath) as? [String: Any] ?? [:]
        let realResDir = "\(realAppPath)/Contents/Resources"
        var iconKeys: [String: Any] = [:]

        if fm.fileExists(atPath: realResDir) {
            var copiedIcns = false
            if let iconFile = realInfo["CFBundleIconFile"] as? String {
                let candidates = iconFile.hasSuffix(".icns") ? [iconFile] : [iconFile, "\(iconFile).icns"]
                for cand in candidates {
                    let src = "\(realResDir)/\(cand)"
                    if fm.fileExists(atPath: src) {
                        let dst = "\(resDir)/\((src as NSString).lastPathComponent)"
                        try? fm.copyItem(atPath: src, toPath: dst)
                        iconKeys["CFBundleIconFile"] = iconFile
                        copiedIcns = true
                        break
                    }
                }
            }
            if !copiedIcns, let items = try? fm.contentsOfDirectory(atPath: realResDir) {
                if let anyIcns = items.first(where: { $0.hasSuffix(".icns") }) {
                    try? fm.copyItem(atPath: "\(realResDir)/\(anyIcns)", toPath: "\(resDir)/\(anyIcns)")
                    iconKeys["CFBundleIconFile"] = anyIcns
                }
            }
            if let iconName = realInfo["CFBundleIconName"] as? String {
                let assetsCar = "\(realResDir)/Assets.car"
                if fm.fileExists(atPath: assetsCar) && fileSizeBytes(at: assetsCar) < 15 * 1024 * 1024 {
                    try? fm.copyItem(atPath: assetsCar, toPath: "\(resDir)/Assets.car")
                    iconKeys["CFBundleIconName"] = iconName
                }
            }
            if let items = try? fm.contentsOfDirectory(atPath: realResDir) {
                for item in items where item.hasSuffix(".icon") {
                    try? fm.copyItem(atPath: "\(realResDir)/\(item)", toPath: "\(resDir)/\(item)")
                }
            }
        }

        // Mirror main executable & CLI helpers with AppStageExec so direct terminal execution works too!
        let mirrorRelPaths = discoverMirrorableBundleBinaries(inRealApp: realAppPath, appFileName: appFileName, realInfo: realInfo)
        let installedMirrors = installMirroredExecShims(inStub: destinationStubPath, relativePaths: mirrorRelPaths)

        // Use the REAL CFBundleIdentifier + URL schemes + document types + versions so macOS LaunchServices
        // routes links (http/https/discord/spotify/etc.), Spotlight, and "Open With" straight to /Applications/<App>.app
        // instead of launching an unpacked copy on an external drive!
        var plist: [String: Any] = [
            "CFBundleDevelopmentRegion": (realInfo["CFBundleDevelopmentRegion"] as? String) ?? "en",
            "CFBundleExecutable": "AppStageStub",
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": (realInfo["CFBundleName"] as? String) ?? displayName,
            "CFBundleDisplayName": (realInfo["CFBundleDisplayName"] as? String) ?? displayName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": (realInfo["CFBundleShortVersionString"] as? String) ?? "1.0",
            "CFBundleVersion": (realInfo["CFBundleVersion"] as? String) ?? "1",
            "LSMinimumSystemVersion": "14.0",
            "LSUIElement": true,
            "NSHighResolutionCapable": true,
            "AppStageStub": true,
            "AppStageStubVersion": currentStubVersion,
            "AppStageTargetApp": appFileName,
            "AppStageRealBundleIdentifier": bundleIdentifier
        ]
        if let realExec = realInfo["CFBundleExecutable"] as? String, !realExec.isEmpty {
            plist["AppStageRealExecutable"] = realExec
        }
        if !installedMirrors.isEmpty {
            plist["AppStageMirroredBinaries"] = installedMirrors
        }

        // Preserve URL schemes, document types, UTI declarations, and category so macOS default-app routing works
        let preservedKeys = [
            "CFBundleURLTypes",
            "CFBundleDocumentTypes",
            "UTExportedTypeDeclarations",
            "UTImportedTypeDeclarations",
            "LSApplicationCategoryType",
            "NSPrincipalClass"
        ]
        for key in preservedKeys where key != "NSPrincipalClass" {
            if let val = realInfo[key] {
                plist[key] = val
            }
        }
        for (k, v) in iconKeys { plist[k] = v }

        let plistURL = URL(fileURLWithPath: "\(destinationStubPath)/Contents/Info.plist")
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL)
        } catch {
            log("Failed writing stub Info.plist for \(appFileName): \(error)")
            return false
        }

        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--deep", "--sign", "-", destinationStubPath]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        do {
            try sign.run()
            sign.waitUntilExit()
            return sign.terminationStatus == 0
        } catch {
            log("codesign failed for \(appFileName): \(error)")
            return false
        }
    }

    /// Registers an app bundle (stub or real) with macOS LaunchServices so URL schemes & bundle ID lookups resolve cleanly.
    static func registerWithLaunchServices(_ appPath: String, unregister: Bool = false) {
        let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        guard FileManager.default.isExecutableFile(atPath: lsregister) else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: lsregister)
        proc.arguments = unregister ? ["-u", appPath] : ["-f", appPath]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    /// Upgrades an existing stub bundle's Info.plist & mirrored CLI executables using the real app or cold `.aar` archive.
    static func upgradeStubFromArchiveOrApp(
        appFileName: String,
        displayName: String,
        bundleIdentifier: String,
        coldAppPath: String,
        masterStubPath: String,
        activeAppPath: String,
        log: (String) -> Void
    ) -> Bool {
        let fm = FileManager.default
        let aarPath = "\(coldAppPath).aar"
        var realInfo: [String: Any]? = nil
        var mirrorPaths = Set<String>()

        let stubPlistPath = "\(masterStubPath)/Contents/Info.plist"
        guard fm.fileExists(atPath: stubPlistPath),
              var stubPlist = NSDictionary(contentsOfFile: stubPlistPath) as? [String: Any] else {
            return false
        }

        // Fast NVMe-only binary refresh when v2+ metadata & mirror list are already recorded (zero HDD reads!)
        let existingVer = (stubPlist["AppStageStubVersion"] as? Int) ?? 1
        let existingMirrors = (stubPlist["AppStageMirroredBinaries"] as? [String]) ?? []
        if existingVer >= 2, !existingMirrors.isEmpty,
           (stubPlist["CFBundleIdentifier"] as? String) == bundleIdentifier {
            for rel in existingMirrors { mirrorPaths.insert(rel) }
            for extRel in externalSymlinkRelativePaths(forAppFileName: appFileName) {
                mirrorPaths.insert(extRel)
            }
        } else if fm.fileExists(atPath: "\(activeAppPath)/Contents/Info.plist"),
           let activeInfo = NSDictionary(contentsOfFile: "\(activeAppPath)/Contents/Info.plist") as? [String: Any],
           (activeInfo["AppStageStub"] as? Bool) != true {
            realInfo = activeInfo
            for rel in discoverMirrorableBundleBinaries(inRealApp: activeAppPath, appFileName: appFileName, realInfo: activeInfo) {
                mirrorPaths.insert(rel)
            }
        } else if fm.fileExists(atPath: "\(coldAppPath)/Contents/Info.plist"),
                  let coldInfo = NSDictionary(contentsOfFile: "\(coldAppPath)/Contents/Info.plist") as? [String: Any] {
            realInfo = coldInfo
            for rel in discoverMirrorableBundleBinaries(inRealApp: coldAppPath, appFileName: appFileName, realInfo: coldInfo) {
                mirrorPaths.insert(rel)
            }
        } else if fm.fileExists(atPath: aarPath) {
            let tmpDir = "/tmp/appstage_plist_\(UUID().uuidString.prefix(8))"
            try? fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
            defer { forceRemove(tmpDir) }

            // Extract Info.plist from the archive
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/aa")
            proc.arguments = ["extract", "-i", aarPath, "-include-path", "Contents/Info.plist", "-d", tmpDir]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            proc.waitUntilExit()

            let extractedPlist = "\(tmpDir)/Contents/Info.plist"
            if fm.fileExists(atPath: extractedPlist) {
                realInfo = NSDictionary(contentsOfFile: extractedPlist) as? [String: Any]
            }

            if let mainExec = realInfo?["CFBundleExecutable"] as? String, !mainExec.isEmpty, mainExec != "AppStageStub" {
                mirrorPaths.insert("Contents/MacOS/\(mainExec)")
            }

            // Include known embedded CLI helper paths for IDEs / editors + any external symlinks into this .app
            let knownBundleCLIs: [String: [String]] = [
                "Cursor.app": ["Contents/Resources/app/bin/cursor", "Contents/Resources/app/bin/code"],
                "Visual Studio Code.app": ["Contents/Resources/app/bin/code"],
                "T3 Code (Beta).app": ["Contents/MacOS/T3 Code (Beta)"],
                "T3 Code.app": ["Contents/MacOS/T3 Code"],
                "Zed.app": ["Contents/MacOS/cli"],
                "ZCode.app": ["Contents/Resources/app/bin/zcode"],
                "Atomic Chat.app": ["Contents/MacOS/bun", "Contents/MacOS/uv", "Contents/MacOS/cloudflared"]
            ]
            if let extras = knownBundleCLIs[appFileName] {
                for rel in extras { mirrorPaths.insert(rel) }
            }
            for extRel in externalSymlinkRelativePaths(forAppFileName: appFileName) {
                mirrorPaths.insert(extRel)
            }
        }

        guard let stubBinarySrc = [
            Bundle.main.resourceURL?.appendingPathComponent("AppStageStub").path ?? "",
            "/Applications/AppStage.app/Contents/Resources/AppStageStub"
        ].first(where: { !$0.isEmpty && fm.isExecutableFile(atPath: $0) }) else {
            return false
        }

        // Update binary + Info.plist + mirrored CLI exec shims inside masterStubPath (preserving existing copied icons!)
        let stubBinDst = "\(masterStubPath)/Contents/MacOS/AppStageStub"

        try? fm.removeItem(atPath: stubBinDst)
        try? fm.copyItem(atPath: stubBinarySrc, toPath: stubBinDst)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubBinDst)

        let installedMirrors = installMirroredExecShims(inStub: masterStubPath, relativePaths: Array(mirrorPaths).sorted())

        let effectiveBID = (realInfo?["CFBundleIdentifier"] as? String) ?? bundleIdentifier
        stubPlist["CFBundleIdentifier"] = effectiveBID
        stubPlist["AppStageRealBundleIdentifier"] = effectiveBID
        stubPlist["AppStageStub"] = true
        stubPlist["AppStageStubVersion"] = currentStubVersion
        stubPlist["AppStageTargetApp"] = appFileName
        if let realExec = realInfo?["CFBundleExecutable"] as? String, !realExec.isEmpty {
            stubPlist["AppStageRealExecutable"] = realExec
        }
        if !installedMirrors.isEmpty {
            stubPlist["AppStageMirroredBinaries"] = installedMirrors
        }
        if let v = realInfo?["CFBundleShortVersionString"] { stubPlist["CFBundleShortVersionString"] = v }
        if let v = realInfo?["CFBundleVersion"] { stubPlist["CFBundleVersion"] = v }
        if let v = realInfo?["CFBundleName"] { stubPlist["CFBundleName"] = v }
        if let v = realInfo?["CFBundleDisplayName"] { stubPlist["CFBundleDisplayName"] = v }
        for key in ["CFBundleURLTypes", "CFBundleDocumentTypes", "UTExportedTypeDeclarations", "UTImportedTypeDeclarations", "LSApplicationCategoryType"] {
            if let v = realInfo?[key] {
                stubPlist[key] = v
            }
        }

        do {
            let data = try PropertyListSerialization.data(fromPropertyList: stubPlist, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: stubPlistPath))
        } catch {
            log("Failed upgrading stub plist for \(appFileName): \(error)")
            return false
        }

        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--deep", "--sign", "-", masterStubPath]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try? sign.run()
        sign.waitUntilExit()

        // If /Applications/<App>.app is currently a stub, replace it with the upgraded master stub and register with LaunchServices
        if fm.fileExists(atPath: activeAppPath),
           let activeInfo = NSDictionary(contentsOfFile: "\(activeAppPath)/Contents/Info.plist"),
           (activeInfo["AppStageStub"] as? Bool) == true {
            let tmpStub = "/Applications/.\(appFileName).upgrade_tmp"
            let oldStub = "/Applications/.\(appFileName).upgrade_old"
            forceRemove(tmpStub)
            forceRemove(oldStub)
            do {
                try fm.copyItem(atPath: masterStubPath, toPath: tmpStub)
                try fm.moveItem(atPath: activeAppPath, toPath: oldStub)
                try fm.moveItem(atPath: tmpStub, toPath: activeAppPath)
                forceRemove(oldStub)
            } catch {
                if !fm.fileExists(atPath: activeAppPath) && fm.fileExists(atPath: oldStub) {
                    try? fm.moveItem(atPath: oldStub, toPath: activeAppPath)
                }
                forceRemove(tmpStub)
                return false
            }
            registerWithLaunchServices(activeAppPath, unregister: false)
        }
        return true
    }
}
