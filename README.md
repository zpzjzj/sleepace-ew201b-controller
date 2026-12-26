# Sleepace EW201B Local Bluetooth Controller

A lightweight, cloud-free local controller for the **Sleepace EW201B** (Wake Up Light / `devType = 29`, `EW1B*`) on macOS — built because the original Sleepace mobile app has been removed from most app stores.

## Features
- **Zero-popup native macOS Bluetooth**: Connects automatically via `CoreBluetooth` (`SleepaceBLE.app`), even when macOS already holds a BLE connection to `EW201B BLE`.
- **Web Control Panel** (`http://localhost:8766`, works in Chrome, Safari, Edge):
  - **Light Control**: Warm white / RGB color picker / 7 quick presets / 1–100% brightness slider / off.
  - **Alarm Management**: Read current alarm, toggle on/off, edit time (HH:MM), weekday repeat mask, alarm volume (1–16), wake-up brightness (0–100%), or clear alarm.

## Protocol Notes (Reverse-Engineered for EW201B, `devType = 29`)
- **BLE Services / Characteristics**:
  - Notify: Service `0xFFE0`, Char `0xFFE4`
  - Write (without response, 20-byte chunks): Service `0xFFE5`, Char `0xFFE9`
- **Packet Frame (Big-Endian)**:
  `[0x00, headType, 0x01, 0x00, seq, devTypeHi, devTypeLo, cmd, ...payload, CRC32(4B), 0x24 0x5F 0x40 0x2D ("$_@-")]`
- **Verified EW201B Commands**:
  - `0x11` (17): Device Info
  - `0x16` (22): Delete / Clear Alarm
  - `0x17` (23): Get Alarm (24-byte alarm struct)
  - `0x18` (24): Set / Update Alarm (24-byte alarm struct)
  - `0x21` (33): Night Light Config
  - `0x30` (48): Light Control (`[0x00]` off; `[0x01, bri, 0x00, 0xFF, 0xFF, 0xFF, 0x64]` warm white; `[0x01, bri, 0x01, R, G, B, 0x00]` color)
  - `0x31` (49): Music Control
  - `0x32` (50): Scene Control
  - `0x51` (81): Work Status Query / Push

## Hardware Button Reference (EW201B)
- **Top touch area**: Short press to toggle light; long press to switch light mode or stop a ringing alarm.
- **Bottom buttons (left to right)**: Clock/Time button (set time), Alarm button, Bluetooth button, `+` button, `-` button.

## Official References
- Sleepace Official GitHub SDKs (reference for framing & UUIDs): https://github.com/sleepacesource
- Official Sleepace Support / User Guides: https://www.sleepace.com/

## Quick Start (macOS)
1. Compile & sign the native BLE helper once:
   ```zsh
   mkdir -p SleepaceBLE.app/Contents/MacOS
   swiftc SleepaceBLE.swift -o SleepaceBLE.app/Contents/MacOS/SleepaceBLE -framework CoreBluetooth -framework Foundation
   codesign --force --sign - SleepaceBLE.app
   ```
2. Start the local server & open the panel (or double-click `启动控制面板.command`):
   ```zsh
   python3 server.py
   open http://localhost:8766
   ```
3. On first run, allow macOS Bluetooth permission for `SleepaceBLE`.
