import Foundation
import CoreBluetooth

let baseDir = URL(fileURLWithPath: Bundle.main.bundlePath).deletingLastPathComponent().path
let logPath = "\(baseDir)/ble.log"
let cmdPath = "\(baseDir)/cmd.txt"

// Truncate log
try? "".write(toFile: logPath, atomically: true, encoding: .utf8)

func log(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "[\(ts)] \(msg)\n"
    fputs(line, stdout)
    fflush(stdout)
    if let handle = FileHandle(forWritingAtPath: logPath) {
        handle.seekToEndOfFile()
        if let d = line.data(using: .utf8) { handle.write(d) }
        handle.closeFile()
    } else {
        try? line.write(toFile: logPath, atomically: true, encoding: .utf8)
    }
}

func hex(_ data: [UInt8]) -> String {
    return data.map { String(format: "%02x", $0) }.joined(separator: " ")
}

let crc32Table: [UInt32] = {
    (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xedb88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }
}()

func crc32(_ bytes: [UInt8]) -> UInt32 {
    var c: UInt32 = 0xffffffff
    for b in bytes {
        c = crc32Table[Int((c ^ UInt32(b)) & 0xff)] ^ (c >> 8)
    }
    return c ^ 0xffffffff
}

struct Alarm {
    let raw: [UInt8]
    let idBytes: [UInt8]
    let isOpen: Bool
    let hour: UInt8
    let minute: UInt8
    let repeatMask: UInt8
    let volume: UInt8
    let brightness: UInt8
}

class SleepaceController: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let notifyServiceUUID = CBUUID(string: "FFE0")
    let notifyCharUUID    = CBUUID(string: "FFE4")
    let writeServiceUUID  = CBUUID(string: "FFE5")
    let writeCharUUID     = CBUUID(string: "FFE9")
    let delimiter: [UInt8] = [0x24, 0x5f, 0x40, 0x2d]

    var central: CBCentralManager!
    var target: CBPeripheral?
    var writeChar: CBCharacteristic?
    var notifyChar: CBCharacteristic?
    var seq: UInt8 = 0
    var rxBuf: [UInt8] = []
    var pending: [UInt8: ([UInt8]) -> Void] = [:]
    var discoveredNames = Set<String>()
    var action: String = "disable-all"
    var finished = false
    var devTypeBytes: (UInt8, UInt8) = (0, 0)

    override init() {
        super.init()
        if let c = try? String(contentsOfFile: cmdPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
            action = c
        }
        log("Starting SleepaceBLE action=\(action), auth=\(CBCentralManager.authorization.rawValue)")
        central = CBCentralManager(delegate: self, queue: DispatchQueue(label: "ble"))
        DispatchQueue.global().asyncAfter(deadline: .now() + 45.0) {
            if !self.finished {
                log("Global timeout (45s). Exiting.")
                exit(1)
            }
        }
    }

    func finish(_ code: Int32) {
        if finished { return }
        finished = true
        if let p = target { central.cancelPeripheralConnection(p) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
            exit(code)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("Bluetooth state=\(central.state.rawValue) auth=\(CBCentralManager.authorization.rawValue)")
        guard central.state == .poweredOn else {
            if central.state == .unauthorized {
                log("ERROR: Bluetooth unauthorized. Please allow SleepaceBLE in System Settings -> Privacy & Security -> Bluetooth.")
                finish(2)
            } else if central.state == .poweredOff {
                log("ERROR: Bluetooth is powered off.")
                finish(3)
            }
            return
        }
        // Check already connected peripherals with FFE0/FFE5 first
        let connected = central.retrieveConnectedPeripherals(withServices: [notifyServiceUUID, writeServiceUUID])
        for p in connected {
            log("Already connected peripheral: name=\(p.name ?? "") id=\(p.identifier)")
            if (p.name ?? "").uppercased().contains("EW1B") || (p.name ?? "").uppercased().contains("EW") {
                connectTo(p)
                return
            }
        }
        log("Scanning for EW201B BLE (up to 10s)...")
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        DispatchQueue.global().asyncAfter(deadline: .now() + 10.0) {
            if self.target == nil && !self.finished {
                central.stopScan()
                log("Scan timeout: EW201B BLE not found. Discovered named devices: \(Array(self.discoveredNames).sorted())")
                self.finish(4)
            }
        }
    }

    func connectTo(_ p: CBPeripheral) {
        guard target == nil else { return }
        target = p
        central.stopScan()
        p.delegate = self
        log("Connecting to \(p.name ?? "(unnamed)") [\(p.identifier)]...")
        central.connect(p, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        if !name.isEmpty {
            if !discoveredNames.contains(name) {
                discoveredNames.insert(name)
                log("Discovered: \"\(name)\" rssi=\(RSSI)")
            }
            let up = name.uppercased()
            if up.hasPrefix("EW201") || up.hasPrefix("EW1B") {
                connectTo(peripheral)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        log("Connected! Discovering services...")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("Failed to connect: \(error?.localizedDescription ?? "unknown")")
        finish(5)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error { log("Service discovery error: \(error)"); finish(6); return }
        guard let services = peripheral.services else { return }
        log("Services: \(services.map { $0.uuid.uuidString })")
        for s in services {
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error { log("Char discovery error for \(service.uuid): \(error)"); return }
        guard let chars = service.characteristics else { return }
        log("Service \(service.uuid) chars: \(chars.map { "\($0.uuid)(props=\($0.properties.rawValue))" })")
        for c in chars {
            if c.uuid == notifyCharUUID {
                notifyChar = c
                peripheral.setNotifyValue(true, for: c)
            } else if c.uuid == writeCharUUID {
                writeChar = c
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error { log("Notify error: \(error)"); finish(7); return }
        log("Notification state updated for \(characteristic.uuid): isNotifying=\(characteristic.isNotifying)")
        if characteristic.isNotifying && writeChar != nil {
            runWorkflow()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        let bytes = [UInt8](data)
        log("RAW RX (\(bytes.count)B): \(hex(bytes))")
        for b in bytes {
            rxBuf.append(b)
            let n = rxBuf.count
            if n >= 16 &&
               rxBuf[n-4] == delimiter[0] &&
               rxBuf[n-3] == delimiter[1] &&
               rxBuf[n-2] == delimiter[2] &&
               rxBuf[n-1] == delimiter[3] {
                let pkt = rxBuf
                rxBuf = []
                handlePacket(pkt)
            }
        }
    }

    func handlePacket(_ pkt: [UInt8]) {
        let headType = pkt[1]
        let pktSeq = pkt[4]
        let dtHi = pkt[5], dtLo = pkt[6]
        let devType = (UInt16(dtHi) << 8) | UInt16(dtLo)
        let msgType = pkt[7]
        let rspCode = pkt[8]
        if devType != 0 { devTypeBytes = (dtHi, dtLo) }
        log("RX (headType=\(headType), cmd=\(msgType), seq=\(pktSeq), devType=\(devType), rsp=\(rspCode), len=\(pkt.count)): \(hex(pkt))")
        if headType == 0 { return } // pure ACK
        if let cb = pending.removeValue(forKey: pktSeq) {
            cb(pkt)
        }
    }

    func sendCommand(msgType: UInt8, payload: [UInt8], useDevType: Bool = false, timeout: Double = 5.0) -> [UInt8]? {
        guard let p = target, let wc = writeChar else { return nil }
        let s = seq
        seq = seq &+ 1
        var body: [UInt8] = [
            0x00, 0x02, 0x01, 0x00, s,
            useDevType ? devTypeBytes.0 : 0x00,
            useDevType ? devTypeBytes.1 : 0x00,
            msgType
        ]
        body.append(contentsOf: payload)
        let c = crc32(body)
        var pkt = body
        pkt.append(UInt8((c >> 24) & 0xff))
        pkt.append(UInt8((c >> 16) & 0xff))
        pkt.append(UInt8((c >> 8) & 0xff))
        pkt.append(UInt8(c & 0xff))
        pkt.append(contentsOf: delimiter)

        log("TX (cmd=\(msgType), seq=\(s), len=\(pkt.count)): \(hex(pkt))")

        let sema = DispatchSemaphore(value: 0)
        var result: [UInt8]? = nil
        pending[s] = { resp in
            result = resp
            sema.signal()
        }

        let writeType: CBCharacteristicWriteType = wc.properties.contains(.write) ? .withResponse : .withoutResponse
        var off = 0
        while off < pkt.count {
            let end = min(off + 20, pkt.count)
            let chunk = Data(pkt[off..<end])
            p.writeValue(chunk, for: wc, type: writeType)
            off = end
            if off < pkt.count {
                Thread.sleep(forTimeInterval: 0.04)
            }
        }

        let waitRes = sema.wait(timeout: .now() + timeout)
        if waitRes == .timedOut {
            pending.removeValue(forKey: s)
            log("TIMEOUT waiting for cmd=\(msgType) seq=\(s)")
            return nil
        }
        return result
    }

    func parseAlarms(_ pkt: [UInt8]) -> [Alarm] {
        guard pkt.count >= 19, pkt[8] == 0 else {
            log("AlarmGet failed or short packet: rsp=\(pkt.count > 8 ? Int(pkt[8]) : -1)")
            return []
        }
        let count = Int(pkt[10])
        if count == 0 { return [] }
        let recLen = (pkt.count - 19) / count
        log("Parsing \(count) alarm(s), recLen=\(recLen)")
        var alarms: [Alarm] = []
        var pos = 11
        for _ in 0..<count {
            guard pos + recLen <= pkt.count - 8 else { break }
            let rec = Array(pkt[pos..<(pos + recLen)])
            pos += recLen
            let idBytes = Array(rec[0..<8])
            let a = Alarm(
                raw: rec,
                idBytes: idBytes,
                isOpen: rec[8] == 1,
                hour: rec[11],
                minute: rec[12],
                repeatMask: rec[13],
                volume: rec[16],
                brightness: rec[17]
            )
            alarms.append(a)
        }
        return alarms
    }

    func logAlarms(_ label: String, _ alarms: [Alarm]) {
        log("=== \(label) (\(alarms.count)) ===")
        for (i, a) in alarms.enumerated() {
            log(String(format: "  #%d: %02d:%02d open=%@ repeat=0x%02x vol=%d bri=%d id=%@",
                       i, a.hour, a.minute, a.isOpen ? "ON" : "OFF", a.repeatMask, a.volume, a.brightness, hex(a.idBytes)))
        }
    }

    func parseHex(_ s: String) -> [UInt8] {
        let clean = s.replacingOccurrences(of: " ", with: "")
        var out: [UInt8] = []
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2, limitedBy: clean.endIndex) ?? clean.endIndex
            if let b = UInt8(clean[idx..<next], radix: 16) { out.append(b) }
            idx = next
        }
        return out
    }

    func runWorkflow() {
        DispatchQueue.global().async {
            // 1. Get device info (also populates devTypeBytes)
            _ = self.sendCommand(msgType: 17, payload: [])
            Thread.sleep(forTimeInterval: 0.2)

            if self.action.hasPrefix("raw") {
                for line in self.action.components(separatedBy: .newlines) {
                    let parts = line.split(separator: " ").map(String.init)
                    if parts.count >= 2 && parts[0] == "raw", let cmd = UInt8(parts[1]) {
                        let pl = (parts.count >= 3 && parts[2] != "-") ? self.parseHex(parts[2]) : []
                        let udt = (parts.count >= 4) ? (parts[3] == "1") : true
                        _ = self.sendCommand(msgType: cmd, payload: pl, useDevType: udt, timeout: 3.0)
                        Thread.sleep(forTimeInterval: 0.2)
                    }
                }
                self.finish(0)
                return
            }

            if self.action == "restore-factory" {
                let r = self.sendCommand(msgType: 19, payload: [0x00], useDevType: true, timeout: 5.0)
                log("Restore factory rsp=\(r?[8] ?? 255)")
                self.finish(0)
                return
            }

            // 1b. WorkMode get (cmd=65)
            _ = self.sendCommand(msgType: 65, payload: [], useDevType: true, timeout: 3.0)
            Thread.sleep(forTimeInterval: 0.2)
            // 2. Get alarms (with devType=0x001d)
            var alarmPkt = self.sendCommand(msgType: 35, payload: [0x00], useDevType: true, timeout: 3.0)
            if alarmPkt == nil {
                log("Retrying cmd=35 with empty payload...")
                alarmPkt = self.sendCommand(msgType: 35, payload: [], useDevType: true, timeout: 3.0)
            }
            guard let alarmPkt = alarmPkt else {
                log("Failed to read alarms.")
                self.finish(8)
                return
            }
            var alarms = self.parseAlarms(alarmPkt)
            self.logAlarms("INITIAL ALARMS", alarms)

            if self.action == "disable-all" {
                let openAlarms = alarms.filter { $0.isOpen }
                if openAlarms.isEmpty {
                    log("No open alarms to disable!")
                } else {
                    for a in openAlarms {
                        log("Disabling alarm \(a.hour):\(a.minute) via AlarmConfig (cmd=35)...")
                        var updated = a.raw
                        updated[8] = 0
                        var payload: [UInt8] = [0x01, 0x01]
                        payload.append(contentsOf: updated)
                        let r1 = self.sendCommand(msgType: 35, payload: payload, useDevType: true)
                        log("AlarmConfig result rsp=\(r1?[8] ?? 255)")
                    }
                    // Verify
                    if let p2 = self.sendCommand(msgType: 35, payload: [0x00]) {
                        alarms = self.parseAlarms(p2)
                        self.logAlarms("AFTER AlarmConfig", alarms)
                    }
                    // Fallback: AlarmCtrl disable (0xE6) for any still open
                    for a in alarms.filter({ $0.isOpen }) {
                        log("Still open! Trying AlarmCtrl DISABLE (cmd=52, 0xE6)...")
                        var payload: [UInt8] = [0xe6]
                        payload.append(contentsOf: a.idBytes)
                        let r2 = self.sendCommand(msgType: 52, payload: payload, useDevType: true)
                        log("AlarmCtrl DISABLE result rsp=\(r2?[8] ?? 255)")
                    }
                    if let p3 = self.sendCommand(msgType: 35, payload: [0x00]) {
                        alarms = self.parseAlarms(p3)
                        self.logAlarms("FINAL ALARMS", alarms)
                    }
                }
            } else if self.action == "delete-all" {
                for a in alarms {
                    log("Deleting alarm \(a.hour):\(a.minute) via AlarmCtrl DELETE (cmd=52, 0xE5)...")
                    var payload: [UInt8] = [0xe5]
                    payload.append(contentsOf: a.idBytes)
                    let r = self.sendCommand(msgType: 52, payload: payload, useDevType: true)
                    log("AlarmCtrl DELETE result rsp=\(r?[8] ?? 255)")
                }
                if let p2 = self.sendCommand(msgType: 35, payload: [0x00]) {
                    alarms = self.parseAlarms(p2)
                    self.logAlarms("FINAL ALARMS", alarms)
                }
            }
            self.finish(0)
        }
    }
}

let ctrl = SleepaceController()
RunLoop.main.run()
