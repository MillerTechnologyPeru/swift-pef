import CMORA
import Graphite

/// The date, desk accessory and file calls a small application makes besides the managers' own.
enum GuestMiscCalls {
    static let symbols: Set<String> = ["SecondsToDate", "OpenDeskAcc", "FSWrite", "FlushVol", "GetVRefNum"]

    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                         files: GuestFileManager) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
        let reference = Int16(truncatingIfNeeded: a[0])
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "SecondsToDate":
                // SecondsToDate(secs, d): a DateTimeRec is seven words.
                let parts = MacDate(classicSeconds: a[0]).parts
                let words = [parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second, parts.dayOfWeek]
                try heap.memory.write(words.flatMap { GuestPortCodec.bytes(UInt16(bitPattern: $0)) }, at: a[1])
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
