// AniBehave
// Plays an AppKit-style scale and fade over windows of every app:
//   - when a window opens (bloom in)
//   - on ⌘W, once the window has really closed (shrink and fade out)
//   - on ⌘Q, once the app has really quit (shrink and fade out every window)
//
// It never changes other apps. It draws a short-lived, click-through picture of the
// window on top of it. Needs Accessibility and Screen Recording.

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ImageIO
import QuartzCore
import ScreenCaptureKit

// MARK: - Private helper to get a CGWindowID from an AX window
// (Used by Hammerspoon, Rectangle, AltTab and others; has been stable for years.)

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

// MARK: - Small helpers

@MainActor
func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
        MainActor.assumeIsolated { body() }
    }
}

/// Calls `then(true)` as soon as `done()` is true, or `then(false)` after `timeout`.
@MainActor
func poll(every interval: Double, timeout: Double,
          until done: @escaping @MainActor () -> Bool,
          then: @escaping @MainActor (Bool) -> Void) {
    let start = CACurrentMediaTime()
    func tick() {
        if done() { then(true); return }
        if CACurrentMediaTime() - start > timeout { then(false); return }
        after(interval) { tick() }
    }
    tick()
}

/// Runs `body` once, when `count` arrivals have happened or `timeout` has passed.
@MainActor
final class Gate {
    private var remaining: Int
    private var fired = false
    private let body: @MainActor () -> Void

    init(count: Int, timeout: Double, _ body: @escaping @MainActor () -> Void) {
        self.remaining = count
        self.body = body
        if count <= 0 {
            fire()
        } else {
            after(timeout) { self.fire() }
        }
    }

    func arrive() {
        remaining -= 1
        if remaining <= 0 { fire() }
    }

    func fire() {
        guard !fired else { return }
        fired = true
        body()
    }
}

final class Box<T> {
    var value: T?
}

/// The pictures for one window being closed. Filled in off the main thread (each part by one
/// worker only), then handed to the main thread once, after all of them have finished.
final class ClosePictures: @unchecked Sendable {
    var look: CGImage?
    var window: (CGImage, CGRect)?
    var shape: CGImage?
    var cover: (CGImage, CGRect)?
    var screen: CGImage?   // debug log only
    /// Another window lies over part of this one (it's closing from behind), so its picture
    /// goes just above it, under the windows in front, rather than on top of everything.
    var underOthers = false
}

/// Runs its body once: the first of the pictures arriving, or the capture timeout.
@MainActor
final class CloseJob {
    private var body: (@MainActor ([ClosePictures]?) -> Void)?
    init(_ body: @escaping @MainActor ([ClosePictures]?) -> Void) { self.body = body }
    func run(_ pics: [ClosePictures]?) {
        guard let body else { return }
        self.body = nil
        body(pics)
    }
}

/// The stills of what's behind each window being closed. Written by one worker, read only once
/// it has finished.
final class BehindPictures: @unchecked Sendable {
    var items: [(CGImage, CGRect)?]
    init(count: Int) { items = Array(repeating: nil, count: count) }
}

/// Matches stills of what's behind that arrive after their pictures went up with those pictures,
/// whichever comes first.
@MainActor
final class LateCovers {
    private var overlays: [Int: Overlay] = [:]
    private var covers: [(CGImage, CGRect)?]?
    func attach(_ i: Int, _ overlay: Overlay) {
        overlays[i] = overlay
        if let covers, i < covers.count, let c = covers[i] { overlay.addCover(c) }
    }
    func deliver(_ items: [(CGImage, CGRect)?]) {
        covers = items
        for (i, overlay) in overlays where i < items.count {
            if let c = items[i] { overlay.addCover(c) }
        }
    }
}

/// Slow Accessibility work that doesn't need the main thread (attaching to apps, reading their
/// menus) runs here, so a slow app never holds up AniBehave's main thread.
let axQueue = DispatchQueue(label: "AniBehave.accessibility", qos: .utility)

// MARK: - Event tap state (read on the tap's own thread)

/// Events held back for a moment (while a picture is taken), sent on in order afterwards.
/// Guarded by TapState's lock.
final class Held: @unchecked Sendable {
    var events: [CGEvent] = []
    var released = false
    /// When the tap caught it, for the timings in the debug log.
    let at = CACurrentMediaTime()
}

/// Everything the event tap needs to decide, in a few microseconds and without asking any
/// app anything, whether an event goes straight through. The tap runs on its own thread, so
/// nothing AniBehave does on the main thread can ever slow down typing or clicking. Written
/// from the main thread; all of it behind one lock.
final class TapState: @unchecked Sendable {
    static let shared = TapState()

    /// Marks events we send on again, so the tap lets them through.
    static let marker: Int64 = 0x57_414E_494D   // "WANIM"

    /// Longest an event is ever held back. If the picture isn't ready by then the event goes
    /// through anyway, with no animation.
    static let failsafe: Double = 0.5

    enum KeyKind { case close, quit, open(via: String, fromMenu: Bool) }

    /// What the next mouse-up should do, worked out (on the main thread) at mouse-down.
    enum MousePlan {
        case none
        case pending                 // still working it out: hold the mouse-up and ask the main thread
        case hold(CGRect)            // hold the mouse-up if it lands in here (close button, Dock icon, menu item)
        case menuBar(CGRect?)        // pressed on the menu bar: a mouse-up outside it may pick a menu item
    }

    private let lock = NSLock()
    private var tap: CFMachPort?
    private var holding: Held?
    private var mouse: MousePlan = .none
    private var click = 0
    private var freezing = false
    private var frontPID: pid_t = 0
    private var frontSkipped = true
    private var frontKeys = Set<String>()
    /// What each key types with no modifiers (uppercased), on the current keyboard layout.
    private var baseKeys: [Int64: String] = [:]

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func setTap(_ t: CFMachPort?) { locked { tap = t } }
    func currentTap() -> CFMachPort? { locked { tap } }
    func setFreezing(_ on: Bool) { locked { freezing = on } }
    func setFront(pid: pid_t, skipped: Bool, keys: Set<String>) {
        locked { frontPID = pid; frontSkipped = skipped; frontKeys = keys }
    }
    func setBaseKeys(_ table: [Int64: String]) { locked { baseKeys = table } }
    /// The plan for the click that started with mouse-down number `id`, if it's still that click.
    func setPlan(_ plan: MousePlan, click id: Int) {
        locked {
            guard click == id, case .pending = mouse else { return }
            mouse = plan
        }
    }
    func isReleased(_ batch: Held) -> Bool { locked { batch.released } }

    /// Send the held events on, in order. Safe to call more than once, from any thread.
    func release(_ batch: Held) {
        locked {
            guard !batch.released else { return }
            batch.released = true
            if holding === batch { holding = nil }
            for e in batch.events {
                e.setIntegerValueField(.eventSourceUserData, value: TapState.marker)
                e.post(tap: .cghidEventTap)
            }
            batch.events.removeAll()
        }
    }

    /// Called by the tap for every event, on the tap's thread. Returns true to let it through.
    /// Never waits on anything but the lock, and never talks to another app.
    func decide(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = currentTap() { CGEvent.tapEnable(tap: t, enable: true) }
            return true
        }
        if event.getIntegerValueField(.eventSourceUserData) == TapState.marker { return true }

        var pass = true
        var job: (@MainActor () -> Void)?
        var batch: Held?
        lock.lock()
        // While something is held, queue everything after it so keystrokes stay in order.
        if let h = holding {
            if let copy = event.copy() { h.events.append(copy); pass = false }
            lock.unlock()
            return pass
        }
        // Anything you do while the screen is frozen lets go of the freeze.
        let endFreeze = freezing && (type == .keyDown || type == .leftMouseDown)
        switch type {
        case .leftMouseDown:
            click += 1
            if Prefs.enabled, Prefs.animateOpen || Prefs.animateClose || Prefs.animateQuit {
                mouse = .pending
                let p = event.location, id = click
                job = { Engine.shared.noteMouseDown(at: p, click: id) }
            } else {
                mouse = .none
            }
        case .leftMouseUp:
            let p = event.location
            var hold = false
            switch mouse {
            case .none: break
            case .pending: hold = true
            case .hold(let r): hold = r.insetBy(dx: -3, dy: -3).contains(p)
            case .menuBar(let r): hold = !(r?.contains(p) ?? false)
            }
            mouse = .none
            if hold, let copy = event.copy() {
                let h = Held()
                h.events.append(copy)
                holding = h
                batch = h
                pass = false
                job = { Engine.shared.mouseUpHeld(h, at: p) }
            }
        case .keyDown:
            if let kind = keyKind(event), let copy = event.copy() {
                let h = Held()
                h.events.append(copy)
                holding = h
                batch = h
                pass = false
                job = { Engine.shared.keyHeld(h, kind) }
            }
        default:
            break
        }
        lock.unlock()

        if endFreeze { onMain { Engine.shared.endFreezeForInput() } }
        if let job { onMain(job) }
        if let batch {
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + TapState.failsafe) {
                TapState.shared.release(batch)
            }
        }
        return pass
    }

    /// ⌘W, ⌘Q, ⌘N, or another shortcut of the front app that opens a window. Called with the
    /// lock held; uses only what the main thread has already worked out.
    private func keyKind(_ event: CGEvent) -> KeyKind? {
        guard Prefs.enabled, frontPID != 0, !frontSkipped,
              event.getIntegerValueField(.keyboardEventAutorepeat) == 0
        else { return nil }
        let flags = event.flags
        guard flags.contains(.maskCommand), !flags.contains(.maskControl) else { return nil }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        guard let base = baseKeys[code] else { return nil }
        let shift = flags.contains(.maskShift), option = flags.contains(.maskAlternate)
        let mods = (shift ? 1 : 0) | (option ? 2 : 0)
        let fromMenu = frontKeys.contains("\(mods)|\(base)")
        if base == "N" || fromMenu {
            guard Prefs.animateOpen, !freezing else { return nil }
            return .open(via: (option ? "⌥" : "") + (shift ? "⇧" : "") + "⌘" + base, fromMenu: fromMenu)
        }
        guard !shift, !option else { return nil }
        if base == "W", Prefs.animateClose { return .close }
        if base == "Q", Prefs.animateQuit { return .quit }
        return nil
    }

    private func onMain(_ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
    }
}

let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    TapState.shared.decide(type, event) ? Unmanaged.passUnretained(event) : nil
}

/// What each key types with no modifiers, uppercased, for matching shortcuts on the tap's
/// thread. Keyboard layouts can only be read on the main thread, so this is worked out here
/// and again whenever the layout changes. Keys that type a non-Latin letter (a Russian or
/// Greek layout) use the Latin layout macOS itself uses for shortcuts.
@MainActor
func keyboardTable() -> [Int64: String] {
    func table(_ source: TISInputSource?) -> [Int64: String] {
        guard let source,
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return [:] }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return [:] }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var out: [Int64: String] = [:]
        for code in 0..<128 {
            var dead: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let err = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0,
                                     UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                     &dead, 4, &length, &chars)
            guard err == 0, length > 0 else { continue }
            out[Int64(code)] = String(utf16CodeUnits: chars, count: length).uppercased()
        }
        return out
    }
    var current = table(TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue())
    let latin = table(TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue())
    for (code, ch) in latin where !(current[code]?.unicodeScalars.allSatisfy({ $0.isASCII }) ?? false) {
        current[code] = ch
    }
    if current.isEmpty {
        // Last resort: the US positions of the keys that matter most.
        current = [13: "W", 12: "Q", 45: "N"]
    }
    return current
}

// MARK: - Preferences (menu toggles)

enum Prefs {
    static func register() {
        UserDefaults.standard.register(defaults: [
            "enabled": true, "animateOpen": Config.openAnimationOnByDefault,
            "animateClose": true, "animateQuit": true, "debugLog": false,
            "hideMenuBarIcon": false, "hideIconExplained": false,
        ])
    }
    static func flag(_ key: String) -> Bool { UserDefaults.standard.bool(forKey: key) }
    static func setFlag(_ key: String, _ value: Bool) { UserDefaults.standard.set(value, forKey: key) }

    static var enabled: Bool { flag("enabled") }
    static var animateOpen: Bool { flag("animateOpen") }
    static var animateClose: Bool { flag("animateClose") }
    static var animateQuit: Bool { flag("animateQuit") }
}

// MARK: - Debug log (~/Library/Logs/AniBehave.log)

/// One line per event: what happened and, when nothing animated, why. Off from the menu.
@MainActor
enum Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/AniBehave.log")
    private static var handle: FileHandle?
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func write(_ message: @autoclosure () -> String) {
        guard Prefs.flag("debugLog") else { return }
        if handle == nil {
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Start fresh when it gets big.
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
               size.intValue > 2_000_000 {
                try? fm.removeItem(at: url)
            }
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            handle = try? FileHandle(forWritingTo: url)
            _ = try? handle?.seekToEnd()
        }
        let line = "\(clock.string(from: Date())) \(message())\n"
        if let data = line.data(using: .utf8) { try? handle?.write(contentsOf: data) }
    }

    static func app(_ pid: pid_t?) -> String {
        guard let pid else { return "?" }
        return NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
    }
}

// MARK: - Accessibility helpers

enum AX {
    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, name as CFString, &value)
        return err == .success ? value : nil
    }

    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attr(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func string(_ el: AXUIElement, _ name: String) -> String? {
        attr(el, name) as? String
    }

    static func bool(_ el: AXUIElement, _ name: String) -> Bool? {
        (attr(el, name) as? NSNumber)?.boolValue
    }

    static func children(_ el: AXUIElement) -> [AXUIElement] {
        (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    static func windows(of app: AXUIElement) -> [AXUIElement] {
        (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    }

    /// The Accessibility element for a window, if its app answers quickly.
    static func window(pid: pid_t, wid: CGWindowID) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        return windows(of: app).first { windowID($0) == wid }
    }

    static func windowID(_ el: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        guard _AXUIElementGetWindow(el, &wid) == .success, wid != 0 else { return nil }
        return wid
    }

    static func pid(_ el: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(el, &pid) == .success ? pid : nil
    }

    /// Frame in global screen coordinates, origin at the top-left of the main display.
    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = attr(el, kAXPositionAttribute), let s = attr(el, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: point, size: size)
    }

    /// True once the app has closed the window for good (its Accessibility object is gone),
    /// even if the window is still on screen playing the app's own close animation.
    static func isClosed(_ w: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(w, kAXRoleAttribute as CFString, &value) == .invalidUIElement
    }

    /// True if the window has a sheet attached ("Save changes?" and the like).
    static func hasSheet(_ w: AXUIElement) -> Bool {
        guard let children = attr(w, kAXChildrenAttribute) as? [AXUIElement] else { return false }
        return children.contains { string($0, kAXRoleAttribute) == kAXSheetRole }
    }

    /// True if the app's focused window is an alert or dialog.
    static func focusedIsDialog(_ app: AXUIElement) -> Bool {
        guard let w = element(app, kAXFocusedWindowAttribute) else { return false }
        let sub = string(w, kAXSubroleAttribute)
        return sub == kAXDialogSubrole || sub == kAXSystemDialogSubrole
    }

    /// A normal document/app window that's on screen and not full screen.
    static func isAnimatable(_ w: AXUIElement) -> Bool { whyNotAnimatable(w) == nil }

    /// nil if the window can be animated, otherwise the reason (for the debug log).
    static func whyNotAnimatable(_ w: AXUIElement, timeout: Float = 0.15) -> String? {
        AXUIElementSetMessagingTimeout(w, timeout)
        let sub = string(w, kAXSubroleAttribute)
        guard sub == kAXStandardWindowSubrole else { return "not a standard window (\(sub ?? "no subrole"))" }
        if bool(w, kAXMinimizedAttribute) == true { return "minimized" }
        if bool(w, "AXFullScreen") == true { return "full screen" }
        guard let f = frame(w) else { return "no frame" }
        if f.width < Config.minWindowSize.width || f.height < Config.minWindowSize.height { return "too small" }
        if Config.skipScreenSizedWindows && Geo.coversAScreen(f) { return "covers the whole screen" }
        return nil
    }
}

// MARK: - Geometry (AX and CoreGraphics use top-left origin; AppKit uses bottom-left)

enum Geo {
    @MainActor static var primaryHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    @MainActor static func toCocoa(_ r: CGRect) -> NSRect {
        NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    static func coversAScreen(_ r: CGRect) -> Bool {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return false }
        for i in 0..<Int(count) {
            let b = CGDisplayBounds(ids[i])
            if abs(r.minX - b.minX) < 2, abs(r.minY - b.minY) < 2,
               abs(r.width - b.width) < 2, abs(r.height - b.height) < 2 {
                return true
            }
        }
        return false
    }

    struct WindowInfo {
        let onScreen: Bool
        let alpha: Double
        let bounds: CGRect
    }

    /// What the window server says about a window right now (cheap; doesn't talk to the app).
    static func info(_ wid: CGWindowID) -> WindowInfo? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]],
              let w = list.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == wid })
        else { return nil }
        var bounds = CGRect.null
        if let dict = w[kCGWindowBounds as String] as? NSDictionary,
           let r = CGRect(dictionaryRepresentation: dict as CFDictionary) {
            bounds = r
        }
        return WindowInfo(
            onScreen: (w[kCGWindowIsOnscreen as String] as? Bool) ?? false,
            alpha: (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0,
            bounds: bounds)
    }

    /// IDs of every normal-level window on screen, for all apps.
    static func allOnScreenWindowIDs() -> Set<CGWindowID> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        var ids = Set<CGWindowID>()
        for w in list where (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 {
            // A window an app has put up fully transparent (Safari readies new windows this way)
            // hasn't really been seen yet.
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a < 0.05 { continue }
            if let n = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value { ids.insert(n) }
        }
        return ids
    }

    /// True if another app's window (a normal window or a floating panel, not the Dock or the
    /// menu bar) lies over part of window `wid`.
    static func isUnderOtherWindows(_ wid: CGWindowID, frame: CGRect) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], wid) as? [[String: Any]]
        else { return false }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let area = frame.insetBy(dx: 2, dy: 2)
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != myPID,
                  let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue, layer >= 0, layer < 20,
                  ((w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
                  let d = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: d as CFDictionary),
                  r.width >= 2, r.height >= 2, r.intersects(area)
            else { continue }
            return true
        }
        return false
    }

    /// An app's normal windows straight from the window server (no waiting on the app),
    /// including ones it has put up fully transparent.
    static func visibleWindows(of pid: pid_t) -> [(CGWindowID, CGRect)] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        var out: [(CGWindowID, CGRect)] = []
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let n = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let d = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: d as CFDictionary)
            else { continue }
            out.append((n, r))
        }
        return out
    }

    struct Seen { let wid: CGWindowID; let pid: pid_t; let bounds: CGRect }

    // Which Space a window is on isn't in the public API. The window server's own calls are
    // looked up at run time; if they're missing, AniBehave behaves as before.
    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias SpacesForWindowsFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private static let spaceCalls: (ConnectionFn, SpacesForWindowsFn)? = {
        let paths = ["/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                     "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"]
        for path in paths {
            guard let handle = dlopen(path, RTLD_LAZY) else { continue }
            for (conn, spaces) in [("SLSMainConnectionID", "SLSCopySpacesForWindows"),
                                   ("CGSMainConnectionID", "CGSCopySpacesForWindows")] {
                if let c = dlsym(handle, conn), let f = dlsym(handle, spaces) {
                    return (unsafeBitCast(c, to: ConnectionFn.self), unsafeBitCast(f, to: SpacesForWindowsFn.self))
                }
            }
        }
        return nil
    }()

    /// The app has a normal window that isn't on screen but sits on a Space: it's on another
    /// Space, and a Dock click will slide over to it rather than open a window. A window the app
    /// has put away (Music after ⌘W) is on no Space. Only asked on a Dock click.
    static func hasWindowOnAnotherSpace(_ pid: pid_t) -> Bool {
        guard let (connection, spacesFor) = spaceCalls,
              let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return false }
        var ids: [NSNumber] = []
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (w[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue != true,
                  let n = w[kCGWindowNumber as String] as? NSNumber,
                  let d = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: d as CFDictionary),
                  r.width >= Config.minWindowSize.width, r.height >= Config.minWindowSize.height
            else { continue }
            ids.append(n)
        }
        guard !ids.isEmpty,
              let spaces = spacesFor(connection(), 7, ids as CFArray)?.takeRetainedValue() as? [NSNumber]
        else { return false }
        return !spaces.isEmpty
    }

    /// A window as the window server sees it, read without asking its app anything.
    struct ServerWindow {
        let wid: CGWindowID; let pid: pid_t; let layer: Int; let bounds: CGRect
        let name: String?; let alpha: Double
    }

    /// Every window on screen, front to back, straight from the window server. Asking the app
    /// itself (Accessibility) can take a long time in some apps (Mail, Music), and ⌘W, ⌘Q and
    /// the close button are held back meanwhile; the window server answers at once.
    static func serverWindows() -> [ServerWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        return list.compactMap { w in
            guard let n = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let d = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: d as CFDictionary)
            else { return nil }
            return ServerWindow(wid: n, pid: pid, layer: (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0,
                                bounds: r, name: w[kCGWindowName as String] as? String,
                                alpha: (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1)
        }
    }

    /// An app's ordinary windows on screen, front-most first.
    static func appWindows(_ pid: pid_t) -> [ServerWindow] {
        serverWindows().filter { $0.pid == pid && $0.layer == 0 && $0.alpha > 0.01 }
    }

    /// Why a window shouldn't get the close animation, or nil if it should.
    static func whyNotAnimatable(_ w: ServerWindow) -> String? {
        if w.bounds.width < Config.minWindowSize.width || w.bounds.height < Config.minWindowSize.height {
            return "too small"
        }
        if Config.skipScreenSizedWindows && coversAScreen(w.bounds) { return "covers the whole screen" }
        return nil
    }

    /// Every normal window that can be seen right now (on screen and not fully transparent),
    /// front to back.
    static func visibleNormalWindows() -> [Seen] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        var out: [Seen] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  ((w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) >= 0.05,
                  let n = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let d = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: d as CFDictionary)
            else { continue }
            out.append(Seen(wid: n, pid: pid, bounds: r))
        }
        return out
    }

    /// True while a menu (from the menu bar, a right-click or the Dock) is open.
    static func menuIsOpen() -> Bool {
        let levels: Set<Int> = [Int(CGWindowLevelForKey(.popUpMenuWindow)),
                                Int(CGWindowLevelForKey(.mainMenuWindow)) + 1]
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        return list.contains { levels.contains(($0[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1) }
    }

    static func onScreenWindowIDs(_ pid: pid_t) -> Set<CGWindowID> {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        var ids = Set<CGWindowID>()
        for w in list where (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid {
            if let n = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value { ids.insert(n) }
        }
        return ids
    }

    /// True while the window is still drawn on screen.
    static func isOnScreen(_ wid: CGWindowID) -> Bool {
        info(wid)?.onScreen ?? false
    }
}

// MARK: - Taking pictures of windows

enum Capture {
    // CGWindowListCreateImage was removed from the macOS 15+ SDK but may still exist at run time.
    // It's synchronous and fast, so it's tried first. If it's missing or returns nothing,
    // ScreenCaptureKit is used instead.
    typealias CreateImageFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    static let legacy: CreateImageFn? = {
        guard Config.preferLegacyCapture,
              let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let sym = dlsym(handle, "CGWindowListCreateImage")
        else { return nil }
        return unsafeBitCast(sym, to: CreateImageFn.self)
    }()

    // Raw option values from CGWindow.h
    private static let optionOnScreenBelowWindow: UInt32 = 1 << 2
    private static let optionIncludingWindow: UInt32 = 1 << 3
    private static let imageBoundsIgnoreFraming: UInt32 = 1 << 0
    private static let imageBestResolution: UInt32 = 1 << 3

    private static func onMain(_ work: @escaping () -> Void) {
        DispatchQueue.main.async { work() }
    }

    /// A picture of one window and its own macOS shadow, so the animation carries the real
    /// shadow rather than a drawn one. Calls back with the picture and the exact rect it covers
    /// (global, top-left origin): the window's frame plus a fixed margin, so the picture always
    /// lines up with the window. The ScreenCaptureKit fallback has no shadow and covers just the
    /// window; the overlay draws a shadow in that case.
    static func window(_ wid: CGWindowID, frame: CGRect, completion: @escaping (CGImage?, CGRect) -> Void) {
        let area = frame.insetBy(dx: -Config.shadowCaptureMargin, dy: -Config.shadowCaptureMargin)
        if let fn = legacy,
           let img = fn(area, optionIncludingWindow, wid, imageBestResolution)?.takeRetainedValue(),
           img.width > 1, img.height > 1 {
            completion(img, area)
            return
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, _ in
            guard let content, let scWindow = content.windows.first(where: { $0.windowID == wid }) else {
                onMain { completion(nil, frame) }
                return
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            config.width = max(1, Int(filter.contentRect.width * scale))
            config.height = max(1, Int(filter.contentRect.height * scale))
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            config.shouldBeOpaque = false
            config.captureResolution = .best
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in
                onMain { completion(image, frame) }
            }
        }
    }

    /// Like `window`, but only with the fast call, straight away (nil if it isn't available).
    /// Safe to call off the main thread.
    static func windowNow(_ wid: CGWindowID, frame: CGRect) -> (CGImage, CGRect)? {
        guard let fn = legacy else { return nil }
        let area = frame.insetBy(dx: -Config.shadowCaptureMargin, dy: -Config.shadowCaptureMargin)
        guard let img = fn(area, optionIncludingWindow, wid, imageBestResolution)?.takeRetainedValue(),
              img.width > 1, img.height > 1
        else { return nil }
        return (img, area)
    }

    /// The window exactly as it looks on screen, glass and translucent parts included (they show
    /// what's behind them, which a picture of the window alone leaves out). Covers just `rect`.
    static func looksNow(_ wid: CGWindowID, rect: CGRect) -> CGImage? {
        guard let fn = legacy else { return nil }
        return fn(rect, optionOnScreenBelowWindow | optionIncludingWindow, wid, imageBestResolution)?
            .takeRetainedValue()
    }

    /// Normal windows and the desktop in `rect` as they are right now, leaving out the Dock, the
    /// menu bar and floating panels (those stay live above a freeze).
    static func normalLayerNow(_ rect: CGRect) -> CGImage? {
        guard let fn = legacy else { return nil }
        // The front-most window at the normal layer or below. With no app windows open that's
        // the desktop itself, so a bare desktop freezes too.
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]],
              let front = list.first(where: {
                  (($0[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 1) <= 0
                      && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != myPID
              }),
              let wid = (front[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        else { return nil }
        return fn(rect, optionOnScreenBelowWindow | optionIncludingWindow, wid, imageBestResolution)?
            .takeRetainedValue()
    }

    /// For the debug log only: the other apps' windows lying over a window (name, layer, and
    /// whether each draws anything there), and whether a picture of the screen itself can be
    /// taken. Slow-ish (a few pictures); never called while a key or click is held.
    static func whatsOver(_ wid: CGWindowID, pid: pid_t, rect: CGRect) -> String {
        let myPID = ProcessInfo.processInfo.processIdentifier
        var seen: [String] = []
        let inner = rect.insetBy(dx: 1, dy: 1)
        for w in (CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], wid) as? [[String: Any]]) ?? [] {
            let owner = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            if owner == myPID || owner == pid { continue }
            guard let d = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: d as CFDictionary)
            else { continue }
            let overlap = r.intersection(inner)
            guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
            let name = (w[kCGWindowOwnerName as String] as? String) ?? "?"
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            let other = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            let draws = seen.count < 6 ? (drawsNothing(other, in: overlap) ? "draws nothing" : "draws something") : "?"
            seen.append("\(name) layer \(layer) alpha \(alpha) \(Int(overlap.width))x\(Int(overlap.height)) \(draws)")
        }
        let screen = screenNow(rect) == nil ? "screen picture: none" : "screen picture: ok"
        return (seen.isEmpty ? "no other windows" : seen.joined(separator: "; ")) + "; " + screen
    }

    /// For the debug log only: saves the last close's pictures as PNGs in
    /// ~/Library/Logs/AniBehave-close/ (replaced every close), so they can be compared:
    ///   1-look.png    the on-screen look that's laid over the window (what you see in the animation)
    ///   2-screen.png  the screen itself over the window, taken at the same moment
    ///   3-window.png  the window on its own, with its shadow (the layer under the look)
    ///   4-outline.png the outline the look is cut to
    ///   5-behind.png  what's behind the window
    static func saveForLog(_ p: ClosePictures) -> String {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/AniBehave-close", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let items: [(String, CGImage?)] = [("1-look", p.look), ("2-screen", p.screen), ("3-window", p.window?.0),
                                          ("4-outline", p.shape), ("5-behind", p.cover?.0)]
        var out: [String] = []
        for (name, image) in items {
            let url = dir.appendingPathComponent(name + ".png")
            try? FileManager.default.removeItem(at: url)
            guard let image else { out.append("\(name) none"); continue }
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
            else { out.append("\(name) not saved"); continue }
            CGImageDestinationAddImage(dest, image, nil)
            out.append(CGImageDestinationFinalize(dest) ? "\(name) \(image.width)x\(image.height)" : "\(name) not saved")
        }
        return out.joined(separator: ", ") + " in " + dir.path
    }

    /// True if window `wid` is fully see-through over `rect`. Checked on a small copy.
    private static func drawsNothing(_ wid: CGWindowID, in rect: CGRect) -> Bool {
        guard let fn = legacy,
              let img = fn(rect, optionIncludingWindow, wid, imageBoundsIgnoreFraming | (1 << 4) /* nominal size */)?
                .takeRetainedValue()
        else { return false }
        let scale = min(1, 256 / CGFloat(max(img.width, img.height)))
        let w = max(1, Int(CGFloat(img.width) * scale)), h = max(1, Int(CGFloat(img.height) * scale))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data
        else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        for i in stride(from: 3, to: w * h * 4, by: 4) where px[i] > 6 { return false }
        return true
    }

    /// What's on screen in `rect` right now (our own overlays never show in captures).
    static func screenNow(_ rect: CGRect) -> CGImage? {
        guard let fn = legacy else { return nil }
        return fn(rect, 1 << 0 /* on-screen only */, 0, imageBestResolution)?.takeRetainedValue()
    }

    /// Like `behind`, but only with the fast call, straight away (nil if it isn't available).
    static func behindNow(_ wid: CGWindowID, rect: CGRect) -> CGImage? {
        guard let fn = legacy else { return nil }
        return fn(rect, optionOnScreenBelowWindow, wid, imageBestResolution)?.takeRetainedValue()
    }

    /// A picture of whatever is behind a window, over `rect` (global, top-left origin).
    /// Calls back with the image and the rect it actually covers.
    static func behind(_ wid: CGWindowID, rect: CGRect, completion: @escaping (CGImage?, CGRect) -> Void) {
        if let fn = legacy,
           let img = fn(rect, optionOnScreenBelowWindow, wid, imageBestResolution)?.takeRetainedValue(),
           img.width > 1, img.height > 1 {
            completion(img, rect)
            return
        }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, _ in
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard let content,
                  let display = content.displays.first(where: { $0.frame.contains(center) }) ?? content.displays.first
            else {
                onMain { completion(nil, rect) }
                return
            }
            let myPID = ProcessInfo.processInfo.processIdentifier
            let hidden = content.windows.filter {
                $0.windowID == wid || $0.owningApplication?.processID == myPID
            }
            let filter = SCContentFilter(display: display, excludingWindows: hidden)
            let covered = rect.intersection(display.frame)
            guard !covered.isNull, covered.width > 1, covered.height > 1 else {
                onMain { completion(nil, rect) }
                return
            }
            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            config.sourceRect = covered.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            config.width = max(1, Int(covered.width * scale))
            config.height = max(1, Int(covered.height * scale))
            config.showsCursor = false
            config.captureResolution = .best
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in
                onMain { completion(image, covered) }
            }
        }
    }
}

// MARK: - Curtain

/// A still of what's behind a new window, put straight over it so the window can't be seen
/// while the app finishes putting it on screen.
@MainActor
final class Curtain {
    private static var live: [Curtain] = []
    private let win: NSWindow
    private let layer = CALayer()
    private(set) var rect: CGRect

    init(image: CGImage, rect: CGRect, level: NSWindow.Level = .floating) {
        self.rect = rect
        win = PlacedWindow(contentRect: Geo.toCocoa(rect), styleMask: [.borderless], backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = level
        // Belongs to the Space it was put up on: if the Space slides away, the still goes with
        // it instead of showing over the next one.
        win.collectionBehavior = [.ignoresCycle, .fullScreenAuxiliary]
        win.isReleasedWhenClosed = false
        win.animationBehavior = .none
        win.sharingType = .none
        let view = NSView(frame: NSRect(origin: .zero, size: rect.size))
        view.wantsLayer = true
        win.contentView = view
        layer.contents = image
        layer.contentsGravity = .resize
        layer.frame = view.bounds
        view.layer?.addSublayer(layer)
        win.orderFrontRegardless()
        win.displayIfNeeded()
        CATransaction.flush()
        Curtain.live.append(self)
    }

    /// Move to a new spot, with a new still of what's behind it.
    func move(to newRect: CGRect, image: CGImage) {
        rect = newRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = image
        win.setFrame(Geo.toCocoa(newRect), display: false)
        layer.frame = CGRect(origin: .zero, size: newRect.size)
        CATransaction.commit()
    }

    func remove() {
        win.orderOut(nil)
        Curtain.live.removeAll { $0 === self }
    }
}

// MARK: - The overlay

/// A click-through picture of a window, placed exactly over it, that can be held still
/// and then animated away (close, quit) or animated in (open).
/// A window that stays exactly where it's put. macOS normally nudges a window that pokes
/// above the top of the screen, or is taller than it, back down when it's shown. An overlay
/// is bigger than its window (room for the shadow), so for a window near the top of the
/// screen, or a tall one, the whole picture landed lower than the real window (Music).
final class PlacedWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Waits for a window's screen to refresh a few times (see Overlay.whenShown).
@MainActor
final class FrameWait: NSObject {
    private static var live: [FrameWait] = []
    private var link: CADisplayLink?
    private var ticks = 0
    private let frames: Int
    private var body: (@MainActor () -> Void)?

    private init(frames: Int, body: @escaping @MainActor () -> Void) {
        self.frames = frames
        self.body = body
    }

    static func start(_ window: NSWindow, frames: Int, cap: Double, _ body: @escaping @MainActor () -> Void) {
        let wait = FrameWait(frames: max(1, frames), body: body)
        live.append(wait)
        let link = window.displayLink(target: wait, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        wait.link = link
        // The keystroke is never held back longer than this, whatever the screen does.
        after(cap) { wait.fire() }
    }

    @objc private func tick(_ link: CADisplayLink) {
        ticks += 1
        if ticks >= frames { fire() }
    }

    private func fire() {
        link?.invalidate()
        link = nil
        FrameWait.live.removeAll { $0 === self }
        guard let body else { return }
        self.body = nil
        body()
    }
}

@MainActor
final class Overlay {
    enum Kind { case open, close, quit }

    private static var live: [Overlay] = []

    private let win: NSWindow
    private let shot: CALayer
    private var coverLayer: CALayer?
    /// The overlay window's area (global, top-left origin).
    private let outer: CGRect
    private var face: CALayer?
    private var finished = false

    /// `imageRect` is the area the picture covers; if it's larger than the window's `frame`,
    /// the picture includes the window's shadow.
    init?(image: CGImage, imageRect: CGRect, frame: CGRect, cover: (CGImage, CGRect)? = nil,
          look: CGImage? = nil, exactCorners: Bool = true, shape: CGImage? = nil) {
        let pad = Config.shadowPadding
        let pictureRect: CGRect? = imageRect.width > frame.width + 1 ? imageRect : nil
        var outer = frame.insetBy(dx: -pad, dy: -pad)
        if let pictureRect { outer = outer.union(pictureRect) }
        if let cover { outer = outer.union(cover.1) }

        let win = PlacedWindow(contentRect: Geo.toCocoa(outer), styleMask: [.borderless],
                           backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        win.isReleasedWhenClosed = false
        win.animationBehavior = .none
        win.sharingType = .none

        let view = NSView(frame: NSRect(origin: .zero, size: outer.size))
        view.wantsLayer = true
        win.contentView = view
        guard let host = view.layer else { return nil }

        // Global top-left rect -> this overlay's bottom-left layer coordinates.
        func local(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX - outer.minX, y: outer.maxY - r.maxY, width: r.width, height: r.height)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // What was behind a new window, so the real window stays hidden while it blooms.
        var coverLayer: CALayer?
        if let cover {
            let layer = CALayer()
            layer.contents = cover.0
            layer.contentsGravity = .resize
            layer.frame = local(cover.1)
            host.addSublayer(layer)
            coverLayer = layer
        }

        let shot = CALayer()
        shot.contents = image
        shot.contentsGravity = .resize
        if let pictureRect {
            // The picture carries the window's real shadow. Shrink and grow around the window's
            // centre, not the picture's, so it moves exactly like the real one.
            shot.anchorPoint = CGPoint(x: (frame.midX - pictureRect.minX) / pictureRect.width,
                                       y: (pictureRect.maxY - frame.midY) / pictureRect.height)
            shot.frame = local(pictureRect)
            if cover == nil {
                // While the picture is held over the still-open window (before ⌘W or ⌘Q goes
                // through), the window's own shadow is showing underneath. Show only the window
                // part of the picture until the animation starts, so the shadow isn't doubled.
                let mask = CALayer()
                let r = Config.windowCornerRadius
                mask.frame = CGRect(x: frame.minX - pictureRect.minX, y: pictureRect.maxY - frame.maxY,
                                    width: frame.width, height: frame.height)
                mask.backgroundColor = NSColor.black.cgColor
                mask.cornerRadius = r
                mask.cornerCurve = .continuous
                shot.mask = mask
            }
        } else {
            shot.frame = local(frame)
        }
        if pictureRect == nil, Config.drawShadow {
            shot.shadowColor = NSColor.black.cgColor
            shot.shadowOpacity = Config.shadowOpacity
            shot.shadowRadius = Config.shadowRadius
            shot.shadowOffset = CGSize(width: 0, height: Config.shadowOffsetY)
            let r = Config.windowCornerRadius
            shot.shadowPath = CGPath(roundedRect: shot.bounds, cornerWidth: r, cornerHeight: r, transform: nil)
        }
        if let look {
            // Lay the on-screen look of the window over the plain picture (which still supplies
            // the shadow), so the animation ends looking exactly like the real window.
            let face = CALayer()
            face.contents = look
            face.contentsGravity = .resize
            face.frame = pictureRect.map {
                CGRect(x: frame.minX - $0.minX, y: $0.maxY - frame.maxY, width: frame.width, height: frame.height)
            } ?? shot.bounds
            if exactCorners, let shape = shape ?? Overlay.windowShape(image, imageRect: imageRect, frame: frame) {
                // Cut the on-screen look to the window's exact outline, taken from the picture
                // of the window on its own. A fixed corner radius never quite matches the real
                // window's, and the gap showed the lighter plain picture at the corners.
                let cut = CALayer()
                cut.contents = shape
                cut.contentsGravity = .resize
                cut.frame = CGRect(origin: .zero, size: face.frame.size)
                face.mask = cut
            } else {
                face.cornerRadius = Config.openCornerRadius
                face.cornerCurve = .continuous
                face.masksToBounds = true
            }
            shot.addSublayer(face)
            self.face = face
            // Fade the picture and its on-screen look as one, so the lighter plain picture
            // underneath never shows through the see-through parts while it fades.
            shot.allowsGroupOpacity = true
        }
        host.addSublayer(shot)

        CATransaction.commit()

        self.win = win
        self.shot = shot
        self.coverLayer = coverLayer
        self.outer = outer
    }

    /// A mask of the window's outline, rounded corners included, from the window-only picture.
    /// That picture's see-through parts (sidebars, toolbars) are only partly opaque, so its alpha
    /// can't be used as it is: the on-screen look would turn partly see-through there too, and
    /// the plain, untinted picture under it would show. Anything that isn't fully clear counts
    /// as inside. Worked out at half size, which is plenty for an outline and quick. Uses no
    /// AppKit, so ⌘W and ⌘Q work it out off the main thread while the pictures are taken.
    nonisolated static func windowShape(_ image: CGImage, imageRect: CGRect, frame: CGRect) -> CGImage? {
        guard imageRect.width > 0, imageRect.height > 0 else { return nil }
        let sx = CGFloat(image.width) / imageRect.width
        let sy = CGFloat(image.height) / imageRect.height
        let crop = CGRect(x: (frame.minX - imageRect.minX) * sx, y: (frame.minY - imageRect.minY) * sy,
                          width: frame.width * sx, height: frame.height * sy).integral
        guard let window = image.cropping(to: crop) else { return nil }
        let w = max(1, window.width / 2), h = max(1, window.height / 2)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(window, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            // Boost the alpha: the window's edge keeps a soft step, everything inside is solid.
            let a = min(255, Int(px[i + 3]) * 32)
            let v = UInt8(a)
            px[i] = v; px[i + 1] = v; px[i + 2] = v; px[i + 3] = v
        }
        return ctx.makeImage()
    }

    /// Put the picture on screen now, at full size and opacity, and make sure it's drawn
    /// before anything else happens (used for close and quit, before the keystroke goes through).
    func showNow(above wid: CGWindowID? = nil) {
        let placed = win.frame
        if let wid, placeJustAbove(wid) {
            // In place: under whatever is in front of the closing window.
        } else {
            win.level = .floating
            win.orderFrontRegardless()
        }
        if win.frame != placed { win.setFrame(placed, display: false) }
        win.displayIfNeeded()
        CATransaction.flush()
        if !Overlay.live.contains(where: { $0 === self }) { Overlay.live.append(self) }
    }

    /// Put the picture directly above window `wid` (another app's), at the normal window level,
    /// so windows in front of it stay in front. Checks with the window server that it worked;
    /// if not, the caller puts it on top as before.
    private func placeJustAbove(_ wid: CGWindowID) -> Bool {
        win.level = .normal
        win.order(.above, relativeTo: Int(wid))
        let mine = CGWindowID(win.windowNumber)
        guard mine != 0,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return true }
        let ids = list.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
        // The list runs front to back. If either window isn't in it, there's nothing to check.
        guard let me = ids.firstIndex(of: mine), let it = ids.firstIndex(of: wid) else { return true }
        return me < it
    }

    /// Runs `body` once the screen has refreshed `frames` times since now, so a picture just
    /// put up with showNow() is really showing. Goes by the display's own refresh signal, not
    /// a fixed wait, so it's as short as the screen allows (about 17 to 33 ms at 60 Hz, half
    /// that on a 120 Hz screen). If the screen doesn't report in, `body` runs after `cap`.
    func whenShown(frames: Int = 2, cap: Double, _ body: @escaping @MainActor () -> Void) {
        FrameWait.start(win, frames: frames, cap: cap, body)
    }

    /// The real window moved while the picture was up (Safari nudges new windows into place):
    /// move the whole overlay by the same amount, and swap in what's behind the new spot, so the
    /// animation carries on where the window is now.
    func move(by dx: CGFloat, _ dy: CGFloat, cover: CGImage?) {
        guard !removed else { return }
        var f = win.frame
        f.origin.x += dx
        f.origin.y -= dy          // global coordinates run downwards, the window's frame upwards
        win.setFrame(f, display: false)
        if let cover, let coverLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            coverLayer.contents = cover
            CATransaction.commit()
        }
    }

    /// Show the window's latest look (the app may still be drawing it, or fading it in).
    func refresh(look: CGImage) {
        guard !removed, let face else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        face.contents = look
        CATransaction.commit()
    }

    /// Take the picture away instantly, with no animation.
    func dismiss() {
        guard !finished else { return }
        finished = true
        remove()
    }

    /// `windowStillUp`: the app has closed the window but it's still on screen, playing the
    /// app's own close animation (Mail, Music). The still of what's behind stays up to hide it
    /// until `windowGone()` is called, so only this animation is seen.
    /// Whether there's a still of what's behind the window, to hide the real window under the
    /// animation.
    var hasCover: Bool { coverLayer != nil }

    /// The still of what's behind the window arrived after the picture went up (it's taken
    /// alongside the others but the key isn't held for it). Put it in under the picture. Not
    /// needed once the window has gone and the animation is playing over what's really there.
    func addCover(_ cover: (CGImage, CGRect)) {
        guard !removed, coverLayer == nil, let host = win.contentView?.layer else { return }
        if finished && !waitingForWindow { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let layer = CALayer()
        layer.contents = cover.0
        layer.contentsGravity = .resize
        layer.frame = CGRect(x: cover.1.minX - outer.minX, y: outer.maxY - cover.1.maxY,
                             width: cover.1.width, height: cover.1.height)
        host.insertSublayer(layer, below: shot)
        // The still now hides the real window's shadow, so show the picture's own (as when the
        // still is there from the start).
        if !finished { shot.mask = nil }
        CATransaction.commit()
        coverLayer = layer
    }

    /// Take the picture away straight away, even mid-animation (the app kept the window after
    /// all: a "Save changes?" sheet, or it didn't quit).
    func cancel() {
        guard !removed else { return }
        finished = true
        waitingForWindow = false
        remove()
    }

    func animate(_ kind: Kind, windowStillUp: Bool = false, linger: Double = Config.closeLingerTimeout) {
        guard !finished else { return }
        finished = true
        waitingForWindow = windowStillUp

        let isOpen = kind == .open
        let duration: Double
        switch kind {
        case .open: duration = Config.openDuration
        case .close: duration = Config.closeDuration
        case .quit: duration = Config.quitDuration
        }
        let s0: CGFloat = isOpen ? Config.openScaleFrom : 1.0
        let s1: CGFloat = isOpen ? 1.0 : Config.closeScaleTo
        let a0: Float = isOpen ? Config.openOpacityFrom : 1.0
        let a1: Float = isOpen ? 1.0 : 0.0
        let curve = isOpen ? Config.openCurve : Config.closeCurve
        let timing = CAMediaTimingFunction(controlPoints: curve.0, curve.1, curve.2, curve.3)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if let coverLayer, !isOpen, !windowStillUp {
            // The window has gone, so what's behind it is showing for real: drop the still copy.
            coverLayer.isHidden = true
        }
        // Opening: the cover stays solid, so the real window (and its shadow) can't show under
        // the picture while it grows. That doubled the shadow and made it look dark. At the end
        // the whole overlay fades out together, so the two shadows blend instead of stacking.

        // The window has gone, and its shadow with it: show the picture's own shadow from now on.
        shot.mask = nil
        shot.transform = CATransform3DMakeScale(s1, s1, 1)
        shot.opacity = a1
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = s0
        scale.toValue = s1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = a0
        fade.toValue = a1
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = duration
        group.timingFunction = timing
        shot.add(group, forKey: "fx")

        CATransaction.commit()

        if !Overlay.live.contains(where: { $0 === self }) {
            win.orderFrontRegardless()
            Overlay.live.append(self)
        }

        let tail = isOpen ? Config.openTailFade : 0
        let win = self.win
        if windowStillUp {
            // Never left up for long, whatever happens to the window.
            after(duration + linger) { self.windowGone() }
        }
        after(duration) {
            if self.waitingForWindow {
                // Our animation is over; only the still of what's behind is left, until the
                // real window has finished its own animation.
                self.animationDone = true
                return
            }
            if tail > 0 {
                // Cross-fade into the real window rather than cutting to it.
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = tail
                    win.animator().alphaValue = 0
                }
            }
            after(tail + 0.03) { self.remove() }
        }
    }

    private var removed = false
    private var waitingForWindow = false
    private var animationDone = false

    /// The real window has really gone (see `animate`): take the still of what's behind away.
    func windowGone() {
        guard waitingForWindow, !removed else { return }
        waitingForWindow = false
        if animationDone {
            remove()
        } else if let coverLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            coverLayer.isHidden = true
            CATransaction.commit()
        }
    }

    private func remove() {
        removed = true
        win.orderOut(nil)
        Overlay.live.removeAll { $0 === self }
    }
}

// MARK: - Accessibility callback (runs on the main run loop)

let axCallback: AXObserverCallback = { _, element, notification, _ in
    let name = notification as String
    MainActor.assumeIsolated {
        Engine.shared.axEvent(element, name)
    }
}

// MARK: - Engine

@MainActor
final class Engine {
    static let shared = Engine()

    let myPID = ProcessInfo.processInfo.processIdentifier
    private var observers: [pid_t: AXObserver] = [:]
    /// Apps that never answered Accessibility when we tried to watch them; not tried again
    /// until they're restarted.
    private var gaveUp = Set<pid_t>()
    /// Windows on screen as of the last check (refreshed twice a second). A window that shows up
    /// and isn't in here has just appeared: newly created, or re-shown after being closed
    /// (Music and other single-window apps hide their window on ⌘W rather than destroying it).
    private var onScreenCache = Set<CGWindowID>()
    private var lastSnapshot = Set<CGWindowID>()
    /// Windows we've just dealt with (animated, or un-minimized), so a focus change a moment
    /// later doesn't animate them a second time.
    private var handled: [CGWindowID: Double] = [:]
    /// What looked at each window first, for the log.
    private var handledBy: [CGWindowID: String] = [:]
    private var unminimizedAt: [CGWindowID: Double] = [:]
    private var suppressOpensUntil: Double = 0
    private var workspaceObservers: [NSObjectProtocol] = []
    private var recentOpens: [Double] = []
    private var appsObservation: NSKeyValueObservation?
    private var terminateObserver: NSObjectProtocol?
    private var isSetUp = false
    private var attaching = Set<pid_t>()
    private var userSkipped = Set(UserDefaults.standard.stringArray(forKey: "skippedApps") ?? [])

    /// A freeze: a still of the normal windows on every screen, put up just before a new
    /// window can appear, so it appears underneath and can be animated in from nothing.
    final class Freeze {
        let curtains: [Curtain]
        var before: Set<CGWindowID>
        let target: CGWindowID?
        let tag: String
        let start = CACurrentMediaTime()
        var found: Geo.Seen?
        init(curtains: [Curtain], before: Set<CGWindowID>, target: CGWindowID?, tag: String) {
            self.curtains = curtains
            self.before = before
            self.target = target
            self.tag = tag
        }
    }
    private var freeze: Freeze?
    /// Per app: shortcuts of menu items that open a window, as "modifiers|KEY" (AX modifier bits:
    /// 1 shift, 2 option, 4 control), and when they were read.
    private var menuShortcuts: [pid_t: (keys: Set<String>, at: Double)] = [:]

    // MARK: Start

    func start() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        if trusted { setUp() } else { waitForAccessibility() }
    }

    private func waitForAccessibility() {
        after(2) {
            if AXIsProcessTrusted() { self.setUp() } else { self.waitForAccessibility() }
        }
    }

    private func setUp() {
        guard !isSetUp else { return }
        isSetUp = true
        installTap()
        knownPIDs = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        attachAll()
        appsObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { Engine.shared.runningAppsChanged() }
            }
        }
        terminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            MainActor.assumeIsolated {
                if let pid { Engine.shared.detach(pid) }
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didUnhideApplicationNotification] {
            // Windows coming back from another Space or from ⌘H aren't "opening": don't animate them.
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { Engine.shared.suppressOpens(for: 0.8) }
            })
        }
        // Tell the tap which app is in front, and learn that app's "New … Window" shortcuts
        // from its menus a moment after it comes to the front (off the main thread).
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                Engine.shared.syncFront()
                if let app { after(Config.menuScanDelay) { Engine.shared.scanMenus(app) } }
            }
        })
        // The keyboard layout decides which key is W, Q or N.
        TapState.shared.setBaseKeys(keyboardTable())
        workspaceObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { TapState.shared.setBaseKeys(keyboardTable()) }
        })
        syncFront()
        if let front = NSWorkspace.shared.frontmostApplication {
            after(Config.menuScanDelay) { self.scanMenus(front) }
        }
        refreshOnScreenLoop()
        watchdog()
    }

    /// Tell the tap which app is in front, whether it's skipped, and its window shortcuts.
    func syncFront() {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            TapState.shared.setFront(pid: 0, skipped: true, keys: [])
            return
        }
        let pid = app.processIdentifier
        TapState.shared.setFront(pid: pid, skipped: pid == myPID || excluded(app),
                                 keys: menuShortcuts[pid]?.keys ?? [])
    }

    func suppressOpens(for seconds: Double) {
        suppressOpensUntil = CACurrentMediaTime() + seconds
        if let freeze { endFreeze(freeze, "Space switch or unhide, let go of the freeze") }
        after(seconds) {
            // Whatever came back with the Space or the unhidden app counts as already open.
            let now = Geo.allOnScreenWindowIDs()
            self.lastSnapshot = now
            self.onScreenCache = now
        }
    }

    /// A window only counts as "already open" once it has been on screen for two checks in a row,
    /// so one that has only just appeared is never mistaken for an old one.
    private func refreshOnScreenLoop() {
        let now = Geo.allOnScreenWindowIDs()
        if lastSnapshot.isEmpty { lastSnapshot = now }
        onScreenCache = now.intersection(lastSnapshot)
        lastSnapshot = now
        let t = CACurrentMediaTime()
        handled = handled.filter { t - $0.value < 2 }
        unminimizedAt = unminimizedAt.filter { t - $0.value < 2 }
        after(0.5) { self.refreshOnScreenLoop() }
    }

    var hasAccessibility: Bool { AXIsProcessTrusted() }
    var hasScreenRecording: Bool { CGPreflightScreenCaptureAccess() }

    private func excluded(_ app: NSRunningApplication) -> Bool {
        guard let id = app.bundleIdentifier else { return false }
        return Config.excludedApps.contains(id) || Config.nativeAnimatedApps.contains(id)
            || userSkipped.contains(id)
    }

    // MARK: Per-app skip list (menu bar)

    func isSkipped(_ bundleID: String) -> Bool { userSkipped.contains(bundleID) }

    var skippedApps: [String] { userSkipped.sorted() }

    func setSkipped(_ bundleID: String, _ skip: Bool) {
        if skip { userSkipped.insert(bundleID) } else { userSkipped.remove(bundleID) }
        UserDefaults.standard.set(Array(userSkipped), forKey: "skippedApps")
        syncFront()
        if !skip { attachAll() }
    }

    // MARK: Window-created observers

    private var knownPIDs = Set<pid_t>()

    /// An app started or quit. A new one gets watched straight away, because its first window
    /// often shows up before macOS will tell us about it.
    func runningAppsChanged() {
        let running = NSWorkspace.shared.runningApplications
        let now = Set(running.map(\.processIdentifier))
        for app in running where !knownPIDs.contains(app.processIdentifier) {
            appLaunched(app)
        }
        knownPIDs = now
        attachAll()
    }

    private func appLaunched(_ app: NSRunningApplication) {
        guard app.processIdentifier != myPID, app.activationPolicy == .regular, !excluded(app) else { return }
        let pid = app.processIdentifier
        Log.write("launch \(app.localizedName ?? "?"): watching for its first window")
        attach(app)
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        let start = CACurrentMediaTime()
        var found = 0
        var tick = 0
        var seen = Set<CGWindowID>()
        // Look for its windows every few milliseconds for its first few seconds.
        func look() {
            guard !app.isTerminated else { return }
            // A starting app is often too busy to answer Accessibility for a second or more,
            // but the window server knows the moment its window appears. Start from that.
            if Prefs.enabled, Prefs.animateOpen {
                for (wid, frame) in Geo.visibleWindows(of: pid) where !seen.contains(wid) {
                    seen.insert(wid)
                    found += 1
                    guard handled[wid] == nil,
                          frame.width >= Config.minWindowSize.width, frame.height >= Config.minWindowSize.height,
                          !(Config.skipScreenSizedWindows && Geo.coversAScreen(frame))
                    else { continue }
                    handled[wid] = CACurrentMediaTime()
                    handledBy[wid] = "at launch"
                    let ms = Int((CACurrentMediaTime() - start) * 1000)
                    openUnderFreeze(wid: wid, tag: "open  \(app.localizedName ?? "?") #\(wid) launch +\(ms) ms (window server)")
                }
            }
            // Asking a starting app over Accessibility slows its launch, so only every sixth
            // look (10 times a second); the window server check above is cheap.
            tick += 1
            let windows = tick % 6 == 1 ? AX.windows(of: appElement) : []
            for w in windows {
                // Any window of an app that has only just started is new, however long macOS
                // took to tell us about it.
                guard let wid = AX.windowID(w), !seen.contains(wid) else { continue }
                seen.insert(wid)
                found += 1
                let ms = Int((CACurrentMediaTime() - start) * 1000)
                guard handled[wid] == nil else { continue }
                // Once it has been showing a while, a late animation looks worse than none.
                if onScreenCache.contains(wid), Double(ms) / 1000 > Config.launchLateLimit {
                    Log.write("launch \(app.localizedName ?? "?") #\(wid): skip, found too late (+\(ms) ms)")
                    continue
                }
                windowAppeared(w, "launch +\(ms) ms", fresh: true)
            }
            if CACurrentMediaTime() - start < Config.launchWatch {
                after(1.0 / 60.0) { look() }
            } else if found == 0 {
                Log.write("launch \(app.localizedName ?? "?"): no window seen in \(Config.launchWatch) s")
            }
        }
        look()
    }

    func attachAll() {
        for app in NSWorkspace.shared.runningApplications {
            attach(app)
        }
    }

    /// Watch an app for new windows (a backstop for windows we didn't see opened). The
    /// Accessibility calls run on a background queue, so an app that's slow to answer never
    /// holds up AniBehave. An app that hasn't answered after a few tries is left alone until
    /// it restarts.
    private func attach(_ app: NSRunningApplication, attempt: Int = 0) {
        let pid = app.processIdentifier
        guard pid != myPID, pid > 0, observers[pid] == nil, !gaveUp.contains(pid), !app.isTerminated,
              app.activationPolicy != .prohibited, !excluded(app)
        else { return }
        // Only one attach attempt in flight per app.
        if attempt == 0 {
            guard !attaching.contains(pid) else { return }
            attaching.insert(pid)
        }
        axQueue.async {
            var created: AXObserver?
            var ok = false
            if AXObserverCreate(pid, axCallback, &created) == .success, let observer = created {
                let appElement = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appElement, Config.attachTimeout)
                ok = AXObserverAddNotification(observer, appElement,
                                               kAXWindowCreatedNotification as CFString, nil) == .success
                if ok {
                    // Also hear about windows coming back from the Dock, so they're left alone.
                    _ = AXObserverAddNotification(observer, appElement,
                                                  kAXWindowDeminiaturizedNotification as CFString, nil)
                }
            }
            let observer = ok ? created : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Engine.shared.attached(app, observer, attempt: attempt)
                }
            }
        }
    }

    private func attached(_ app: NSRunningApplication, _ observer: AXObserver?, attempt: Int) {
        let pid = app.processIdentifier
        guard let observer else {
            // Apps that are still launching aren't ready for Accessibility yet; try again shortly.
            if attempt < Config.attachTries, !app.isTerminated {
                after(0.5) { self.attach(app, attempt: attempt + 1) }
            } else {
                attaching.remove(pid)
                gaveUp.insert(pid)
                Log.write("watch \(app.localizedName ?? "?"): doesn't answer Accessibility, leaving it alone")
            }
            return
        }
        attaching.remove(pid)
        guard observers[pid] == nil, !app.isTerminated else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
    }

    func detach(_ pid: pid_t) {
        attaching.remove(pid)
        gaveUp.remove(pid)
        menuShortcuts.removeValue(forKey: pid)
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    // MARK: Open

    func axEvent(_ el: AXUIElement, _ name: String) {
        let short = name.replacingOccurrences(of: "AX", with: "")
        if name == kAXWindowDeminiaturizedNotification {
            // Coming back from the Dock has its own animation; leave it alone.
            if let wid = AX.windowID(el) {
                handled[wid] = CACurrentMediaTime()
                unminimizedAt[wid] = CACurrentMediaTime()
            }
            Log.write("open  \(Log.app(AX.pid(el))) \(short): skip, back from the Dock")
            return
        }
        guard name == kAXWindowCreatedNotification else { return }
        // A window that has just been created is new, whatever else we've seen of it.
        windowAppeared(el, short, fresh: true)
    }

    private func windowAppeared(_ el: AXUIElement, _ why: String, fresh: Bool = false) {
        let who = Log.app(AX.pid(el))
        guard Prefs.enabled, Prefs.animateOpen else {
            Log.write("open  \(who) \(why): skip, opening animation is switched off")
            return
        }
        guard let wid = AX.windowID(el) else {
            Log.write("open  \(who) \(why): skip, no window number")
            return
        }
        let tag = "open  \(who) #\(wid) \(why)"
        if CACurrentMediaTime() < suppressOpensUntil {
            Log.write("\(tag): skip, just switched Space or unhid an app")
            return
        }
        if onScreenCache.contains(wid) && !fresh {
            Log.write("\(tag): skip, window was already on screen")
            return
        }
        if let t = handled[wid], CACurrentMediaTime() - t < 1.5 {
            Log.write("\(tag): skip, already looked at (\(handledBy[wid] ?? "earlier event"))")
            return
        }
        // Seen now, so a focus change a moment later doesn't animate it again.
        handled[wid] = CACurrentMediaTime()
        handledBy[wid] = "by \(why)"

        // Many windows at once (session restore, waking a display): don't animate them all.
        let now = CACurrentMediaTime()
        recentOpens = recentOpens.filter { now - $0 < 0.5 }
        recentOpens.append(now)
        if recentOpens.count > 3 {
            Log.write("\(tag): skip, too many windows at once")
            return
        }

        if Config.openDelay > 0 {
            after(Config.openDelay) { self.animateOpen(el, wid, tag) }
        } else {
            animateOpen(el, wid, tag)
        }
    }

    private func animateOpen(_ el: AXUIElement, _ wid: CGWindowID, _ tag: String) {
        // The cheap checks (window server only) first; only then ask the app.
        if freeze != nil {
            Log.write("\(tag): skip, a freeze is already watching for new windows")
            return
        }
        guard notYetVisible(wid) else {
            Log.write("\(tag): skip, it was already showing when we heard about it")
            return
        }
        if let reason = AX.whyNotAnimatable(el, timeout: 0.05) {
            Log.write("\(tag): skip, \(reason)")
            return
        }
        guard let pid = AX.pid(el) else { return }
        if let app = NSRunningApplication(processIdentifier: pid), excluded(app) {
            Log.write("\(tag): skip, app is on the skip list")
            return
        }

        openUnderFreeze(wid: wid, tag: tag)
    }

    /// The window counts as not yet seen if it isn't on screen, or is but fully transparent
    /// (apps often put a new window up invisible, then show it).
    private func notYetVisible(_ wid: CGWindowID) -> Bool {
        guard let info = Geo.info(wid) else { return true }
        return !info.onScreen || info.alpha < 0.05
    }

    /// A window we heard about without catching what opened it. Nothing outside an app can stop
    /// a window's first frame reaching the screen, so this only works if we get there before the
    /// window is visible; if it's already showing, leave it alone (a late animation looks worse
    /// than none).
    private func openUnderFreeze(wid: CGWindowID, tag: String) {
        // The mouse button is still down: a drag is going on (a file dragged to another Space,
        // or over an app). Windows that come into view then aren't openings, and freezing the
        // screen mid-drag, or while a Space slides, shows as a glitch. Leave them to macOS.
        if CGEventSource.buttonState(.combinedSessionState, button: .left) {
            Log.write("\(tag): skip, mouse button is down (dragging)")
            return
        }
        if freeze != nil {
            Log.write("\(tag): skip, a freeze is already watching for new windows")
            return
        }
        guard notYetVisible(wid) else {
            Log.write("\(tag): skip, it was already showing when we heard about it")
            return
        }
        startFreeze(batch: nil, timeout: Config.openSettleTimeout, target: wid, tag: tag)
    }

    // MARK: Freeze, then animate the new window in

    /// Put a still of every screen's normal windows up, then let the held event (if any)
    /// through, and watch for a new window under the still. The held event is always let go,
    /// whatever happens.
    private func startFreeze(batch: Held?, timeout: Double, target: CGWindowID?, tag: String) {
        func giveUp(_ message: String) {
            if let batch { release(batch) }
            Log.write("\(tag): skip, \(message)")
        }
        guard freeze == nil else { return giveUp("a freeze is already watching for new windows") }
        if let batch, TapState.shared.isReleased(batch) {
            return giveUp("too slow, the click or key already went through")
        }
        let start = CACurrentMediaTime()
        var curtains: [Curtain] = []
        for screen in NSScreen.screens {
            let r = Geo.toCocoa(screen.frame)   // the same flip turns Cocoa back into screen coordinates
            guard let still = Capture.normalLayerNow(r) else {
                curtains.forEach { $0.remove() }
                return giveUp("couldn't take a still of the screen")
            }
            curtains.append(Curtain(image: still, rect: r, level: Config.freezeLevel))
        }
        guard !curtains.isEmpty else { return giveUp("no screen") }
        // A window we're racing may have shown while the still was taken: then we lost.
        if let target, !notYetVisible(target) {
            curtains.forEach { $0.remove() }
            return giveUp("it showed while we were freezing the screen")
        }
        let f = Freeze(curtains: curtains, before: Set(Geo.visibleNormalWindows().map(\.wid)),
                       target: target, tag: tag)
        freeze = f
        TapState.shared.setFreezing(true)
        Log.write("\(tag): froze the screen (\(Int((CACurrentMediaTime() - start) * 1000)) ms), watching for a new window")

        if let batch {
            after(Config.overlayLeadTime) { self.release(batch) }
        }

        // The new window appears under the still, so looking 60 times a second loses nothing.
        poll(every: 1.0 / 60.0, timeout: timeout,
             until: {
                 guard self.freeze === f else { return true }
                 for w in Geo.visibleNormalWindows() where !f.before.contains(w.wid) {
                     if let t = f.target, w.wid != t { continue }
                     let small = w.bounds.width < Config.minWindowSize.width
                         || w.bounds.height < Config.minWindowSize.height
                     let skipApp = NSRunningApplication(processIdentifier: w.pid).map { self.excluded($0) } ?? false
                     // (Not `handled`: hearing about a window early from Accessibility marks it,
                     // and this is the place that animates it.)
                     if w.pid == self.myPID || small || skipApp
                         || (Config.skipScreenSizedWindows && Geo.coversAScreen(w.bounds)) {
                         f.before.insert(w.wid)
                         continue
                     }
                     f.found = w
                     return true
                 }
                 return false
             },
             then: { _ in
                 guard self.freeze === f else { return }
                 let ms = Int((CACurrentMediaTime() - f.start) * 1000)
                 guard let w = f.found else {
                     self.endFreeze(f, "\(f.tag): no new window (+\(ms) ms), let go of the freeze")
                     return
                 }
                 self.handled[w.wid] = CACurrentMediaTime()
                 self.handledBy[w.wid] = "by the freeze after \(f.tag.replacingOccurrences(of: "open  ", with: ""))"
                 self.bloomUnderFreeze(w, f, tag: "\(f.tag) -> \(Log.app(w.pid)) #\(w.wid) +\(ms) ms")
             })
    }

    /// You typed or clicked while the screen was frozen: let go, so you see what you're doing.
    func endFreezeForInput() {
        if let freeze { endFreeze(freeze, "\(freeze.tag): you typed or clicked, let go of the freeze") }
    }

    private func endFreeze(_ f: Freeze, _ message: String?) {
        guard freeze === f else { return }
        freeze = nil
        TapState.shared.setFreezing(false)
        f.curtains.forEach { $0.remove() }
        if let message { Log.write(message) }
    }

    /// The new window is on screen but hidden under the freeze: take its picture, play the
    /// opening over it, then let go of the freeze. Anything unexpected lets go with no animation,
    /// so it's never worse than plain macOS.
    private func bloomUnderFreeze(_ w: Geo.Seen, _ f: Freeze, tag: String) {
        if let t = unminimizedAt[w.wid], CACurrentMediaTime() - t < 1.0 {
            endFreeze(f, "\(tag): skip, back from the Dock")
            return
        }
        // The window's size as the app itself gives it, for the log if the picture fails.
        var appFrame: CGRect?
        if let el = AX.window(pid: w.pid, wid: w.wid) {
            if let reason = AX.whyNotAnimatable(el) {
                endFreeze(f, "\(tag): skip, \(reason)")
                return
            }
            appFrame = AX.frame(el)
            // Drawn smaller than its real size around the same centre: the app is playing
            // macOS's own opening (Notes does). Let it.
            if let real = appFrame,
               w.bounds.width < real.width - 1 || w.bounds.height < real.height - 1,
               abs(w.bounds.midX - real.midX) < 3, abs(w.bounds.midY - real.midY) < 3 {
                endFreeze(f, "\(tag): skip, the app is playing macOS's own opening")
                return
            }
        }
        let start = CACurrentMediaTime()
        let appFrameSeen = appFrame
        let firstSeen = w.bounds
        // Exactly what went wrong with a picture, for the log, to find out why it happens.
        func whatWentWrong(_ expected: CGRect, _ image: CGImage?, _ rect: CGRect) -> String {
            func size(_ r: CGRect) -> String { "\(Int(r.width))x\(Int(r.height)) at \(Int(r.minX)),\(Int(r.minY))" }
            var what: [String] = []
            // The fast picture call gives the window with a margin for its shadow; the slow
            // fallback gives the window alone and takes far longer.
            what.append(rect == expected ? "fast picture empty, used the slow one" : "fast picture")
            if image == nil { what.append("no picture") }
            if let now = Geo.info(w.wid) {
                if !now.onScreen { what.append("window went off screen") }
                what.append("window first \(size(firstSeen)), pictured at \(size(expected)), now \(size(now.bounds))")
            } else {
                what.append("window gone")
            }
            if let appFrameSeen { what.append("app says \(size(appFrameSeen))") } else { what.append("app didn't say its size") }
            return what.joined(separator: "; ")
        }
        // Picture the window and bloom it. If its size changed between being found and being
        // pictured, the app is still putting it up (Messages and Mail grow theirs into place when
        // reopened from the Dock): wait, under the freeze, until its size has held still for a
        // couple of frames, then try once more. Windows that are steady straight away (most)
        // never wait.
        func picture(_ expected: CGRect, retry: Bool, waited: Int) {
            Capture.window(w.wid, frame: expected) { image, rect in
                MainActor.assumeIsolated {
                    guard self.freeze === f else { return }
                    let ms = Int((CACurrentMediaTime() - start) * 1000)
                    guard let now = Geo.info(w.wid), now.onScreen else {
                        self.endFreeze(f, "\(tag): skip, the window went away (\(ms) ms)")
                        return
                    }
                    guard let image, now.bounds.size == expected.size else {
                        if retry {
                            Log.write("\(tag): picture not steady, waiting (\(ms) ms): \(whatWentWrong(expected, image, rect))")
                            settle(waitedSoFar: waited)
                        } else {
                            self.endFreeze(f, "\(tag): skip, couldn't get a steady picture of the window (\(ms) ms): \(whatWentWrong(expected, image, rect))")
                        }
                        return
                    }
                    let frame = now.bounds
                    let pad = Config.shadowPadding
                    let coverRect = frame.insetBy(dx: -pad, dy: -pad)
                    let cover = Capture.behindNow(w.wid, rect: coverRect).map { ($0, coverRect) }
                    let look = Capture.looksNow(w.wid, rect: frame)
                    guard cover != nil,
                          let overlay = Overlay(image: image, imageRect: rect, frame: frame, cover: cover, look: look)
                    else {
                        self.endFreeze(f, "\(tag): skip, couldn't make the overlay")
                        return
                    }
                    overlay.animate(.open)
                    self.follow(w.wid, overlay, from: frame, tag: tag)
                    let note = waited > 0 ? ", waited \(waited) ms for the window to settle" : ""
                    // The overlay is above the freeze; give it a frame on screen, then let go.
                    after(Config.overlayLeadTime) {
                        self.endFreeze(f, "\(tag): animated from under the freeze (picture \(ms) ms\(note))")
                    }
                }
            }
        }
        func settle(waitedSoFar: Int) {
            final class Track { var size: CGSize?; var same = 0; var at = CGRect.null }
            let track = Track()
            let began = CACurrentMediaTime()
            poll(every: 1.0 / 60.0, timeout: Config.openSettleMax,
                 until: {
                     guard self.freeze === f, let now = Geo.info(w.wid), now.onScreen else { return true }
                     if now.bounds.size == track.size { track.same += 1 } else { track.same = 0; track.size = now.bounds.size }
                     track.at = now.bounds
                     return track.same >= 2
                 },
                 then: { _ in
                     guard self.freeze === f else { return }
                     let waited = waitedSoFar + Int((CACurrentMediaTime() - began) * 1000)
                     guard track.same >= 2, !track.at.isNull else {
                         self.endFreeze(f, "\(tag): skip, the window kept changing size (waited \(waited) ms)")
                         return
                     }
                     picture(track.at, retry: false, waited: waited)
                 })
        }
        picture(w.bounds, retry: true, waited: 0)
    }

    /// While the opening plays, keep the overlay on the window if the app moves it (Safari
    /// nudges new windows into place). A resize keeps the last picture.
    private func follow(_ wid: CGWindowID, _ overlay: Overlay, from frame: CGRect, tag: String) {
        final class Track { var at: CGRect; init(at: CGRect) { self.at = at } }
        let track = Track(at: frame)
        let pad = Config.shadowPadding
        poll(every: 1.0 / 120.0, timeout: Config.openDuration + Config.openTailFade,
             until: {
                 guard let now = Geo.info(wid), now.onScreen else { return true }
                 let b = now.bounds
                 guard b.size == track.at.size, b.origin != track.at.origin else { return false }
                 let dx = b.minX - track.at.minX, dy = b.minY - track.at.minY
                 track.at = b
                 overlay.move(by: dx, dy, cover: Capture.behindNow(wid, rect: b.insetBy(dx: -pad, dy: -pad)))
                 Log.write("\(tag): app moved the window by \(Int(dx)),\(Int(dy)); following")
                 return false
             },
             then: { _ in })
    }

    // MARK: The event tap (on its own thread)

    /// The tap sees every key and click. It runs on a thread of its own and only reads
    /// TapState, so it answers in microseconds even when AniBehave's main thread is busy
    /// taking a picture or an app is slow to answer. Anything that needs real work is held
    /// for a moment and handed to the main thread (keyHeld, mouseUpHeld), and is always let
    /// go within TapState.failsafe.
    private func installTap() {
        let mask = CGEventMask((1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
                               | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue))
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: tapCallback, userInfo: nil)
        else {
            after(2) { self.installTap() }
            return
        }
        TapState.shared.setTap(tap)
        let thread = Thread {
            // Read the tap back from TapState here, rather than carrying it into this thread.
            guard let tap = TapState.shared.currentTap() else { return }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "AniBehave event tap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// macOS switches a tap off if it's ever too slow; switch it back on.
    private func watchdog() {
        after(5) {
            if let tap = TapState.shared.currentTap(), !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
                Log.write("tap: macOS had switched it off, switched it back on")
            }
            self.watchdog()
        }
    }

    private func release(_ batch: Held) {
        TapState.shared.release(batch)
    }

    // MARK: ⌘W, ⌘Q, ⌘N and window shortcuts

    /// The tap held one of these keys. Work out here what to do, and always let the key go:
    /// straight away when there's nothing to animate.
    func keyHeld(_ batch: Held, _ kind: TapState.KeyKind) {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != myPID,
              !excluded(app)
        else { return release(batch) }
        let who = app.localizedName ?? "?"
        switch kind {
        case .open(let via, let fromMenu):
            guard Prefs.animateOpen else { return release(batch) }
            startFreeze(batch: batch, timeout: fromMenu ? Config.freezeMenuTimeout : Config.freezeTimeout,
                        target: nil, tag: "open  \(who) \(via)")
        case .close:
            closeKey(batch, app, isQuit: false)
        case .quit:
            closeKey(batch, app, isQuit: true)
        }
    }

    private func closeKey(_ batch: Held, _ app: NSRunningApplication, isQuit: Bool, via given: String? = nil) {
        let via = given ?? (isQuit ? "⌘Q" : "⌘W")
        let who = app.localizedName ?? "?"
        // Which windows, from the window server alone: the app is never asked anything while
        // the key is held. ⌘W closes the app's front window; ⌘Q all of them.
        let mine = Geo.appWindows(app.processIdentifier)
        var targets: [Geo.ServerWindow] = []
        if isQuit {
            targets = Array(mine.filter { Geo.whyNotAnimatable($0) == nil }.prefix(Config.maxQuitWindows))
        } else if let front = mine.first {
            if let reason = Geo.whyNotAnimatable(front) {
                Log.write("close \(who) \(via): skip, \(reason)")
                return release(batch)
            }
            targets = [front]
        }
        if targets.isEmpty {
            Log.write("\(isQuit ? "quit " : "close") \(who) \(via): skip, no window to animate")
            return release(batch)
        }
        startClose(targets, app: app, isQuit: isQuit, batch: batch, via: via)
    }

    // MARK: Clicks: the red close button, the Dock, menus

    private enum MousePick {
        case close(button: CGRect, pid: pid_t)
        case dock(item: CGRect, name: String, launching: Bool)
        case menuItem(rect: CGRect, title: String, pid: pid_t?)
        case menuQuit(rect: CGRect, title: String, pid: pid_t)   // the app menu's Quit (⌘Q)
        case menuBar

        /// Where a menu pick sits on screen, so the tap can hold a mouse-up that lands on it.
        var menuRect: CGRect? {
            switch self {
            case .menuItem(let r, _, _), .menuQuit(let r, _, _): return r
            default: return nil
            }
        }
    }
    /// What the mouse went down on, if it matters.
    private var pendingMouse: MousePick?

    /// Runs just after the tap has let a mouse-down through (never inside the tap). Works out
    /// whether it landed on a red close button, a Dock icon, the menu bar or a menu item that
    /// opens a window, and tells the tap which mouse-up to hold.
    func noteMouseDown(at point: CGPoint, click: Int) {
        pendingMouse = nil
        var plan: TapState.MousePlan = .none
        defer { TapState.shared.setPlan(plan, click: click) }
        guard Prefs.enabled, Prefs.animateClose || Prefs.animateOpen || Prefs.animateQuit else { return }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let hit
        else { return }
        let role = AX.string(hit, kAXRoleAttribute)
        let subrole = AX.string(hit, kAXSubroleAttribute)
        if subrole == "AXApplicationDockItem" {
            if Prefs.animateOpen, let d = dockClick(hit) {
                pendingMouse = .dock(item: d.item, name: d.name, launching: d.launching)
                plan = .hold(d.item)
            }
            return
        }
        // Pressed on the menu bar: the mouse-up may land on a menu item (press, drag, let go).
        if role == kAXMenuBarItemRole || role == kAXMenuBarRole {
            if Prefs.animateOpen || Prefs.animateQuit {
                pendingMouse = .menuBar
                plan = .menuBar(AX.frame(hit))
            }
            return
        }
        // Pressed in an open menu (from the menu bar, a right-click or the Dock).
        if role == kAXMenuItemRole || role == kAXMenuRole || Geo.menuIsOpen() {
            if let pick = menuPick(hit), let rect = pick.menuRect {
                pendingMouse = pick
                plan = .hold(rect)
            }
            return
        }
        guard Prefs.animateClose, subrole == kAXCloseButtonSubrole else { return }
        var hitPID: pid_t = 0
        guard AXUIElementGetPid(hit, &hitPID) == .success, hitPID > 0, let button = AX.frame(hit)
        else {
            Log.write("close button: skip, couldn't find its window")
            return
        }
        let pid = hitPID
        let who = Log.app(pid)
        if pid == myPID { return }
        if let app = NSRunningApplication(processIdentifier: pid), excluded(app) {
            Log.write("close \(who) close button: skip, app is on the skip list")
            return
        }
        // Which window, and whether to animate it, is worked out from the window server when
        // the mouse is let go, so the app isn't asked anything more here.
        pendingMouse = .close(button: button, pid: pid)
        plan = .hold(button)
    }

    /// The tap held a mouse-up that may close or open a window. Always let it go.
    func mouseUpHeld(_ batch: Held, at point: CGPoint) {
        let pick = pendingMouse
        pendingMouse = nil
        func near(_ r: CGRect) -> Bool { r.insetBy(dx: -3, dy: -3).contains(point) }
        switch pick {
        case .dock(let item, let name, let launching)?:
            guard near(item) else { return release(batch) }
            startFreeze(batch: batch,
                        timeout: launching ? Config.freezeLaunchTimeout : Config.freezeReopenTimeout,
                        target: nil, tag: "open  \(name) Dock click\(launching ? " (launching)" : "")")
        case .menuItem(let rect, let title, let pid)?:
            guard near(rect), Prefs.animateOpen else { return release(batch) }
            startFreeze(batch: batch, timeout: Config.freezeMenuTimeout, target: nil,
                        tag: "open  \(Log.app(pid)) menu \"\(title)\"")
        case .menuQuit(let rect, let title, let pid)?:
            guard near(rect) else { return release(batch) }
            menuQuit(batch, pid, title)
        case .menuBar?:
            // Pressed on the menu bar and let go in the open menu: see what's under the pointer.
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.1)
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
                  let hit
            else { return release(batch) }
            switch menuPick(hit) {
            case .menuItem(_, let title, let pid)? where Prefs.animateOpen:
                startFreeze(batch: batch, timeout: Config.freezeMenuTimeout, target: nil,
                            tag: "open  \(Log.app(pid)) menu \"\(title)\"")
            case .menuQuit(_, let title, let pid)?:
                menuQuit(batch, pid, title)
            default:
                release(batch)
            }
        case .close(let button, let pid)?:
            guard near(button) else {
                Log.write("close \(Log.app(pid)) close button: skip, mouse let go outside the button")
                return release(batch)
            }
            guard let app = NSRunningApplication(processIdentifier: pid) else { return release(batch) }
            // The button's window: the front-most of the app's windows that the button is in.
            let centre = CGPoint(x: button.midX, y: button.midY)
            guard let window = Geo.appWindows(pid).first(where: { $0.bounds.contains(centre) }) else {
                Log.write("close \(Log.app(pid)) close button: skip, couldn't find its window")
                return release(batch)
            }
            if let reason = Geo.whyNotAnimatable(window) {
                Log.write("close \(Log.app(pid)) close button: skip, \(reason)")
                return release(batch)
            }
            startClose([window], app: app, isQuit: false, batch: batch, via: "close button")
        case nil:
            release(batch)
        }
    }

    /// The menu item under the pointer (or a few levels up from it), if it opens a window.
    private func menuPick(_ hit: AXUIElement) -> MousePick? {
        var el = hit
        var item: AXUIElement?
        // The pointer may be over a part of the item (its icon or text): look up a few levels.
        for _ in 0..<4 {
            if AX.string(el, kAXRoleAttribute) == kAXMenuItemRole { item = el; break }
            guard let parent = AX.element(el, kAXParentAttribute) else { break }
            el = parent
        }
        guard let item else { return nil }
        let title = AX.string(item, kAXTitleAttribute) ?? ""
        let pid = AX.pid(item)
        // Quit is found by its shortcut, ⌘Q with nothing else, so it works in any language.
        // (Quit and Keep Windows is ⌥⌘Q and is left alone.)
        let quits = Prefs.animateQuit && pid != nil && Engine.isQuitItem(item)
        guard quits || (Prefs.animateOpen && Engine.opensWindow(title)) else { return nil }
        let doing = quits ? "quit " : "open "
        if AX.bool(item, kAXEnabledAttribute) == false {
            Log.write("menu click: \"\(title)\" is greyed out")
            return nil
        }
        if let pid, let app = NSRunningApplication(processIdentifier: pid), excluded(app) {
            Log.write("\(doing) \(Log.app(pid)) menu \"\(title)\": skip, app is on the skip list")
            return nil
        }
        guard let rect = AX.frame(item) else { return nil }
        if quits, let pid { return .menuQuit(rect: rect, title: title, pid: pid) }
        return .menuItem(rect: rect, title: title, pid: pid)
    }

    // MARK: What opens a window

    /// A menu item that opens a window: "New Window", "New Private Window", "New Work Window"…
    nonisolated static func opensWindow(_ title: String) -> Bool {
        let t = title.lowercased()
        return t.hasPrefix("new ") && t.contains("window")
    }

    /// A menu item whose shortcut is ⌘Q and nothing else: the app's Quit.
    nonisolated static func isQuitItem(_ item: AXUIElement) -> Bool {
        guard AX.string(item, kAXMenuItemCmdCharAttribute)?.uppercased() == "Q" else { return false }
        let m = (AX.attr(item, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue ?? 0
        return m & 0xF == 0
    }

    /// Quit chosen from the app's menu with the mouse: the same as ⌘Q, with the mouse-up held
    /// instead of the key.
    private func menuQuit(_ batch: Held, _ pid: pid_t, _ title: String) {
        guard Prefs.animateQuit, pid != myPID,
              let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, !excluded(app)
        else { return release(batch) }
        closeKey(batch, app, isQuit: true, via: "menu \"\(title)\"")
    }

    /// Read the window-opening shortcuts from the first few menus of the front app (the app
    /// menu, File, and the one after it, where Terminal keeps New Window), on a background
    /// queue. At most once a minute per app, and not while it's still starting up.
    func scanMenus(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != myPID, app.activationPolicy == .regular, !app.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        else { return }
        if let launched = app.launchDate, Date().timeIntervalSince(launched) < 3 {
            after(2) { self.scanMenus(app) }
            return
        }
        if let last = menuShortcuts[pid], CACurrentMediaTime() - last.at < 60 { return }
        // Mark it now, so it isn't read twice at once.
        menuShortcuts[pid] = (menuShortcuts[pid]?.keys ?? [], CACurrentMediaTime())
        let name = app.localizedName ?? "?"
        axQueue.async {
            let keys = Engine.readMenuShortcuts(pid)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { Engine.shared.menusRead(pid, name, keys) }
            }
        }
    }

    nonisolated private static func readMenuShortcuts(_ pid: pid_t) -> Set<String> {
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 0.1)
        guard let bar = AX.element(el, kAXMenuBarAttribute) else { return [] }
        var keys = Set<String>()
        for top in AX.children(bar).dropFirst().prefix(3) {
            guard let menu = AX.children(top).first else { continue }
            for item in AX.children(menu) {
                guard let title = AX.string(item, kAXTitleAttribute), Engine.opensWindow(title),
                      let ch = AX.string(item, kAXMenuItemCmdCharAttribute), !ch.isEmpty
                else { continue }
                let m = (AX.attr(item, kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue ?? 0
                if m & 8 != 0 || m & 4 != 0 { continue }   // no ⌘, or uses ⌃
                keys.insert("\(m & 3)|\(ch.uppercased())")
            }
        }
        return keys
    }

    private func menusRead(_ pid: pid_t, _ name: String, _ keys: Set<String>) {
        guard NSRunningApplication(processIdentifier: pid)?.isTerminated == false else { return }
        menuShortcuts[pid] = (keys, CACurrentMediaTime())
        if !keys.isEmpty {
            Log.write("menus \(name): \(keys.count) shortcut(s) that open a window")
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { syncFront() }
    }

    /// A Dock icon that may open a window: an app that isn't running yet, or one that's running
    /// with none of its windows showing (closed, or hidden away after ⌘W). If no new window
    /// comes, the freeze is let go after freezeReopenTimeout. Switching to an app that's showing
    /// a window, an unhide, or a minimized window coming back from the Dock isn't an opening.
    private func dockClick(_ item: AXUIElement) -> (item: CGRect, name: String, launching: Bool)? {
        guard let frame = AX.frame(item) else { return nil }
        let name = AX.string(item, kAXTitleAttribute) ?? "?"
        guard let url = AX.attr(item, kAXURLAttribute) as? URL else { return nil }
        let app = NSWorkspace.shared.runningApplications.first {
            $0.bundleURL?.standardizedFileURL == url.standardizedFileURL
        }
        if let app {
            if excluded(app) || app.isHidden { return nil }
            guard Geo.visibleWindows(of: app.processIdentifier).isEmpty else { return nil }
            // Its window is on another Space: macOS slides over to it. Nothing opens, and a
            // still of this Space would flash up after the slide.
            if Geo.hasWindowOnAnotherSpace(app.processIdentifier) {
                Log.write("open  \(name) Dock click: skip, its window is on another Space")
                return nil
            }
            let el = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(el, 0.05)
            guard !AX.windows(of: el).contains(where: { AX.bool($0, kAXMinimizedAttribute) == true })
            else { return nil }
        }
        return (frame, name, app == nil)
    }

    // MARK: Shared by ⌘W, ⌘Q and the close button

    /// With the event held, take pictures of the windows, put them up, then let the event
    /// through and play the animation once the windows have gone. The event is always let go.
    private func startClose(_ targets: [Geo.ServerWindow], app: NSRunningApplication,
                            isQuit: Bool, batch: Held, via: String) {
        let tag = "\(isQuit ? "quit " : "close") \(app.localizedName ?? "?") \(via)"
        struct Target { let wid: CGWindowID; let frame: CGRect; let title: String? }
        let found = targets.map { Target(wid: $0.wid, frame: $0.bounds, title: $0.name) }
        let pid = app.processIdentifier

        // Take the pictures, then send the held event on. Times in the log count from the
        // moment the key or click was caught.
        let start = batch.at
        Log.write("\(tag): window found at \(Int((CACurrentMediaTime() - start) * 1000)) ms")
        // Mail and Music: the animation starts the moment the key goes through (see watchEarly).
        let early = Config.earlyStartApps.contains(app.bundleIdentifier ?? "")
        // The still of what's behind each window, when it comes after the pictures are up.
        let lateCovers = LateCovers()

        // Puts the pictures up over the real windows, then lets the event through. Runs once,
        // on the main thread: with the pictures, or with none if they took longer than
        // captureTimeout. Every way through lets the event go.
        let job = CloseJob { pics in
            // If the key or click has already gone through (the app was too slow to answer),
            // the window may be gone: showing its picture now would look worse than nothing.
            if TapState.shared.isReleased(batch) {
                Log.write("\(tag): skip, too slow, the key or click already went through")
                return
            }
            // Put the pictures up over the real windows first, so whatever the app does to
            // its windows (including its own fade) happens underneath and can't be seen.
            var shots: [Shot] = []
            for (i, t) in found.enumerated() {
                // The overlay also hides the real window with a still of what's behind it, so
                // the app's own close (which fades the window and its shadow first) can't show,
                // and the shadow you see shrinks and fades with the picture.
                guard let p = pics?[i], let img = p.window else { continue }
                if let overlay = Overlay(image: img.0, imageRect: img.1, frame: t.frame, cover: p.cover,
                                         look: p.look, exactCorners: true, shape: p.shape) {
                    if p.underOthers {
                        overlay.showNow(above: t.wid)
                        Log.write("\(tag): window is behind another, closing it in place")
                    } else {
                        overlay.showNow()
                    }
                    lateCovers.attach(i, overlay)
                    shots.append(Shot(wid: t.wid, title: t.title, overlay: overlay))
                }
            }
            let ms = Int((CACurrentMediaTime() - start) * 1000)
            guard !shots.isEmpty else {
                Log.write("\(tag): skip, couldn't take a picture of the window (\(ms) ms)")
                self.release(batch)
                return
            }
            let go: @MainActor () -> Void = {
                self.release(batch)
                Log.write("\(tag): pictures up in \(ms) ms, key let through at \(Int((CACurrentMediaTime() - start) * 1000)) ms")
                if early && shots.allSatisfy({ $0.overlay.hasCover }) {
                    self.watchEarly(app, shots, isQuit: isQuit, tag, since: start)
                } else if isQuit {
                    self.watchQuit(app, shots, tag, since: start)
                } else {
                    self.watchClose(pid, shots[0], tag, since: start)
                }
            }
            // Let the event through as soon as the screen is really showing the pictures.
            if let fixed = Config.closeLeadOverride {
                after(fixed, go)
            } else {
                shots[0].overlay.whenShown(frames: 1, cap: Config.closeLeadCap, go)
            }
        }
        after(Config.captureTimeout) { job.run(nil) }

        if Capture.legacy != nil {
            // The usual way: every picture at once, off the main thread.
            //  - the window as it looks on screen (glass and translucent parts included; the
            //    picture of the window on its own renders those lighter, which showed as a
            //    brightening)
            //  - the window on its own, with its shadow, and its exact outline from that
            //  - what's behind the window
            // The key waits only for the first two. The still of what's behind is taken alongside
            // and slipped in under the picture when it's ready: it's only needed once the
            // animation plays while the real window is still on screen, which is later. Mail and
            // Music start their animation the moment the key goes through, so for them the key
            // waits for all three, as before.
            let jobs = found.map { (wid: $0.wid, frame: $0.frame) }
            let pad = Config.shadowPadding
            let diagnose = Prefs.flag("debugLog")
            let waitForBehind = early
            let behind = BehindPictures(count: jobs.count)
            DispatchQueue.global(qos: .userInteractive).async {
                let group = DispatchGroup()
                DispatchQueue.global(qos: .userInteractive).async(group: group) {
                    for (i, j) in jobs.enumerated() {
                        let r = j.frame.insetBy(dx: -pad, dy: -pad)
                        if let img = Capture.behindNow(j.wid, rect: r), img.width > 1, img.height > 1 {
                            behind.items[i] = (img, r)
                        }
                    }
                }
                let pics: [ClosePictures] = jobs.map { j in
                    let p = ClosePictures()
                    // Only the two pictures the close needs, debug log or not, so the log adds
                    // no screen captures of its own.
                    DispatchQueue.concurrentPerform(iterations: 2) { k in
                        if k == 0 {
                            p.look = Capture.looksNow(j.wid, rect: j.frame)
                            p.underOthers = Geo.isUnderOtherWindows(j.wid, frame: j.frame)
                        } else {
                            p.window = Capture.windowNow(j.wid, frame: j.frame)
                            if let w = p.window {
                                p.shape = Overlay.windowShape(w.0, imageRect: w.1, frame: j.frame)
                            }
                        }
                    }
                    return p
                }
                if waitForBehind {
                    group.wait()
                    for (i, p) in pics.enumerated() { p.cover = behind.items[i] }
                }
                DispatchQueue.main.async { MainActor.assumeIsolated { job.run(pics) } }
                group.notify(queue: .main) {
                    MainActor.assumeIsolated {
                        if !waitForBehind { lateCovers.deliver(behind.items) }
                        // Only with the debug log on: save the pictures already taken. No new
                        // captures here. Never holds up a close.
                        guard diagnose, let p = pics.first else { return }
                        if p.cover == nil { p.cover = behind.items[0] }
                        DispatchQueue.global(qos: .utility).async {
                            let saved = Capture.saveForLog(p)
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    Log.write("\(tag): pictures saved: \(saved)")
                                }
                            }
                        }
                    }
                }
            }
        } else {
            // ScreenCaptureKit only (the fast call is missing): one picture after another.
            let pics = found.map { _ in ClosePictures() }
            let gate = Gate(count: found.count * 2, timeout: Config.captureTimeout) { job.run(pics) }
            let pad = Config.shadowPadding
            for (i, t) in found.enumerated() {
                Capture.window(t.wid, frame: t.frame) { image, rect in
                    MainActor.assumeIsolated {
                        if let image { pics[i].window = (image, rect) }
                        gate.arrive()
                    }
                }
                Capture.behind(t.wid, rect: t.frame.insetBy(dx: -pad, dy: -pad)) { image, rect in
                    MainActor.assumeIsolated {
                        if let image { pics[i].cover = (image, rect) }
                        gate.arrive()
                    }
                }
            }
        }
    }

    struct Shot {
        let wid: CGWindowID
        let title: String?
        let overlay: Overlay
    }

    /// Hold the picture until the window has really gone, then play the fade from it.
    /// Take it away instantly instead if:
    ///  - a sheet or alert appears ("Save changes?"),
    ///  - the window's title changes (⌘W closed a tab, and the next tab is showing),
    ///  - the window is still there after a moment (the app is slow or said no).
    private func watchClose(_ pid: pid_t, _ shot: Shot, _ tag: String, since start: Double) {
        final class State {
            var aborted = false; var titleChangedAt: Double?; var why = ""
            var stillUp = false; var how = "gone"
        }
        let state = State()
        // Everything here comes from the window server, every frame; the app is never asked
        // anything (some apps, like Mail and Music, are slow to answer while closing).
        //  - gone from the screen: animate.
        //  - fading out: the app plays its own close animation; ours starts now, and the still
        //    of what's behind stays up until the window has really gone.
        //  - a new, smaller window of the app over it (a "Save changes?" sheet or an alert):
        //    take the picture away, no animation.
        //  - its title changed and it stayed: ⌘W closed a tab, no animation.
        // Otherwise the picture is taken away after closeConfirmTimeout, with no animation.
        let first = Geo.serverWindows()
        let before = Set(first.filter { $0.pid == pid }.map(\.wid))
        let alpha0 = first.first(where: { $0.wid == shot.wid })?.alpha ?? 1
        poll(every: 1.0 / 60.0, timeout: Config.closeConfirmTimeout,
             until: {
                 let all = Geo.serverWindows()
                 guard let me = all.first(where: { $0.wid == shot.wid }) else { return true }
                 if me.alpha < alpha0 - 0.02 {
                     state.stillUp = true
                     state.how = "fading out"
                     return true
                 }
                 let area = me.bounds.width * me.bounds.height
                 if all.contains(where: {
                     $0.pid == pid && !before.contains($0.wid) && $0.bounds.intersects(me.bounds)
                         && $0.bounds.width * $0.bounds.height < area * 0.8
                 }) {
                     state.aborted = true
                     state.why = "a sheet or alert appeared"
                     return true
                 }
                 // A changed title usually means ⌘W closed a tab and the next one is showing. But
                 // some apps (Safari) change the title as the window itself closes, so give it a
                 // moment to go before deciding it was a tab.
                 if state.titleChangedAt == nil, let title = shot.title, let now = me.name, now != title {
                     state.titleChangedAt = CACurrentMediaTime()
                 }
                 if let t = state.titleChangedAt, CACurrentMediaTime() - t > Config.tabCloseGrace {
                     state.aborted = true
                     state.why = "title changed and the window stayed (a tab closed)"
                     return true
                 }
                 return false
             },
             then: { closing in
                 if closing && !state.aborted {
                     Log.write("\(tag): animated at \(Int((CACurrentMediaTime() - start) * 1000)) ms (window \(state.how))")
                     shot.overlay.animate(.close, windowStillUp: state.stillUp)
                     if state.stillUp {
                         // Keep the still of what's behind up until the window has finished its
                         // own animation, so it can't be seen under ours.
                         poll(every: 1.0 / 60.0, timeout: Config.closeLingerTimeout,
                              until: { !Geo.isOnScreen(shot.wid) },
                              then: { gone in
                                  if !gone { Log.write("\(tag): window still on screen after \(Config.closeLingerTimeout) s") }
                                  shot.overlay.windowGone()
                              })
                     }
                     // Some apps only hide the window; if it comes back later, that's an "open".
                     self.onScreenCache.remove(shot.wid)
                     self.lastSnapshot.remove(shot.wid)
                     self.handled[shot.wid] = nil
                 } else {
                     Log.write("\(tag): no animation, \(state.aborted ? state.why : "window still there after \(Config.closeConfirmTimeout) s")")
                     shot.overlay.dismiss()
                 }
             })
    }

    /// Mail and Music (Config.earlyStartApps): they take a long, varying time to take a window
    /// down (120 to 500 ms in Mail), and waiting for that made closing feel slow. So the
    /// animation starts the moment the key has gone through. The still of what's behind stays
    /// over the real window until it has really gone, so nothing of the app's own close shows.
    /// If the app keeps the window after all (a "Save changes?" sheet, a closed tab, or it
    /// doesn't quit), the pictures are taken away and the window shows again. Only the window
    /// server is asked, never the app.
    private func watchEarly(_ app: NSRunningApplication, _ shots: [Shot], isQuit: Bool,
                            _ tag: String, since start: Double) {
        final class State { var gone = Set<CGWindowID>(); var titleChangedAt: Double?; var why = "" }
        let state = State()
        let pid = app.processIdentifier
        let ids = Set(shots.map(\.wid))
        let before = Set(Geo.serverWindows().filter { $0.pid == pid }.map(\.wid))
        for s in shots {
            s.overlay.animate(isQuit ? .quit : .close, windowStillUp: true, linger: Config.earlyConfirmTimeout)
        }
        Log.write("\(tag): animated straight away at \(Int((CACurrentMediaTime() - start) * 1000)) ms (early start)")
        poll(every: 1.0 / 60.0, timeout: Config.earlyConfirmTimeout,
             until: {
                 if isQuit && app.isTerminated { return true }
                 let all = Geo.serverWindows()
                 let left = all.filter { ids.contains($0.wid) && $0.alpha > 0.01 }
                 // Each window that has gone: drop its still now.
                 for s in shots where !state.gone.contains(s.wid) && !left.contains(where: { $0.wid == s.wid }) {
                     state.gone.insert(s.wid)
                     s.overlay.windowGone()
                 }
                 if left.isEmpty { return true }
                 // A new, smaller window of the app over one of them: it asked something.
                 if all.contains(where: { w in
                     w.pid == pid && !before.contains(w.wid) && left.contains {
                         w.bounds.intersects($0.bounds)
                             && w.bounds.width * w.bounds.height < $0.bounds.width * $0.bounds.height * 0.8
                     }
                 }) {
                     state.why = "it asked something (a sheet or alert)"
                     return true
                 }
                 // ⌘W only: the title changed and the window stayed, so a tab closed.
                 if !isQuit, let shot = shots.first, let me = left.first(where: { $0.wid == shot.wid }) {
                     if state.titleChangedAt == nil, let title = shot.title, let now = me.name, now != title {
                         state.titleChangedAt = CACurrentMediaTime()
                     }
                     if let t = state.titleChangedAt, CACurrentMediaTime() - t > Config.tabCloseGrace {
                         state.why = "the title changed and the window stayed (a tab closed)"
                         return true
                     }
                 }
                 return false
             },
             then: { done in
                 let ms = Int((CACurrentMediaTime() - start) * 1000)
                 if done && state.why.isEmpty {
                     for s in shots { s.overlay.windowGone() }
                     Log.write("\(tag): window gone at \(ms) ms")
                     for s in shots {
                         // Some apps only hide the window; if it comes back later, that's an "open".
                         self.onScreenCache.remove(s.wid)
                         self.lastSnapshot.remove(s.wid)
                         self.handled[s.wid] = nil
                     }
                 } else {
                     for s in shots { s.overlay.cancel() }
                     Log.write("\(tag): put the window back at \(ms) ms, \(state.why.isEmpty ? "still there after \(Config.earlyConfirmTimeout) s" : state.why)")
                 }
             })
    }

    /// Same as close, for every window of an app that's quitting. Again only the window server
    /// is asked: the app has gone, its windows have, or it put up a new, smaller window over one
    /// of them (it asked something, like "Save changes?").
    private func watchQuit(_ app: NSRunningApplication, _ shots: [Shot], _ tag: String, since start: Double) {
        final class State { var aborted = false }
        let state = State()
        let pid = app.processIdentifier
        let before = Set(Geo.serverWindows().filter { $0.pid == pid }.map(\.wid))
        let ids = Set(shots.map(\.wid))
        poll(every: 1.0 / 60.0, timeout: Config.quitConfirmTimeout,
             until: {
                 if app.isTerminated { return true }
                 let all = Geo.serverWindows()
                 let left = all.filter { ids.contains($0.wid) }
                 if left.isEmpty { return true }
                 let asked = all.contains { w in
                     w.pid == pid && !before.contains(w.wid) && left.contains {
                         w.bounds.intersects($0.bounds)
                             && w.bounds.width * w.bounds.height < $0.bounds.width * $0.bounds.height * 0.8
                     }
                 }
                 if asked {
                     state.aborted = true
                     return true
                 }
                 return false
             },
             then: { quit in
                 Log.write("\(tag): \(quit && !state.aborted ? "animated \(shots.count) window(s) at \(Int((CACurrentMediaTime() - start) * 1000)) ms" : "no animation, the app didn't quit or asked something")")
                 for s in shots {
                     if quit && !state.aborted { s.overlay.animate(.quit) } else { s.overlay.dismiss() }
                 }
             })
    }
}

// MARK: - Menu bar

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Prefs.register()
        if !Prefs.flag("hideMenuBarIcon") { showStatusItem() }
        Engine.shared.start()
    }

    private func showStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: "AniBehave")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    /// Opening AniBehave again while it's running (Spotlight, Finder, Launchpad) brings the
    /// menu bar icon back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if statusItem == nil {
            Prefs.setFlag("hideMenuBarIcon", false)
            showStatusItem()
        }
        return false
    }

    @objc private func hideMenuBarIcon() {
        // Wait for the menu to close before asking.
        after(0) {
            do {
                if !Prefs.flag("hideIconExplained") {
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    alert.messageText = "Hide the AniBehave icon?"
                    alert.informativeText = "AniBehave keeps running. To show the icon again, open AniBehave again "
                        + "from Spotlight, Finder or Launchpad."
                    alert.addButton(withTitle: "Hide Icon")
                    alert.addButton(withTitle: "Cancel")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                    Prefs.setFlag("hideIconExplained", true)
                }
                Prefs.setFlag("hideMenuBarIcon", true)
                if let item = self.statusItem {
                    NSStatusBar.system.removeStatusItem(item)
                    self.statusItem = nil
                }
            }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        addToggle(menu, "Animations", "enabled")
        menu.addItem(.separator())
        addToggle(menu, "Animate New Windows", "animateOpen")
        addToggle(menu, "Animate ⌘W and Close Button", "animateClose")
        addToggle(menu, "Animate ⌘Q", "animateQuit")
        menu.addItem(.separator())

        let ax = Engine.shared.hasAccessibility
        let sr = Engine.shared.hasScreenRecording
        let axItem = NSMenuItem(title: ax ? "Accessibility: allowed" : "Accessibility: needed… (click)",
                                action: ax ? nil : #selector(openAccessibility), keyEquivalent: "")
        axItem.target = self
        menu.addItem(axItem)
        let srItem = NSMenuItem(title: sr ? "Screen Recording: allowed" : "Screen Recording: needed… (click)",
                                action: sr ? nil : #selector(openScreenRecording), keyEquivalent: "")
        srItem.target = self
        menu.addItem(srItem)
        menu.addItem(.separator())

        // Skip the app you were just using (status-bar menus don't take focus from it).
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           let id = front.bundleIdentifier {
            let name = front.localizedName ?? id
            let builtIn = Config.excludedApps.contains(id) || Config.nativeAnimatedApps.contains(id)
            let item = NSMenuItem(title: builtIn ? "\(name) is always skipped" : "Skip \(name)",
                                  action: builtIn ? nil : #selector(toggleSkip(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.state = Engine.shared.isSkipped(id) ? .on : .off
            menu.addItem(item)
        }
        let skipped = Engine.shared.skippedApps
        if !skipped.isEmpty {
            let parent = NSMenuItem(title: "Skipped Apps", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for id in skipped {
                let item = NSMenuItem(title: appName(id), action: #selector(toggleSkip(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = id
                item.state = .on
                sub.addItem(item)
            }
            parent.submenu = sub
            menu.addItem(parent)
        }
        menu.addItem(.separator())

        addToggle(menu, "Debug Log", "debugLog")
        let openLog = NSMenuItem(title: "Open Debug Log", action: #selector(openDebugLog), keyEquivalent: "")
        openLog.target = self
        menu.addItem(openLog)
        menu.addItem(.separator())

        let hide = NSMenuItem(title: "Hide Menu Bar Icon", action: #selector(hideMenuBarIcon), keyEquivalent: "")
        hide.target = self
        menu.addItem(hide)

        let quit = NSMenuItem(title: "Quit AniBehave", action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func addToggle(_ menu: NSMenu, _ title: String, _ key: String) {
        let item = NSMenuItem(title: title, action: #selector(toggle(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = key
        item.state = Prefs.flag(key) ? .on : .off
        menu.addItem(item)
    }

    @objc private func openDebugLog() {
        Log.write("log opened")
        NSWorkspace.shared.open(Log.url)
    }

    @objc private func toggle(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        Prefs.setFlag(key, !Prefs.flag(key))
    }

    @objc private func toggleSkip(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        Engine.shared.setSkipped(id, !Engine.shared.isSkipped(id))
    }

    private func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path)
    }

    @objc private func openAccessibility() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    @objc private func openScreenRecording() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    private func openURL(_ s: String) {
        if let url = URL(string: s) { NSWorkspace.shared.open(url) }
    }
}

// MARK: - Entry point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
