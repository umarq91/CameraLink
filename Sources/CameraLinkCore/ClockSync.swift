import Foundation
import CoreMedia

/// Host clock in nanoseconds — the same clock AVCaptureSession / AVCaptureAudioDataOutput stamp samples with.
public enum HostClock {
    public static func nowNanos() -> Int64 { nanos(CMClockGetTime(CMClockGetHostTimeClock())) }
    public static func nanos(_ t: CMTime) -> Int64 {
        guard t.isValid, !t.isIndefinite else { return 0 }
        return CMTimeConvertScale(t, timescale: 1_000_000_000, method: .roundHalfAwayFromZero).value
    }
    public static func time(_ nanos: Int64) -> CMTime { CMTime(value: nanos, timescale: 1_000_000_000) }
}

/// Estimates `offset = remoteClock − localClock` and its drift from ping/pong samples.
///
/// Why drift matters: two independent crystals routinely differ by 10–50 ppm; over a one-hour take that is
/// 36–180 ms, far more than the ~20 ms at which lip-sync errors become visible. We therefore fit a line
/// (offset vs. local time) instead of keeping a single constant, using the lowest-RTT samples because
/// their midpoint estimate has the smallest error bound (±rtt/2).
public struct ClockSyncEstimator: Sendable {
    public struct Sample: Sendable { public var local: Int64; public var offset: Int64; public var rtt: Int64 }

    private var samples: [Sample] = []
    private let capacity: Int
    private var intercept: Double = 0   // offset at `origin`
    private var slope: Double = 0       // ns of offset per ns of local time
    private var origin: Int64 = 0
    public private(set) var isSynced = false
    public private(set) var lastRTT: Int64 = 0
    public private(set) var minRTT: Int64 = .max

    public init(capacity: Int = 64) { self.capacity = capacity }

    /// - Parameters: t0 local send time, t1 remote receive time, t3 local receive time.
    public mutating func add(t0: Int64, t1: Int64, t3: Int64) {
        let rtt = t3 - t0
        guard rtt >= 0 else { return }
        lastRTT = rtt
        let mid = t0 + rtt / 2
        samples.append(Sample(local: mid, offset: t1 - mid, rtt: rtt))
        if samples.count > capacity { samples.removeFirst(samples.count - capacity) }
        refit()
    }

    private mutating func refit() {
        minRTT = samples.map(\.rtt).min() ?? .max
        // Keep the best ~40% by RTT (at least 3) — they bound the true offset most tightly.
        let sorted = samples.sorted { $0.rtt < $1.rtt }
        let keep = Array(sorted.prefix(max(3, samples.count * 2 / 5)))
        guard let first = keep.first else { return }
        origin = samples.last!.local
        if keep.count < 4 {
            intercept = Double(first.offset); slope = 0; isSynced = true; return
        }
        let xs = keep.map { Double($0.local - origin) }
        let ys = keep.map { Double($0.offset) }
        let n = Double(keep.count)
        let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
        var sxx = 0.0, sxy = 0.0
        for i in 0..<keep.count { sxx += (xs[i] - mx) * (xs[i] - mx); sxy += (xs[i] - mx) * (ys[i] - my) }
        // Need >= ~2 s of spread before trusting a slope; clamp to ±500 ppm (anything larger is noise).
        let spread = (xs.max() ?? 0) - (xs.min() ?? 0)
        slope = (sxx > 0 && spread > 2e9) ? max(-5e-4, min(5e-4, sxy / sxx)) : 0
        intercept = my - slope * mx
        isSynced = true
    }

    /// Remote − local offset in ns at local time `local`.
    public func offset(atLocal local: Int64) -> Int64 {
        Int64(intercept + slope * Double(local - origin))
    }

    /// Converts a remote timestamp into the local clock.
    public func toLocal(remote: Int64) -> Int64 {
        // remote = local + offset(local); one fixed-point step is exact enough (slope ≤ 5e-4).
        let guess = remote - offset(atLocal: remote)
        return remote - offset(atLocal: guess)
    }

    public var driftPPM: Double { slope * 1e6 }
}
