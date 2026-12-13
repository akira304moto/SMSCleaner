# <img src="Resources/readme_icon.png" width="36" align="absmiddle" alt="SMSCleaner"> SMSCleaner

English | [中文](README_ZH.md)

A native AppKit utility for macOS 14+ that lets you instantly search your local Apple Messages database (`~/Library/Messages/chat.db`) and batch-move unwanted SMS/verification codes into the system **Recently Deleted** folder. Builds with Command Line Tools alone and has zero third-party dependencies.

## How It Works

- On macOS 14 and later, Messages tracks **Recently Deleted** items in the `chat_recoverable_message_join` table of `chat.db`.
- Deleting messages inserts rows into `chat_recoverable_message_join` (with `ck_sync_state = 0` for pending iCloud sync) and unlinks them from `chat_message_join`, matching Messages.app behavior rather than permanently erasing rows. You can also restore items from the **Deleted** tab.
- **Backup chat.db** and **Restart Messages** are explicit standalone buttons—deletion never forces an automatic restart or silently overwrites backups.

## Features

- **Instant Multi-Scope Search**:
  - Filter across **All Fields**, **Content Only**, **Chat Only**, or **Sender Only**; leave the search bar empty to browse all messages. Debounced input avoids triggering during IME composition.
  - Supports **Simplified/Traditional Chinese matching** (including mixed Simplified/Traditional text) and uses a zero-copy parser to decode `attributedBody` blobs while preserving attachment-only messages.
- **One-Click Sender Category Filters**:
  - Multi-select filter pills for **106** (Chinese service/OTP gateways), **95** (banks/support hotlines), **Carrier** (`10086`/`10010`/`10000`/`10001`/`10011`), **+86**, **Intl** (international numbers), **Email**, and **Non-Num** (alphanumeric/brand senders).
- **Three-Tab Workflow**:
  - **Pending**: Active search results ready to keep or move to Recently Deleted.
  - **Kept**: Protected messages tracked persistently by `guid`, hidden from Pending and blocked from batch deletion (must unkeep first).
  - **Deleted**: Messages currently in `chat_recoverable_message_join`, with one-click restore.
- **Fast, Safe Interaction**:
  - **Spacebar Quick Preview**: Press `Space` to open a non-activating floating popover showing the full message; navigate with arrow keys and dismiss with `Space` or `Esc`.
  - **Sortable Columns**: Click **Chat**, **Sender**, or **Message** to cycle ascending → descending → default (newest first); **Date** cycles ascending → default, while preserving selection.
  - **Full Undo / Redo**: Keep, unkeep, delete, and restore actions all support `⌘Z` / `⇧⌘Z` (up to 50 steps) with non-blocking background database writes.
  - **Progress Export & Import**: Save your kept list to `~/Downloads/SMSCleaner-progress-YYYYMMDD-HHMMSS-SSS.plist` and load/merge it anytime. Both `.app` and CLI builds share the `local.smscleaner.shared` preferences domain.
  - **Online Database Backup**: Uses SQLite's Online Backup API (`sqlite3_backup_init`) to write a consistent standalone `chat.db` snapshot into `~/Downloads/chat.db-backup-<timestamp>`.
  - **Auto-Refresh on External Changes**: Automatically detects `chat.db` and `-wal` timestamp/size changes when you switch back to the app.

## Requirements & Permissions

- **OS**: macOS 14.0 or later (requires `chat_recoverable_message_join`)
- **Build environment**: Xcode Command Line Tools (`xcode-select --install`) only
- **Full Disk Access**:
  - Required to read and write `~/Library/Messages/chat.db`.
  - When permission is missing on launch (or revoked), SMSCleaner displays an in-app **Full Disk Access Guide** with one-click buttons to **Open System Settings**, **Reveal in Finder**, or **Relaunch App** (also accessible anytime from the app menu). Once granted, it automatically detects access and enters the main interface.
  - Go to **System Settings → Privacy & Security → Full Disk Access**, click `+`, add `build/SMSCleaner.app` (or your terminal app if running the CLI binary), and return to the window or relaunch.
  - Note: `build.sh` uses ad-hoc code signing (`codesign --sign -`), so rebuilding `build/SMSCleaner.app` changes its signature hash and may require toggling/re-adding it in Full Disk Access.

## Build & Run

```bash
./build.sh
open build/SMSCleaner.app
```

Or compile and run directly as a standalone binary:

```bash
swiftc -O Sources/*.swift -o smsgui -framework Cocoa
./smsgui
```

## Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌘ F` | Focus search field |
| `Space` | Toggle full message preview |
| `Esc` | Close preview / clear search field |
| `⌫` or `⌘ ⌫` | Move selected Pending messages to Recently Deleted |
| `⌘ E` | Keep / Unkeep / Restore selected (context-aware by tab) |
| `⌥ ⌘ A` | Select all visible results |
| `⌘ Z` / `⇧ ⌘ Z` | Undo / Redo |

## Recommended Workflow

1. Grant Full Disk Access and launch `build/SMSCleaner.app`.
2. Click **Backup chat.db** to save a consistent snapshot of your Messages database to Downloads.
3. Filter target messages by keyword or sender category, and press `⌘E` on anything you want to protect.
4. Select unwanted messages and press `⌫` to move them to Recently Deleted (batches under ~90 messages are recommended to avoid iCloud sync throttling; batches over 100 prompt with a reminder).
5. Click **Restart Messages** when finished so macOS reloads the database and syncs deletions to iCloud.

## Project Structure

```text
SMSCleaner/
├── Sources/
│   ├── L10n.swift              # Bilingual localization helper
│   ├── Models.swift            # Message model, sender classifier & preferences
│   ├── TypedStreamParser.swift # Zero-copy attributedBody decoder
│   ├── ChatDatabase.swift      # SQLite engine, transactions & online backup
│   ├── SystemActions.swift     # Messages / imagent control & System Settings / relaunch helpers
│   ├── Views.swift             # Custom AppKit views
│   ├── PermissionGuideView.swift # Full Disk Access onboarding guide view
│   ├── PreviewController.swift # Floating quick preview panel
│   ├── AppDelegate.swift       # Main window controller & undo/redo stack
│   └── main.swift              # Entry point
├── Resources/
│   ├── AppIcon.icns            # macOS app icon
│   ├── AppIcon.png             # High-resolution icon preview
│   └── readme_icon.png         # README header icon
├── Tools/
│   └── icon.swift              # Programmatic CoreGraphics fallback icon generator
├── build.sh                    # Build, packaging & ad-hoc signing script
├── LICENSE                     # GNU GPL v3.0
├── README.md                   # English README
└── README_ZH.md                # Chinese documentation
```

## License

This project is licensed under the [GNU General Public License v3.0](LICENSE).

## Support

If you find this project helpful, feel free to support development on [Buy Me a Coffee](https://buymeacoffee.com/akira304moto).
