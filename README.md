<div align="center">
  <img src="https://raw.githubusercontent.com/OsmiumRemote/Osmium/master/assets/osmium_logo.svg" alt="Osmium Plus Logo" width="128" />
  <h1><a href="https://github.com/Solitudeit/Osmium-Plus">Osmium Plus</a></h1>
</div>

![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11%20%7C%20Android%20%7C%20Web-brightgreen)
![License](https://img.shields.io/badge/License-MIT-orange)
![Stars](https://img.shields.io/github/stars/Solitudeit/Osmium-Plus?style=flat&color=yellow)
![Downloads](https://img.shields.io/github/downloads/Solitudeit/Osmium-Plus/total?style=flat&color=blue)

### Supports 4K, up to 240FPS, HDR, and P2P direct connection! An open-source, permanently free low-latency remote desktop assistance and game streaming software

**If you find this project helpful, please consider giving it a Star to support ongoing development.**

- [Web Client](https://web.osmiumremote.org) - [OsmiumWeb Repository](https://github.com/OsmiumRemote/OsmiumWeb) - [OsmiumServer](https://github.com/OsmiumRemote/OsmiumServer)

- [简体中文](./README-CN.md)
- [Linux x86_64 and ARM64 builds](./linux/README.md)

---

### Before opening an issue, please verify that you are on the latest version and attach the appropriate labels.

## Main Features

- High-FPS Streaming: 4K+ and up to 240 FPS with H.264/HEVC/AV1 encoding & decoding, HDR, and YUV 4:4:4 color mode
- Bidirectional Audio: Host system audio streaming, client microphone passthrough, and virtual audio switching
- Gamepad & Input: Built-in controller support and custom key mapping, host/virtual/smart mouse modes, multi-touch, and optional virtual peripheral drivers
- Remote Assistance: Multi-monitor switching, Privacy Screen, bidirectional clipboard sync, and resumable full-disk file transfer (available both headless from Device Detail and in-session)
- Unattended & Power Control: Out-of-the-box system service auto-start & tray residency, headless TCP/UDP port forwarding, Wake-on-LAN, remote shutdown/restart/sleep/lock, Quick Launch, and Ctrl+Alt+Del / Task Manager shortcuts
- Multi-Platform: Windows 10/11 host & client, Android mobile client, and zero-install Web client
- Connectivity: P2P direct connection first across LAN, IPv6, and WAN, with automatic relay fallback on restricted networks
- Account & Security: End-to-end encrypted sessions, two-factor authentication, OAuth, QR login, revocable login keys, and multi-device management

## Built With

- The Windows desktop client uses .NET 10 LTS and WinUI 3
- Native Engine: C++, Direct3D 11 / DXGI, FFmpeg, Opus, SDL3
- Android Mobile: Flutter, C++, MediaCodec
- Harmony NEXT Client: ArkTS,ArkUI
- Web Client: WebRTC, WebCodecs, AudioWorklet

## How to Use

- Download and install the latest release from [Releases](https://github.com/Solitudeit/Osmium-Plus/releases) on your host and client devices, or open the [Web Client](https://web.osmiumremote.org) directly
- Sign in on the **Account** page with email, OAuth, QR code, or a login key to sync your device list, or enable remote access on the host
- Select an online host from your device list or enter its Device ID to connect
- Adjust resolution, frame rate, codec, mouse mode, audio, or privacy screen from the in-session control bar

### Headless File Transfer & TCP/UDP Port Forwarding (Windows & Android)

Open **File Transfer** or **Port Forwarding** directly from a device's detail page without launching a remote desktop video stream, or open them from the in-session control sidebar while viewing the remote screen.

- **File Transfer**: Pure transfer tool (no remote delete/rename) supporting same-account full-disk read-only browsing, multi-file & folder upload/download, `.part` resumable transfers, and Cloud Relay fallback. Received files default to `<InstallDir>\Download` on Windows and `/sdcard/Download/Osmium Plus/` on Android.
- **TCP/UDP Port Forwarding**: Same-account unattended auto-approval for host loopback and LAN targets, supporting `127.0.0.1` local bindings or `0.0.0.0` LAN sharing (automatically stopped on Wi-Fi/network changes for safety), with Android foreground service keep-alive.

### Remote shell assistance

In an encrypted session on the Windows controller, open the control center and choose **Shell assistance** under Tools. The Windows, macOS, or Linux host must have its OpenSSH service listening locally on TCP port 22. After the host approves the request, sign in with the host's SSH username and password or private key. Verify the host fingerprint on the first connection.

Use `Ctrl+Shift+C` to copy and `Ctrl+Shift+V` to paste. The terminal sends `Ctrl+C` to the remote shell and supports resizing and full-screen terminal programs. A separate passphrase protects saved credentials. Signed-in users can sync up to 100 encrypted entries. If you forget the passphrase, delete the entry in **Settings → Shell credentials** and save it again.

## Notes

- Windows releases include the .NET 10 runtime. Building the Windows client from source requires the .NET 10 SDK. See the [build instructions](./.github/CONTRIBUTING.md#getting-started).
- Windows 10 2004+ or Windows 11 x64 is required; a GPU with hardware encode/decode is recommended for 4K and high frame rates
- Installing optional virtual peripheral drivers or configuring unattended system-service auto-start requires **administrator privileges**
- **Privacy Screen**, **Quick Launch**, and **Remote Power / Wake-on-LAN** require host-side permissions enabled in Settings; Wake-on-LAN also requires BIOS and NIC support
- **Do not report security vulnerabilities through public issues** — see [SECURITY.md](./SECURITY.md); for general help, see [SUPPORT.md](./SUPPORT.md)

## Supported Languages

![English](https://img.shields.io/badge/English-en--US-informational)
![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-zh--CN-informational)

## License & Upstream Attribution

**Osmium Plus** is a fork and derivative work based on [OsmiumRemote/Osmium](https://github.com/OsmiumRemote/Osmium) (`Copyright (c) 2026 Dev. CodeCubist`), licensed under the [MIT License](./LICENSE).

## Contributors

<a href="https://github.com/Solitudeit/Osmium-Plus/graphs/contributors"><img src="https://contrib.rocks/image?repo=Solitudeit/Osmium-Plus" /></a>
