# Remote devices through a peer Karmashala host

Status: 2026-12-11 — **P1 built** on branch `session/6e5faf48` (grant `device_host`,
peer links, merged `list_devices`, forwarded `device_*` calls, Settings →
Machines → Device hosts, slow-live view) and **P2 built** (`device.screen`
stream: scrcpy H.264 for Android, WDA JPEG for simulators, as base64 JSON
items on the existing data streams — no new frame type yet; `hostDevices.touch`;
relayed through peers; the app plays it live and sends touches) and **P3 built**
(grant `device_runs` — pair with `--grants runs`; a checkout is snapshotted
with its uncommitted work and sent as incremental git bundles into a fixed
mirror on the peer; `flutter run` runs there; flutter_* tools, the run bar's
device picker and a read-only "Run output" tab work on `<peer>/` ids; peers'
apps listed live; a remote app's VM service tunnelled to a loopback port on
Windows for DevTools/IDEs) and **P4 built** (physical iPhones/iPads through
`xcrun devicectl`: list, install, launch, terminate, open URL; no screenshot,
tap or live screen on a phone — that is said in words). None of
it has run against a real Mac yet; §8's spike is still the first live check.

**Goal.** From Karmashala on Windows (the app, agent sessions, MCP tools), use
Android emulators and iOS Simulators that run on another machine — typically
the owner's Mac — **through a Karmashala host running on that machine, not
SSH.** Running Xcode and the Simulator on the owner's own Mac is fine; nothing
here runs macOS on non-Apple hardware.

## 1. What exists today

| Piece | Where | What it means for this design |
| --- | --- | --- |
| Device tools run in the server | `server/lib/src/mcp/tools/device_*_tools.dart`, `DeviceToolFamily` (`device_tool_support.dart`) | Every `device_*` call builds a `DeviceFleet` from `ServerDevices` — **the server machine's own** adb, simctl and WDA. No tool argument names a host. |
| iOS support is already written | `packages/karmashala_devices/lib/src/data/simctl_service.dart`, `wda_backend.dart`, `simulator_device_driver.dart` | simctl covers boot/shutdown/erase, install/launch/terminate/openurl, screenshot, appearance/privacy/location/push, `spawn log stream`, `io recordVideo`. Taps, typing, gestures, buttons and the UI tree go through WebDriverAgent (HTTP 127.0.0.1:8100, MJPEG 9100). No devicectl or idb code. |
| The macOS gate | `ServerDevices._canRunSimulators = Platform.isMacOS` (`server_devices.dart:37`); message at `device_fleet.dart:345` | On a Mac server the whole iOS path lights up already. The Windows server reports "this host is not one" because it is not. |
| A macOS host build exists | `release-build.yml` `build-host-desktop` (macos arm64 + x64), `packaging/homebrew/Formula/karmashala-host.rb`, `server/deploy/install.sh` (launchd), the DMG bundles the host | No new build is needed for P1. |
| Android live view | scrcpy 4.1 H.264 → loopback MPEG-TS → media_kit (`device_stream.dart`); input over the scrcpy control socket | Already an encoded stream; only its transport is loopback. |
| iOS live view | WDA MJPEG at half scale (`simulator_live_view.dart`), input over WDA HTTP | Same: encoded, loopback. |
| Host tag | only `AndroidDevice.environmentId` (`windows`, `wsl:…`); simulators carry none | Needs a host id on every device. |
| Remote clients | Sealed channel (HKDF key schedule, XChaCha20-Poly1305, replay window) over LAN TCP 47820, tailnet, or relay rendezvous; `host.attach` switches it to raw host protocol (`desktop_client.dart`, `sealed_host_link.dart`) | A **desktop window** can already be a client of a Mac server (`pair --grants desktop`, Settings → Machines). But a window has exactly one server, and "the desktop's own devices stay its own" (`server/README.md`). |
| Grants | capability bitset per frame (`karmashala_remote/lib/src/protocol.dart`); privileged: `desktop_client`, `server_admin`, `ssh_prompts` | A new privileged grant fits the existing model. |
| Caps | relay frame 1 MiB + 4 KiB (close 4413), flow control 384/128 KiB watermarks, host frame 16 MiB, `dataStream*` frames carry JSON only | Video needs a binary stream frame; chunks stay under 1 MiB. |
| Relay | Dart `relay/` (also `karmashala_host relay`), Fly config in `relay/fly.toml`; the app dials `wss://kmrelay.popupbits.com` | The repo has no Cloudflare Worker / Durable Object code; whatever serves kmrelay is outside the repo. The design needs **no relay change** — it is a dumb pipe for sealed frames. |
| Flutter | `flutter_loop.dart` runs `flutter run -d <id>` as a `HostedRun` in the checkout's environment (local, WSL, SSH); `attached_apps.dart` attaches by VM-service WebSocket from the server | No port forwarding exists anywhere (only `adb forward`). |
| SSH boxes | the server fans out to boxes over `BoxLink` (host protocol over an SSH exec channel) | The shape we want — one server fronting several machines — but over SSH, which the owner rules out. |

## 2. Recommendation in one paragraph

Make the Windows server a **peer client** of the Mac server. It dials the Mac
with the existing desktop-client dialer (LAN direct → tailnet → relay, sealed
end to end) under a new privileged grant, **`devices`**, and keeps one
`PeerLink` per paired machine, much as it keeps a `BoxLink` per SSH box today
— but over the sealed remote transport instead of SSH. Every device the peer
reports is listed under its host (`mac-mini/` prefix on its id). **P1 forwards
whole device tool calls to the peer**, so the Mac runs its own simctl and WDA
code unchanged; the Windows server only routes. Live view (P2) carries the
streams the code already produces — scrcpy H.264 and WDA MJPEG — as binary
chunks on a new stream frame, instead of inventing WebRTC. Flutter (P3) runs
`flutter run` **on the Mac** from a checkout synced with a **git bundle over the
peer link**, and the Windows side drives it through the same forwarded tools.

```mermaid
flowchart LR
  subgraph Windows
    A[Agent CLI] -->|MCP stdio| B[mcp_bridge]
    B --> S[karmashala_host serve]
    W[Desktop app<br/>device pane] -->|host.sock| S
    S --> L[Local fleet: adb]
    S --> P[PeerLink mac]
  end
  P <-->|sealed channel<br/>LAN 47820 / tailnet / relay| M
  subgraph Mac
    M[karmashala_host serve<br/>grant: devices] --> F[Local fleet:<br/>adb · simctl · WDA]
    F --> SIM[iOS Simulators]
    F --> EMU[Android emulators]
  end
```

## 3. Protocol sketch

All of it rides the existing sealed channel after `host.attach`, as data
requests (`karmashala_data_protocol`) and data streams. New pieces are marked
**new**.

**Pairing (new grant).** On the Mac: `karmashala_host pair --grants devices
--address=<mac LAN ip>:47820`. On Windows: Settings → Machines → *Add a
machine* → *Use its devices* (not *Use*, which replaces the window's server).
The grant allows only the `devices.*`, `flutter.*` (peer-scoped) and
`sync.*` requests below — no sessions, notes, transcripts or admin.

**Requests (new, `devices_requests.dart`):**

```txt
devices.list      {}                         → {host:{id,name,os,xcode?,sdk?}, devices:[…], avds:[…], simulators:[…], notes:[…]}
devices.call      {tool, args}               → the tool's own result (text + images as base64, ≤ 8 MiB)
                    tool ∈ device_* family, args.deviceId is the PEER-LOCAL id
devices.upload    {name, size, sha256} + files-style chunks (reuses files upload, ≤ 512 MiB)
                                               → {path}  (an .apk / .app.zip to install)
devices.input     {deviceId, kind:tap|swipe|text|key|button, …}   (P2, fire-and-forget, sequenced)
sync.bundle       {project, ref, base?} + chunks  → {checkout, head}   (P3, §6)
tunnel.open       {port}                      → {tunnelId}  bytes as stream items (P3, VM service / DevTools)
```

**Streams:** `dataStreamOpen {source:"device.screen", key:<deviceId>,
codec:"h264"|"mjpeg", maxFps, scale}` and `source:"device.logs"` (logcat /
`simctl spawn log stream`, JSON lines, like `flutter.logs`). **New frame type
`dataStreamBytes`** (next free id after `detach 0x40`): header `{streamId,
seq, keyframe}` + raw bytes, each ≤ 256 KiB so it passes the 1 MiB relay cap
with headroom. Protocol version bumps to 32; a peer below it is listed as "update
Karmashala on <host>".

**Ids.** A remote device id is `<peerId>/<localId>` (e.g.
`mac-mini/6F3A…-UDID`, `mac-mini/emulator-5554`). `list_devices` gains a
`host` field on every row, simulators included; local rows keep bare ids so
nothing existing breaks. Claims are taken on the **Mac** server, so two
Windows machines (or a Mac-local agent) cannot drive the same simulator.

**Server side on Windows.** `DeviceToolFamily` checks the id prefix: local →
today's path; `peer/` → `PeerLink.call(tool, args)`; image results come back
as the tool's own MCP content. `list_devices` merges the local fleet with
each connected peer's `devices.list` (cached 5 s, a peer that is down shows as
a note, not an error).

## 4. Option comparison

### Live screen

| Option | Latency | Bandwidth | Work | Verdict |
| --- | --- | --- | --- | --- |
| **Carry existing encoded streams** (scrcpy H.264 for Android, WDA MJPEG for iOS) over `dataStreamBytes` | LAN ~80–150 ms; relay +RTT | H.264 at 2–4 Mbps (bitrate lowered for remote); MJPEG half-scale ~0.5–2 Mbps at 10–15 fps | Small: producers and players exist; add the frame and a socket-backed source for the player | **Recommended (P2)** |
| WebRTC | Best (~50 ms), congestion control | Best | Large: new native dependency on every platform, signalling, TURN when NAT blocks, a second transport beside the sealed one | Later, only if P2 latency is not good enough |
| H.264 over a separate WebSocket | Same as recommended | Same | Opens a second listener/port and needs its own auth | No — duplicates the sealed channel |
| Screencap polling (`device_screenshot` in a loop) | 300–1000 ms | 1–3 MB per PNG frame | None (works over P1 today) | **P1 fallback** "slow live" at 1–2 fps |
| `simctl io recordVideo` | Seconds (file-based, fragmented MP4) | — | Medium | No — fine for recordings, not live |
| scrcpy for Android | Already the local live view | — | — | Kept; it is the Android producer above |

### iOS input

| Option | Needs | Verdict |
| --- | --- | --- |
| **WebDriverAgent (XCUITest)** | Already integrated (`wda_backend.dart`); builds/installs WDA per runtime | **Keep** — taps, swipes, text, buttons, UI tree, MJPEG in one |
| AXe (Swift CLI over private CoreSimulator/AX APIs) | Homebrew install, no per-simulator app | Good fallback when WDA fails to build on a new Xcode; evaluate in P2 |
| idb (Meta) | Python client + `idb_companion` | No — heavier and maintenance is slow |
| `simctl` alone | — | Cannot tap; only openurl, push, location, appearance |

### Getting the code to the Mac (P3)

| Option | Uncommitted work | Needs | Verdict |
| --- | --- | --- | --- |
| **git bundle over the peer link** (`git stash create` for a dirty tree, then `git bundle create … <base>..<snapshot>`, `sync.bundle`, the Mac fetches into its mirror checkout and checks out a detached head) | Yes, without touching the shared stash stack | Nothing new on the Mac but git | **Recommended** — incremental, verifiable by hash, no GitHub push, no shared filesystem |
| git fetch of a pushed branch | No | Pushing every iteration to GitHub | No — pushing is gated by the owner's rules, and slow for hot reload loops |
| rsync over the host channel | Yes | rsync on Windows (not native) or a Dart reimplementation | No — larger and no better than bundles |
| Shared checkout (SMB/NFS) | Yes | File sharing set up on the Mac | No — Flutter/Xcode on network filesystems is slow and flaky |

After the first bundle, each sync sends only new commits (a few KB). Hot
reload edits: a small `sync.patch` (`git diff` of the working tree against the
last synced snapshot) avoids a commit per save.

## 5. Flutter flow (P3)

1. The agent calls `flutter_run {deviceId:"mac-mini/<udid>", configId}` on Windows.
2. Windows syncs the checkout (`sync.bundle` or `sync.patch`), then forwards
   the call as `devices.call {tool:"flutter_run", args:{…, checkout:<mac path>}}`.
3. The Mac server runs `flutter run -d <udid>` locally (today's `flutter_loop`
   path, environment = local), reads the VM service URI from the out-file and
   attaches **on the Mac**.
4. `flutter_reload`, `flutter_logs`, `flutter_pick_widget` forward the same
   way; `flutter.logs` streams come back over the link as they do for a phone.
5. DevTools / an IDE on Windows: `tunnel.open {port}` gives a loopback port on
   Windows that pipes to the Mac's VM service port over the sealed channel.
   Only the peer that opened it can use it; it closes with the run.

Building on the Mac needs Flutter, Xcode and CocoaPods there. The Mac's
Flutter version is reported in `devices.list` so a mismatch is visible.

## 6. Transport and security

- **Routes:** LAN direct first (TCP 47820, sealed), then tailnet, then relay.
  The relay is fine for P1 (calls and screenshots). For P2 video it works
  but costs relay bandwidth and RTT; the stream adapts (fps/scale/bitrate
  drop when the 384 KiB watermark is hit) and the pane shows the route
  ("LAN" / "relay").
- **Nothing new listens.** adb (5037), the emulator console, WDA (8100/9100),
  scrcpy and VM-service ports stay on the Mac's loopback. Everything reaches
  Windows only inside the sealed channel. The Mac's existing 47820 listener
  is the only network surface, as today.
- **Who can control devices:** only machines paired with the `devices` grant;
  the Mac lists them (`karmashala_host devices`) and `revoke` cuts them off at
  once. Claims are held on the Mac and name the peer and session, so the Mac's
  own pane shows "driven by Windows · session X". An optional per-host
  setting "allow remote control: on / ask / off" — default **on** for paired
  peers, since pairing was the consent.
- **Uploads:** `devices.upload` lands in `<data>/device-uploads/`, size-capped,
  hash-checked, deleted after install.
- **No relay change in production.** The relay forwards sealed frames; video
  chunks fit its existing cap.

## 7. UI

- **Devices dashboard / device pane list:** grouped by host — "This PC",
  "Mac mini (LAN, 4 ms)" — each group with its own Android / iOS sections and
  a host status line (offline, needs update, Xcode missing).
- **Live pane:** the same pane; a remote device's source is the stream over
  the link instead of loopback. A small route chip (LAN/relay) and fps in the
  pane header, using existing tokens (`Insets`, `Chrome`, compact chips).
  Before P2 the pane shows "slow live" (polled screenshots) for remote rows.
- **Machines settings:** a paired machine gets two separate switches: *Use as
  this window's server* (today) and *Use its devices* (new).

## 8. The spike

**Not run**: there is no Mac reachable from this session, and the brief says
not to change the owner's Mac without asking.

**Zero-code version available today** (proves a macOS host lists simulators
and returns a screenshot to the Windows side through the normal sealed
channel):

1. On the Mac: Xcode with at least one iOS Simulator runtime; install the host
   (`brew install` from `packaging/homebrew`, or the DMG — it bundles the
   host); `karmashala_host serve` (or the launchd install).
2. On the Mac: `karmashala_host pair --grants desktop --address=<Mac LAN IP>:47820`.
3. On Windows: Settings → Machines → *Add a machine* → paste the code → *Use*.
   The window relaunches as a client of the Mac server.
4. Start an agent session (it runs on the Mac); call `list_devices`,
   `device_boot`, `device_screenshot`. The result and image cross the sealed
   channel to the Windows window.
5. *Use* "This PC" again to switch back.

This proves the host, simctl, WDA and the channel. It does not prove the
peer model (Windows server + Mac devices at once), which is P1's first commit.

## 9. Milestones

| Phase | Scope | Rough effort |
| --- | --- | --- |
| **P1** list + screenshot + install/launch | `devices` grant; `PeerLink` in the server (reuses `DesktopConnect` dialer, `link_keeper`); `devices.list` / `devices.call` / `devices.upload`; host-prefixed ids and a `host` field on all rows (simulators too); claims on the peer; pane list grouped by host with "slow live"; Machines → *Use its devices* | 1.5–2 weeks |
| **P2** live stream + input | `dataStreamBytes` frame (protocol 32); `device.screen` source on the Mac from scrcpy and WDA MJPEG; player fed from the link; `devices.input` sequenced; adaptive fps/bitrate; logs stream; AXe evaluation | 2 weeks |
| **P3** Flutter run / hot reload remote | `sync.bundle` / `sync.patch` into a Mac mirror checkout; forwarded `flutter_*` tools; `tunnel.open` for VM service/DevTools; Flutter/Xcode version in host info | 1.5–2 weeks |
| **P4** iOS physical devices | `xcrun devicectl list devices / device install app / process launch`; signing stays on the Mac (its keychain, automatic signing with the owner's team); screenshots/logs via devicectl + `idevicesyslog`-style log stream; no live view unless WDA on device (needs a signed WDA) | 1–2 weeks, longer for live view |

## 10. Risks

- **WDA on new Xcode releases** breaks periodically; AXe is the fallback.
- **Relay bandwidth for video** is the owner's cost; LAN/tailnet should be the
  expected path for P2, with the relay as a degraded mode.
- **Two servers, two versions.** Peers must match protocol; the host must be
  updated on the Mac whenever Windows updates. `devices.list` reports the
  version and the UI says so.
- **Sync drift.** A bundle-synced checkout is a mirror, never edited on the
  Mac; generated iOS files (`Pods/`, `.symlinks`) live only there.
- **Simulator resource use.** Simulators keep running after a Windows session
  ends; claims release on disconnect and an idle-shutdown option is needed.
- **Grant creep.** `devices` must stay narrow: it is what lets a remote
  machine install and run code on the Mac's simulators. It never includes
  sessions or admin.
- **kmrelay is not in the repo.** If it is a Cloudflare Worker with its own
  frame cap below 1 MiB, the 256 KiB chunks still fit; confirm before P2.
