import Foundation

extension ActivityProbe {
    // macOS has no standard timeout utility. A watchdog owns just the lsof
    // child. If the optional interpreter is missing or the deadline expires,
    // discard partial output and continue with the process measurements.
    static let deadline = #"""
    export FLEET_WATCHDOG='
        $ENV{PATH}="/usr/bin:/bin:/usr/sbin:/sbin";
        my @args = map { /\A([-A-Za-z0-9,:]+)\z/ or exit 2; $1 } @ARGV;
        my $pid=open(my $pipe,"-|");
        exit 2 unless defined $pid;
        if (!$pid) { exec "/usr/sbin/lsof", @args; exit 2 }
        $SIG{ALRM}=sub { kill 9,$pid; exit 124 };
        Time::HiRes::alarm(0.15);
        my $data="";
        while (1) {
            my $n=sysread($pipe,$data,16384,length($data));
            if (!defined $n || length($data)>262144) { kill 9,$pid; exit 2 }
            last unless $n;
        }
        my $ok=close($pipe);
        Time::HiRes::alarm(0);
        print $data if $ok;
    '
    """#
    static let boundedLSOF = #"/usr/bin/perl -T -MTime::HiRes -e "$FLEET_WATCHDOG" --"#
    static let timedLSOF = boundedLSOF.replacingOccurrences(of: "\"", with: "\\\"")
    // These command fragments are replaced by fixtures in shell integration tests.
    // Only numeric PIDs from ps and validated numeric ports enter a command.
    static let descriptors = #"cmd="\#(timedLSOF) -nP -a -p " ids " -d 0-255,txt -FpfatnPT 2>/dev/null""#
    static let sockets = #"cmd="\#(timedLSOF) -nP -a -iTCP:" ports " -sTCP:ESTABLISHED -Fpn 2>/dev/null""#

    /// One bounded descriptor check for the active worker. Only a file class
    /// and access mode can leave this Mac. No file contents are opened.
    /// At most one additional reverse lookup covers a worker and its parent.
    static let contextProbe = #"""
        function fileClass(path) {
            if (path !~ /^n\// || path ~ /\/(System|Caches|Logs|[^\/]*[.]app)\//) return ""
            path=tolower(path)
            if (path ~ /[.](gguf|safetensors|onnx|mlmodel)$/) return "model"
            if (path ~ /\/[.][^\/]*\//) return ""
            if (path ~ /\/library\// && path !~ /\/library\/(cloudstorage|mobile documents|containers)\//) return ""
            if (path ~ /[.](mov|mp4|m4v|mkv|webm|avi|mxf)$/) return "video"
            if (path ~ /[.](wav|aiff|aif|flac|mp3|m4a|ogg|aac)$/) return "audio"
            if (path ~ /[.](heic|png|jpe?g|tiff?|webp|dng|exr|avif)$/) return "image"
            if (path ~ /[.](zip|tar|gz|xz|7z|bz2|zst)$/) return "archive"
            if (path ~ /[.](csv|tsv|parquet|arrow|xlsx)$/) return "table"
            if (path ~ /[.](pdf|docx?|rtf|pptx?|pages|key)$/) return "document"
            if (path ~ /[.](stl|3mf|obj|gltf|glb|usdz)$/) return "3D"
            return ""
        }
        function stable(p) {
            return p ~ /^[0-9]+$/ && p>1 && (p in name) && ((p,name[p]) in start) &&
                   executable[p]==initial[p] && !simulated[p] && !simulator[p]
        }
        function evidence(activePID,   ids,pp,cmd,line,id,n,mode,regular,tcp,path,kind,reads,writes,updates,mapped,port,workerPort,parentPort,bad,peer) {
            if (!stable(activePID)) return
            ids=activePID
            pp=parent[activePID]
            # A service can hand work to a child running the same executable.
            if (stable(pp) && executable[pp]==executable[activePID]) ids=ids "," pp
            else pp=0
            \#(descriptors)
            while ((cmd | getline line)>0) {
                if (++n>4096) break
                if (line ~ /^p[0-9]+$/) { id=substr(line,2); continue }
                if (line ~ /^f/) { mode=path=""; regular=tcp=0; mapped=(line=="ftxt"); continue }
                if (id!=activePID && id!=pp) continue
                if (line ~ /^a/) mode=substr(line,2)
                if (line=="tREG") regular=1
                if (line=="PTCP") tcp=1
                if (line ~ /^n/) {
                    path=line
                    if (id==activePID && regular && (kind=fileClass(path))!="") {
                        if (mapped) { if (kind=="model") modelMapped=1 }
                        else if (mode=="r") reads=(!reads || reads==kind ? kind : "mixed")
                        else if (mode=="w") writes=(!writes || writes==kind ? kind : "mixed")
                        else if (mode=="u") updates=(!updates || updates==kind ? kind : "mixed")
                    }
                }
                if (tcp && line=="TST=LISTEN" && path ~ /^n(127[.]0[.]0[.]1|\[::1\]):[0-9]+$/) {
                    port=path; sub(/^.*:/,"",port)
                    if (length(port)>5 || port+0<1 || port+0>65535) bad=1
                    if (id==activePID) {
                        if (workerPort && workerPort!=port) bad=1
                        workerPort=port
                    } else {
                        if (parentPort && parentPort!=port) bad=1
                        parentPort=port
                    }
                }
            }
            if (close(cmd)!=0 || n>4096) { modelMapped=0; return }
            if (reads && reads!="mixed") readType=reads
            if (writes && writes!="mixed") writeType=writes
            if (updates && updates!="mixed") updateType=updates
            if (bad || !(workerPort || parentPort)) return
            peer=requester(activePID,pp,workerPort,parentPort)
            if (peer && peer!=activePID && peer!=target && executable[peer]!=executable[activePID] &&
                length(name[peer])<=48 && name[peer] ~ /^[A-Za-z0-9][A-Za-z0-9 ._()+-]*$/ &&
                name[peer]!=name[target]) return peer
        }
        function requester(worker,pp,wp,hp,   ports,cmd,line,id,n,ends,localPort,remotePort,reverse,pid,bad,clients,accepted,key,external,internal) {
            ports=(wp && hp && wp!=hp ? wp "," hp : (wp ? wp : hp))
            \#(sockets)
            while ((cmd | getline line)>0) {
                if (++n>128) { bad=1; break }
                if (line ~ /^p[0-9]+$/) { id=substr(line,2); continue }
                if (line !~ /^n/) continue
                if (split(substr(line,2),ends,/->/)!=2) { bad=1; break }
                localPort=ends[1]; sub(/^.*:/,"",localPort)
                remotePort=ends[2]; sub(/^.*:/,"",remotePort)
                if (localPort==wp || localPort==hp) {
                    if (!(id==worker || (pp && id==pp))) { bad=1; break }
                    if (!(ends[1] ~ /^127[.]0[.]0[.]1:[0-9]+$/ && ends[2] ~ /^127[.]0[.]0[.]1:[0-9]+$/) &&
                        !(ends[1] ~ /^\[::1\]:[0-9]+$/ && ends[2] ~ /^\[::1\]:[0-9]+$/)) { bad=1; break }
                    accepted[substr(line,2)]=localPort
                } else if (remotePort==wp || remotePort==hp) {
                    reverse=ends[2] "->" ends[1]
                    if (reverse in clients && clients[reverse]!=id) bad=1
                    clients[reverse]=id
                }
            }
            if (close(cmd)!=0 || bad) return 0
            for (key in accepted) {
                pid=clients[key]
                if (!stable(pid)) return 0
                if (wp && hp && wp!=hp && accepted[key]==wp) {
                    if (pid!=pp) return 0
                    internal=1
                } else {
                    if (pid==worker || pid==pp || (external && external!=pid)) return 0
                    external=pid
                }
            }
            if (wp && hp && wp!=hp && !internal) return 0
            if (!external || executable[external]==executable[worker] || name[external] ~ /^(curl|lsof)$/) return 0
            return external
        }
    """#
}
