# Fleet Monitor

A native macOS menu bar app for watching the computers on your Tailscale network. Built with AppKit, SwiftUI, and SQLite. No external packages or remote agent required.

## Install

[Download Fleet Monitor for Mac](https://fleetmonitor.io/downloads/Fleet-Monitor.dmg) for Apple silicon and Intel Macs running macOS 26 or later. The app is signed with Developer ID and notarized by Apple.

Open the disk image, drag **Fleet Monitor** into **Applications**, then open the app from there. Look for the graph in the menu bar.

To monitor other computers, connect to Tailscale and check the [connection requirements](#connections). Fleet Monitor automatically tries to read metrics from online Mac, Linux, and Windows computers over SSH.

## Update Fleet Monitor

Version 1.1.1 fixes Tailscale discovery when Fleet Monitor opens from Finder or at login. If you have 1.0 or 1.1, [download the new disk image](https://fleetmonitor.io/downloads/Fleet-Monitor.dmg) once. Quit Fleet Monitor, open the disk image, drag Fleet Monitor into Applications, choose **Replace** and reopen the app.

Starting with 1.1.1, choose **Check for Updates…** from the menu or Settings. Fleet Monitor checks the [release metadata](https://fleetmonitor.io/app.json) only when asked. If a compatible update is available, follow the download link and replace the app as described above.

## Using Fleet Monitor

The menu bar shows the highest current CPU or GPU utilization across reporting devices, alongside a 90-second trend. Hover for the device and resource name. Open the menu for a table of live values and five-minute sparklines.

- Select a computer to see its CPU, GPU, and RAM history, memory usage, free disk space, network rates, and uptime. Laptops also show battery level and power source.
- Switch between **5m**, **1h**, and **24h**. The plot grows with available history. Hover over it to inspect an individual sample.
- Click a **CPU**, **GPU**, or **RAM** column heading to isolate that line. Click it again to restore all three.
- The menu shows online computers that support monitoring. Open the gear or press **⌘,** for **Settings**, including **Launch at Login** and optional agent connections. The switch reflects your macOS Login Items setting.
- Pause closes monitoring connections. Resume starts fresh samples. Use **⌘R** to refresh discovery and retry failed connections, **Esc** to dismiss, or **⌘Q** to quit.

## Connections

Fleet Monitor runs on macOS. It reads local system counters directly and continues monitoring this Mac when Tailscale is disconnected. If the native sampler cannot start, it uses built-in Mac command-line tools.

For remote monitoring, Fleet Monitor automatically opens a single read-only SSH session to each supported online computer. It connects to the Tailscale IP using your OpenSSH configuration for the full MagicDNS name. The host key must already be trusted and sign-in must work without a password prompt. No separate agent or Tailscale API key is required.

| Remote device | Requirements and available readings |
| --- | --- |
| macOS | Remote Login and the built-in system tools. GPU readings come from IOAccelerator. |
| Linux | SSH, a POSIX shell, and `/proc`. GPU readings use `nvidia-smi` or DRM driver counters. |
| Windows | OpenSSH Server and Windows PowerShell (`powershell.exe`). CPU and memory use CIM. GPU readings use `nvidia-smi` or Windows GPU engine counters. |
| iPhone, iPad, Android, or other platforms | Hidden from the menu. No SSH connection is attempted. |

Hover over a row for its hostname. If SSH fails, check that you can already sign in from Terminal using the full MagicDNS name. Fleet Monitor increases the delay between retries. Press **⌘R** to retry immediately.

Device discovery runs at launch, on manual refresh, every 30 seconds with the menu open, and every two minutes in the background. Opening the menu refreshes the list if it is over five seconds old. A temporary discovery failure leaves healthy streams running. Disconnecting Tailscale or removing a device closes the affected connections once the change is detected.

## What the numbers mean

- CPU is the non-idle percentage across all cores over each five-second interval. Each sampler discards the initial boot average.
- GPU is the peak device or engine utilization reported by the graphics driver at sample time. A dash means the driver did not expose a reading. A zero is a measured value. macOS reads `IOAccelerator` utilization, Linux checks NVIDIA (`nvidia-smi`) and DRM counters, and Windows checks NVIDIA or built-in WDDM GPU engine counters.
- On macOS, memory usage estimates anonymous, wired, and compressed memory minus purgeable pages. Linux uses total minus available memory, and Windows uses total minus free physical memory. Memory and disk values use binary gigabytes.
- Network rates come from changes in interface byte counters. On Macs these cover Ethernet and Wi-Fi (`en*`), and on Windows they exclude loopback and VPN/tunnel interfaces to avoid double counting. Slow-changing metadata such as disk and battery refreshes every 30 seconds.

Fleet Monitor keeps 24 hours of timestamps, device IDs, and resource percentages in `~/Library/Application Support/Fleet Monitor/history.sqlite`. It saves readings in batches about every 45 seconds and when you pause, sleep, quit, or finish a probe. A forced shutdown can lose the latest unsaved batch. Gaps in a chart indicate missing readings.

## Build from source

Requires macOS 26 or later and an Xcode toolchain with Swift 6.2 or later. The build uses the active macOS SDK and signs the bundle locally.

```sh
git clone https://github.com/ddinch/fleet-monitor.git
cd fleet-monitor
swift test
./Scripts/build-app.sh
open "build/Fleet Monitor.app"
```

To use **Launch at Login**, move the built app to Applications and open it from there.

With the app closed, run `swift run FleetMonitor --probe` for a one-shot check of discovery, sampling, and local history. This uses the same connections and records one live sample per available computer. Remove identifying details before sharing diagnostic output.

## What’s happening?

Select a Mac with live readings and expand **What’s happening?** for a short explanation of its current load. Hover over the answer for the process name and PID when available. Local readings use a roughly one-second check. On-demand explanations can use the current five-second CPU reading and a fresh quarter-second process and GPU check. Older Macs and stale CPU readings use the longer check.

The selected Mac compares CPU and GPU time across two samples and returns the leaders, memory pressure and workload clues over the existing trusted SSH setup. Each remote check uses a separate short read-only SSH session. Fleet Monitor keeps process details out of its history database.

By default, the card uses measured activity and updates about every ten seconds while open. No model, agent account or API key is needed.

### On-demand explanations

In **Settings → On-demand explanations**, select **Claude Code**, **Codex** or **Antigravity**, choose a **Model** and **Effort**, then click **Use** for that agent. The **Active** line shows which model will receive the next request. Changes to its model or effort save immediately. You can browse and save choices for another agent without activating it. Low effort is a starting point for short explanations.

Install and sign in to the CLI on the viewing Mac first. The app searches `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin` and `~/.npm-global/bin`. Available models depend on the CLI and account. Choose **Turn Off** to return to local-only readings. Installing a skill alone never opts you into sharing samples.

Opening the card or switching Macs while it’s open takes a fresh sample, including work started outside the agent. If the same Mac, model, effort, processes and similar load match the last explanation within 30 seconds, the card marks it **Recent** and keeps the original timestamp and meters. **Refresh** always requests a new explanation. The card names the selected model throughout loading and alongside its answer. A failure shows an error and **Retry**. No other model or local explanation is substituted. Closing the menu collapses the card. Closing the card cancels the local wait. A request already sent can still use quota.

When you enable an agent, Fleet Monitor sends resource usage, memory pressure, up to three process names, descriptive script words, selected library hints and available launch context through the selected CLI. The prompt excludes paths, full commands, machine names, network addresses, chats and private task labels. The CLI uses its own account, settings and provider retention policies. Requests can use thousands of tokens even with lightweight models. An agent can infer likely activity from these clues and can be wrong.

### Optional task labels

If you also want to label new jobs locally, expand **Optional task labels** and choose **Install Skill**. This adds a personal `fleet-task` skill for the selected agent. Start a new session and try “Use fleet-task when you render the video.” A cooperating agent can register a brief action phrase for a foreground job, including a direct SSH job launched from here. Shared SSH connections may inherit the same label. **Remove Skill** removes the matching file. After moving the app, remove the old skill and install it again. Fleet Monitor leaves conflicting or edited files untouched.

Use generic labels without confidential data. A label appears in the local command and a private temporary file tied to the shell’s PID and start time. The exit handler normally removes it. Fleet Monitor cleans up stale entries on launch or the next registration.
