import CMORA
import Graphite
import GraphiteSound

/// The Sound Manager's channels, mixed by Graphite and played through the host's audio device. Without a
/// device everything is accepted, nothing is heard and no channel is ever busy.
struct GuestSound {
    /// Opens the device when the program first makes a sound.
    var makeOutput: (() -> (any AudioOutput)?)?
    private var opened = false
    private(set) var mixer: SoundMixer?
    var channels: [UInt32: SoundChannel] = [:]
    /// The volume set before there was a device.
    var volume: UInt32 = 0x0100_0100

    mutating func device() -> SoundMixer? {
        if !opened {
            opened = true
            mixer = makeOutput?().map { SoundMixer(output: $0) }
            mixer?.defaultOutputVolume = volume
        }
        return mixer
    }

    mutating func channel(_ address: UInt32) throws(MacError) -> SoundChannel? {
        if let channel = channels[address] { return channel }
        let channel = try device()?.newChannel()
        channels[address] = channel
        return channel
    }
}

extension ToolboxRuntime {

    static let soundCalls: Set<String> = [
        "GetDefaultOutputVolume", "SetDefaultOutputVolume", "SndNewChannel", "SndDisposeChannel",
        "SndDoCommand", "SndDoImmediate", "SndPlay", "SndStartFilePlay", "SndPauseFilePlay",
        "SndStopFilePlay", "SndChannelStatus",
    ]

    /// False when guest memory refuses an access.
    mutating func soundCall(_ name: String, frame: inout MORAInvocationFrame) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(8)) }
        heap.memory.clearFault()
        var result: UInt32 = 0
        do {
            do throws(MacError) {
                try performSoundCall(name, a)
            } catch {
                if heap.memory.fault != nil { throw error }
                result = UInt32(bitPattern: error.code)
            }
        } catch {
            heap.keepMemoryFault()
            return false
        }
        frame.returnGPR = result
        return true
    }

    private mutating func performSoundCall(_ name: String, _ a: [UInt32]) throws(MacError) {
        switch name {
        case "GetDefaultOutputVolume":
            try heap.memory.write(GuestPortCodec.bytes(sound.mixer?.defaultOutputVolume ?? sound.volume), at: a[0])
        case "SetDefaultOutputVolume":
            sound.volume = a[0]
            sound.mixer?.defaultOutputVolume = a[0]
        case "SndNewChannel":
            // SndNewChannel(chan, synth, init, userRoutine): a channel the program gives, or one made.
            var address = try heap.memory.load32(a[0])
            if address == 0 {
                address = heap.newPointer(size: 1060, clear: true)
                if address == 0 { throw .memoryFull }
                try heap.memory.write(GuestPortCodec.bytes(address), at: a[0])
            }
            sound.channels[address]?.dispose()
            sound.channels[address] = nil
            _ = try sound.channel(address)
        case "SndDisposeChannel":
            // SndDisposeChannel(chan, quietNow).
            sound.channels.removeValue(forKey: a[0])?.dispose(quietNow: a[1] & 0xFF != 0)
        case "SndDoCommand", "SndDoImmediate":
            // SndDoCommand(chan, cmd, noWait): cmd is {cmd, param1, param2}. A callBackCmd's routine is
            // the program's code, which isn't called.
            let bytes = try heap.memory.read(a[1], count: 8)
            let code = GuestPortCodec.word(bytes, 0), param2 = GuestPortCodec.long(bytes, 4)
            guard let channel = try sound.channel(a[0]) else { return }
            let command: SoundCommand
            if code & 0x7FFF == 81 {
                // bufferCmd: param2 points at a sound header.
                command = .buffer(try soundHeader(at: param2))
            } else if let known = SoundCommand(code: code, param1: Int16(bitPattern: GuestPortCodec.word(bytes, 2)),
                                               param2: Int32(bitPattern: param2)) {
                command = known
            } else {
                return
            }
            try skippingUndecoded { () throws(MacError) in
                if name == "SndDoCommand" { try channel.doCommand(command) } else { try channel.doImmediate(command) }
            }
        case "SndPlay":
            // SndPlay(chan, sndHandle, async). With no channel the program waits for the end; here it doesn't.
            let size = heap.handleSize(a[1])
            guard size > 0, let channel = try sound.channel(a[0]) else { return }
            let resource = try heap.memory.read(try heap.memory.load32(a[1]), count: Int(size))
            try skippingUndecoded { () throws(MacError) in try channel.play(SampledSound(snd: resource)) }
        case "SndStartFilePlay":
            // SndStartFilePlay(chan, fRefNum, resNum, bufferSize, buffer, selection, completion, async): an
            // AIFF file's sound. A 'snd ' resource by number is not served.
            let reference = Int16(truncatingIfNeeded: a[1])
            guard reference != 0, let channel = try sound.channel(a[0]) else { return }
            let file = try wholeFile(reference)
            try skippingUndecoded { () throws(MacError) in try channel.play(SampledSound(aiff: file)) }
        case "SndPauseFilePlay":
            guard let channel = sound.channels[a[0]] else { return }
            try channel.doImmediate(channel.status.isPaused ? .resumePlayback : .pausePlayback)
        case "SndStopFilePlay":
            try sound.channels[a[0]]?.doImmediate(.quiet)
        case "SndChannelStatus":
            // SndChannelStatus(chan, length, status): SCStatus, 24 bytes, scChannelBusy at 12 and
            // scChannelPaused at 14.
            let length = max(0, min(Int(Int16(truncatingIfNeeded: a[1])), 24))
            var status = [UInt8](repeating: 0, count: 24)
            if let now = sound.channels[a[0]]?.status {
                status[12] = now.isBusy ? 1 : 0
                status[14] = now.isPaused ? 1 : 0
            }
            if length > 0 { try heap.memory.write(Array(status.prefix(length)), at: a[2]) }
        default:
            break
        }
    }

    /// A sound in a codec Graphite has no decoder for, MACE, is passed over in silence: a program told its
    /// music can't play would quit.
    private func skippingUndecoded(_ play: () throws(MacError) -> Void) throws(MacError) {
        do { try play() } catch { if error != .unimplemented { throw error } }
    }

    /// The sound a header in guest memory describes: its own samples, after the header.
    private func soundHeader(at address: UInt32) throws(MacError) -> SampledSound {
        let header = try heap.memory.read(address, count: 22)
        // A header whose samplePtr points elsewhere is not served.
        guard GuestPortCodec.long(header, 0) == 0 else { throw .badFormat }
        let length = Int(GuestPortCodec.long(header, 4))
        let size: Int
        switch header[20] {
        case 0x00:
            size = 22 + length
        case 0xFF, 0xFE:
            let extended = try heap.memory.read(address, count: 64)
            let frames = Int(GuestPortCodec.long(extended, 22))
            // Uncompressed samples are as wide as their size; compressed frames are packets.
            let width: Int
            if header[20] == 0xFF {
                width = (Int(GuestPortCodec.word(extended, 48)) + 7) / 8
            } else {
                switch String(decoding: extended[40 ..< 44], as: UTF8.self) {
                case "ima4": width = 34
                case "ulaw", "alaw": width = 1
                // MACE packets are 2 or 1 bytes.
                case "MAC3": width = 2
                case "MAC6": width = 1
                default: throw .badFormat
                }
            }
            guard (1...2).contains(length), width <= 34, frames < 1 << 24 else { throw .badFormat }
            size = 64 + frames * length * width
        default:
            throw .badFormat
        }
        guard size <= 1 << 26 else { throw .badFormat }
        return try SampledSound(header: heap.memory.read(address, count: size))
    }

    /// An open file's data from its start, leaving the mark where it was.
    private func wholeFile(_ reference: Int16) throws(MacError) -> [UInt8] {
        let size = try fileManager.size(reference), mark = try fileManager.position(reference)
        try fileManager.seek(reference, mode: 1, offset: 0)
        defer { fileManager.restoreMark(reference, to: mark) }
        var data: [UInt8] = []
        do {
            _ = try fileManager.read(reference, count: Int32(clamping: size)) { data = $0 }
        } catch let error as MacError {
            throw error
        } catch {
            throw .parameter
        }
        return data
    }
}
