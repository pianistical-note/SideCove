# SideCove Architecture & Technology Evaluation

This document captures the technical analysis of existing iOS sideloading signers, app containers, and JIT enablers, and defines the recommended technology stack and modular architecture for **SideCove**.

---

## 1. Executive Summary

Modern non-jailbroken iOS sideloading (iOS 17.4–27+) has converged around four foundational shifts:

1. **Direct `idevice` + `RPPairing` replaces fragile OTA servers:** Public loopback SSL certificates (`localhost.direct`, `backloop.dev`) are repeatedly revoked, breaking local `itms-services://` installations. Communicating directly with iOS over a local loopback VPN using **RemotePairing (`RPPairing`)**, **Remote Service Discovery (RSD)**, **AFC (`PublicStaging`)**, and **`installation_proxy`** works offline and avoids SSL/ATS failures.
2. **Native on-device Anisette replaces remote servers & emulation:** Clean-room C++20 implementations of Apple's Mac ADI algorithm (`apple-auth`, MIT) compile natively to iOS ARM64, eliminating external Anisette server outages and Unicorn CPU emulation overhead.
3. **iOS 26/27 Trusted Execution Monitor (TXM) changes both Containers and JIT:**
   - **Containers:** Legacy JIT-based library-validation bypasses no longer work on iOS 26+. Guest Mach-O binaries and tweaks must be **re-signed on-device (JIT-less mode)** using the host app's signing certificate.
   - **JIT:** Classic `debugserver` attach/detach (`CS_DEBUGGED`) fails with `SIGBUS` on TXM devices. JIT now requires a **debugger-blessed page allocation loop via JS breakpoint-RPC** (`universal.js`) paired with dual-mapped (`RX` + `vm_remap` `RW`) code caches.
4. **Free vs. Paid Entitlement Separation:** Embedding a native `PacketTunnelProvider` VPN or container app extensions requires specific provisioning entitlements unavailable to free Apple IDs. Supporting **modular build variants** (Standard, `+VPN`, `+Containers`, `+Containers+VPN`) ensures broad compatibility across both free and paid accounts.

---

## 2. Ecosystem Analysis

### 2.1 Signers & App Managers

#### SideStore (`SideStore/SideStore`)
- **License:** GPL-3.0 *(core signing dependencies `CodeSignKit`, `GSACryptoKit`, and `AnisetteKit` are AGPL-3.0)*.
- **Architecture:** Native Swift app rewritten around Swift Concurrency (v0.6.4+), forked originally from AltStore.
- **Signing & Apple Auth (`SideStore/SideSign`):**
  - Pure Swift, OpenSSL-free stack for 2048-bit RSA key & PKCS#10 CSR generation, `.p12` parsing, CMS/PKCS#7 signatures, entitlement rewriting (`application-identifier`, `team-identifier`, `keychain-access-groups`), and recursive extension/framework signing.
  - Apple ID login via `GSACryptoKit` (SRP-6a / GrandSlam Authentication) + `RemoteAnisette` (v3 servers) or `AnisetteKit` (Unicorn Engine ELF64 emulation).
  - High-speed streaming ZIP/IPA engine backed by `libdeflate` (MIT).
- **Device Transport:** `SideStore/minimuxer` (Swift gateway) + `jkcoxson/idevice` (Rust) + `em_proxy` over an external local loopback VPN (`LocalDevVPN` / `Clash Mi`), supporting both legacy Lockdown and modern `RPPairing` tunnels.
- **Strengths & Gaps:** Proven free/paid Apple ID lifecycle and 7-day auto-refresh, but lacks built-in `.p12` certificate management, `.deb`/`.dylib` tweak injection, and OCSP revocation checks; pulls in AGPL-3.0 dependencies.

#### Feather (`claration/feather`, formerly `khcrysalis/Feather`)
- **License:** GPL-3.0 *(key submodules `Zsign-Package`, `AltSourceKit`, and `NimbleKit` are MIT)*.
- **Architecture:** Clean SwiftUI codebase (v2.0+, iOS 16+) with zero telemetry, built strictly around stock iOS capabilities and user-supplied `.p12` + `.mobileprovision` files.
- **Signing & Tweaks:** Embeds `khcrysalis/Zsign-Package` (`ZsignSwift`, wrapping C++ `zsign` + OpenSSL) for bundle ID/name/version edits, entitlement adjustments, Files app toggles, and `.deb`/`.dylib` tweak injection via **ElleKit**.
- **Installation Backends:** Dual backend supporting:
  1. **HTTP/OTA (`Vapor`):** Local (`*.backloop.dev`) or Semi-Local (`plistworker` serving the manifest while hosting the IPA locally).
  2. **Offline `idevice` (`IDeviceKit`):** Direct installation via pairing file + loopback VPN, avoiding local HTTP/SSL issues.
- **Strengths & Gaps:** Excellent SwiftUI modularity, tweak injection, and repo support (`AltSourceKit`), but no Apple ID authentication or free-account auto-refresh.

#### ESign *(Closed-Source, EOL 2025)*
- **Architecture:** Established the classic on-device `zsign` + OpenSSL + `LC_LOAD_DYLIB` tweak injection + `itms-services://` OTA pipeline for Enterprise and Ad-Hoc `.p12` certificates.
- **OTA Modes:** Remote server upload, local loopback HTTPS (`127.0.0.1` with bundled wildcard cert), and semi-local hybrid manifests.
- **Revocation Handling:** Relied on DNS-over-HTTPS/TLS profiles to sinkhole `ocsp.apple.com`, `ocsp2.apple.com`, `crl.apple.com`, and `ppq.apple.com` when using leaked/revoked enterprise certificates.
- **Anti-Patterns to Avoid:** Closed-source telemetry SDKs (Umeng, Bugly/QQ), fragile anti-revoke DNS hacks (vulnerable to boot/network-switch leaks), and hard dependency on third-party HTTPS servers or revocable loopback SSL domains.

#### Zag Store (`zagstore/ZagStore`)
- **License:** GPL-3.0 *(forked from Feather v2.9.0 in 2026, expanded substantially with Swift, Rust, and C++ components)*.
- **Unified Signing Model:** Supports **both** multiple free/paid Apple ID accounts (with automatic 7-day renewal) **and** imported `.p12` + `.mobileprovision` certificates, using `Zsign` + **ElleKit** + Signing Audit entitlement checks.
- **Native On-Device Anisette:** Integrates `apple-auth` (clean-room C++20 Mac ADI algorithm, MIT) compiled natively as an iOS ARM64 XCFramework—zero external Anisette servers and no CPU emulation.
- **Device Communication (`RPPairingCore`):** ~2.3K-line Rust library on top of `jkcoxson/idevice` compiled into `ZagRPPairingCore.xcframework`.
  - **iOS 17+:** Advertises itself as a pairable host so users pair on-device with a pairing code (no PC required).
  - **Install Flow:** Pair-Verify → TLS-PSK tunnel → RSD → AFC upload to `PublicStaging` → `installation_proxy` with progress reporting and native app listing/uninstallation, including cellular-data install support.
- **Modular Distribution:** Ships in four build configurations toggling optional features based on signing entitlements:
  1. `Standard`
  2. `+Containers` (Zag Containers)
  3. `+VPN` (Integrated native `PacketTunnelProvider` local loopback)
  4. `+Containers +VPN`
- **Security:** Self-update manifests verified with **Ed25519** signatures, rollback sequence tracking, and IPA SHA-256 verification.

---

### 2.2 Container Runtimes

#### LiveContainer (`LiveContainer/LiveContainer`)
- **License:** AGPL-3.0.
- **Core Mechanism:** Runs guest `.ipa` binaries natively inside the host app's process (or helper extension processes) without installing them to SpringBoard—bypassing Apple's 3-app / 10-App-ID free developer limit.
- **Guest Bootstrap Pipeline:**
  1. **Mach-O Patching:** Rewrites guest header `MH_EXECUTE` → `MH_DYLIB`, shrinks `__PAGEZERO` (`vmaddr = 0xFFFFC000`, `vmsize = 0x4000`), and injects `LC_LOAD_DYLIB` for `TweakLoader.dylib`.
  2. **Runtime Spoofing:** Hooks `dyld4::APIs::_NSGetExecutablePath` to locate and overwrite `config.process.mainExecutablePath` (via `builtin_vm_protect` / TPRO unlock), and overrides `NSBundle.mainBundle` so resources, storyboards, and `Info.plist` resolve to the guest `.app`.
  3. **Code Signing (iOS 26/27 Mandatory JIT-less Mode):** Re-signs guest binaries, embedded frameworks, and tweaks on-device using the host's `.p12` certificate via a multithreaded `zsign` fork. *(Pre-iOS 26 JIT-based library-validation bypass via `litehook_hook_function` on `dyld` `mmap`/`fcntl` no longer works on iOS 26+.)*
  4. **Loading & Handoff:** Calls `dlopen` (`dlopen_nolock`) on the patched guest executable, initializes `TweakLoader`, locates the Mach-O entry point, and hands off to `UIApplicationMain`.
- **Containerization & Multitasking:**
  - **Keychain & Preference Isolation:** Declares 128 Keychain access groups in host entitlements and uses **`litehook` (`litehook_rebind_symbol`)** to redirect `SecItem*`, `UserDefaults`, and process APIs per data container.
  - **Multitasking (`LiveProcess.appex`):** Spawns concurrent guest apps in separate app-extension processes via `FrontBoardAppLauncher` / XPC (requires *Keep App Extensions* and a Shared App Group), supporting virtual floating windows, PiP, and native iPadOS windows.
- **Architectural Limitations:** No kernel-level disk sandbox between guest apps; fixed host entitlements; shared privacy permissions (Camera, Mic, Photos, Location); no guest widgets, Share Extensions, or remote push notifications.

#### Zag Containers
- Built directly into Zag Store on top of **LiveContainer** and **`litehook`**.
- Unifies signer + container into a single App ID slot, adding multi-profile data isolation, experimental 2-app floating window multitasking, and a floating dock, gated behind dedicated `+Containers` build variants.

---

### 2.3 On-Device JIT Enablers

#### StikDebug (`StikDebug/StikDebug`) & StikJIT (`StikDebug/StikJIT`)
- **Licenses:** `StikDebug` app is **AGPL-3.0**; embeddable `StikJIT.xcframework` is **MPL-2.0**; underlying `jkcoxson/idevice` is **MIT**.
- **Pipeline:**
  1. Connects over a local loopback VPN packet reflector (`Clash Mi` + `loopback.yaml`, `LocalDevVPN`, or native `PacketTunnelProvider`) to virtual device IP (e.g., `10.7.0.1`).
  2. Authenticates via `RPPairing` (supports PC-less on-device pairing on iOS 27+) → establishes `CDTunnel` / `RPPairing` tunnel → queries **RSD**.
  3. Downloads & mounts Apple's personalized **Developer Disk Image (DDI)** via `MobileImageMounter` (required once per reboot).
  4. Connects to `debugserver` (GDB-Remote protocol) and attaches to target sideloaded apps signed with `get-task-allow`.
- **JIT Activation Modes:**
  - **Pre-TXM (iOS 17.4–18.x / Non-TXM):** Attach (`vAttach`) → kernel sets `CS_DEBUGGED` → detach cleanly.
  - **TXM (iOS 26+ on A14/M-series+, universal on iOS 27):** Runs a built-in JavaScript GDB-remote script (`universal.js`). The guest app triggers an ARM64 trap (`brk #0xf00d` / `brk #0x69`) with request arguments in registers (`x16 = 1`, size); the debugger allocates an `RX` region (`_M<size>,rx`) and writes a blessing byte into every 16 KiB page (satisfying TXM execution validation); the guest creates a writable `RW` mirror via `vm_remap()` and traps (`x16 = 0`) to detach.
- **StosDebug (`stossy11/StosDebug`):** Minimalist alternative focused strictly on automatic script selection and JIT enablement without extra debugging utilities.

---

## 3. Side-by-Side Comparison Matrix

| Component / Capability | SideStore | Feather | ESign (EOL) | Zag Store | LiveContainer | StikDebug / StikJIT |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **License** | GPL-3.0 (+AGPL deps) | GPL-3.0 | Closed | GPL-3.0 | AGPL-3.0 | AGPL-3.0 / **MPL-2.0** |
| **Free / Paid Apple IDs** | Yes | No | No | Yes (multi-account) | Via SideStore/AltStore | N/A |
| **`.p12` + `.mobileprovision`** | No | Yes | Yes | Yes | Uses host `.p12` | N/A |
| **Signing Engine** | `SideSign` (Swift) | `Zsign` (C++) | `zsign` (C++) | `Zsign` (C++) | Multithreaded `zsign` | N/A |
| **Tweak Injection** | No | Yes (`ElleKit`) | Yes (`dylib`) | Yes (`ElleKit`) | Yes (`TweakLoader`) | N/A |
| **Anisette Method** | Remote v3 / Unicorn | N/A | N/A | **Native C++20 (`apple-auth`)** | N/A | N/A |
| **Install Transport** | `minimuxer` + `idevice` | `Vapor` OTA + `idevice` | `itms-services://` OTA | **`RPPairingCore` (`idevice`)** | In-process `dlopen` | N/A |
| **Loopback VPN** | External | External (for `idevice`) | N/A | External + optional native | N/A | External (`Clash Mi` / etc.) |
| **3-App Limit Bypass** | No | No | Enterprise/Paid only | Yes (`+Containers`) | **Yes** | N/A |
| **TXM JIT (iOS 26/27)** | No | No | No | No | Delegates to StikDebug | **Yes (`universal.js`)** |

---

## 4. Recommended Stack for SideCove

The stack below combines the most resilient, low-dependency components from each project while keeping the core **permissively licensed (MIT / MPL-2.0)**. Copyleft containerization is isolated as an optional build variant.

| Layer | Recommended Technology | License | Rationale |
| :--- | :--- | :--- | :--- |
| **UI & App Shell** | **Swift 6 + SwiftUI** (Swift Concurrency, no Combine) + `AltSourceKit` | MIT | Native iOS 26+ Liquid Glass readiness, full compatibility with AltStore/SideStore/Feather repository JSON feeds. |
| **Signing & Tweak Engine** | **`Zsign-Package` (`ZsignSwift`)** + **`ElleKit`** | MIT | Single battle-tested engine covering `.p12` signing, bundle ID/name/entitlement edits, `LC_LOAD_DYLIB` tweak injection, OCSP revocation checks, `.zsign_cache`, and JIT-less guest signing. |
| **Apple ID Auth & Anisette** | **`apple-auth`** (C++20 ADI + GSA/SRP-6a compiled to iOS ARM64 XCFramework) + thin Swift Apple Developer Portal client | MIT | Zero reliance on remote Anisette servers or CPU emulation; optional remote Anisette v3 fallback if Apple rotates ADI endpoints. |
| **Device Pairing & Installer** | **`jkcoxson/idevice`** (Rust → `XCFramework`, wrapped in a thin `SideCoveDeviceCore` Rust FFI crate) | MIT | One unified protocol core handling `RPPairing` (on-device pairing + imported files), `RSD`, `AFC` (`PublicStaging`), `installation_proxy`, `misagent`, and `MobileImageMounter`. |
| **Loopback Tunneling** | **Hybrid:** External loopback VPN by default + optional **`PacketTunnelProvider`** target | First-party | Default build installs on free Apple IDs; paid-cert build variant bundles zero-friction auto-connecting local VPN. |
| **Built-in JIT Engine** | **`StikJIT.xcframework`** (or direct `idevice` + JS breakpoint-RPC runner) | MPL-2.0 | Reuses SideCove's `RPPairing` credentials to mount DDI and run both pre-TXM and iOS 26/27 TXM (`universal.js`) JIT natively—plus optional `stikdebug://` external handoff. |
| **Optional Container Runtime** | **LiveContainer runtime** (`MH_EXECUTE` → `MH_DYLIB` + `litehook` + 128 Keychain groups + `LiveProcess.appex`) | **AGPL-3.0** | Best-in-class 3-app-limit bypass with JIT-less signing and multitasking. **Licensing note:** Keep isolated as an opt-in target/flavor if core SideCove must remain MIT/MPL-2.0. |

### Licensing Boundary Summary
- **Permissive Core (MIT / MPL-2.0):** `SwiftUI` + `AltSourceKit` (MIT) + `Zsign-Package` (MIT) + `apple-auth` (MIT) + `jkcoxson/idevice` (MIT) + `StikJIT.xcframework` (MPL-2.0).
- **Strong Copyleft Opt-In (GPL-3.0 / AGPL-3.0):** Triggered only if directly embedding `SideStore/SideSign` (GPL-3.0 + AGPL-3.0 deps) or `LiveContainer` (AGPL-3.0).

---

## 5. Proposed System Architecture

```text
┌────────────────────────────────────────────────────────────────────────────┐
│                            SideCove (SwiftUI)                              │
│  Sources (AltSourceKit) │ Library & Tweaks │ My Apps │ JIT │ Certs/IDs     │
├──────────────────┬────────────────────┬───────────────────┬────────────────┤
│ SigningCore      │ AppleAuthCore      │ DeviceCore        │ ContainerCore  │
│ (SwiftPM)        │ (XCFramework)      │ (Rust XCFramework)│ (Optional)     │
│                  │                    │                   │                │
│ • ZsignSwift     │ • apple-auth       │ • jkcoxson/idevice│ • Mach-O patch │
│ • ElleKit inject │   (C++20 Mac ADI)  │ • RPPairing host  │ • litehook     │
│ • Entitlement    │ • GSA / SRP-6a     │ • RSD + AFC       │ • 128 Keychain │
│   audit & patch  │ • DevPortal API    │ • install_proxy   │   groups       │
│ • OCSP check     │ • Cert/Profile gen │ • StikJIT (TXM)   │ • LiveProcess  │
│ • IPA streaming  │ • 7-day refresh    │ • DDI mounter     │   .appex       │
└──────────────────┴────────────────────┴───────────────────┴────────────────┘
                                        │
            ┌───────────────────────────┴───────────────────────────┐
            ▼                                                       ▼
  [ External Loopback VPN ]                              [ SideCoveVPN.appex ]
  (Clash Mi / LocalDevVPN —                              (PacketTunnelProvider —
   Standard / Free Apple ID build)                        Paid Cert build only)
```

### Build Flavor Matrix

| Build Variant | Target Audience | Included Extensions | Required Entitlements |
| :--- | :--- | :--- | :--- |
| **SideCove Standard** | Free Apple ID & general users | None | Standard development profile |
| **SideCove + VPN** | Paid developer / ad-hoc cert users | `SideCoveVPN.appex` (`PacketTunnelProvider`) | `com.apple.developer.networking.networkextension` (`packet-tunnel-provider`) |
| **SideCove + Containers** | Free Apple ID power users (3-app bypass) | `LiveProcess.appex` (optional multitasking) | App Group + 128 Keychain access groups + `get-task-allow` |
| **SideCove + Containers + VPN** | Paid developer power users | `SideCoveVPN.appex` + `LiveProcess.appex` | Both VPN & Container entitlements |

---

## 6. Phased Implementation Roadmap

### Phase 1: Core Certificate Signer & `idevice` Installer
- Establish SwiftUI navigation architecture (`Sources`, `Library`, `My Apps`, `Certificates`, `Settings`) using Swift Concurrency.
- Integrate `AltSourceKit` for repository management and IPA downloading.
- Integrate `Zsign-Package` (`ZsignSwift`) and **ElleKit** for on-device `.p12`/`.mobileprovision` signing, bundle metadata editing, entitlement inspection, OCSP validation, and `.deb`/`.dylib` injection.
- Build the `SideCoveDeviceCore` Rust XCFramework wrapping `jkcoxson/idevice` for `RPPairing` (imported pairing file + on-device pairing), `AFC` upload to `PublicStaging`, `installation_proxy` install/uninstall/list, and `misagent`.
- Add optional semi-local OTA fallback strictly for users without a loopback VPN.

### Phase 2: Native Apple ID Auth & Automatic 7-Day Refresh
- Compile and link `apple-auth` (C++20) as an iOS ARM64 XCFramework for local ADI Anisette and GSA/SRP-6a authentication.
- Implement the Swift Apple Developer Portal client: multi-account management, device UDID registration, App ID/App Group creation, CSR/development certificate issuance, and provisioning profile download.
- Implement background/scheduled 7-day refresh notifications and one-tap refresh over loopback VPN.

### Phase 3: Integrated JIT Enabler (Pre-TXM & iOS 26/27 TXM)
- Integrate `StikJIT.xcframework` (MPL-2.0) sharing SideCove's stored `RPPairing` credentials.
- Support automatic Developer Disk Image (DDI) download & personalized mounting via `MobileImageMounter`.
- Support per-app JIT script selection (`universal.js`, `legacy.js`, custom scripts), URL scheme triggers, and live `syslog`/console inspection.

### Phase 4: Modular Extensions (`+VPN` & `+Containers`)
- Implement `SideCoveVPN.appex` (`NEPacketTunnelProvider` local packet reflector) as an opt-in Xcode build configuration/scheme.
- Evaluate and integrate the optional container runtime (Mach-O `MH_EXECUTE` → `MH_DYLIB` patcher, `litehook` symbol rebinding, JIT-less `Zsign` re-signing, Keychain group isolation, and `LiveProcess.appex` multitasking) with explicit license compliance.

---

## 7. Key Open Design Decisions

Before starting Phase 1 implementation, confirm:

1. **License Choice:** Keep SideCove **MIT / MPL-2.0** (using `Zsign` + `apple-auth` + `idevice` + `StikJIT`) or adopt **GPL-3.0 / AGPL-3.0** (enabling direct reuse of `LiveContainer` and/or `SideSign`)?
2. **Minimum iOS Deployment Target:** Target **iOS 17.4+** (pure `RPPairing` + RSD stack, dramatically simpler) or include **iOS 16.x** (requires legacy Lockdown transport)?
3. **v1 Scope:** Start cleanly with **Phase 1 (Certificate Signer + `idevice` Installer)** and layer Phases 2–4 incrementally, or scaffold all XCFrameworks upfront?
4. **Companion Desktop Tool:** Rely on existing pairing tools (`idevice_pair`, `iloader`) + iOS 17+/27+ on-device pairing, or eventually ship a lightweight SideCove macOS/Windows pairing & bootstrap utility?
