# Fleet Monitor

A native macOS menu bar app for watching the computers on your Tailscale network. Built with AppKit, SwiftUI, and SQLite. No external packages or remote agent required.

## Build and run

Use macOS 26 or later with Xcode and Swift 6.2 or later. Fleet Monitor builds from source and signs the app locally. For monitoring other computers, install Tailscale and connect it to your network. Check the [connection requirements](#connections) before you open the app. It automatically tries to read metrics from online Macs and Linux computers over SSH.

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

The local Mac reports even when Tailscale is disconnected. Fleet Monitor reads `tailscale status --json` at launch, on refresh, and every 30 seconds. It excludes virtual Funnel ingress nodes.

For each online macOS or Linux peer, Fleet Monitor runs a read-only sampling script over a single SSH connection. It uses your existing OpenSSH configuration for the full Tailscale DNS name, connects to the peer's Tailscale IP, and requires a previously trusted host key and noninteractive access. It does not save passwords, accept new host keys, install services, or forward your SSH agent. No Tailscale API key is needed.

If a computer shows an SSH error, check that its SSH server is enabled (Remote Login on macOS) and that your account can already sign in from Terminal using the full MagicDNS name without a password prompt. Hover over its row for the hostname. Devices without supported monitoring access, including iPhones and iPads, show connection status only.

## What the numbers mean

- CPU is the non-idle percentage across all cores over each five-second interval. The sampler discards the initial average since boot.
- GPU is the device utilization reported by the graphics driver at sample time. A dash means the driver did not expose a reading. A zero is a measured value. On Linux the sampler checks NVIDIA and DRM reporting.
- On macOS, memory usage estimates anonymous, wired, and compressed memory minus purgeable pages. Linux uses total minus available memory. Memory and disk values use binary gigabytes.
- Network rates come from changes in interface byte counters. On Macs these cover Ethernet and Wi-Fi, excluding VPN tunnels to avoid double counting. Disk and battery information on Macs refreshes every 30 seconds.

Fleet Monitor records time, device ID, and the three percentages in `~/Library/Application Support/Fleet Monitor/history.sqlite`. It displays the most recent 24 hours and prunes older samples every five minutes while running. Gaps reflect missing observations. Quitting, pausing, and sleeping stop collection. There is no backfill.

## Troubleshooting

With the app closed, run `swift run FleetMonitor --probe` for a one-time check of discovery, sampling, and local history. This uses the same connections and records one live sample per available computer. The output includes actual device names and metrics. Remove identifying details before sharing any diagnostic output.
