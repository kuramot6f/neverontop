// NeverOnTop — a tiny menu bar app that suppresses other apps' "always on top" windows.
//
// macOS doesn't let one process change another process's window level, so instead
// NeverOnTop watches for windows above the normal level (kCGWindowLayer > 0) and
// hides the owning app, or moves the window off-screen (via the Accessibility API).

import AppKit
import ApplicationServices
import ServiceManagement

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
    /// Cached in memory; checked for every floating window on every scan.
    lazy var allowed: Set<String> = Set(d.stringArray(forKey: "allowed") ?? []) {
        didSet { d.set(Array(allowed).sorted(), forKey: "allowed") }
    }

    /// Apps ticked in "Allow to float" out of the box: Siri and the newer Siri AI app.
    private static let defaultAllowed = ["com.apple.Siri", "com.apple.campo"]

    /// Adds the default-allowed apps once (also for existing installs), so unticking one sticks.
    func seedDefaultAllowed() {
        guard !d.bool(forKey: "seededDefaultAllowed") else { return }
        d.set(true, forKey: "seededDefaultAllowed")
        let installed = Self.defaultAllowed.filter {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        }
        allowed.formUnion(installed)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings()
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var lastSeen: [pid_t: NSRunningApplication] = [:]
    private var screensAsleep = false

    func applicationDidFinishLaunching(_ note: Notification) {
        settings.seedDefaultAllowed()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        let nc = NSWorkspace.shared.notificationCenter
        // Re-check right away when something visible changes.
        for name in [NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification] {
            nc.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
        // A launched or unhidden app usually shows its windows within a few seconds:
        // scan rapidly for a while so they're caught almost as soon as they appear.
        for name in [NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification] {
            nc.addObserver(self, selector: #selector(burst), name: name, object: nil)
        }
        nc.addObserver(self, selector: #selector(appTerminated(_:)),
                       name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        // Nothing to do while the displays are off.
        nc.addObserver(self, selector: #selector(screensSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)

        tick()
        schedule()
    }

    // MARK: Scheduling

    private static let idleInterval: TimeInterval = 0.75
    private static let burstInterval: TimeInterval = 0.1
    private var burstUntil = Date.distantPast

    /// Polls only while enabled and the displays are on; fast during a burst.
    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard settings.enabled, !screensAsleep else { return }
        let bursting = burstUntil > Date()
        let interval = bursting ? Self.burstInterval : Self.idleInterval
        let t = Timer(timeInterval: interval, target: self, selector: #selector(timerFired),
                      userInfo: nil, repeats: true)
        t.tolerance = interval * 0.2   // lets macOS batch wake-ups to save energy
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc private func timerFired() {
        tick()
        if timer?.timeInterval == Self.burstInterval, burstUntil <= Date() { schedule() }
    }

    @objc private func refresh() {
        if settings.enabled, !screensAsleep { tick() }
    }

    @objc private func burst() {
        guard settings.enabled, !screensAsleep else { return }
        burstUntil = Date().addingTimeInterval(4)
        tick()
        schedule()
    }

    @objc private func screensSlept() { screensAsleep = true; schedule() }
    @objc private func screensWoke() { screensAsleep = false; tick(); schedule() }

    @objc private func appTerminated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        apps[pid] = nil
        lastSeen[pid] = nil
        moved.removeAll { $0.pid == pid }
    }

    /// NSRunningApplication lookups per pid, reused across scans.
    private var apps: [pid_t: NSRunningApplication] = [:]
    private func runningApp(_ pid: pid_t) -> NSRunningApplication? {
        if let a = apps[pid], !a.isTerminated { return a }
        let a = NSRunningApplication(processIdentifier: pid)
        apps[pid] = a
        return a
    }

    // MARK: Detection

    private let myPID = ProcessInfo.processInfo.processIdentifier

    private func floatingWindows() -> [FloatingWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as NSArray? else { return [] }
        let screens = screenRects()
        var result: [FloatingWindow] = []
        for case let info as NSDictionary in list {
            guard let layer = info[kCGWindowLayer] as? Int else { continue }
            // The list is ordered front to back, so the first normal window ends the floating ones.
            if layer <= 0 { break }
            guard layer <= maxLayer, !ignoredLayers.contains(layer),
                  let pid = info[kCGWindowOwnerPID] as? pid_t, pid != myPID,
                  let alpha = info[kCGWindowAlpha] as? Double, alpha > 0.01,
                  let bDict = info[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: bDict),
                  bounds.width >= 20, bounds.height >= 20,
                  screens.isEmpty || screens.contains(where: { $0.intersects(bounds) }),
                  let wid = info[kCGWindowNumber] as? CGWindowID
            else { continue }
            result.append(FloatingWindow(pid: pid, windowID: wid, bounds: bounds, layer: layer))
        }
        return result
    }

    /// Screen frames in CG's top-left-origin global coordinates.
    private func screenRects() -> [CGRect] {
        let screens = NSScreen.screens
        guard let mainHeight = screens.first?.frame.height else { return [] }
        return screens.map { s in
            let f = s.frame
            return CGRect(x: f.minX, y: mainHeight - f.maxY, width: f.width, height: f.height)
        }
    }

    private func isSuppressible(_ app: NSRunningApplication, frontPID: pid_t?) -> Bool {
        guard app.activationPolicy != .prohibited else { return false }
        if let id = app.bundleIdentifier {
            if systemBundleIDs.contains(id) || settings.allowed.contains(id) { return false }
        }
        return app.processIdentifier != frontPID   // never fight the app the user is actually using
    }

    @objc private func tick() {
        let windows = floatingWindows()
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var seen: [pid_t: NSRunningApplication] = [:]
        var targets: [FloatingWindow] = []
        for w in windows {
            guard let app = runningApp(w.pid) else { continue }
            if let id = app.bundleIdentifier, systemBundleIDs.contains(id) { continue }
            seen[w.pid] = app
            guard settings.enabled, isSuppressible(app, frontPID: frontPID) else { continue }
            targets.append(w)
            suppress(w, app: app)
        }
        lastSeen = seen
        resistant.formIntersection(windows.map(\.windowID))
        updateCovers(targets)
    }

    // MARK: Cover boxes

    /// Opaque boxes placed one level above windows whose app keeps re-pinning them.
    private var covers: [CGWindowID: NSWindow] = [:]

    private func updateCovers(_ windows: [FloatingWindow]) {
        var keep = Set<CGWindowID>()
        for w in windows where resistant.contains(w.windowID) {
            keep.insert(w.windowID)
            let cover = covers[w.windowID] ?? makeCover()
            covers[w.windowID] = cover
            let level = NSWindow.Level(rawValue: w.layer + 1)
            if cover.level != level { cover.level = level }
            let frame = cocoaFrame(w.bounds).insetBy(dx: -2, dy: -2)
            if cover.frame != frame { cover.setFrame(frame, display: true) }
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

    /// Windows we couldn't suppress; retried once a second rather than on every scan, except
    /// right after a launch, when apps often refuse until they've finished starting up.
    private var failedAt: [CGWindowID: Date] = [:]

    private func suppress(_ w: FloatingWindow, app: NSRunningApplication) {
        if resistant.contains(w.windowID) { return }
        if burstUntil < Date(), let t = failedAt[w.windowID], t.timeIntervalSinceNow > -1 { return }
        let recent = (moveTimes[w.windowID] ?? []).filter { $0.timeIntervalSinceNow > -15 }
        moveTimes[w.windowID] = recent
        if recent.count >= 3 {
            resistant.insert(w.windowID)
            moved.removeAll { $0.pid == w.pid }
            return
        }
        // Accessory/agent apps (no Dock icon, e.g. meeting indicators) refuse hide(),
        // so moving the window off-screen is the fallback.
        let done = (!app.isHidden && app.hide()) || moveOffscreen(w)
        if done {
            failedAt[w.windowID] = nil
        } else {
            if failedAt.count > 50 { failedAt.removeAll() }
            failedAt[w.windowID] = Date()
            requestAccessibilityOnce()
            diagnose(w, app: app)
        }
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
        if lastDiagnosis.count > 50 { lastDiagnosis.removeAll() }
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
        if moveTimes.count > 100 {   // forget windows that haven't been moved lately
            moveTimes = moveTimes.filter { $0.value.last.map { $0.timeIntervalSinceNow > -15 } ?? false }
        }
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
        if !settings.enabled { tick() }   // not polling while disabled; refresh the list now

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
        if #available(macOS 13.0, *) {
            let login = item("Launch at Login", #selector(toggleLaunchAtLogin))
            switch SMAppService.mainApp.status {
            case .enabled: login.state = .on
            case .requiresApproval: login.state = .mixed   // registered, awaiting approval in Settings
            default: login.state = .off
            }
            menu.addItem(login)
        }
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
        if !settings.enabled { restoreMoved(); updateCovers([]) }
        updateIcon(); tick(); schedule()
    }
    @objc private func openAccessibilitySettings() {
        askedForAccessibility = false
        failedAt.removeAll()
        requestAccessibilityOnce()
        NSWorkspace.shared.open(URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @available(macOS 13.0, *)
    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        do {
            if service.status == .notRegistered || service.status == .notFound {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            NSLog("NeverOnTop: launch-at-login change failed: \(error)")
        }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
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
