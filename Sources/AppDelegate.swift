import AppKit
import CoreGraphics
import ApplicationServices
import SwiftUI
import ServiceManagement
import Sparkle

// MARK: - Global CGEvent tap callback (must be a C-compatible function)

private var _hotkeyAction: (() -> Void)?
private var _eventTap: CFMachPort?
private var _shortcutKeyCode: Int64 = 35
private var _shortcutCGModifiers: CGEventFlags = [.maskCommand, .maskControl]

private func hotkeyTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = _eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        return Unmanaged.passUnretained(event)
    }

    guard type == .keyDown else {
        return Unmanaged.passUnretained(event)
    }

    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags

    let relevant: CGEventFlags = [.maskCommand, .maskControl, .maskShift, .maskAlternate]

    // Nothing bound, nothing to match. A cleared shortcut is stored as key code
    // 0 with no modifiers, and **key code 0 is the letter A**, so without this
    // a bare A would satisfy both halves of the test below (0 == 0, and an
    // empty flag set equals an empty flag set). It would toggle the pin and be
    // swallowed, because that branch returns nil.
    guard _shortcutKeyCode != 0 || !_shortcutCGModifiers.intersection(relevant).isEmpty else {
        return Unmanaged.passUnretained(event)
    }

    if keyCode == _shortcutKeyCode {
        if flags.intersection(relevant) == _shortcutCGModifiers.intersection(relevant) {
            DispatchQueue.main.async {
                _hotkeyAction?()
            }
            return nil
        }
    }

    return Unmanaged.passUnretained(event)
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var statusItem: NSStatusItem?
    private let tracker = PinnedWindowTracker()

    let userDriverDelegate = WindowPinUserDriverDelegate()
    lazy var sparkleUpdater = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: userDriverDelegate
    )

    private var lastForeignWindow: ForeignWindow?
    private var focusObserver: NSObjectProtocol?

    var shortcutKeyCode: UInt16 = 35
    var shortcutModifiers: NSEvent.ModifierFlags = [.command, .control]

    /// Expose the CGEvent tap for JorvikShortcutRecorder to temporarily disable during recording
    var currentEventTap: CFMachPort? { _eventTap }

    private var permissionTimer: Timer?

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        // There is no SwiftUI App to build a menu bar for us, so build one. It is
        // never drawn — an accessory app has no menu bar — but AppKit routes key
        // equivalents through it, which is what makes Command+Q quit and the
        // editing shortcuts work in the settings window's text fields.
        JorvikApplicationMenu.install()

        NSApp.setActivationPolicy(.accessory)

        // Version-gated: system prompt below macOS 27.3, silent registration
        // (Recently Requested) on it.
        let trusted = JorvikPermissionWatcher.promptForAccessibility()
        wplog("Accessibility trusted: \(trusted)")
        // Accessibility is NOT the permission that lets an app post synthetic
        // events. Apple keeps three independent TCC buckets — Accessibility,
        // PostEvent and ListenEvent — as three separate rows, each tracked on
        // its own, and WindowPin has only ever checked the first. Forwarding a
        // click or a scroll to a pinned window is a *post*, so the one that
        // decides whether it arrives is PostEvent.
        wplog("PostEvent access: \(CGPreflightPostEventAccess())  ListenEvent access: \(CGPreflightListenEventAccess())")

        loadShortcut()
        republishHotkey()

        migrateLegacyPillColorKey()

        createStatusItem()
        _ = sparkleUpdater  // touch lazy to start the updater

        NotificationCenter.default.addObserver(
            forName: JorvikStatusItemVisibility.didChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.applyStatusItemVisibility()
        }

        tracker.onChange = { [weak self] in
            self?.updateIcon()
        }

        focusObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self else { return }
            let myPID = ProcessInfo.processInfo.processIdentifier
            if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier != myPID {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    if let fw = WindowDetector.getFrontmostForeignWindow() {
                        self.lastForeignWindow = fw
                    }
                }
            }
        }

        registerHotkey()

        // Redraw the status icon when the display configuration changes — the
        // menu bar's effective thickness can shrink (e.g. moving from a notched
        // display to an external one) and leave the pre-rendered pill cropped.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.updateIcon()
        }

        wplog("Launched successfully")
    }

    // One-shot removal of the user-chosen pill colour key from the old design.
    // The new pill uses fixed grey/light colours; the key is dead weight.
    private func migrateLegacyPillColorKey() {
        let migrated = "didMigratePillColorV2"
        if UserDefaults.standard.bool(forKey: migrated) { return }
        UserDefaults.standard.removeObject(forKey: "menuBarPillColor")
        UserDefaults.standard.set(true, forKey: migrated)
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        if let tap = _eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let obs = focusObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        tracker.unpinAll()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        JorvikStatusItemVisibility.handleReopen()
        return true
    }

    // MARK: - Status item

    func createStatusItem() {
        guard JorvikStatusItemVisibility.isVisible else { return }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Persist the item's menu-bar slot across launches (and let a user ⌘-drag stick).
        statusItem?.autosaveName = "WindowPinStatusItem"
        updateIcon()

        let menu = NSMenu()
        menu.delegate = self
        statusItem?.menu = menu
    }

    func applyStatusItemVisibility() {
        if JorvikStatusItemVisibility.isVisible {
            if statusItem == nil { createStatusItem() }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    // MARK: - Icon

    func updateIcon() {
        let hasPinned = !tracker.pinnedWindows.isEmpty
        let symbolName = hasPinned ? "pin.fill" : "pin"
        statusItem?.button?.image = JorvikMenuBarPill.icon(
            symbolName: symbolName,
            accessibilityDescription: "WindowPin"
        )
    }

    // MARK: - Dynamic menu (NSMenuDelegate)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let aboutItem = NSMenuItem(title: "About WindowPin", action: #selector(openAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)
        menu.addItem(NSMenuItem.separator())

        // Pin/Unpin action
        let targetWindow = WindowDetector.getFrontmostForeignWindow() ?? lastForeignWindow

        if let fw = targetWindow {
            let isPinned = tracker.isPinned(windowID: fw.windowID)
            let displayName = fw.windowTitle.isEmpty ? fw.ownerName : fw.windowTitle
            let label = isPinned
                ? "Unpin \"\(truncate(displayName, max: 30))\""
                : "Pin \"\(truncate(displayName, max: 30))\""
            let item = NSMenuItem(title: label, action: #selector(toggleFrontmost), keyEquivalent: "")
            item.representedObject = fw
            menu.addItem(item)
        } else {
            let item = NSMenuItem(title: "No window to pin", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        // Pinned windows list
        if !tracker.pinnedWindows.isEmpty {
            menu.addItem(NSMenuItem.separator())

            let header = NSMenuItem(title: "Pinned Windows", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            let sorted = tracker.pinnedWindows.sorted { $0.displayLabel < $1.displayLabel }
            for pw in sorted {
                let item = NSMenuItem(title: "  \(pw.displayLabel)", action: #selector(unpinMenuItem(_:)), keyEquivalent: "")
                item.representedObject = pw.windowID
                item.state = .on
                menu.addItem(item)
            }

            menu.addItem(NSMenuItem.separator())

            let unpinAll = NSMenuItem(title: "Unpin All", action: #selector(unpinAllAction), keyEquivalent: "")
            menu.addItem(unpinAll)
        }

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: "Settings\u{2026}", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let updatesItem = NSMenuItem(title: "Check for Updates\u{2026}", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        updatesItem.target = self
        menu.addItem(updatesItem)

        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit WindowPin", action: #selector(quit), keyEquivalent: "q"))
    }

    // MARK: - Actions

    @objc private func toggleFrontmost(_ sender: NSMenuItem) {
        guard let fw = sender.representedObject as? ForeignWindow else { return }
        tracker.toggle(window: fw)
    }

    @objc private func unpinMenuItem(_ sender: NSMenuItem) {
        guard let windowID = sender.representedObject as? UInt32 else { return }
        tracker.unpin(windowID: windowID)
    }

    @objc private func unpinAllAction() {
        tracker.unpinAll()
    }

    @objc private func quit() {
        tracker.unpinAll()
        NSApp.terminate(nil)
    }

    // MARK: - About & Settings

    @objc func checkForUpdates(_ sender: Any?) {
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        sparkleUpdater.checkForUpdates(sender)
    }

    @objc private func openAbout() {
        JorvikAboutView.showWindow(
            appName: "WindowPin",
            repoName: "WindowPin",
            productPage: "utilities/windowpin"
        )
    }

    @objc private func openSettings() {
        let trackerRef = tracker
        let delegate = self
        JorvikSettingsView.showWindow(appName: "WindowPin") {
            WindowPinSettingsContent(tracker: trackerRef, delegate: delegate)
        }
    }

    // MARK: - Global hotkey (CGEvent tap)

    private func registerHotkey() {
        _hotkeyAction = { [weak self] in
            self?.togglePinFrontmostWindow()
        }
        _shortcutKeyCode = Int64(shortcutKeyCode)
        _shortcutCGModifiers = nsToCGModifiers(shortcutModifiers)

        if !tryCreateEventTap() {
            wplog("registerHotkey: waiting for Accessibility permission…")
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
                if AXIsProcessTrusted() {
                    wplog("registerHotkey: permission granted, retrying tap…")
                    if self?.tryCreateEventTap() == true {
                        timer.invalidate()
                        self?.permissionTimer = nil
                    }
                }
            }
        }
    }

    private func tryCreateEventTap() -> Bool {
        if _eventTap != nil { return true }

        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
        // Tap location & position chosen to play nicely with keystroke
        // rewriters like HyperKey and Karabiner-Elements that synthesise
        // "Hyper" (shift+ctrl+opt+cmd) from a single physical key. At
        // .cgSessionEventTap with .headInsertEventTap we'd see the raw
        // event (e.g. Caps Lock + key) before the rewriter transforms
        // it, never matching the user's Hyper-bound shortcut.
        // .cgAnnotatedSessionEventTap is the latest tap layer — after
        // HID-level and session-level rewriters — and .tailAppendEventTap
        // runs us last in our level's chain. Real-modifier bindings
        // (cmd+opt+arrows etc.) keep working because they don't need a
        // rewriter; only Hyper-derived shortcuts ever depended on the
        // rewriter running first.
        guard let tap = CGEvent.tapCreate(
            tap: .cgAnnotatedSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hotkeyTapCallback,
            userInfo: nil
        ) else {
            wplog("tryCreateEventTap: CGEvent.tapCreate failed (trusted=\(AXIsProcessTrusted()))")
            return false
        }

        _eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        wplog("tryCreateEventTap: SUCCESS — hotkey active for keyCode=\(shortcutKeyCode)")
        return true
    }

    private func togglePinFrontmostWindow() {
        guard let fw = WindowDetector.getFrontmostForeignWindow() else {
            wplog("togglePin: No foreign window found")
            return
        }
        let wasPinned = tracker.isPinned(windowID: fw.windowID)
        tracker.toggle(window: fw)
        let action = wasPinned ? "Unpinned" : "Pinned"
        let title = fw.windowTitle.isEmpty ? fw.ownerName : fw.windowTitle
        wplog("togglePin: \(action) '\(title)' (wid=\(fw.windowID))")
    }

    // MARK: - Shortcut configuration

    private func loadShortcut() {
        let kc = UserDefaults.standard.integer(forKey: "shortcutKeyCode")
        let mod = UserDefaults.standard.integer(forKey: "shortcutModifiers")
        if kc != 0 && mod != 0 {
            shortcutKeyCode = UInt16(kc)
            shortcutModifiers = NSEvent.ModifierFlags(rawValue: UInt(mod))
        }
    }

    func saveShortcutAndUpdateTap() {
        saveShortcut()
    }

    private func saveShortcut() {
        UserDefaults.standard.set(Int(shortcutKeyCode), forKey: "shortcutKeyCode")
        UserDefaults.standard.set(Int(shortcutModifiers.rawValue), forKey: "shortcutModifiers")
        _shortcutKeyCode = Int64(shortcutKeyCode)
        _shortcutCGModifiers = nsToCGModifiers(shortcutModifiers)
        republishHotkey()
    }

    /// Push current binding to the JorvikKit registry so ShortcutHUD can list it.
    private func republishHotkey() {
        // A cleared binding is published as nothing rather than as key code 0,
        // which ShortcutHUD would otherwise list as the letter A.
        guard shortcutKeyCode != 0 || !shortcutModifiers.isEmpty else {
            JorvikHotkeyRegistry.publish([])
            return
        }
        JorvikHotkeyRegistry.publish([
            JorvikHotkey(actionTitle: "Toggle Pin",
                         keyCode: shortcutKeyCode,
                         modifiers: shortcutModifiers,
                         activeContext: .anywhere),
        ])
    }

    // Shortcut recording is handled by JorvikShortcutRecorder in JorvikKit

    func shortcutDisplayString() -> String {
        // Say so rather than rendering key code 0 as the letter A.
        guard shortcutKeyCode != 0 || !shortcutModifiers.isEmpty else { return "Not set" }
        var parts: [String] = []
        if shortcutModifiers.contains(.control) { parts.append("⌃") }
        if shortcutModifiers.contains(.option) { parts.append("⌥") }
        if shortcutModifiers.contains(.shift) { parts.append("⇧") }
        if shortcutModifiers.contains(.command) { parts.append("⌘") }
        parts.append(keyCodeToCharacter(shortcutKeyCode))
        return parts.joined()
    }

    private func keyCodeToCharacter(_ keyCode: UInt16) -> String {
        let map: [UInt16: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
            8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
            16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
            23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
            30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 36: "↩",
            37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",",
            44: "/", 45: "N", 46: "M", 47: ".", 48: "⇥", 49: "Space",
            50: "`", 51: "⌫", 53: "⎋",
            64: "F17", 79: "F18", 80: "F19", 90: "F20", 106: "F16",
            96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8",
            101: "F9", 103: "F11", 105: "F13", 107: "F14", 109: "F10",
            111: "F12", 113: "F15", 118: "F4", 120: "F2", 122: "F1",
            123: "←", 124: "→", 125: "↓", 126: "↑",
        ]
        return map[keyCode] ?? "?\(keyCode)"
    }

    private func nsToCGModifiers(_ ns: NSEvent.ModifierFlags) -> CGEventFlags {
        var cg: CGEventFlags = []
        if ns.contains(.command) { cg.insert(.maskCommand) }
        if ns.contains(.control) { cg.insert(.maskControl) }
        if ns.contains(.option) { cg.insert(.maskAlternate) }
        if ns.contains(.shift) { cg.insert(.maskShift) }
        return cg
    }

    // MARK: - Helpers

    private func truncate(_ s: String, max: Int) -> String {
        s.count > max ? String(s.prefix(max)) + "…" : s
    }
}

// MARK: - Sparkle User Driver Delegate

/// Keeps Sparkle's update UI visible across the whole session, including
/// when the user switches to another app mid-download. See KB:
/// `conventions/sparkle-integration.md` §6 for the rationale.
final class WindowPinUserDriverDelegate: NSObject, SPUStandardUserDriverDelegate {
    private var sessionObserver: NSObjectProtocol?
    private var elevatedWindows: [(window: NSWindow, originalLevel: NSWindow.Level)] = []

    func standardUserDriverWillShowModalAlert() {
        bringForward()
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        startFocusGuard()
        bringForward()
    }

    func standardUserDriverWillFinishUpdateSession() {
        stopFocusGuard()
    }

    private func bringForward() {
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        elevateAllWindows()
    }

    private func startFocusGuard() {
        guard sessionObserver == nil else { return }
        sessionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.bringForward()
        }
    }

    private func stopFocusGuard() {
        if let obs = sessionObserver {
            NotificationCenter.default.removeObserver(obs)
            sessionObserver = nil
        }
        for entry in elevatedWindows {
            entry.window.level = entry.originalLevel
        }
        elevatedWindows.removeAll()
    }

    private func elevateAllWindows() {
        for window in NSApp.windows where window.isVisible && window.level == .normal {
            elevatedWindows.append((window, window.level))
            window.level = .floating
        }
    }
}
