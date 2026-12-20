// StackedDisplay: makes macOS treat two or more physical monitors as one display.
//
// How it works: it creates one virtual display the size of the monitors combined,
// captures it with ScreenCaptureKit, and draws each monitor's slice of the picture
// in a borderless window on that monitor. The real monitors are parked at a corner
// of the desktop so the pointer and windows stay on the merged display.
import AppKit
import ScreenCaptureKit
import CoreMedia
import IOSurface
import ApplicationServices
import ServiceManagement
import Carbon.HIToolbox

// MARK: - helpers

let virtualVendor: UInt32 = 0x5354
let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/StackedDisplay.log")
func log(_ s: String) {
    let line = "\(Date()) \(s)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(to: logURL, atomically: true, encoding: .utf8) }
}

func displayID(_ s: NSScreen) -> CGDirectDisplayID {
    (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
}
func screen(for id: CGDirectDisplayID) -> NSScreen? { NSScreen.screens.first { displayID($0) == id } }

func onlineDisplays() -> [CGDirectDisplayID] {
    var n: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &n)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
    CGGetOnlineDisplayList(n, &ids, &n)
    return Array(ids.prefix(Int(n))).filter { CGDisplayVendorNumber($0) != virtualVendor }
}

/// A key that stays the same for a monitor across unplug and replug.
func displayKey(_ id: CGDirectDisplayID) -> String {
    if CGDisplayIsBuiltin(id) != 0 { return "builtin" }
    let name = screen(for: id)?.localizedName ?? "display"
    return "\(name)#\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(CGDisplaySerialNumber(id))"
}

struct Disp { let id: CGDirectDisplayID; let key: String; let name: String }
struct ActiveDisp { let id: CGDirectDisplayID; let key: String; let raw: CGRect; let rel: CGRect }

/// External monitors that can be merged.
func externals() -> [Disp] {
    var seen = Set<String>(), out: [Disp] = []
    for s in NSScreen.screens.sorted(by: { displayID($0) < displayID($1) }) {
        let id = displayID(s)
        guard CGDisplayIsBuiltin(id) == 0, CGDisplayVendorNumber(id) != virtualVendor else { continue }
        var k = displayKey(id), i = 2
        while seen.contains(k) { k = displayKey(id) + "#\(i)"; i += 1 }
        seen.insert(k)
        out.append(Disp(id: id, key: k, name: s.localizedName))
    }
    return out
}

func union(_ rs: [CGRect]) -> CGRect { rs.dropFirst().reduce(rs.first ?? .zero) { $0.union($1) } }

/// Push monitors apart by `gap` points per bezel, so the picture skips what a bezel would hide.
func applyGap(_ rects: [String: CGRect], gap: CGFloat) -> [String: CGRect] {
    guard gap > 0 else { return rects }
    return rects.mapValues { r in
        let cols = Set(rects.values.filter { $0.maxX <= r.minX + 1 }.map { $0.maxX.rounded() }).count
        let rows = Set(rects.values.filter { $0.maxY <= r.minY + 1 }.map { $0.maxY.rounded() }).count
        return r.offsetBy(dx: gap * CGFloat(cols), dy: gap * CGFloat(rows))
    }
}

enum State { case idle, starting, active }

// MARK: - app

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, SCStreamOutput, SCStreamDelegate {
    let d = UserDefaults.standard
    var enabled = true                   // what the user wants
    var state = State.idle               // what is currently happening
    var gen = 0                          // bumped on every teardown; stale async steps check it
    var virtualDisplay: CGVirtualDisplay?
    var stream: SCStream?
    var active: [ActiveDisp] = []        // monitors in the current merge
    var canvas = CGSize.zero             // merged size in points
    var rawUnion = CGSize.zero           // monitors' combined size without bezel gap
    var asMain = false                   // merged display is the main display
    var parked = false                   // the real monitors are parked at a corner right now
    var lastLayout: [String: CGRect] = [:]
    var savedOrigins: [String: CGPoint] = [:]
    var windows: [NSWindow] = []
    var layers: [CALayer] = []
    var statusItem: NSStatusItem!
    var sw: NSSwitch?
    var statusLine: NSMenuItem?
    var note: String?
    var guardTimer: Timer?
    var axTimer: Timer?
    var axWasTrusted = false
    var pendingStart: DispatchWorkItem?
    var hotKeyRef: EventHotKeyRef?
    var hotKeyHandlerInstalled = false
    let captureQueue = DispatchQueue(label: "stacked.capture", qos: .userInteractive)

    // MARK: launch

    func applicationDidFinishLaunching(_ n: Notification) {
        d.register(defaults: ["placement": "right", "gap": 0, "fps": 60, "mergeOnLaunch": true,
                              "moveWindows": true, "pointerGuard": true, "hotkey": true, "makeMain": false])
        guard CGPreflightScreenCaptureAccess() else {
            log("no screen recording permission; requesting")
            CGRequestScreenCaptureAccess()
            alert("StackedDisplay needs Screen Recording permission to show the merged display on your monitors.\n\nTurn it on in System Settings > Privacy & Security > Screen & System Audio Recording, then open StackedDisplay again.")
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(u) }
            NSApp.terminate(nil)
            return
        }
        // Recover the saved arrangement if the app died while the monitors were parked.
        parked = d.bool(forKey: "parked")
        if let so = d.dictionary(forKey: "savedOrigins") as? [String: [Double]] {
            savedOrigins = so.compactMapValues { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
        }
        enabled = d.bool(forKey: "mergeOnLaunch")
        setupStatusItem()
        if d.bool(forKey: "hotkey") { registerHotKey() }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)

        axWasTrusted = AXIsProcessTrusted()
        log("launch: accessibility=\(axWasTrusted) enabled=\(enabled) parked=\(parked)")
        if d.bool(forKey: "moveWindows") && !axWasTrusted { askForAccessibility() }
        axTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in self.pollAccessibility() }
        start()
    }

    // MARK: on / off

    @objc func toggle() {
        enabled.toggle()
        log("toggle -> enabled=\(enabled)")
        if enabled { start() } else { teardown(restore: true) }
        updateMenu()
    }

    func selection() -> (sel: [Disp], ready: Bool) {
        let ext = externals()
        if let saved = d.stringArray(forKey: "selected") {
            let sel = ext.filter { saved.contains($0.key) }
            return (sel, sel.count >= 2 && sel.count == saved.count)
        }
        return (ext, ext.count >= 2)
    }

    func start() {
        guard enabled, state == .idle else { return }
        let (sel, ready) = selection()
        guard ready else {
            log("waiting: \(sel.count) of the chosen monitors connected")
            note = "Waiting for the monitors to connect"; updateMenu()
            return
        }
        // Layout = how the monitors are arranged in System Settings > Displays.
        var rects: [String: CGRect] = [:]
        if parked, sel.allSatisfy({ lastLayout[$0.key] != nil }) {
            for s in sel { rects[s.key] = lastLayout[s.key] }
        } else {
            let u = union(sel.map { CGDisplayBounds($0.id) })
            for s in sel { rects[s.key] = CGDisplayBounds(s.id).offsetBy(dx: -u.minX, dy: -u.minY) }
        }
        lastLayout = rects
        if !parked {
            savedOrigins = [:]
            for id in onlineDisplays() { savedOrigins[displayKey(id)] = CGDisplayBounds(id).origin }
            for s in sel { savedOrigins[s.key] = CGDisplayBounds(s.id).origin }
            d.set(savedOrigins.mapValues { [Double($0.x), Double($0.y)] }, forKey: "savedOrigins")
        }
        let gapped = applyGap(rects, gap: CGFloat(d.integer(forKey: "gap")))
        active = sel.map { ActiveDisp(id: $0.id, key: $0.key, raw: rects[$0.key]!, rel: gapped[$0.key]!) }
        canvas = union(Array(gapped.values)).size
        rawUnion = union(Array(rects.values)).size
        log("start: \(sel.map { "\($0.name) \(rects[$0.key]!)" }) canvas=\(Int(canvas.width))x\(Int(canvas.height))")

        state = .starting
        note = "Starting"; updateMenu()
        guard createVirtualDisplay() else { giveUp("macOS refused to create the merged display."); return }
        waitForVirtualDisplay(tries: 40, gen: gen)
    }

    /// Stop merging. `restore` puts the monitors back where they were.
    func teardown(restore: Bool) {
        if state == .active && restore { moveWindowsBack() }
        gen += 1
        pendingStart?.cancel(); pendingStart = nil
        guardTimer?.invalidate(); guardTimer = nil
        let s = stream; stream = nil
        s?.stopCapture(completionHandler: nil)
        windows.forEach { $0.orderOut(nil) }; windows = []; layers = []
        virtualDisplay = nil
        state = .idle
        note = nil
        if restore && parked {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { if self.state == .idle { self.restoreArrangement() } }
        }
        updateMenu()
        log("teardown restore=\(restore)")
    }

    func restoreArrangement() {
        var cfg: CGDisplayConfigRef?
        guard parked, CGBeginDisplayConfiguration(&cfg) == .success else { return }
        var missing = false
        let online = onlineDisplays()
        for a in active where !online.contains(a.id) { missing = true }
        for id in online {
            let key = active.first { $0.id == id }?.key ?? displayKey(id)
            if let o = savedOrigins[key] { CGConfigureDisplayOrigin(cfg, id, Int32(o.x), Int32(o.y)) }
        }
        let r = CGCompleteDisplayConfiguration(cfg, .forSession)
        if !missing { parked = false; d.set(false, forKey: "parked") }
        log("restored arrangement result=\(r.rawValue) \(online.map { "\($0): \(CGDisplayBounds($0))" })")
    }

    func giveUp(_ msg: String) {
        log("FAIL: \(msg)")
        enabled = false
        teardown(restore: true)
        alert(msg)
    }

    func settingsChanged() {
        if state != .idle { teardown(restore: true) }
        if enabled { scheduleStart(after: 2.5) }
    }

    // MARK: virtual display

    func createVirtualDisplay() -> Bool {
        let hiDPI = active.allSatisfy { (screen(for: $0.id)?.backingScaleFactor ?? 1) >= 2 }
        let scale: CGFloat = hiDPI ? 2 : 1
        guard let desc = CGVirtualDisplayDescriptor() else { return false }
        desc.setDispatchQueue(DispatchQueue.main)
        desc.name = "Merged Display"
        desc.maxPixelsWide = UInt32(canvas.width * scale); desc.maxPixelsHigh = UInt32(canvas.height * scale)
        var mmPerPoint: CGFloat = 0.18
        if let f = active.first {
            let mm = CGDisplayScreenSize(f.id).width, pts = CGDisplayBounds(f.id).width
            if mm > 0 && pts > 0 { mmPerPoint = mm / pts }
        }
        desc.sizeInMillimeters = CGSize(width: canvas.width * mmPerPoint, height: canvas.height * mmPerPoint)
        desc.vendorID = virtualVendor; desc.productID = 0x4b44; desc.serialNum = 1
        guard let v = CGVirtualDisplay(descriptor: desc), let s = CGVirtualDisplaySettings() else { return false }
        s.hiDPI = hiDPI ? 1 : 0
        s.modes = [CGVirtualDisplayMode(width: UInt(canvas.width), height: UInt(canvas.height), refreshRate: 60)].compactMap { $0 }
        let ok = v.apply(s)
        virtualDisplay = v
        log("virtual display id=\(v.displayID) hiDPI=\(hiDPI) applySettings=\(ok)")
        return ok
    }

    func waitForVirtualDisplay(tries: Int, gen g: Int) {
        guard g == gen, let v = virtualDisplay else { return }
        if screen(for: v.displayID) != nil {
            arrange()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if g == self.gen { self.startCapture(gen: g) } }
            return
        }
        if tries == 0 { giveUp("The merged display did not appear."); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.waitForVirtualDisplay(tries: tries - 1, gen: g) }
    }

    /// Place the merged display, and park the real monitors as one block that touches the
    /// desktop only at a corner. The block keeps the monitors' own layout.
    func arrange() {
        guard let v = virtualDisplay else { return }
        let ids = Set(active.map { $0.id })
        let mainID = CGMainDisplayID()
        let others = onlineDisplays().filter { !ids.contains($0) }
        asMain = d.bool(forKey: "makeMain") || ids.contains(mainID) || others.isEmpty
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { log("begin config failed"); return }
        var vOrigin = CGPoint.zero, block = CGPoint.zero
        let C = canvas, U = rawUnion
        if asMain {
            // Merged display at 0,0 (which makes it main); other screens slide to its left.
            var leftEdge: CGFloat = 0
            if !others.isEmpty {
                let ou = union(others.map { CGDisplayBounds($0) })
                for o in others {
                    let b = CGDisplayBounds(o)
                    CGConfigureDisplayOrigin(cfg, o, Int32(b.minX - ou.maxX), Int32(b.minY - ou.maxY + C.height))
                }
                leftEdge = -ou.width
            }
            block = CGPoint(x: leftEdge - U.width, y: C.height)
        } else {
            let a = CGDisplayBounds(mainID)
            switch d.string(forKey: "placement") ?? "right" {
            case "left":  vOrigin = CGPoint(x: a.minX - C.width, y: a.maxY - C.height); block = CGPoint(x: a.maxX, y: a.maxY)
            case "above": vOrigin = CGPoint(x: a.minX, y: a.minY - C.height);            block = CGPoint(x: a.minX - U.width, y: a.maxY)
            case "below": vOrigin = CGPoint(x: a.minX, y: a.maxY);                       block = CGPoint(x: a.minX - U.width, y: a.minY - U.height)
            default:      vOrigin = CGPoint(x: a.maxX, y: a.maxY - C.height);            block = CGPoint(x: a.minX - U.width, y: a.maxY)
            }
        }
        CGConfigureDisplayOrigin(cfg, v.displayID, Int32(vOrigin.x), Int32(vOrigin.y))
        for a in active { CGConfigureDisplayOrigin(cfg, a.id, Int32(block.x + a.raw.minX), Int32(block.y + a.raw.minY)) }
        let r = CGCompleteDisplayConfiguration(cfg, .forSession)
        parked = true; d.set(true, forKey: "parked")
        log("arrange result=\(r.rawValue) asMain=\(asMain) merged=\(CGDisplayBounds(v.displayID)) parked=\(active.map { CGDisplayBounds($0.id) })")
    }

    // MARK: capture

    func startCapture(gen g: Int) {
        guard let v = virtualDisplay else { return }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, err in
            DispatchQueue.main.async {
                guard g == self.gen else { return }
                guard let disp = content?.displays.first(where: { $0.displayID == v.displayID }) else {
                    self.giveUp("Could not capture the merged display: \(err?.localizedDescription ?? "not listed")"); return
                }
                let scale = screen(for: v.displayID)?.backingScaleFactor ?? 1
                let cfg = SCStreamConfiguration()
                cfg.width = Int(self.canvas.width * scale); cfg.height = Int(self.canvas.height * scale)
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, self.d.integer(forKey: "fps"))))
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = true
                cfg.queueDepth = 3
                cfg.capturesAudio = false
                let s = SCStream(filter: SCContentFilter(display: disp, excludingWindows: []), configuration: cfg, delegate: self)
                do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.captureQueue) }
                catch { self.giveUp("addStreamOutput: \(error.localizedDescription)"); return }
                s.startCapture { e in
                    DispatchQueue.main.async {
                        guard g == self.gen else { s.stopCapture(completionHandler: nil); return }
                        if let e = e { self.giveUp("Capture failed to start: \(e.localizedDescription)"); return }
                        log("capture started \(cfg.width)x\(cfg.height) @\(self.d.integer(forKey: "fps"))fps")
                        self.stream = s
                        self.state = .active
                        self.note = nil
                        self.buildWindows()
                        if self.d.bool(forKey: "moveWindows") { self.rescueWindows(userAsked: false) }
                        self.guardTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { _ in self.guardPointer() }
                        self.updateMenu()
                    }
                }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = sb.imageBuffer, let surf = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        DispatchQueue.main.async {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for l in self.layers { l.contents = surf }
            CATransaction.commit()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            guard stream === self.stream else { return }      // we stopped it ourselves
            log("stream stopped unexpectedly: \(error.localizedDescription)")
            self.teardown(restore: true)
            if self.enabled { self.scheduleStart(after: 3) }
        }
    }

    // MARK: the picture windows, one per real monitor

    func buildWindows() {
        windows.forEach { $0.orderOut(nil) }; windows = []; layers = []
        for a in active {
            guard let scr = screen(for: a.id) else { log("screen \(a.id) missing"); continue }
            let w = NSWindow(contentRect: scr.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            w.isOpaque = true; w.backgroundColor = .black; w.hasShadow = false
            w.ignoresMouseEvents = true
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            let view = NSView(frame: NSRect(origin: .zero, size: scr.frame.size))
            view.wantsLayer = true; view.layer?.masksToBounds = true; view.layer?.backgroundColor = NSColor.black.cgColor
            // The layer holds the whole merged picture; shift it so this monitor's slice shows.
            let l = CALayer()
            l.frame = CGRect(x: -a.rel.minX, y: -(canvas.height - a.rel.maxY), width: canvas.width, height: canvas.height)
            l.contentsGravity = .resize; l.magnificationFilter = .nearest; l.minificationFilter = .linear
            l.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
            view.layer?.addSublayer(l)
            w.contentView = view
            w.setFrame(scr.frame, display: true)
            w.orderFrontRegardless()
            windows.append(w); layers.append(l)
        }
    }

    @objc func screensChanged() {
        log("screens changed (state=\(state)): \(NSScreen.screens.map { "\($0.localizedName) \($0.frame)" })")
        switch state {
        case .starting: return
        case .active:
            if active.contains(where: { screen(for: $0.id) == nil }) {
                log("a monitor went away; pausing until it is back")
                teardown(restore: false)
                note = "Waiting for the monitors to connect"; updateMenu()
            } else { buildWindows() }
        case .idle:
            if enabled { scheduleStart(after: 2.5) }
        }
    }

    func scheduleStart(after s: Double) {
        pendingStart?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.start() }
        pendingStart = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }

    // MARK: moving other apps' windows (needs Accessibility)

    /// Move windows whose centre lies in a `src` rect so they keep the same offset from `dst`.
    func moveWindows(_ maps: [(src: CGRect, dst: CGPoint)]) -> Int {
        var n = 0
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.5)
            var val: CFTypeRef?
            guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &val) == .success, let wins = val as? [AXUIElement] else { continue }
            for w in wins {
                var pv: CFTypeRef?, sv: CFTypeRef?
                guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pv) == .success,
                      AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success,
                      let pvv = pv, let svv = sv else { continue }
                var p = CGPoint.zero, sz = CGSize.zero
                AXValueGetValue(pvv as! AXValue, .cgPoint, &p); AXValueGetValue(svv as! AXValue, .cgSize, &sz)
                let c = CGPoint(x: p.x + sz.width / 2, y: p.y + sz.height / 2)
                guard let m = maps.first(where: { $0.src.contains(c) }) else { continue }
                var np = CGPoint(x: m.dst.x + (p.x - m.src.minX), y: m.dst.y + (p.y - m.src.minY))
                if let a = AXValueCreate(.cgPoint, &np) {
                    let r = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, a)
                    log("moved a window of \(app.localizedName ?? "?") \(p) -> \(np) result=\(r.rawValue)")
                    if r == .success { n += 1 }
                }
            }
        }
        return n
    }

    /// Bring windows that sit on the hidden real monitors onto the merged display, same spot.
    func rescueWindows(userAsked: Bool) {
        guard state == .active, let v = virtualDisplay else {
            if userAsked { alert("Turn on Merge displays first.") }
            return
        }
        guard AXIsProcessTrusted() else {
            log("rescue skipped: no accessibility permission")
            if userAsked { askForAccessibility() }
            return
        }
        let vb = CGDisplayBounds(v.displayID)
        let n = moveWindows(active.map { (src: CGDisplayBounds($0.id), dst: CGPoint(x: vb.minX + $0.rel.minX, y: vb.minY + $0.rel.minY)) })
        log("rescue done: \(n) window(s) moved")
    }

    @objc func rescueFromMenu() { rescueWindows(userAsked: true) }

    /// Before un-merging, hand each window back to the real monitor it is showing on.
    func moveWindowsBack() {
        guard d.bool(forKey: "moveWindows"), AXIsProcessTrusted(), let v = virtualDisplay else { return }
        let vb = CGDisplayBounds(v.displayID)
        let n = moveWindows(active.map { (src: $0.rel.offsetBy(dx: vb.minX, dy: vb.minY), dst: CGDisplayBounds($0.id).origin) })
        log("move back done: \(n) window(s) moved")
    }

    func askForAccessibility() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Let StackedDisplay move your windows?"
        a.informativeText = "Windows that are on the monitors being merged end up hidden behind the merged picture. With Accessibility permission, StackedDisplay moves them onto the merged display for you, in the same spot.\n\nTurn on StackedDisplay in System Settings > Privacy & Security > Accessibility. It takes effect right away."
        a.addButton(withTitle: "Open Accessibility Settings")
        a.addButton(withTitle: "Not Now")
        if a.runModal() == .alertFirstButtonReturn {
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(u) }
        }
    }

    func pollAccessibility() {
        let t = AXIsProcessTrusted()
        if t && !axWasTrusted {
            log("accessibility granted")
            if state == .active && d.bool(forKey: "moveWindows") { rescueWindows(userAsked: false) }
        }
        axWasTrusted = t
    }

    /// If the pointer strays onto a hidden real monitor, put it back at the nearest visible point.
    func guardPointer() {
        guard state == .active, d.bool(forKey: "pointerGuard"), let v = virtualDisplay,
              let loc = CGEvent(source: nil)?.location,
              active.contains(where: { CGDisplayBounds($0.id).contains(loc) }) else { return }
        let safe = CGDisplayBounds(asMain ? v.displayID : CGMainDisplayID()).insetBy(dx: 4, dy: 4)
        CGWarpMouseCursorPosition(CGPoint(x: min(max(loc.x, safe.minX), safe.maxX), y: min(max(loc.y, safe.minY), safe.maxY)))
    }

    // MARK: menu bar

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let m = NSMenu(); m.delegate = self; m.autoenablesItems = false
        statusItem.menu = m
        updateMenu()
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()

        // Row 1: the on/off switch.
        let row = NSMenuItem()
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 36))
        let title = NSTextField(labelWithString: "Merge displays")
        title.font = .systemFont(ofSize: 13, weight: .semibold); title.frame = NSRect(x: 14, y: 9, width: 130, height: 18)
        let hint = NSTextField(labelWithString: d.bool(forKey: "hotkey") ? "⌃⌥⌘M" : "")
        hint.font = .systemFont(ofSize: 12); hint.textColor = .secondaryLabelColor; hint.frame = NSRect(x: 150, y: 9, width: 70, height: 18)
        let s = NSSwitch(); s.frame = NSRect(x: 290 - 14 - 42, y: 6, width: 42, height: 24)
        s.target = self; s.action = #selector(toggle); s.state = enabled ? .on : .off
        v.addSubview(title); v.addSubview(hint); v.addSubview(s)
        row.view = v; sw = s
        m.addItem(row)
        let st = NSMenuItem(title: "", action: nil, keyEquivalent: ""); st.isEnabled = false
        statusLine = st; m.addItem(st)
        m.addItem(.separator())

        // Which monitors.
        let ext = externals(), chosen = Set(selection().sel.map { $0.key })
        let dm = NSMenu()
        if ext.isEmpty { dm.addItem(withTitle: "No external monitors found", action: nil, keyEquivalent: "").isEnabled = false }
        for e in ext {
            let i = dm.addItem(withTitle: e.name, action: #selector(toggleDisplay(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = e.key; i.state = chosen.contains(e.key) ? .on : .off
        }
        dm.addItem(.separator())
        dm.addItem(withTitle: "Layout follows System Settings > Displays", action: nil, keyEquivalent: "").isEnabled = false
        addSub(m, "Monitors to merge", dm)

        addSub(m, "Merged display position", choiceMenu(key: "placement", [("Right of main screen", "right"), ("Left of main screen", "left"), ("Above main screen", "above"), ("Below main screen", "below")]))
        addSub(m, "Bezel gap", choiceMenu(key: "gap", [("None", 0), ("16 px", 16), ("32 px", 32), ("48 px", 48), ("64 px", 64), ("96 px", 96), ("128 px", 128)]))
        addSub(m, "Frame rate", choiceMenu(key: "fps", [("30 fps (lighter)", 30), ("60 fps", 60)]))
        m.addItem(.separator())

        addCheck(m, "Merge when StackedDisplay opens", "mergeOnLaunch")
        addCheck(m, "Move windows along when merging", "moveWindows")
        addCheck(m, "Keep pointer off the hidden monitors", "pointerGuard")
        addCheck(m, "Use merged display as main display", "makeMain")
        addCheck(m, "Keyboard shortcut ⌃⌥⌘M", "hotkey")
        let login = m.addItem(withTitle: "Open at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self; login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        m.addItem(.separator())

        m.addItem(withTitle: "Bring hidden windows here", action: #selector(rescueFromMenu), keyEquivalent: "").target = self
        if !AXIsProcessTrusted() {
            m.addItem(withTitle: "Grant Accessibility to move windows…", action: #selector(askAX), keyEquivalent: "").target = self
        }
        m.addItem(.separator())
        m.addItem(withTitle: "Quit StackedDisplay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        updateMenu()
    }

    func addSub(_ m: NSMenu, _ title: String, _ sub: NSMenu) {
        let i = m.addItem(withTitle: title, action: nil, keyEquivalent: ""); i.submenu = sub
    }

    func choiceMenu(key: String, _ options: [(String, Any)]) -> NSMenu {
        let sub = NSMenu()
        let cur = d.object(forKey: key)
        for (title, value) in options {
            let i = sub.addItem(withTitle: title, action: #selector(pickChoice(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = [key, value]
            i.state = (cur as? NSObject)?.isEqual(value) == true ? .on : .off
        }
        return sub
    }

    func addCheck(_ m: NSMenu, _ title: String, _ key: String) {
        let i = m.addItem(withTitle: title, action: #selector(flipBool(_:)), keyEquivalent: "")
        i.target = self; i.representedObject = key; i.state = d.bool(forKey: key) ? .on : .off
    }

    @objc func pickChoice(_ i: NSMenuItem) {
        guard let pair = i.representedObject as? [Any], let key = pair.first as? String else { return }
        d.set(pair[1], forKey: key)
        log("setting \(key)=\(pair[1])")
        settingsChanged()
    }

    @objc func flipBool(_ i: NSMenuItem) {
        guard let key = i.representedObject as? String else { return }
        let on = !d.bool(forKey: key)
        d.set(on, forKey: key)
        log("setting \(key)=\(on)")
        switch key {
        case "hotkey": if on { registerHotKey() } else { unregisterHotKey() }
        case "makeMain": settingsChanged()
        case "moveWindows": if on { if AXIsProcessTrusted() { rescueWindows(userAsked: false) } else { askForAccessibility() } }
        default: break
        }
    }

    @objc func toggleDisplay(_ i: NSMenuItem) {
        guard let key = i.representedObject as? String else { return }
        var set = Set(selection().sel.map { $0.key })
        if set.contains(key) { set.remove(key) } else { set.insert(key) }
        d.set(Array(set).sorted(), forKey: "selected")
        log("setting selected=\(set.sorted())")
        settingsChanged()
        updateMenu()
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch { alert("Could not change the login item: \(error.localizedDescription)") }
    }

    @objc func askAX() { askForAccessibility() }

    func updateMenu() {
        guard statusItem != nil else { return }
        let on = state == .active
        statusItem.button?.image = NSImage(systemSymbolName: on ? "rectangle.split.1x2.fill" : "rectangle.split.1x2", accessibilityDescription: "StackedDisplay")
        sw?.state = enabled ? .on : .off
        let text: String
        if on { text = "On: \(active.count) monitors as one \(Int(canvas.width))×\(Int(canvas.height)) display" }
        else if let n = note { text = n }
        else if enabled { text = selection().ready ? "Starting" : "Pick two or more monitors to merge" }
        else { text = "Off: monitors are separate" }
        statusLine?.title = text
    }

    // MARK: hotkey

    func registerHotKey() {
        if !hotKeyHandlerInstalled {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { delegate.toggle() }
                return noErr
            }, 1, &spec, nil, nil)
            hotKeyHandlerInstalled = true
        }
        guard hotKeyRef == nil else { return }
        let id = EventHotKeyID(signature: OSType(0x53544b44), id: 1)
        let st = RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(controlKey | optionKey | cmdKey), id, GetApplicationEventTarget(), 0, &hotKeyRef)
        log("hotkey registered status=\(st)")
    }

    func unregisterHotKey() {
        if let r = hotKeyRef { UnregisterEventHotKey(r); hotKeyRef = nil }
    }

    func alert(_ msg: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = "StackedDisplay"; a.informativeText = msg; a.runModal()
    }

    func applicationWillTerminate(_ n: Notification) {
        if state == .active { moveWindowsBack() }
        stream?.stopCapture(completionHandler: nil)
        windows.forEach { $0.orderOut(nil) }
        let had = virtualDisplay != nil
        virtualDisplay = nil
        if had || parked {
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))   // let the merged display go away first
            restoreArrangement()
        }
        log("quit")
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
signal(SIGTERM) { _ in DispatchQueue.main.async { NSApp.terminate(nil) } }
signal(SIGINT) { _ in DispatchQueue.main.async { NSApp.terminate(nil) } }
app.run()
