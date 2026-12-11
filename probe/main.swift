// hidpp_probe — sonda HID++ 2.0 per Logitech MX Master 3S (BLE)
//
// Uso:
//   ./hidpp_probe ping
//   ./hidpp_probe features
//   ./hidpp_probe mode
//   ./hidpp_probe toggle
//   ./hidpp_probe cids
//   ./hidpp_probe divert        (0x00C4 -> host)
//   ./hidpp_probe restore
//   ./hidpp_probe listen [secondi]

import Foundation
import IOKit.hid

let VENDOR = 0x046D
let PRODUCT = 0xB034
let SWID: UInt8 = 0x0A
let REPORT_ID: UInt8 = 0x11
let REPORT_LEN = 20

var device: IOHIDDevice?
var hidManager: IOHIDManager?
var response: [UInt8]?
var lastReport: [UInt8]?
var listening = false
var inputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)

func hex(_ b: [UInt8]) -> String {
    b.map { String(format: "%02X", $0) }.joined(separator: " ")
}

func claim(_ ctx: UnsafeMutableRawPointer?, result: IOReturn, sender: UnsafeMutableRawPointer?,
           type: IOHIDReportType, reportID: UInt32,
           report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
    var bytes = Array(UnsafeBufferPointer(start: report, count: Int(length)))
    if bytes.first != REPORT_ID {
        bytes.insert(UInt8(truncatingIfNeeded: reportID), at: 0)
    }
    lastReport = bytes
    if listening {
        let isHIDPP = bytes.first == 0x11
        let isButton = bytes.count > 2 && bytes[0] == 0x02 && bytes[2] != 0
        if isHIDPP || isButton {
            print("IN  \(hex(bytes))")
            fflush(stdout)
        }
    }
    response = bytes
}

func findDevice() -> Bool {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    let match: [String: Any] = [
        kIOHIDVendorIDKey as String: VENDOR,
        kIOHIDProductIDKey as String: PRODUCT
    ]
    IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
    IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    hidManager = manager
    RunLoop.current.run(until: Date().addingTimeInterval(0.6))

    guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
        print("nessun dispositivo")
        return false
    }

    var best: IOHIDDevice?
    var bestScore = -1
    for d in set {
        let pup = (IOHIDDeviceGetProperty(d, kIOHIDPrimaryUsagePageKey as CFString) as? Int) ?? 0
        let pu = (IOHIDDeviceGetProperty(d, kIOHIDPrimaryUsageKey as CFString) as? Int) ?? 0
        let maxOut = (IOHIDDeviceGetProperty(d, kIOHIDMaxOutputReportSizeKey as CFString) as? Int) ?? 0
        let prod = (IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) as? String) ?? "?"
        let transport = (IOHIDDeviceGetProperty(d, kIOHIDTransportKey as CFString) as? String) ?? "?"
        print("device primary=\(pup)/\(pu) maxOut=\(maxOut) transport=\(transport) product=\(prod)")
        var score = maxOut
        if pup == 0xFF43 && pu == 0x0202 { score += 1000 }
        if score > bestScore { bestScore = score; best = d }
    }

    guard let chosen = best else { return false }
    let openRet = IOHIDDeviceOpen(chosen, IOOptionBits(kIOHIDOptionsTypeNone))
    print(String(format: "open ret=0x%X", openRet))
    IOHIDDeviceRegisterInputReportCallback(chosen, inputBuffer, 64, claim, nil)
    IOHIDDeviceScheduleWithRunLoop(chosen, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    device = chosen
    return true
}

@discardableResult
func send(feature: UInt8, fn: UInt8, params: [UInt8] = [],
          wait: Bool = true, timeout: Double = 1.0) -> [UInt8]? {
    guard let device else { return nil }
    var buf = [UInt8](repeating: 0, count: REPORT_LEN)
    buf[0] = REPORT_ID
    buf[1] = 0xFF
    buf[2] = feature
    buf[3] = (fn << 4) | SWID
    for (i, p) in params.enumerated() where 4 + i < REPORT_LEN {
        buf[4 + i] = p
    }
    response = nil
    let ret = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(REPORT_ID), &buf, CFIndex(REPORT_LEN))
    print(String(format: "OUT %@  ret=0x%X", hex(buf), ret))
    fflush(stdout)
    guard wait else { return nil }

    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        if let r = response, r.count >= 4, r[2] == feature, r[3] == ((fn << 4) | SWID) {
            response = nil
            print("IN  \(hex(r))")
            fflush(stdout)
            return r
        }
    }
    print("TIMEOUT")
    fflush(stdout)
    return nil
}

func getFeature(_ id: UInt16) -> UInt8? {
    guard let r = send(feature: 0x00, fn: 0x00, params: [UInt8(id >> 8), UInt8(id & 0xFF)]) else {
        return nil
    }
    guard r.count >= 7 else { return nil }
    if r[2] == 0xFF {
        print("errore HID++: \(hex(Array(r[3..<min(r.count, 6)])))")
        return nil
    }
    let index = r[4]
    let type = r[5]
    let version = r[6]
    print(String(format: "feature 0x%04X -> index=0x%02X type=0x%02X version=0x%02X", id, index, type, version))
    return index == 0 ? nil : index
}

func smartShiftIndex() -> UInt8? {
    if let i = getFeature(0x2110) { return i }
    return getFeature(0x2111)
}

func readMode(_ s: UInt8) -> (UInt8, UInt8, UInt8)? {
    guard let r = send(feature: s, fn: 0x00, params: []), r.count >= 7 else { return nil }
    return (r[4], r[5], r[6])
}

func toggle() {
    guard let s = smartShiftIndex() else { print("SmartShift non trovato"); return }
    guard let (mode, threshold, def) = readMode(s) else { print("lettura modo fallita"); return }
    let newMode: UInt8 = (mode == 0x01) ? 0x02 : 0x01
    print("modo attuale=\(mode) soglia=\(threshold) default=\(def) -> nuovo=\(newMode)")
    _ = send(feature: s, fn: 0x01, params: [newMode, threshold, def])
}

func cids() {
    guard let rIndex = getFeature(0x1B04) else { print("1B04 non trovata"); return }
    guard let countResp = send(feature: rIndex, fn: 0x00), countResp.count >= 5 else {
        print("getCount fallita"); return
    }
    let count = countResp[4]
    print("controlli: \(count)")
    for i in 0..<count {
        guard let info = send(feature: rIndex, fn: 0x01, params: [UInt8(i)]) else { continue }
        if info.count >= 4 { print(String(format: "  [%d] %@", i, hex(Array(info[4...])))) }
    }
    for cid: UInt16 in [0x0052, 0x00C4] {
        if let rep = send(feature: rIndex, fn: 0x02, params: [UInt8(cid >> 8), UInt8(cid & 0xFF)]) {
            print(String(format: "reporting CID 0x%04X: %@", cid, hex(Array(rep[min(4, rep.count)...]))))
        }
    }
}

func setCID(_ rIndex: UInt8, cid: UInt16, flags: UInt8, target: UInt16) {
    _ = send(feature: rIndex, fn: 0x03,
             params: [UInt8(cid >> 8), UInt8(cid & 0xFF), flags,
                      UInt8(target >> 8), UInt8(target & 0xFF)])
}

func divert() {
    guard let r = getFeature(0x1B04) else { return }
    setCID(r, cid: 0x00C4, flags: 0x03, target: 0x0000)
}

func divertWheel() {
    guard let r = getFeature(0x1B04) else { return }
    setCID(r, cid: 0x0052, flags: 0x03, target: 0x0000)
}

func mapRearToMiddle() {
    guard let r = getFeature(0x1B04) else { return }
    setCID(r, cid: 0x00C4, flags: 0x02, target: 0x0052)
}

func restoreAll() {
    guard let r = getFeature(0x1B04) else { return }
    setCID(r, cid: 0x00C4, flags: 0x02, target: 0x00C4)
    setCID(r, cid: 0x0052, flags: 0x02, target: 0x0052)
}

func restoreWheel() {
    guard let r = getFeature(0x1B04) else { return }
    setCID(r, cid: 0x0052, flags: 0x02, target: 0x0052)
}

func firmware() {
    guard let idx = getFeature(0x0003) else { print("0x0003 assente"); return }
    guard let cr = send(feature: idx, fn: 0x00), cr.count >= 5 else { return }
    let count = cr[4]
    print("entità firmware: \(count)")
    for i in 0..<count {
        guard let r = send(feature: idx, fn: 0x01, params: [UInt8(i)]) else { continue }
        let payload = Array(r.dropFirst(4))
        let ascii = String(payload.map { (32...126).contains($0) ? Character(UnicodeScalar($0)) : "." })
        print("entity \(i): \(hex(payload))  \(ascii)")
    }
}

func batteryProbe() {
    for id: UInt16 in [0x1000, 0x1001, 0x1004, 0x1814, 0x1815, 0x1816, 0x1800, 0x1812] {
        guard let idx = getFeature(id) else { continue }
        print(String(format: "feature 0x%04X -> idx=0x%02X", id, idx))
        if let r = send(feature: idx, fn: 0x00) {
            print("  fn0: \(hex(Array(r.dropFirst(4))))")
        }
    }
}

func dpiProbe() {
    guard let idx = getFeature(0x2201) else { print("0x2201 assente"); return }
    print("feature 0x2201 idx=0x\(String(idx, radix: 16))")
    if let c = send(feature: idx, fn: 0x00) {
        print("sensor count: \(hex(Array(c.dropFirst(4))))")
    }
    if let l = send(feature: idx, fn: 0x01, params: [0x00]) {
        print("sensor list: \(hex(Array(l.dropFirst(4))))")
    }
    if let d = send(feature: idx, fn: 0x02, params: [0x00]) {
        print("sensor dpi: \(hex(Array(d.dropFirst(4))))")
    }
}

func mapWheelToSmartShift() {
    guard let r = getFeature(0x1B04) else { return }
    setCID(r, cid: 0x0052, flags: 0x02, target: 0x00C4)
}

func restore() {
    guard let r = getFeature(0x1B04) else { return }
    setCID(r, cid: 0x00C4, flags: 0x02, target: 0x00C4)
    setCID(r, cid: 0x0052, flags: 0x02, target: 0x0052)
}

func ping() {
    _ = send(feature: 0x00, fn: 0x01, params: [])
}

// MARK: main

guard findDevice() else { exit(2) }

let cmd = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "ping"

switch cmd {
case "ping":
    ping()
case "features":
    _ = getFeature(0x0003)
    _ = getFeature(0x0005)
    _ = getFeature(0x1000)
    _ = getFeature(0x2110)
    _ = getFeature(0x2111)
    _ = getFeature(0x1B04)
case "mode":
    if let s = smartShiftIndex(), let (m, t, d) = readMode(s) {
        print("SmartShift index=0x\(String(s, radix: 16)) mode=\(m) threshold=\(t) default=\(d)")
    }
case "toggle":
    toggle()
case "cids":
    cids()
case "divert":
    divert()
case "divertwheel":
    divertWheel()
case "maprear":
    mapRearToMiddle()
case "restoreall":
    restoreAll()
case "restorewheel":
    restoreWheel()
case "mapwheel":
    mapWheelToSmartShift()
case "fw":
    firmware()
case "batteryprobe":
    batteryProbe()
case "dpi":
    dpiProbe()
case "restore":
    restore()
case "listen":
    let seconds = Double(CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "20") ?? 20
    listening = true
    print("ascolto \(seconds)s… premi il pulsante dietro la rotella")
    let end = Date().addingTimeInterval(seconds)
    var nextPing = Date()
    while Date() < end {
        if Date() >= nextPing {
            _ = send(feature: 0x00, fn: 0x01, params: [], wait: false)
            nextPing = Date().addingTimeInterval(3)
        }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
    }
default:
    print("comando sconosciuto: \(cmd)")
}
