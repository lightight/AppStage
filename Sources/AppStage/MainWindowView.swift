import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Formatting & Palette Helpers

func formatByteCount(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
}

func presetTintColor(_ name: String) -> Color {
    switch name {
    case "blue": return .blue
    case "indigo": return .indigo
    case "pink": return .pink
    case "purple": return .purple
    case "red": return .red
    case "teal": return .teal
    case "orange": return .orange
    default: return .accentColor
    }
}

enum SidebarTab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case folders = "Folders"
    case apps = "Apps"
    case settings = "Drives & Settings"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .overview: return "externaldrive.badge.plus"
        case .folders: return "folder.fill"
        case .apps: return "square.grid.2x2.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

struct PendingICloudMove: Identifiable {
    var id: String { "\(preset.id):\(targetDrivePath)" }
    let preset: PresetFolderSnapshot
    let targetDrivePath: String
}

// MARK: - Main Window Root

struct MainWindowView: View {
    @ObservedObject var engine = StageEngine.shared
    @State private var selectedTab: SidebarTab = .overview
    @State private var pendingICloudMove: PendingICloudMove? = nil

    var body: some View {
        NavigationSplitView {
            SidebarView(engine: engine, selectedTab: $selectedTab)
                .navigationSplitViewColumnWidth(min: 204, ideal: 220, max: 248)
        } detail: {
            Group {
                switch selectedTab {
                case .overview:
                    OverviewView(
                        engine: engine,
                        selectedTab: $selectedTab,
                        pendingICloudMove: $pendingICloudMove
                    )
                case .folders:
                    FoldersView(
                        engine: engine,
                        pendingICloudMove: $pendingICloudMove
                    )
                case .apps:
                    AppsView(engine: engine)
                case .settings:
                    DrivesSettingsView(engine: engine)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 880, idealWidth: 980, minHeight: 620, idealHeight: 720)
        .alert("Unable to Complete Action", isPresented: Binding(
            get: { engine.lastErrorMessage != nil },
            set: { if !$0 { engine.lastErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { engine.lastErrorMessage = nil }
        } message: {
            Text(engine.lastErrorMessage ?? "")
        }
        .alert("iCloud Drive Sync is Active", isPresented: Binding(
            get: { pendingICloudMove != nil },
            set: { if !$0 { pendingICloudMove = nil } }
        )) {
            Button("Cancel", role: .cancel) { pendingICloudMove = nil }
            Button("Move Anyway", role: .destructive) {
                if let move = pendingICloudMove {
                    engine.offloadFolder(localPath: move.preset.localPath, toDrive: move.targetDrivePath, presetKind: move.preset.kind)
                }
                pendingICloudMove = nil
            }
        } message: {
            if let move = pendingICloudMove {
                Text("Your \(move.preset.kind.title) folder is currently synced with iCloud Desktop & Documents. For best results, turn off iCloud sync for Desktop & Documents in System Settings first, or pick individual subfolders inside \(move.preset.kind.title) instead.")
            }
        }
        .onAppear {
            engine.refreshAllAsync()
        }
    }
}

// MARK: - Sidebar (Multi-Drive Pool Status)

private struct SidebarView: View {
    @ObservedObject var engine: StageEngine
    @Binding var selectedTab: SidebarTab

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // App Identity
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(LinearGradient(
                            colors: [Color.accentColor, Color.blue.opacity(0.75)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                        .frame(width: 32, height: 32)
                    Image(systemName: "externaldrive.fill.badge.plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("AppStage")
                        .font(.system(size: 14, weight: .bold))
                    Text("Mac Storage Expansion")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 14)

            // Navigation items
            VStack(spacing: 3) {
                ForEach(SidebarTab.allCases) { tab in
                    SidebarNavRow(
                        tab: tab,
                        isSelected: selectedTab == tab,
                        badge: badgeText(for: tab)
                    ) {
                        selectedTab = tab
                    }
                }
            }
            .padding(.horizontal, 10)

            Spacer()

            // Connected Expansion Drives Pool
            VStack(alignment: .leading, spacing: 6) {
                Divider().padding(.bottom, 2)

                HStack {
                    Text("EXPANSION DRIVES")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if engine.activeExpansionDrives.count > 1 {
                        Text("\(engine.activeExpansionDrives.count) active")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.green)
                    }
                }
                .padding(.horizontal, 4)

                if engine.activeExpansionDrives.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "externaldrive.badge.xmark")
                            .foregroundStyle(.orange)
                        Text("No Drive Connected")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                } else {
                    ForEach(engine.activeExpansionDrives) { drive in
                        let isTarget = engine.selectedDrive?.mountPath == drive.mountPath
                        Button {
                            engine.setDefaultDrive(drive.mountPath)
                        } label: {
                            HStack(spacing: 8) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: drive.mountPath))
                                    .resizable()
                                    .frame(width: 20, height: 20)
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        Text(drive.name)
                                            .font(.system(size: 11.5, weight: isTarget ? .semibold : .medium))
                                            .lineLimit(1)
                                        if isTarget && engine.activeExpansionDrives.count > 1 {
                                            Text("Default")
                                                .font(.system(size: 8.5, weight: .semibold))
                                                .foregroundStyle(Color.accentColor)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    Text("\(formatByteCount(drive.freeBytes)) free")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 6.5, height: 6.5)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(
                                (isTarget ? Color.accentColor.opacity(0.09) : Color.primary.opacity(0.035)),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(isTarget ? Color.accentColor.opacity(0.25) : Color.clear, lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Click to set \(drive.name) as default destination")
                    }
                }

                // Disconnected known drives indicator
                if !engine.disconnectedKnownDrives.isEmpty {
                    ForEach(engine.disconnectedKnownDrives) { offline in
                        HStack(spacing: 8) {
                            Image(systemName: "externaldrive.badge.minus")
                                .font(.system(size: 13))
                                .foregroundStyle(.tertiary)
                                .frame(width: 20)
                            Text(offline.name)
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                            Spacer()
                            Text("Offline")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .onTapGesture { selectedTab = .settings }
                    }
                }

                HStack {
                    Text("Mac SSD Free")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(formatByteCount(engine.internalStorage.freeBytes))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                }
                .padding(.horizontal, 4)
                .padding(.top, 2)
            }
            .padding(12)
        }
    }

    private func badgeText(for tab: SidebarTab) -> String? {
        switch tab {
        case .overview:
            return engine.activeTransfers.isEmpty ? nil : "\(engine.activeTransfers.count)"
        case .folders:
            let count = engine.managedFolders.count
            return count > 0 ? "\(count)" : nil
        case .apps:
            return engine.apps.isEmpty ? nil : "\(engine.apps.count)"
        case .settings:
            let dCount = engine.activeExpansionDrives.count
            return dCount > 1 ? "\(dCount)" : nil
        }
    }
}

private struct SidebarNavRow: View {
    let tab: SidebarTab
    let isSelected: Bool
    let badge: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 18)
                Text(tab.rawValue)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                Spacer()
                if let badge {
                    Text(badge)
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            (isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06)),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isSelected ? Color.accentColor.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Reusable Target Drive Selector Menu

private struct TargetDrivePickerButton: View {
    @ObservedObject var engine: StageEngine

    var body: some View {
        Menu {
            Section("Destination Drive for New Moves") {
                ForEach(engine.activeExpansionDrives) { drive in
                    Button {
                        engine.setDefaultDrive(drive.mountPath)
                    } label: {
                        HStack {
                            Text("\(drive.name) — \(formatByteCount(drive.freeBytes)) free")
                            if engine.placementPolicy == .defaultDrive && drive.mountPath == engine.selectedDrive?.mountPath {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            if engine.activeExpansionDrives.count > 1 {
                Divider()
                Button {
                    engine.setPlacementPolicy(.autoMostFree)
                } label: {
                    HStack {
                        Text("Auto (Most Free Space)")
                        if engine.placementPolicy == .autoMostFree {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: engine.placementPolicy == .autoMostFree ? "sparkles" : "externaldrive.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.accentColor)
                Text(engine.placementPolicy == .autoMostFree
                     ? "Auto (\(engine.selectedDrive?.name ?? "None"))"
                     : (engine.selectedDrive?.name ?? "No Drive"))
                    .font(.system(size: 12.5, weight: .medium))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(engine.activeExpansionDrives.isEmpty)
    }
}

// MARK: - Overview View

private struct OverviewView: View {
    @ObservedObject var engine: StageEngine
    @Binding var selectedTab: SidebarTab
    @Binding var pendingICloudMove: PendingICloudMove?

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private func pickCustomFolderToOffload(toDrive drivePath: String) {
        let driveName = (drivePath as NSString).lastPathComponent
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder to Move to \(driveName)"
        panel.prompt = "Move to \(driveName)"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            engine.offloadFolder(localPath: url.path, toDrive: drivePath, presetKind: nil)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Header
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Storage Overview")
                            .font(.system(size: 22, weight: .bold))
                        Text("Pool multiple external drives and SD cards to seamlessly expand your Mac's storage.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    TargetDrivePickerButton(engine: engine)

                    Button {
                        engine.refreshAllAsync()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help("Refresh drives and storage")
                }

                // Active Transfers Card
                if !engine.activeTransfers.isEmpty {
                    ActiveTransfersSection(engine: engine)
                }

                // Multi-Drive Storage Hero Card
                StorageHeroCard(engine: engine)

                // Optimization notice (only if any old apps still need .aar archive packing)
                if engine.unoptimizedAppCount > 0 && !engine.activeTransfers.contains(where: { $0.id == "optimize-all" }) {
                    OptimizeBanner(count: engine.unoptimizedAppCount) {
                        engine.optimizeAllColdApps()
                    }
                }

                // Quick Presets Header
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Quick Presets")
                            .font(.system(size: 15, weight: .semibold))
                        Text("Move standard Mac folders to any connected drive while keeping them in their original Mac paths.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    if engine.activeExpansionDrives.count > 1 {
                        Menu {
                            ForEach(engine.activeExpansionDrives) { drive in
                                Button("Move Folder to \(drive.name) (\(formatByteCount(drive.freeBytes)) free)…") {
                                    pickCustomFolderToOffload(toDrive: drive.mountPath)
                                }
                            }
                        } label: {
                            Label("Add Folder…", systemImage: "folder.badge.plus")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .menuStyle(.borderedButton)
                        .fixedSize()
                    } else {
                        Button {
                            if let drive = engine.selectedDrive {
                                pickCustomFolderToOffload(toDrive: drive.mountPath)
                            }
                        } label: {
                            Label("Add Folder…", systemImage: "folder.badge.plus")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .disabled(engine.selectedDrive == nil)
                    }
                }

                // Quick Presets Grid (Applications + Standard Mac Folders)
                LazyVGrid(columns: columns, spacing: 12) {
                    ApplicationsPresetCard(engine: engine) {
                        selectedTab = .apps
                    }

                    ForEach(engine.presetFolders.filter { $0.kind != .projects }) { preset in
                        PresetFolderCard(
                            preset: preset,
                            activeDrives: engine.activeExpansionDrives,
                            defaultDrive: engine.selectedDrive,
                            isBusy: engine.activeTransfers.contains { $0.id == "folder:\(preset.localPath)" },
                            onMoveToDrive: { drivePath in
                                if preset.isICloudSynced {
                                    pendingICloudMove = PendingICloudMove(preset: preset, targetDrivePath: drivePath)
                                } else {
                                    engine.offloadFolder(localPath: preset.localPath, toDrive: drivePath, presetKind: preset.kind)
                                }
                            },
                            onMoveToOtherDrive: { extPath, targetDrivePath in
                                engine.transferFolderBetweenDrives(
                                    localPath: preset.localPath,
                                    fromExternalPath: extPath,
                                    toDrive: targetDrivePath,
                                    displayName: preset.kind.title,
                                    presetKind: preset.kind
                                )
                            },
                            onMoveBack: { extPath in
                                engine.restoreFolderToMac(localPath: preset.localPath, externalPath: extPath, displayName: preset.kind.title)
                            },
                            onBoost: {
                                engine.stageAndOpenAnyPath(preset.localPath, openAfterStage: false)
                            }
                        )
                    }
                }
            }
            .padding(24)
        }
    }
}

private struct StorageHeroCard: View {
    @ObservedObject var engine: StageEngine

    private let drivePalette: [Color] = [.green, .teal, .purple, .orange]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Top KPI Strip
            HStack(spacing: 18) {
                StatMetric(
                    label: "Combined Capacity",
                    value: formatByteCount(engine.totalCombinedBytes),
                    sublabel: "Mac + \(engine.activeExpansionDrives.count) \(engine.activeExpansionDrives.count == 1 ? "drive" : "drives")"
                )
                Divider().frame(height: 36)
                StatMetric(
                    label: "Free on Mac SSD",
                    value: formatByteCount(engine.internalStorage.freeBytes),
                    sublabel: "of \(formatByteCount(engine.internalStorage.totalBytes))"
                )
                Divider().frame(height: 36)
                StatMetric(
                    label: "Expansion Pool Free",
                    value: formatByteCount(engine.pooledExternalFreeBytes),
                    sublabel: "of \(formatByteCount(engine.pooledExternalTotalBytes))"
                )
                Divider().frame(height: 36)
                StatMetric(
                    label: "Freed by AppStage",
                    value: formatByteCount(engine.totalSpaceFreedBytes),
                    sublabel: "\(engine.apps.count) apps · \(engine.managedFolders.count) folders"
                )
                Spacer()
            }

            Divider()

            // Storage Bars: Mac SSD + ALL Connected Expansion Drives
            VStack(spacing: 12) {
                DriveCapacityBarRow(
                    title: "Macintosh HD",
                    subtitle: "Internal SSD",
                    badgeText: nil,
                    icon: NSWorkspace.shared.icon(forFile: "/"),
                    usedBytes: engine.internalStorage.usedBytes,
                    totalBytes: engine.internalStorage.totalBytes,
                    freeBytes: engine.internalStorage.freeBytes,
                    barColor: engine.internalStorage.usedFraction > 0.85 ? .orange : .blue
                )

                if engine.activeExpansionDrives.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "externaldrive.badge.plus")
                            .font(.system(size: 18))
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Plug in one or more external SSDs, hard drives, or SD cards")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("AppStage automatically pools every connected drive so you can offload apps and folders across them.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    ForEach(Array(engine.activeExpansionDrives.enumerated()), id: \.element.id) { idx, drive in
                        let isDefault = engine.selectedDrive?.mountPath == drive.mountPath
                        let aCount = engine.appCount(onDrive: drive.mountPath)
                        let fCount = engine.folderCount(onDrive: drive.mountPath)
                        let itemsSummary = driveItemsSummary(apps: aCount, folders: fCount)
                        let sub = itemsSummary.isEmpty ? drive.protocolHint : "\(drive.protocolHint) · \(itemsSummary)"

                        DriveCapacityBarRow(
                            title: drive.name,
                            subtitle: sub,
                            badgeText: isDefault ? (engine.placementPolicy == .autoMostFree ? "Auto Target" : "Default") : nil,
                            icon: NSWorkspace.shared.icon(forFile: drive.mountPath),
                            usedBytes: drive.usedBytes,
                            totalBytes: drive.totalBytes,
                            freeBytes: drive.freeBytes,
                            barColor: drivePalette[idx % drivePalette.count]
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            engine.setDefaultDrive(drive.mountPath)
                        }
                    }
                }
            }
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    private func driveItemsSummary(apps: Int, folders: Int) -> String {
        var parts: [String] = []
        if apps > 0 { parts.append("\(apps) \(apps == 1 ? "app" : "apps")") }
        if folders > 0 { parts.append("\(folders) \(folders == 1 ? "folder" : "folders")") }
        return parts.joined(separator: ", ")
    }
}

private struct StatMetric: View {
    let label: String
    let value: String
    let sublabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 19, weight: .bold).monospacedDigit())
                .foregroundStyle(.primary)
            Text(sublabel)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }
}

private struct DriveCapacityBarRow: View {
    let title: String
    let subtitle: String
    let badgeText: String?
    let icon: NSImage
    let usedBytes: Int64
    let totalBytes: Int64
    let freeBytes: Int64
    let barColor: Color

    private var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 20, height: 20)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                if let badgeText {
                    Text(badgeText)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.accentColor.opacity(0.13), in: Capsule())
                }
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("\(formatByteCount(freeBytes)) available of \(formatByteCount(totalBytes))")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(barColor.gradient)
                        .frame(width: max(6, geo.size.width * fraction))
                }
            }
            .frame(height: 8)
        }
    }
}

private struct ApplicationsPresetCard: View {
    @ObservedObject var engine: StageEngine
    let onManageApps: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 38, height: 38)
                    Image(systemName: "square.grid.2x2.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Applications")
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Text(engine.apps.isEmpty
                         ? "Offload large apps & launch fast"
                         : "\(formatByteCount(engine.totalAppsFreedBytes)) freed on Mac")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if !engine.apps.isEmpty {
                    Text("\(engine.apps.count) on drive")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.green)
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.12), in: Capsule())
                }
            }

            HStack {
                Text("Auto-loads to SSD when opened")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer()
                Button("Manage Apps") {
                    onManageApps()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(engine.apps.isEmpty ? Color.primary.opacity(0.07) : Color.green.opacity(0.25), lineWidth: 1)
        )
    }
}

private struct PresetFolderCard: View {
    let preset: PresetFolderSnapshot
    let activeDrives: [ExternalDrive]
    let defaultDrive: ExternalDrive?
    let isBusy: Bool
    let onMoveToDrive: (String) -> Void
    let onMoveToOtherDrive: (String, String) -> Void
    let onMoveBack: (String) -> Void
    let onBoost: () -> Void

    private var tint: Color { presetTintColor(preset.kind.tintName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tint.opacity(0.14))
                        .frame(width: 38, height: 38)
                    Image(systemName: preset.kind.symbolName)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(tint)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(preset.kind.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                statusPill
            }

            HStack {
                Text(footerHint)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer()
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    actionControl
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    preset.isOnExternal ? Color.green.opacity(0.25) : Color.primary.opacity(0.07),
                    lineWidth: 1
                )
        )
    }

    private var footerHint: String {
        switch preset.location {
        case .onMac:
            return preset.isICloudSynced ? "Synced with iCloud Drive" : "Stored on internal SSD"
        case .onExternalDrive(let driveName, _, _):
            return "Linked seamlessly to \(driveName)"
        case .boostedOnSSD(let driveName, _):
            return "Auto-syncs back to \(driveName)"
        case .missing:
            return "Folder not found"
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        switch preset.location {
        case .onExternalDrive(let driveName, _, _):
            Text("On \(driveName)")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.green)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.12), in: Capsule())
        case .boostedOnSSD:
            Text("Boosted")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.blue)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.blue.opacity(0.12), in: Capsule())
        case .onMac where preset.isICloudSynced:
            Text("iCloud")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.07), in: Capsule())
        case .onMac:
            Text("On Mac")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: Capsule())
        default:
            EmptyView()
        }
    }

    private var subtitleText: String {
        switch preset.location {
        case .onMac:
            return formatByteCount(preset.sizeBytes)
        case .onExternalDrive(_, _, _):
            return preset.sizeBytes > 0 ? "\(formatByteCount(preset.sizeBytes)) offloaded" : "Offloaded"
        case .boostedOnSSD:
            return "Loaded on Mac SSD"
        case .missing:
            return "Not present"
        }
    }

    @ViewBuilder
    private var actionControl: some View {
        switch preset.location {
        case .onMac:
            if activeDrives.count > 1 {
                Menu {
                    ForEach(activeDrives) { drive in
                        Button("Move to \(drive.name) (\(formatByteCount(drive.freeBytes)) free)") {
                            onMoveToDrive(drive.mountPath)
                        }
                    }
                } label: {
                    Text("Move to…")
                } primaryAction: {
                    if let d = defaultDrive { onMoveToDrive(d.mountPath) }
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .fixedSize()
            } else {
                Button("Move to Drive") {
                    if let d = defaultDrive { onMoveToDrive(d.mountPath) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .disabled(defaultDrive == nil)
            }

        case .onExternalDrive(_, let curDrivePath, let extPath):
            let otherDrives = activeDrives.filter { $0.mountPath != curDrivePath }
            HStack(spacing: 6) {
                Button("Move Back") {
                    onMoveBack(extPath)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()

                Menu {
                    Button("Boost Temporarily on Mac SSD", action: onBoost)
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: extPath)])
                    }
                    if !otherDrives.isEmpty {
                        Divider()
                        Menu("Move to Another Drive") {
                            ForEach(otherDrives) { d in
                                Button("\(d.name) (\(formatByteCount(d.freeBytes)) free)") {
                                    onMoveToOtherDrive(extPath, d.mountPath)
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

        case .boostedOnSSD(_, let extPath):
            Button("Move Back") {
                onMoveBack(extPath)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()

        case .missing:
            EmptyView()
        }
    }
}

// MARK: - Folders View (Multi-Drive Filter + Cross-Drive Migration + Drag & Drop)

private struct FoldersView: View {
    @ObservedObject var engine: StageEngine
    @Binding var pendingICloudMove: PendingICloudMove?
    @State private var searchText: String = ""
    @State private var driveFilterPath: String = "ALL"
    @State private var isDropTargeted: Bool = false

    private var allCustomFolders: [ManagedFolder] {
        engine.managedFolders.filter { $0.presetKind == nil }
    }

    private var folderDrives: [String] {
        let paths = Set(allCustomFolders.map(\.drivePath))
        return Array(paths).sorted()
    }

    private var customFolders: [ManagedFolder] {
        var list = allCustomFolders
        if driveFilterPath != "ALL" {
            list = list.filter { $0.drivePath == driveFilterPath }
        }
        if !searchText.isEmpty {
            list = list.filter {
                $0.name.localizedCaseInsensitiveContains(searchText) ||
                $0.category.localizedCaseInsensitiveContains(searchText) ||
                $0.driveName.localizedCaseInsensitiveContains(searchText)
            }
        }
        return list
    }

    private func pickFolder(toDrive drivePath: String) {
        let driveName = (drivePath as NSString).lastPathComponent
        let panel = NSOpenPanel()
        panel.title = "Move Folder to \(driveName)"
        panel.prompt = "Move to \(driveName)"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            engine.offloadFolder(localPath: url.path, toDrive: drivePath, presetKind: nil)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Header
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Folders")
                            .font(.system(size: 22, weight: .bold))
                        Text("Move any Mac folder onto any connected drive, or transfer offloaded folders between drives.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    TargetDrivePickerButton(engine: engine)

                    Button {
                        if let drive = engine.selectedDrive {
                            pickFolder(toDrive: drive.mountPath)
                        }
                    } label: {
                        Label("Add Folder…", systemImage: "plus")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(engine.selectedDrive == nil)
                }

                if !engine.activeTransfers.isEmpty {
                    ActiveTransfersSection(engine: engine)
                }

                // Drag & Drop Zone
                HStack(spacing: 12) {
                    Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "folder.badge.plus")
                        .font(.system(size: 20))
                        .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isDropTargeted
                             ? "Drop folder to move it to \(engine.selectedDrive?.name ?? "external drive")"
                             : "Drag & drop any folder here")
                            .font(.system(size: 13, weight: .medium))
                        Text("Moves to \(engine.selectedDrive?.name ?? "your default drive") and leaves a seamless link in its original Mac location.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(14)
                .background(
                    (isDropTargeted ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.025)),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? Color.accentColor : Color.primary.opacity(0.12),
                            style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])
                        )
                )
                .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                    guard let drive = engine.selectedDrive else { return false }
                    for provider in providers {
                        _ = provider.loadObject(ofClass: URL.self) { url, _ in
                            guard let url else { return }
                            var isDir: ObjCBool = false
                            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                                DispatchQueue.main.async {
                                    engine.offloadFolder(localPath: url.path, toDrive: drive.mountPath, presetKind: nil)
                                }
                            }
                        }
                    }
                    return true
                }

                // Standard Mac Folders
                VStack(alignment: .leading, spacing: 10) {
                    Text("Mac Folder Presets")
                        .font(.system(size: 14, weight: .semibold))

                    VStack(spacing: 0) {
                        ForEach(Array(engine.presetFolders.enumerated()), id: \.element.id) { idx, preset in
                            PresetFolderRow(
                                preset: preset,
                                activeDrives: engine.activeExpansionDrives,
                                defaultDrive: engine.selectedDrive,
                                isBusy: engine.activeTransfers.contains { $0.id == "folder:\(preset.localPath)" },
                                onMoveToDrive: { drivePath in
                                    if preset.isICloudSynced {
                                        pendingICloudMove = PendingICloudMove(preset: preset, targetDrivePath: drivePath)
                                    } else {
                                        engine.offloadFolder(localPath: preset.localPath, toDrive: drivePath, presetKind: preset.kind)
                                    }
                                },
                                onMoveToOtherDrive: { extPath, targetDrivePath in
                                    engine.transferFolderBetweenDrives(
                                        localPath: preset.localPath,
                                        fromExternalPath: extPath,
                                        toDrive: targetDrivePath,
                                        displayName: preset.kind.title,
                                        presetKind: preset.kind
                                    )
                                },
                                onMoveBack: { extPath in
                                    engine.restoreFolderToMac(localPath: preset.localPath, externalPath: extPath, displayName: preset.kind.title)
                                },
                                onBoost: {
                                    engine.stageAndOpenAnyPath(preset.localPath, openAfterStage: false)
                                }
                            )
                            if idx < engine.presetFolders.count - 1 {
                                Divider().padding(.leading, 56)
                            }
                        }
                    }
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                    )
                }

                // Custom, Project & App Data Folders Across All Drives
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Text("Offloaded Folders Across Drives")
                            .font(.system(size: 14, weight: .semibold))

                        // Per-drive filter pills
                        if folderDrives.count > 1 {
                            HStack(spacing: 5) {
                                DriveFilterChip(title: "All (\(allCustomFolders.count))", isSelected: driveFilterPath == "ALL") {
                                    driveFilterPath = "ALL"
                                }
                                ForEach(folderDrives, id: \.self) { dp in
                                    let dName = (dp as NSString).lastPathComponent
                                    let cnt = allCustomFolders.filter { $0.drivePath == dp }.count
                                    DriveFilterChip(title: "\(dName) (\(cnt))", isSelected: driveFilterPath == dp) {
                                        driveFilterPath = dp
                                    }
                                }
                            }
                        }

                        Spacer()
                        if allCustomFolders.count > 4 {
                            TextField("Filter folders…", text: $searchText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 185)
                        }
                    }

                    if customFolders.isEmpty {
                        HStack {
                            Spacer()
                            VStack(spacing: 6) {
                                Image(systemName: "folder")
                                    .font(.system(size: 24))
                                    .foregroundStyle(.tertiary)
                                Text(searchText.isEmpty ? "No custom folders moved yet" : "No matching folders")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 24)
                            Spacer()
                        }
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(customFolders.enumerated()), id: \.element.id) { idx, folder in
                                let boosted = engine.stagedFiles.first { $0.coldPath == folder.externalPath || $0.symlinkPath == folder.localPath }
                                let otherDrives = engine.otherActiveDrives(excluding: folder.drivePath)
                                CustomFolderRow(
                                    folder: folder,
                                    boostedRecord: boosted,
                                    otherDrives: otherDrives,
                                    onBoost: {
                                        engine.stageAndOpenAnyPath(folder.localPath, openAfterStage: false)
                                    },
                                    onUnboost: {
                                        if let boosted { engine.offloadStagedFile(boosted, force: true) }
                                    },
                                    onMoveToDrive: { targetDrive in
                                        engine.transferFolderBetweenDrives(
                                            localPath: folder.localPath,
                                            fromExternalPath: folder.externalPath,
                                            toDrive: targetDrive,
                                            displayName: folder.name,
                                            presetKind: folder.presetKind
                                        )
                                    },
                                    onMoveBack: {
                                        engine.restoreFolderToMac(localPath: folder.localPath, externalPath: folder.externalPath, displayName: folder.name)
                                    }
                                )
                                if idx < customFolders.count - 1 {
                                    Divider().padding(.leading, 52)
                                }
                            }
                        }
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                        )
                    }
                }
            }
            .padding(24)
        }
    }
}

private struct DriveFilterChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    (isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05)),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }
}

private struct PresetFolderRow: View {
    let preset: PresetFolderSnapshot
    let activeDrives: [ExternalDrive]
    let defaultDrive: ExternalDrive?
    let isBusy: Bool
    let onMoveToDrive: (String) -> Void
    let onMoveToOtherDrive: (String, String) -> Void
    let onMoveBack: (String) -> Void
    let onBoost: () -> Void

    private var tint: Color { presetTintColor(preset.kind.tintName) }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .frame(width: 34, height: 34)
                Image(systemName: preset.kind.symbolName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(preset.kind.title)
                        .font(.system(size: 13, weight: .semibold))
                    if preset.isICloudSynced {
                        Text("iCloud Synced")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                }
                Text(preset.kind.subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            switch preset.location {
            case .onMac:
                Text(formatByteCount(preset.sizeBytes))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 8)
                if isBusy {
                    ProgressView().controlSize(.small)
                } else if activeDrives.count > 1 {
                    Menu {
                        ForEach(activeDrives) { drive in
                            Button("Move to \(drive.name) (\(formatByteCount(drive.freeBytes)) free)") {
                                onMoveToDrive(drive.mountPath)
                            }
                        }
                    } label: {
                        Text("Move to \(defaultDrive?.name ?? "Drive")")
                    } primaryAction: {
                        if let d = defaultDrive { onMoveToDrive(d.mountPath) }
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .fixedSize()
                } else {
                    Button("Move to Drive") {
                        if let d = defaultDrive { onMoveToDrive(d.mountPath) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(defaultDrive == nil)
                }

            case .onExternalDrive(let driveName, let curDrivePath, let extPath):
                let otherDrives = activeDrives.filter { $0.mountPath != curDrivePath }
                HStack(spacing: 8) {
                    if preset.sizeBytes > 0 {
                        Text(formatByteCount(preset.sizeBytes))
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text("On \(driveName)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.12), in: Capsule())

                    Button("Move Back") {
                        onMoveBack(extPath)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Menu {
                        Button("Boost Temporarily on Mac SSD", action: onBoost)
                        Button("Reveal on \(driveName)") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: extPath)])
                        }
                        if !otherDrives.isEmpty {
                            Divider()
                            Menu("Move to Another Drive") {
                                ForEach(otherDrives) { d in
                                    Button("\(d.name) (\(formatByteCount(d.freeBytes)) free)") {
                                        onMoveToOtherDrive(extPath, d.mountPath)
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

            case .boostedOnSSD(_, let extPath):
                HStack(spacing: 8) {
                    Text("Boosted on SSD")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.12), in: Capsule())
                    Button("Move Back") { onMoveBack(extPath) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

            case .missing:
                Text("Not Found")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct CustomFolderRow: View {
    let folder: ManagedFolder
    let boostedRecord: StagedFileRecord?
    let otherDrives: [ExternalDrive]
    let onBoost: () -> Void
    let onUnboost: () -> Void
    let onMoveToDrive: (String) -> Void
    let onMoveBack: () -> Void

    private var driveBadgeColor: Color {
        let palette: [Color] = [.green, .teal, .indigo, .orange]
        let idx = abs(folder.driveName.hashValue) % palette.count
        return palette[idx]
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: boostedRecord != nil ? "bolt.circle.fill" : "folder.fill")
                .font(.system(size: 20))
                .foregroundStyle(boostedRecord != nil ? .blue : .accentColor)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(folder.name)
                        .font(.system(size: 13, weight: .medium))
                    Text(folder.driveName)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(driveBadgeColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(driveBadgeColor.opacity(0.12), in: Capsule())
                    Text(folder.category)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                Text(folder.localPath.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if folder.estimatedBytes > 0 {
                Text(formatByteCount(folder.estimatedBytes))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if boostedRecord != nil {
                Button("Sync Back") { onUnboost() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else {
                Button("Boost on SSD") { onBoost() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Temporarily load to internal Mac SSD for max speed; auto-syncs back when closed")
            }

            Menu {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.externalPath)])
                }
                if !otherDrives.isEmpty {
                    Menu("Move to Another Drive") {
                        ForEach(otherDrives) { drive in
                            Button("\(drive.name) (\(formatByteCount(drive.freeBytes)) free)") {
                                onMoveToDrive(drive.mountPath)
                            }
                        }
                    }
                }
                Divider()
                Button("Move Permanently Back to Mac", action: onMoveBack)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

// MARK: - Apps View (Multi-Drive Target + Cross-Drive App Migration)

private enum AppFilter: String, CaseIterable {
    case all = "All"
    case onDrive = "On Drive"
    case onMac = "On Mac"
}

private struct AppsView: View {
    @ObservedObject var engine: StageEngine
    @State private var filter: AppFilter = .all
    @State private var driveFilterPath: String = "ALL"
    @State private var searchText: String = ""

    private var appDrives: [String] {
        Array(Set(engine.apps.map(\.drivePath))).sorted()
    }

    private var filteredManagedApps: [ManagedApp] {
        guard filter != .onMac else { return [] }
        var list = engine.apps
        if driveFilterPath != "ALL" {
            list = list.filter { $0.drivePath == driveFilterPath }
        }
        if !searchText.isEmpty {
            list = list.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
        }
        return list
    }

    private var filteredCLIApps: [ManagedCLIApp] {
        guard filter != .onMac else { return [] }
        var list = engine.cliApps
        if driveFilterPath != "ALL" {
            list = list.filter { $0.drivePath == driveFilterPath }
        }
        if !searchText.isEmpty {
            list = list.filter { cli in
                cli.name.localizedCaseInsensitiveContains(searchText)
                    || cli.commands.contains(where: { $0.localizedCaseInsensitiveContains(searchText) })
            }
        }
        return list
    }

    private var filteredMacApps: [InstalledAppInfo] {
        guard filter != .onDrive else { return [] }
        if searchText.isEmpty { return engine.installedMacApps }
        return engine.installedMacApps.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Header
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Applications")
                            .font(.system(size: 22, weight: .bold))
                        Text("Offload apps onto any connected drive. They stay in Applications and Spotlight, loading onto your Mac in seconds.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    TargetDrivePickerButton(engine: engine)
                }

                // Controls Bar
                HStack(spacing: 10) {
                    Picker("", selection: $filter) {
                        ForEach(AppFilter.allCases, id: \.self) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 230)

                    if appDrives.count > 1 && filter != .onMac {
                        DriveFilterChip(title: "All Drives", isSelected: driveFilterPath == "ALL") {
                            driveFilterPath = "ALL"
                        }
                        ForEach(appDrives, id: \.self) { dp in
                            let name = (dp as NSString).lastPathComponent
                            DriveFilterChip(title: name, isSelected: driveFilterPath == dp) {
                                driveFilterPath = dp
                            }
                        }
                    }

                    Spacer()

                    TextField("Search apps…", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 210)
                }

                if !engine.activeTransfers.isEmpty {
                    ActiveTransfersSection(engine: engine)
                }

                if engine.unoptimizedAppCount > 0 && !engine.activeTransfers.contains(where: { $0.id == "optimize-all" }) {
                    OptimizeBanner(count: engine.unoptimizedAppCount) {
                        engine.optimizeAllColdApps()
                    }
                }

                // Offloaded / Managed Apps Section
                if !filteredManagedApps.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Managed on External Drives")
                                .font(.system(size: 14, weight: .semibold))
                            Text("\(filteredManagedApps.count)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Free Idle Space") {
                                engine.offloadAllIdle()
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 12))
                        }

                        VStack(spacing: 0) {
                            ForEach(Array(filteredManagedApps.enumerated()), id: \.element.id) { idx, app in
                                ManagedAppRow(
                                    app: app,
                                    status: engine.statuses[app.appFileName] ?? .offloaded,
                                    needsOptimize: engine.needsArchiveOptimization(app),
                                    otherDrives: engine.otherActiveDrives(excluding: app.drivePath),
                                    engine: engine
                                )
                                if idx < filteredManagedApps.count - 1 {
                                    Divider().padding(.leading, 58)
                                }
                            }
                        }
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                        )
                    }
                }

                // Terminal & CLI Apps Section (Auto-Staged to Mac SSD on Launch)
                if !filteredCLIApps.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Terminal & CLI Apps")
                                .font(.system(size: 14, weight: .semibold))
                            Text("\(filteredCLIApps.count)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            if engine.autoStageCLITools {
                                Text("NVMe Auto-Stage ON")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.blue)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.12), in: Capsule())
                            }
                            if engine.isT3CodeHoldActive {
                                Label("T3 Code Open · Held on SSD", systemImage: "lock.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.indigo)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.indigo.opacity(0.12), in: Capsule())
                            }
                            Spacer()
                            Button("Rescan CLIs") {
                                engine.refreshAndSyncCLIToolsAsync()
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 12))
                        }

                        VStack(spacing: 0) {
                            ForEach(Array(filteredCLIApps.enumerated()), id: \.element.id) { idx, cli in
                                ManagedCLIRow(
                                    cli: cli,
                                    status: engine.cliStatuses[cli.id] ?? .offloaded,
                                    engine: engine
                                )
                                if idx < filteredCLIApps.count - 1 {
                                    Divider().padding(.leading, 58)
                                }
                            }
                        }
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                        )
                    }
                }

                // Movable Mac SSD Apps Section
                if !filteredMacApps.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Installed on Mac SSD")
                                .font(.system(size: 14, weight: .semibold))
                            Text("\(filteredMacApps.count)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            if engine.autoOffloadNewApps {
                                Text("Auto-offload new apps ON")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.12), in: Capsule())
                            }
                            Spacer()
                            if engine.isScanningApps {
                                ProgressView().controlSize(.mini)
                            }
                        }

                        VStack(spacing: 0) {
                            ForEach(Array(filteredMacApps.enumerated()), id: \.element.id) { idx, info in
                                MacInstalledAppRow(
                                    info: info,
                                    activeDrives: engine.activeExpansionDrives,
                                    defaultDrive: engine.selectedDrive,
                                    isBusy: engine.activeTransfers.contains { $0.id == "newapp:\(info.appFileName)" }
                                ) { targetDrivePath in
                                    engine.moveNewAppToDrive(info, toDrive: targetDrivePath, includeDataDirs: true)
                                }
                                if idx < filteredMacApps.count - 1 {
                                    Divider().padding(.leading, 58)
                                }
                            }
                        }
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                        )
                    }
                }
            }
            .padding(24)
        }
    }
}

private struct ManagedAppRow: View {
    let app: ManagedApp
    let status: AppLiveStatus
    let needsOptimize: Bool
    let otherDrives: [ExternalDrive]
    @ObservedObject var engine: StageEngine

    private var badgeColor: Color {
        switch status {
        case .offloaded: return .green
        case .staging, .offloading: return .orange
        case .activeOnNVMe: return .blue
        case .heldByHost: return .indigo
        case .waitingGrace: return .orange
        case .pinnedOnNVMe: return .purple
        case .error: return .red
        }
    }

    private func appIcon() -> NSImage {
        if FileManager.default.fileExists(atPath: app.activeAppPath) {
            return NSWorkspace.shared.icon(forFile: app.activeAppPath)
        }
        let stub = "\(engine.stubsDir)/\(app.appFileName)"
        if FileManager.default.fileExists(atPath: stub) {
            return NSWorkspace.shared.icon(forFile: stub)
        }
        return NSWorkspace.shared.icon(forFile: app.coldAppPath)
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: appIcon())
                .resizable()
                .frame(width: 34, height: 34)
                .cornerRadius(8)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.system(size: 13.5, weight: .medium))
                    if !needsOptimize {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .help("Packed as fast sequential archive")
                    }
                }
                HStack(spacing: 6) {
                    Text(formatByteCount(app.estimatedBytes))
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(app.driveName)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    if !app.dataDirs.isEmpty {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text("\(app.dataDirs.count) data \(app.dataDirs.count == 1 ? "folder" : "folders")")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .help(app.dataDirs.map { "\($0.label): \($0.symlinkPath)" }.joined(separator: "\n"))
                    }
                }
            }

            Spacer()

            Text(status.label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(badgeColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(badgeColor.opacity(0.11), in: Capsule())

            if status.isBusy {
                Button("Cancel") {
                    engine.cancelTransfer(key: app.appFileName)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button("Open") {
                    engine.stageAndLaunch(appFileName: app.appFileName)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Menu {
                    Button(app.pinnedToNVMe ? "Unpin (Allow Auto-Offload)" : "Keep Pinned on Mac SSD") {
                        engine.togglePin(appFileName: app.appFileName)
                    }
                    if case .activeOnNVMe = status {
                        Button("Free Mac Space Now") {
                            engine.offloadApp(appFileName: app.appFileName)
                        }
                    }
                    Button("Move New App Data to Drive") {
                        engine.adoptNewDataForApp(appFileName: app.appFileName)
                    }
                    Button("Reveal on \(app.driveName)") {
                        let aar = engine.archivePath(for: app.coldAppPath)
                        let target = FileManager.default.fileExists(atPath: aar) ? aar : app.coldAppPath
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: target)])
                    }
                    if !otherDrives.isEmpty {
                        Divider()
                        Menu("Move to Another Drive") {
                            ForEach(otherDrives) { drive in
                                Button("\(drive.name) (\(formatByteCount(drive.freeBytes)) free)") {
                                    engine.transferAppBetweenDrives(app, toDrive: drive.mountPath)
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Move Permanently Back to Mac") {
                        engine.restoreAppToMac(app)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

private struct ManagedCLIRow: View {
    let cli: ManagedCLIApp
    let status: AppLiveStatus
    @ObservedObject var engine: StageEngine

    private var badgeColor: Color {
        switch status {
        case .offloaded: return .green
        case .staging, .offloading: return .orange
        case .activeOnNVMe: return .blue
        case .heldByHost: return .indigo
        case .waitingGrace: return .orange
        case .pinnedOnNVMe: return .purple
        case .error: return .red
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
                    .frame(width: 34, height: 34)
                Image(systemName: "terminal.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(cli.name)
                        .font(.system(size: 13.5, weight: .medium))
                    ForEach(cli.commands.prefix(3), id: \.self) { cmd in
                        Text(cmd)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                    if cli.commands.count > 3 {
                        Text("+\(cli.commands.count - 3)")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                }
                HStack(spacing: 6) {
                    if cli.estimatedBytes > 0 {
                        Text(formatByteCount(cli.estimatedBytes))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("·").foregroundStyle(.tertiary)
                    }
                    Text(cli.driveName)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    if !cli.dataDirs.isEmpty {
                        Text("·").foregroundStyle(.tertiary)
                        Text("\(cli.dataDirs.count) data \(cli.dataDirs.count == 1 ? "folder" : "folders")")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .help(cli.dataDirs.map { "\($0.label): \($0.symlinkPath)" }.joined(separator: "\n"))
                    }
                }
            }

            Spacer()

            Text(status.label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(badgeColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(badgeColor.opacity(0.11), in: Capsule())

            if status.isBusy {
                Button("Cancel") {
                    engine.cancelTransfer(key: "cli:\(cli.id)")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Menu {
                    Button(cli.pinnedToNVMe ? "Unpin (Allow Auto-Offload)" : "Keep Pinned on Mac SSD") {
                        engine.togglePinCLI(cliId: cli.id)
                    }
                    if case .activeOnNVMe = status {
                        Button(engine.isT3CodeHoldActive ? "Free Mac Space Now (Override Hold)" : "Free Mac Space Now") {
                            engine.offloadCLI(cliId: cli.id, force: engine.isT3CodeHoldActive)
                        }
                    } else if case .heldByHost = status {
                        Button("Free Mac Space Now (Override Hold)") {
                            engine.offloadCLI(cliId: cli.id, force: true)
                        }
                    } else if case .offloaded = status {
                        Button("Load to Mac SSD Now") {
                            engine.stageCLISync(cliId: cli.id, requestedTarget: nil, invokedAs: nil, callerPid: nil, onProgress: nil) { _, _ in }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

private struct MacInstalledAppRow: View {
    let info: InstalledAppInfo
    let activeDrives: [ExternalDrive]
    let defaultDrive: ExternalDrive?
    let isBusy: Bool
    let onMove: (String) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: info.path))
                .resizable()
                .frame(width: 34, height: 34)
                .cornerRadius(8)

            VStack(alignment: .leading, spacing: 2) {
                Text(info.name)
                    .font(.system(size: 13.5, weight: .medium))
                HStack(spacing: 6) {
                    Text(formatByteCount(info.totalBytes))
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                    if !info.detectedDataDirs.isEmpty {
                        let count = info.detectedDataDirs.count
                        let dataLabel = info.detectedDataBytes > 0
                            ? "· +\(formatByteCount(info.detectedDataBytes)) data (\(count))"
                            : "· includes app data (\(count))"
                        let tooltip = info.detectedDataDirs.map { dd in
                            let home = FileManager.default.homeDirectoryForCurrentUser.path
                            let pretty = dd.path.hasPrefix(home) ? "~" + dd.path.dropFirst(home.count) : dd.path
                            return "\(dd.category): \(pretty) (\(formatByteCount(dd.sizeBytes)))"
                        }.joined(separator: "\n")
                        Text(dataLabel)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .help("App bundle: \(formatByteCount(info.sizeBytes))\n\(tooltip)")
                    }
                }
            }

            Spacer()

            if isBusy {
                ProgressView().controlSize(.small)
            } else if activeDrives.count > 1 {
                Menu {
                    ForEach(activeDrives) { drive in
                        Button("Move to \(drive.name) (\(formatByteCount(drive.freeBytes)) free)") {
                            onMove(drive.mountPath)
                        }
                    }
                } label: {
                    Text("Move to \(defaultDrive?.name ?? "Drive")")
                } primaryAction: {
                    if let d = defaultDrive { onMove(d.mountPath) }
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .fixedSize()
            } else {
                Button("Move to \(defaultDrive?.name ?? "Drive")") {
                    if let d = defaultDrive { onMove(d.mountPath) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(defaultDrive == nil)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

// MARK: - Drives & Settings View (Multi-Drive Pool Management)

private struct DrivesSettingsView: View {
    @ObservedObject var engine: StageEngine

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Drives & Settings")
                        .font(.system(size: 22, weight: .bold))
                    Text("Manage your multi-drive expansion pool, benchmark drive speeds, and customize AppStage.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }

                // Connected Drives Pool
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Connected External Drives")
                            .font(.system(size: 14, weight: .semibold))
                        Text("\(engine.activeExpansionDrives.count) of \(engine.externalDrives.count) in expansion pool")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Refresh") { engine.refreshAllAsync() }
                            .buttonStyle(.link)
                            .font(.system(size: 12))
                    }

                    if engine.externalDrives.isEmpty {
                        HStack(spacing: 12) {
                            Image(systemName: "externaldrive.badge.questionmark")
                                .font(.system(size: 24))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("No external drives detected")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("Connect any USB drive, external SSD, or SD card formatted for macOS (APFS / ExFAT / HFS+).")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(16)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        ForEach(engine.externalDrives) { drive in
                            let isEnabled = engine.isDriveEnabled(drive)
                            let isDefault = engine.selectedDrive?.mountPath == drive.mountPath && isEnabled
                            let speed = engine.speedResults[drive.mountPath]
                            let isTesting = engine.testingDrivePath == drive.mountPath
                            let aCount = engine.appCount(onDrive: drive.mountPath)
                            let fCount = engine.folderCount(onDrive: drive.mountPath)

                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 12) {
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: drive.mountPath))
                                        .resizable()
                                        .frame(width: 34, height: 34)
                                        .opacity(isEnabled ? 1.0 : 0.45)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(drive.name)
                                                .font(.system(size: 14, weight: .semibold))
                                            if isDefault {
                                                Text(engine.placementPolicy == .autoMostFree ? "Auto Target" : "Default")
                                                    .font(.system(size: 10.5, weight: .semibold))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 1.5)
                                                    .background(Color.accentColor, in: Capsule())
                                            }
                                            if !isEnabled {
                                                Text("Excluded")
                                                    .font(.system(size: 10, weight: .medium))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 1.5)
                                                    .background(Color.primary.opacity(0.07), in: Capsule())
                                            }
                                        }
                                        Text("\(drive.mountPath) · \(drive.protocolHint) · \(aCount) apps, \(fCount) folders")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer()

                                    if isTesting {
                                        HStack(spacing: 6) {
                                            ProgressView().controlSize(.small)
                                            Text("Testing…")
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(.secondary)
                                        }
                                    } else {
                                        Button("Speed Test") {
                                            engine.runDriveSpeedTest(drive.mountPath)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }

                                    if isEnabled && !isDefault {
                                        Button("Set Default") {
                                            engine.setDefaultDrive(drive.mountPath)
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                    }

                                    Menu {
                                        Button("Reveal in Finder") {
                                            NSWorkspace.shared.open(URL(fileURLWithPath: drive.mountPath))
                                        }
                                        Button(isEnabled ? "Exclude from Expansion Pool" : "Include in Expansion Pool") {
                                            engine.toggleDriveEnabled(drive)
                                        }
                                        Divider()
                                        Button("Eject Safely") {
                                            engine.safelyEjectDrive(drive)
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                            .font(.system(size: 15))
                                            .foregroundStyle(.secondary)
                                    }
                                    .menuStyle(.borderlessButton)
                                    .fixedSize()
                                }

                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.primary.opacity(0.08))
                                        Capsule()
                                            .fill((isEnabled ? Color.green : Color.secondary).gradient)
                                            .frame(width: max(6, geo.size.width * drive.usedFraction))
                                    }
                                }
                                .frame(height: 7)

                                HStack {
                                    Text("\(formatByteCount(drive.usedBytes)) used · \(formatByteCount(drive.freeBytes)) available of \(formatByteCount(drive.totalBytes))")
                                        .font(.system(size: 11.5).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if let speed {
                                        Text(String(format: "Read %.0f MB/s · Write %.0f MB/s", speed.readMBPerSec, speed.writeMBPerSec))
                                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                            .foregroundStyle(.blue)
                                    }
                                }
                            }
                            .padding(14)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(isDefault ? Color.accentColor.opacity(0.4) : Color.primary.opacity(0.07), lineWidth: 1)
                            )
                        }
                    }

                    // Remembered Disconnected Drives
                    if !engine.disconnectedKnownDrives.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Disconnected Drives")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)

                            ForEach(engine.disconnectedKnownDrives) { offline in
                                HStack(spacing: 10) {
                                    Image(systemName: "externaldrive.badge.minus")
                                        .font(.system(size: 18))
                                        .foregroundStyle(.tertiary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(offline.name)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(.secondary)
                                        Text("\(offline.mountPath) · \(formatByteCount(offline.totalBytes)) · Not connected")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.tertiary)
                                    }
                                    Spacer()
                                    Button("Forget") {
                                        engine.forgetDisconnectedDrive(offline)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .padding(12)
                                .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                        }
                    }
                }

                // Preferences Card
                VStack(alignment: .leading, spacing: 10) {
                    Text("Preferences")
                        .font(.system(size: 14, weight: .semibold))

                    VStack(spacing: 0) {
                        SettingsRow(
                            title: "Multi-Drive Placement",
                            subtitle: engine.placementPolicy.subtitle
                        ) {
                            Picker("", selection: Binding(
                                get: { engine.placementPolicy },
                                set: { engine.setPlacementPolicy($0) }
                            )) {
                                ForEach(DrivePlacementPolicy.allCases) { p in
                                    Text(p.title).tag(p)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 185)
                        }
                        Divider().padding(.leading, 14)

                        SettingsRow(
                            title: "Start AppStage at Login",
                            subtitle: "Keeps offloaded apps launching automatically when you restart your Mac"
                        ) {
                            Toggle("", isOn: Binding(
                                get: { engine.launchAtLogin },
                                set: { engine.setLaunchAtLogin($0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                        }
                        Divider().padding(.leading, 14)

                        SettingsRow(
                            title: "Auto-Free Space After Quitting App",
                            subtitle: "Delay before moving a closed app back to its external drive"
                        ) {
                            Picker("", selection: Binding(
                                get: { engine.defaultGraceSeconds },
                                set: {
                                    engine.defaultGraceSeconds = $0
                                    engine.saveConfig()
                                }
                            )) {
                                Text("5 seconds").tag(5)
                                Text("15 seconds").tag(15)
                                Text("1 minute").tag(60)
                                Text("5 minutes").tag(300)
                            }
                            .labelsHidden()
                            .frame(width: 130)
                        }
                        Divider().padding(.leading, 14)

                        SettingsRow(
                            title: "Fast Archive Compression",
                            subtitle: engine.compressionMode.subtitle
                        ) {
                            Picker("", selection: Binding(
                                get: { engine.compressionMode },
                                set: {
                                    engine.compressionMode = $0
                                    engine.saveConfig()
                                }
                            )) {
                                ForEach(CompressionMode.allCases) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 165)
                        }
                        Divider().padding(.leading, 14)

                        SettingsRow(
                            title: "Auto-Stage Terminal & CLI Tools to Mac SSD",
                            subtitle: "Intercepts CLI tools stored on external drives (claude, codex, kimi, jcode, cursor-agent, etc.) and runs them from NVMe"
                        ) {
                            Toggle("", isOn: Binding(
                                get: { engine.autoStageCLITools },
                                set: { engine.setAutoStageCLITools($0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                        }
                        Divider().padding(.leading, 14)

                        SettingsRow(
                            title: "Keep CLI & Agent Tools on Mac SSD While T3 Code is Open",
                            subtitle: "Prevents Claude Code, Codex, OpenCode, Grok, Cursor Agent, Copilot, ZCode, and other CLI tools from offloading back to external drives until T3 Code quits"
                        ) {
                            Toggle("", isOn: Binding(
                                get: { engine.keepToolsOnSSDWhileT3CodeOpen },
                                set: { engine.setKeepToolsOnSSDWhileT3CodeOpen($0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                        }
                        Divider().padding(.leading, 14)

                        SettingsRow(
                            title: "Auto-Free CLI Tools After Idle",
                            subtitle: "Delay after terminal tools exit before syncing data back to external drive"
                        ) {
                            Picker("", selection: Binding(
                                get: { engine.cliGraceSeconds },
                                set: {
                                    engine.cliGraceSeconds = $0
                                    engine.saveConfig()
                                }
                            )) {
                                Text("15 seconds").tag(15)
                                Text("1 minute").tag(60)
                                Text("3 minutes").tag(180)
                                Text("5 minutes").tag(300)
                                Text("15 minutes").tag(900)
                            }
                            .labelsHidden()
                            .frame(width: 130)
                        }
                        Divider().padding(.leading, 14)

                        SettingsRow(
                            title: "Auto-Offload Newly Installed Apps",
                            subtitle: "Watches /Applications live and automatically moves newly installed apps and their data to your target drive"
                        ) {
                            Toggle("", isOn: Binding(
                                get: { engine.autoOffloadNewApps },
                                set: { engine.setAutoOffloadNewApps($0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                        }
                        Divider().padding(.leading, 14)

                        SettingsRow(
                            title: "Skip Disposable App Caches",
                            subtitle: "Excludes browser/Electron caches (rebuilt automatically) for much faster app launches"
                        ) {
                            Toggle("", isOn: Binding(
                                get: { engine.excludeDisposableCaches },
                                set: {
                                    engine.excludeDisposableCaches = $0
                                    engine.saveConfig()
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                        }
                    }
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                    )
                }

                // Diagnostics & Finder Integration
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Finder & Terminal Integration")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("Right-click any file on any external drive → Services → Open on Mac SSD (AppStage), or run `nvme-open <path>`.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open Log File") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: engine.logPath))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(14)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                )
            }
            .padding(24)
        }
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            control()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

// MARK: - Shared Reusable Banners

private struct ActiveTransfersSection: View {
    @ObservedObject var engine: StageEngine

    var body: some View {
        VStack(spacing: 8) {
            ForEach(engine.activeTransfers) { transfer in
                HStack(spacing: 12) {
                    if let p = transfer.iconPath, FileManager.default.fileExists(atPath: p) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: p))
                            .resizable()
                            .frame(width: 30, height: 30)
                            .cornerRadius(7)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 24))
                            .foregroundStyle(Color.accentColor)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(transfer.title)
                                .font(.system(size: 12.5, weight: .semibold))
                            Spacer()
                            if !transfer.detail.isEmpty {
                                Text(transfer.detail)
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let prog = transfer.progress {
                            ProgressView(value: min(max(prog, 0), 1))
                                .progressViewStyle(.linear)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                        }
                    }

                    if transfer.isCancellable {
                        Button("Cancel") {
                            engine.cancelTransfer(key: transfer.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(12)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 1)
                )
            }
        }
    }
}

private struct OptimizeBanner: View {
    let count: Int
    let onOptimize: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "bolt.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(count) \(count == 1 ? "app" : "apps") can be optimized for instant sequential loading")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("Packs multi-file bundles into single-file archives so launches stay at full drive speed (up to 30× faster).")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Optimize All", action: onOptimize)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(13)
        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.25), lineWidth: 1)
        )
    }
}
