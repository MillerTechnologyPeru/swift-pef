import CMORA
import Graphite

/// The Scrap Manager's desk scrap, kept in the guest's own heap: a handle of entries, each a type, a length
/// and the data padded to an even length. Nothing is shared with the host's clipboard.
struct GuestScrap {
    static let symbols: Set<String> = ["InfoScrap", "ZeroScrap", "PutScrap", "GetScrap", "UnloadScrap", "LoadScrap"]
    /// noTypeErr.
    private static let noType: Int32 = -102

    private var entries: [(type: UInt32, bytes: [UInt8])] = []
    private var count: UInt16 = 0
    /// The ScrapStuff record and its scrapHandle, once a program has asked for them.
    private var record: UInt32 = 0
    private var handle: UInt32 = 0

    private var contents: [UInt8] {
        entries.flatMap { entry in
            GuestPortCodec.bytes(entry.type) + GuestPortCodec.bytes(UInt32(entry.bytes.count)) + entry.bytes
                + (entry.bytes.count & 1 == 0 ? [] : [0])
        }
    }

    mutating func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "InfoScrap":
                try publish(&heap)
                frame.returnGPR = record
            case "ZeroScrap":
                entries = []
                count &+= 1
                if record != 0 { try publish(&heap) }
                frame.returnGPR = 0
            case "PutScrap":
                // PutScrap(length, theType, source).
                let length = Int(Int32(bitPattern: a[0]))
                guard length >= 0 else { throw MacError.parameter }
                entries.append((a[1], length == 0 ? [] : try heap.memory.read(a[2], count: length)))
                if record != 0 { try publish(&heap) }
                frame.returnGPR = 0
            case "GetScrap":
                // GetScrap(hDest, theType, offset): the data's length, or noTypeErr. offset gets where the
                // data starts in the scrap; a nil hDest only asks.
                var offset = 0
                var found: [UInt8]?
                for entry in entries {
                    offset += 8
                    if entry.type == a[1] { found = entry.bytes; break }
                    offset += (entry.bytes.count + 1) & ~1
                }
                guard let found else {
                    frame.returnGPR = UInt32(bitPattern: Self.noType)
                    return true
                }
                if a[0] != 0 { try fill(a[0], with: found, &heap) }
                if a[2] != 0 { try heap.memory.write(GuestPortCodec.bytes(UInt32(offset)), at: a[2]) }
                frame.returnGPR = UInt32(found.count)
            case "UnloadScrap", "LoadScrap":
                // The scrap stays in memory.
                frame.returnGPR = 0
            default:
                return false
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
            frame.returnGPR = UInt32(bitPattern: error.code)
        }
        return true
    }

    private func fill(_ handle: UInt32, with bytes: [UInt8], _ heap: inout GuestHeap) throws(MacError) {
        heap.setHandleSize(handle, Int32(bytes.count))
        guard heap.lastError == 0 else { throw MacError(Int32(heap.lastError)) }
        guard !bytes.isEmpty else { return }
        let data = GuestPortCodec.long(try heap.memory.read(handle, count: 4), 0)
        try heap.memory.write(bytes, at: data)
    }

    /// Writes the ScrapStuff: scrapSize, scrapHandle, scrapCount, scrapState (positive: in memory) and a nil
    /// scrapName.
    private mutating func publish(_ heap: inout GuestHeap) throws(MacError) {
        if record == 0 {
            record = heap.newPointer(size: 16, clear: true)
            handle = heap.newHandle(size: 0, clear: true)
            guard record != 0, handle != 0 else { throw MacError(Int32(heap.lastError)) }
        }
        let bytes = contents
        try fill(handle, with: bytes, &heap)
        try heap.memory.write(GuestPortCodec.bytes(UInt32(bytes.count)) + GuestPortCodec.bytes(handle)
            + GuestPortCodec.bytes(count) + GuestPortCodec.bytes(UInt16(1)), at: record)
    }
}
