import Foundation
import AppKit
import IOKit.hid
import CoreGraphics
import ApplicationServices

let kVK_LeftBracket: CGKeyCode = 0x21, kVK_RightBracket: CGKeyCode = 0x1E
let kVK_Left: CGKeyCode = 0x7B, kVK_Right: CGKeyCode = 0x7C, kVK_Down: CGKeyCode = 0x7D, kVK_Up: CGKeyCode = 0x7E

enum Action {
    case missionControl
    case appExpose
    case prevSpace, nextSpace
    case back, forward
    case mouseButton(Int)
    case shortcut(CGKeyCode, CGEventFlags)
    case none
}

let CID_BACK: UInt16 = 0x0053, CID_FWD: UInt16 = 0x0056, CID_GESTURE: UInt16 = 0x00C3

enum ClassifierKind: String { case legacy, v2 }

struct GestureParams {
    var classifier = ClassifierKind.legacy
    var log = false
    var clickRadiusMM = 4.0
    var swipeMM = 8.0
    var lockRatio = 1.7
    var clickMaxMs = 400.0
    var settleMs = 25.0
    var settleAfterMoveMs = 80.0
    var moveRecentMs = 150.0
    var earlyFire = true
}

struct Config {
    var buttons: [UInt16: Action] = [
        CID_GESTURE: .missionControl,
        CID_BACK:    .back,
        CID_FWD:     .forward,
    ]
    var gestureSwipes = true
    var gestureThreshold = 60
    var gesture = GestureParams()

    var dpi: Int? = 1000
    var smartShiftThreshold: UInt8? = 20

    var smoothScroll = true
    var scrollStep = 33.6
    var scrollSpeed = 2.70
    var glideIntensity = 0.5
    var scrollDeadZone = 1.0
    var scrollDash = 5.0
    var reverseMouseScroll = false

    var scrollTransition: Double {
        let i = min(max(glideIntensity, 0), 1)
        return i < 0.5 ? pow(0.085, i * 2) : 0.085 * pow(0.019 / 0.085, i * 2 - 1)
    }
    var scrollFilter: Double {
        let i = min(max(glideIntensity, 0), 1)
        return i >= 0.5 ? 0.23 : 1 - (1 - 0.23) * i * 2
    }
    var scrollEffectiveDeadZone: Double { scrollDeadZone * min(1, scrollTransition / 0.085) }

    var ignoredApps = ["NVIDIA GeForce Now", "GeForce NOW"]
}
let probeOnly = CommandLine.arguments.contains("--probe")
let recordMode = CommandLine.arguments.contains("--record")
let labelMode = CommandLine.arguments.contains("--label")
let verbose = CommandLine.arguments.contains("-v")
let recordReps: Int = {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: "--reps"), i + 1 < a.count, let n = Int(a[i + 1]), n > 0 else { return 10 }
    return n
}()

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

func configNumber(_ v: Any) -> Double? {
    guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n.doubleValue
}
func configBool(_ v: Any) -> Bool? {
    guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
    return n.boolValue
}

func parseGesture(_ g: [String: Any], into p: inout GestureParams) {
    let numeric: [(String, WritableKeyPath<GestureParams, Double>, Double)] = [
        ("clickRadiusMM", \.clickRadiusMM, 0), ("swipeMM", \.swipeMM, 0), ("lockRatio", \.lockRatio, 1),
        ("clickMaxMs", \.clickMaxMs, 0), ("settleMs", \.settleMs, 0),
        ("settleAfterMoveMs", \.settleAfterMoveMs, 0), ("moveRecentMs", \.moveRecentMs, 0),
    ]
    for (k, v) in g.sorted(by: { $0.key < $1.key }) {
        if let entry = numeric.first(where: { $0.0 == k }) {
            if let x = configNumber(v), x >= entry.2 { p[keyPath: entry.1] = x }
            else { log("config: gesture.\(k) must be a number >= \(entry.2), keeping \(p[keyPath: entry.1])") }
            continue
        }
        switch k {
        case "classifier":
            if let s = v as? String, let kind = ClassifierKind(rawValue: s) { p.classifier = kind }
            else { log("config: gesture.classifier must be \"legacy\" or \"v2\", keeping \(p.classifier.rawValue)") }
        case "log":
            if let b = configBool(v) { p.log = b } else { log("config: gesture.log must be true or false, keeping \(p.log)") }
        case "earlyFire":
            if let b = configBool(v) { p.earlyFire = b } else { log("config: gesture.earlyFire must be true or false, keeping \(p.earlyFire)") }
        default:
            log("config: unknown key gesture.\(k), ignored")
        }
    }
}

func loadConfig(path: String) -> Config {
    var c = Config()
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: path, isDirectory: &isDir) else {
        if probeOnly || labelMode { return c }
        do {
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let json: [String: Any] = ["glideIntensity": c.glideIntensity, "ignoredApps": c.ignoredApps,
                                       "gesture": ["classifier": c.gesture.classifier.rawValue]]
            try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
                .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            log("config: wrote defaults to \(path)")
        } catch { log("config: can't write \(path): \(error.localizedDescription), using defaults") }
        return c
    }
    guard !isDir.boolValue else { log("config: \(path) is a directory, using defaults"); return c }
    guard let data = fm.contents(atPath: path),
          let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        log("config: \(path) is unreadable or not a JSON object, using defaults"); return c
    }
    if let v = obj["glideIntensity"] {
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { c.glideIntensity = n.doubleValue }
        else { log("config: glideIntensity must be a number, keeping \(c.glideIntensity)") }
    }
    if let v = obj["ignoredApps"] {
        if let a = v as? [String] { c.ignoredApps = a }
        else { log("config: ignoredApps must be an array of strings, keeping defaults") }
    }
    if let v = obj["gesture"] {
        if let g = v as? [String: Any] { parseGesture(g, into: &c.gesture) }
        else { log("config: gesture must be an object, keeping defaults") }
    }
    return c
}
let homeDir = FileManager.default.homeDirectoryForCurrentUser
let config = loadConfig(path: homeDir.appendingPathComponent(".config/mxd").path)
let gestureLogPath = homeDir.appendingPathComponent("Library/Logs/mxd-gestures.jsonl").path
let gestureLabelPath = homeDir.appendingPathComponent("Library/Logs/mxd-gesture-labels.jsonl").path
let recorder: Recorder? = recordMode ? Recorder(reps: recordReps) : nil

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: " ") }

let SYNTH_TAG: Int64 = 0x6D7864
let synthSource = CGEventSource(stateID: .hidSystemState)

func key(_ code: CGKeyCode, _ flags: CGEventFlags, arrow: Bool = false) {
    var f = flags
    if arrow { f.formUnion([.maskSecondaryFn, .maskNumericPad]) }
    for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: synthSource, virtualKey: code, keyDown: down) else { continue }
        e.flags = f
        e.setIntegerValueField(.eventSourceUserData, value: SYNTH_TAG)
        e.post(tap: .cghidEventTap)
    }
}

func otherMouseButton(_ n: Int) {
    let pos = CGEvent(source: nil)?.location ?? .zero
    for type in [CGEventType.otherMouseDown, .otherMouseUp] {
        guard let e = CGEvent(mouseEventSource: synthSource, mouseType: type, mouseCursorPosition: pos,
                              mouseButton: CGMouseButton(rawValue: UInt32(n)) ?? .center) else { continue }
        e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(n))
        e.setIntegerValueField(.eventSourceUserData, value: SYNTH_TAG)
        e.post(tap: .cghidEventTap)
    }
}

func perform(_ a: Action) {
    if verbose { log("action: \(a)\(recordMode ? " (dry run)" : "")") }
    if recordMode { return }
    switch a {
    case .missionControl:
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
    case .appExpose:          key(kVK_Down, .maskControl, arrow: true)
    case .prevSpace:          key(kVK_Left, .maskControl, arrow: true)
    case .nextSpace:          key(kVK_Right, .maskControl, arrow: true)
    case .back:               key(kVK_LeftBracket, .maskCommand)
    case .forward:            key(kVK_RightBracket, .maskCommand)
    case .mouseButton(let n): otherMouseButton(n)
    case .shortcut(let k, let f): key(k, f)
    case .none: break
    }
}

final class Axis {
    var target = 0.0, current = 0.0
    var lastDelta = 0.0
    var filtered = 0.0

    func add(_ delta: Double, _ gain: Double) {
        if delta * lastDelta > 0 { target += delta * gain }
        else { target = delta * gain; current = 0 }
        lastDelta = delta
    }

    func next(_ transition: Double, _ filter: Double) -> Double {
        let frame = (target - current) * transition
        current += frame
        let output = filtered
        filtered += filter * (frame - filtered)
        return output
    }

    func settled(_ transition: Double, _ deadZone: Double) -> Bool {
        abs(filtered) <= deadZone && abs(target - current) * transition <= deadZone
    }
    func reset() { target = 0; current = 0; lastDelta = 0; filtered = 0 }
}

final class Smoother {
    let y = Axis(), x = Axis()
    let transition = config.scrollTransition, filter = config.scrollFilter, deadZone = config.scrollEffectiveDeadZone
    var event: CGEvent?
    var targetPID: pid_t = 0
    var flags: CGEventFlags = []
    var timer: Timer?

    func feed(_ dy: Double, _ dx: Double, event e: CGEvent, pid: pid_t) {
        flags = e.flags
        let gain = config.scrollSpeed * (flags.contains(.maskAlternate) ? config.scrollDash : 1)
        y.add(dy, gain); x.add(dx, gain)
        e.setDoubleValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.eventSourceUserData, value: SYNTH_TAG)
        event = e; targetPID = pid
        if timer == nil {
            let t = Timer(timeInterval: 1.0 / refreshRate(), repeats: true) { [unowned self] _ in self.tick() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    func refreshRate() -> Double {
        let mouse = NSEvent.mouseLocation
        let fps = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }?.maximumFramesPerSecond ?? 60
        return Double(max(fps, 30))
    }

    func tick() {
        var oy = y.next(transition, filter), ox = x.next(transition, filter)
        if flags.contains(.maskShift) && oy != 0 && ox == 0 { (oy, ox) = (0, oy) }
        if max(abs(oy), abs(ox)) > deadZone, let e = event {
            e.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: oy)
            e.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: ox)
            e.postToPid(targetPID)
        }
        if y.settled(transition, deadZone) && x.settled(transition, deadZone) {
            timer?.invalidate(); timer = nil
            y.reset(); x.reset()
            event = nil
        }
    }
}
let smoother = Smoother()
var tapPort: CFMachPort?
var scrollEventsSeen = 0
var lastTimeoutAt: Double?
let watchdogQueue = DispatchQueue(label: "mxd.watchdog", qos: .userInteractive)

func wheelDelta(_ e: CGEvent, _ point: CGEventField, _ fixed: CGEventField, _ line: CGEventField) -> Double {
    let p = e.getDoubleValueField(point); if p != 0 { return p }
    let f = e.getDoubleValueField(fixed); if f != 0 { return f }
    return Double(e.getIntegerValueField(line))
}

func norm(_ s: String) -> String { s.lowercased().replacingOccurrences(of: " ", with: "") }
func isIgnored(_ app: NSRunningApplication?) -> Bool {
    guard let app else { return false }
    let names = [app.localizedName, app.bundleIdentifier, app.bundleURL?.deletingPathExtension().lastPathComponent]
        .compactMap { $0 }.map(norm)
    return config.ignoredApps.contains { names.contains(norm($0)) }
}
var frontmostIgnored = false
var lastTargetPID: pid_t = 0, lastTargetIgnored = false
func targetIgnored(_ pid: pid_t) -> Bool {
    guard pid != 0 else { return false }
    if pid != lastTargetPID { lastTargetPID = pid; lastTargetIgnored = isIgnored(NSRunningApplication(processIdentifier: pid)) }
    return lastTargetIgnored
}

let scrollTapCB: CGEventTapCallBack = { _, type, event, _ in
    if type == .scrollWheel { scrollEventsSeen += 1 }
    if type == .tapDisabledByTimeout {
        let now = ProcessInfo.processInfo.systemUptime
        log("tap timed out")
        if let last = lastTimeoutAt, now - last < 30 {
            watchdogQueue.async { stopTap(reason: "repeated tap timeouts", restart: true) }
            return Unmanaged.passUnretained(event)
        }
        lastTimeoutAt = now
        if let p = tapPort { CGEvent.tapEnable(tap: p, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    if type == .tapDisabledByUserInput {
        if let p = tapPort { CGEvent.tapEnable(tap: p, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    guard type == .scrollWheel,
          event.getIntegerValueField(.eventSourceUserData) != SYNTH_TAG,
          event.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
          event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
          event.getIntegerValueField(.scrollWheelEventScrollCount) == 0 else {
        return Unmanaged.passUnretained(event)
    }
    let rawY = wheelDelta(event, .scrollWheelEventPointDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventDeltaAxis1)
    let rawX = wheelDelta(event, .scrollWheelEventPointDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventDeltaAxis2)
    guard rawY != 0 || rawX != 0 else { return Unmanaged.passUnretained(event) }

    let pid = pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))
    if targetIgnored(pid) { return Unmanaged.passUnretained(event) }

    if config.reverseMouseScroll {
        for f in [CGEventField.scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2,
                  .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2] {
            event.setDoubleValueField(f, value: -event.getDoubleValueField(f))
        }
        for f in [CGEventField.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2] {
            event.setIntegerValueField(f, value: -event.getIntegerValueField(f))
        }
    }
    guard !event.flags.contains(.maskCommand), pid != 0, let copy = event.copy() else {
        return Unmanaged.passUnretained(event)
    }
    let sign = config.reverseMouseScroll ? -1.0 : 1.0
    func notch(_ v: Double) -> Double {
        v == 0 ? 0 : sign * (v < 0 ? -1 : 1) * max(abs(v), config.scrollStep)
    }
    smoother.feed(notch(rawY), notch(rawX), event: copy, pid: pid)
    return nil
}

func startSmoothScroll() {
    let mask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
    guard let port = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .tailAppendEventTap, options: .defaultTap,
                                       eventsOfInterest: mask, callback: scrollTapCB, userInfo: nil) else {
        log("smooth scroll: tapCreate failed — grant Accessibility, then restart mxd")
        return
    }
    tapPort = port
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0), .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
    log("smooth scroll: on")
}

let REPORT_SHORT: UInt8 = 0x10
let REPORT_LONG: UInt8 = 0x11
let SW_ID: UInt8 = 0x0A

let F_FEATURESET: UInt16 = 0x0001, F_NAME: UInt16 = 0x0005
let F_REPROG: UInt16 = 0x1B04
let F_SMARTSHIFT: UInt16 = 0x2110, F_SMARTSHIFT_ENH: UInt16 = 0x2111
let F_THUMBWHEEL: UInt16 = 0x2150, F_DPI: UInt16 = 0x2201
let F_WIRELESS_STATUS: UInt16 = 0x1D4B

final class Device {
    let hid: IOHIDDevice
    var devIdx: UInt8 = 0xFF
    var feat: [UInt16: UInt8] = [:]
    var inbox: [[UInt8]] = []
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    var pressed: Set<UInt16> = []
    var episode: Episode?
    var gestureFired = false
    var dpi = config.dpi ?? 1000
    var busy = false
    var diverted: [UInt16] = []
    var divertsApplied = false
    init(_ h: IOHIDDevice) { hid = h }
}
var devices: [ObjectIdentifier: Device] = [:]

@discardableResult
func send(_ d: Device, _ bytes: [UInt8]) -> Bool {
    var r = bytes
    let len = r[0] == REPORT_SHORT ? 7 : 20
    while r.count < len { r.append(0) }
    let rc = r.withUnsafeBufferPointer {
        IOHIDDeviceSetReport(d.hid, kIOHIDReportTypeOutput, CFIndex(r[0]), $0.baseAddress!, len)
    }
    if verbose { log("-> \(hex(r))") }
    return rc == kIOReturnSuccess
}

func request(_ d: Device, feat fi: UInt8, fn: UInt8, _ params: [UInt8] = [],
             devIdx: UInt8? = nil, timeout: Double = 1.0) -> [UInt8]? {
    let di = devIdx ?? d.devIdx
    let fnSw = (fn << 4) | SW_ID
    d.inbox.removeAll()
    guard send(d, [REPORT_LONG, di, fi, fnSw] + params) else { return nil }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let i = d.inbox.firstIndex(where: { r in
            r[1] == di && (
                (r[2] == fi && r[3] == fnSw) ||
                ((r[2] == 0xFF || r[2] == 0x8F) && r[3] == fi && r[4] == fnSw))
        }) {
            let r = d.inbox.remove(at: i)
            if r[2] == 0xFF || r[2] == 0x8F {
                if verbose { log(String(format: "   error 0x%02x (feat idx %d fn %d dev %d)", r[5], fi, fn, di)) }
                return nil
            }
            return Array(r[4...])
        }
        CFRunLoopRunInMode(.defaultMode, 0.01, true)
    }
    if verbose { log("   timeout (feat idx \(fi) fn \(fn) dev \(di))") }
    return nil
}

func featureIndex(_ d: Device, _ id: UInt16, devIdx: UInt8? = nil) -> UInt8? {
    guard let r = request(d, feat: 0x00, fn: 0, [UInt8(id >> 8), UInt8(id & 0xFF)], devIdx: devIdx, timeout: 0.4),
          r[0] != 0 else { return nil }
    return r[0]
}

func findMouse(_ d: Device) -> Bool {
    for idx in [UInt8(0xFF)] + Array(1...6) {
        guard let r = request(d, feat: 0x00, fn: 1, [0, 0, 0x5A], devIdx: idx, timeout: 0.4),
              r[0] >= 2, r[2] == 0x5A else { continue }
        if featureIndex(d, F_SMARTSHIFT, devIdx: idx) != nil || featureIndex(d, F_SMARTSHIFT_ENH, devIdx: idx) != nil {
            d.devIdx = idx
            log(String(format: "HID++ %d.%d device at index 0x%02X", r[0], r[1], idx))
            return true
        }
    }
    return false
}

func deviceName(_ d: Device) -> String {
    guard let fi = d.feat[F_NAME], let n = request(d, feat: fi, fn: 0)?.first else { return "?" }
    var s: [UInt8] = []
    while s.count < Int(n) {
        guard let r = request(d, feat: fi, fn: 1, [UInt8(s.count)]) else { break }
        s += r.prefix(Int(n) - s.count)
    }
    return String(decoding: s, as: UTF8.self)
}

func probe(_ d: Device) {
    if let fs = d.feat[F_FEATURESET], let cnt = request(d, feat: fs, fn: 0)?.first {
        log("features (index: id version flags):")
        for i in 1...cnt {
            guard let r = request(d, feat: fs, fn: 1, [i]) else { continue }
            let id = UInt16(r[0]) << 8 | UInt16(r[1])
            let flags = (r[2] & 0x80 != 0 ? " obsolete" : "") + (r[2] & 0x40 != 0 ? " hidden" : "") + (r[2] & 0x20 != 0 ? " eng" : "")
            log(String(format: "  [%02d] 0x%04X v%d%@", i, id, r[3], flags))
        }
    }
    if let fi = d.feat[F_DPI], let r = request(d, feat: fi, fn: 2, [0]) {
        log("current DPI: \(Int(r[1]) << 8 | Int(r[2]))  default: \(Int(r[3]) << 8 | Int(r[4]))")
    }
    if let fi = d.feat[F_REPROG], let cnt = request(d, feat: fi, fn: 0)?.first {
        log("controls (CID: flags):")
        for i in 0..<cnt {
            guard let r = request(d, feat: fi, fn: 1, [i]) else { continue }
            let cid = UInt16(r[0]) << 8 | UInt16(r[1])
            let divertable = r[4] & 0x20 != 0, rawXY = r[8] & 0x01 != 0
            log(String(format: "  CID 0x%04X%@%@", cid, divertable ? " divertable" : "", rawXY ? " rawXY" : ""))
        }
    }
}

func setDivert(_ d: Device, _ cid: UInt16, on: Bool, rawXY: Bool = false) {
    guard let fi = d.feat[F_REPROG] else { return }
    var flags: UInt8 = 0x02 | (on ? 0x01 : 0)
    if rawXY { flags |= 0x20 | (on ? 0x10 : 0) }
    let ok = request(d, feat: fi, fn: 3, [UInt8(cid >> 8), UInt8(cid & 0xFF), flags, 0, 0]) != nil
    log(String(format: "  %@ CID 0x%04X: %@", on ? "divert" : "undivert", cid, ok ? "ok" : "FAILED"))
    if ok && on { d.diverted.append(cid) }
}

func configure(_ d: Device) {
    guard !d.busy else { return }
    d.busy = true; defer { d.busy = false }

    guard findMouse(d) else { log("no HID++ 2.0 mouse answered on this interface"); return }
    d.feat = [:]
    for f in [F_FEATURESET, F_NAME, F_REPROG, F_SMARTSHIFT, F_SMARTSHIFT_ENH, F_THUMBWHEEL, F_DPI, F_WIRELESS_STATUS] {
        if let i = featureIndex(d, f) { d.feat[f] = i }
    }
    log("device: \(deviceName(d))")
    if probeOnly { probe(d); exit(0) }

    if d.devIdx != 0xFF { send(d, [REPORT_SHORT, 0xFF, 0x80, 0x00, 0x00, 0x01, 0x00]) }

    if let dpi = config.dpi, let fi = d.feat[F_DPI] {
        let ok = request(d, feat: fi, fn: 3, [0, UInt8(dpi >> 8), UInt8(dpi & 0xFF)]) != nil
        log("  DPI \(dpi): \(ok ? "ok" : "FAILED")")
    }
    if let fi = d.feat[F_DPI], let r = request(d, feat: fi, fn: 2, [0]), r.count >= 3 {
        let cur = Int(r[1]) << 8 | Int(r[2])
        if cur > 0 { d.dpi = cur }
    }
    if let t = config.smartShiftThreshold {
        var ok = false
        if let fi = d.feat[F_SMARTSHIFT_ENH] { ok = request(d, feat: fi, fn: 2, [0, t, 0]) != nil }
        else if let fi = d.feat[F_SMARTSHIFT] { ok = request(d, feat: fi, fn: 1, [0, t, 0]) != nil }
        log("  SmartShift threshold \(t): \(ok ? "ok" : "FAILED")")
    }
    d.diverted = []; d.pressed = []; d.episode = nil; d.divertsApplied = false
    syncDiverts(d)
    recorder?.start(dpi: d.dpi)
}

func divertAll(_ d: Device) {
    for (cid, action) in config.buttons {
        if case .none = action { continue }
        setDivert(d, cid, on: true, rawXY: cid == CID_GESTURE && config.gestureSwipes)
    }
}

func undivertAll(_ d: Device) {
    for c in d.diverted { setDivert(d, c, on: false, rawXY: c == CID_GESTURE && config.gestureSwipes) }
    d.diverted = []; d.pressed = []; d.episode = nil
}

func syncDiverts(_ d: Device) {
    while d.divertsApplied != !frontmostIgnored {
        let want = !frontmostIgnored
        if want { divertAll(d) } else { undivertAll(d) }
        d.divertsApplied = want
    }
}

enum Gesture: String, CaseIterable { case tap, left, right, up, down, nothing = "none" }

struct Sample { let t: Double; let dx: Int; let dy: Int }

struct Episode {
    let id = UUID().uuidString.lowercased()
    let wall = Date()
    let pressedAt: Double
    let sinceMove: Double
    let dpi: Int
    var samples: [Sample] = []
    var duration: Double?
}

let timebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()
func machSeconds(_ t: UInt64) -> Double { Double(t) * Double(timebase.numer) / Double(timebase.denom) / 1e9 }
func nowSeconds() -> Double { machSeconds(mach_absolute_time()) }

func secondsSinceCursorMove(at t: Double) -> Double {
    let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    let ago = types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 3600
    return min(max(0, ago - (nowSeconds() - t)), 3600)
}

func legacyDecide(_ e: Episode, _ n: Int, released: Bool) -> Gesture? {
    let t = config.gestureThreshold
    var gx = 0, gy = 0
    for s in e.samples.prefix(n) { gx += s.dx; gy += s.dy }
    if !released { return gy >= t && gy > abs(gx) ? .down : nil }
    if abs(gx) < t && abs(gy) < t { return .tap }
    if abs(gx) > abs(gy) { return gx > 0 ? .right : .left }
    return gy < 0 ? .up : .down
}

func v2Settle(_ e: Episode) -> Double {
    let p = config.gesture
    return (e.sinceMove * 1000 < p.moveRecentMs ? p.settleAfterMoveMs : p.settleMs) / 1000
}

func v2Decide(_ e: Episode, _ n: Int, released: Bool) -> Gesture? {
    let p = config.gesture
    let countsPerMM = Double(e.dpi) / 25.4
    let settle = v2Settle(e)
    var gx = 0, gy = 0
    for s in e.samples.prefix(n) where s.t >= settle { gx += s.dx; gy += s.dy }
    let ax = Double(abs(gx)), ay = Double(abs(gy))
    let major = max(ax, ay), minor = min(ax, ay)
    let dir: Gesture = ax >= ay ? (gx > 0 ? .right : .left) : (gy > 0 ? .down : .up)
    let swipe = major >= p.swipeMM * countsPerMM && major >= p.lockRatio * minor
    if !released { return p.earlyFire && swipe ? dir : nil }
    if swipe { return dir }
    let r = (ax * ax + ay * ay).squareRoot()
    if r < p.clickRadiusMM * countsPerMM && (e.duration ?? 0) * 1000 <= p.clickMaxMs { return .tap }
    return Gesture.nothing
}

func decide(_ e: Episode, _ n: Int, released: Bool, _ kind: ClassifierKind) -> Gesture? {
    switch kind {
    case .legacy: return legacyDecide(e, n, released: released)
    case .v2: return v2Decide(e, n, released: released)
    }
}

func simulate(_ e: Episode, _ kind: ClassifierKind) -> (gesture: Gesture, earlyAt: Double?) {
    for n in stride(from: 1, through: e.samples.count, by: 1) {
        if let g = decide(e, n, released: false, kind) { return (g, e.samples[n - 1].t) }
    }
    return (decide(e, e.samples.count, released: true, kind) ?? .nothing, nil)
}

func action(for g: Gesture) -> Action {
    switch g {
    case .tap: return config.buttons[CID_GESTURE] ?? .missionControl
    case .left: return .nextSpace
    case .right: return .prevSpace
    case .up: return .missionControl
    case .down: return .appExpose
    case .nothing: return .none
    }
}

func fire(_ d: Device, _ g: Gesture, early: Bool) {
    d.gestureFired = true
    if verbose, let e = d.episode {
        let sx = e.samples.reduce(0) { $0 + $1.dx }, sy = e.samples.reduce(0) { $0 + $1.dy }
        log("gesture \(g.rawValue)\(early ? " (early)" : "") dx=\(sx) dy=\(sy) samples=\(e.samples.count) sinceMove=\(String(format: "%.3f", e.sinceMove))")
    }
    perform(action(for: g))
}

func buttonDown(_ d: Device, _ cid: UInt16, at t: Double) {
    if cid == CID_GESTURE && config.gestureSwipes {
        d.episode = Episode(pressedAt: t, sinceMove: secondsSinceCursorMove(at: t), dpi: d.dpi)
        d.gestureFired = false
        return
    }
    if let a = config.buttons[cid] { perform(a) }
}

func buttonUp(_ d: Device, _ cid: UInt16, at t: Double) {
    guard cid == CID_GESTURE, config.gestureSwipes, var e = d.episode else { return }
    e.duration = max(0, t - e.pressedAt)
    d.episode = e
    if !d.gestureFired { fire(d, decide(e, e.samples.count, released: true, config.gesture.classifier) ?? .nothing, early: false) }
    d.episode = nil
    episodeFinished(e)
}

func gestureMoved(_ d: Device, dx: Int, dy: Int, at t: Double) {
    guard var e = d.episode else { return }
    e.samples.append(Sample(t: max(0, t - e.pressedAt), dx: dx, dy: dy))
    d.episode = e
    if !d.gestureFired, let g = decide(e, e.samples.count, released: false, config.gesture.classifier) { fire(d, g, early: true) }
}

func round1(_ x: Double) -> Double { (x * 10).rounded() / 10 }
func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }

func appendJSONL(_ path: String, _ obj: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
    data.append(0x0A)
    let fd = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard fd >= 0 else { log("can't open \(path): \(String(cString: strerror(errno)))"); return }
    defer { close(fd) }
    let n = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    if n != data.count { log("short write to \(path)") }
}

func episodeRecord(_ e: Episode, mode: String, label: Gesture?, step: String?) -> [String: Any] {
    let lg = simulate(e, .legacy), vg = simulate(e, .v2)
    let p = config.gesture
    var o: [String: Any] = [
        "v": 1, "id": e.id, "time": ISO8601DateFormatter().string(from: e.wall), "mode": mode,
        "dpi": e.dpi, "sinceMove": round3(e.sinceMove), "duration": round3(e.duration ?? 0),
        "classifier": p.classifier.rawValue, "legacy": lg.gesture.rawValue, "v2": vg.gesture.rawValue,
        "v2SettleMs": round1(v2Settle(e) * 1000),
        "params": [
            "legacyThreshold": config.gestureThreshold, "clickRadiusMM": p.clickRadiusMM, "swipeMM": p.swipeMM,
            "lockRatio": p.lockRatio, "clickMaxMs": p.clickMaxMs, "settleMs": p.settleMs,
            "settleAfterMoveMs": p.settleAfterMoveMs, "moveRecentMs": p.moveRecentMs, "earlyFire": p.earlyFire,
        ] as [String: Any],
        "samples": e.samples.map { [round1($0.t * 1000), $0.dx, $0.dy] as [Any] },
    ]
    if let t = lg.earlyAt { o["legacyEarlyMs"] = round1(t * 1000) }
    if let t = vg.earlyAt { o["v2EarlyMs"] = round1(t * 1000) }
    if let label { o["label"] = label.rawValue }
    if let step { o["step"] = step }
    return o
}

func episodeFinished(_ e: Episode) {
    if let recorder { recorder.episode(e); return }
    if config.gesture.log { appendJSONL(gestureLogPath, episodeRecord(e, mode: "live", label: nil, step: nil)) }
}

func describe(_ g: Gesture) -> String {
    switch g {
    case .tap: return "TAP the gesture button, hand still"
    case .left: return "HOLD the gesture button, slide LEFT, release"
    case .right: return "HOLD the gesture button, slide RIGHT, release"
    case .up: return "HOLD the gesture button, slide UP (away from you), release"
    case .down: return "HOLD the gesture button, slide DOWN (toward you), release"
    case .nothing: return "do nothing"
    }
}

struct RecordStep { let id: String; let label: Gesture; let text: String }

struct Scored { let step: String; let label: Gesture; let legacy: Gesture; let v2: Gesture; let gx: Int; let gy: Int; let dpi: Int }

final class Recorder {
    let plan: [RecordStep]
    var index = 0
    var pending: (episode: Episode, index: Int)?
    var committed: [Scored] = []
    var started = false

    init(reps n: Int) {
        var p: [RecordStep] = []
        func block(_ id: String, _ g: Gesture, _ text: String, _ k: Int) {
            for _ in 0..<k { p.append(RecordStep(id: id, label: g, text: text)) }
        }
        for g in [Gesture.tap, .left, .right, .up, .down] { block(g.rawValue, g, describe(g), n) }
        block("move-tap", .tap, "MOVE the cursor somewhere, stop, and TAP the gesture button right away", n)
        block("move-swipe", .left, "MOVE the cursor somewhere, stop, then right away HOLD and slide LEFT", (n + 1) / 2)
        block("move-swipe", .right, "MOVE the cursor somewhere, stop, then right away HOLD and slide RIGHT", (n + 1) / 2)
        var mixed: [RecordStep] = []
        for g in [Gesture.tap, .left, .right, .up, .down] {
            for _ in 0..<max(1, (2 * n) / 5) { mixed.append(RecordStep(id: "mixed", label: g, text: "MIXED: " + describe(g))) }
        }
        p += mixed.shuffled()
        block("cal50", .right, "CALIBRATION: HOLD, slide RIGHT exactly 50 mm along a ruler, release", 3)
        plan = p
    }

    func start(dpi: Int) {
        guard !started else { return }
        started = true
        print("""

        mxd gesture recorder: dry run, no actions fire. \(plan.count) gestures, DPI \(dpi).
        Saving to \(gestureLogPath)
        Commands (type, then Enter): u = undo last, s = skip this block, q = save and quit.
        Fumbled one? Type u and redo it. Gesture naturally, the way you would while working.
        """)
        prompt()
    }

    func prompt() {
        guard index < plan.count else { finish(); return }
        let s = plan[index]
        if index == 0 || plan[index - 1].id != s.id { print("\n== \(s.id) ==") }
        print("[\(index + 1)/\(plan.count)] \(s.text)")
    }

    func episode(_ e: Episode) {
        guard started, index < plan.count else { return }
        commitPending()
        let s = plan[index]
        pending = (e, index)
        let lg = simulate(e, .legacy).gesture, vg = simulate(e, .v2).gesture
        let gx = e.samples.reduce(0) { $0 + $1.dx }, gy = e.samples.reduce(0) { $0 + $1.dy }
        let cpm = Double(e.dpi) / 25.4
        func mark(_ g: Gesture) -> String { "\(g.rawValue) \(g == s.label ? "ok" : "WRONG")" }
        var line = String(format: "   legacy: %@   v2: %@   moved (%+.1f, %+.1f) mm  %.0f ms  cursor idle %.2f s before",
                          mark(lg), mark(vg), Double(gx) / cpm, Double(gy) / cpm, (e.duration ?? 0) * 1000, e.sinceMove)
        if s.id == "cal50" { line += String(format: "\n   calibration: %d counts over 50 mm = %.1f counts/mm (expected %.1f at %d DPI)", gx, Double(gx) / 50, cpm, e.dpi) }
        print(line)
        index += 1
        prompt()
    }

    func command(_ raw: String) {
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "": return
        case "u":
            guard let p = pending else { print("   nothing to undo"); return }
            pending = nil; index = p.index
            print("   undone")
            prompt()
        case "s":
            guard index < plan.count else { return }
            let id = plan[index].id
            while index < plan.count && plan[index].id == id { index += 1 }
            prompt()
        case "q":
            finish()
        default:
            print("   u = undo last, s = skip this block, q = save and quit")
        }
    }

    func commitPending() {
        guard let p = pending else { return }
        pending = nil
        let s = plan[p.index], e = p.episode
        appendJSONL(gestureLogPath, episodeRecord(e, mode: "record", label: s.label, step: s.id))
        committed.append(Scored(step: s.id, label: s.label, legacy: simulate(e, .legacy).gesture, v2: simulate(e, .v2).gesture,
                                gx: e.samples.reduce(0) { $0 + $1.dx }, gy: e.samples.reduce(0) { $0 + $1.dy }, dpi: e.dpi))
    }

    func finish() {
        commitPending()
        print("\nsaved \(committed.count) gestures to \(gestureLogPath)")
        var order: [String] = []
        for r in committed where !order.contains(r.step) { order.append(r.step) }
        if !order.isEmpty {
            print("step         n   legacy    v2")
            for st in order + ["total"] {
                let rs = st == "total" ? committed : committed.filter { $0.step == st }
                let l = rs.filter { $0.legacy == $0.label }.count, v = rs.filter { $0.v2 == $0.label }.count
                print(st.padding(toLength: 10, withPad: " ", startingAt: 0) + String(format: " %3d  %3d/%-3d  %3d/%-3d", rs.count, l, rs.count, v, rs.count))
            }
        }
        let cal = committed.filter { $0.step == "cal50" }
        if let first = cal.first {
            let mean = Double(cal.reduce(0) { $0 + $1.gx }) / Double(cal.count) / 50
            print(String(format: "calibration: %.1f counts/mm measured, %.1f expected at %d DPI", mean, Double(first.dpi) / 25.4, first.dpi))
        }
        devices.values.forEach(undivertAll)
        exit(0)
    }
}

func agentRunning() -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["print", "gui/\(getuid())/dev.yigid.mxd"]
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return false }
    let out = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return p.terminationStatus == 0 && String(decoding: out, as: UTF8.self).contains("state = running")
}

func runLabeler() -> Never {
    func readJSONL(_ path: String) -> [[String: Any]] {
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return s.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }
    let live = readJSONL(gestureLogPath).filter { $0["mode"] as? String == "live" }
    guard !live.isEmpty else {
        print("no live gestures in \(gestureLogPath). Set \"gesture\": {\"log\": true} in ~/.config/mxd and restart mxd.")
        exit(1)
    }
    var labels: [String: String] = [:]
    for l in readJSONL(gestureLabelPath) { if let id = l["id"] as? String, let g = l["label"] as? String { labels[id] = g } }
    let recent = Array(live.suffix(15))
    let iso = ISO8601DateFormatter(), clock = DateFormatter()
    clock.dateFormat = "HH:mm:ss"
    func list() {
        print(" #  time      fired   legacy  v2      moved mm        ms   label")
        for (i, o) in recent.enumerated() {
            let dpi = (o["dpi"] as? Double) ?? 1000
            let samples = (o["samples"] as? [[Double]]) ?? []
            let gx = samples.reduce(0) { $0 + ($1.count > 1 ? $1[1] : 0) }, gy = samples.reduce(0) { $0 + ($1.count > 2 ? $1[2] : 0) }
            let cpm = dpi / 25.4
            let time = (o["time"] as? String).flatMap { iso.date(from: $0) }.map { clock.string(from: $0) } ?? "?"
            let active = (o["classifier"] as? String) ?? "legacy"
            func col(_ s: String) -> String { s.padding(toLength: 7, withPad: " ", startingAt: 0) }
            let id = o["id"] as? String ?? ""
            print(String(format: "%2d  ", recent.count - i) + time + "  " + col(o[active] as? String ?? "?") + " " +
                  col(o["legacy"] as? String ?? "?") + " " + col(o["v2"] as? String ?? "?") + " " +
                  String(format: "(%+6.1f,%+6.1f) %5.0f   ", gx / cpm, gy / cpm, ((o["duration"] as? Double) ?? 0) * 1000) +
                  (labels[id] ?? "-"))
        }
    }
    list()
    let valid = Gesture.allCases.map(\.rawValue)
    print("\nlabel what you EXPECTED: <#> <\(valid.joined(separator: "|"))>   (1 = most recent; l = list, q = quit)")
    while true {
        print("label> ", terminator: ""); fflush(stdout)
        guard let line = readLine() else { break }
        let parts = line.split(separator: " ").map(String.init)
        if parts == ["q"] { break }
        if parts == ["l"] { list(); continue }
        guard parts.count == 2, let n = Int(parts[0]), n >= 1, n <= recent.count, valid.contains(parts[1]),
              let id = recent[recent.count - n]["id"] as? String else {
            print("   usage: <#> <\(valid.joined(separator: "|"))>"); continue
        }
        appendJSONL(gestureLabelPath, ["id": id, "label": parts[1], "time": iso.string(from: Date())])
        labels[id] = parts[1]
        print("   #\(n) labeled \(parts[1])")
    }
    exit(0)
}

func handleReport(_ d: Device, _ r: [UInt8], at t: Double) {
    if r[0] == REPORT_SHORT && r[2] == 0x41 && r[1] != 0xFF {
        if r[1] == d.devIdx && (r[4] & 0x40) == 0 {
            log("device \(r[1]) (re)connected → re-applying")
            DispatchQueue.main.async { configure(d) }
        }
        return
    }
    if r[2] == 0xFF || r[2] == 0x8F || (r[3] & 0x0F) == SW_ID { d.inbox.append(r); return }

    if r[1] == d.devIdx, let fi = d.feat[F_WIRELESS_STATUS], r[2] == fi, r[3] >> 4 == 0, r[4] == 1, r[5] == 1 {
        log("device woke → re-applying")
        DispatchQueue.main.async { configure(d) }
        return
    }

    guard r.count >= 12, r[1] == d.devIdx, let fi = d.feat[F_REPROG], r[2] == fi else { return }
    switch r[3] >> 4 {
    case 0:
        var now: Set<UInt16> = []
        for i in stride(from: 4, to: 12, by: 2) {
            let c = UInt16(r[i]) << 8 | UInt16(r[i + 1])
            if c != 0 { now.insert(c) }
        }
        let down = now.subtracting(d.pressed), up = d.pressed.subtracting(now)
        d.pressed = now
        down.forEach { buttonDown(d, $0, at: t) }
        up.forEach { buttonUp(d, $0, at: t) }
    case 1:
        gestureMoved(d, dx: Int(Int16(bitPattern: UInt16(r[4]) << 8 | UInt16(r[5]))),
                     dy: Int(Int16(bitPattern: UInt16(r[6]) << 8 | UInt16(r[7]))), at: t)
    default: break
    }
}

let inputCB: IOHIDReportWithTimeStampCallback = { ctx, _, _, _, _, report, len, stamp in
    guard let ctx else { return }
    let d = Unmanaged<Device>.fromOpaque(ctx).takeUnretainedValue()
    let r = Array(UnsafeBufferPointer(start: report, count: len))
    guard r.count >= 7, r[0] == REPORT_SHORT || r[0] == REPORT_LONG else { return }
    if verbose { log("<- \(hex(r))") }
    let now = nowSeconds(), at = machSeconds(stamp)
    handleReport(d, r, at: stamp > 0 && at <= now && now - at < 5 ? at : now)
}

if labelMode { runLabeler() }
if recordMode && agentRunning() {
    log("record: the mxd agent is running and would act on the same presses. Use `make record`, or stop it first:")
    log("  launchctl bootout gui/\(getuid())/dev.yigid.mxd")
    exit(1)
}
if let recorder {
    FileHandle.standardInput.readabilityHandler = { h in
        let data = h.availableData
        if data.isEmpty { h.readabilityHandler = nil; return }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        DispatchQueue.main.async { lines.forEach(recorder.command) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
        if !recorder.started { log("record: no HID++ mouse configured yet; is the mouse awake, and is another mxd running?") }
    }
}

if !probeOnly && !recordMode {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    if !AXIsProcessTrustedWithOptions(opts) {
        log("warning: no Accessibility permission — key events and smooth scrolling won't work until granted + restart")
    }
    if config.smoothScroll { startSmoothScroll() }
}

let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
let matches: [[String: Any]] = [
    [kIOHIDVendorIDKey: 0x046D, kIOHIDDeviceUsagePageKey: 0xFF00, kIOHIDDeviceUsageKey: 0x0002],
    [kIOHIDVendorIDKey: 0x046D, kIOHIDDeviceUsagePageKey: 0xFF43, kIOHIDDeviceUsageKey: 0x0202],
]
IOHIDManagerSetDeviceMatchingMultiple(mgr, matches as CFArray)

IOHIDManagerRegisterDeviceMatchingCallback(mgr, { _, _, _, dev in
    let d = Device(dev)
    devices[ObjectIdentifier(dev)] = d
    let pid = IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int ?? 0
    let name = IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String ?? "?"
    log(String(format: "matched HID interface: %@ (pid 0x%04X)", name, pid))
    IOHIDDeviceRegisterInputReportWithTimeStampCallback(dev, d.buf, 64, inputCB, Unmanaged.passUnretained(d).toOpaque())
    DispatchQueue.main.async { configure(d) }
}, nil)

IOHIDManagerRegisterDeviceRemovalCallback(mgr, { _, _, _, dev in
    devices.removeValue(forKey: ObjectIdentifier(dev))
    log("HID interface removed")
}, nil)

IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
let rc = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
if rc != kIOReturnSuccess {
    log(String(format: "IOHIDManagerOpen failed: 0x%08x — grant Input Monitoring to this binary/terminal", rc))
}

struct StallDetector {
    var lastSeen = 0, hidAtLastSeen = 0, behindSince: Double? = nil
    mutating func update(seen: Int, hid: Int, now: Double, limit: Double) -> Bool {
        if seen != lastSeen {
            lastSeen = seen; hidAtLastSeen = hid; behindSince = nil
            return false
        }
        if hid > hidAtLastSeen {
            if behindSince == nil { behindSince = now }
            return now - behindSince! >= limit
        }
        behindSince = nil
        return false
    }
}

func hidScrollCount() -> Int { Int(CGEventSource.counterForEventType(.hidSystemState, eventType: .scrollWheel)) }

var tapStopped = false
var tapDisabledSince: Double?
var postAccessAtStart = false, listenAccessAtStart = false
var stall = StallDetector()

func stopTap(reason: String, restart: Bool) {
    if tapStopped { return }
    tapStopped = true
    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { _exit(restart ? 1 : 0) }
    log("tap removed: \(reason), exiting")
    if let port = tapPort {
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
    }
    DispatchQueue.main.async { devices.values.forEach(undivertAll); exit(restart ? 1 : 0) }
}

func checkTap() {
    guard let port = tapPort, !tapStopped else { return }
    if !AXIsProcessTrusted() { return stopTap(reason: "AXIsProcessTrusted false", restart: false) }
    if postAccessAtStart && !CGPreflightPostEventAccess() { return stopTap(reason: "CGPreflightPostEventAccess false", restart: false) }
    if listenAccessAtStart && !CGPreflightListenEventAccess() { return stopTap(reason: "CGPreflightListenEventAccess false", restart: false) }
    let now = ProcessInfo.processInfo.systemUptime
    if CGEvent.tapIsEnabled(tap: port) { tapDisabledSince = nil }
    else {
        if tapDisabledSince == nil { tapDisabledSince = now }
        if now - tapDisabledSince! >= 2 { return stopTap(reason: "tap disabled", restart: true) }
    }
    if stall.update(seen: scrollEventsSeen, hid: hidScrollCount(), now: now, limit: 2) {
        stopTap(reason: "scroll events not reaching tap", restart: true)
    }
}

let watchdogTimer = DispatchSource.makeTimerSource(queue: watchdogQueue)
if !probeOnly && tapPort != nil {
    postAccessAtStart = CGPreflightPostEventAccess()
    listenAccessAtStart = CGPreflightListenEventAccess()
    stall = StallDetector(lastSeen: scrollEventsSeen, hidAtLastSeen: hidScrollCount())
    watchdogTimer.schedule(deadline: .now() + 0.5, repeating: .milliseconds(500))
    watchdogTimer.setEventHandler { checkTap() }
    watchdogTimer.resume()
}
let permissionObserver = DistributedNotificationCenter.default().addObserver(
    forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: nil) { _ in
    watchdogQueue.async { checkTap() }
    watchdogQueue.asyncAfter(deadline: .now() + 0.1) { checkTap() }
}

signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN)
let sigSources = [SIGINT, SIGTERM].map { s -> DispatchSourceSignal in
    let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
    src.setEventHandler {
        if let recorder { recorder.finish() }
        devices.values.forEach(undivertAll); exit(0)
    }
    src.resume()
    return src
}

if !probeOnly && !recordMode {
    frontmostIgnored = isIgnored(NSWorkspace.shared.frontmostApplication)
}
let frontmostObserver = probeOnly || recordMode ? nil : NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
    let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    let ign = isIgnored(app)
    guard ign != frontmostIgnored else { return }
    frontmostIgnored = ign
    log("ignored app frontmost: \(app?.localizedName ?? "?"), buttons \(ign ? "native" : "diverted")")
    for d in devices.values where !d.busy {
        d.busy = true; defer { d.busy = false }
        syncDiverts(d)
    }
}

if probeOnly {
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { log("probe: no device found within 5s"); exit(1) }
}
CFRunLoopRun()
