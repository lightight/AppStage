import AppKit
import SwiftUI

final class HUDState: ObservableObject {
    @Published var title: String = ""
    @Published var subtitle: String = ""
    @Published var detail: String = ""
    @Published var progress: Double? = nil
    @Published var icon: NSImage? = nil
    @Published var isVisible: Bool = false
    @Published var onCancel: (() -> Void)? = nil
}

struct HUDView: View {
    @ObservedObject var state: HUDState

    var body: some View {
        HStack(spacing: 14) {
            if let icon = state.icon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 44, height: 44)
                    .cornerRadius(10)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: 44, height: 44)
                    Image(systemName: "externaldrive.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center) {
                    Text(state.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    if let cancel = state.onCancel {
                        Button("Cancel") {
                            cancel()
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    }
                }

                Text(state.subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if let prog = state.progress {
                    ProgressView(value: min(max(prog, 0.0), 1.0))
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }

                if !state.detail.isEmpty {
                    Text(state.detail)
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(width: 348)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
    }
}

@MainActor
final class HUDWindowController {
    static let shared = HUDWindowController()
    private let state = HUDState()
    private var panel: NSPanel?

    func show(title: String, subtitle: String, iconPath: String?, onCancel: (() -> Void)? = nil) {
        state.title = title
        state.subtitle = subtitle
        state.detail = ""
        state.progress = nil
        state.onCancel = onCancel
        if let p = iconPath, FileManager.default.fileExists(atPath: p) {
            state.icon = NSWorkspace.shared.icon(forFile: p)
        } else {
            state.icon = nil
        }
        state.isVisible = true

        if panel == nil {
            let hosting = NSHostingView(rootView: HUDView(state: state))
            hosting.frame = NSRect(x: 0, y: 0, width: 348, height: 96)

            let p = NSPanel(
                contentRect: hosting.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
            p.ignoresMouseEvents = false
            p.contentView = hosting
            panel = p
        }

        if let p = panel, let screen = NSScreen.main {
            let sf = screen.visibleFrame
            let x = sf.midX - p.frame.width / 2
            let y = sf.maxY - p.frame.height - 28
            p.setFrameOrigin(NSPoint(x: x, y: y))
            p.orderFrontRegardless()
        }
    }

    func update(subtitle: String? = nil, detail: String? = nil, progress: Double? = nil) {
        if let subtitle { state.subtitle = subtitle }
        if let detail { state.detail = detail }
        state.progress = progress
    }

    func hide() {
        state.isVisible = false
        state.onCancel = nil
        panel?.orderOut(nil)
    }
}
