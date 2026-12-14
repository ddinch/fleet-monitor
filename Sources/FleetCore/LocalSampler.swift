import Darwin
import Foundation
import IOKit
import IOKit.ps

/// Native in-process macOS sampler for this Mac using Mach, sysctl, statfs, and IOKit APIs.
/// Produces readings with zero subprocess spawns; Monitoring falls back to Sampler.mac if needed.
public final class LocalSampler: @unchecked Sendable {
    private struct CPUTicks {
        let user: UInt32
        let system: UInt32
        let idle: UInt32
        let nice: UInt32
    }

    private struct NetTotals {
        let rx: UInt64
        let tx: UInt64
    }

    private let hostPort: mach_port_t
    private let pageSize: Double
    private let memoryTotal: Double
    private let cores: Int
    private let chip: String

    private var lastCPU: CPUTicks?
    private var lastNet: (time: Date, totals: NetTotals)?
    private var cachedDisk: (free: Double, total: Double)?
    private var cachedBattery: (percent: Int?, onAC: Bool) = (nil, true)
    private var sampleCount: Int = 0
    private var routeBuffer: [UInt8] = []

    public init?() {
        let port = mach_host_self()
        var size: vm_size_t = 0
        guard host_page_size(port, &size) == KERN_SUCCESS, size > 0 else {
            mach_port_deallocate(mach_task_self_, port)
            return nil
        }
        self.pageSize = Double(size)

        guard let mem = Self.sysctlUInt64("hw.memsize"), mem > 0 else {
            mach_port_deallocate(mach_task_self_, port)
            return nil
        }
        self.memoryTotal = Double(mem)

        let logical = Self.sysctlInt32("hw.logicalcpu").map(Int.init) ?? ProcessInfo.processInfo.processorCount
        guard logical > 0 else {
            mach_port_deallocate(mach_task_self_, port)
            return nil
        }
        self.cores = logical

        let brand = Self.sysctlString("machdep.cpu.brand_string")
            ?? Self.sysctlString("hw.model")
            ?? "Apple Mac"
        self.chip = String(brand.prefix(100))

        guard Self.readCPUTicks(hostPort: port) != nil else {
            mach_port_deallocate(mach_task_self_, port)
            return nil
        }
        self.hostPort = port
    }

    deinit {
        mach_port_deallocate(mach_task_self_, hostPort)
    }

    /// Seeds initial CPU ticks and network byte counters (discarding boot averages).
    public func prime(at now: Date = .now) {
        lastCPU = Self.readCPUTicks(hostPort: hostPort)
        if let totals = readNetworkTotals() {
            lastNet = (now, totals)
        }
        refreshSlowMetadata()
        sampleCount = 0
    }

    /// Captures one interval reading relative to the previous prime/sample call.
    public func sample(at now: Date = .now) -> Reading? {
        guard let currentCPU = Self.readCPUTicks(hostPort: hostPort),
              let previousCPU = lastCPU else {
            return nil
        }
        lastCPU = currentCPU

        let dUser = UInt64(currentCPU.user &- previousCPU.user)
        let dSys = UInt64(currentCPU.system &- previousCPU.system)
        let dNice = UInt64(currentCPU.nice &- previousCPU.nice)
        let dIdle = UInt64(currentCPU.idle &- previousCPU.idle)
        let busy = dUser + dSys + dNice
        let totalTicks = busy + dIdle
        let cpu = totalTicks > 0 ? min(100.0, max(0.0, Double(busy) / Double(totalTicks) * 100.0)) : 0.0

        guard let memoryUsed = readMemoryUsed() else { return nil }
        let gpu = Self.readGPUUtilization()

        sampleCount += 1
        if sampleCount % 6 == 0 {
            refreshSlowMetadata()
        }

        var down: Double?
        var up: Double?
        if let totals = readNetworkTotals() {
            if let prev = lastNet {
                let elapsed = now.timeIntervalSince(prev.time)
                if elapsed >= 1, elapsed <= Trend.gap,
                   totals.rx >= prev.totals.rx, totals.tx >= prev.totals.tx {
                    down = Double(totals.rx - prev.totals.rx) / elapsed
                    up = Double(totals.tx - prev.totals.tx) / elapsed
                }
            }
            lastNet = (now, totals)
        }

        let uptime = Self.readUptime(at: now)
        let load = Self.readLoadAverage()
        let point = Point(time: now, cpu: cpu, gpu: gpu, ram: min(100.0, max(0.0, memoryUsed / memoryTotal * 100.0)))

        return Reading(
            point: point,
            memoryUsed: memoryUsed,
            memoryTotal: memoryTotal,
            diskFree: cachedDisk?.free,
            diskTotal: cachedDisk?.total,
            download: down,
            upload: up,
            battery: cachedBattery.percent,
            onAC: cachedBattery.onAC,
            uptime: uptime,
            load: load,
            cores: cores,
            chip: chip
        )
    }

    public static func stream(interval: TimeInterval = TimeInterval(Sampler.interval),
                              tolerance: Duration = .milliseconds(500)) -> AsyncStream<SampleEvent>? {
        guard let sampler = LocalSampler() else { return nil }
        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            let task = Task.detached(priority: .utility) {
                sampler.prime(at: .now)
                let clock = ContinuousClock()
                let step = Duration.seconds(interval)
                var nextTick = clock.now.advanced(by: step)
                while !Task.isCancelled {
                    do {
                        try await clock.sleep(until: nextTick, tolerance: tolerance)
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }
                    let now = Date.now
                    if let reading = sampler.sample(at: now) {
                        continuation.yield(.sample(reading))
                    } else {
                        continuation.yield(.stopped("Local sampler unavailable"))
                        break
                    }
                    let current = clock.now
                    nextTick = nextTick.advanced(by: step)
                    if nextTick <= current {
                        nextTick = current.advanced(by: step)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func refreshSlowMetadata() {
        cachedDisk = Self.readDiskSpace()
        cachedBattery = Self.readBatteryStatus()
    }

    private static func readCPUTicks(hostPort: mach_port_t) -> CPUTicks? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(hostPort, HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return withUnsafePointer(to: info.cpu_ticks) { tuplePtr in
            tuplePtr.withMemoryRebound(to: natural_t.self, capacity: Int(CPU_STATE_MAX)) { ticks in
                CPUTicks(
                    user: ticks[Int(CPU_STATE_USER)],
                    system: ticks[Int(CPU_STATE_SYSTEM)],
                    idle: ticks[Int(CPU_STATE_IDLE)],
                    nice: ticks[Int(CPU_STATE_NICE)]
                )
            }
        }
    }

    private func readMemoryUsed() -> Double? {
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &vm) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let anonPages = vm.internal_page_count >= vm.purgeable_count
            ? vm.internal_page_count - vm.purgeable_count
            : 0
        let usedPages = UInt64(anonPages) + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)
        let bytes = Double(usedPages) * pageSize
        guard bytes.isFinite, bytes >= 0 else { return nil }
        return min(memoryTotal, bytes)
    }

    private static func readGPUUtilization() -> Double? {
        guard let matching = IOServiceMatching("IOAccelerator") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var peak: Double?
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            guard let prop = IORegistryEntryCreateCFProperty(
                service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue(),
                  let stats = prop as? [String: Any],
                  let number = stats["Device Utilization %"] as? NSNumber else {
                continue
            }
            let value = number.doubleValue
            if value.isFinite, value >= 0, value <= 100 {
                peak = max(peak ?? 0, value)
            }
        }
        return peak
    }

    private func readNetworkTotals() -> NetTotals? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else {
            return nil
        }
        let needed = length + 2048
        if routeBuffer.count < needed {
            routeBuffer = [UInt8](repeating: 0, count: needed)
        }
        var actualLength = routeBuffer.count
        let status = routeBuffer.withUnsafeMutableBytes { raw in
            sysctl(&mib, UInt32(mib.count), raw.baseAddress, &actualLength, nil, 0)
        }
        guard status == 0, actualLength > 0 else { return nil }

        let headerSize = MemoryLayout<if_msghdr>.size
        let header2Size = MemoryLayout<if_msghdr2>.size
        let sdlSize = MemoryLayout<sockaddr_dl>.size
        guard let sdlNameOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) else { return nil }

        var rx: UInt64 = 0
        var tx: UInt64 = 0
        var found = false

        routeBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset + headerSize <= actualLength {
                let ifm = base.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let msgLen = Int(ifm.ifm_msglen)
                guard msgLen > 0, offset + msgLen <= actualLength else { break }

                if Int32(ifm.ifm_type) == RTM_IFINFO2, msgLen >= header2Size + sdlSize {
                    let ifm2 = base.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    let sdlOffset = offset + header2Size
                    let sdl = base.loadUnaligned(fromByteOffset: sdlOffset, as: sockaddr_dl.self)
                    let nameLen = Int(sdl.sdl_nlen)
                    if Int32(sdl.sdl_family) == AF_LINK, nameLen >= 3,
                       sdlOffset + sdlNameOffset + nameLen <= offset + msgLen {
                        let nameStart = sdlOffset + sdlNameOffset
                        let b0 = raw[nameStart]
                        let b1 = raw[nameStart + 1]
                        if b0 == 101 && b1 == 110 { // "en"
                            var allDigits = true
                            for i in 2..<nameLen {
                                let ch = raw[nameStart + i]
                                if ch < 48 || ch > 57 {
                                    allDigits = false
                                    break
                                }
                            }
                            if allDigits {
                                rx &+= ifm2.ifm_data.ifi_ibytes
                                tx &+= ifm2.ifm_data.ifi_obytes
                                found = true
                            }
                        }
                    }
                }
                offset += msgLen
            }
        }
        return found ? NetTotals(rx: rx, tx: tx) : nil
    }

    private static func readDiskSpace() -> (free: Double, total: Double)? {
        var fs = statfs()
        if statfs("/System/Volumes/Data", &fs) != 0 {
            guard statfs("/", &fs) == 0 else { return nil }
        }
        let blockSize = Double(fs.f_bsize)
        let total = Double(fs.f_blocks) * blockSize
        let free = Double(fs.f_bavail) * blockSize
        guard total > 0, free >= 0, total.isFinite, free.isFinite else { return nil }
        return (free, total)
    }

    private static func readBatteryStatus() -> (percent: Int?, onAC: Bool) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return (nil, true)
        }
        let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        var onAC = (providing == kIOPSACPowerValue)
        var batteryPercent: Int?

        if let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for source in list {
                guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else {
                    continue
                }
                if let type = desc[kIOPSTypeKey] as? String, type != kIOPSInternalBatteryType {
                    continue
                }
                if let present = desc[kIOPSIsPresentKey] as? Bool, !present {
                    continue
                }
                if let current = (desc[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue,
                   let maxCap = (desc[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue,
                   maxCap > 0 {
                    let pct = Int((current / maxCap * 100.0).rounded())
                    batteryPercent = min(100, max(0, pct))
                    if let state = desc[kIOPSPowerSourceStateKey] as? String {
                        onAC = (state == kIOPSACPowerValue)
                    }
                    break
                }
            }
        }
        return (batteryPercent, onAC)
    }

    private static func readUptime(at now: Date) -> Double {
        var boot = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else {
            return max(0, ProcessInfo.processInfo.systemUptime)
        }
        let bootSeconds = Double(boot.tv_sec) + Double(boot.tv_usec) / 1_000_000.0
        return max(0, now.timeIntervalSince1970 - bootSeconds)
    }

    private static func readLoadAverage() -> Double? {
        var load = 0.0
        guard getloadavg(&load, 1) == 1, load.isFinite, load >= 0 else { return nil }
        return load
    }

    private static func sysctlUInt64(_ name: String) -> UInt64? {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.stride
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    private static func sysctlInt32(_ name: String) -> Int32? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.stride
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        let trimmed = bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let text = String(decoding: trimmed, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
