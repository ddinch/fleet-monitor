import Foundation

/// One read-only stream per device. Scripts contain no device names or user input.
/// The first interval seeds CPU/network counters so boot averages are discarded.
public enum Sampler {
    public static let interval = 5

    public struct Command: Equatable, Sendable {
        public let path: String
        public let arguments: [String]
        public let stdin: Data?

        public init(path: String, arguments: [String], stdin: Data? = nil) {
            self.path = path
            self.arguments = arguments
            self.stdin = stdin
        }
    }

    public static func command(for device: Device) -> Command? {
        guard device.canSample else { return nil }
        if device.local { return Command(path: "/bin/sh", arguments: ["-c", mac]) }
        guard let baseSSH = sshOptions(for: device) else { return nil }
        switch device.platform {
        case .macOS: return shell(mac, ssh: baseSSH)
        case .linux: return shell(linux, ssh: baseSSH)
        case .windows:
            // Standard built-in PowerShell read-only counters over stdin; no bypass flags, no installs,
            // works regardless of whether Windows OpenSSH defaults to cmd.exe or powershell.exe.
            return Command(
                path: "/usr/bin/ssh",
                arguments: ["-T"] + baseSSH + ["powershell.exe -NoProfile -NonInteractive -Command -"],
                stdin: Data((windows + "\n\n").utf8)
            )
        case .ios, .android, .other:
            return nil
        }
    }

    static func sshOptions(for device: Device) -> [String]? {
        guard device.canSample, !device.local, let ip = device.address else { return nil }
        let host = device.dns ?? ip
        return [
            "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oUpdateHostKeys=no",
            "-oClearAllForwardings=yes", "-oForwardAgent=no", "-oForwardX11=no",
            "-oPermitLocalCommand=no", "-oControlPath=none", "-oConnectTimeout=6",
            "-oServerAliveInterval=8", "-oServerAliveCountMax=2", "-oLogLevel=ERROR",
            "-oHostName=\(ip)", "-oHostKeyAlias=\(host)", "--", host,
        ]
    }

    static func shell(_ script: String, ssh: [String]) -> Command {
        let quoted = script.replacingOccurrences(of: "'", with: "'\\''")
        return Command(path: "/usr/bin/ssh", arguments: ["-nT"] + ssh + ["exec /bin/sh -c '\(quoted)'"])
    }

    // Fields: CPU, GPU, used/total memory, free/total disk, rx/tx, battery, AC,
    // uptime, load, core count, chip. Byte counters are sent as decimal integers.
    static let mac = #"""
    export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
    trap 'exit 0' PIPE HUP TERM INT
    chip=$(sysctl -n machdep.cpu.brand_string)
    total=$(sysctl -n hw.memsize)
    cores=$(sysctl -n hw.logicalcpu)
    boot=$(sysctl -n kern.boottime | awk '{print $4+0}')
    count=0
    up=0
    disk="- -"
    battery="- 1"
    iostat -C -n 0 -w \#(interval) | while read -r us sy idle load rest; do
        case "$idle" in ''|*[!0-9]*) continue ;; esac
        if [ $((count % 6)) -eq 0 ]; then
            meta=$({
                df -k /System/Volumes/Data 2>/dev/null
                printf '===B===\n'
                pmset -g batt 2>/dev/null
                printf '===T===\n'
                date +%s
            } | awk -v boot="$boot" '
                /^===B===$/ { sec=1; next }
                /^===T===$/ { sec=2; next }
                sec==0 && NR==2 { dfree=sprintf("%.0f", $4*1024); dtot=sprintf("%.0f", $2*1024) }
                sec==1 && !seenB { ac=($0 ~ /AC Power/) ? 1 : 0; seenB=1 }
                sec==1 && /[0-9]+%/ { match($0, /[0-9]+%/); b=substr($0, RSTART, RLENGTH-1) }
                sec==2 { now=$1+0 }
                END {
                    if (dfree=="") { dfree="-"; dtot="-" }
                    if (b=="") b="-"
                    u = (now > boot) ? (now - boot) : 0
                    printf "%s %s %s %d %.0f\n", dfree, dtot, b, ac+0, u
                }')
            set -- $meta
            if [ $# -ge 5 ]; then
                disk="$1 $2"
                battery="$3 $4"
                up="$5"
            fi
        else
            up=$((up + \#(interval)))
        fi
        if [ "$count" -eq 0 ]; then
            net=$(netstat -ibn | awk '$1 ~ /^en[0-9]+$/ && $3 ~ /^<Link/ {rx+=$(NF-4); tx+=$(NF-1); found=1} END {if (found) printf "%.0f %.0f", rx, tx}')
            printf 'NET %s\n' "$net" || exit
        else
            metrics=$({
                vm_stat
                printf '===N===\n'
                netstat -ibn
                printf '===G===\n'
                ioreg -r -d 1 -c IOAccelerator -w 0
            } | awk '
                /^===N===$/ { sec=1; next }
                /^===G===$/ { sec=2; next }
                sec==0 && /page size of/ { size=$8+0 }
                sec==0 && /^Anonymous pages:/ { anon=$3+0 }
                sec==0 && /^Pages wired down:/ { wired=$4+0 }
                sec==0 && /^Pages purgeable:/ { purge=$3+0 }
                sec==0 && /^Pages occupied by compressor:/ { comp=$5+0 }
                sec==1 && $1 ~ /^en[0-9]+$/ && $3 ~ /^<Link/ { rx+=$(NF-4); tx+=$(NF-1); hasNet=1 }
                sec==2 && index($0, "\"Device Utilization %\"=") {
                    split($0, parts, "\"Device Utilization %\"=")
                    n=parts[2]+0
                    if (!hasGpu || n>peak) peak=n
                    hasGpu=1
                }
                END {
                    g = hasGpu ? sprintf("%.0f", peak) : "-"
                    if (size && wired) {
                        used = anon + wired + comp - purge
                        if (used < 0) used = 0
                        m = sprintf("%.0f", used * size)
                    } else {
                        m = "-"
                    }
                    nstr = hasNet ? sprintf("%.0f %.0f", rx, tx) : "- -"
                    printf "%s %s %s\n", g, m, nstr
                }')
            set -- $metrics
            gpu="${1:--}"
            mem="${2:--}"
            net="${3:--} ${4:--}"
            printf 'FM1 %s %s %s %s %s %s %s %s %s %s %s\n' "$((100-idle))" "$gpu" "$mem" "$total" "$disk" "$net" "$battery" "$up" "$load" "$cores" "$chip" || exit
        fi
        count=$((count+1))
    done
    """#

    static let linux = #"""
    export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
    trap 'exit 0' PIPE HUP TERM INT
    chip=$(awk -F ': ' '/^model name/ {print $2; exit}' /proc/cpuinfo)
    [ -n "$chip" ] || chip=$(uname -m)
    cores=$(getconf _NPROCESSORS_ONLN)
    has_nv=0
    command -v nvidia-smi >/dev/null 2>&1 && has_nv=1
    count=0
    disk="- -"
    lastTicks=""
    lastBusy=""
    while :; do
        if [ $((count % 6)) -eq 0 ]; then
            disk=$(df -Pk / 2>/dev/null | awk 'NR==2 {printf "%.0f %.0f", $4*1024, $2*1024}')
            [ -n "$disk" ] || disk="- -"
        fi
        snap=$(awk '
            FILENAME == "/proc/stat" && FNR == 1 {
                busy = $2 + $3 + $4 + $7 + $8 + $9
                ticks = busy + $5 + $6
            }
            FILENAME == "/proc/net/dev" && /:/ && !/lo:/ {
                line = $0
                sub(/^[^:]*:[ \t]*/, "", line)
                split(line, f, /[ \t]+/)
                rx += f[1]
                tx += f[9]
                hasNet = 1
            }
            FILENAME == "/proc/meminfo" {
                if ($1 == "MemTotal:") { mt = $2; hasMt = 1 }
                else if ($1 == "MemAvailable:") { ma = $2; hasMa = 1 }
            }
            FILENAME == "/proc/uptime" && FNR == 1 { up = $1 }
            FILENAME == "/proc/loadavg" && FNR == 1 { ld = $1 }
            END {
                if (hasMt && hasMa && mt > 0) {
                    used = mt - ma
                    if (used < 0) used = 0
                    mstr = sprintf("%.0f %.0f", used * 1024, mt * 1024)
                } else {
                    mstr = "- -"
                }
                nstr = hasNet ? sprintf("%.0f %.0f", rx, tx) : "- -"
                printf "%.0f %.0f %s %s %s %s\n", ticks, busy, mstr, nstr, (up == "" ? "0" : up), (ld == "" ? "-" : ld)
            }
        ' /proc/stat /proc/net/dev /proc/meminfo /proc/uptime /proc/loadavg)
        set -- $snap
        ticks="${1:-0}"
        busy="${2:-0}"
        memUsed="${3:--}"
        memTotal="${4:--}"
        rx="${5:--}"
        tx="${6:--}"
        up="${7:-0}"
        load="${8:--}"
        if [ -z "$lastTicks" ]; then
            if [ "$rx" != "-" ] && [ "$tx" != "-" ]; then
                printf 'NET %s %s\n' "$rx" "$tx" || exit
            fi
        elif [ "$ticks" -gt "$lastTicks" ]; then
            cpu=$(((busy-lastBusy)*100/(ticks-lastTicks)))
            gpu="-"
            if [ "$has_nv" -eq 1 ]; then
                peak=""
                while read -r val; do
                    case "$val" in
                        ''|*[!0-9]*) continue ;;
                    esac
                    if [ -z "$peak" ] || [ "$val" -gt "$peak" ]; then peak=$val; fi
                done <<EOF
    $(nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>/dev/null)
    EOF
                [ -n "$peak" ] && gpu="$peak"
            fi
            if [ "$gpu" = "-" ]; then
                peak=""
                for file in /sys/class/drm/card*/device/gpu_busy_percent; do
                    if [ -r "$file" ]; then
                        read -r val < "$file"
                        case "$val" in
                            ''|*[!0-9]*) continue ;;
                        esac
                        if [ -z "$peak" ] || [ "$val" -gt "$peak" ]; then peak=$val; fi
                    fi
                done
                [ -n "$peak" ] && gpu="$peak"
            fi
            printf 'FM1 %s %s %s %s %s %s %s - - %s %s %s %s\n' "$cpu" "$gpu" "$memUsed" "$memTotal" "$disk" "$rx" "$tx" "$up" "$load" "$cores" "$chip" || exit
        fi
        lastTicks=$ticks
        lastBusy=$busy
        count=$((count+1))
        sleep \#(interval)
    done
    """#

    // Practical read-only Windows metrics via standard built-in CIM and .NET counters.
    // No execution-policy bypass flags, no installations, no modifications, no fake zero metrics.
    static let windows = #"""
    & {
        $ErrorActionPreference = 'SilentlyContinue'
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $out = [Console]::Out
        $cpuInfo = Get-CimInstance -ClassName Win32_Processor | Select-Object -First 1
        $chip = if ($cpuInfo -and $cpuInfo.Name) { ($cpuInfo.Name -replace '\s+', ' ').Trim() } else { 'Windows PC' }
        $cores = [Environment]::ProcessorCount
        if ($cores -lt 1) { $cores = 1 }
        $nvCmd = Get-Command nvidia-smi -ErrorAction SilentlyContinue
        $nvPath = if ($nvCmd) { $nvCmd.Source } else { $null }
        $osInit = Get-CimInstance -ClassName Win32_OperatingSystem
        $boot = if ($osInit -and $osInit.LastBootUpTime) { $osInit.LastBootUpTime } else { Get-Date }
        $lastProc = $null
        $lastTs = $null
        $diskStr = '- -'
        $battStr = '- 1'
        $count = 0

        function Get-NetBytes {
            $rx = [uint64]0
            $tx = [uint64]0
            $found = $false
            foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
                if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
                $t = $nic.NetworkInterfaceType
                if ($t -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Loopback -or
                    $t -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Tunnel) { continue }
                if ($nic.Description -match 'Tailscale|WireGuard|Loopback') { continue }
                try {
                    $st = $nic.GetIPStatistics()
                    $rx += [uint64][math]::Max([int64]0, $st.BytesReceived)
                    $tx += [uint64][math]::Max([int64]0, $st.BytesSent)
                    $found = $true
                } catch {}
            }
            if ($found) { return ('{0} {1}' -f $rx.ToString($inv), $tx.ToString($inv)) }
            return '- -'
        }

        function Get-GpuPeak {
            if ($nvPath) {
                $peak = $null
                foreach ($line in (& $nvPath --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>$null)) {
                    $s = $line.Trim()
                    if ($s -match '^\d+$') {
                        $v = [int]$s
                        if ($null -eq $peak -or $v -gt $peak) { $peak = $v }
                    }
                }
                if ($null -ne $peak) { return ([math]::Min(100, $peak)).ToString($inv) }
            }
            # An idle GPU can have no active engines. Check again on the next sample.
            $rows = Get-CimInstance -ClassName Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine
            $byEngine = @{}
            foreach ($r in $rows) {
                if ($null -eq $r.UtilizationPercentage) { continue }
                $key = $r.Name -replace '^pid_\d+_', ''
                $byEngine[$key] = ([double]$byEngine[$key]) + ([double]$r.UtilizationPercentage)
            }
            if ($byEngine.Count -eq 0) { return '-' }
            $peak = 0.0
            foreach ($v in $byEngine.Values) {
                if ($v -gt $peak) { $peak = $v }
            }
            return ([math]::Min(100.0, [math]::Round($peak))).ToString($inv)
        }

        while ($true) {
            if (($count % 6) -eq 0) {
                try {
                    $drv = [System.IO.DriveInfo]::new($env:SystemDrive)
                    if ($drv.IsReady -and $drv.TotalSize -gt 0) {
                        $diskStr = '{0} {1}' -f ([int64]$drv.AvailableFreeSpace).ToString($inv), ([int64]$drv.TotalSize).ToString($inv)
                    }
                } catch { $diskStr = '- -' }
                $bat = Get-CimInstance -ClassName Win32_Battery | Select-Object -First 1
                if ($bat -and $null -ne $bat.EstimatedChargeRemaining) {
                    $pct = [math]::Max(0, [math]::Min(100, [int]$bat.EstimatedChargeRemaining))
                    $ac = if ($bat.BatteryStatus -in 2, 6, 7, 8, 9) { 1 } else { 0 }
                    $battStr = '{0} {1}' -f $pct.ToString($inv), $ac.ToString($inv)
                } else {
                    $battStr = '- 1'
                }
            }

            $perf = Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_Processor -Filter "Name='_Total'"
            $netStr = Get-NetBytes

            if ($null -eq $lastTs) {
                if ($perf) {
                    $lastProc = [uint64]$perf.PercentProcessorTime
                    $lastTs = [uint64]$perf.Timestamp_Sys100NS
                }
                try {
                    if ($netStr -ne '- -') { $out.Write("NET $netStr`n"); $out.Flush() }
                } catch { break }
            } elseif ($perf) {
                $curProc = [uint64]$perf.PercentProcessorTime
                $curTs = [uint64]$perf.Timestamp_Sys100NS
                $dt = $curTs - $lastTs
                if ($dt -gt 0 -and $curProc -ge $lastProc) {
                    $dp = $curProc - $lastProc
                    $cpu = [math]::Max(0.0, [math]::Min(100.0, (1.0 - ([double]$dp / [double]$dt)) * 100.0))
                    $os = Get-CimInstance -ClassName Win32_OperatingSystem
                    if ($os -and $os.TotalVisibleMemorySize -gt 0) {
                        $memTot = ([double]$os.TotalVisibleMemorySize) * 1024.0
                        $memFree = ([double]$os.FreePhysicalMemory) * 1024.0
                        $memUsed = [math]::Max(0.0, [math]::Min($memTot, $memTot - $memFree))
                        $gpuStr = Get-GpuPeak
                        $up = [int64][math]::Max(0, ((Get-Date) - $boot).TotalSeconds)
                        $line = 'FM1 {0} {1} {2} {3} {4} {5} {6} {7} - {8} {9}' -f `
                            $cpu.ToString('F1', $inv), $gpuStr, `
                            ([math]::Round($memUsed)).ToString('F0', $inv), `
                            ([math]::Round($memTot)).ToString('F0', $inv), `
                            $diskStr, $netStr, $battStr, $up.ToString($inv), `
                            $cores.ToString($inv), $chip
                        try { $out.Write($line + "`n"); $out.Flush() } catch { break }
                    }
                }
                $lastProc = $curProc
                $lastTs = $curTs
            }
            $count++
            Start-Sleep -Seconds \#(interval)
        }
    }
    """#
}
