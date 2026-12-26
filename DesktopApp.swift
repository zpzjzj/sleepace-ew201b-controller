import Cocoa
import WebKit
import CoreBluetooth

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

func bytesToHex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

func hexToBytes(_ s: String) -> [UInt8] {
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

class BLEBridge: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let notifyServiceUUID = CBUUID(string: "FFE0")
    let notifyCharUUID    = CBUUID(string: "FFE4")
    let writeServiceUUID  = CBUUID(string: "FFE5")
    let writeCharUUID     = CBUUID(string: "FFE9")
    let delimiter: [UInt8] = [0x24, 0x5f, 0x40, 0x2d]

    var central: CBCentralManager!
    var peripheral: CBPeripheral?
    var writeChar: CBCharacteristic?
    var notifyChar: CBCharacteristic?
    var seq: UInt8 = 0
    var rxBuf: [UInt8] = []
    var pending: [UInt8: ([UInt8]) -> Void] = [:]
    var lastAlarmRaw: [UInt8] = [
        0,0,0,0,0,0,0,0, 0, 0,5, 8,0, 0x7f, 3,5, 6,100, 0x79,0x65, 0x5d,0x7e,0x62,0x41
    ]
    let bleQueue = DispatchQueue(label: "com.local.sleepace.ble")
    let sendLock = NSLock()
    var onEvent: ((String, [String: Any]) -> Void)?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: bleQueue)
    }

    func emit(_ event: String, _ data: [String: Any]) {
        DispatchQueue.main.async {
            self.onEvent?(event, data)
        }
    }

    func reconnect() {
        bleQueue.async {
            if let p = self.peripheral {
                self.central.cancelPeripheralConnection(p)
            }
            self.peripheral = nil
            self.writeChar = nil
            self.notifyChar = nil
            self.startConnect()
        }
    }

    func startConnect() {
        guard central.state == .poweredOn else {
            emit("status", ["connected": false, "message": "请打开 Mac 蓝牙并授予权限"])
            return
        }
        emit("status", ["connected": false, "message": "正在连接 EW201B BLE..."])
        let connected = central.retrieveConnectedPeripherals(withServices: [notifyServiceUUID, writeServiceUUID])
        for p in connected {
            let up = (p.name ?? "").uppercased()
            if up.hasPrefix("EW201") || up.hasPrefix("EW1B") || up.contains("SLEEPACE") {
                connectTo(p)
                return
            }
        }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        bleQueue.asyncAfter(deadline: .now() + 10.0) {
            if self.peripheral == nil {
                self.central.stopScan()
                self.emit("status", ["connected": false, "message": "未找到 EW201B，请确认灯已通电"])
            }
        }
    }

    func connectTo(_ p: CBPeripheral) {
        guard peripheral == nil else { return }
        peripheral = p
        central.stopScan()
        p.delegate = self
        central.connect(p, options: nil)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            startConnect()
        } else if central.state == .unauthorized {
            emit("status", ["connected": false, "message": "蓝牙未授权：请在系统设置 → 隐私与安全性 → 蓝牙中允许本应用"])
        } else if central.state == .poweredOff {
            emit("status", ["connected": false, "message": "Mac 蓝牙未开启"])
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        let up = name.uppercased()
        if up.hasPrefix("EW201") || up.hasPrefix("EW1B") {
            connectTo(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([notifyServiceUUID, writeServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        self.peripheral = nil
        self.writeChar = nil
        self.notifyChar = nil
        emit("status", ["connected": false, "message": "蓝牙连接已断开"])
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for s in services {
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        for c in chars {
            if c.uuid == notifyCharUUID {
                notifyChar = c
                peripheral.setNotifyValue(true, for: c)
            } else if c.uuid == writeCharUUID {
                writeChar = c
            }
        }
        checkReady()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        checkReady()
    }

    func checkReady() {
        if let nc = notifyChar, nc.isNotifying, writeChar != nil {
            emit("status", ["connected": true, "message": "已连接 \(peripheral?.name ?? "EW201B BLE")"])
            refreshAll()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        for b in [UInt8](data) {
            rxBuf.append(b)
            let n = rxBuf.count
            if n >= 16 &&
               rxBuf[n-4] == delimiter[0] && rxBuf[n-3] == delimiter[1] &&
               rxBuf[n-2] == delimiter[2] && rxBuf[n-1] == delimiter[3] {
                let pkt = rxBuf
                rxBuf = []
                handlePacket(pkt)
            }
        }
    }

    func handlePacket(_ pkt: [UInt8]) {
        let headType = pkt[1]
        let pktSeq = pkt[4]
        let cmd = pkt[7]
        if headType == 0 { return }
        if headType == 1 && cmd == 81 && pkt.count >= 13 {
            emit("workStatus", ["lightOn": pkt[9] == 1, "brightness": Int(pkt[10]), "lightMode": Int(pkt[11])])
        }
        if let cb = pending.removeValue(forKey: pktSeq) {
            cb(pkt)
        }
    }

    func sendCommand(cmd: UInt8, payload: [UInt8], timeout: Double = 4.0) -> [UInt8]? {
        sendLock.lock()
        defer { sendLock.unlock() }
        guard let p = peripheral, let wc = writeChar else { return nil }
        let s = seq
        seq = seq &+ 1
        var body: [UInt8] = [0x00, 0x02, 0x01, 0x00, s, 0x00, 0x00, cmd]
        body.append(contentsOf: payload)
        let c = crc32(body)
        var pkt = body
        pkt.append(UInt8((c >> 24) & 0xff))
        pkt.append(UInt8((c >> 16) & 0xff))
        pkt.append(UInt8((c >> 8) & 0xff))
        pkt.append(UInt8(c & 0xff))
        pkt.append(contentsOf: delimiter)

        let sema = DispatchSemaphore(value: 0)
        var result: [UInt8]? = nil
        bleQueue.sync {
            self.pending[s] = { resp in
                result = resp
                sema.signal()
            }
        }
        let writeType: CBCharacteristicWriteType = wc.properties.contains(.write) ? .withResponse : .withoutResponse
        var off = 0
        while off < pkt.count {
            let end = min(off + 20, pkt.count)
            p.writeValue(Data(pkt[off..<end]), for: wc, type: writeType)
            off = end
            if off < pkt.count { Thread.sleep(forTimeInterval: 0.035) }
        }
        if sema.wait(timeout: .now() + timeout) == .timedOut {
            bleQueue.sync { _ = self.pending.removeValue(forKey: s) }
            return nil
        }
        return result
    }

    func parseAlarm(_ pkt: [UInt8]) -> [String: Any]? {
        guard pkt.count >= 17, pkt[8] == 0 else { return nil }
        let rec = Array(pkt[9..<(pkt.count - 8)])
        guard rec.count >= 24 else { return nil }
        lastAlarmRaw = Array(rec[0..<24])
        let isOpen = rec[8] == 1
        let hour = Int(rec[11])
        let minute = Int(rec[12])
        let rep = Int(rec[13])
        let vol = Int(rec[16])
        let bri = Int(rec[17])
        let cleared = (!isOpen && hour == 0 && minute == 0 && rep == 0 && rec[20] == 0 && rec[21] == 0 && rec[22] == 0 && rec[23] == 0)
        return [
            "isOpen": isOpen, "hour": hour, "minute": minute,
            "repeat": rep, "volume": vol, "brightness": bri,
            "cleared": cleared, "rawHex": bytesToHex(lastAlarmRaw)
        ]
    }

    func refreshAll() {
        DispatchQueue.global().async {
            var sn = "EW201B"
            if let info = self.sendCommand(cmd: 17, payload: []), info.count > 22, info[8] == 0 {
                let rawSN = info[9..<22].prefix { $0 != 0 }
                if let s = String(bytes: rawSN, encoding: .ascii), !s.isEmpty { sn = s }
            }
            if let ws = self.sendCommand(cmd: 81, payload: []), ws.count >= 13, ws[8] == 0 {
                self.emit("workStatus", [
                    "deviceSN": sn,
                    "lightOn": ws[10] == 1,
                    "brightness": ws[11] > 0 ? Int(ws[11]) : 50,
                    "lightMode": Int(ws[12])
                ])
            }
            if let ap = self.sendCommand(cmd: 23, payload: []), let alarm = self.parseAlarm(ap) {
                self.emit("alarm", alarm)
            }
        }
    }

    func setLight(on: Bool, mode: Int, brightness: Int) {
        DispatchQueue.global().async {
            let payload: [UInt8]
            if !on {
                payload = [0x00]
            } else {
                let bri = UInt8(max(1, min(100, brightness)))
                let m = UInt8(max(0, min(9, mode)))
                payload = [0x01, bri, m]
            }
            let rsp = self.sendCommand(cmd: 48, payload: payload)
            let ok = (rsp != nil && rsp!.count > 8 && rsp![8] == 0)
            self.emit("log", ["text": ok ? (on ? "灯光已切换 (模式 \(mode)，亮度 \(brightness)%)" : "已关灯") : "灯光指令未响应"])
        }
    }

    func setBrightness(_ brightness: Int) {
        DispatchQueue.global().async {
            let bri = UInt8(max(1, min(100, brightness)))
            let rsp = self.sendCommand(cmd: 48, payload: [0x02, bri])
            let ok = (rsp != nil && rsp!.count > 8 && rsp![8] == 0)
            self.emit("log", ["text": ok ? "亮度已调节为 \(brightness)%" : "亮度调节未响应"])
        }
    }

    func saveAlarm(isOpen: Bool, hour: Int, minute: Int, repeatMask: Int, volume: Int, brightness: Int, rawHex: String?) {
        DispatchQueue.global().async {
            var rec = (rawHex != nil && rawHex!.count == 48) ? hexToBytes(rawHex!) : self.lastAlarmRaw
            if rec.count < 24 { rec = self.lastAlarmRaw }
            rec[8] = isOpen ? 1 : 0
            if rec[10] == 0 { rec[10] = 5 }
            rec[11] = UInt8(max(0, min(23, hour)))
            rec[12] = UInt8(max(0, min(59, minute)))
            rec[13] = UInt8(repeatMask & 0x7f)
            if rec[14] == 0 { rec[14] = 3 }
            if rec[15] == 0 { rec[15] = 5 }
            rec[16] = UInt8(max(1, min(16, volume)))
            rec[17] = UInt8(max(0, min(100, brightness)))
            if rec[18] == 0 && rec[19] == 0 { rec[18] = 0x79; rec[19] = 0x65 }
            let ts = UInt32(Date().timeIntervalSince1970)
            rec[20] = UInt8((ts >> 24) & 0xff)
            rec[21] = UInt8((ts >> 16) & 0xff)
            rec[22] = UInt8((ts >> 8) & 0xff)
            rec[23] = UInt8(ts & 0xff)
            _ = self.sendCommand(cmd: 24, payload: rec)
            if let ap = self.sendCommand(cmd: 23, payload: []), let alarm = self.parseAlarm(ap) {
                self.emit("alarm", alarm)
                self.emit("log", ["text": String(format: "闹钟已保存：%02d:%02d (%@)", hour, minute, isOpen ? "开启" : "关闭")])
            }
        }
    }

    func syncTime(hour: Int?, minute: Int?) {
        DispatchQueue.global().async {
            var date = Date()
            if let h = hour, let m = minute {
                var comps = Calendar.current.dateComponents([.year, .month, .day, .second], from: date)
                comps.hour = max(0, min(23, h))
                comps.minute = max(0, min(59, m))
                comps.second = 0
                if let custom = Calendar.current.date(from: comps) { date = custom }
            }
            let ts = Int32(date.timeIntervalSince1970)
            let tz = Int32(TimeZone.current.secondsFromGMT(for: date))
            let pl: [UInt8] = [
                UInt8((ts >> 24) & 0xff), UInt8((ts >> 16) & 0xff), UInt8((ts >> 8) & 0xff), UInt8(ts & 0xff),
                UInt8((tz >> 24) & 0xff), UInt8((tz >> 16) & 0xff), UInt8((tz >> 8) & 0xff), UInt8(tz & 0xff),
                0, 0, 0, 0, 0
            ]
            let rsp = self.sendCommand(cmd: 22, payload: pl)
            let ok = (rsp != nil && rsp!.count > 8 && rsp![8] == 0)
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm"
            self.emit("log", ["text": ok ? "时间已同步为 \(fmt.string(from: date))" : "时间同步失败"])
        }
    }

    func musicControl(action: UInt8) {
        DispatchQueue.global().async {
            let rsp = self.sendCommand(cmd: 49, payload: [action])
            let ok = (rsp != nil && rsp!.count > 8 && rsp![8] == 0)
            self.emit("log", ["text": ok ? (action == 0 ? "已停止音乐" : "已暂停音乐") : "音乐指令未响应"])
        }
    }
}

let htmlUI = """
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8" />
<style>
  :root {
    --bg: #0f172a; --card: #1e293b; --border: #334155;
    --text: #f1f5f9; --muted: #94a3b8; --primary: #3b82f6;
    --danger: #ef4444; --success: #16a34a;
  }
  * { box-sizing: border-box; user-select: none; -webkit-user-select: none; }
  body {
    margin: 0; padding: 18px 18px 28px;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
    background: var(--bg); color: var(--text); font-size: 14px;
  }
  .card {
    background: var(--card); border: 1px solid var(--border);
    border-radius: 13px; padding: 16px; margin-bottom: 14px;
  }
  .card h2 {
    margin: 0 0 12px; font-size: 15px;
    display: flex; align-items: center; justify-content: space-between;
  }
  .row { display: flex; gap: 9px; flex-wrap: wrap; align-items: center; }
  .col { display: flex; flex-direction: column; gap: 10px; }
  .field { display: flex; align-items: center; justify-content: space-between; gap: 10px; }
  .field label { color: var(--muted); min-width: 78px; }
  button {
    border: none; border-radius: 8px; padding: 8px 13px;
    font-size: 13px; font-weight: 500; cursor: pointer;
    color: #fff; background: var(--primary);
  }
  button:hover { filter: brightness(1.08); }
  button.secondary { background: #475569; }
  button.danger { background: var(--danger); }
  button.success { background: var(--success); }
  .badge {
    padding: 3px 10px; border-radius: 999px; font-size: 12px; font-weight: 600;
    background: #334155; color: var(--muted);
  }
  .badge.connected { background: rgba(34,197,94,0.2); color: #4ade80; }
  .badge.on { background: rgba(245,158,11,0.22); color: #fbbf24; }
  input[type="time"] {
    background: #0f172a; color: var(--text); border: 1px solid var(--border);
    border-radius: 8px; padding: 6px 10px; font-size: 14px;
  }
  input[type="range"] { flex: 1; accent-color: var(--primary); }
  input[type="color"] {
    width: 42px; height: 32px; border: 1px solid var(--border);
    border-radius: 8px; background: transparent; padding: 2px; cursor: pointer;
  }
  .presets { display: flex; gap: 8px; flex-wrap: wrap; }
  .swatch {
    display: flex; flex-direction: column; align-items: center; gap: 4px;
    background: #0f172a; border: 1px solid var(--border); border-radius: 10px;
    padding: 7px 8px; cursor: pointer; min-width: 58px; font-size: 11px; color: var(--muted);
  }
  .swatch.active { border-color: var(--primary); color: var(--text); }
  .dot {
    width: 22px; height: 22px; border-radius: 50%;
    border: 1px solid rgba(255,255,255,0.28);
  }
  .days { display: flex; gap: 6px; flex-wrap: wrap; }
  .day-btn {
    padding: 5px 9px; font-size: 12px; border-radius: 7px;
    background: #0f172a; border: 1px solid var(--border); color: var(--muted);
  }
  .day-btn.active { background: var(--primary); border-color: var(--primary); color: #fff; }
  .val { min-width: 40px; text-align: right; font-variant-numeric: tabular-nums; }
  pre {
    background: #020617; border: 1px solid var(--border); border-radius: 9px;
    padding: 10px; font-size: 12px; color: #cbd5e1; height: 110px;
    overflow: auto; margin: 0; user-select: text; -webkit-user-select: text;
  }
</style>
</head>
<body>
  <div class="card">
    <h2>
      <span>设备连接</span>
      <span id="statusBadge" class="badge">初始化中...</span>
    </h2>
    <div class="row">
      <button onclick="send('refresh')">刷新状态</button>
      <button class="secondary" onclick="send('reconnect')">重新连接蓝牙</button>
      <button class="success" onclick="send('syncTime')">一键同步电脑时间</button>
      <button class="secondary" onclick="send('music', {action: 0})">停止音乐</button>
      <span id="lightInfo" style="font-size:12px;color:var(--muted);"></span>
    </div>
    <div class="row" style="margin-top:10px;">
      <span style="font-size:13px;color:var(--muted);">自定义时间：</span>
      <input id="customTime" type="time" value="12:00" />
      <button class="secondary" onclick="syncCustomTime()">写入自定义时间</button>
    </div>
  </div>

  <div class="card">
    <h2>
      <span>灯光调节（实测 10 种内置光效）</span>
      <div class="row">
        <button class="success" onclick="pickMode(0)">开暖白光</button>
        <button class="secondary" onclick="send('light', {on:false})">关灯</button>
      </div>
    </h2>
    <div class="col">
      <div class="field">
        <label>亮度</label>
        <input id="bri" type="range" min="1" max="100" value="50" oninput="onBriInput()" onchange="onBriChange()" />
        <span id="briVal" class="val">50%</span>
      </div>
      <div class="presets" id="modePresets">
        <button class="swatch" data-mode="0" onclick="pickMode(0)"><span class="dot" style="background:#fff3d1;"></span>暖白</button>
        <button class="swatch" data-mode="1" onclick="pickMode(1)"><span class="dot" style="background:#e0f2fe;"></span>冷白</button>
        <button class="swatch" data-mode="2" onclick="pickMode(2)"><span class="dot" style="background:#ef4444;"></span>红光</button>
        <button class="swatch" data-mode="3" onclick="pickMode(3)"><span class="dot" style="background:#f97316;"></span>橙光</button>
        <button class="swatch" data-mode="4" onclick="pickMode(4)"><span class="dot" style="background:#fde047;"></span>暖黄</button>
        <button class="swatch" data-mode="5" onclick="pickMode(5)"><span class="dot" style="background:#22c55e;"></span>绿光</button>
        <button class="swatch" data-mode="6" onclick="pickMode(6)"><span class="dot" style="background:#22d3ee;"></span>青光</button>
        <button class="swatch" data-mode="7" onclick="pickMode(7)"><span class="dot" style="background:#3b82f6;"></span>蓝光</button>
        <button class="swatch" data-mode="8" onclick="pickMode(8)"><span class="dot" style="background:#a855f7;"></span>紫光</button>
        <button class="swatch" data-mode="9" onclick="pickMode(9)"><span class="dot" style="background:conic-gradient(#ef4444,#f59e0b,#22c55e,#3b82f6,#a855f7,#ef4444);"></span>七彩流光</button>
      </div>
    </div>
  </div>

  <div class="card">
    <h2>
      <span>闹钟设置</span>
      <span id="alarmBadge" class="badge">等待读取</span>
    </h2>
    <div class="col">
      <div class="field">
        <label>时间</label>
        <input id="alarmTime" type="time" value="08:00" />
        <label style="min-width:auto;display:flex;align-items:center;gap:6px;cursor:pointer;">
          <input id="alarmOpen" type="checkbox" />
          <span style="color:var(--text);">开启闹钟</span>
        </label>
      </div>
      <div class="field">
        <label>重复</label>
        <div class="days">
          <button class="day-btn" data-bit="0" onclick="this.classList.toggle('active')">周一</button>
          <button class="day-btn" data-bit="1" onclick="this.classList.toggle('active')">周二</button>
          <button class="day-btn" data-bit="2" onclick="this.classList.toggle('active')">周三</button>
          <button class="day-btn" data-bit="3" onclick="this.classList.toggle('active')">周四</button>
          <button class="day-btn" data-bit="4" onclick="this.classList.toggle('active')">周五</button>
          <button class="day-btn" data-bit="5" onclick="this.classList.toggle('active')">周六</button>
          <button class="day-btn" data-bit="6" onclick="this.classList.toggle('active')">周日</button>
        </div>
      </div>
      <div class="field">
        <label>闹钟音量</label>
        <input id="alarmVol" type="range" min="1" max="16" value="6" oninput="document.getElementById('alarmVolVal').textContent=this.value" />
        <span id="alarmVolVal" class="val">6</span>
      </div>
      <div class="field">
        <label>唤醒亮度</label>
        <input id="alarmBri" type="range" min="0" max="100" value="100" oninput="document.getElementById('alarmBriVal').textContent=this.value+'%'" />
        <span id="alarmBriVal" class="val">100%</span>
      </div>
      <div class="row" style="margin-top:4px;">
        <button onclick="saveAlarm(null)">保存闹钟</button>
        <button class="danger" onclick="saveAlarm(false)">一键关闭闹钟</button>
      </div>
    </div>
  </div>

  <div class="card">
    <h2><span>状态日志</span><button class="secondary" style="padding:3px 9px;font-size:12px;" onclick="document.getElementById('log').textContent=''">清空</button></h2>
    <pre id="log"></pre>
  </div>

<script>
  let currentMode = 0;
  let lastRawHex = '';
  const $ = id => document.getElementById(id);

  function addLog(t) {
    const ts = new Date().toLocaleTimeString();
    $('log').textContent += `[${ts}] ${t}\\n`;
    $('log').scrollTop = $('log').scrollHeight;
  }

  function send(cmd, payload = {}) {
    window.webkit.messageHandlers.ble.postMessage({ cmd, ...payload });
  }

  function highlightMode(m) {
    currentMode = m;
    document.querySelectorAll('#modePresets .swatch').forEach(b => {
      b.classList.toggle('active', Number(b.dataset.mode) === m);
    });
  }

  function pickMode(m) {
    highlightMode(m);
    send('light', { on: true, mode: m, brightness: Number($('bri').value) });
  }

  function onBriInput() { $('briVal').textContent = $('bri').value + '%'; }
  function onBriChange() { send('brightness', { brightness: Number($('bri').value) }); }

  function syncCustomTime() {
    const [hour, minute] = $('customTime').value.split(':').map(Number);
    send('syncTime', { hour, minute });
  }

  function saveAlarm(forceOpen) {
    const [hour, minute] = $('alarmTime').value.split(':').map(Number);
    let rep = 0;
    document.querySelectorAll('.day-btn.active').forEach(b => rep |= (1 << Number(b.dataset.bit)));
    send('saveAlarm', {
      isOpen: forceOpen !== null ? forceOpen : $('alarmOpen').checked,
      hour, minute, repeat: rep,
      volume: Number($('alarmVol').value),
      brightness: Number($('alarmBri').value),
      rawHex: lastRawHex
    });
  }

  window.onNativeEvent = function(event, data) {
    if (event === 'status') {
      $('statusBadge').textContent = data.message;
      $('statusBadge').className = 'badge' + (data.connected ? ' connected' : '');
      addLog(data.message);
    } else if (event === 'workStatus') {
      $('lightInfo').textContent = `灯光：${data.lightOn ? '开启' : '关闭'} · 亮度 ${data.brightness}%`;
      $('bri').value = data.brightness || 50;
      $('briVal').textContent = (data.brightness || 50) + '%';
      highlightMode(data.lightMode ?? 0);
    } else if (event === 'alarm') {
      lastRawHex = data.rawHex || '';
      const hh = String(data.hour).padStart(2,'0'), mm = String(data.minute).padStart(2,'0');
      $('alarmTime').value = `${hh}:${mm}`;
      $('alarmOpen').checked = !!data.isOpen;
      document.querySelectorAll('.day-btn').forEach(b => b.classList.toggle('active', !!(data.repeat & (1 << Number(b.dataset.bit)))));
      $('alarmVol').value = Math.max(1, Math.min(16, data.volume || 6));
      $('alarmVolVal').textContent = $('alarmVol').value;
      $('alarmBri').value = Math.max(0, Math.min(100, data.brightness ?? 100));
      $('alarmBriVal').textContent = $('alarmBri').value + '%';
      if (data.cleared) {
        $('alarmBadge').textContent = '无闹钟';
        $('alarmBadge').className = 'badge';
      } else {
        $('alarmBadge').textContent = data.isOpen ? `已开启 (${hh}:${mm})` : `已关闭 (${hh}:${mm})`;
        $('alarmBadge').className = 'badge' + (data.isOpen ? ' on' : '');
      }
    } else if (event === 'log') {
      addLog(data.text);
    }
  };
</script>
</body>
</html>
"""

class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    var window: NSWindow!
    var webView: WKWebView!
    var ble: BLEBridge!
    var webLoaded = false
    var pendingEvents: [(String, [String: Any])] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "ble")

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Sleepace EW201B 控制器"
        window.appearance = NSAppearance(named: .darkAqua)
        window.center()

        webView = WKWebView(frame: window.contentView!.bounds, configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        window.contentView?.addSubview(webView)
        webView.loadHTMLString(htmlUI, baseURL: nil)

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        ble = BLEBridge()
        ble.onEvent = { [weak self] event, data in
            guard let self = self else { return }
            if !self.webLoaded {
                self.pendingEvents.append((event, data))
                return
            }
            self.dispatchToWeb(event, data)
        }
    }

    func dispatchToWeb(_ event: String, _ data: [String: Any]) {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: data),
              let jsonStr = String(data: jsonData, encoding: .utf8) else { return }
        self.webView.evaluateJavaScript("window.onNativeEvent('\(event)', \(jsonStr));", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webLoaded = true
        for (ev, data) in pendingEvents {
            dispatchToWeb(ev, data)
        }
        pendingEvents.removeAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else { return }
        switch cmd {
        case "refresh": ble.refreshAll()
        case "reconnect": ble.reconnect()
        case "light":
            ble.setLight(
                on: body["on"] as? Bool ?? false,
                mode: body["mode"] as? Int ?? 0,
                brightness: body["brightness"] as? Int ?? 50
            )
        case "brightness":
            ble.setBrightness(body["brightness"] as? Int ?? 50)
        case "saveAlarm":
            ble.saveAlarm(
                isOpen: body["isOpen"] as? Bool ?? false,
                hour: body["hour"] as? Int ?? 8,
                minute: body["minute"] as? Int ?? 0,
                repeatMask: body["repeat"] as? Int ?? 0x7f,
                volume: body["volume"] as? Int ?? 6,
                brightness: body["brightness"] as? Int ?? 100,
                rawHex: body["rawHex"] as? String
            )
        case "syncTime":
            ble.syncTime(hour: body["hour"] as? Int, minute: body["minute"] as? Int)
        case "music":
            ble.musicControl(action: UInt8(body["action"] as? Int ?? 0))
        default: break
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
