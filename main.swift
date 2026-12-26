// Sill: a Windows-style taskbar along the bottom of the main screen.
import AppKit
import SwiftUI
import ScreenCaptureKit
import ApplicationServices
import CoreWLAN
import IOBluetooth
import CoreLocation

// Private but stable (AltTab and others use it): the CGWindowID behind an AX window, to match it with its thumbnail.
@_silgen_name("_AXUIElementGetWindow") func _AXUIElementGetWindow(_ e: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Brings one window of an app to the front and leaves its other windows where they are. macOS has no public call for that
/// (making the app frontmost brings them all), so this is what AltTab does. False when the system no longer has these calls.
func focusOnly(_ wid: CGWindowID, pid: pid_t) -> Bool {
    typealias GetPSN = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    typealias SetFront = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    typealias Post = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError
    let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    guard wid != 0, let get = dlsym(dlopen(nil, RTLD_NOW), "GetProcessForPID"), let front = dlsym(sky, "_SLPSSetFrontProcessWithOptions"),
          let post = dlsym(sky, "SLPSPostEventRecordTo") else { return false }
    var psn = ProcessSerialNumber()
    guard unsafeBitCast(get, to: GetPSN.self)(pid, &psn) == noErr else { return false }
    _ = unsafeBitCast(front, to: SetFront.self)(&psn, wid, 0x200)   // 0x200: as if the user had clicked that window
    var record = [UInt8](repeating: 0, count: 0xf8), id = wid       // the "make this the key window" record, pressed then released
    record[0x04] = 0xf8; record[0x3a] = 0x10
    memcpy(&record[0x3c], &id, 4); memset(&record[0x20], 0xff, 0x10)
    for phase: UInt8 in [1, 2] { record[0x08] = phase; _ = unsafeBitCast(post, to: Post.self)(&psn, &record) }
    return true
}

enum ClickAction: Equatable { case launch, hide, activate, pick }

func bringAllForward(_ pid: pid_t) {
    // AX "frontmost" works from a background app; NSRunningApplication.activate is refused since macOS 14
    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
}

func windowID(_ w: AXUIElement) -> CGWindowID { var id: CGWindowID = 0; _ = _AXUIElementGetWindow(w, &id); return id }

/// Only this window comes forward. The fallback brings the whole app, every window of it.
func bringForward(_ w: AXUIElement, pid: pid_t) {
    if !focusOnly(windowID(w), pid: pid) { bringAllForward(pid) }
    AXUIElementPerformAction(w, kAXRaiseAction as CFString)
}

/// Presses a File-menu item without lifting the app's other windows.
@MainActor func pressCommand(_ title: String, pid: pid_t) {
    func press() { if let i = Bar.fileMenuItems(pid).first(where: { $0.title == title })?.item { AXUIElementPerformAction(i, kAXPressAction as CFString) } }
    let windows = axWindows(pid), before = Set(windows.map(windowID))
    let main = windows.first { !(attr($0, kAXMinimizedAttribute) as? Bool ?? false) }
    guard let main, !(NSRunningApplication(processIdentifier: pid)?.isHidden ?? false) else {   // nothing on screen to lift
        bringAllForward(pid)
        return DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { press() }   // some apps only enable their menu items once they are in front
    }
    guard title.hasPrefix("New"), !title.contains("Tab") else {   // a tab or an "Open…" panel belongs to the app's front window
        bringForward(main, pid: pid)
        return DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { press() }
    }
    press()
    Task {
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if let new = axWindows(pid).first(where: { !before.contains(windowID($0)) }) { return bringForward(new, pid: pid) }
        }
        bringForward(main, pid: pid)   // a new note or the like: it is in the front window
    }
}

/// Windows taskbar behaviour: click opens, click again on the front app hides it, and an app with several windows shows them to pick from.
func clickAction(running: Bool, frontmost: Bool, hidden: Bool, windows: Int = 1) -> ClickAction {
    if !running { return .launch }
    if windows > 1 { return .pick }
    return frontmost && !hidden ? .hide : .activate
}

let barHeight: CGFloat = 48

struct Tile: Identifiable {
    let id: String          // bundle id, or the app's path when it has none
    let url: URL
    let name: String
    let icon: NSImage
    var app: NSRunningApplication?
    var windows = 0
    var badge: String?
}

struct Win: Identifiable {
    let id: Int
    let wid: CGWindowID
    let title: String
    let ax: AXUIElement
    let minimized: Bool
    var image: CGImage?
}

func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
}

func axWindows(_ pid: pid_t) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)   // a hung app must not freeze the bar
    let ws = attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    return ws.filter { attr($0, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole as String }
}

/// Badge text ("7") per app name, read from the (hidden) Dock's tiles.
func dockBadges() -> [String: String] {
    guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return [:] }
    let d = AXUIElementCreateApplication(dock.processIdentifier)
    AXUIElementSetMessagingTimeout(d, 0.25)
    var out: [String: String] = [:]
    for list in attr(d, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        for item in attr(list, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            if let t = attr(item, kAXTitleAttribute) as? String, let b = attr(item, "AXStatusLabel") as? String, !b.isEmpty { out[t] = b }
        }
    }
    return out
}

// Apps in these folders, by name, one per name. A link that points at an app counts (Adobe's "Adobe Creative Cloud"); uninstallers don't.
func appsIn(_ dirs: [String]) -> [URL] {
    let fm = FileManager.default
    let found: [URL] = dirs.flatMap { d in (try? fm.contentsOfDirectory(atPath: d))?.map { URL(fileURLWithPath: d).appendingPathComponent($0) } ?? [] }
    let apps: [URL] = found.map { $0.pathExtension == "app" ? $0 : $0.resolvingSymlinksInPath() }
        .filter { $0.pathExtension == "app" && !$0.lastPathComponent.contains("Uninstall") }
    func name(_ u: URL) -> String { u.deletingPathExtension().lastPathComponent }
    return apps.sorted { name($0).localizedCaseInsensitiveCompare(name($1)) == .orderedAscending }
        .reduce(into: [URL]()) { out, u in if out.last?.lastPathComponent != u.lastPathComponent { out.append(u) } }
}
// Folders inside an apps folder (Utilities, "Adobe Photoshop 2027", ...): vendors keep their apps one level down.
func subfolders(_ d: String) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: d))?.filter { !$0.hasSuffix(".app") }.map { d + "/" + $0 } ?? []
}

@MainActor final class Bar: ObservableObject {
    @Published var pinned: [Tile] = []
    @Published var running: [Tile] = []
    @Published var front: pid_t = 0
    @Published var preview: Tile?
    @Published var wins: [Win] = []
    @Published var hovered: String?
    var anchors: [String: CGRect] = [:]
    var barPanel: NSPanel!
    var previewPanel: NSPanel!
    private var icons: [String: NSImage] = [:]
    private var hoverTask: Task<Void, Never>?
    private var inPreview = false
    /// Finder stays off the bar: Sift is the file browser.
    let hiddenIDs: Set<String> = ["com.apple.finder", "local.rail"]

    /// `--snap … --pins a,b`: pins for a README picture, never saved
    var pinOverride: [String]?

    var pins: [String] {
        get { pinOverride ?? UserDefaults.standard.stringArray(forKey: "pins") ?? ["local.sift", "com.apple.Safari", "com.apple.Music", "com.apple.MobileSMS"] }
        set { UserDefaults.standard.set(newValue, forKey: "pins"); refresh() }
    }

    /// The Start panel's list. Read again each time the panel opens, so a newly installed app is there.
    @Published var allApps: [URL] = []
    func loadApps() {
        let top = ["/Applications", NSHomeDirectory() + "/Applications"]
        allApps = appsIn(top + top.flatMap(subfolders) + ["/System/Applications", "/System/Applications/Utilities"])
    }

    // MARK: Start panel (a panel, not an NSMenu: a menu taller than the screen auto-scrolls while the cursor sits on the button)

    @Published var appsOpen = false
    var appsPanel: NSPanel!
    private var appsClosedAt = Date.distantPast

    func toggleApps() {
        // A click on the button first closes the panel (it loses focus), then lands here: don't reopen it
        if appsOpen || Date().timeIntervalSince(appsClosedAt) < 0.3 { return closeApps() }
        closePreview()
        appsOpen = true
        guard let a = anchors["apps"] else { return }
        let size = NSSize(width: 340, height: min(620, barPanel.screen.map { $0.visibleFrame.height - 20 } ?? 620))
        appsPanel.setFrame(NSRect(x: barPanel.frame.minX + a.minX, y: barPanel.frame.maxY + 6, width: size.width, height: size.height), display: true)
        loadApps()
        appsPanel.makeKeyAndOrderFront(nil)
    }

    func closeApps() {
        if appsOpen { appsClosedAt = Date() }
        appsOpen = false
        appsPanel.orderOut(nil)
    }

    func launch(_ url: URL) {
        closeApps()
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }

    // MARK: keep windows off the bar (Apple's Dock is hidden, so macOS no longer does it)

    /// Shrinks (or, when it won't shrink, lifts) windows whose bottom runs under the bar on the main screen.
    func fitWindows(onlyFront: Bool) {
        guard let screen = NSScreen.screens.first else { return }
        let top = barPanel.frame.height   // AX uses top-left coordinates on the main screen
        let barTop = screen.frame.height - top
        (ResizeStop.barTop, ResizeStop.width) = (barPanel.isVisible ? barTop : .infinity, screen.frame.width)
        guard AXIsProcessTrusted(), NSEvent.pressedMouseButtons == 0 else { return }   // never fight a window being dragged
        let apps = onlyFront ? [NSWorkspace.shared.frontmostApplication].compactMap { $0 }
                             : NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        for app in apps where !hiddenIDs.contains(app.bundleIdentifier ?? "") || app.bundleIdentifier == "com.apple.finder" {
            for w in axWindows(app.processIdentifier) {
                guard let f = frame(of: w), attr(w, "AXFullScreen") as? Bool != true,
                      f.minX < screen.frame.width, f.maxX > 0,   // on the main screen
                      f.minY < barTop, f.maxY > barTop + 1 else { continue }
                setSize(w, CGSize(width: f.width, height: barTop - f.minY))
                if let g = frame(of: w), g.maxY > barTop + 1 {   // has a minimum height: move it up instead
                    setPosition(w, CGPoint(x: g.minX, y: max(screen.frame.height - screen.visibleFrame.maxY, barTop - g.height)))
                }
            }
        }
    }

    /// Cascade, stack or tile every open window on the main screen, between the menu bar and the bar.
    func arrange(_ how: Arrange) {
        guard AXIsProcessTrusted(), let screen = NSScreen.screens.first else { return }
        let top = screen.frame.height - screen.visibleFrame.maxY, barTop = screen.frame.height - barPanel.frame.height
        let windows = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isHidden }
            .flatMap { axWindows($0.processIdentifier) }
            .filter { w in
                guard let f = frame(of: w), attr(w, kAXMinimizedAttribute) as? Bool != true, attr(w, "AXFullScreen") as? Bool != true else { return false }
                return f.midX >= 0 && f.midX < screen.frame.width   // on the main screen
            }
        let frames = arrangement(how, count: windows.count, in: CGRect(x: 0, y: top, width: screen.frame.width, height: barTop - top))
        for (w, f) in zip(windows, frames) {
            setPosition(w, f.origin); setSize(w, f.size)
            setPosition(w, f.origin)   // again: some windows only take the size once they are in place
        }
    }

    /// Windows' "Show the desktop": hides every app; the same menu item then brings back the ones it hid.
    @Published var hiddenForDesktop: [NSRunningApplication] = []
    func toggleDesktop() {
        if hiddenForDesktop.isEmpty {
            hiddenForDesktop = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isHidden }
            NSWorkspace.shared.hideOtherApplications()
        } else {
            hiddenForDesktop.forEach { $0.unhide() }
            hiddenForDesktop = []
        }
    }

    private func frame(of w: AXUIElement) -> CGRect? {
        guard let pv = attr(w, kAXPositionAttribute), let sv = attr(w, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p); AXValueGetValue(sv as! AXValue, .cgSize, &sz)
        return CGRect(origin: p, size: sz)
    }
    private func setSize(_ w: AXUIElement, _ v: CGSize) {
        var v = v
        if let a = AXValueCreate(.cgSize, &v) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, a) }
    }
    private func setPosition(_ w: AXUIElement, _ v: CGPoint) {
        var v = v
        if let a = AXValueCreate(.cgPoint, &v) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, a) }
    }

    // MARK: Trash

    @Published var trashFull = false
    let trashURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")

    func refreshTrash() {
        // ~/.Trash can't be listed without Full Disk Access, but its size can be read: APFS gives a folder
        // 64 bytes + 32 per entry, so more than 96 (room for .DS_Store) means something is in it.
        // shortcut: relies on APFS folder sizes; on another file system it may always look full or empty.
        let size = (try? FileManager.default.attributesOfItem(atPath: trashURL.path)[.size] as? Int) ?? 0
        let full = size > 96
        if full != trashFull { trashFull = full }
    }

    func openTrash() {
        closePreview()
        if let sift = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "local.sift") {
            NSWorkspace.shared.open([trashURL], withApplicationAt: sift, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(trashURL)
        }
    }

    func emptyTrash() {
        let a = NSAlert()
        a.window.styleMask.insert(.nonactivatingPanel)   // takes clicks without Sill in front: macOS may refuse to activate it, and then the first click was lost
        a.messageText = "Empty the Trash?"
        a.informativeText = "Everything in the Trash is deleted for good. This can't be undone."
        a.addButton(withTitle: "Empty Trash"); a.addButton(withTitle: "Cancel")
        a.buttons[0].hasDestructiveAction = true
        guard a.runModal() == .alertFirstButtonReturn else { return }
        // Finder empties it the same way the Dock does (locked and in-use items included).
        // Off the main thread: a big Trash takes Finder seconds, and the bar stood still until it was done.
        DispatchQueue.global().async {
            var err: NSDictionary?
            NSAppleScript(source: "tell application \"Finder\" to empty trash")?.executeAndReturnError(&err)
            if let err { NSLog("Sill: empty trash failed: \(err)") }
            DispatchQueue.main.async { self.refreshTrash() }
        }
    }

    func icon(_ id: String, _ url: URL) -> NSImage {
        // Kept by the app's change date too, so a rebuilt or updated app shows its new icon
        let changed = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        let key = id + "|\(changed?.timeIntervalSince1970 ?? 0)"
        if let i = icons[key] { return i }
        let i = NSWorkspace.shared.icon(forFile: url.path)
        if changed != nil { icons[key] = i }   // an app that is missing for a moment (being replaced by an update) gets a blank: don't keep that one
        return i
    }

    func refresh() {
        let trusted = AXIsProcessTrusted()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !hiddenIDs.contains($0.bundleIdentifier ?? "") }
        let badges = trusted ? dockBadges() : [:]
        func id(_ a: NSRunningApplication) -> String { a.bundleIdentifier ?? a.bundleURL?.path ?? "\(a.processIdentifier)" }
        func tile(_ id: String, _ url: URL, _ app: NSRunningApplication?) -> Tile {
            let name = app?.localizedName ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            return Tile(id: id, url: url, name: name, icon: icon(id, url), app: app,
                        windows: app.map { trusted ? axWindows($0.processIdentifier).count : 0 } ?? 0, badge: badges[name])
        }
        let pins = self.pins
        pinned = pins.compactMap { p in
            let app = apps.first { id($0) == p }
            guard let url = app?.bundleURL ?? (p.hasPrefix("/") ? URL(fileURLWithPath: p) : NSWorkspace.shared.urlForApplication(withBundleIdentifier: p)) else { return nil }
            return tile(p, url, app)
        }
        running = apps.filter { !pins.contains(id($0)) }.compactMap { a in a.bundleURL.map { tile(id(a), $0, a) } }
        front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        refreshTrash()
    }

    func click(_ t: Tile) {
        let action = clickAction(running: t.app != nil, frontmost: t.app?.processIdentifier == front, hidden: t.app?.isHidden ?? false, windows: t.windows)   // windows is 0 without Accessibility
        if action != .pick { closePreview() }
        switch action {
        case .pick: hoverTask?.cancel(); Task { await showPreview(t) }
        case .hide: t.app?.hide()
        // openApplication on a running app activates it and sends "reopen", like a Dock click (brings back a window if none)
        case .launch, .activate: NSWorkspace.shared.openApplication(at: t.url, configuration: .init())
        }
    }

    func togglePin(_ t: Tile) {
        var p = pins
        if let i = p.firstIndex(of: t.id) { p.remove(at: i) } else { p.append(t.id) }
        pins = p
    }

    /// The pin being dragged, so the others can make room as it passes over them.
    var dragging: String?

    func movePin(_ id: String, onto target: String) {
        var p = pins
        guard id != target, let from = p.firstIndex(of: id), let to = p.firstIndex(of: target) else { return }
        p.move(fromOffsets: [from], toOffset: to > from ? to + 1 : to)
        pins = p
    }

    func movePin(_ id: String, by d: Int) {
        var p = pins
        guard let i = p.firstIndex(of: id), p.indices.contains(i + d) else { return }
        p.swapAt(i, i + d); pins = p
    }

    // MARK: app commands on right-click (the app's own File-menu "New…" / "Open…" items, like Windows jump lists)

    @Published var commands: [String: [String]] = [:]

    /// shortcut: matches English titles ("New", "Open", "Reopen"); other languages get no commands until this reads menu shortcuts instead.
    nonisolated static func fileMenuItems(_ pid: pid_t) -> [(title: String, item: AXUIElement)] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let bar = attr(app, kAXMenuBarAttribute), let tops = attr(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement], tops.count > 2,
              let menu = (attr(tops[2], kAXChildrenAttribute) as? [AXUIElement])?.first,   // after the Apple menu and the app's own: File
              let items = attr(menu, kAXChildrenAttribute) as? [AXUIElement] else { return [] }
        return items.compactMap { i -> (String, AXUIElement)? in
            guard let t = attr(i, kAXTitleAttribute) as? String, ["New", "Open", "Reopen"].contains(where: { t.hasPrefix($0) }),
                  (attr(i, kAXChildrenAttribute) as? [AXUIElement] ?? []).isEmpty else { return nil }   // no submenus
            return (t, i)
        }.prefix(10).map { $0 }
    }

    func loadCommands(_ t: Tile) {
        guard let app = t.app, AXIsProcessTrusted() else { return }
        commands[t.id] = Bar.fileMenuItems(app.processIdentifier).map(\.title)
    }

    func run(_ title: String, in t: Tile) {
        guard let pid = t.app?.processIdentifier else { return }
        closePreview()
        pressCommand(title, pid: pid)
    }

    // MARK: previews

    func hoverTile(_ t: Tile, _ inside: Bool) {
        hovered = inside ? t.id : (hovered == t.id ? nil : hovered)
        hoverTask?.cancel()
        if inside { loadCommands(t) }   // ready before a right-click
        guard inside, t.app != nil else { return scheduleClose() }
        let wait = preview == nil ? 450 : 60   // once a preview is open, moving along the bar switches at once
        hoverTask = Task { try? await Task.sleep(for: .milliseconds(wait)); if !Task.isCancelled { await showPreview(t) } }
    }

    func hoverPreview(_ inside: Bool) {
        inPreview = inside
        if inside { hoverTask?.cancel() } else { scheduleClose() }
    }

    private func scheduleClose() {
        hoverTask = Task { try? await Task.sleep(for: .milliseconds(300)); if !Task.isCancelled && !inPreview { closePreview() } }
    }

    func closePreview() { hoverTask?.cancel(); preview = nil; wins = []; previewPanel.orderOut(nil) }

    func showPreview(_ t: Tile) async {
        guard let app = t.app, AXIsProcessTrusted() else { return }
        let found = axWindows(app.processIdentifier).enumerated().map { i, w -> Win in
            var wid: CGWindowID = 0
            _ = _AXUIElementGetWindow(w, &wid)
            return Win(id: i, wid: wid, title: attr(w, kAXTitleAttribute) as? String ?? t.name, ax: w,
                       minimized: attr(w, kAXMinimizedAttribute) as? Bool ?? false)
        }
        guard !found.isEmpty else { return closePreview() }
        preview = t; wins = found
        placePreview(over: t.id)
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return }
        for w in found {
            guard let sw = content.windows.first(where: { $0.windowID == w.wid }), sw.frame.width > 0 else { continue }
            let cfg = SCStreamConfiguration()
            cfg.width = 480; cfg.height = max(1, Int(480 * sw.frame.height / sw.frame.width))
            cfg.showsCursor = false
            let img = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: sw), configuration: cfg)
            guard preview?.id == t.id, let i = wins.firstIndex(where: { $0.wid == w.wid }) else { return }
            wins[i].image = img
        }
    }

    func placePreview(over id: String) {
        guard let view = previewPanel.contentView, let a = anchors[id] else { return }
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        let screen = barPanel.frame
        let x = min(max(screen.minX + a.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
        previewPanel.setFrame(NSRect(x: x, y: screen.maxY + 6, width: size.width, height: size.height), display: true)
        previewPanel.orderFrontRegardless()
    }

    func raise(_ w: Win) {
        guard let app = preview?.app else { return }
        AXUIElementSetAttributeValue(w.ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        bringForward(w.ax, pid: app.processIdentifier)
        closePreview()
    }
}

// MARK: views

struct TileButton: View {
    @ObservedObject var bar: Bar
    let t: Tile
    let wide: Bool

    var body: some View {
        let active = t.app != nil && t.app?.processIdentifier == bar.front && !(t.app?.isHidden ?? false)
        let fill: Double = active ? 0.28 : bar.hovered == t.id ? 0.18 : t.app != nil ? 0.09 : 0
        HStack(spacing: 8) {
            Image(nsImage: t.icon).resizable().frame(width: 26, height: 26)
                .overlay(alignment: .topTrailing) { if !wide, let b = t.badge { Badge(text: b).offset(x: 6, y: -6) } }
            if wide {
                Text(t.windows > 1 ? "\(t.windows)  \(t.name)" : t.name).font(.system(size: 14)).lineLimit(1)
                Spacer(minLength: 0)
                if let b = t.badge { Badge(text: b) }
                if t.windows > 1 {
                    Button { Task { await bar.showPreview(t) } } label: { Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)) }
                        .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, wide ? 10 : 7)
        .frame(minWidth: wide ? 60 : nil, maxWidth: wide ? 220 : nil, minHeight: 38, maxHeight: 38)
        .background(Color.white.opacity(fill), in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .bottom) { if t.app != nil && !wide { Capsule().fill(.white.opacity(0.7)).frame(width: 6, height: 3).offset(y: -1) } }
        .contentShape(Rectangle())
        .onTapGesture { bar.click(t) }
        .modifier(PinDrag(bar: bar, id: t.id, on: !wide && bar.pins.contains(t.id)))
        .onHover { bar.hoverTile(t, $0) }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bar.anchors[t.id] = $0 }
        .help(t.name)
        .contextMenu {
            if t.app != nil, let cmds = bar.commands[t.id], !cmds.isEmpty {
                ForEach(cmds, id: \.self) { c in Button(c) { bar.run(c, in: t) } }
                Divider()
            } else if t.app == nil {
                Button("Open") { bar.click(t) }
                Divider()
            }
            Button(bar.pins.contains(t.id) ? "Unpin from Sill" : "Pin to Sill") { bar.togglePin(t) }
            if bar.pins.contains(t.id) {
                Button("Move Left") { bar.movePin(t.id, by: -1) }
                Button("Move Right") { bar.movePin(t.id, by: 1) }
            }
            if let app = t.app {
                Divider()
                Button("Quit") { app.terminate() }
            }
        }
    }
}

/// Drag a pinned icon along the pins to reorder them (a plain text payload: no files are involved).
struct PinDrag: ViewModifier {
    let bar: Bar, id: String, on: Bool
    func body(content: Content) -> some View {
        if on {
            content
                .onDrag { bar.closePreview(); bar.dragging = id; return NSItemProvider(object: id as NSString) }
                    preview: { Color.clear.frame(width: 1, height: 1) }   // no floating copy: the icons themselves slide into place
                .onDrop(of: [.text], delegate: PinDrop(bar: bar, target: id))
        } else { content }
    }
}

struct PinDrop: DropDelegate {
    let bar: Bar, target: String
    func dropEntered(info: DropInfo) {
        guard let d = bar.dragging, d != target else { return }
        withAnimation(.easeOut(duration: 0.15)) { bar.movePin(d, onto: target) }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool { bar.dragging = nil; return true }
}

struct Badge: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
            .background(Color.red, in: Capsule())
    }
}

/// The apps menu at the left, lit up on hover like the app buttons.
struct AppsButton: View {
    @ObservedObject var bar: Bar
    @State private var hover = false
    var body: some View {
        Image(systemName: "square.grid.2x2.fill").font(.system(size: 18))
            .frame(width: 42, height: 38)
            .background(Color.white.opacity(bar.appsOpen ? 0.28 : hover ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .onTapGesture { bar.toggleApps() }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bar.anchors["apps"] = $0 }
            .help("Apps")
    }
}

/// Windows' three ways to lay out the open windows. Gives one frame per window, in `area`.
enum Arrange { case cascade, stacked, sideBySide }
func arrangement(_ how: Arrange, count: Int, in area: CGRect) -> [CGRect] {
    guard count > 0 else { return [] }
    switch how {
    case .cascade:   // same size, each a step down and right of the one before, starting over when the steps run out
        let size = CGSize(width: area.width * 0.7, height: area.height * 0.7)
        let steps = max(1, Int(min(area.width - size.width, area.height - size.height) / 28) + 1)
        return (0..<count).map { CGRect(origin: CGPoint(x: area.minX + CGFloat($0 % steps) * 28, y: area.minY + CGFloat($0 % steps) * 28), size: size) }
    case .stacked, .sideBySide:   // a grid: stacked fills rows first (up to 4), side by side fills columns first
        let lines = min(count, 4), across = (count + lines - 1) / lines
        let (rows, cols) = how == .stacked ? (lines, across) : (across, lines)
        let w = area.width / CGFloat(cols), h = area.height / CGFloat(rows)
        return (0..<count).map { i in
            let (r, c) = how == .stacked ? (i % rows, i / rows) : (i / cols, i % cols)
            return CGRect(x: area.minX + CGFloat(c) * w, y: area.minY + CGFloat(r) * h, width: w, height: h)
        }
    }
}

/// macOS lets a window grow under the bar while its bottom edge is dragged (fitWindows only tidies up afterwards).
/// This holds the pointer at the bar's top for the length of such a drag, so the edge stops there.
enum ResizeStop {
    nonisolated(unsafe) static var barTop = CGFloat.infinity, width = CGFloat.infinity   // the bar's top and the main screen's width, kept current by fitWindows
    nonisolated(unsafe) static var limit: CGFloat?   // the lowest the pointer may go in the drag that is on; nil when it is not a bottom-edge resize
    nonisolated(unsafe) static var tap: CFMachPort?

    /// The lowest the pointer may go in a drag that starts at `point` (top-left coordinates): only for a drag that starts on the bottom edge
    /// or a bottom corner of the frontmost window there, and only when that window is still above the bar.
    static func limit(for point: CGPoint, windows: [CGRect], barTop: CGFloat, width: CGFloat) -> CGFloat? {
        guard point.x >= 0, point.x < width,   // the bar is on the main screen
              let w = windows.first(where: { $0.insetBy(dx: -6, dy: -6).contains(point) }),
              abs(point.y - w.maxY) <= 6, w.maxY <= barTop + 1 else { return nil }
        return barTop - (w.maxY - point.y)
    }

    /// Other apps' windows, front to back.
    static func windows() -> [CGRect] {
        let me = getpid()
        let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return all.filter { $0[kCGWindowLayer as String] as? Int == 0 && $0[kCGWindowOwnerPID as String] as? Int32 != me }
            .compactMap { ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }
    }

    static func start() {
        let mask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue | 1 << CGEventType.leftMouseDragged.rawValue | 1 << CGEventType.leftMouseUp.rawValue)
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, _ in
            switch type {
            case .leftMouseDown: ResizeStop.limit = ResizeStop.limit(for: event.location, windows: ResizeStop.windows(), barTop: ResizeStop.barTop, width: ResizeStop.width)
            case .leftMouseDragged:
                if let limit = ResizeStop.limit, event.location.y > limit {
                    let held = CGPoint(x: event.location.x, y: limit)
                    CGWarpMouseCursorPosition(held)
                    CGAssociateMouseAndMouseCursorPosition(1)   // without this the pointer freezes for a moment after being put back
                    event.location = held
                }
            case .leftMouseUp: ResizeStop.limit = nil
            case .tapDisabledByTimeout, .tapDisabledByUserInput: if let tap = ResizeStop.tap { CGEvent.tapEnable(tap: tap, enable: true) }
            default: break
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: nil)
        guard let tap else { return }   // no Accessibility permission: windows are still tidied after the drag
        // Its own thread: every click and drag on the Mac passes through here, and must never wait for the bar's own work
        Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CFRunLoopRun()
        }.start()
    }
}

/// Windows-style Start panel: search box, then every app; Return opens the first match, Esc closes.
struct AppsPanelView: View {
    @ObservedObject var bar: Bar
    @State private var query = ""
    @State private var hovered: URL?
    @FocusState private var focused: Bool

    var matches: [URL] {
        query.isEmpty ? bar.allApps : bar.allApps.filter { $0.deletingPathExtension().lastPathComponent.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search apps", text: $query)
                .textFieldStyle(.plain).font(.system(size: 15))
                .padding(10).background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                .focused($focused)
                .onSubmit { if let u = matches.first { bar.launch(u) } }
                .onExitCommand { bar.closeApps() }
                .padding(12)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(matches, id: \.self) { url in
                        HStack(spacing: 10) {
                            Image(nsImage: bar.icon(url.path, url)).resizable().frame(width: 24, height: 24)
                            Text(url.deletingPathExtension().lastPathComponent).font(.system(size: 13)).lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.white.opacity(hovered == url ? 0.15 : 0), in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                        .onHover { hovered = $0 ? url : (hovered == url ? nil : hovered) }
                        .onTapGesture { bar.launch(url) }
                    }
                }.padding(.horizontal, 6)
            }
            Divider()
            HStack {
                Spacer()
                Button { NSApp.terminate(nil) } label: { Label("Quit Sill", systemImage: "power") }.buttonStyle(.plain).foregroundStyle(.secondary)
            }.padding(10)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
        .environment(\.colorScheme, .dark)
        .onChange(of: bar.appsOpen) { if bar.appsOpen { query = ""; focused = true } }
    }
}

/// Trash at the end of the pins: click opens it in Sift, drop files to trash them, right-click to empty.
struct TrashButton: View {
    @ObservedObject var bar: Bar
    @State private var hover = false
    @State private var targeted = false
    var body: some View {
        Image(nsImage: NSImage(named: bar.trashFull ? NSImage.trashFullName : NSImage.trashEmptyName)!)
            .resizable().frame(width: 26, height: 26)
            .padding(.horizontal, 7)
            .frame(minHeight: 38, maxHeight: 38)
            .background(Color.white.opacity(targeted ? 0.28 : hover ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .onTapGesture { bar.openTrash() }
            .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }
                        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
                        DispatchQueue.main.async { bar.refreshTrash() }
                    }
                }
                return true
            }
            .help("Trash")
            .contextMenu {
                Button("Open") { bar.openTrash() }
                Button("Empty Trash…") { bar.emptyTrash() }
            }
    }
}

struct BarView: View {
    @ObservedObject var bar: Bar
    @ObservedObject var tray: Tray
    var body: some View {
        HStack(spacing: 6) {
            AppsButton(bar: bar)
            ForEach(bar.pinned) { TileButton(bar: bar, t: $0, wide: false) }
            TrashButton(bar: bar)
            if !bar.running.isEmpty { Rectangle().fill(.white.opacity(0.2)).frame(width: 1, height: 26).padding(.horizontal, 4) }
            ForEach(bar.running) { TileButton(bar: bar, t: $0, wide: true) }
            Spacer(minLength: 0)
            TrayIcons(tray: tray)
            TimelineView(.everyMinute) { ctx in
                VStack(alignment: .trailing, spacing: 0) {
                    Text(ctx.date, format: .dateTime.hour().minute())
                    Text(ctx.date, format: .dateTime.month(.defaultDigits).day().year()).foregroundStyle(.secondary)
                }.font(.system(size: 12)).padding(.horizontal, 10)
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())   // so the empty part of the bar takes the right-click too
        .contextMenu {   // Windows' taskbar menu; buttons with their own menu keep theirs
            ForEach(TrayKind.allCases) { k in
                Toggle("Show \(k.title) button", isOn: Binding(get: { !tray.hidden.contains(k.rawValue) }, set: { tray.show(k, $0) }))
            }
            Divider()
            Button("Cascade windows") { bar.arrange(.cascade) }
            Button("Show windows stacked") { bar.arrange(.stacked) }
            Button("Show windows side by side") { bar.arrange(.sideBySide) }
            Button(bar.hiddenForDesktop.isEmpty ? "Show the desktop" : "Show open windows") { bar.toggleDesktop() }
            Divider()
            Button("Activity Monitor") {
                NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"), configuration: .init())
            }
            Divider()
            Button("Quit Sill") { NSApp.terminate(nil) }
        }
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.35))
        .environment(\.colorScheme, .dark)
    }
}

struct PreviewView: View {
    @ObservedObject var bar: Bar
    @State private var hovered: Int?   // the window under the pointer, lit up like a taskbar button
    var body: some View {
        if let t = bar.preview {
            VStack(spacing: 12) {
                HStack(spacing: 8) { Image(nsImage: t.icon).resizable().frame(width: 20, height: 20); Text(t.name).font(.headline) }
                HStack(alignment: .top, spacing: 16) {
                    ForEach(bar.wins) { w in
                        VStack(spacing: 6) {
                            Group {
                                if let img = w.image { Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fit) }
                                else { Image(nsImage: t.icon).resizable().frame(width: 64, height: 64).opacity(w.minimized ? 0.5 : 1) }
                            }.frame(width: 200, height: 130)
                            Text(w.title.isEmpty ? t.name : w.title).font(.system(size: 12)).lineLimit(1).frame(maxWidth: 200)
                        }
                        .padding(6).background(Color.white.opacity(hovered == w.id ? 0.18 : 0.001), in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
                        .onHover { hovered = $0 ? w.id : (hovered == w.id ? nil : hovered) }
                        .onTapGesture { bar.raise(w) }
                    }
                }
            }
            .padding(16)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            .environment(\.colorScheme, .dark)
            .onHover { bar.hoverPreview($0) }
            .onChange(of: bar.wins.count) { hovered = nil; if let t = bar.preview { bar.placePreview(over: t.id) } }   // another app's windows: nothing is lit yet
        }
    }
}

final class BarPanel: NSPanel {
    var keyable = false
    override var canBecomeKey: Bool { keyable }   // only the tray panel takes keys (for its slider); it still doesn't activate Sill
}

@MainActor func makePanel<V: View>(_ view: V, keyable: Bool = false) -> NSPanel {
    let p = BarPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)   // above Apple's Dock, which sits underneath to keep windows clear of the bar
    p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]   // None: just leaving out fullScreenAuxiliary still shows the bar over fullscreen apps
    p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
    p.keyable = keyable
    p.acceptsMouseMovedEvents = true
    p.contentView = NSHostingView(rootView: view)
    return p
}

@main @MainActor final class App: NSObject, NSApplicationDelegate {
    let bar = Bar()
    let tray = Tray()
    var timer: Timer?
    var fitTimer: Timer?

    static func main() {
        let args = CommandLine.arguments
        if args.contains("--askloc") {   // asks macOS for Location as the Wi-Fi panel's button does, and prints what happens for 8 seconds (testing)
            let m = CLLocationManager()
            print("location services on:", CLLocationManager.locationServicesEnabled(), "status before:", m.authorizationStatus.rawValue)
            m.requestWhenInUseAuthorization()
            for n in 1...8 { RunLoop.main.run(until: Date().addingTimeInterval(1)); print("after \(n)s status:", m.authorizationStatus.rawValue) }
            exit(0)
        }
        if args.contains("--wificheck") {   // may this copy see network names, and how many are in range? Asks for nothing. (testing)
            let wifi = CWWiFiClient.shared().interface(), named = (wifi?.cachedScanResults() ?? []).filter { $0.ssid != nil }.count
            print("location status:", CLLocationManager().authorizationStatus.rawValue, "current name known:", wifi?.ssid() != nil, "named networks from the last scan:", named); exit(0)
        }
        if let i = args.firstIndex(of: "--focusonly"), i + 2 < args.count {   // --focusonly <pid> <window id>: bring that one window forward (testing)
            let pid = pid_t(args[i + 1]) ?? 0, wid = CGWindowID(args[i + 2]) ?? 0
            print("focusOnly:", focusOnly(wid, pid: pid))
            for w in axWindows(pid) { var id: CGWindowID = 0; _ = _AXUIElementGetWindow(w, &id); if id == wid { AXUIElementPerformAction(w, kAXRaiseAction as CFString) } }   // as raise(_:) does
            exit(0)
        }
        if let i = args.firstIndex(of: "--command"), i + 2 < args.count {   // --command <pid> <File menu title>: what the right-click item does (testing)
            pressCommand(args[i + 2], pid: pid_t(args[i + 1]) ?? 0)
            RunLoop.main.run(until: Date().addingTimeInterval(3)); exit(0)
        }
        if args.contains("--btcheck") {   // what the Bluetooth list is built from, and the list itself (testing)
            for d in IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? [] {
                print("paired:", d.name ?? "-", "| …" + String((d.addressString ?? "").suffix(5)), "| class", d.classOfDevice, "| connected", d.isConnected(),
                      "| fresh", IOBluetoothDevice(addressString: d.addressString)?.isConnected() ?? false, "| handle", d.connectionHandle, "| rssi", d.rawRSSI(), "| lastSeen", d.recentAccessDate()?.timeIntervalSinceNow ?? 0)
            }
            let p = Process(), out = Pipe()
            (p.executableURL, p.arguments, p.standardOutput, p.standardError) = (URL(fileURLWithPath: "/usr/sbin/system_profiler"), ["SPBluetoothDataType", "-json"], out, FileHandle.nullDevice)
            let live = (try? p.run()) == nil ? [] : btConnected(out.fileHandleForReading.readDataToEndOfFile())
            print("macOS counts \(live.count) connected")
            print("list:", pairedList(live: live).map { "\($0.name)=\($0.connected ? "Connected" : "Connect")" }); exit(0)
        }
        if args.contains("--tapcheck") {   // can this copy hold the pointer (needs the Accessibility permission)? (testing)
            ResizeStop.start()
            print(ResizeStop.tap == nil ? "no tap: Accessibility permission missing" : "tap ok"); exit(0)
        }
        if args.contains("--selftest") {
            precondition(clickAction(running: false, frontmost: false, hidden: false) == .launch)
            precondition(clickAction(running: true, frontmost: true, hidden: false) == .hide)
            precondition(clickAction(running: true, frontmost: true, hidden: true) == .activate)
            precondition(clickAction(running: true, frontmost: false, hidden: false) == .activate)
            precondition(clickAction(running: true, frontmost: true, hidden: false, windows: 2) == .pick && clickAction(running: false, frontmost: false, hidden: false, windows: 2) == .launch)
            var order = ["a", "b", "c", "d"]   // movePin's index rule, dragging right then left
            order.move(fromOffsets: [0], toOffset: 2 + 1); precondition(order == ["b", "c", "a", "d"])
            order.move(fromOffsets: [2], toOffset: 0); precondition(order == ["a", "b", "c", "d"])
            precondition(wifiLevel(rssi: -50) == 1 && wifiLevel(rssi: -100) == 0.1 && wifiLevel(rssi: -70) == 0.5)
            let area = CGRect(x: 0, y: 30, width: 1200, height: 800)
            precondition(arrangement(.stacked, count: 2, in: area) == [CGRect(x: 0, y: 30, width: 1200, height: 400), CGRect(x: 0, y: 430, width: 1200, height: 400)], "stacked: rows")
            precondition(arrangement(.sideBySide, count: 3, in: area).map(\.minX) == [0, 400, 800] && arrangement(.sideBySide, count: 3, in: area)[2].height == 800, "side by side: columns")
            precondition(arrangement(.sideBySide, count: 6, in: area).last == CGRect(x: 300, y: 430, width: 300, height: 400), "more than four wrap into a grid")
            let fan = arrangement(.cascade, count: 12, in: area)
            precondition(fan[1].minX == 28 && fan[1].minY == 58 && fan.allSatisfy { area.contains($0) } && arrangement(.cascade, count: 0, in: area).isEmpty, "cascade stays on screen")
            let report = Data(#"{"SPBluetoothDataType":[{"device_connected":[{"Buds":{"device_address":"AA:BB:0C:4D:0A:01"}},{"Mouse":{"device_address":"11:22:33:44:55:66"}}],"device_not_connected":[{"Old":{"device_address":"99:99:99:99:99:99"}}]}]}"#.utf8)
            precondition(btConnected(report) == ["aa-bb-0c-4d-0a-01", "11-22-33-44-55-66"] && btConnected(Data("nonsense".utf8)).isEmpty, "the connected devices in macOS's Bluetooth report")
            let paired = [("Buds", 2), ("K380", 0), ("Buds", 1), ("Phone", 1), ("Phone", 0)]
            precondition(bestPerName(paired, name: \.0, rank: \.1).map { "\($0.0)\($0.1)" } == ["Buds1", "K3800", "Phone0"], "one Bluetooth row per name, the best one")
            // A drag from a window's bottom edge may go no lower than the bar; any other drag is left alone
            let win = [CGRect(x: 100, y: 100, width: 400, height: 300), CGRect(x: 0, y: 0, width: 1000, height: 900)]   // front to back
            func stop(_ x: CGFloat, _ y: CGFloat, _ w: [CGRect] = win) -> CGFloat? { ResizeStop.limit(for: CGPoint(x: x, y: y), windows: w, barTop: 1000, width: 1920) }
            precondition(stop(300, 398) == 998 && stop(300, 403) == 1003 && stop(497, 402) == 1002, "bottom edge and corner stop at the bar")
            precondition(stop(300, 250) == nil && stop(498, 250) == nil && stop(300, 102) == nil, "inside, side and top are not a bottom resize")
            precondition(stop(700, 899) == 999 && stop(300, 899) == 999 && stop(2500, 899) == nil, "the window behind; not on another screen")
            precondition(stop(300, 1099, [CGRect(x: 0, y: 500, width: 600, height: 600)]) == nil, "a window already under the bar is left alone")
            let t = NSTemporaryDirectory() + "sill-selftest-\(getpid())", fm = FileManager.default
            for d in ["/A/Kit/Paint.app", "/A/Kit/Uninstall Paint.app", "/A/Top.app", "/Else/Cloud.app"] { try! fm.createDirectory(atPath: t + d, withIntermediateDirectories: true) }
            try! fm.createSymbolicLink(atPath: t + "/A/Kit/Kit Cloud", withDestinationPath: t + "/Else/Cloud.app")
            precondition(appsIn([t + "/A"] + subfolders(t + "/A")).map(\.lastPathComponent) == ["Cloud.app", "Paint.app", "Top.app"])
            try? fm.removeItem(atPath: t)
            print("selftest ok"); return
        }
        let app = NSApplication.shared
        let d = App(); app.delegate = d
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        bar.barPanel = makePanel(BarView(bar: bar, tray: tray))
        bar.previewPanel = makePanel(PreviewView(bar: bar))
        tray.panel = makePanel(TrayPanelView(tray: tray), keyable: true)
        bar.appsPanel = makePanel(AppsPanelView(bar: bar), keyable: true)
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: bar.appsPanel, queue: .main) { [bar] _ in
            MainActor.assumeIsolated { bar.closeApps() }
        }
        tray.barFrame = { [bar] in bar.barPanel.frame }
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: tray.panel, queue: .main) { [tray] _ in
            MainActor.assumeIsolated { tray.close() }
        }
        place()
        bar.refresh()
        tray.refresh()
        bar.barPanel.orderFrontRegardless()

        // --menubar <txt>: list menu bar icons (name, x) for testing what Tuck hides
        if let i = CommandLine.arguments.firstIndex(of: "--menubar"), i + 1 < CommandLine.arguments.count {
            var lines: [String] = []
            for app in NSWorkspace.shared.runningApplications {
                let e = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(e, 0.25)
                guard let bar = attr(e, kAXExtrasMenuBarAttribute) else { continue }
                for item in attr(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    var p = CGPoint.zero
                    if let v = attr(item, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
                    let name = [kAXDescriptionAttribute, kAXTitleAttribute, kAXIdentifierAttribute].compactMap { attr(item, $0) as? String }.first { !$0.isEmpty } ?? "?"
                    lines.append("\(Int(p.x))\t\(app.localizedName ?? "?")\t\(name)")
                }
            }
            try? lines.joined(separator: "\n").write(toFile: CommandLine.arguments[i + 1], atomically: true, encoding: .utf8)
            NSApp.terminate(nil); return
        }

        // --shot <png>: capture the menu bar's right half with Sill's Screen Recording grant (for testing icon sizes)
        if let i = CommandLine.arguments.firstIndex(of: "--shot"), i + 1 < CommandLine.arguments.count, let screen = NSScreen.screens.first {
            let path = CommandLine.arguments[i + 1], f = screen.frame
            Task {
                let img = try? await SCScreenshotManager.captureImage(in: CGRect(x: f.width / 2, y: 0, width: f.width / 2, height: 34))
                if let img { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path)) }
                NSApp.terminate(nil)
            }
            return
        }

        // --region <png> <x> <y> <w> <h>: capture that part of the screen, measured from the top left (for testing other apps' menus)
        if let i = CommandLine.arguments.firstIndex(of: "--region"), i + 5 < CommandLine.arguments.count {
            let path = CommandLine.arguments[i + 1], n = (2...5).map { Double(CommandLine.arguments[i + $0]) ?? 0 }
            Task {
                let img = try? await SCScreenshotManager.captureImage(in: CGRect(x: n[0], y: n[1], width: n[2], height: n[3]))
                if let img { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path)) }
                NSApp.terminate(nil)
            }
            return
        }

        // --appsmenu <png>: open the Start panel, capture the bottom-left of the screen, close it (testing)
        if let i = CommandLine.arguments.firstIndex(of: "--appsmenu"), i + 1 < CommandLine.arguments.count, let screen = NSScreen.screens.first {
            let path = CommandLine.arguments[i + 1], f = screen.frame
            Task.detached {
                try? await Task.sleep(for: .seconds(1.5))
                let img = try? await SCScreenshotManager.captureImage(in: CGRect(x: 0, y: f.height - 700, width: 500, height: 700))
                if let img { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path)) }
                exit(0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.bar.toggleApps() }
            return
        }

        // --hovertest <png> [right]: park the cursor over the bar's middle (where the Dock sits underneath), optionally
        // right-click, capture the bottom of the screen, put the cursor back (testing whether the Dock reacts through Sill)
        if let i = CommandLine.arguments.firstIndex(of: "--hovertest"), i + 1 < CommandLine.arguments.count, let screen = NSScreen.screens.first {
            let path = CommandLine.arguments[i + 1], f = screen.frame, right = CommandLine.arguments.contains("right")
            let old = CGEvent(source: nil)?.location ?? .zero
            let spot = CGPoint(x: f.midX, y: f.height - 20)   // CG coordinates: y from the top
            CGWarpMouseCursorPosition(spot)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: spot, mouseButton: .left)?.post(tap: .cghidEventTap)
            if right {
                CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: spot, mouseButton: .right)?.post(tap: .cghidEventTap)
                CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: spot, mouseButton: .right)?.post(tap: .cghidEventTap)
            }
            Task.detached {
                try? await Task.sleep(for: .seconds(1.5))
                let img = try? await SCScreenshotManager.captureImage(in: CGRect(x: f.midX - 500, y: f.height - 260, width: 1000, height: 260))
                if let img { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path)) }
                if right { CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true)?.post(tap: .cghidEventTap); CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false)?.post(tap: .cghidEventTap) }   // Esc closes the menu
                CGWarpMouseCursorPosition(old)
                exit(0)
            }
            return
        }

        // --window <app name or pid> <png>: capture that app's largest window, with its shadow (for README pictures)
        if let i = CommandLine.arguments.firstIndex(of: "--window"), i + 2 < CommandLine.arguments.count {
            let name = CommandLine.arguments[i + 1], path = CommandLine.arguments[i + 2]
            Task.detached {
                let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                let win = content?.windows.filter { ($0.owningApplication?.applicationName == name || "\($0.owningApplication?.processID ?? 0)" == name) && $0.windowLayer == 0 }
                    .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                if let win {
                    let filter = SCContentFilter(desktopIndependentWindow: win)
                    let cfg = SCStreamConfiguration()
                    cfg.ignoreShadowsSingleWindow = false
                    cfg.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
                    cfg.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
                    cfg.showsCursor = false
                    if let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
                        try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                }
                exit(0)
            }
            return
        }

        // --dragtest <txt>: drag the first pin onto the third with real mouse events, write the order before and after, restore it
        if let i = CommandLine.arguments.firstIndex(of: "--dragtest"), i + 1 < CommandLine.arguments.count, let screen = NSScreen.screens.first {
            let path = CommandLine.arguments[i + 1], before = bar.pins, panel = bar.barPanel.frame, h = screen.frame.height
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let ids = self.bar.pinned.map(\.id)
                guard ids.count >= 3, let a = self.bar.anchors[ids[0]], let b = self.bar.anchors[ids[2]] else { exit(1) }
                func pt(_ r: CGRect) -> CGPoint { CGPoint(x: panel.minX + r.midX, y: h - panel.maxY + r.midY) }   // CG: y from the top
                let from = pt(a), to = pt(b), old = CGEvent(source: nil)?.location ?? .zero
                Task.detached {
                    func post(_ t: CGEventType, _ p: CGPoint) { CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap) }
                    post(.mouseMoved, from); try? await Task.sleep(for: .milliseconds(200))
                    post(.leftMouseDown, from); try? await Task.sleep(for: .milliseconds(150))
                    for k in 1...20 {
                        post(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * CGFloat(k) / 20, y: from.y))
                        try? await Task.sleep(for: .milliseconds(30))
                        if k == 12, let img = try? await SCScreenshotManager.captureImage(in: CGRect(x: from.x - 100, y: from.y - 160, width: 400, height: 200)) {
                            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".png"))
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(300))
                    post(.leftMouseUp, to); try? await Task.sleep(for: .milliseconds(500))
                    CGWarpMouseCursorPosition(old)
                    await MainActor.run {
                        let after = self.bar.pins
                        try? "before \(before)\nafter  \(after)\n".write(toFile: path, atomically: true, encoding: .utf8)
                        UserDefaults.standard.set(before, forKey: "pins")
                        exit(0)
                    }
                }
            }
            return
        }

        // --snap <png>: draw the bar into a picture and quit (for testing without seeing the screen)
        if let i = CommandLine.arguments.firstIndex(of: "--snap"), i + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[i + 1]
            // --only <bundle ids, comma separated>: show just these open apps (for README pictures)
            let only = CommandLine.arguments.firstIndex(of: "--only").map { CommandLine.arguments[$0 + 1].split(separator: ",").map(String.init) }
            if let i = CommandLine.arguments.firstIndex(of: "--pins") { bar.pinOverride = CommandLine.arguments[i + 1].split(separator: ",").map(String.init); bar.refresh() }
            if let only { timer?.invalidate(); bar.running = bar.running.filter { only.contains($0.id) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let v = self.bar.barPanel.contentView!
                if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                print("pinned:", self.bar.pinned.map { "\($0.name)(\($0.windows))" }, "running:", self.bar.running.map { "\($0.name)(\($0.windows))\($0.badge ?? "")" })
                let t = self.tray
                let state = "pinned: \(self.bar.pinned.map { "\($0.name)(\($0.windows))" }) running: \(self.bar.running.map { "\($0.name)(\($0.windows))\($0.badge ?? "")" })\nwifi: \(t.wifiOn) \(t.rssi) bt: \(t.btOn) vol: \(t.hasVolume) \(t.volume) muted: \(t.muted) outputs: \(outputs().map(\.name)) batt: \(t.batt.map { "\($0.percent)% charging \($0.charging)" } ?? "none")\n"
                let cmds = (self.bar.pinned + self.bar.running).compactMap { t in t.app.map { "\(t.name): \(Bar.fileMenuItems($0.processIdentifier).map(\.title))" } }.joined(separator: "\n")
                try? (state + cmds + "\n").write(toFile: path + ".txt", atomically: true, encoding: .utf8)   // launched via `open`, stdout goes nowhere
                print("wifi:", t.wifiOn, t.rssi, "bt:", t.btOn, "vol:", t.hasVolume, t.volume, "muted:", t.muted, "outputs:", outputs().map(\.name), "batt:", t.batt.map { "\($0.percent)% charging \($0.charging)" } ?? "none")
                NSApp.terminate(nil)
            }
            return
        }

        // Ask once for what previews, window counts and badges need; the bar works without them
        if !AXIsProcessTrusted() { AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) }
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [bar] _ in MainActor.assumeIsolated { bar.refresh() } }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        }
        // Window counts and badges have no notification; poll them
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [bar, tray] _ in MainActor.assumeIsolated { bar.refresh(); tray.refresh(); bar.fitWindows(onlyFront: false) } }
        // The front app's windows are the ones being opened, zoomed and moved: check those often
        ResizeStop.start()
        fitTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [bar] _ in MainActor.assumeIsolated { bar.fitWindows(onlyFront: true) } }
    }

    func place() {
        guard let s = NSScreen.screens.first else { return }   // the screen with the menu bar
        // Cover exactly the strip the Dock reserves (windows stop there); fall back to our own height when the Dock hides
        let strip = s.visibleFrame.minY - s.frame.minY
        bar.barPanel.setFrame(NSRect(x: s.frame.minX, y: s.frame.minY, width: s.frame.width, height: strip > 30 ? strip : barHeight), display: true)
    }
}
