import AynCore
import Foundation
import MLX

/// Caps the MLX buffer pool.
///
/// MLX does not return freed buffers to the system; it keeps them in a pool to
/// recycle, and the pool's ceiling — `Memory.cacheLimit` — defaults to
/// `Memory.memoryLimit`, which is 1.5x the device's recommended maximum working
/// set. On a 16 GB machine that is a licence to hold roughly the whole machine
/// in cached intermediates.
///
/// For a translation every few seconds that never matters. For a call that runs
/// for hours it does: the pool only ever grows, and it grows alongside ~2.3 GB
/// of resident weights on a machine that is already close to swapping. The
/// symptom is the one this app spent several commits fixing from the other
/// direction — macOS evicting the weights and every caption paying to fault
/// them back.
///
/// The cap is a real limit and not a hint: over it, MLX reclaims from the pool
/// on the next allocation.
enum MLXBufferPool {
    /// 64 MB: a rounding error beside 2.2 GB of resident weights, and still
    /// room for a prefill's intermediates. `AYN_MLX_CACHE_MB` re-runs the
    /// experiment behind that number without a rebuild. `MLXCacheLimit` holds
    /// both, since the decision is testable and applying it is not.
    static func capped() {
        MLX.Memory.cacheLimit = MLXCacheLimit.bytes(
            megabytes: ProcessInfo.processInfo.environment["AYN_MLX_CACHE_MB"])
    }

    /// `active`/`cache`/`peak` in megabytes, for a log line.
    ///
    /// Active is the weights plus whatever is live; cache is the pool this
    /// exists to bound. Cache climbing towards the cap across a long session is
    /// the cap working — cache climbing past it is not.
    static var description: String {
        let snapshot = MLX.Memory.snapshot()
        let megabytes = { (bytes: Int) in bytes / (1024 * 1024) }
        return "mlx memory: active \(megabytes(snapshot.activeMemory))M "
            + "cache \(megabytes(snapshot.cacheMemory))M "
            + "peak \(megabytes(snapshot.peakMemory))M "
            + "(cap \(megabytes(MLX.Memory.cacheLimit))M)"
    }
}
