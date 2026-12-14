# Fleet Monitor

A native macOS menu bar app for watching the computers on your Tailscale network. Built with AppKit, SwiftUI, and SQLite. No external packages or remote agent required.

## Install

[Download Fleet Monitor for Mac](https://fleetmonitor.io/downloads/Fleet-Monitor.dmg) for Apple silicon and Intel Macs running macOS 26 or later. The app is signed with Developer ID and notarized by Apple.

Open the disk image, drag **Fleet Monitor** into **Applications**, then open the app from there. Look for the graph in the menu bar. You can turn on **Launch at Login** from that menu.

To monitor other computers, connect to Tailscale and check the [connection requirements](#connections). Fleet Monitor automatically tries to read metrics from online Mac, Linux, and Windows computers over SSH.

## Build from source

Use macOS 26 or later with Xcode and Swift 6.2 or later. The build script signs the app locally.

```sh
git clone https://github.com/ddinch/fleet-monitor.git
cd fleet-monitor
swift test
./Scripts/build-app.sh
open "build/Fleet Monitor.app"
```

To use Launch at Login, move the built app to your Applications folder first and open it from there.

## Using Fleet Monitor

The menu bar shows the highest current CPU or GPU utilization across reporting devices, alongside a 90-second trend. Hover for the device and resource name. Open the menu for a table of live values and five-minute sparklines.

- Select a computer to see its CPU, GPU, and RAM history, memory usage, free disk space, network rates, and uptime. Laptops also show battery level and power source.
- Switch between **5m**, **1h**, and **24h**. The plot grows with available history. Hover over it to inspect an individual sample.
- Click a **CPU**, **GPU**, or **RAM** column heading to isolate that line. Click it again to restore all three.
- Expand **Other Devices** for online status and last-seen times. Select an offline computer with recent history to review it.
- Turn on **Launch at Login** to start Fleet Monitor when you sign in to this Mac. The switch reflects your macOS Login Items setting.
- Pause closes monitoring connections. Resume starts fresh samples. Use **⌘R** to refresh discovery and retry failed connections, **Esc** to dismiss, or **⌘Q** to quit.

## Connections

Fleet Monitor runs on macOS. It reads local system counters directly and continues monitoring this Mac when Tailscale is disconnected. If the native sampler cannot start, it uses built-in Mac command-line tools.

For remote monitoring, Fleet Monitor automatically opens a single read-only SSH session to each supported online computer. It connects to the Tailscale IP using your OpenSSH configuration for the full MagicDNS name. The host key must already be trusted and sign-in must work without a password prompt. No separate agent or Tailscale API key is required.

| Remote device | Requirements and available readings |
| --- | --- |
| macOS | Remote Login and the built-in system tools. GPU readings come from IOAccelerator. |
| Linux | SSH, a POSIX shell, and `/proc`. GPU readings use `nvidia-smi` or DRM driver counters. |
| Windows | OpenSSH Server and Windows PowerShell (`powershell.exe`). CPU and memory use CIM. GPU readings use `nvidia-smi` or Windows GPU engine counters. |
| iPhone, iPad, Android, or other platforms | Connection status and last-seen time when available. No SSH connection is attempted. |

Hover over a row for its hostname. If SSH fails, check that you can already sign in from Terminal using the full MagicDNS name. Fleet Monitor increases the delay between retries. Press **⌘R** to retry immediately.

Device discovery runs at launch, on manual refresh, every 30 seconds with the menu open, and every two minutes in the background. Opening the menu refreshes the list if it is over five seconds old. A temporary discovery failure leaves healthy streams running. Disconnecting Tailscale or removing a device closes the affected connections once the change is detected.

## What the numbers mean

- CPU is the non-idle percentage across all cores over each five-second interval. Each sampler discards the initial boot average.
- GPU is the peak device or engine utilization reported by the graphics driver at sample time. A dash means the driver did not expose a reading. A zero is a measured value. macOS reads `IOAccelerator` utilization, Linux checks NVIDIA (`nvidia-smi`) and DRM counters, and Windows checks NVIDIA or built-in WDDM GPU engine counters.
- On macOS, memory usage estimates anonymous, wired, and compressed memory minus purgeable pages. Linux uses total minus available memory, and Windows uses total minus free physical memory. Memory and disk values use binary gigabytes.
- Network rates come from changes in interface byte counters. On Macs these cover Ethernet and Wi-Fi (`en*`), and on Windows they exclude loopback and VPN/tunnel interfaces to avoid double counting. Slow-changing metadata such as disk and battery refreshes every 30 seconds.

Fleet Monitor keeps 24 hours of timestamps, device IDs, and resource percentages in `~/Library/Application Support/Fleet Monitor/history.sqlite`. It saves readings in batches about every 45 seconds and when you pause, sleep, quit, or finish a probe. A forced shutdown can lose the latest unsaved batch. Gaps in a chart indicate missing readings.

## Troubleshooting

With the app closed, run `swift run FleetMonitor --probe` for a one-time check of discovery, sampling, and local history. This uses the same connections and records one live sample per available computer. The output includes actual device names and metrics. Remove identifying details before sharing any diagnostic output.
