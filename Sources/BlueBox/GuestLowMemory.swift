import Graphite

/// The low-memory globals programs read directly. Only `Time` so far: Retro68's headers make GetDateTime a
/// read of it, so no call reaches the Toolbox. It is brought up to date at each Toolbox call.
enum GuestLowMemory {
    /// Seconds since 1904, local time.
    static let time: UInt32 = 0x020C

    static var timeBytes: [UInt8] { GuestPortCodec.bytes(MacDate.now.classicSeconds) }
}
