import Foundation

/// Bounded circular buffer for chronological metric points.
/// Provides O(1) append and O(1) prefix expiry without O(N) array shifts.
public struct PointBuffer: RandomAccessCollection, Equatable, Sendable {
    public static let defaultMaxCapacity = 20_480  // >28h at 5s sampling

    private var storage: [Point?]
    private var head: Int = 0
    public private(set) var count: Int = 0
    public let maxCapacity: Int

    public init(maxCapacity: Int = defaultMaxCapacity) {
        self.maxCapacity = Swift.max(1, maxCapacity)
        self.storage = []
    }

    public init(_ points: [Point], maxCapacity: Int = defaultMaxCapacity) {
        self.maxCapacity = Swift.max(1, maxCapacity)
        self.storage = []
        let slice = points.count > self.maxCapacity ? Array(points.suffix(self.maxCapacity)) : points
        if !slice.isEmpty {
            let cap = Self.capacity(for: slice.count, maxCapacity: self.maxCapacity)
            var buf = [Point?](repeating: nil, count: cap)
            for (i, p) in slice.enumerated() { buf[i] = p }
            storage = buf
            count = slice.count
        }
    }

    public var startIndex: Int { 0 }
    public var endIndex: Int { count }

    public subscript(position: Int) -> Point {
        precondition(position >= 0 && position < count, "PointBuffer index out of range")
        let idx = (head + position) % storage.count
        return storage[idx]!
    }

    public var first: Point? { count > 0 ? self[0] : nil }
    public var last: Point? { count > 0 ? self[count - 1] : nil }

    /// Appends a point in chronological order, dropping any trailing points at or after `point.time`.
    /// Evicts the oldest entry in O(1) if `maxCapacity` is reached.
    public mutating func append(_ point: Point) {
        while count > 0, self[count - 1].time >= point.time {
            let tailIdx = (head + count - 1) % storage.count
            storage[tailIdx] = nil
            count -= 1
            if count == 0 { head = 0 }
        }
        if count == maxCapacity {
            storage[head] = point
            head = (head + 1) % storage.count
            return
        }
        if count == storage.count {
            grow(toAtLeast: Swift.max(64, storage.count * 2))
        }
        let tailIdx = (head + count) % storage.count
        storage[tailIdx] = point
        count += 1
    }

    /// Drops all points strictly older than `cutoff` in O(log N) search + O(1) head advance.
    @discardableResult
    public mutating func trim(before cutoff: Date) -> Int {
        guard count > 0, self[0].time < cutoff else { return 0 }
        let drop = lowerBound(for: cutoff)
        guard drop > 0 else { return 0 }
        if drop >= count {
            for i in 0..<count {
                storage[(head + i) % storage.count] = nil
            }
            head = 0
            let removed = count
            count = 0
            return removed
        }
        // Only clear the dropped slots (O(drop), typically 0 or 1 per tick).
        for i in 0..<drop {
            storage[(head + i) % storage.count] = nil
        }
        head = (head + drop) % storage.count
        count -= drop
        return drop
    }

    /// Prepends restored historical points strictly earlier than current points.
    public mutating func prepend(_ historical: [Point]) {
        guard !historical.isEmpty else { return }
        let earliest = first?.time ?? .distantFuture
        var merged = [Point]()
        merged.reserveCapacity(Swift.min(maxCapacity, historical.count + count))
        for p in historical where p.time < earliest {
            merged.append(p)
        }
        for i in 0..<count {
            merged.append(self[i])
        }
        self = PointBuffer(merged, maxCapacity: maxCapacity)
    }

    /// Binary search for the first index with `time >= start`.
    public func lowerBound(for start: Date) -> Int {
        var lower = 0
        var upper = count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if self[mid].time < start {
                lower = mid + 1
            } else {
                upper = mid
            }
        }
        return lower
    }

    /// Returns a zero-copy slice of points with `time >= start`.
    public func window(since start: Date) -> Slice<PointBuffer> {
        self[lowerBound(for: start)...]
    }

    /// Returns the point closest to `target` within `maxDistance` using O(log N) binary search.
    public func nearest(to target: Date, within maxDistance: TimeInterval,
                        startingAt startIdx: Int = 0) -> Point? {
        guard startIdx < count else { return nil }
        var left = startIdx
        var right = count
        while left < right {
            let mid = left + (right - left) / 2
            if self[mid].time < target { left = mid + 1 } else { right = mid }
        }
        var best: Point?
        var bestDelta = TimeInterval.infinity
        for idx in [left - 1, left] where idx >= startIdx && idx < count {
            let candidate = self[idx]
            let delta = abs(candidate.time.timeIntervalSince(target))
            if delta < bestDelta {
                bestDelta = delta
                best = candidate
            }
        }
        guard let best, bestDelta <= maxDistance else { return nil }
        return best
    }

    /// Iterates backwards from newest to oldest, stopping when `body` returns `false`.
    public func forEachReversed(_ body: (Point) -> Bool) {
        var i = count - 1
        while i >= 0 {
            if !body(self[i]) { break }
            i -= 1
        }
    }

    private mutating func grow(toAtLeast requested: Int) {
        let newCapacity = Self.capacity(for: requested, maxCapacity: maxCapacity)
        var next = [Point?](repeating: nil, count: newCapacity)
        for i in 0..<count {
            next[i] = self[i]
        }
        storage = next
        head = 0
    }

    private static func capacity(for needed: Int, maxCapacity: Int) -> Int {
        let clamped = Swift.min(Swift.max(needed, 64), maxCapacity)
        if clamped == maxCapacity { return maxCapacity }
        var cap = 64
        while cap < clamped && cap < maxCapacity {
            cap = Swift.min(cap * 2, maxCapacity)
        }
        return cap
    }

    public static func == (lhs: PointBuffer, rhs: PointBuffer) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for i in 0..<lhs.count where lhs[i] != rhs[i] {
            return false
        }
        return true
    }
}
