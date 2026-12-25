import AppKit
import Foundation
import SwiftUI

extension AppDelegate {
    /// Creates the lightweight native `NSWindow` shell once on launch without constructing
    /// the SwiftUI `NSHostingController` synchronously, so the first window frame paints
    /// immediately before `attachMainWindowContentIfNeeded()` mounts `MainWindow`.
    @MainActor
    func ensureMainWindow() -> NSWindow {
        if let existing = mainWindow { return existing }
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: DS.Size.windowMin),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier(Self.mainWindowID)
        window.title = Self.mainWindowTitle
        window.toolbarStyle = .unifiedCompact
        window.backgroundColor = NSColor(DS.Color.window)
        window.minSize = DS.Size.windowMin
        window.isReleasedWhenClosed = false
        window.center()
        mainWindow = window
        isMainWindowContentAttached = false
        return window
    }

    /// Attaches the SwiftUI `MainWindow` root view after the native window shell has
    /// ordered front, preserving the window frame to prevent any visual jump.
    @MainActor
    func attachMainWindowContentIfNeeded() {
        guard let window = mainWindow, !isMainWindowContentAttached else { return }
        isMainWindowContentAttached = true
        let savedFrame = window.frame
        let hosting = NSHostingController(rootView: MainWindow(controller: controller))
        window.contentViewController = hosting
        window.setFrame(savedFrame, display: true)
    }

    /// Raises or creates the Settings window on demand (never constructed during cold launch).
    @MainActor
    static func showSettingsWindow() {
        guard let delegate = AppDelegate.current else { return }
        if let existing = delegate.settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let rootView = SettingsWindow(
            controller: delegate.controller,
            hostMinimumWidth: DS.Size.settingsWindowMinWidth
        )
        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unifiedCompact
        window.minSize = NSSize(
            width: DS.Size.settingsWindowMinWidth,
            height: DS.Size.settingsWindowMinHeight
        )
        window.setContentSize(NSSize(
            width: DS.Size.settingsWindowWidth,
            height: DS.Size.settingsWindowMinHeight
        ))
        window.isReleasedWhenClosed = false
        window.center()
        delegate.settingsWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Installs the native macOS menu bar after the first frame commits (Stage 0).
    @MainActor
    func installMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: Self.mainWindowTitle)
        appMenu.addItem(withTitle: "About \(Self.mainWindowTitle)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsMenuAction(_:)), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        let dictItem = NSMenuItem(title: "Reveal Dictionary File", action: #selector(revealDictionaryMenuAction(_:)), keyEquivalent: "")
        dictItem.target = self
        appMenu.addItem(dictItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Hide \(Self.mainWindowTitle)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit \(Self.mainWindowTitle)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File menu (Meeting shortcut ⌘⇧R + Close Window ⌘W)
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let meetingItem = NSMenuItem(title: "Record Meeting", action: #selector(toggleMeetingRecordingMenuAction(_:)), keyEquivalent: "r")
        meetingItem.keyEquivalentModifierMask = [.command, .shift]
        meetingItem.target = self
        fileMenu.addItem(meetingItem)
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit menu (standard copy/paste/select-all for text fields)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func openSettingsMenuAction(_ sender: Any?) {
        Self.showSettingsWindow()
    }

    @objc private func revealDictionaryMenuAction(_ sender: Any?) {
        NSWorkspace.shared.activateFileViewerSelecting([DictionaryStore.fileURL])
    }

    @objc private func toggleMeetingRecordingMenuAction(_ sender: Any?) {
        Task { @MainActor in
            let meetings = self.meetings
            if meetings.isRecording {
                await meetings.stop()
            } else {
                await meetings.startAdHoc()
            }
        }
    }
}

/// Standalone Gate 3 benchmark (`--benchmark-file-index`) that measures incremental
/// `FileIndexStore.replaceRoot` wall time and SQLite+WAL+SHM byte delta on an isolated
/// 2,000-file fixture root without touching any user store.
enum FileIndexGateBenchmark {
    static let flag = "--benchmark-file-index"

    static func runStandalone() -> Int32 {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("nextnotes-fileindex-bench-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }
        do {
            try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            let store = FileIndexStore(directory: tmpDir)
            let root = "/tmp/fixture-root"
            let baseTime: Int64 = 1_760_000_000

            func makeRecords(count: Int, accessOffset: Int64, modifyFirst: Int, addExtra: Int, dropLast: Int) -> [FileRecord] {
                var out: [FileRecord] = [
                    FileRecord(path: root, parent: nil, name: "fixture-root", isDirectory: true,
                               kind: "public.folder", category: .folder, size: nil,
                               createdAt: baseTime, modifiedAt: baseTime, accessedAt: baseTime + accessOffset, depth: 0)
                ]
                let limit = count - dropLast
                for i in 0..<limit {
                    let mod = i < modifyFirst ? baseTime + 100 : baseTime
                    let sz: Int64 = Int64(1024 + i + (i < modifyFirst ? 512 : 0))
                    out.append(FileRecord(
                        path: "\(root)/file-\(i).txt",
                        parent: root,
                        name: "file-\(i).txt",
                        isDirectory: false,
                        kind: "public.plain-text",
                        category: .document,
                        size: sz,
                        createdAt: baseTime,
                        modifiedAt: mod,
                        accessedAt: baseTime + accessOffset,
                        depth: 1
                    ))
                }
                for j in 0..<addExtra {
                    out.append(FileRecord(
                        path: "\(root)/added-\(j).txt",
                        parent: root,
                        name: "added-\(j).txt",
                        isDirectory: false,
                        kind: "public.plain-text",
                        category: .document,
                        size: 2048,
                        createdAt: baseTime + 200,
                        modifiedAt: baseTime + 200,
                        accessedAt: baseTime + accessOffset,
                        depth: 1
                    ))
                }
                return out
            }

            func sqliteBytes() -> Int64 {
                let paths = [
                    store.fileURL.path,
                    store.fileURL.path + "-wal",
                    store.fileURL.path + "-shm",
                ]
                var total: Int64 = 0
                for p in paths {
                    if let attrs = try? fm.attributesOfItem(atPath: p),
                       let sz = attrs[.size] as? NSNumber {
                        total += sz.int64Value
                    }
                }
                return total
            }

            // Initial seed: 2,000 files
            let initial = makeRecords(count: 2000, accessOffset: 0, modifyFirst: 0, addExtra: 0, dropLast: 0)
            try store.replaceRoot(root, records: initial, capped: false, note: nil)

            // Incremental re-crawl: 1,990 unchanged (with refreshed accessedAt), 5 modified, 5 added, 5 deleted
            let updated = makeRecords(count: 2000, accessOffset: 600, modifyFirst: 5, addExtra: 5, dropLast: 5)
            let bytesBefore = sqliteBytes()
            let t0 = DispatchTime.now().uptimeNanoseconds
            try store.replaceRoot(root, records: updated, capped: false, note: nil)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0
            let bytesAfter = sqliteBytes()
            let deltaMB = Double(max(0, bytesAfter - bytesBefore)) / 1_048_576.0
            print(String(format: "FILE_INDEX_BENCHMARK_MS=%.1f DELTA_MB=%.3f", elapsedMs, deltaMB))
            return 0
        } catch {
            fputs("FILE_INDEX_BENCHMARK_ERROR=\(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
