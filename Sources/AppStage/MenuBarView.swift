import AppKit
import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var engine: StageEngine

    private var activeApps: [ManagedApp] {
        engine.apps.filter { app in
            switch engine.statuses[app.appFileName] {
            case .activeOnNVMe, .heldByHost, .waitingGrace, .staging, .offloading:
                return true
            default:
                return false
            }
        }
    }

    private var activeCLIs: [ManagedCLIApp] {
        engine.cliApps.filter { cli in
            switch engine.cliStatuses[cli.id] {
            case .activeOnNVMe, .heldByHost, .waitingGrace, .staging, .offloading:
                return true
            default:
                return false
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Crisp Header
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.gradient)
                        .frame(width: 28, height: 28)
                    Image(systemName: "externaldrive.fill.badge.plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text("AppStage")
                        .font(.system(size: 13.5, weight: .bold))
                    Text("\(formatByteCount(engine.internalStorage.freeBytes)) free on Mac")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("Open") {
                    AppWindowController.shared.showMainWindow()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            // Connected Expansion Drives Summary
            if !engine.activeExpansionDrives.isEmpty {
                VStack(spacing: 5) {
                    ForEach(engine.activeExpansionDrives) { drive in
                        let isDefault = engine.selectedDrive?.mountPath == drive.mountPath
                        HStack(spacing: 8) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: drive.mountPath))
                                .resizable()
                                .frame(width: 18, height: 18)
                            Text(drive.name)
                                .font(.system(size: 12, weight: isDefault ? .semibold : .medium))
                                .lineLimit(1)
                            if isDefault && engine.activeExpansionDrives.count > 1 {
                                Text("Default")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                            }
                            Spacer()
                            Text("\(formatByteCount(drive.freeBytes)) free")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.secondary)
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                Divider()
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "externaldrive.badge.xmark")
                        .font(.system(size: 16))
                        .foregroundStyle(.orange)
                    Text("No external drives connected")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(12)
                Divider()
            }

            // Active Transfers
            if !engine.activeTransfers.isEmpty {
                VStack(spacing: 8) {
                    ForEach(engine.activeTransfers) { tr in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(tr.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                if tr.isCancellable {
                                    Button {
                                        engine.cancelTransfer(key: tr.id)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            if let p = tr.progress {
                                ProgressView(value: min(max(p, 0), 1))
                                    .controlSize(.small)
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            if !tr.detail.isEmpty {
                                Text(tr.detail)
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(9)
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(10)
                Divider()
            }

            // Loaded on Mac SSD Section (Active Apps + Active CLIs + Boosted Folders)
            if !activeApps.isEmpty || !activeCLIs.isEmpty || !engine.stagedFiles.isEmpty || engine.isT3CodeHoldActive {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("LOADED ON MAC SSD")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if engine.isT3CodeHoldActive {
                            HStack(spacing: 4) {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 8.5))
                                Text("T3 Code Hold")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            .foregroundStyle(.indigo)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.indigo.opacity(0.12), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 4)

                    ForEach(activeApps) { app in
                        let st = engine.statuses[app.appFileName] ?? .activeOnNVMe
                        HStack(spacing: 8) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.activeAppPath))
                                .resizable()
                                .frame(width: 22, height: 22)
                                .cornerRadius(5)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(app.name)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                Text("\(st.label) · \(app.driveName)")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.blue)
                            }
                            Spacer()
                            if case .activeOnNVMe = st {
                                Button("Offload") {
                                    engine.offloadApp(appFileName: app.appFileName)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    ForEach(activeCLIs) { cli in
                        let st = engine.cliStatuses[cli.id] ?? .activeOnNVMe
                        let isHeld: Bool = {
                            if case .heldByHost = st { return true }
                            return false
                        }()
                        HStack(spacing: 8) {
                            Image(systemName: isHeld ? "lock.fill" : "terminal.fill")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(isHeld ? .indigo : .blue)
                                .frame(width: 22, height: 22)
                                .background((isHeld ? Color.indigo : Color.blue).opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(cli.name)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                Text("\(st.label) · \(cli.driveName)")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(isHeld ? .indigo : .blue)
                            }
                            Spacer()
                            if case .activeOnNVMe = st, !engine.isT3CodeHoldActive {
                                Button("Offload") {
                                    engine.offloadCLI(cliId: cli.id)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background((isHeld ? Color.indigo : Color.blue).opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    ForEach(engine.stagedFiles) { rec in
                        HStack(spacing: 8) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: rec.nvmePath))
                                .resizable()
                                .frame(width: 22, height: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(rec.displayName)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                Text("Boosted · \(formatByteCount(rec.sizeBytes))")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.green)
                            }
                            Spacer()
                            Button("Sync") {
                                engine.offloadStagedFile(rec, force: true)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.green.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(10)
                Divider()
            }

            // Footer
            HStack {
                Button("Free Idle Space") {
                    engine.offloadAllIdle()
                }
                .buttonStyle(.link)
                .font(.system(size: 11.5))

                Spacer()

                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.link)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .frame(width: 324)
    }
}
