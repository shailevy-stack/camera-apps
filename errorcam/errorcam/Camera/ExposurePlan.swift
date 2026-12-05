import Foundation

/// What the active camera format can physically do.
struct SensorLimits: Equatable {
    var minISO: Double = 50
    var maxISO: Double = 6400
    var minDuration: Double = 1.0 / 40000
    /// Longest single real exposure: the device maximum, capped at 1 s.
    var maxDuration: Double = 1
}

/// One press of the shutter: what the sensor really does, and what errorcam does digitally on top.
///
/// The light that reaches the sensor per frame is `iso × duration`. A correct exposure for the
/// scene needs `k` (ISO × seconds, EV comp included). DEPTH starves the sensor by `depth` stops
/// and the develop pushes it back by `push` stops in linear light — so the photo is as bright as
/// a normal one, but built from 2^depth times fewer photons.
struct ExposurePlan: Equatable {
    /// Real sensor ISO per frame.
    var iso: Double
    /// Real exposure per frame, seconds.
    var duration: Double
    /// 1 = single exposure. More = a stack: the long shutter rebuilt from short frames (digital ND).
    var frames: Int
    /// Seconds between frame starts in a stack.
    var interval: Double
    /// Digital gain in stops, applied in linear light at develop.
    var push: Double
    /// The sensor couldn't be starved any further (shortest shutter, lowest ISO): depth fell short by this many stops.
    var floorStops: Double = 0
    /// The sensor couldn't get enough light (longest shutter, highest ISO): pushed this many stops beyond DEPTH.
    var extraPush: Double = 0

    var span: Double { frames <= 1 ? duration : interval * Double(frames - 1) + duration }
    var effectiveISO: Double { iso * pow(2, push) }
    var stacked: Bool { frames > 1 }
}

enum ExposurePlanner {
    static let maxDepth: Double = 12
    static let maxShutter: Double = 8
    static let maxStackFrames = 24
    static let minStackFrames = 4
    /// Preview frames never run longer than this (the viewfinder must stay live).
    static let previewMaxDuration: Double = 1.0 / 20
    /// The viewfinder starves the sensor by at most this much (deeper is pushed digitally only),
    /// so the camera's own meter can still read the scene.
    static let previewDepthCap: Double = 2

    /// - k: correct exposure for the scene, ISO × seconds, EV comp included.
    /// - depth: stops of digital ND.
    /// - shutter: the user's shutter in seconds; nil = automatic (one frame, as fast as DEPTH asks).
    static func plan(k: Double, depth: Double, shutter: Double?, limits L: SensorLimits) -> ExposurePlan {
        let e = k / pow(2, depth)        // light the sensor should get per frame

        guard let t = shutter else {
            let f = frameAtMaxISO(e, L)
            return finish(ExposurePlan(iso: f.iso, duration: f.duration, frames: 1, interval: 0, push: 0,
                                       floorStops: f.floor), k: k, depth: depth)
        }

        if t <= L.maxDuration {
            let iso = e / t
            if iso <= L.maxISO && iso >= L.minISO {
                return finish(ExposurePlan(iso: iso, duration: t, frames: 1, interval: 0, push: 0), k: k, depth: depth)
            }
            if iso > L.maxISO {          // too dark for this shutter: max ISO, and the push goes deeper
                return finish(ExposurePlan(iso: L.maxISO, duration: t, frames: 1, interval: 0, push: 0), k: k, depth: depth)
            }
            // Too bright for one frame this long: fall through to a stack of short frames.
        }

        let f = frameAtMaxISO(e, L)
        let n = Int((t / max(f.duration, 1.0 / 12)).rounded(.up)).clamped(to: minStackFrames...maxStackFrames)
        let interval = n > 1 ? max((t - f.duration) / Double(n - 1), f.duration) : 0
        return finish(ExposurePlan(iso: f.iso, duration: f.duration, frames: n, interval: interval, push: 0,
                                   floorStops: f.floor), k: k, depth: depth)
    }

    /// What the viewfinder runs at: the real plan when it fits a live frame, otherwise
    /// a shallower, shorter version of it that the develop push makes up for.
    static func preview(k: Double, depth: Double, capture: ExposurePlan, limits L: SensorLimits) -> ExposurePlan {
        if capture.frames == 1, capture.duration <= previewMaxDuration, depth <= previewDepthCap {
            return capture
        }
        var pl = L
        pl.maxDuration = min(L.maxDuration, previewMaxDuration)
        let f = frameAtMaxISO(k / pow(2, min(depth, previewDepthCap)), pl)
        return finish(ExposurePlan(iso: f.iso, duration: f.duration, frames: 1, interval: 0, push: 0), k: k, depth: depth)
    }

    /// Prefer the highest ISO; shorten the shutter first, then lower the ISO when the shutter bottoms out.
    private static func frameAtMaxISO(_ e: Double, _ L: SensorLimits) -> (iso: Double, duration: Double, floor: Double) {
        var t = e / L.maxISO
        if t < L.minDuration {
            t = L.minDuration
            let iso = e / t
            if iso < L.minISO { return (L.minISO, t, log2(L.minISO * t / e)) }
            return (iso, t, 0)
        }
        if t > L.maxDuration { return (L.maxISO, L.maxDuration, 0) }
        return (L.maxISO, t, 0)
    }

    private static func finish(_ p: ExposurePlan, k: Double, depth: Double) -> ExposurePlan {
        var p = p
        p.push = log2(k / (p.iso * p.duration))
        p.extraPush = max(0, p.push - depth - 0.05)
        return p
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
