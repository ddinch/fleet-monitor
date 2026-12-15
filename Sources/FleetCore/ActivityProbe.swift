import Darwin
import Foundation

/// A short, on-demand sample. Reduce process data on the machine being inspected.
/// Only the CPU, GPU and RAM leaders and a few workload hints leave the machine.
enum ActivityProbe {
    static let mac = script(quick: false)
    static let fullContext = script(quick: false, context: true)
    static let quickMac = script(quick: true, context: true)
    private static let busyMac = script(quick: true, context: true, longerCPUWindow: true)

    /// RSS can include shared pages and misses compressed memory. Use macOS's
    /// physical footprint for readable local processes. Only send bounded
    /// numeric pairs to the local reducer, never to SSH or an agent.
    static func footprints() -> Data {
        var pids = [Int32](repeating: 0, count: 8192)
        let capacity = Int32(pids.count * MemoryLayout<Int32>.stride)
        let count = proc_listallpids(&pids, capacity)
        guard count > 0 else { return Data() }
        var measured = [(pid: Int32, kb: UInt64)]()
        for pid in pids.prefix(Int(count)) where pid > 1 {
            var info = rusage_info_v2()
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            if status == 0, info.ri_phys_footprint >= 16 * 1024 * 1024 {
                measured.append((pid, info.ri_phys_footprint / 1024))
            }
        }
        let rows = measured.sorted { $0.kb > $1.kb }.prefix(120)
        return Data(rows.map { "MEM \($0.pid) \($0.kb)\n" }.joined().utf8)
    }


    // Inspect marker names only in a development job's working directory
    // and up to two parents. Never send a path or file contents to the viewer.
    static let project = #"""
    project() (
        [ -n "$HOME" ] || return
        dir=$1
        for depth in 0 1 2; do
            case "$dir" in
                "$HOME"|"$HOME"/Desktop|"$HOME"/Desktop/*|"$HOME"/Documents|"$HOME"/Documents/*|\
                "$HOME"/Downloads|"$HOME"/Downloads/*|"$HOME"/Library|"$HOME"/Library/*) return ;;
                "$HOME"/*) ;;
                *) return ;;
            esac
            [ -d "$dir" ] && [ ! -L "$dir" ] || return
            kind=""
            title=${dir##*/}
            if [ -f "$dir/Package.swift" ]; then kind=swift
            elif [ -f "$dir/Cargo.toml" ]; then kind=rust
            elif [ -f "$dir/pyproject.toml" ]; then kind=python
            elif [ -f "$dir/package.json" ]; then kind=node
            elif [ -e "$dir/.git" ]; then kind=git
            fi
            # Bound the search and reject multiple Xcode projects.
            if [ -z "$kind" ]; then
                marker=$(ls -1fq "$dir" 2>/dev/null | awk '
                    NR>128 {many=1; exit}
                    /[.]xcodeproj$/ {hit=$0; n++}
                    END {if(!many && n==1) print hit}')
                if [ -n "$marker" ] && [ -d "$dir/$marker" ] && [ ! -L "$dir/$marker" ]; then
                    kind=xcode
                    title=${marker%.xcodeproj}
                fi
            fi
            if [ -n "$kind" ]; then
                case "$title" in
                    ""|[!a-zA-Z0-9]*|*[!a-zA-Z0-9._+\ -]*) return ;;
                esac
                printf 'PROJECT %s %s %.48s\n' "$pid" "$kind" "$title"
                return
            fi
            dir=${dir%/*}
        done
    )
    describe_directory() {
        found=$(project "$1")
        if [ -n "$found" ]; then
            printf '%s\n' "$found"
        else
            # Scratch folder names may contain the beginning of a chat.
            case "$1" in
                */.t3/scratch/*|"$HOME"/Desktop/*|"$HOME"/Documents/*|"$HOME"/Downloads/*|"$HOME"/Library/*) return 0 ;;
                /*/*/*) printf 'DIR %s %.64s\n' "$pid" "${1##*/}" ;;
            esac
        fi
    }
    """#

    private static func script(quick: Bool, context: Bool = false, longerCPUWindow: Bool = false) -> String {
    #"""
    export LC_ALL=C PATH=/usr/bin:/bin:/usr/sbin:/sbin
    \#(project)
    \#(deadline)
    snapshot() {
        stamp=$(date +%s.%N)
        printf 'TIME %s\n' "$stamp"
        # comm can be a rewritten argv[0]. Only ucomm supplies display names.
        ps -A -o pid=,ppid=,time=,rss=,ucomm=,comm=
        ioreg -r -l -w 0 -d 2 -c IOAccelerator 2>/dev/null
    }
    pressure=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null)
    leaders=$({
        if [ "$1" = footprints ]; then cat; fi
        snapshot
        # Reuse the live CPU meter only when fractional process timing works.
        case "\#(quick ? "quick" : "full"):$stamp" in
            (quick:*.[0-9]*) sleep \#(longerCPUWindow ? "0.18" : "0.08"); echo 'CPU live' ;;
            (*) iostat -C -n 0 -w 1 -c 2 | awk 'END {if ($3 ~ /^[0-9]+$/) print "CPU", 100-$3}' ;;
        esac
        snapshot
    } | awk -v probe="$$" -v detailed=\#(context ? 1 : 0) -v pressure="$pressure" -v liveCPU="FLEET_LIVE_CPU" '
        \#(contextProbe)
        # The render hosts are shared. Keep them in Simulator totals without
        # assigning one host to any particular simulated device.
        function family(p,   q,depth,root,host) {
            root=p
            if (simCount && name[p] ~ /^(SimMetalHost|SimRenderServer)$/) root=sim
            for (q=p; q>1 && depth++<12 && (q in name); q=parent[q]) {
                if (q==probe) return 0
                if (name[q]=="launchd_sim") { runtime[p]=q; return sim }
                if (bundle[p]!="" && bundle[p]==bundle[q]) root=q
                if (p!=q && mainApp[q] && !appParent[p]) appParent[p]=q
                if (name[p] ~ /^(clang|clang[+][+]|swiftc|swift-frontend|ld|codesign)$/ &&
                    name[q] ~ /^(swift-build|xcodebuild)$/) root=q
            }
            # launchd can start a bundled service outside the app process tree.
            if (bundle[p]!="" && !mainApp[p] && !appParent[p] && appCountByPath[bundle[p]]==1) {
                host=appByPath[bundle[p]]
                if (stable(p) && stable(host)) root=appParent[p]=host
            }
            # Group a pool of workers forked from the same executable. A
            # common shell or launcher alone is never a grouping key.
            if (root==p && !bundle[p] && pool[parent[p]]>=2 && executable[p]==executable[parent[p]] &&
                stable(p) && stable(parent[p])) root=parent[p]
            return root
        }
        function rank(p,values,order,   i,j) {
            for(i=1;i<=3;i++) if (!order[i] || values[p]>values[order[i]] ||
                    (values[p]==values[order[i]] && p+0<order[i]+0)) {
                for(j=3;j>i;j--) order[j]=order[j-1]
                order[i]=p; break
            }
        }
        function client() {
            if (owner && key && measured) {
                if (pass == 1) before[owner,key] = ns
                else if ((owner,key) in before && ns >= before[owner,key]) gpu[owner] += ns-before[owner,key]
            }
            owner=measured=ns=0; key=""
        }
        /^MEM [0-9]+ [0-9]+$/ && !pass { footprint[$2]=$3; next }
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
            sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+[0-9:.]+[ \t]+[0-9]+[ \t]/, "")
            # macOS pads ucomm to MAXCOMLEN (16 bytes). Never expose a
            # suffix from comm, even if it starts with a real executable.
            kernel=substr($0,1,16); sub(/[ \t]+$/,"",kernel)
            if (!kernel) next
            path=substr($0,18)
            base=path; sub(/^.*\//,"",base)
            prefix=substr(base,1,16); sub(/[ \t]+$/,"",prefix)
            $0=(path ~ /^\// && prefix==kernel ? path : kernel)
            isSim=(index($0,"/CoreSimulator/Devices/") && index($0,"/data/Containers/Bundle/Application/") &&
                $0 ~ /[.]app\/[^\/]+$/)
            if (pass==2) {
                executable[p]=$0
                if (match($0, /[.]app\/Contents\//)) {
                    bundle[p]=substr($0,1,RSTART)
                    mainApp[p]=(substr($0,RSTART+RLENGTH) ~ /^MacOS\/[^\/]+$/)
                }
                if (isSim) simulated[p]=1
            } else initial[p]=$0
            # Match long UI test runner names internally on both passes.
            # Simulated process names are reduced to a generic display name below.
            $0=(isSim && base ~ /UITests-Runner$/ ? base : kernel)
            if (pass==1) { start[p,$0]=secs; next }
            parent[p]=pp; rss[p]=kb
            name[p]=substr($0,1,80)
            if (name[p]=="launchd_sim") {if (!sim || p+0<sim+0) sim=p; simCount++}
            if (initial[p]==executable[p] && (p,$0) in start && secs>=start[p,$0]) cpu[p]=secs-start[p,$0]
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
                if (mainApp[p] && stable(p)) {
                    appCountByPath[bundle[p]]++
                    appByPath[bundle[p]]=p
                }
                if (stable(p) && stable(parent[p]) && executable[p]==executable[parent[p]]) pool[parent[p]]++
            }
            for (p in name) {
                root=family(p)
                if (!root) continue
                total[root]+=cpu[p]
                if (cpu[p]>cpu[worker[root]] || (cpu[p]==cpu[worker[root]] && p+0<worker[root]+0)) worker[root]=p
                # Sum physical footprints only. Remote RSS is per-process
                # and can count the same shared memory many times.
                if ((p in footprint) && ((p,name[p]) in start)) {
                    physical[root]+=footprint[p]; measuredCount[root]++
                }
                if (name[root]=="launchd_sim") {
                    simulator[p]=root
                    if (name[p] ~ /^(SimMetalHost|SimRenderServer)$/) drawing[root]+=cpu[p]
                    if (simulated[p] && runtime[p]) {
                        device=runtime[p]
                        appTime+=cpu[p]
                        if (name[p] ~ /.+UITests-Runner$/) {
                            if (device in runner) ambiguous=1
                            runner[device]=name[p]
                        } else {
                            if ((appCount && app!=name[p]) || (device in installed)) ambiguous=1
                            installed[device]=app=name[p]; appCount++
                        }
                    }
                }
                memory[p]=rss[p]
                if (p!=root) grouped[root]=1
                if (gpu[p]>0 && initial[p]==executable[p] && ((p,name[p]) in start)) rank(p,gpu,graphics)
                else gpu[p]=0
            }
            # Xcode runs UI tests in a second app. Require a matching
            # executable on that same simulated device before pairing it.
            for (device in runner) {
                if (!(device in installed) || runner[device] != (installed[device] "UITests-Runner")) ambiguous=1
                else uiTests=1
            }
            for (p in total) if (total[p]>0) rank(p,total,processors)
            for (p in memory) {
                if (p in physical) memory[p]=physical[p]
                else if (p in footprint) continue
                if (memory[p]>0) rank(p,memory,residents)
            }
            c=processors[1]; m=residents[1]; g=graphics[1]
            if (graphics[2] && gpu[graphics[2]]>=gpu[g]*0.65) keep[graphics[2]]=1
            # Spend at most one descriptor check on a substantial active
            # task. Never inspect a memory-only leader or an idle app.
            load=(busy=="live" ? liveCPU+0 : busy+0)
            if (detailed && pressure!=4 && !(pressure==2 && load<70 && util+0<70)) {
                if (util+0>=40 && util+0>=load) {
                    if (gpu[g]/10000000/dt>=util*0.25) {target=g; active=g; metric="GPU"}
                } else if ((total[c]/dt>=0.9 || (load>=15 && total[c]/dt>=0.35)) &&
                           cpu[worker[c]]>=total[c]*0.25) {
                    target=c; active=worker[c]; metric="CPU"
                }
                if (target && stable(target)) caller=evidence(active)
            }
            for (i=1;i<=3;i++) {
                if (processors[i] && total[processors[i]]/dt>=0.05) keep[processors[i]]=1
                if (residents[i] && memory[residents[i]]>=131072) keep[residents[i]]=1
            }
            for (p in name) if (p==c || p==g || p==m || keep[p]) {
                # Secondary contributors need no additional shell probes.
                display=(simulated[p] ? "Simulator app" : name[p])
                # With a connected client only that client should receive
                # launch enrichment. Never merge the server and client scripts.
                enrich=(p==c || p==g || p==m) && !(p==target && caller)
                print (enrich ? "TASK" : "PEER"),p,rss[p],cpu[p]*100/dt,gpu[p]/10000000/dt,display
                if (grouped[p]) print "GROUP",p,total[p]*100/dt
                if (physical[p]) print "FOOTPRINT",p,physical[p],measuredCount[p]
                if (!(p in total)) print "MEMBER",p
                if (simulator[p] && !ambiguous && appCount>0 &&
                    (p==sim || simulated[p] || name[p] ~ /^(SimMetalHost|SimRenderServer)$/)) {
                    print "SIMAPP",p,appCount,app
                    if (uiTests) print "UITEST",p
                }
                if (p==sim && total[p]>0)
                    print "SIMCPU",p,appTime*100/total[p],drawing[p]*100/total[p]
                if (stable(p)) {
                    host=appParent[p]
                    if (stable(host) && name[host]!=name[p]) {
                        if (bundle[p]==bundle[host]) print "OWNER",p,name[host]
                        else print "ANCESTOR",p,name[host]
                    }
                    w=worker[p]
                    if (w!=p && stable(w) && name[w]!=name[p] && cpu[w]>0 && cpu[w]>=total[p]*0.25)
                        print "WORKER",p,w,name[w]
                }
                if (p!=c && p!=g && p!=m) continue
                actor=p
                if (p==target && stable(p) && stable(active)) {
                    print "EVIDENCE",p,metric
                    if (readType) print "READTYPE",p,readType
                    if (writeType) print "WRITETYPE",p,writeType
                    if (updateType) print "UPDATETYPE",p,updateType
                    if (modelMapped) print "MAPPEDMODEL",p
                    if (caller) {
                        actor=caller
                        print "CLIENT",p,actor,name[actor]
                    }
                }
                q=parent[actor]
                for (i=0;i<8 && q>1;i++) {
                    if (name[q] ~ /^sshd(-session)?(:|$)/) { print "REMOTE",p,q; break }
                    if (name[q] ~ /^(codex|claude|agy|antigravity|antigravity-cli|Antigravity|xcodebuild|swift-build)$/ && !via[p]++) print "VIA",p,name[q]
                    q=parent[q]
                }
            }
        }')
    [ -n "$leaders" ] || exit 1
    printf '%s\n' "$leaders"
    printf 'PRESSURE %s\n' "$pressure"
    printf '%s\n' "$leaders" | while read -r kind pid a b c name; do
        case "$kind" in
        REMOTE)
                \#(boundedLSOF) -nP -a -p "$a" -iTCP -sTCP:ESTABLISHED -Fn 2>/dev/null |
                awk -v p="$pid" '
                    /^n(127[.]|\[::1\]:)/ { next }
                    /^n.*->/ { print "LINK",p,substr($0,2); if (++count==8) exit }'
            ;;
        TASK|CLIENT)
            actor=$pid
            if [ "$kind" = CLIENT ]; then
                actor=$a
                name=$b
            fi
            case "$name" in
            [Pp]ython*|node|bun|ruby|deno)
                ps -p "$actor" -o args= | awk -v p="$pid" '
                    { for(i=2;i<=NF;i++) {
                        if ($i ~ /^-[ce]/ || $i=="--eval") exit
                        if ($i ~ /\.(py|rb|js|ts|mjs|cjs)$/ || $(i-1)=="-m") {
                            sub(/^.*\//,"",$i)
                            if ($i ~ /^[a-zA-Z0-9_.-]+$/) print "SCRIPT",p,substr($i,1,64)
                            exit
                        }
                    }}'
                \#(boundedLSOF) -nP -a -p "$actor" -d cwd,txt -Ffn 2>/dev/null | awk -v p="$pid" -F/ '
                    /^f/ { cwd=($0=="fcwd"); next }
                    /^n\// && cwd {
                        if (NF>2 && !(NF==3 && $2=="Users")) print "CWD " substr($0,2)
                        cwd=0; next
                    }
                    /\/site-packages\/mlx\/|\/libmlx[.]/ { mlx=1 }
                    /\/_soundfile_data\/|\/libsndfile|\/torchaudio\// { audio=1 }
                    /\/site-packages\/torch\// { torch=1 }
                    END {
                        if(mlx) print "MLX",p
                        if(audio) print "AUDIO",p
                        if(torch) print "TORCH",p
                    }' | while IFS= read -r hint; do
                        case "$hint" in
                            "CWD "*) describe_directory "${hint#CWD }" ;;
                            *) printf '%s\n' "$hint" ;;
                        esac
                    done
                ;;
            BambuStudio)
                # The GUI normally has a log directory as its cwd. Only a
                # measured command-line slice is evidence of a print job.
                ps -p "$actor" -o args= | awk -v p="$pid" '
                    { for(i=2;i<=NF;i++) if ($i=="--slice") { print "SLICE",p; exit } }'
                ;;
            swift-frontend|swiftc|swift-build|xcodebuild|rustc|clang*|ffmpeg|java|codex|claude|agy|antigravity*)
                \#(boundedLSOF) -nP -a -p "$actor" -d cwd -Fn 2>/dev/null | while IFS= read -r entry; do
                    case "$entry" in
                        n/*/*/*) describe_directory "${entry#n}" ;;
                    esac
                done
                ;;
            esac
            ;;
        esac
    done
    """#
    }

    static func command(for device: Device, quick: Bool = false, point: Point? = nil, context: Bool = false) -> Sampler.Command? {
        guard device.canSample, device.platform == .macOS else { return nil }
        // A brief helper spike can beat sustained work on a busy CPU. Spend
        // another 100 ms only when the live CPU reading warrants it.
        let busyCPU = point.map { $0.cpu >= 15 && $0.cpu > ($0.gpu ?? 0) } ?? false
        let template = quick ? (busyCPU ? busyMac : quickMac) : (context ? fullContext : self.mac)
        let load = point.flatMap { (0...100).contains($0.cpu) ? String($0.cpu) : nil } ?? "0"
        let mac = template.replacingOccurrences(of: "FLEET_LIVE_CPU", with: load)
        if device.local {
            return .init(path: "/bin/sh", arguments: ["-c", mac, "fleet-probe", "footprints"], stdin: footprints())
        }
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
