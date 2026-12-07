# SonyFastConnect iOS (Step 2 Prototype Scaffold)

This directory contains the Step 2 minimal iOS prototype scaffold for **Sony A7M5 (`ILCE-7M5`)**, designed directly from the Step 1 real-hardware verification findings (firmware `2.00`).

## Key Hardware Findings Reflected Here

1. **Mandatory SSH Access Authentication**: On A7M5 Wi-Fi Remote Shoot, plaintext TCP `15740` is closed and SSH port `22` is mandatory.
2. **Forwarding Target**: The SSH `direct-tcpip` channel must target `localhost:15740` (not `127.0.0.1:15740`, which A7M5 rejects with `administratively prohibited`).
3. **Verified Operations**: `GetDeviceInfo`, Sony SDIO Handshake (`0x9201`/`0x9202`, protocol version `300`), Content List (`0x923B`/`0x923C`), JPEG Download (`0x923D`), and single shutter (`0x9207` S1/S2).

## Required iOS Capabilities & Info.plist Keys

When creating the Xcode App target wrapping `Sources/SonyFastConnectApp`:

- `NSLocalNetworkUsageDescription`: Explain local network access to communicate with your Sony camera over Wi-Fi.
- `NSPhotoLibraryAddUsageDescription`: Explain saving downloaded JPEG originals into the Photos library via PhotoKit.
- Optional (for future Wi-Fi join flow): `com.apple.developer.networking.HotspotConfiguration` entitlement.

## Next Steps on macOS / Xcode

1. Open `Package.swift` in Xcode 16+ (targeting iOS 18+).
2. Wire an iOS-compatible SSH library (e.g., `swift-nio-ssh` / `Citadel`) into `SSHTunnelProviding` to forward `localhost:15740` over port `22`.
3. Implement `PTPIPSessionProviding` over the forwarded stream and run `IOS-01` validation on iPhone 14 Pro Max (iOS 18.7.7).
