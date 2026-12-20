# AppStage

**Seamlessly expand your Mac's storage using any external SSD, hard drive, or SD card.**

AppStage is a native macOS SwiftUI app that lets you pool one or more external drives to "add" storage to your Mac — offloading **Applications**, **Downloads**, **Documents**, **Pictures**, **Movies**, **Music**, **Desktop**, or **any custom folder** onto external storage while keeping everything fast and right where macOS expects it.

![AppStage Storage Overview](docs/screenshot.png)

---

## Features

- **Multi-Drive Storage Pool** — Connect multiple USB drives, external SSDs, or SD cards at once. View combined storage capacity, set a default destination or **Auto (Most Free Space)** placement, filter items per drive, and migrate folders or apps directly between drives.
- **One-Click Mac Folder Presets** — Move `Downloads`, `Documents`, `Pictures`, `Movies`, `Music`, `Desktop`, or `Projects` onto an external drive (and move them back anytime). Safely handles macOS `deny delete` ACLs and warns if iCloud Desktop & Documents sync is active.
- **Custom Folders & Drag-and-Drop** — Pick or drag & drop any folder onto AppStage to offload it seamlessly while keeping a transparent link in its original Mac path.
- **Smart App Offloading with Fast Sequential Launches** — Offloaded apps keep their real icons in `/Applications`, Spotlight, Launchpad, and the Dock via lightweight native launcher stubs (`AppStageStub`). When opened, AppStage streams a compressed single-file Apple Archive (`.aar`, LZFSE/LZ4 with `F_RDAHEAD`) directly onto your Mac's internal SSD in seconds, then automatically packs changes back and reclaims SSD space after you quit.
- **Temporary SSD Boost for Any File or Folder** — Temporarily stage any offloaded folder or external file onto your Mac's internal NVMe SSD for full native speed via the UI, **Finder Services → Open on Mac SSD (AppStage)**, drag-and-drop, or the `nvme-open` CLI — edits sync back automatically when closed.
- **Built-in Drive Speed Test & Safe Eject** — Benchmark uncached sequential read/write speeds per drive and safely eject without interrupting running offloaded apps.
- **Native & Lightweight** — Zero external runtime dependencies, built purely with SwiftUI, AppKit, and macOS's built-in Apple Archive (`aa`) engine.

---

## How Fast App Staging Works

Mechanical USB HDDs and SD cards are fast at **sequential single-file reads** (often 100+ MB/s) but slow at **thousands of tiny random reads** (often < 2 MB/s for Electron/Chromium apps).

When AppStage offloads an app and its `Application Support` data:
1. Packs the bundle & data into a single contiguous compressed `.aar` file (`aa archive -a lzfse -b 4m -t 8`), skipping disposable caches (`Cache`, `Code Cache`, `GPUCache`, `Crashpad`, etc.).
2. Replaces `/Applications/<App>.app` with a tiny signed native stub carrying the app's real icon.
3. On launch, streams the `.aar` sequentially (`F_RDAHEAD` + 4 MB chunks) directly into `aa extract -t 8` onto your internal NVMe SSD — keeping launches pinned at full sequential drive speed (typically 2–8 seconds even for multi-GB apps).
4. After you quit the app, packs updated data back to the external drive, restores the stub, and frees your internal Mac SSD space.

---

## Install

### Download Pre-built App
Download the latest `AppStage-macOS.zip` from [Releases](../../releases), unzip, and drag `AppStage.app` to `/Applications`.

*(Because the app is ad-hoc signed, if macOS Gatekeeper prompts on first launch, run `xattr -cr /Applications/AppStage.app` or Right-Click → Open.)*

### Build from Source

Requires **macOS 14 (Sonoma) or later** and Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/lightight/AppStage.git
cd AppStage
./build.sh
open /Applications/AppStage.app
```

Optional CLI install (`appstage` & `nvme-open`):
```bash
mkdir -p ~/.local/bin
cp cli/nvme-open ~/.local/bin/nvme-open
chmod +x ~/.local/bin/nvme-open
ln -sf ~/.local/bin/nvme-open ~/.local/bin/appstage
```

---

## CLI Usage

```bash
appstage                                  # Open the AppStage window
nvme-open /Volumes/MyDrive/project        # Boost file/folder to Mac SSD, open, auto-sync on close
nvme-open --stage-only ~/Projects/myrepo  # Temporarily boost an offloaded folder onto Mac SSD
nvme-open --offload-all                   # Sync & offload all idle apps and boosted files now
```

---

## Architecture

```
Sources/
├── AppStage/
│   ├── AppStageApp.swift       # App lifecycle, MenuBarExtra, main window, Finder Services
│   ├── MainWindowView.swift    # Overview, Folders, Apps, and Drives & Settings views
│   ├── MenuBarView.swift       # Minimal menu bar popover
│   ├── HUDWindow.swift         # Floating translucent launch progress HUD
│   ├── StageEngine.swift       # App/folder offload, staging, cross-drive moves, Unix socket server
│   ├── ArchiveTransfer.swift   # Streaming F_RDAHEAD .aar extract/pack, rsync, native Swift stub builder
│   ├── DriveManager.swift      # Multi-drive discovery, storage stats, iCloud detection, speed test
│   └── Models.swift            # Codable config, drive pool, preset folders, and live state models
└── AppStageStub/
    └── main.swift              # Lightweight native launcher stub placed in /Applications
cli/
└── nvme-open                   # Optional terminal helper
build.sh                        # Compiles both targets, generates AppIcon.icns, installs & signs bundle
```

---

## License

[MIT](LICENSE)
