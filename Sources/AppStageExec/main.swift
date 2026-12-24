import Darwin
import Foundation

@_silgen_name("proc_pidpath")
private func c_proc_pidpath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ buffersize: UInt32) -> Int32

private let kAppStageAppPath = "/Applications/AppStage.app"

private func currentExecutablePath() -> String {
    var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let len = c_proc_pidpath(getpid(), &buf, UInt32(buf.count))
    if len > 0 {
        return String(cString: buf)
    }
    var size: UInt32 = UInt32(buf.count)
    if _NSGetExecutablePath(&buf, &size) == 0 {
        let raw = String(cString: buf)
        if let resolved = realpath(raw, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return raw
    }
    return CommandLine.arguments.first ?? ""
}

private func socketPath() -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return "\(home)/Library/Application Support/AppStage/appstage.sock"
}

private func isStderrTTY() -> Bool {
    if ProcessInfo.processInfo.environment["APPSTAGE_QUIET"] == "1" { return false }
    return isatty(STDERR_FILENO) != 0
}

private func writeStderr(_ text: String) {
    text.withCString { ptr in
        _ = Darwin.write(STDERR_FILENO, ptr, strlen(ptr))
    }
}

private func connectSocket() -> Int32 {
    let path = socketPath()
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    let pathBytes = Array(path.utf8)
    guard pathBytes.count < maxLen else {
        close(fd)
        return -1
    }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { cPtr in
            for (i, b) in pathBytes.enumerated() {
                cPtr[i] = CChar(bitPattern: b)
            }
            cPtr[pathBytes.count] = 0
        }
    }

    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
            connect(fd, sockPtr, len)
        }
    }
    if rc != 0 {
        close(fd)
        return -1
    }
    return fd
}

private func ensureDaemonAndConnect() -> Int32 {
    let fd = connectSocket()
    if fd >= 0 { return fd }

    guard FileManager.default.fileExists(atPath: kAppStageAppPath) else {
        return -1
    }

    // Launch AppStage daemon silently in background without linking AppKit
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    proc.arguments = ["-g", kAppStageAppPath, "--args", "--background"]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try? proc.run()
    proc.waitUntilExit()

    for _ in 0..<80 {
        usleep(100_000) // 100ms (up to 8s)
        let retryFD = connectSocket()
        if retryFD >= 0 { return retryFD }
    }
    return -1
}

private func requestSync(_ payload: [String: Any]) -> [String: Any]? {
    let fd = ensureDaemonAndConnect()
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
    data.append(0x0A)

    let sent = data.withUnsafeBytes { raw -> Int in
        var total = 0
        while total < raw.count {
            let n = Darwin.write(fd, raw.baseAddress!.advanced(by: total), raw.count - total)
            if n < 0 {
                if errno == EINTR { continue }
                return -1
            }
            total += n
        }
        return total
    }
    guard sent == data.count else { return nil }

    let showProgress = isStderrTTY()
    var printedProgress = false
    var pending = Data()
    var buf = [UInt8](repeating: 0, count: 4096)

    while true {
        let n = Darwin.read(fd, &buf, buf.count)
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 { break }
        pending.append(contentsOf: buf[0..<n])

        while let nl = pending.firstIndex(of: 0x0A) {
            let lineData = pending.subdata(in: pending.startIndex..<nl)
            pending.removeSubrange(pending.startIndex...nl)
            guard !lineData.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            if obj["ok"] != nil {
                if printedProgress {
                    writeStderr("\r\u{001B}[K")
                }
                return obj
            }
            if showProgress, let msg = obj["message"] as? String, !msg.isEmpty {
                writeStderr("\r\u{001B}[K⚡ AppStage: \(msg)")
                printedProgress = true
            }
        }
    }

    if printedProgress {
        writeStderr("\r\u{001B}[K")
    }
    return nil
}

private func isCLIShimFile(at path: String) -> Bool {
    var st = stat()
    guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0, st.st_size < 4096 else {
        return false
    }
    guard let fh = FileHandle(forReadingAtPath: path) else { return false }
    defer { try? fh.close() }
    let text = String(data: fh.readData(ofLength: 512), encoding: .utf8) ?? ""
    return text.contains("# APPSTAGE-CLI-SHIM:")
}

private func execTarget(execPath: String, argv0: String, passArgs: [String]) -> Never {
    // Prevent accidental recursion
    let depth = Int(ProcessInfo.processInfo.environment["APPSTAGE_EXEC_DEPTH"] ?? "0") ?? 0
    if depth >= 3 {
        writeStderr("AppStage: Refusing recursive exec for \(execPath)\n")
        exit(126)
    }
    setenv("APPSTAGE_EXEC_DEPTH", "\(depth + 1)", 1)

    let fullArgv = [argv0] + passArgs
    var cArgs: [UnsafeMutablePointer<CChar>?] = fullArgv.map { strdup($0) }
    cArgs.append(nil)
    Darwin.execv(execPath, &cArgs)
    let err = String(cString: strerror(errno))
    writeStderr("AppStage: Failed to execute \(execPath): \(err)\n")
    exit(errno == ENOENT ? 127 : 126)
}

private func findEnclosingStubApp(for execPath: String) -> (appDir: String, appFileName: String, relativeExec: String)? {
    var cur = (execPath as NSString).deletingLastPathComponent
    while cur.count > 1 {
        if cur.hasSuffix(".app") {
            let plistPath = "\(cur)/Contents/Info.plist"
            if let dict = NSDictionary(contentsOfFile: plistPath),
               (dict["AppStageStub"] as? Bool) == true {
                let targetApp = (dict["AppStageTargetApp"] as? String) ?? (cur as NSString).lastPathComponent
                let prefix = cur.hasSuffix("/") ? cur : "\(cur)/"
                if execPath.hasPrefix(prefix) {
                    let rel = String(execPath.dropFirst(prefix.count))
                    return (cur, targetApp, rel)
                }
            }
            break
        }
        let parent = (cur as NSString).deletingLastPathComponent
        if parent == cur { break }
        cur = parent
    }
    return nil
}

private func isHeadlessVersionOnlyProbe(_ passArgs: [String]) -> Bool {
    guard isatty(STDIN_FILENO) == 0 && isatty(STDOUT_FILENO) == 0 && isatty(STDERR_FILENO) == 0 else {
        return false
    }
    guard passArgs.count == 1 else { return false }
    switch passArgs[0] {
    case "--version", "-V", "-v":
        return true
    default:
        return false
    }
}

private func runStubBundleBinary(appDir: String, appFileName: String, relativeExec: String, invokedAs: String, passArgs: [String]) -> Never {
    // Fast-path headless non-TTY version probes (e.g. IDE/editor discovery polling `cursor --version` every few minutes):
    // answer directly from the stub's preserved CFBundleShortVersionString without pulling gigabytes off external HDD!
    if isHeadlessVersionOnlyProbe(passArgs),
       let info = NSDictionary(contentsOfFile: "\(appDir)/Contents/Info.plist"),
       let ver = info["CFBundleShortVersionString"] as? String,
       !ver.isEmpty {
        let out = "\(ver)\n"
        out.withCString { _ = Darwin.write(STDOUT_FILENO, $0, strlen($0)) }
        exit(0)
    }

    let req: [String: Any] = [
        "action": "stage-app-sync",
        "app": appFileName,
        "launch": false,
        "callerPid": Int(getpid())
    ]

    guard let resp = requestSync(req) else {
        writeStderr("AppStage: Could not connect to AppStage daemon to load \(appFileName). Open /Applications/AppStage.app and try again.\n")
        exit(1)
    }

    guard (resp["ok"] as? Bool) == true, let activeAppPath = resp["activeAppPath"] as? String else {
        let msg = (resp["error"] as? String) ?? "Failed loading \(appFileName) to Mac SSD."
        writeStderr("AppStage: \(msg)\n")
        exit(1)
    }

    // Verify real bundle is now in place (not still a stub)
    if let dict = NSDictionary(contentsOfFile: "\(activeAppPath)/Contents/Info.plist"),
       (dict["AppStageStub"] as? Bool) == true {
        writeStderr("AppStage: \(appFileName) is still stubbed after staging.\n")
        exit(1)
    }

    let realExecPath = "\(activeAppPath)/\(relativeExec)"
    guard FileManager.default.isExecutableFile(atPath: realExecPath) else {
        writeStderr("AppStage: Executable not found inside staged app: \(realExecPath)\n")
        exit(127)
    }

    execTarget(execPath: realExecPath, argv0: invokedAs, passArgs: passArgs)
}

private func isHeadlessMetadataProbe(_ passArgs: [String]) -> Bool {
    // Only skip cold staging for non-interactive headless health/discovery probes (e.g. T3 Code polling
    // `claude --version`, `codex --version`, `grok models`, `auth status` every few minutes).
    // Interactive terminal runs (TTY) and any real work invocations ALWAYS stage to Mac SSD!
    guard isatty(STDIN_FILENO) == 0 && isatty(STDOUT_FILENO) == 0 && isatty(STDERR_FILENO) == 0 else {
        return false
    }
    if passArgs.count == 1 {
        switch passArgs[0] {
        case "--version", "-V", "-v", "--help", "-h", "version", "models", "list-models":
            return true
        default:
            return false
        }
    }
    if passArgs.count == 2 {
        let joined = "\(passArgs[0]) \(passArgs[1])"
        switch joined {
        case "auth status", "login status", "models list":
            return true
        default:
            return false
        }
    }
    return false
}

private func runManagedCLI(cliId: String, fallbackTarget: String?, invokedAs: String, passArgs: [String]) -> Never {
    let probe = isHeadlessMetadataProbe(passArgs)
    var req: [String: Any] = [
        "action": "stage-cli-sync",
        "cliId": cliId,
        "invokedAs": invokedAs,
        "callerPid": Int(getpid()),
        "probeOnly": probe
    ]
    if let fallbackTarget, !fallbackTarget.isEmpty {
        req["path"] = fallbackTarget
    }

    guard let resp = requestSync(req) else {
        // Graceful fallback if AppStage daemon isn't available: run original binary directly
        if let fb = fallbackTarget, FileManager.default.isExecutableFile(atPath: fb), !isCLIShimFile(at: fb) {
            execTarget(execPath: fb, argv0: invokedAs, passArgs: passArgs)
        }
        writeStderr("AppStage: Could not connect to AppStage daemon to load '\(cliId)'.\n")
        exit(1)
    }

    if (resp["bypassProbe"] as? Bool) == true,
       let direct = (resp["execPath"] as? String) ?? fallbackTarget,
       FileManager.default.isExecutableFile(atPath: direct),
       !isCLIShimFile(at: direct) {
        execTarget(execPath: direct, argv0: invokedAs, passArgs: passArgs)
    }

    guard (resp["ok"] as? Bool) == true, let execPath = resp["execPath"] as? String else {
        let msg = (resp["error"] as? String) ?? "Failed loading '\(cliId)' to Mac SSD."
        writeStderr("AppStage: \(msg)\n")
        exit(1)
    }

    guard !isCLIShimFile(at: execPath), FileManager.default.isExecutableFile(atPath: execPath) else {
        writeStderr("AppStage: Staged executable unavailable at \(execPath)\n")
        exit(127)
    }

    // If invoked via alias name (e.g. `agent` -> `cursor-agent` bash script), expose CURSOR_INVOKED_AS cleanly
    let baseInvoked = (invokedAs as NSString).lastPathComponent
    if cliId == "cursor-agent" && !baseInvoked.isEmpty {
        setenv("CURSOR_INVOKED_AS", baseInvoked, 0)
    }

    let finalArgv0 = (resp["argv0"] as? String) ?? invokedAs
    execTarget(execPath: execPath, argv0: finalArgv0, passArgs: passArgs)
}

private func runArbitraryExternalPath(targetPath: String, passArgs: [String]) -> Never {
    let expanded = (targetPath as NSString).expandingTildeInPath
    let absPath: String
    if expanded.hasPrefix("/") {
        absPath = (expanded as NSString).standardizingPath
    } else {
        absPath = ((FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(expanded) as NSString).standardizingPath
    }

    // If target is a stubbed .app bundle, stage & open it cleanly
    if absPath.hasSuffix(".app") {
        let appName = (absPath as NSString).lastPathComponent
        let req: [String: Any] = [
            "action": "stage-app-sync",
            "app": appName,
            "launch": true,
            "args": passArgs,
            "callerPid": Int(getpid())
        ]
        if let resp = requestSync(req), (resp["ok"] as? Bool) == true {
            exit(0)
        }
    }

    let req: [String: Any] = [
        "action": "stage-exec-sync",
        "path": absPath,
        "callerPid": Int(getpid())
    ]

    guard let resp = requestSync(req) else {
        if FileManager.default.isExecutableFile(atPath: absPath) && !isCLIShimFile(at: absPath) {
            execTarget(execPath: absPath, argv0: targetPath, passArgs: passArgs)
        }
        writeStderr("AppStage: Could not connect to AppStage daemon.\n")
        exit(1)
    }

    guard (resp["ok"] as? Bool) == true, let execPath = resp["execPath"] as? String else {
        let msg = (resp["error"] as? String) ?? "Failed staging \(absPath) to Mac SSD."
        writeStderr("AppStage: \(msg)\n")
        exit(1)
    }

    execTarget(execPath: execPath, argv0: targetPath, passArgs: passArgs)
}

// MARK: - Main Entrypoint

let selfPath = currentExecutablePath()
let rawArgs = CommandLine.arguments
let argv0 = rawArgs.first ?? selfPath

// 1. Auto-detect execution from inside a stubbed .app bundle (/Applications/<App>.app/Contents/...)
if let stubInfo = findEnclosingStubApp(for: selfPath) {
    runStubBundleBinary(
        appDir: stubInfo.appDir,
        appFileName: stubInfo.appFileName,
        relativeExec: stubInfo.relativeExec,
        invokedAs: argv0,
        passArgs: Array(rawArgs.dropFirst())
    )
}

// 2. Explicit CLI flags (--cli, --app, --run, --sync-clis, --status)
let args = Array(rawArgs.dropFirst())
if args.isEmpty || args[0] == "-h" || args[0] == "--help" {
    writeStderr("""
    Usage:
      appstage-exec --cli <id> [--target <path>] [--invoked-as <argv0>] -- [args...]
      appstage-exec --app <App.app> --rel <Contents/...> [--invoked-as <argv0>] -- [args...]
      appstage-exec --run <path-on-external-drive> [args...]
      appstage-exec --sync-clis
      appstage-exec --status

    """)
    exit(0)
}

switch args[0] {
case "--cli":
    guard args.count >= 2 else {
        writeStderr("AppStage: --cli requires an identifier\n")
        exit(2)
    }
    let cliId = args[1]
    var fallbackTarget: String? = nil
    var invokedAs = cliId
    var idx = 2
    var passArgs: [String] = []
    while idx < args.count {
        if args[idx] == "--" {
            passArgs = Array(args[(idx + 1)...])
            break
        } else if args[idx] == "--target", idx + 1 < args.count {
            fallbackTarget = args[idx + 1]
            idx += 2
        } else if args[idx] == "--invoked-as", idx + 1 < args.count {
            invokedAs = args[idx + 1]
            idx += 2
        } else {
            passArgs = Array(args[idx...])
            break
        }
    }
    runManagedCLI(cliId: cliId, fallbackTarget: fallbackTarget, invokedAs: invokedAs, passArgs: passArgs)

case "--app":
    guard args.count >= 2 else {
        writeStderr("AppStage: --app requires an .app filename\n")
        exit(2)
    }
    let appName = args[1]
    var relPath = ""
    var invokedAs = appName
    var idx = 2
    var passArgs: [String] = []
    while idx < args.count {
        if args[idx] == "--" {
            passArgs = Array(args[(idx + 1)...])
            break
        } else if args[idx] == "--rel", idx + 1 < args.count {
            relPath = args[idx + 1]
            idx += 2
        } else if args[idx] == "--invoked-as", idx + 1 < args.count {
            invokedAs = args[idx + 1]
            idx += 2
        } else {
            passArgs = Array(args[idx...])
            break
        }
    }
    if relPath.isEmpty {
        let req: [String: Any] = [
            "action": "stage-app-sync",
            "app": appName,
            "launch": true,
            "args": passArgs,
            "callerPid": Int(getpid())
        ]
        let resp = requestSync(req)
        guard (resp?["ok"] as? Bool) == true else {
            let msg = (resp?["error"] as? String) ?? "Failed opening \(appName)"
            writeStderr("AppStage: \(msg)\n")
            exit(1)
        }
        exit(0)
    }
    runStubBundleBinary(appDir: "/Applications/\(appName)", appFileName: appName, relativeExec: relPath, invokedAs: invokedAs, passArgs: passArgs)

case "--run":
    guard args.count >= 2 else {
        writeStderr("AppStage: --run requires a path\n")
        exit(2)
    }
    runArbitraryExternalPath(targetPath: args[1], passArgs: Array(args.dropFirst(2)))

case "--sync-clis":
    if let resp = requestSync(["action": "sync-clis"]), (resp["ok"] as? Bool) == true {
        if let msg = resp["message"] as? String {
            print(msg)
        }
        exit(0)
    }
    writeStderr("AppStage: Failed syncing CLI tools\n")
    exit(1)

case "--status":
    if let resp = requestSync(["action": "status"]),
       let data = try? JSONSerialization.data(withJSONObject: resp, options: [.prettyPrinted, .sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        print(str)
        exit(0)
    }
    writeStderr("AppStage: Could not connect to AppStage daemon\n")
    exit(1)

default:
    // Fallback: treat first arg as a path to run on NVMe
    runArbitraryExternalPath(targetPath: args[0], passArgs: Array(args.dropFirst()))
}
