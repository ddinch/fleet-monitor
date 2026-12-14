import Foundation

/// A short, on-demand sample. Reduce process data on the machine being inspected.
/// Only the CPU, GPU and RAM leaders and a few workload hints leave the machine.
enum ActivityProbe {
    static let mac = script(quick: false)
    static let quickMac = script(quick: true)

    private static func script(quick: Bool) -> String {
    #"""
    export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
    snapshot() {
        stamp=$(date +%s.%N)
        printf 'TIME %s\n' "$stamp"
        ps -Ac -o pid=,ppid=,time=,rss=,comm=
        ioreg -r -l -w 0 -d 2 -c IOAccelerator 2>/dev/null
    }
    leaders=$({
        snapshot
        # Reuse the live CPU meter only when fractional process timing works.
        case "\#(quick ? "quick" : "full"):$stamp" in
            (quick:*.[0-9]*) sleep 0.25; echo 'CPU live' ;;
            (*) iostat -C -n 0 -w 1 -c 2 | awk 'END {if ($3 ~ /^[0-9]+$/) print "CPU", 100-$3}' ;;
        esac
        snapshot
    } | awk '
        function client() {
            if (owner && key && measured) {
                if (pass == 1) before[owner,key] = ns
                else if ((owner,key) in before && ns >= before[owner,key]) gpu[owner] += ns-before[owner,key]
            }
            owner=measured=ns=0; key=""
        }
        /^TIME / {
            client(); pass++
            # Older date versions may leave a literal N in the fractional part.
            dt=($2 ~ /^[0-9]+[.][0-9]+$/) ? $2-t : 1
            t=$2; next
        }
        /^CPU / { busy=$2; next }
        $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+:[0-9.]+$/ {
            p=$1; split($3, v, ":"); secs=v[1]*60+v[2]
            pp=$2; kb=$4
            sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+[0-9:.]+[ \t]+[0-9]+[ \t]+/, "")
            if (pass==1) { start[p,$0]=secs; next }
            parent[p]=pp; rss[p]=kb
            name[p]=substr($0,1,80)
            if ((p,$0) in start && secs>=start[p,$0]) cpu[p]=secs-start[p,$0]
            next
        }
        /"Device Utilization %"=/ {
            split($0, s, /"Device Utilization %"=/)
            if (s[2]+0>peak[pass]) peak[pass]=s[2]+0
            hasGPU[pass]=1
        }
        /<class .*UserClient, id / {
            client(); split($0, s, /, id /); split(s[2], k, /,/); key=k[1]; next
        }
        /"IOUserClientCreator" = "pid / {
            split($0, s, /"pid /); owner=s[2]+0; next
        }
        /"AppUsage" = / {
            n=split($0, s, /"accumulatedGPUTime"=/)
            for(i=2;i<=n;i++) { measured=1; ns+=s[i]+0 }
        }
        END {
            client()
            if (pass!=2 || dt<=0 || busy=="") exit
            util=(hasGPU[1] && hasGPU[2]) ? (peak[1]+peak[2])/2 : "-"
            print "LOAD",busy,util
            for (p in name) {
                if (cpu[p]>cpu[c]) c=p
                if (gpu[p]>gpu[g]) g=p
                if (rss[p]>rss[m]) m=p
            }
            for (p in name) if (p==c || p==g || p==m) {
                print "TASK",p,rss[p],cpu[p]*100/dt,gpu[p]/10000000/dt,name[p]
                q=parent[p]
                for (i=0;i<8 && q>1;i++) {
                    if (name[q] ~ /^sshd(-session)?(:|$)/) { print "REMOTE",p,q; break }
                    if (name[q] ~ /^(codex|claude|agy|antigravity|antigravity-cli|Antigravity|xcodebuild|swift-build)$/) print "VIA",p,name[q]
                    q=parent[q]
                }
            }
        }')
    [ -n "$leaders" ] || exit 1
    printf '%s\n' "$leaders"
    printf 'PRESSURE %s\n' "$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null)"
    printf '%s\n' "$leaders" | while read -r kind pid a b c name; do
        case "$kind" in
        REMOTE)
            lsof -nP -a -p "$a" -iTCP -sTCP:ESTABLISHED -Fn 2>/dev/null |
                awk -v p="$pid" '
                    /^n(127[.]|\[::1\]:)/ { next }
                    /^n.*->/ { print "LINK",p,substr($0,2); if (++count==8) exit }'
            ;;
        TASK)
            case "$name" in
            [Pp]ython*|node|bun|ruby|deno)
                ps -p "$pid" -o args= | awk -v p="$pid" '
                    { for(i=2;i<=NF;i++) {
                        if ($i ~ /^-[ce]/ || $i=="--eval") exit
                        if ($i ~ /\.(py|rb|js|ts|mjs|cjs)$/ || $(i-1)=="-m") {
                            sub(/^.*\//,"",$i)
                            if ($i ~ /^[a-zA-Z0-9_.-]+$/) print "SCRIPT",p,substr($i,1,64)
                            exit
                        }
                    }}'
                lsof -nP -a -p "$pid" -d cwd,txt -Ffn 2>/dev/null | awk -v p="$pid" -F/ '
                    /^f/ { cwd=($0=="fcwd"); next }
                    /^n\// && cwd {
                        if (NF>2 && !(NF==3 && $2=="Users")) print "DIR",p,substr($NF,1,64)
                        cwd=0; next
                    }
                    /\/site-packages\/mlx\/|\/libmlx[.]/ { mlx=1 }
                    /\/_soundfile_data\/|\/libsndfile|\/torchaudio\// { audio=1 }
                    /\/site-packages\/torch\// { torch=1 }
                    END {
                        if(mlx) print "MLX",p
                        if(audio) print "AUDIO",p
                        if(torch) print "TORCH",p
                    }'
                ;;
            swift-frontend|rustc|clang*|ffmpeg|java)
                lsof -nP -a -p "$pid" -d cwd -Fn 2>/dev/null | awk -v p="$pid" -F/ '
                    /^n\// && NF>2 && !(NF==3 && $2=="Users") { print "DIR",p,substr($NF,1,64) }'
                ;;
            esac
            ;;
        esac
    done
    """#
    }

    static func command(for device: Device, quick: Bool = false) -> Sampler.Command? {
        guard device.canSample, device.platform == .macOS else { return nil }
        let mac = quick ? quickMac : self.mac
        if device.local { return .init(path: "/bin/sh", arguments: ["-c", mac]) }
        guard let options = Sampler.sshOptions(for: device) else { return nil }
        return Sampler.shell(mac, ssh: options)
    }

    struct Origin {
        let tool: String?
        let folder: String?
        var label: TaskLabel?
    }

    static func origin(for links: [String], device: Device) async throws -> Origin? {
        guard !device.local, !links.isEmpty, let address = device.address else { return nil }
        let connections = try await Discovery.runCommand(
            path: "/usr/sbin/lsof", arguments: ["-nP", "-a", "-c", "ssh", "-iTCP", "-sTCP:ESTABLISHED", "-Fpcn"],
            timeout: 2, maxBytes: 65_536)
        guard let pid = clientPID(links: links, address: address, connections: String(decoding: connections, as: UTF8.self))
        else { return nil }
        if let task = TaskLabels().match(localPID: pid) {
            return Origin(tool: task.agent.name, folder: nil, label: task)
        }
        let data = try await Discovery.runCommand(path: "/bin/sh", arguments: ["-c", launcher, "sh", String(pid)],
                                                  timeout: 2, maxBytes: 1024)
        let info = String(decoding: data, as: UTF8.self).split(separator: "\n")
        guard let tool = info.first else { return nil }
        let label = TaskAgent.allCases.first { $0.matches(String(tool)) }?.name
        return Origin(tool: label, folder: info.count == 2 ? ActivitySample.clean(String(info[1])) : nil)
    }

    /// Match both ends of the same live TCP connection. Only a locally observed
    /// ssh PID may be passed to the local inspection command.
    static func clientPID(links: [String], address: String, connections: String) -> Int32? {
        let expected = Set(links.prefix(8).compactMap { link -> String? in
            let ends = link.components(separatedBy: "->")
            guard ends.count == 2, ends[0].hasPrefix(address + ":") || ends[0].hasPrefix("[\(address)]:") else { return nil }
            return "n\(ends[1])->\(ends[0])"
        })
        guard !expected.isEmpty else { return nil }
        var match: Int32?
        var pid: Int32?
        var ssh = false
        for line in connections.split(separator: "\n") {
            if line.first == "p" { pid = Int32(line.dropFirst()); ssh = false }
            if line.first == "c" { ssh = line == "cssh" }
            if ssh, line.first == "n", expected.contains(String(line)), let pid, pid > 1 {
                // A forwarded connection may itself be SSH. Avoid guessing.
                if let match, match != pid { return nil }
                match = pid
            }
        }
        return match
    }

    static let launcher = #"""
    export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
    ps -Ac -o pid=,ppid=,comm= | awk -v p="$1" '
        {
            id=$1; parent[id]=$2
            sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/, "")
            name[id]=$0
        }
        END {
            if(name[p]!="ssh") exit 1
            for(i=0;i<6 && p>1;i++) {
                p=parent[p]
                if(name[p] ~ /^(codex|claude|agy|antigravity|antigravity-cli|Antigravity)$/) { print name[p]; exit }
            }
            print "ssh"
        }' || exit 1
    lsof -nP -a -p "$1" -d cwd -Fn 2>/dev/null | awk -F/ '
        /^n\// && NF>2 && !(NF==3 && $2=="Users") { print substr($NF,1,60) }'
    """#
}
