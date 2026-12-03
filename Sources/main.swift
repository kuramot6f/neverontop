// NeverOnTop — a tiny menu bar app that suppresses other apps' "always on top" windows.
//
// macOS doesn't let one process change another process's window level, so instead
// NeverOnTop watches for windows above the normal level (kCGWindowLayer > 0) and
// hides the owning app, or moves the window off-screen (via the Accessibility API).

import AppKit
import ApplicationServices

// Window levels we never touch: Dock (20), main menu (24), status bar items (25),
// pop-up menus (101), overlays (102), tooltips (200), drag images (500).
// Apps like meeting indicators use screen-saver level (1000), so the range goes high.
private let ignoredLayers: Set<Int> = [20, 24, 25, 101, 102, 200, 500]
private let maxLayer = 2000

// System processes that legitimately float.
private let systemBundleIDs: Set<String> = [
    "com.apple.dock", "com.apple.controlcenter", "com.apple.notificationcenterui",
    "com.apple.Spotlight", "com.apple.systemuiserver", "com.apple.WindowManager",
    "com.apple.loginwindow", "com.apple.screencaptureui", "com.apple.TextInputMenuAgent",
    "com.apple.TextInputSwitcher", "com.apple.universalaccessd", "com.apple.AirPlayUIAgent",
    "com.apple.wallpaper.agent", "com.apple.CharacterPaletteIM", "com.apple.PIPAgent",
]

struct FloatingWindow {
    let pid: pid_t
    let windowID: CGWindowID
    let bounds: CGRect
    let layer: Int
}

final class Settings {
    private let d = UserDefaults.standard
    var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }
    var allowed: Set<String> {
        get { Set(d.stringArray(forKey: "allowed") ?? []) }
        set { d.set(Array(newValue).sorted(), forKey: "allowed") }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings()
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var lastSeen: [pid_t: NSRunningApplication] = [:]

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        timer = Timer.scheduledTimer(timeInterval: 0.75, target: self,
                                     selector: #selector(tick), userInfo: nil, repeats: true)
        // Re-check immediately whenever the user switches apps.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(tick),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    // MARK: Detection

    private func floatingWindows() -> [FloatingWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return [] }
        let myPID = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { info in
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  layer > 0, layer <= maxLayer, !ignoredLayers.contains(layer),
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != myPID,
                  let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0.01,
                  let bDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: bDict),
                  bounds.width >= 20, bounds.height >= 20,
                  isOnAnyScreen(bounds),
                  let wid = info[kCGWindowNumber as String] as? CGWindowID
            else { return nil }
            return FloatingWindow(pid: pid, windowID: wid, bounds: bounds, layer: layer)
        }
    }

    /// CG window bounds use top-left-origin global coordinates; convert NSScreen frames to match.
    private func isOnAnyScreen(_ r: CGRect) -> Bool {
        guard let mainHeight = NSScreen.screens.first?.frame.height else { return true }
        return NSScreen.screens.contains { s in
            let f = s.frame
            let cg = CGRect(x: f.minX, y: mainHeight - f.maxY, width: f.width, height: f.height)
            return cg.intersects(r)
        }
    }

    private func isSuppressible(_ app: NSRunningApplication) -> Bool {
        guard app.activationPolicy != .prohibited else { return false }
        if let id = app.bundleIdentifier {
            if systemBundleIDs.contains(id) || settings.allowed.contains(id) { return false }
        }
        return !app.isActive   // never fight the app the user is actually using
    }

    @objc private func tick() {
        let windows = floatingWindows()
        var seen: [pid_t: NSRunningApplication] = [:]
        for w in windows {
            guard let app = NSRunningApplication(processIdentifier: w.pid) else { continue }
            if let id = app.bundleIdentifier, systemBundleIDs.contains(id) { continue }
            seen[w.pid] = app
            guard settings.enabled, isSuppressible(app) else { continue }
            suppress(w, app: app)
        }
        lastSeen = seen
        let liveIDs = Set(windows.map(\.windowID))
        resistant.formIntersection(liveIDs)
        updateCovers(windows)
        updateIcon()
    }

    // MARK: Cover boxes

    /// Opaque boxes placed one level above windows whose app keeps re-pinning them.
    private var covers: [CGWindowID: NSWindow] = [:]

    private func updateCovers(_ windows: [FloatingWindow]) {
        var keep = Set<CGWindowID>()
        for w in windows where resistant.contains(w.windowID) {
            guard settings.enabled, let app = NSRunningApplication(processIdentifier: w.pid),
                  isSuppressible(app) else { continue }
            keep.insert(w.windowID)
            let cover = covers[w.windowID] ?? makeCover()
            covers[w.windowID] = cover
            cover.level = NSWindow.Level(rawValue: w.layer + 1)
            cover.setFrame(cocoaFrame(w.bounds).insetBy(dx: -2, dy: -2), display: true)
            if !cover.isVisible { cover.orderFrontRegardless() }
        }
        for (id, cover) in covers where !keep.contains(id) {
            cover.orderOut(nil)
            covers[id] = nil
        }
    }

    private func makeCover() -> NSWindow {
        let win = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        box.layer?.cornerRadius = 10
        win.contentView = box
        return win
    }

    /// CG window bounds are top-left origin; Cocoa frames are bottom-left origin.
    private func cocoaFrame(_ r: CGRect) -> NSRect {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: mainHeight - r.maxY, width: r.width, height: r.height)
    }

    // MARK: Suppression

    /// Times we pushed each window off-screen. If it keeps coming back, the app is
    /// deliberately re-pinning it (e.g. a recording indicator) and fighting it only flickers.
    private var moveTimes: [CGWindowID: [Date]] = [:]
    private var resistant: Set<CGWindowID> = []

    private func suppress(_ w: FloatingWindow, app: NSRunningApplication) {
        if resistant.contains(w.windowID) { return }
        let recent = (moveTimes[w.windowID] ?? []).filter { $0.timeIntervalSinceNow > -15 }
        if recent.count >= 3 {
            resistant.insert(w.windowID)
            moved.removeAll { $0.pid == w.pid }
            return
        }
        // Accessory/agent apps (no Dock icon, e.g. meeting indicators) refuse hide(),
        // so moving the window off-screen is the fallback.
        let done = (!app.isHidden && app.hide()) || moveOffscreen(w)
        if !done { requestAccessibilityOnce() }
        if !done { diagnose(w, app: app) }
    }

    // MARK: Diagnostics (~/Library/Logs/NeverOnTop.log)

    private var lastDiagnosis: [CGWindowID: String] = [:]

    private func diagnose(_ w: FloatingWindow, app: NSRunningApplication) {
        var lines = ["\(app.localizedName ?? "?") [\(app.bundleIdentifier ?? "-")] pid=\(w.pid) " +
                     "layer=\(w.layer) cgBounds=\(w.bounds) " +
                     "axTrusted=\(AXIsProcessTrusted()) isHidden=\(app.isHidden)"]
        let axApp = AXUIElementCreateApplication(w.pid)
        for attr in [kAXWindowsAttribute, kAXChildrenAttribute] {
            var ref: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(axApp, attr as CFString, &ref)
            let elems = ref as? [AXUIElement] ?? []
            lines.append("  \(attr): err=\(err.rawValue) count=\(elems.count)")
            for e in elems {
                var role: CFTypeRef?, sub: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
                AXUIElementCopyAttributeValue(e, kAXSubroleAttribute as CFString, &sub)
                lines.append("    role=\(role as? String ?? "-") sub=\(sub as? String ?? "-") " +
                             "frame=\(frame(of: e).map { "\($0)" } ?? "nil") " +
                             "posSettable=\(isSettable(e, kAXPositionAttribute))")
            }
        }
        let text = lines.joined(separator: "\n")
        guard lastDiagnosis[w.windowID] != text else { return }   // only log changes
        lastDiagnosis[w.windowID] = text
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/NeverOnTop.log")
        let entry = "[\(Date())]\n\(text)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(entry.data(using: .utf8)!); try? h.close()
        } else {
            try? entry.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// All top-level AX elements of the app that look like windows. Some apps (SwiftUI/AppKit
    /// non-activating panels) only list their panel under AXChildren, not AXWindows.
    private func axCandidates(_ pid: pid_t) -> [AXUIElement] {
        let axApp = AXUIElementCreateApplication(pid)
        var result: [AXUIElement] = []
        for attr in [kAXWindowsAttribute, kAXChildrenAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, attr as CFString, &ref) == .success,
               let elems = ref as? [AXUIElement] {
                for e in elems where !result.contains(where: { CFEqual($0, e) }) {
                    var role: CFTypeRef?
                    AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
                    if (role as? String) == (kAXWindowRole as String) { result.append(e) }
                }
            }
        }
        return result
    }

    private func axWindow(matching w: FloatingWindow) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let candidates = axCandidates(w.pid)
        if let exact = candidates.first(where: { frame(of: $0).map { approxEqual($0, w.bounds) } == true }) {
            return exact
        }
        // Fall back to matching by size only (frames can be off by a shadow/inset).
        return candidates.first { frame(of: $0).map {
            abs($0.width - w.bounds.width) < 12 && abs($0.height - w.bounds.height) < 12 } == true }
    }

    private func isSettable(_ win: AXUIElement, _ attr: String) -> Bool {
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(win, attr as CFString, &settable)
        return settable.boolValue
    }

    /// Windows we pushed off-screen, so they can be put back on quit / disable / allow.
    private var moved: [(pid: pid_t, bundleID: String?, win: AXUIElement, origin: CGPoint)] = []

    private func moveOffscreen(_ w: FloatingWindow) -> Bool {
        guard let win = axWindow(matching: w), isSettable(win, kAXPositionAttribute) else { return false }
        let far = NSScreen.screens.reduce(0) { max($0, $1.frame.maxX) } + 10_000
        var p = CGPoint(x: far, y: 10_000)
        guard let value = AXValueCreate(.cgPoint, &p),
              AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, value) == .success
        else { return false }
        moveTimes[w.windowID, default: []].append(Date())
        if !moved.contains(where: { CFEqual($0.win, win) }) {
            let bid = NSRunningApplication(processIdentifier: w.pid)?.bundleIdentifier
            moved.append((w.pid, bid, win, w.bounds.origin))
        }
        return true
    }

    private func restoreMoved(where shouldRestore: (String?) -> Bool = { _ in true }) {
        moved.removeAll { entry in
            guard shouldRestore(entry.bundleID) else { return false }
            var p = entry.origin
            if let v = AXValueCreate(.cgPoint, &p) {
                AXUIElementSetAttributeValue(entry.win, kAXPositionAttribute as CFString, v)
            }
            return true
        }
    }

    private var askedForAccessibility = false
    private func requestAccessibilityOnce() {
        guard !askedForAccessibility, !AXIsProcessTrusted() else { return }
        askedForAccessibility = true
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
    }

    func applicationWillTerminate(_ note: Notification) { restoreMoved() }

    private func frame(of win: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success
        else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &p)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    private func approxEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 4 && abs(a.minY - b.minY) < 4 &&
        abs(a.width - b.width) < 4 && abs(a.height - b.height) < 4
    }

    // MARK: Menu

    private func updateIcon() {
        let name = settings.enabled ? "rectangle.stack.badge.minus" : "rectangle.stack"
        statusItem.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "NeverOnTop")
        statusItem.button?.appearsDisabled = !settings.enabled
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let toggle = item("Enabled", #selector(toggleEnabled))
        toggle.state = settings.enabled ? .on : .off
        menu.addItem(toggle)

        if !AXIsProcessTrusted() {
            menu.addItem(item("⚠︎ Grant Accessibility…", #selector(openAccessibilitySettings)))
        }

        // One checklist: every app floating now or already allowed. ✓ = allowed to float.
        menu.addItem(.separator())
        menu.addItem(header("Allow to float:"))
        var entries: [String: (name: String, icon: NSImage?)] = [:]
        for app in lastSeen.values {
            guard let id = app.bundleIdentifier else { continue }
            entries[id] = (app.localizedName ?? id, app.icon)
        }
        for id in settings.allowed where entries[id] == nil {
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            entries[id] = (url.map { FileManager.default.displayName(atPath: $0.path) } ?? id,
                           url.map { NSWorkspace.shared.icon(forFile: $0.path) })
        }
        if entries.isEmpty { menu.addItem(header("  No floating apps")) }
        for (id, e) in entries.sorted(by: { $0.value.name.localizedCaseInsensitiveCompare($1.value.name) == .orderedAscending }) {
            let i = item(e.name, #selector(toggleAllowed(_:)))
            i.representedObject = id
            i.state = settings.allowed.contains(id) ? .on : .off
            i.image = e.icon.map { resized($0) }
            menu.addItem(i)
        }

        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit NeverOnTop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    private func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        return i
    }

    private func header(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func resized(_ img: NSImage) -> NSImage {
        let copy = img.copy() as! NSImage
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }

    @objc private func toggleEnabled() {
        settings.enabled.toggle()
        if !settings.enabled { restoreMoved() }
        updateIcon(); tick()
    }
    @objc private func openAccessibilitySettings() {
        askedForAccessibility = false
        requestAccessibilityOnce()
        NSWorkspace.shared.open(URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc private func toggleAllowed(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if settings.allowed.remove(id) == nil {
            settings.allowed.insert(id)
            restoreMoved { $0 == id }
        }
        tick()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
