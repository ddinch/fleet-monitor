import Foundation

/// One read-only stream per device. Scripts contain no device names or user input.
/// The first iostat line is a boot average, so use it only to seed network counters.
public enum Sampler {
    public static let interval = 5

    public static func command(for device: Device) -> (path: String, arguments: [String])? {
        guard device.canSample else { return nil }
        if device.local { return ("/bin/sh", ["-c", mac]) }
        guard let ip = device.address else { return nil }
        let host = device.dns ?? ip
        let script = device.os == "linux" ? linux : mac
        let quoted = script.replacingOccurrences(of: "'", with: "'\\''")
        return ("/usr/bin/ssh", [
            "-nT", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oUpdateHostKeys=no",
            "-oClearAllForwardings=yes", "-oForwardAgent=no", "-oForwardX11=no",
            "-oPermitLocalCommand=no", "-oControlPath=none", "-oConnectTimeout=6",
            "-oServerAliveInterval=8", "-oServerAliveCountMax=2", "-oLogLevel=ERROR",
            "-oHostName=\(ip)", "-oHostKeyAlias=\(host)", "--", host,
            "exec /bin/sh -c '\(quoted)'",
        ])
    }

    // Fields: CPU, GPU, used/total memory, free/total disk, rx/tx, battery, AC,
    // uptime, load, core count, chip. Byte counters are sent as decimal integers.
    static let mac = #"""
    export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
    trap 'exit 0' PIPE
    chip=$(sysctl -n machdep.cpu.brand_string)
    total=$(sysctl -n hw.memsize)
    cores=$(sysctl -n hw.logicalcpu)
    boot=$(sysctl -n kern.boottime | awk '{print $4+0}')
    count=0
    iostat -C -n 0 -w \#(interval) | while read -r us sy idle load rest; do
        case "$idle" in ''|*[!0-9]*) continue ;; esac
        if [ $((count % 6)) -eq 0 ]; then
            disk=$(df -k /System/Volumes/Data | awk 'NR==2 {printf "%.0f %.0f", $4*1024, $2*1024}')
            battery=$(pmset -g batt | awk 'NR==1 {ac=($0 ~ /AC Power/)} /[0-9]+%/ {match($0, /[0-9]+%/); b=substr($0,RSTART,RLENGTH-1)} END {print (b==""?"-":b), ac+0}')
        fi
        net=$(netstat -ibn | awk '$1 ~ /^en[0-9]+$/ && $3 ~ /^<Link/ {rx+=$(NF-4); tx+=$(NF-1); found=1} END {if (found) printf "%.0f %.0f", rx, tx}')
        if [ "$count" -eq 0 ]; then
            printf 'NET %s\n' "$net" || exit
        else
            mem=$(vm_stat | awk '
                /page size of/ {size=$8}
                /^Anonymous pages:/ {anon=$3+0}
                /^Pages wired down:/ {wired=$4+0}
                /^Pages purgeable:/ {purge=$3+0}
                /^Pages occupied by compressor:/ {compressed=$5+0}
                END {if (size && wired) printf "%.0f", (anon+wired+compressed-purge)*size}')
            gpu=$(ioreg -r -d 1 -c IOAccelerator -w 0 | awk -F '"Device Utilization %"=' '
                NF>1 {n=$2+0; if (!seen || n>peak) peak=n; seen=1}
                END {if(seen) print peak; else print "-"}')
            now=$(date +%s)
            [ -n "$disk" ] || disk="- -"
            [ -n "$net" ] || net="- -"
            printf 'FM1 %s %s %s %s %s %s %s %s %s %s %s\n' "$((100-idle))" "$gpu" "$mem" "$total" "$disk" "$net" "$battery" "$((now-boot))" "$load" "$cores" "$chip" || exit
        fi
        count=$((count+1))
    done
    """#

    static let linux = #"""
    export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
    trap 'exit 0' PIPE
    chip=$(awk -F ': ' '/^model name/ {print $2; exit}' /proc/cpuinfo)
    [ -n "$chip" ] || chip=$(uname -m)
    cores=$(getconf _NPROCESSORS_ONLN)
    while :; do
        read -r name user nice sys idle wait irq soft steal rest < /proc/stat
        busy=$((user+nice+sys+irq+soft+steal))
        ticks=$((busy+idle+wait))
        net=$(awk -F '[: ]+' '/:/ && !/lo:/ {gsub(/^ +/,""); rx+=$2; tx+=$10} END {printf "%.0f %.0f",rx,tx}' /proc/net/dev)
        if [ -z "$lastTicks" ]; then
            printf 'NET %s\n' "$net" || exit
        elif [ "$ticks" -gt "$lastTicks" ]; then
            cpu=$(((busy-lastBusy)*100/(ticks-lastTicks)))
            gpu=-
            if command -v nvidia-smi >/dev/null; then
                gpu=$(nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits | awk '/^[0-9]+$/ {if ($1>p) p=$1; seen=1} END {print (seen?p+0:"-")}')
            else
                for file in /sys/class/drm/card*/device/gpu_busy_percent; do
                    if [ -r "$file" ]; then read -r gpu < "$file"; break; fi
                done
            fi
            mem=$(awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {if (a) printf "%.0f %.0f",(t-a)*1024,t*1024}' /proc/meminfo)
            disk=$(df -Pk / | awk 'NR==2 {printf "%.0f %.0f",$4*1024,$2*1024}')
            [ -n "$disk" ] || disk="- -"
            read -r up rest < /proc/uptime
            read -r load rest < /proc/loadavg
            printf 'FM1 %s %s %s %s %s - - %s %s %s %s\n' "$cpu" "$gpu" "$mem" "$disk" "$net" "$up" "$load" "$cores" "$chip" || exit
        fi
        lastTicks=$ticks
        lastBusy=$busy
        sleep \#(interval)
    done
    """#
}
