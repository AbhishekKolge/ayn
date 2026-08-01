import Foundation

/// How large MLX's buffer pool is allowed to get.
///
/// MLX does not return freed buffers to the system; it keeps them to recycle,
/// and the pool's own default ceiling is 1.5x the device's recommended maximum
/// working set — on a 16 GB machine, a licence to hold most of the machine
/// beside 2.3 GB of resident weights.
///
/// Only the decision lives here. Applying it needs MLX, which the tested target
/// deliberately does not link.
public enum MLXCacheLimit {
    /// Measured on `--translate` with one caption-length sentence: uncapped,
    /// the pool parks 273 MB after a single generation and never gives it back,
    /// while 256 MB, 64 MB and 2 MB all translated that sentence in 0.53 s. The
    /// recycling is worth nothing at batch one, so the limit is set by what is
    /// safe to hold rather than by what is fast.
    public static let defaultBytes = 64 * 1024 * 1024

    /// Reads `AYN_MLX_CACHE_MB`, falling back to the default for anything that
    /// is not a number of megabytes this process could actually hold.
    ///
    /// Zero is an override rather than an absent one — asking for no pool at
    /// all is a measurement the experiment above wanted to make. Anything that
    /// would not survive being multiplied into bytes is refused instead: this
    /// is read once at startup, so a trap here would be the launch.
    public static func bytes(megabytes override: String?) -> Int {
        guard let override, let megabytes = Int(override), megabytes >= 0 else {
            return defaultBytes
        }
        let (bytes, overflowed) = megabytes.multipliedReportingOverflow(by: 1024 * 1024)
        guard !overflowed else { return defaultBytes }
        return bytes
    }
}
