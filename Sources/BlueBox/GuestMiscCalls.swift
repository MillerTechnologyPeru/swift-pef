import CMORA
import Graphite

/// The date, desk accessory and file calls a small application makes besides the managers' own.
enum GuestMiscCalls {
    static let symbols: Set<String> = ["SecondsToDate", "OpenDeskAcc", "FSWrite", "FlushVol", "GetVRefNum",
                                       "UppercaseText", "LowercaseText", "UpperString", "GetLabel",
                                       "HMGetBalloons", "HMIsBalloon", "GetDateTime"]

    private static func changeCase(_ byte: UInt8, upper: Bool) -> UInt8 {
        let character = MacRoman.decode([byte])
        let changed = upper ? character.uppercased() : character.lowercased()
        return changed.count == 1 ? MacRoman.byte(changed.first!) ?? byte : byte
    }

    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                         files: GuestFileManager) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
        let reference = Int16(truncatingIfNeeded: a[0])
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "GetLabel":
                // GetLabel(labelNumber, labelColor, labelString): the Finder's labels, by the names Mac OS 9
                // starts with. Their colors aren't kept, so each is black.
                let number = Int(reference)
                guard (1 ... 7).contains(number) else {
                    frame.returnGPR = UInt32(bitPattern: MacError.parameter.code)
                    return true
                }
                let name = Array(["Essential", "Hot", "In Progress", "Cool", "Personal", "Project 1", "Project 2"][number - 1].utf8)
                try heap.memory.write([UInt8](repeating: 0, count: 6), at: a[1])
                try heap.memory.write([UInt8(name.count)] + name, at: a[2])
                frame.returnGPR = 0
            case "UppercaseText", "LowercaseText":
                // (textPtr, len, script): in place, keeping diacritics. A character whose other case
                // MacRoman lacks stays as it is.
                let count = Int(Int16(truncatingIfNeeded: a[1]))
                guard count > 0 else { break }
                let text = try heap.memory.read(a[0], count: count).map {
                    Self.changeCase($0, upper: symbol == "UppercaseText")
                }
                try heap.memory.write(text, at: a[0])
            case "UpperString":
                // UpperString(theString, diacSensitive). Stripping the diacritics isn't served.
                guard a[1] & 0xFF != 0 else { return false }
                let length = Int(try heap.memory.read(a[0], count: 1)[0])
                guard length > 0 else { break }
                let text = try heap.memory.read(a[0] &+ 1, count: length).map { Self.changeCase($0, upper: true) }
                try heap.memory.write(text, at: a[0] &+ 1)
            case "GetDateTime":
                try heap.memory.write(GuestPortCodec.bytes(MacDate.now.classicSeconds), at: a[0])
            case "SecondsToDate":
                // SecondsToDate(secs, d): a DateTimeRec is seven words.
                let parts = MacDate(classicSeconds: a[0]).parts
                let words = [parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second, parts.dayOfWeek]
                try heap.memory.write(words.flatMap { GuestPortCodec.bytes(UInt16(bitPattern: $0)) }, at: a[1])
            case "HMGetBalloons", "HMIsBalloon":
                // Balloon help starts off, and there is no Help menu command here to turn it on, so none
                // is showing either.
                frame.returnGPR = 0
            case "OpenDeskAcc":
                // There are no desk accessories to open.
                frame.returnGPR = 0
            case "FSWrite":
                // FSWrite(refNum, count, buffPtr): count goes in and comes back as what was written.
                let count = Int32(bitPattern: try heap.memory.load32(a[1]))
                guard count >= 0 else {
                    frame.returnGPR = UInt32(bitPattern: MacError.parameter.code)
                    return true
                }
                let bytes = count == 0 ? [] : try heap.memory.read(a[2], count: Int(count))
                let outcome = FileManagerIO.write(IOParam(reference: reference, requestCount: count), bytes: bytes,
                                                  in: files.files)
                try heap.memory.write(GuestPortCodec.bytes(UInt32(bitPattern: outcome.param.actualCount)), at: a[1])
                frame.returnGPR = UInt32(bitPattern: outcome.result.code)
            case "FlushVol":
                // Writes reach the host as they are made.
                frame.returnGPR = 0
            default:
                // GetVRefNum(refNum, vRefNum): the volume of an open file.
                guard let fork = files.files.fork(reference) else {
                    frame.returnGPR = UInt32(bitPattern: MacError.referenceNumber.code)
                    return true
                }
                let volume = fork.path.hasPrefix(files.sandbox.root) ? GuestFileManager.scratchVolume : GuestFileManager.volume
                try heap.memory.write(GuestPortCodec.bytes(UInt16(bitPattern: volume)), at: a[1])
                frame.returnGPR = 0
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }
}
