import CMORA
import Graphite

/// The Sound Manager calls a game makes to play, served with nothing to hear: channels are made, files and
/// commands are accepted, and a channel is never busy.
extension ToolboxRuntime {

    static let silentSoundCalls: Set<String> = [
        "GetDefaultOutputVolume", "SetDefaultOutputVolume", "SndNewChannel", "SndDisposeChannel",
        "SndDoCommand", "SndDoImmediate", "SndPlay", "SndStartFilePlay", "SndPauseFilePlay",
        "SndStopFilePlay", "SndChannelStatus",
    ]

    /// False when guest memory refuses an access.
    mutating func silentSoundCall(_ name: String, frame: inout MORAInvocationFrame) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
        heap.memory.clearFault()
        var result: UInt32 = 0
        do {
            switch name {
            case "GetDefaultOutputVolume":
                // Full volume, both sides.
                try heap.memory.write([1, 0, 1, 0], at: a[0])
            case "SndNewChannel":
                // SndNewChannel(chan, synth, init, userRoutine): a channel the program gives, or one made.
                if try heap.memory.load32(a[0]) == 0 {
                    let channel = heap.newPointer(size: 1060, clear: true)
                    if channel == 0 {
                        result = UInt32(bitPattern: MacError.memoryFull.code)
                    } else {
                        try heap.memory.write(GuestPortCodec.bytes(channel), at: a[0])
                    }
                }
            case "SndChannelStatus":
                // SndChannelStatus(chan, length, status): SCStatus, all zero for an idle channel.
                let length = max(0, min(Int(Int16(truncatingIfNeeded: a[1])), 24))
                if length > 0 { try heap.memory.write([UInt8](repeating: 0, count: length), at: a[2]) }
            default:
                break
            }
        } catch {
            heap.keepMemoryFault()
            return false
        }
        frame.returnGPR = result
        return true
    }
}
