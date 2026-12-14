import Foundation

public enum Metric: String, CaseIterable, Identifiable, Sendable {
    case cpu = "CPU", gpu = "GPU", ram = "RAM"
    public var id: Self { self }
}

public struct Point: Equatable, Sendable {
    public let time: Date
    public let cpu: Double
    public let gpu: Double?
    public let ram: Double

    public init(time: Date, cpu: Double, gpu: Double?, ram: Double) {
        self.time = time
        self.cpu = cpu
        self.gpu = gpu
        self.ram = ram
    }

    public subscript(_ metric: Metric) -> Double? {
        switch metric {
        case .cpu: cpu
        case .gpu: gpu
        case .ram: ram
        }
    }

    public var busiest: Metric { (gpu ?? -1) > cpu ? .gpu : .cpu }
}

public struct Reading: Equatable, Sendable {
    public let point: Point
    public let memoryUsed: Double
    public let memoryTotal: Double
    public let diskFree: Double?
    public let diskTotal: Double?
    public let download: Double?
    public let upload: Double?
    public let battery: Int?
    public let onAC: Bool
    public let uptime: Double
    public let load: Double?
    public let cores: Int
    public let chip: String

    public init(point: Point, memoryUsed: Double, memoryTotal: Double,
                diskFree: Double?, diskTotal: Double?, download: Double?, upload: Double?,
                battery: Int?, onAC: Bool, uptime: Double, load: Double?,
                cores: Int, chip: String) {
        self.point = point
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.diskFree = diskFree
        self.diskTotal = diskTotal
        self.download = download
        self.upload = upload
        self.battery = battery
        self.onAC = onAC
        self.uptime = uptime
        self.load = load
        self.cores = cores
        self.chip = chip
    }
}

public struct StreamDecoder: Sendable {
    private var last: (time: Date, rx: Double, tx: Double)?
    public init() {}

    public mutating func decode(_ line: String, at time: Date) -> Reading? {
        let cleaned = line.hasSuffix("\r") ? String(line.dropLast()) : line
        let fields = cleaned.split(separator: " ", maxSplits: 14)
        func number(_ index: Int) -> Double? {
            guard let value = Double(fields[index]), value.isFinite, value >= 0 else { return nil }
            return value
        }
        if fields.count == 3, fields[0] == "NET", let rx = number(1), let tx = number(2) {
            last = (time, rx, tx)
            return nil
        }
        guard fields.count == 15, fields[0] == "FM1", let cpu = number(1), cpu <= 100,
              let used = number(3), let total = number(4), total > 0, used <= total,
              let uptime = number(11), let cores = Int(fields[13]), cores > 0
        else { return nil }

        let load: Double?
        if fields[12] == "-" {
            load = nil
        } else if let parsedLoad = number(12) {
            load = parsedLoad
        } else {
            return nil
        }

        var down: Double?
        var up: Double?
        if let rx = number(7), let tx = number(8) {
            if let last {
                let seconds = time.timeIntervalSince(last.time)
                if seconds >= 1, seconds <= Trend.gap, rx >= last.rx, tx >= last.tx {
                    down = (rx - last.rx) / seconds
                    up = (tx - last.tx) / seconds
                }
            }
            last = (time, rx, tx)
        }
        let gpu = number(2).flatMap { $0 <= 100 ? $0 : nil }
        let battery = number(9).flatMap { $0 <= 100 ? Int($0) : nil }
        let point = Point(time: time, cpu: cpu, gpu: gpu, ram: used / total * 100)
        return Reading(point: point, memoryUsed: used, memoryTotal: total,
                       diskFree: number(5), diskTotal: number(6), download: down, upload: up,
                       battery: battery, onAC: fields[10] == "1", uptime: uptime, load: load,
                       cores: cores, chip: String(fields[14].prefix(100)))
    }
}

public enum Trend {
    public static let retention: TimeInterval = 24 * 3600
    public static let gap = TimeInterval(Sampler.interval * 3)

    public static func window(_ points: [Point], since start: Date) -> ArraySlice<Point> {
        var lower = 0
        var upper = points.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if points[mid].time < start { lower = mid + 1 } else { upper = mid }
        }
        return points[lower...]
    }

    public static func window(_ points: PointBuffer, since start: Date) -> Slice<PointBuffer> {
        points.window(since: start)
    }

    /// Keep the actual points for the first, last, minimum and maximum of each
    /// pixel column. This preserves narrow spikes, gaps and their timestamps.
    public struct Vertex: Equatable, Sendable {
        public let x: Double
        public let value: Double

        public init(x: Double, value: Double) {
            self.x = x
            self.value = value
        }
    }

    public static func lines<C: RandomAccessCollection>(
        _ points: C, metric: Metric, start: Date, end: Date, width: Double
    ) -> [[Vertex]] where C.Element == Point {
        let duration = end.timeIntervalSince(start)
        guard duration > 0, width > 0 else { return [] }
        var lines = [[Vertex]]()
        var line = [Vertex]()
        var previous: Date?

        // Track up to 4 extrema per pixel column in registers (zero per-bucket allocations).
        var bucketCount = 0
        var bucketColumn = 0
        var firstV = Vertex(x: 0, value: 0)
        var lastV = Vertex(x: 0, value: 0)
        var minV = Vertex(x: 0, value: 0)
        var maxV = Vertex(x: 0, value: 0)
        var minOrder = 0
        var maxOrder = 0

        func flush() {
            guard bucketCount > 0 else { return }
            defer { bucketCount = 0 }
            line.append(firstV)
            if bucketCount == 1 { return }
            if bucketCount > 2 {
                let hasInteriorMin = minOrder > 0 && minOrder < bucketCount - 1
                let hasInteriorMax = maxOrder > 0 && maxOrder < bucketCount - 1
                if hasInteriorMin && hasInteriorMax {
                    if minOrder < maxOrder {
                        line.append(minV)
                        line.append(maxV)
                    } else if maxOrder < minOrder {
                        line.append(maxV)
                        line.append(minV)
                    } else {
                        line.append(minV)
                    }
                } else if hasInteriorMin {
                    line.append(minV)
                } else if hasInteriorMax {
                    line.append(maxV)
                }
            }
            line.append(lastV)
        }

        for point in points where point.time >= start && point.time <= end {
            let value = point[metric]
            if value == nil || previous.map({ point.time.timeIntervalSince($0) > gap }) == true {
                flush()
                if !line.isEmpty { lines.append(line); line = [] }
            }
            previous = point.time
            guard let value else { continue }
            let x = point.time.timeIntervalSince(start) / duration * width
            let col = Int(floor(x))
            let vertex = Vertex(x: x, value: value)
            if bucketCount > 0 && col != bucketColumn {
                flush()
            }
            if bucketCount == 0 {
                bucketColumn = col
                firstV = vertex
                lastV = vertex
                minV = vertex
                maxV = vertex
                minOrder = 0
                maxOrder = 0
                bucketCount = 1
            } else {
                let order = bucketCount
                lastV = vertex
                if value < minV.value {
                    minV = vertex
                    minOrder = order
                }
                if value > maxV.value {
                    maxV = vertex
                    maxOrder = order
                }
                bucketCount += 1
            }
        }
        flush()
        if !line.isEmpty { lines.append(line) }
        return lines
    }
}
