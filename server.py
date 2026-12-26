#!/usr/bin/env python3
import http.server
import json
import os
import re
import socket
import struct
import subprocess
import threading
import time
from socketserver import ThreadingMixIn

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
CMD_PATH = os.path.join(BASE_DIR, "cmd.txt")
LOG_PATH = os.path.join(BASE_DIR, "ble.log")
APP_PATH = os.path.join(BASE_DIR, "SleepaceBLE.app")
PORT = 8766

ble_lock = threading.Lock()
last_alarm_raw = bytes([
    0,0,0,0,0,0,0,0,  # alarmID
    0,                # isOpen
    0,5,              # flags
    8,0,              # hour, min
    0x7f,             # repeat
    3,5,              # snoozeCount, snoozeLen
    6,100,            # volume, brightness
    0x79,0x65,        # musicID
    0x5d,0x7e,0x62,0x41
])

RX_RE = re.compile(r"RX \(headType=(\d+), cmd=(\d+), seq=(\d+), devType=(\d+), rsp=(\d+), len=(\d+)\): ([0-9a-f ]+)")


def run_ble_commands(lines):
    with ble_lock:
        with open(CMD_PATH, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
        subprocess.run(["open", "-W", "-n", APP_PATH], timeout=25, check=False)
        log_text = ""
        if os.path.exists(LOG_PATH):
            with open(LOG_PATH, "r", encoding="utf-8", errors="replace") as f:
                log_text = f.read()
        packets = []
        for m in RX_RE.finditer(log_text):
            packets.append({
                "headType": int(m.group(1)),
                "cmd": int(m.group(2)),
                "seq": int(m.group(3)),
                "devType": int(m.group(4)),
                "rsp": int(m.group(5)),
                "len": int(m.group(6)),
                "bytes": bytes.fromhex(m.group(7)),
            })
        connected = "Connected! Discovering services..." in log_text
        return connected, packets, log_text


def parse_alarm(pkt_bytes):
    global last_alarm_raw
    if len(pkt_bytes) < 17 or pkt_bytes[8] != 0:
        return None
    rec = pkt_bytes[9:-8]
    if len(rec) < 24:
        return None
    last_alarm_raw = rec[:24]
    is_open = rec[8] == 1
    hour = rec[11]
    minute = rec[12]
    repeat = rec[13]
    volume = rec[16]
    brightness = rec[17]
    cleared = (not is_open and hour == 0 and minute == 0 and repeat == 0 and rec[20:24] == b"\x00\x00\x00\x00")
    return {
        "isOpen": is_open,
        "hour": hour,
        "minute": minute,
        "repeat": repeat,
        "volume": volume,
        "brightness": brightness,
        "cleared": cleared,
        "rawHex": rec[:24].hex(),
    }


def parse_status(packets):
    info = {"connected": True, "lightOn": False, "brightness": 50, "lightMode": 0, "alarm": None}
    for p in packets:
        b = p["bytes"]
        if p["cmd"] == 17 and p["rsp"] == 0 and len(b) > 22:
            sn = b[9:22].split(b"\x00")[0].decode("ascii", "ignore")
            info["deviceSN"] = sn
            info["devType"] = p["devType"]
        elif p["cmd"] == 81 and p["rsp"] == 0 and len(b) >= 13:
            # headType=3 response has rsp at [8], lightOn at [10], bri at [11], mode at [12]
            if p["headType"] == 3:
                info["lightOn"] = b[10] == 1
                info["brightness"] = b[11] if b[11] > 0 else 50
                info["lightMode"] = b[12]
            else:
                info["lightOn"] = b[9] == 1
                info["brightness"] = b[10] if b[10] > 0 else 50
                info["lightMode"] = b[11]
        elif p["cmd"] == 23 and p["rsp"] == 0:
            info["alarm"] = parse_alarm(b)
    return info


class DualStackServer(ThreadingMixIn, http.server.HTTPServer):
    address_family = socket.AF_INET6
    daemon_threads = True

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=BASE_DIR, **kwargs)

    def log_message(self, fmt, *args):
        pass

    def send_json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def read_json(self):
        n = int(self.headers.get("Content-Length", "0"))
        return json.loads(self.rfile.read(n).decode("utf-8")) if n > 0 else {}

    def do_GET(self):
        if self.path == "/api/status":
            try:
                ok, pkts, raw_log = run_ble_commands(["raw 81 - 0", "raw 23 - 0"])
                if not ok:
                    self.send_json({"ok": False, "error": "未找到或无法连接 EW201B 蓝牙设备", "log": raw_log}, 500)
                    return
                st = parse_status(pkts)
                st["ok"] = True
                st["log"] = raw_log
                self.send_json(st)
            except Exception as e:
                self.send_json({"ok": False, "error": str(e)}, 500)
            return
        super().do_GET()

    def do_POST(self):
        try:
            data = self.read_json()
            if self.path == "/api/light":
                if not data.get("on", False):
                    ok, pkts, raw_log = run_ble_commands(["raw 48 00 0"])
                else:
                    bri = max(1, min(100, int(data.get("brightness", 50))))
                    if data.get("mode") == "color":
                        r = max(0, min(255, int(data.get("r", 255))))
                        g = max(0, min(255, int(data.get("g", 100))))
                        b = max(0, min(255, int(data.get("b", 30))))
                        pl = bytes([0x01, bri, 0x01, r, g, b, 0x00]).hex()
                    else:
                        pl = bytes([0x01, bri, 0x00, 0xff, 0xff, 0xff, 100]).hex()
                    ok, pkts, raw_log = run_ble_commands([f"raw 48 {pl} 0"])
                rsp_ok = any(p["cmd"] == 48 and p["rsp"] == 0 for p in pkts)
                self.send_json({"ok": ok and rsp_ok, "log": raw_log})
                return

            if self.path == "/api/alarm":
                raw_hex = data.get("rawHex")
                rec = bytearray(bytes.fromhex(raw_hex) if raw_hex and len(raw_hex) == 48 else last_alarm_raw)
                rec[8] = 1 if data.get("isOpen") else 0
                if rec[10] == 0:
                    rec[10] = 5
                rec[11] = max(0, min(23, int(data.get("hour", 8))))
                rec[12] = max(0, min(59, int(data.get("minute", 0))))
                rec[13] = int(data.get("repeat", 0x7f)) & 0x7f
                if rec[14] == 0:
                    rec[14] = 3
                if rec[15] == 0:
                    rec[15] = 5
                rec[16] = max(1, min(16, int(data.get("volume", 6))))
                rec[17] = max(0, min(100, int(data.get("brightness", 100))))
                if rec[18] == 0 and rec[19] == 0:
                    rec[18], rec[19] = 0x79, 0x65
                ts = int(time.time())
                rec[20:24] = struct.pack(">I", ts)
                ok, pkts, raw_log = run_ble_commands([f"raw 24 {rec.hex()} 0", "raw 23 - 0"])
                st = parse_status(pkts)
                self.send_json({"ok": ok and st.get("alarm") is not None, "alarm": st.get("alarm"), "log": raw_log})
                return

            if self.path == "/api/alarm/delete":
                ok, pkts, raw_log = run_ble_commands([f"raw 22 {last_alarm_raw.hex()} 0", "raw 23 - 0"])
                st = parse_status(pkts)
                self.send_json({"ok": ok, "alarm": st.get("alarm"), "log": raw_log})
                return

            if self.path == "/api/time-sync":
                ts = int(time.time())
                tz = -time.timezone
                pl = struct.pack(">iiBi", ts, tz, 0, 0).hex()
                ok, pkts, raw_log = run_ble_commands([f"raw 16 {pl} 0"])
                rsp_ok = any(p["cmd"] == 16 and p["rsp"] == 0 for p in pkts)
                self.send_json({"ok": rsp_ok, "log": raw_log})
                return

            self.send_json({"ok": False, "error": "Not found"}, 404)
        except Exception as e:
            self.send_json({"ok": False, "error": str(e)}, 500)


if __name__ == "__main__":
    srv = DualStackServer(("::", PORT), Handler)
    print(f"Sleepace EW201B server listening on http://localhost:{PORT}", flush=True)
    srv.serve_forever()
