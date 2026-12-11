// MouseMap — rimappatura tasti mouse (menu bar app, nativa macOS)
//
// - Intercetta i tasti "extra" con un CGEventTap e li traduce in azioni.
// - HID++ per SmartShift (rotella libera / ratchet).
// - Nomi dei tasti in base al mouse collegato (MX Master 3S).
// - Permessi richiesti all'avvio e stato sempre visibile nel menu.

import Cocoa
import CoreGraphics
import ApplicationServices
import IOKit.hid
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Log

enum Log {
    static let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/MouseMap.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func write(_ message: String) {
        let line = "\(formatter.string(from: Date()))  \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        }
    }
}

func hex(_ b: [UInt8]) -> String {
    b.map { String(format: "%02X", $0) }.joined(separator: " ")
}

// MARK: - Invio eventi

let syntheticMarker: Int64 = 0x4D4D4150

enum Keys {
    static func tap(_ keyCode: CGKeyCode, _ flags: CGEventFlags = []) {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true)
        down?.flags = flags
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
        up?.flags = flags
        up?.post(tap: .cghidEventTap)
    }

    static func middleClick() {
        guard let src = CGEventSource(stateID: .hidSystemState) else { return }
        let loc = CGEvent(source: nil)?.location ?? .zero
        if let down = CGEvent(mouseEventSource: src, mouseType: .otherMouseDown,
                              mouseCursorPosition: loc, mouseButton: .center) {
            down.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: src, mouseType: .otherMouseUp,
                            mouseCursorPosition: loc, mouseButton: .center) {
            up.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
            up.post(tap: .cghidEventTap)
        }
    }

    static func media(_ key: Int32) {
        func post(_ down: Bool) {
            let data1 = Int((key << 16) | ((down ? 0x0a : 0x0b) << 8))
            let ev = NSEvent.otherEvent(with: .systemDefined,
                                        location: .zero,
                                        modifierFlags: [],
                                        timestamp: 0,
                                        windowNumber: 0,
                                        context: nil,
                                        subtype: 8,
                                        data1: data1,
                                        data2: -1)
            ev?.cgEvent?.post(tap: .cghidEventTap)
        }
        post(true)
        post(false)
    }
}

// MARK: - HID++ (SmartShift)

private func hidppInputCallback(context: UnsafeMutableRawPointer?,
                                result: IOReturn,
                                sender: UnsafeMutableRawPointer?,
                                type: IOHIDReportType,
                                reportID: UInt32,
                                report: UnsafeMutablePointer<UInt8>,
                                length: CFIndex) {
    guard let context else { return }
    let controller = Unmanaged<HIDPPController>.fromOpaque(context).takeUnretainedValue()
    var bytes = Array(UnsafeBufferPointer(start: report, count: Int(length)))
    if bytes.first != 0x11 {
        bytes.insert(UInt8(truncatingIfNeeded: reportID), at: 0)
    }
    controller.handleInput(bytes)
}

private func hidppRemovalCallback(context: UnsafeMutableRawPointer?,
                                  result: IOReturn,
                                  sender: UnsafeMutableRawPointer?,
                                  device: IOHIDDevice) {
    guard let context else { return }
    Unmanaged<HIDPPController>.fromOpaque(context).takeUnretainedValue().handleRemoval()
}

final class HIDPPController {
    static let shared = HIDPPController()

    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var smartShift: UInt8?
    private var mode: UInt8 = 2            // 1 = free-spin, 2 = ratchet
    private var threshold: UInt8 = 10
    private var defaultThreshold: UInt8 = 10

    private var response: [UInt8]?
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private let swid: UInt8 = 0x0B
    private var lastAttempt = Date.distantPast
    private var reprog: UInt8?
    private var fwIndex: UInt8?
    private var nameIndex: UInt8?
    private var batteryIndex: UInt8?
    private var batteryIsLevel = false
    private var dpiIndex: UInt8?
    private var rearPressed = false
    private var desiredMappings: [(UInt16, UInt16)] = []
    private var lastApply = Date.distantPast

    var onRearButton: (() -> Void)?
    var isReady: Bool { device != nil }

    func handleInput(_ bytes: [UInt8]) {
        guard bytes.count >= 4 else { return }
        // Notifica dei controlli: feature = 1B04, byte 3 esattamente 0x00.
        if let r = reprog, bytes[2] == r, bytes[3] == 0x00 {
            handleControlEvent(bytes)
            return
        }
        // Slot risposte: solo frame con il nostro software ID (o errore HID++).
        if (bytes[3] & 0x0F) == swid || bytes[2] == 0xFF {
            response = bytes
        }
    }

    private func handleControlEvent(_ bytes: [UInt8]) {
        // Formato atteso: 11 FF 09 00 + 4 CID big-endian (8 byte).
        guard bytes.count >= 12 else { return }
        var pressed = false
        for i in stride(from: 4, to: 12, by: 2) {
            let cid = (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1])
            if cid == 0x00C4 { pressed = true }
        }
        if pressed != rearPressed {
            rearPressed = pressed
            Log.write("HID++ evento pulsante rotella: \(pressed ? "premuto" : "rilasciato") [\(hex(Array(bytes.prefix(12))))]")
            if pressed {
                DispatchQueue.main.async { [weak self] in self?.onRearButton?() }
            }
        }
    }

    func start() {
        guard device == nil else { return }
        guard Date().timeIntervalSince(lastAttempt) > 4 else { return }
        lastAttempt = Date()

        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = m
        let match: [String: Any] = [
            kIOHIDVendorIDKey as String: 0x046D,
            kIOHIDProductIDKey as String: 0xB034
        ]
        IOHIDManagerSetDeviceMatching(m, match as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerRegisterDeviceRemovalCallback(m, hidppRemovalCallback,
                                                 Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))

        guard let set = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> else {
            Log.write("HID++: nessun device")
            return
        }

        var chosen: IOHIDDevice?
        for d in set {
            let maxOut = (IOHIDDeviceGetProperty(d, kIOHIDMaxOutputReportSizeKey as CFString) as? Int) ?? 0
            if maxOut >= 20 { chosen = d; break }
        }
        guard let d = chosen else {
            Log.write("HID++: interfaccia vendor non trovata")
            return
        }

        let openResult = IOHIDDeviceOpen(d, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openResult == kIOReturnSuccess else {
            Log.write("HID++: open errore \(openResult)")
            return
        }
        device = d
        IOHIDDeviceRegisterInputReportCallback(d, buffer, 64, hidppInputCallback,
                                               Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(d, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

        smartShift = getFeature(0x2110) ?? getFeature(0x2111)
        if let idx = smartShift, let (m, t, dft) = readMode() {
            mode = m
            threshold = t
            defaultThreshold = dft
            Log.write("HID++ SmartShift: idx=0x\(String(idx, radix: 16)) mode=\(m)")
        }
        fwIndex = getFeature(0x0003)
        nameIndex = getFeature(0x0005)
        if let i = getFeature(0x1000) {
            batteryIndex = i
            batteryIsLevel = true
        } else if let i = getFeature(0x1004) {
            batteryIndex = i
            batteryIsLevel = true
        } else if let i = getFeature(0x1001) {
            batteryIndex = i
            batteryIsLevel = false
        }
        dpiIndex = getFeature(0x2201)
        reprog = getFeature(0x1B04)
        Log.write("HID++ pronto: fw=\(fwIndex.map { String($0) } ?? "-") batt=\(batteryIndex.map { String($0) } ?? "-") dpi=\(dpiIndex.map { String($0) } ?? "-") controls=\(reprog.map { String($0) } ?? "-")")
        applyDesiredMappings()
    }

    func handleRemoval() {
        if let d = device {
            IOHIDDeviceUnscheduleFromRunLoop(d, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceClose(d, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        device = nil
        smartShift = nil
        fwIndex = nil
        nameIndex = nil
        batteryIndex = nil
        dpiIndex = nil
        reprog = nil
        rearPressed = false
        response = nil
        lastAttempt = Date.distantPast
        Log.write("HID++: device rimosso")
    }

    func setDesiredMappings(_ pairs: [(UInt16, UInt16)]) {
        desiredMappings = pairs
    }

    private func applyDesiredMappings() {
        lastApply = Date()
        guard device != nil, let idx = reprog, !desiredMappings.isEmpty else { return }
        for (cid, target) in desiredMappings {
            if let rep = send(feature: idx, fn: 0x02,
                              params: [UInt8(cid >> 8), UInt8(cid & 0xFF)]),
               rep.count >= 9 {
                let current = (UInt16(rep[7]) << 8) | UInt16(rep[8])
                if current == target { continue }
            }
            _ = setCID(idx, cid: cid, flags: 0x02, target: target)
        }
    }

    func applyDesiredMappingsIfNeeded() {
        guard Date().timeIntervalSince(lastApply) > 8 else { return }
        applyDesiredMappings()
    }

    func restoreRearButton() {
        guard let r = reprog else { return }
        if setCID(r, cid: 0x00C4, flags: 0x02, target: 0x0000) {
            Log.write("HID++: pulsante sotto la rotella ripristinato")
        } else {
            Log.write("HID++: ripristino pulsante NON confermato")
        }
    }

    private func divertRearButton(_ r: UInt8) -> Bool {
        guard setCID(r, cid: 0x00C4, flags: 0x03, target: 0x0000) else { return false }
        guard let flags = readReporting(r, cid: 0x00C4) else { return false }
        return (flags & 0x01) != 0
    }

    private func readReporting(_ r: UInt8, cid: UInt16) -> UInt8? {
        guard let rep = send(feature: r, fn: 0x02,
                             params: [UInt8(cid >> 8), UInt8(cid & 0xFF)]),
              rep.count >= 7 else { return nil }
        return rep[6]
    }

    @discardableResult
    private func setCID(_ r: UInt8, cid: UInt16, flags: UInt8, target: UInt16) -> Bool {
        guard let ack = send(feature: r, fn: 0x03,
                             params: [UInt8(cid >> 8), UInt8(cid & 0xFF), flags,
                                      UInt8(target >> 8), UInt8(target & 0xFF)]),
              ack.count >= 9 else { return false }
        return ack[4] == UInt8(cid >> 8)
            && ack[5] == UInt8(cid & 0xFF)
            && ack[6] == flags
    }

    func toggle() {
        if device == nil { start() }
        guard let idx = smartShift else {
            Log.write("HID++: toggle ignorato (SmartShift non pronto)")
            return
        }
        guard let (current, _, _) = readMode(), current == 1 || current == 2 else {
            Log.write("HID++: modo SmartShift non valido, toggle ignorato")
            return
        }
        let newMode: UInt8 = (current == 1) ? 2 : 1
        // 0 = lascia invariati soglia e default.
        guard let ack = send(feature: idx, fn: 1, params: [newMode, 0, 0]),
              ack.count >= 5, ack[4] == newMode else {
            Log.write("HID++: set SmartShift senza ACK valido")
            return
        }
        mode = newMode
        Log.write("HID++: SmartShift -> \(newMode == 1 ? "free-spin" : "ratchet")")
    }

    var isConnected: Bool { device != nil }

    func firmwareVersion() -> String? {
        guard let idx = fwIndex,
              let cr = send(feature: idx, fn: 0x00), cr.count >= 5 else { return nil }
        let count = Int(cr[4])
        guard count > 0 else { return nil }
        var fallback = ""
        for i in 0..<count {
            guard let r = send(feature: idx, fn: 0x01, params: [UInt8(i)]) else { continue }
            let payload = Array(r.dropFirst(4))
            guard payload.count >= 8 else { continue }
            if payload[0] == 0x00 {
                let v = Array(payload[1..<8])
                let prefix = String(bytes: v.prefix(3), encoding: .ascii) ?? ""
                return String(format: "%@%02X.%02X_%02X%02X",
                              prefix, v[3], v[4], v[5], v[6])
            }
            var cur = ""
            for c in payload {
                if (32...126).contains(c) {
                    cur.append(Character(UnicodeScalar(c)))
                    if cur.count > fallback.count { fallback = cur }
                } else {
                    cur = ""
                }
            }
        }
        return fallback.isEmpty ? nil : fallback
    }

    func batteryPercent() -> Int? {
        guard batteryIsLevel, let idx = batteryIndex,
              let r = send(feature: idx, fn: 0x00), r.count >= 5 else { return nil }
        return Int(r[4])
    }

    func currentDPI() -> Int? {
        guard let idx = dpiIndex,
              let r = send(feature: idx, fn: 0x02, params: [0x00]), r.count >= 7 else { return nil }
        return Int(r[5]) << 8 | Int(r[6])
    }

    @discardableResult
    func applyDPI(_ value: Int) -> Bool {
        guard let idx = dpiIndex else { return false }
        let v = UInt16(clamping: value)
        guard let ack = send(feature: idx, fn: 0x03,
                             params: [0x00, UInt8(v >> 8), UInt8(v & 0xFF)]),
              ack.count >= 6 else { return false }
        return true
    }

    func smartShiftState() -> (mode: UInt8, threshold: UInt8, defaultThreshold: UInt8)? {
        guard let (m, t, d) = readMode() else { return nil }
        return (m, t, d)
    }

    @discardableResult
    func applySmartShift(mode newMode: UInt8, threshold newThreshold: UInt8) -> Bool {
        guard let idx = smartShift, newMode == 1 || newMode == 2 else { return false }
        guard let ack = send(feature: idx, fn: 0x01,
                             params: [newMode, newThreshold, defaultThreshold]),
              ack.count >= 5, ack[4] == newMode else { return false }
        mode = newMode
        threshold = newThreshold
        return true
    }

    struct ControlInfo {
        let cid: UInt16
        let name: String
        let target: UInt16
        let flags: UInt8
    }

    static func controlName(_ cid: UInt16) -> String {
        switch cid {
        case 0x0050: return "Click sinistro"
        case 0x0051: return "Click destro"
        case 0x0052: return "Rotella (click centrale)"
        case 0x0053: return "Laterale indietro"
        case 0x0056: return "Laterale avanti"
        case 0x00C3: return "Tasto pollice"
        case 0x00C4: return "SmartShift (sotto rotella)"
        default: return String(format: "0x%04X", Int(cid))
        }
    }

    func controlList() -> [ControlInfo] {
        guard let idx = reprog,
              let cr = send(feature: idx, fn: 0x00), cr.count >= 5 else { return [] }
        let count = Int(cr[4])
        var out: [ControlInfo] = []
        for i in 0..<count {
            guard let info = send(feature: idx, fn: 0x01, params: [UInt8(i)]),
                  info.count >= 10 else { continue }
            let cid = (UInt16(info[4]) << 8) | UInt16(info[5])
            if cid == 0x00D7 { continue }
            var target = cid
            if let rep = send(feature: idx, fn: 0x02,
                              params: [UInt8(cid >> 8), UInt8(cid & 0xFF)]),
               rep.count >= 9 {
                let t = (UInt16(rep[7]) << 8) | UInt16(rep[8])
                if t != 0 { target = t }
            }
            out.append(ControlInfo(cid: cid, name: Self.controlName(cid),
                                   target: target, flags: info[6]))
        }
        return out
    }

    @discardableResult
    func applyControl(cid: UInt16, target: UInt16) -> Bool {
        guard let idx = reprog else { return false }
        return setCID(idx, cid: cid, flags: 0x02, target: target)
    }

    @discardableResult
    func restoreAllControls() -> Bool {
        guard let idx = reprog else { return false }
        var ok = true
        for c in controlList() {
            if !setCID(idx, cid: c.cid, flags: 0x02, target: c.cid) { ok = false }
        }
        return ok
    }

    private func getFeature(_ id: UInt16) -> UInt8? {
        guard let r = send(feature: 0x00, fn: 0x00,
                           params: [UInt8(id >> 8), UInt8(id & 0xFF)]) else { return nil }
        guard r.count >= 7, r[2] != 0xFF else { return nil }
        let index = r[4]
        return index == 0 ? nil : index
    }

    private func readMode() -> (UInt8, UInt8, UInt8)? {
        guard let idx = smartShift,
              let r = send(feature: idx, fn: 0x00), r.count >= 7 else { return nil }
        return (r[4], r[5], r[6])
    }

    @discardableResult
    private func send(feature: UInt8, fn: UInt8, params: [UInt8] = [],
                      wait: Bool = true, timeout: Double = 0.6) -> [UInt8]? {
        guard let device else { return nil }
        var buf = [UInt8](repeating: 0, count: 20)
        buf[0] = 0x11
        buf[1] = 0xFF
        buf[2] = feature
        buf[3] = (fn << 4) | swid
        for (i, p) in params.enumerated() where 4 + i < 20 {
            buf[4 + i] = p
        }
        response = nil
        _ = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(0x11), &buf, CFIndex(20))
        guard wait else { return nil }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            if let r = response, r.count >= 4, r[2] == feature,
               r[3] == ((fn << 4) | swid) {
                response = nil
                return r
            }
        }
        return nil
    }
}

// MARK: - Catalogo azioni

struct ActionDef {
    let id: String
    let label: String
}

struct ActionGroup {
    let name: String
    let items: [ActionDef]
}

let catalogue: [ActionGroup] = [
    ActionGroup(name: "Mouse", items: [
        ActionDef(id: "middle", label: "Click centrale"),
        ActionDef(id: "none", label: "Nessuna azione (passa oltre)"),
    ]),
    ActionGroup(name: "Sistema", items: [
        ActionDef(id: "missionControl", label: "Mission Control"),
        ActionDef(id: "appExpose", label: "App Exposé"),
        ActionDef(id: "desktop", label: "Mostra desktop"),
        ActionDef(id: "launchpad", label: "Launchpad"),
        ActionDef(id: "spotlight", label: "Spotlight"),
        ActionDef(id: "screenshot", label: "Screenshot schermo"),
        ActionDef(id: "screenshotArea", label: "Screenshot area"),
    ]),
    ActionGroup(name: "Navigazione", items: [
        ActionDef(id: "back", label: "Indietro (⌘[)"),
        ActionDef(id: "forward", label: "Avanti (⌘])"),
        ActionDef(id: "pageUp", label: "Pagina su"),
        ActionDef(id: "pageDown", label: "Pagina giù"),
        ActionDef(id: "home", label: "Inizio"),
        ActionDef(id: "end", label: "Fine"),
        ActionDef(id: "tabNext", label: "Tab successivo"),
        ActionDef(id: "tabPrev", label: "Tab precedente"),
        ActionDef(id: "deskNext", label: "Desktop successivo"),
        ActionDef(id: "deskPrev", label: "Desktop precedente"),
    ]),
    ActionGroup(name: "Modifica", items: [
        ActionDef(id: "copy", label: "Copia (⌘C)"),
        ActionDef(id: "paste", label: "Incolla (⌘V)"),
        ActionDef(id: "zoomIn", label: "Zoom avanti (⌘=)"),
        ActionDef(id: "zoomOut", label: "Zoom indietro (⌘-)"),
    ]),
    ActionGroup(name: "Media", items: [
        ActionDef(id: "playPause", label: "Play / Pausa"),
        ActionDef(id: "volUp", label: "Volume su"),
        ActionDef(id: "volDown", label: "Volume giù"),
        ActionDef(id: "mute", label: "Muto"),
    ]),
]

func label(for actionID: String) -> String {
    if actionID.hasPrefix("app:") {
        let path = String(actionID.dropFirst(4))
        return "Apri " + (path as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
    }
    for g in catalogue {
        if let a = g.items.first(where: { $0.id == actionID }) { return a.label }
    }
    return actionID
}

func runAction(_ actionID: String) {
    switch actionID {
    case "none": break
    case "middle": Keys.middleClick()

    case "missionControl": Keys.tap(126, .maskControl)
    case "appExpose": Keys.tap(125, .maskControl)
    case "desktop": Keys.tap(103, .maskSecondaryFn)
    case "launchpad": NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Launchpad.app"))
    case "spotlight": Keys.tap(49, .maskCommand)
    case "screenshot": Keys.tap(20, [.maskCommand, .maskShift])
    case "screenshotArea": Keys.tap(21, [.maskCommand, .maskShift])

    case "back": Keys.tap(33, .maskCommand)
    case "forward": Keys.tap(30, .maskCommand)
    case "pageUp": Keys.tap(116)
    case "pageDown": Keys.tap(121)
    case "home": Keys.tap(115)
    case "end": Keys.tap(119)
    case "tabNext": Keys.tap(48, .maskControl)
    case "tabPrev": Keys.tap(48, [.maskControl, .maskShift])
    case "deskNext": Keys.tap(124, .maskControl)
    case "deskPrev": Keys.tap(123, .maskControl)

    case "copy": Keys.tap(8, .maskCommand)
    case "paste": Keys.tap(9, .maskCommand)
    case "zoomIn": Keys.tap(24, .maskCommand)
    case "zoomOut": Keys.tap(27, .maskCommand)

    case "playPause": Keys.media(16)
    case "volUp": Keys.media(0)
    case "volDown": Keys.media(1)
    case "mute": Keys.media(7)

    default:
        if actionID.hasPrefix("app:") {
            let path = String(actionID.dropFirst(4))
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
    }
}

// MARK: - Rilevamento mouse

struct MouseInfo {
    let name: String
    let isMXMaster3S: Bool
}

func detectMouse() -> MouseInfo {
    let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    let match: [String: Any] = [kIOHIDVendorIDKey as String: 0x046D]
    IOHIDManagerSetDeviceMatching(m, match as CFDictionary)
    IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
    RunLoop.current.run(until: Date().addingTimeInterval(0.4))

    var name = "Mouse collegato"
    var isMX = false
    if let set = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> {
        for d in set {
            guard let p = IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String else { continue }
            if p.contains("MX Master 3S") {
                name = p
                isMX = true
                break
            }
            if p.lowercased().contains("mouse") || p.contains("MX ") {
                name = p
            }
        }
    }
    IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
    return MouseInfo(name: name, isMXMaster3S: isMX)
}

// MARK: - Callback event tap

private func eventTapCallback(proxy: CGEventTapProxy,
                              type: CGEventType,
                              event: CGEvent,
                              userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let app = Unmanaged<AppDelegate>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        app.reenableTap()
        return Unmanaged.passUnretained(event)
    }

    if event.getIntegerValueField(.eventSourceUserData) == syntheticMarker {
        return Unmanaged.passUnretained(event)
    }

    switch type {
    case .otherMouseDown, .otherMouseUp, .otherMouseDragged:
        let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        if app.handleMouse(type: type, button: button) {
            return nil
        }
    default:
        break
    }

    return Unmanaged.passUnretained(event)
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var statusItem: NSStatusItem!
    private var menu: NSMenu!

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private var mouse = MouseInfo(name: "Mouse collegato", isMXMaster3S: false)

    private var mapping: [Int: String] = [:]
    private var detecting = false
    private var lastDetected: Int?
    private var consumed = Set<Int>()
    private var refreshTimer: Timer?

    private let defaults = UserDefaults.standard
    private var desiredMappings: [(UInt16, UInt16)] = []

    private var permissionsWindow: NSWindow?
    private var permissionStatus: [String: NSTextField] = [:]

    private var deviceWindow: NSWindow?
    private var deviceInfoLabel: NSTextField?
    private var dpiSlider: NSSlider?
    private var dpiValueLabel: NSTextField?
    private var smartModeControl: NSSegmentedControl?
    private var smartThresholdSlider: NSSlider?
    private var smartThresholdLabel: NSTextField?
    private var mappingPopups: [UInt16: NSPopUpButton] = [:]
    private var deviceStatusLabel: NSTextField?

    /// Tasti extra rimappabili, per numero Quartz.
    private var buttons: [Int] {
        mouse.isMXMaster3S ? [3, 4, 5] : [2, 3, 4, 5, 6, 7, 8]
    }

    private func buttonLabel(_ number: Int) -> String {
        if number == 1000 { return "Pulsante sotto la rotella (SmartShift)" }
        if mouse.isMXMaster3S {
            switch number {
            case 2: return "Rotella (click centrale)"
            case 3: return "Laterale indietro"
            case 4: return "Laterale avanti"
            case 5: return "Tasto pollice (gesture)"
            default: return "Tasto \(number)"
            }
        }
        switch number {
        case 2: return "Click centrale"
        case 3: return "Laterale indietro"
        case 4: return "Laterale avanti"
        default: return "Tasto \(number)"
        }
    }

    // MARK: Ciclo di vita

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Log.write("--- avvio MouseMap ---")

        mouse = detectMouse()
        Log.write("mouse: \(mouse.name) (MX3S=\(mouse.isMXMaster3S))")

        loadMapping()
        loadDesiredMappings()
        HIDPPController.shared.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: "computermouse.fill",
                              accessibilityDescription: "MouseMap")
            img?.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeading
            button.toolTip = "MouseMap"
        }

        menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        updateTitle()

        if allPermissionsGranted() {
            startMonitoring()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.showPermissionsWindow()
            }
        }

        registerLoginItemIfNeeded()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshPermissionsUI()
            HIDPPController.shared.start()
            HIDPPController.shared.applyDesiredMappingsIfNeeded()
            if self.allPermissionsGranted() {
                if self.tap == nil {
                    self.startMonitoring()
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopMonitoring()
    }

    // MARK: Permessi

    private func isTrusted() -> Bool { AXIsProcessTrusted() }
    private func allPermissionsGranted() -> Bool {
        isTrusted() && CGPreflightListenEventAccess() && CGPreflightPostEventAccess()
    }

    // MARK: Finestra dispositivo

    private func sectionLabel(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text.uppercased())
        l.font = .systemFont(ofSize: 10, weight: .semibold)
        l.textColor = .secondaryLabelColor
        return l
    }

    @objc func showDeviceWindow() {
        let detected = detectMouse()
        if detected.isMXMaster3S { mouse = detected }
        HIDPPController.shared.start()

        if let w = deviceWindow {
            refreshDeviceWindow()
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            return
        }

        let width: CGFloat = 520
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width + 44, height: 700),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "Dispositivo"
        window.isReleasedWhenClosed = false
        window.center()

        let content = NSView()
        window.contentView = content

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
        ])

        let title = NSTextField(labelWithString: mouse.name)
        title.font = .systemFont(ofSize: 20, weight: .bold)
        stack.addArrangedSubview(title)

        let info = NSTextField(labelWithString: "…")
        info.font = .systemFont(ofSize: 12)
        info.textColor = .secondaryLabelColor
        deviceInfoLabel = info
        stack.addArrangedSubview(info)

        stack.addArrangedSubview(separator(width: width))

        // DPI
        stack.addArrangedSubview(sectionLabel("DPI"))
        let dpiRow = NSStackView()
        dpiRow.orientation = .horizontal
        dpiRow.spacing = 8
        dpiRow.widthAnchor.constraint(equalToConstant: width).isActive = true
        let dpi = NSSlider(value: 1000, minValue: 200, maxValue: 8000,
                           target: self, action: #selector(dpiChanged))
        dpi.widthAnchor.constraint(equalToConstant: 360).isActive = true
        dpiSlider = dpi
        let dpiValue = NSTextField(labelWithString: "—")
        dpiValue.widthAnchor.constraint(equalToConstant: 60).isActive = true
        dpiValueLabel = dpiValue
        let dpiApply = NSButton(title: "Applica", target: self, action: #selector(applyDPIAction))
        dpiApply.bezelStyle = .rounded
        dpiRow.addArrangedSubview(dpi)
        dpiRow.addArrangedSubview(dpiValue)
        dpiRow.addArrangedSubview(dpiApply)
        stack.addArrangedSubview(dpiRow)

        // SmartShift
        stack.addArrangedSubview(sectionLabel("SmartShift"))
        let ssRow = NSStackView()
        ssRow.orientation = .horizontal
        ssRow.spacing = 8
        ssRow.widthAnchor.constraint(equalToConstant: width).isActive = true
        let mode = NSSegmentedControl(labels: ["Free-spin", "Ratchet"],
                                      trackingMode: .selectOne, target: nil, action: nil)
        smartModeControl = mode
        let thr = NSSlider(value: 10, minValue: 1, maxValue: 50,
                           target: self, action: #selector(thresholdChanged))
        thr.widthAnchor.constraint(equalToConstant: 120).isActive = true
        smartThresholdSlider = thr
        let thrLabel = NSTextField(labelWithString: "10")
        thrLabel.widthAnchor.constraint(equalToConstant: 30).isActive = true
        smartThresholdLabel = thrLabel
        let ssApply = NSButton(title: "Applica", target: self, action: #selector(applySmartShiftAction))
        ssApply.bezelStyle = .rounded
        ssRow.addArrangedSubview(mode)
        ssRow.addArrangedSubview(thr)
        ssRow.addArrangedSubview(thrLabel)
        ssRow.addArrangedSubview(ssApply)
        stack.addArrangedSubview(ssRow)

        stack.addArrangedSubview(separator(width: width))

        // Mapping
        stack.addArrangedSubview(sectionLabel("Mappatura nel mouse"))
        let hint = NSTextField(wrappingLabelWithString: "Scegli cosa deve fare ogni controllo. La mappatura viene scritta nella memoria del mouse e resta anche senza app.")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = width
        stack.addArrangedSubview(hint)

        let controls = HIDPPController.shared.controlList()
        mappingPopups.removeAll()
        for c in controls {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 8
            row.widthAnchor.constraint(equalToConstant: width).isActive = true

            let label = NSTextField(labelWithString: c.name)
            label.widthAnchor.constraint(equalToConstant: 200).isActive = true

            let arrow = NSTextField(labelWithString: "→")

            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            for t in controls {
                popup.addItem(withTitle: t.name)
                popup.lastItem?.representedObject = NSNumber(value: t.cid)
            }
            if let idx = controls.firstIndex(where: { $0.cid == c.target }) {
                popup.selectItem(at: idx)
            }
            mappingPopups[c.cid] = popup

            row.addArrangedSubview(label)
            row.addArrangedSubview(arrow)
            row.addArrangedSubview(popup)
            stack.addArrangedSubview(row)
        }

        let buttonsRow = NSStackView()
        buttonsRow.orientation = .horizontal
        buttonsRow.spacing = 8
        buttonsRow.widthAnchor.constraint(equalToConstant: width).isActive = true
        let apply = NSButton(title: "Scrivi nel mouse", target: self, action: #selector(applyMappingsAction))
        apply.bezelStyle = .rounded
        let restore = NSButton(title: "Ripristina default", target: self, action: #selector(restoreMappingsAction))
        restore.bezelStyle = .rounded
        let reload = NSButton(title: "Ricarica", target: self, action: #selector(reloadDeviceWindow))
        reload.bezelStyle = .rounded
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttonsRow.addArrangedSubview(apply)
        buttonsRow.addArrangedSubview(restore)
        buttonsRow.addArrangedSubview(reload)
        buttonsRow.addArrangedSubview(spacer)
        stack.addArrangedSubview(buttonsRow)

        let status = NSTextField(labelWithString: "")
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        deviceStatusLabel = status
        stack.addArrangedSubview(status)

        deviceWindow = window
        refreshDeviceWindow()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func refreshDeviceWindow() {
        guard let info = deviceInfoLabel else { return }
        guard HIDPPController.shared.isConnected else {
            info.stringValue = "Mouse non collegato — riaccendilo e riapri questa finestra."
            return
        }
        let fw = HIDPPController.shared.firmwareVersion() ?? "n/d"
        let batt = HIDPPController.shared.batteryPercent().map { "\($0)%" } ?? "n/d"
        info.stringValue = "Firmware: \(fw)   ·   Batteria: \(batt)"

        if let d = HIDPPController.shared.currentDPI() {
            dpiSlider?.doubleValue = Double(d)
            dpiValueLabel?.stringValue = "\(d)"
        }
        if let s = HIDPPController.shared.smartShiftState() {
            smartModeControl?.selectedSegment = (s.mode == 1) ? 0 : 1
            smartThresholdSlider?.doubleValue = Double(s.threshold)
            smartThresholdLabel?.stringValue = "\(s.threshold)"
        }
    }

    @objc private func dpiChanged() {
        dpiValueLabel?.stringValue = "\(Int(dpiSlider?.doubleValue ?? 0))"
    }

    @objc private func thresholdChanged() {
        smartThresholdLabel?.stringValue = "\(Int(smartThresholdSlider?.doubleValue ?? 0))"
    }

    @objc private func applyDPIAction() {
        let value = Int(dpiSlider?.doubleValue ?? 0)
        let ok = HIDPPController.shared.applyDPI(value)
        deviceStatusLabel?.stringValue = ok ? "DPI impostato a \(value)." : "DPI non applicato."
    }

    @objc private func applySmartShiftAction() {
        let mode: UInt8 = (smartModeControl?.selectedSegment == 0) ? 1 : 2
        let threshold = UInt8(clamping: Int(smartThresholdSlider?.doubleValue ?? 10))
        let ok = HIDPPController.shared.applySmartShift(mode: mode, threshold: threshold)
        deviceStatusLabel?.stringValue = ok ? "SmartShift aggiornato." : "SmartShift non applicato."
    }

    @objc private func applyMappingsAction() {
        var ok = true
        var pairs: [(UInt16, UInt16)] = []
        for (cid, popup) in mappingPopups {
            guard let num = popup.selectedItem?.representedObject as? NSNumber else { continue }
            let target = num.uint16Value
            if target != cid { pairs.append((cid, target)) }
            if !HIDPPController.shared.applyControl(cid: cid, target: target) {
                ok = false
            }
        }
        desiredMappings = pairs
        HIDPPController.shared.setDesiredMappings(pairs)
        saveDesiredMappings()
        deviceStatusLabel?.stringValue = ok
            ? "Mappatura scritta nel mouse."
            : "Alcune mappature non confermate."
    }

    @objc private func restoreMappingsAction() {
        let alert = NSAlert()
        alert.messageText = "Ripristinare tutte le mappature?"
        alert.informativeText = "Verranno annullate anche rotella → SmartShift e tastino → click centrale."
        alert.addButton(withTitle: "Ripristina")
        alert.addButton(withTitle: "Annulla")
        if alert.runModal() != .alertFirstButtonReturn { return }
        let ok = HIDPPController.shared.restoreAllControls()
        desiredMappings = []
        HIDPPController.shared.setDesiredMappings([])
        saveDesiredMappings()
        deviceStatusLabel?.stringValue = ok ? "Mappature ripristinate." : "Ripristino parziale."
    }

    @objc private func reloadDeviceWindow() {
        deviceWindow?.close()
        deviceWindow = nil
        mappingPopups.removeAll()
        showDeviceWindow()
    }

    // MARK: Finestra permessi

    @objc func showPermissionsWindow() {
        if let existing = permissionsWindow {
            refreshPermissionsUI()
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let contentWidth: CGFloat = 520
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: contentWidth + 44, height: 450),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "Permessi MouseMap"
        window.isReleasedWhenClosed = false
        window.center()

        let content = NSView()
        window.contentView = content

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
        ])

        let title = NSTextField(labelWithString: "Permessi")
        title.font = .systemFont(ofSize: 20, weight: .bold)
        stack.addArrangedSubview(title)

        let subtitle = NSTextField(wrappingLabelWithString: "Concedi un permesso alla volta. Quando sono tutti ✓ l'app si attiva da sola.")
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.preferredMaxLayoutWidth = contentWidth
        stack.addArrangedSubview(subtitle)

        stack.addArrangedSubview(separator(width: contentWidth))

        let rows: [(String, String, String, Selector)] = [
            ("ax", "Accessibilità",
             "Intercettare i tasti del mouse; serve anche per inviare le scorciatoie.",
             #selector(requestAccessibility)),
            ("listen", "Monitoraggio input",
             "Leggere i tasti HID++ (pulsante sotto la rotella).",
             #selector(requestInputMonitoring)),
            ("post", "Iniezione eventi",
             "Inviare click e scorciatoie. Di solito è inclusa con Accessibilità.",
             #selector(requestPostEvents)),
        ]
        for (key, name, desc, action) in rows {
            stack.addArrangedSubview(makePermissionRow(key: key, name: name, desc: desc,
                                                       action: action, width: contentWidth))
        }

        stack.addArrangedSubview(separator(width: contentWidth))

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.spacing = 10
        footer.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        let hint = NSTextField(labelWithString: "Se non compare nell'elenco, usa + e seleziona MouseMap.app.")
        hint.font = .systemFont(ofSize: 10)
        hint.textColor = .tertiaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let refresh = NSButton(title: "Aggiorna", target: self, action: #selector(refreshPermissionsAction))
        refresh.bezelStyle = .rounded
        let close = NSButton(title: "Chiudi", target: self, action: #selector(closePermissionsWindow))
        close.bezelStyle = .rounded
        footer.addArrangedSubview(hint)
        footer.addArrangedSubview(spacer)
        footer.addArrangedSubview(refresh)
        footer.addArrangedSubview(close)
        stack.addArrangedSubview(footer)

        permissionsWindow = window
        refreshPermissionsUI()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func separator(width: CGFloat) -> NSView {
        let box = NSBox()
        box.boxType = .separator
        box.widthAnchor.constraint(equalToConstant: width).isActive = true
        return box
    }

    private func makePermissionRow(key: String, name: String, desc: String,                                   action: Selector, width: CGFloat) -> NSView {
        let status = NSTextField(labelWithString: "✗")
        status.font = .systemFont(ofSize: 15, weight: .bold)
        status.textColor = .systemRed
        status.alignment = .center
        status.widthAnchor.constraint(equalToConstant: 18).isActive = true
        permissionStatus[key] = status

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        let descLabel = NSTextField(wrappingLabelWithString: desc)
        descLabel.font = .systemFont(ofSize: 11)
        descLabel.textColor = .secondaryLabelColor
        descLabel.preferredMaxLayoutWidth = width - 170

        let text = NSStackView(views: [nameLabel, descLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let button = NSButton(title: "Richiedi", target: self, action: action)
        button.bezelStyle = .rounded
        button.identifier = NSUserInterfaceItemIdentifier("perm.\(key)")

        let row = NSStackView(views: [status, text, spacer, button])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        return row
    }

    @objc private func refreshPermissionsUI() {
        guard permissionsWindow != nil else { return }
        updatePermissionLabel("ax", isTrusted())
        updatePermissionLabel("listen", CGPreflightListenEventAccess())
        updatePermissionLabel("post", CGPreflightPostEventAccess())
        if allPermissionsGranted() {
            if tap == nil { startMonitoring() }
        }
    }

    private func updatePermissionLabel(_ key: String, _ ok: Bool) {
        permissionStatus[key]?.stringValue = ok ? "✓" : "✗"
        permissionStatus[key]?.textColor = ok ? .systemGreen : .systemRed
    }

    @objc private func refreshPermissionsAction() {
        refreshPermissionsUI()
    }

    @objc private func closePermissionsWindow() {
        permissionsWindow?.close()
    }

    @objc private func requestAccessibility() {
        if !isTrusted() {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            Log.write("richiesta Accessibilità")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.openAccessibilityPrefs()
        }
    }

    @objc private func requestInputMonitoring() {
        if !CGPreflightListenEventAccess() {
            _ = CGRequestListenEventAccess()
            Log.write("richiesta Monitoraggio input")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    @objc private func requestPostEvents() {
        if !CGPreflightPostEventAccess() {
            _ = CGRequestPostEventAccess()
            Log.write("richiesta Iniezione eventi")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.openAccessibilityPrefs()
        }
    }

    private func openAccessibilityPrefs() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openInputMonitoringPrefs() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Monitoraggio

    func startMonitoring() {
        guard tap == nil else { reenableTap(); return }
        guard allPermissionsGranted() else {
            Log.write("permessi mancanti trusted=\(isTrusted()) listen=\(CGPreflightListenEventAccess()) post=\(CGPreflightPostEventAccess())")
            updateTitle()
            return
        }

        let mask = (1 << CGEventType.otherMouseDown.rawValue)
                 | (1 << CGEventType.otherMouseUp.rawValue)
                 | (1 << CGEventType.otherMouseDragged.rawValue)

        guard let newTap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                             place: .headInsertEventTap,
                                             options: .defaultTap,
                                             eventsOfInterest: CGEventMask(mask),
                                             callback: eventTapCallback,
                                             userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.write("creazione event tap fallita")
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0) else {
            CGEvent.tapEnable(tap: newTap, enable: false)
            CFMachPortInvalidate(newTap)
            Log.write("run loop source non creata")
            return
        }

        tap = newTap
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: newTap, enable: true)
        Log.write("tap attivo=\(CGEvent.tapIsEnabled(tap: newTap)) trusted=\(isTrusted()) listen=\(CGPreflightListenEventAccess()) post=\(CGPreflightPostEventAccess())")
        updateTitle()
    }

    private func stopMonitoring() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        runLoopSource = nil
        tap = nil
        consumed.removeAll()
    }

    func reenableTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    private var isMonitoring: Bool {
        guard let tap else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    // MARK: Eventi

    func handleMouse(type: CGEventType, button: Int) -> Bool {
        switch type {
        case .otherMouseDown:
            if detecting {
                lastDetected = button
                Log.write("down button=\(button) (\(buttonLabel(button)))")
                DispatchQueue.main.async { [weak self] in self?.updateTitle() }
                return false
            }
            guard let action = mapping[button], action != "none" else { return false }
            consumed.insert(button)
            DispatchQueue.main.async { runAction(action) }
            return true

        case .otherMouseUp:
            if consumed.remove(button) != nil { return true }
            if detecting {
                Log.write("up button=\(button) (\(buttonLabel(button)))")
            }
            return false

        case .otherMouseDragged:
            return consumed.contains(button)

        default:
            return false
        }
    }

    // MARK: Preferenze

    private func loadMapping() {
        for b in 2...8 {
            mapping[b] = defaults.string(forKey: "map.\(b)") ?? "none"
        }
        // Rotella e tastino sotto la rotella sono configurati NEL MOUSE (HID++).
        // Button 2 resta pass-through: è il click centrale prodotto dal tastino.
        mapping[2] = "none"
        defaults.set("none", forKey: "map.2")
        mapping[1000] = "none"
    }

    private func set(button: Int, actionID: String) {
        mapping[button] = actionID
        defaults.set(actionID, forKey: "map.\(button)")
        updateTitle()
    }

    private func loadDesiredMappings() {
        if let dict = defaults.dictionary(forKey: "hidpp.desiredMappings") as? [String: Int] {
            desiredMappings = dict.compactMap { key, value -> (UInt16, UInt16)? in
                guard let cid = UInt16(key), let target = UInt16(exactly: value) else { return nil }
                return (cid, target)
            }
        } else {
            // Default: rotella -> SmartShift, tastino sotto -> click centrale.
            desiredMappings = [(0x0052, 0x00C4), (0x00C4, 0x0052)]
        }
        HIDPPController.shared.setDesiredMappings(desiredMappings)
    }

    private func saveDesiredMappings() {
        var dict: [String: Int] = [:]
        for (cid, target) in desiredMappings {
            dict[String(cid)] = Int(target)
        }
        defaults.set(dict, forKey: "hidpp.desiredMappings")
    }

    // MARK: Titolo

    private func updateTitle() {
        guard let button = statusItem?.button else { return }
        if detecting {
            if let n = lastDetected {
                button.title = " \(n)"
                button.toolTip = "MouseMap — rilevato: \(buttonLabel(n))"
            } else {
                button.title = " …"
                button.toolTip = "MouseMap — premi un tasto del mouse…"
            }
        } else {
            button.title = ""
            button.toolTip = "MouseMap — \(isMonitoring ? "attivo" : "permessi mancanti")"
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let total = mouse.isMXMaster3S ? 7 : (buttons.count + 2)
        let remappable = mouse.isMXMaster3S ? 5 : buttons.count
        let header = NSMenuItem(title: "\(mouse.name) — \(total) pulsanti", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let sub = NSMenuItem(title: "\(remappable) rimappabili · click sx/dx esclusi", action: nil, keyEquivalent: "")
        sub.isEnabled = false
        menu.addItem(sub)

        let deviceItem = NSMenuItem(title: "Dispositivo…",
                                    action: #selector(showDeviceWindow), keyEquivalent: "")
        deviceItem.target = self
        menu.addItem(deviceItem)

        let permissionsItem = NSMenuItem(title: "Permessi…",
                                         action: #selector(showPermissionsWindow), keyEquivalent: "")
        permissionsItem.target = self
        menu.addItem(permissionsItem)
        menu.addItem(.separator())

        let detectItem = NSMenuItem(title: "Rilevamento tasti",
                                    action: #selector(toggleDetect), keyEquivalent: "")
        detectItem.target = self
        detectItem.state = detecting ? .on : .off
        menu.addItem(detectItem)

        if detecting {
            let hint = NSMenuItem(title: lastDetected.map { "Ultimo: \(buttonLabel($0))" } ?? "Premi un tasto del mouse…",
                                  action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }

        menu.addItem(.separator())

        // Pulsanti non rimappabili
        for name in ["Click sinistro", "Click destro"] {
            let item = NSMenuItem(title: "\(name) — non rimappabile", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        // Pulsanti rimappabili, con nome
        for b in buttons {
            let current = mapping[b] ?? "none"
            let item = NSMenuItem(title: "\(buttonLabel(b)): \(label(for: current))",
                                  action: nil, keyEquivalent: "")
            item.submenu = actionSubmenu(for: b, current: current)
            menu.addItem(item)
        }

        if mouse.isMXMaster3S {
            for (name, note) in [("Rotella (click centrale)", "SmartShift — configurata nel mouse"),
                                  ("Pulsante sotto la rotella", "Click centrale — configurato nel mouse")] {
                let item = NSMenuItem(title: "\(name): \(note)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        // Stato monitoraggio e permessi
        let monitorRow = NSMenuItem(title: isMonitoring ? "● Monitoraggio attivo" : "○ Monitoraggio non attivo",
                                    action: nil, keyEquivalent: "")
        monitorRow.isEnabled = false
        menu.addItem(monitorRow)

        func permissionRow(_ title: String, _ ok: Bool) -> NSMenuItem {
            let item = NSMenuItem(title: "\(title): \(ok ? "✓" : "✗")", action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }
        menu.addItem(permissionRow("Accessibilità", isTrusted()))
        menu.addItem(permissionRow("Ascolto eventi", CGPreflightListenEventAccess()))
        menu.addItem(permissionRow("Iniezione eventi", CGPreflightPostEventAccess()))

        let openAcc = NSMenuItem(title: "Apri Impostazioni Accessibilità…",
                                 action: #selector(openAccessibilityPrefsObjC), keyEquivalent: "")
        openAcc.target = self
        menu.addItem(openAcc)

        let openInput = NSMenuItem(title: "Apri Impostazioni Monitoraggio input…",
                                   action: #selector(openInputMonitoringPrefs), keyEquivalent: "")
        openInput.target = self
        menu.addItem(openInput)

        let openLog = NSMenuItem(title: "Apri log…", action: #selector(openLogFile), keyEquivalent: "")
        openLog.target = self
        menu.addItem(openLog)

        let restart = NSMenuItem(title: "Riavvia monitoraggio",
                                 action: #selector(restartMonitoringAction), keyEquivalent: "")
        restart.target = self
        menu.addItem(restart)

        menu.addItem(.separator())

        let auto = NSMenuItem(title: "Avvia al login", action: #selector(toggleAutoStart), keyEquivalent: "")
        auto.target = self
        auto.state = autoStartEnabled ? .on : .off
        menu.addItem(auto)

        let quit = NSMenuItem(title: "Esci da MouseMap", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func actionSubmenu(for button: Int, current: String) -> NSMenu {
        let sub = NSMenu()
        for (gi, group) in catalogue.enumerated() {
            if gi > 0 { sub.addItem(.separator()) }
            let header = NSMenuItem(title: group.name.uppercased(), action: nil, keyEquivalent: "")
            header.isEnabled = false
            sub.addItem(header)
            for def in group.items {
                let mi = NSMenuItem(title: def.label, action: #selector(chooseAction(_:)), keyEquivalent: "")
                mi.target = self
                mi.tag = button
                mi.representedObject = def.id
                mi.state = (def.id == current) ? .on : .off
                sub.addItem(mi)
            }
        }
        sub.addItem(.separator())
        let openApp = NSMenuItem(title: "Apri app…", action: #selector(chooseApp(_:)), keyEquivalent: "")
        openApp.target = self
        openApp.tag = button
        sub.addItem(openApp)
        return sub
    }

    @objc private func toggleDetect() {
        detecting.toggle()
        if !detecting { lastDetected = nil }
        updateTitle()
    }

    @objc private func chooseAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        set(button: sender.tag, actionID: id)
    }

    @objc private func chooseApp(_ sender: NSMenuItem) {
        let button = sender.tag
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.message = "Scegli l'app da aprire con \(buttonLabel(button))"
        if panel.runModal() == .OK, let url = panel.url {
            set(button: button, actionID: "app:" + url.path)
        }
    }

    @objc private func openAccessibilityPrefsObjC() {
        openAccessibilityPrefs()
    }

    @objc private func openLogFile() {
        if !FileManager.default.fileExists(atPath: Log.url.path) { Log.write("log creato") }
        NSWorkspace.shared.open(Log.url)
    }

    @objc private func restartMonitoringAction() {
        stopMonitoring()
        startMonitoring()
    }

    private var autoStartEnabled: Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }

    private func registerLoginItemIfNeeded() {
        guard #available(macOS 13.0, *) else { return }
        let status = SMAppService.mainApp.status
        Log.write("login item status=\(status.rawValue)")
        guard !defaults.bool(forKey: "autoStartDisabled") else {
            Log.write("login item disattivato dall'utente")
            return
        }
        guard status != .enabled else { return }
        do {
            try SMAppService.mainApp.register()
            Log.write("login item registrato (status=\(SMAppService.mainApp.status.rawValue))")
        } catch {
            Log.write("login item errore: \(error)")
        }
    }

    @objc private func toggleAutoStart() {
        guard #available(macOS 13.0, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                defaults.set(true, forKey: "autoStartDisabled")
                Log.write("login item rimosso")
            } else {
                try SMAppService.mainApp.register()
                defaults.set(false, forKey: "autoStartDisabled")
                Log.write("login item registrato")
            }
        } catch {
            Log.write("login item errore: \(error)")
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

// MARK: - Avvio

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
