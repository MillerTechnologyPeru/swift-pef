import CMORA
import Graphite

/// The date, desk accessory, file and block-editing calls a small application makes besides the managers' own.
enum GuestMiscCalls {
    static let symbols: Set<String> = ["SecondsToDate", "OpenDeskAcc", "FSWrite", "FlushVol", "GetVRefNum",
                                       "UppercaseText", "LowercaseText", "UpperString", "GetLabel",
                                       "HMGetBalloons", "HMIsBalloon", "HMGetBalloonWindow", "HMRemoveBalloon",
                                       "HMShowBalloon", "GetIntlResource", "GetIntlResourceTable", "GetDateTime", "Munger",
                                       "AddSearch", "DelSearch", "AddComp", "DelComp", "PicComment",
                                       "OpenDefaultComponent"]

    private static func changeCase(_ byte: UInt8, upper: Bool) -> UInt8 {
        let character = MacRoman.decode([byte])
        let changed = upper ? character.uppercased() : character.lowercased()
        return changed.count == 1 ? MacRoman.byte(changed.first!) ?? byte : byte
    }

    /// Munger(h, offset, ptr1, len1, ptr2, len2), as Inside Macintosh: Memory has it. What is replaced starts
    /// where ptr1's bytes are found from offset on (a match cut off by the block's end counts), or at offset
    /// when ptr1 is nil or len1 is 0. With ptr2 nil nothing changes and the answer is where that is; otherwise
    /// it is just past the new bytes. A negative answer means they weren't found.
    private static func munge(_ a: [UInt32], _ heap: inout GuestHeap) throws(MacError) -> Int32 {
        let (handle, offset) = (a[0], Int(Int32(bitPattern: a[1])))
        let (length, newLength) = (Int(Int32(bitPattern: a[3])), Int(Int32(bitPattern: a[5])))
        let size = Int(heap.handleSize(handle))
        guard size >= 0, offset >= 0, offset <= size else { return -1 }
        let old = size == 0 ? [] : try heap.memory.read(try heap.memory.load32(handle), count: size)
        var start = offset, matched = 0
        if a[2] == 0 {
            // A negative length takes the rest of the block.
            matched = length < 0 ? size - offset : min(length, size - offset)
        } else if length > 0 {
            let target = try heap.memory.read(a[2], count: length)
            guard let found = (offset ..< size).first(where: { index in
                old[index ..< min(index + length, size)].elementsEqual(target.prefix(size - index))
            }) else { return -1 }
            (start, matched) = (found, min(length, size - found))
        }
        guard a[4] != 0 else { return Int32(start) }
        let new = newLength > 0 ? try heap.memory.read(a[4], count: newLength) : []
        let bytes = Array(old[..<start]) + new + old[(start + matched)...]
        heap.setHandleSize(handle, Int32(bytes.count))
        guard Int(heap.handleSize(handle)) == bytes.count else { throw .memoryFull }
        if !bytes.isEmpty { try heap.memory.write(bytes, at: try heap.memory.load32(handle)) }
        return Int32(start + new.count)
    }

    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                         files: GuestFileManager) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(6)) }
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
            case "Munger":
                frame.returnGPR = UInt32(bitPattern: try munge(a, &heap))
            case "GetDateTime":
                try heap.memory.write(GuestPortCodec.bytes(MacDate.now.classicSeconds), at: a[0])
            case "SecondsToDate":
                // SecondsToDate(secs, d): a DateTimeRec is seven words.
                let parts = MacDate(classicSeconds: a[0]).parts
                let words = [parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second, parts.dayOfWeek]
                try heap.memory.write(words.flatMap { GuestPortCodec.bytes(UInt16(bitPattern: $0)) }, at: a[1])
            case "AddSearch", "DelSearch", "AddComp", "DelComp":
                // A device's search and complement procedures, which the Color Manager asks before it
                // matches a color itself. Colors here are matched without asking, so the procedures are
                // taken and never called.
                break
            case "PicComment":
                // PicComment(kind, dataSize, dataHandle) goes into the picture being recorded. Nothing is
                // recorded (OpenPicture), and outside a picture it does nothing.
                break
            case "OpenDefaultComponent":
                // OpenDefaultComponent(componentType, componentSubType): no components are registered, so
                // there is none of any type to open.
                frame.returnGPR = 0
            case "HMGetBalloons", "HMIsBalloon":
                // Balloon help starts off, and there is no Help menu command here to turn it on, so none
                // is showing either.
                frame.returnGPR = 0
            case "HMGetBalloonWindow":
                // HMGetBalloonWindow(window *): no balloon is up, so its window is NIL.
                try heap.memory.write(GuestPortCodec.bytes(UInt32(0)), at: a[0])
                frame.returnGPR = 0
            case "HMRemoveBalloon":
                // hmNoBalloonUp.
                frame.returnGPR = UInt32(bitPattern: -862)
            case "HMShowBalloon":
                // hmHelpDisabled: help is off, so no balloon is shown.
                frame.returnGPR = UInt32(bitPattern: -850)
            case "GetIntlResource":
                // GetIntlResource(theID): the System file's international resources aren't here, so there
                // is none to give; a program falls back on its own formats.
                frame.returnGPR = 0
            case "GetIntlResourceTable":
                // GetIntlResourceTable(script, tableCode, itlHandle *, offset *, length *): NIL and zeros
                // for a table that can't be found.
                let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(5)) }
                for address in a[2...] { try heap.memory.write(GuestPortCodec.bytes(UInt32(0)), at: address) }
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
