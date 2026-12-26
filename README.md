# Sleepace EW201B Local Bluetooth Controller

A lightweight, cloud-free local controller for the **Sleepace EW201B** (Wake Up Light / `devType = 29`, `EW1B*`) on macOS — built because the original Sleepace mobile app has been removed from most app stores.

## Features
- **Standalone macOS Desktop App (`Sleepace EW201B.app`)**:
  - Native macOS window + persistent `CoreBluetooth` connection (zero browser/Python needed, auto-connects even when macOS already holds a BLE connection to `EW201B BLE`).
  - **Light Control**: All 10 official built-in modes (`0` Warm White, `1` Cool White, `2` Red, `3` Orange, `4` Warm Yellow, `5` Green, `6` Cyan, `7` Blue, `8` Purple, `9` Stream Light / Rainbow Cycle) + smooth 1–100% brightness slider (`action = 2`) + off.
  - **Time Sync**: One-click sync to current computer time or set custom HH:MM (`cmd = 0x16`).
  - **Alarm Management**: Read current alarm, toggle on/off, edit time (HH:MM), weekday repeat mask, alarm volume (1–16), and wake-up brightness (0–100%).
  - **Music Control**: Stop playback (`cmd = 0x31`).
- **Web Control Panel** (`server.py` + `index.html`, `http://localhost:8766`): Alternative browser interface backed by native macOS Bluetooth.

## Protocol Notes (EW201B, `devType = 29`)
- **BLE Services / Characteristics**:
  - Notify: Service `0xFFE0`, Char `0xFFE4`
  - Write (without response, 20-byte chunks): Service `0xFFE5`, Char `0xFFE9`
- **Packet Frame (Big-Endian)**:
  `[0x00, headType, 0x01, 0x00, seq, devTypeHi, devTypeLo, cmd, ...payload, CRC32(4B), 0x24 0x5F 0x40 0x2D ("$_@-")]`
- **Verified EW201B Commands**:
  - `0x11` (17): Device Info
  - `0x16` (22): Time Sync (`int32 unixTimestamp`, `int32 tzOffsetSec`, `uint8 0`, `int32 0`)
  - `0x17` (23): Get Alarm (24-byte alarm struct)
  - `0x18` (24): Set / Update Alarm (24-byte alarm struct)
  - `0x21` (33): Night Light Config
  - `0x30` (48): Light Control (`[0x00]` off; `[0x01, brightness(1..100), colorCode(0..9)]` open/mode; `[0x02, brightness(1..100)]` brightness)
  - `0x31` (49): Music Control (`[0x00]` stop)
  - `0x32` (50): Scene Control
  - `0x51` (81): Work Status Query / Push

## Hardware Button Reference (EW201B)
- **Top touch area**: Short press to toggle light; long press to switch light mode or stop a ringing alarm.
- **Bottom buttons (left to right)**: Clock/Time button, Alarm button, Bluetooth button, `+` button, `-` button.

## Official References
- Sleepace Official GitHub SDKs: https://github.com/sleepacesource
- Official Sleepace Support: https://www.sleepace.com/

## Build Standalone Desktop App (macOS)
```zsh
mkdir -p "Sleepace EW201B.app/Contents/MacOS"
swiftc DesktopApp.swift -o "Sleepace EW201B.app/Contents/MacOS/SleepaceEW201B" -framework Cocoa -framework WebKit -framework CoreBluetooth
codesign --force --sign - "Sleepace EW201B.app"
open "Sleepace EW201B.app"
```
On first launch, allow macOS Bluetooth permission for `Sleepace EW201B`. You can drag `Sleepace EW201B.app` into `/Applications`.
