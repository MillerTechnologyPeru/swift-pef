import CMORA
import Graphite

/// The guest's Process Manager: Graphite's `ProcessManager`, which owns the process list and the answers
/// (ReferenceTests/Retro68/ProcessManager-macos-9.2.2-ppc.txt), with the guest's records read and written here.
/// Only two processes run: the Finder, which launched the application, and the application.
enum GuestProcessManager {

    enum Outcome {
        case handled
        case unsupported
        case fault(ToolboxMemoryFault)
    }

    /// The serial numbers the Mac OS 9.2.2 capture gave the Finder and a program it opened.
    static let finder = ProcessSerialNumber(low: 0x01F2_0001)
    static let application = ProcessSerialNumber(low: 0x0227_0001)

    /// What GetProcessInformation reports for the Finder and the application opened from it.
    static func standard(applicationName: PascalString?) -> ProcessManager {
        let name = applicationName ?? PascalString(bytes: Array("BlueBox".utf8))
        func record(_ name: PascalString, _ number: ProcessSerialNumber, type: FourCharCode, signature: FourCharCode,
                    mode: UInt32, launcher: ProcessSerialNumber) -> ProcessRecord {
            ProcessRecord(name: name, number: number, type: type, signature: signature, mode: mode,
                          location: GuestHeap.address, size: GuestHeap.byteCount, freeMemory: GuestHeap.byteCount,
                          launcher: launcher, launchDate: 1, activeTime: 1,
                          applicationVolume: GuestFileManager.volume, applicationParent: 2)
        }
        return ProcessManager(processes: [
            record(PascalString(bytes: Array("Finder".utf8)), finder, type: "FNDR", signature: "MACS", mode: 0x0001_7BEC, launcher: .none),
            record(name, application, type: "APPL", signature: "????", mode: 0x80, launcher: finder),
        ], current: application, front: finder)
    }

    private static func serialNumber(at address: UInt32, read: (UInt32, Int) -> [UInt8]?) -> ProcessSerialNumber? {
        guard let bytes = read(address, 8), bytes.count == 8 else { return nil }
        func word(_ offset: Int) -> UInt32 { bytes[offset ..< offset + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        return ProcessSerialNumber(high: word(0), low: word(4))
    }

    private static func bytes(_ psn: ProcessSerialNumber) -> [UInt8] {
        var writer = BigEndianWriter(capacity: 8)
        writer.write(psn.high)
        writer.write(psn.low)
        return writer.bytes
    }

    /// ProcessInfoRec: length, name pointer, number, type, signature, mode, location, size, free memory,
    /// launcher, launch date, active time and the FSSpec pointer; 60 bytes. Name and spec are written only
    /// through the pointers the caller gave.
    private static func writeInformation(_ info: ProcessRecord, at address: UInt32, namePointer: UInt32, specPointer: UInt32,
                                         freeMemory: UInt32, write: (UInt32, [UInt8]) -> Bool) -> ToolboxMemoryFault? {
        var writer = BigEndianWriter(capacity: 60)
        writer.write(ProcessManager.informationRecordLength)
        writer.write(namePointer)
        writer.write(info.number.high)
        writer.write(info.number.low)
        writer.write(info.type.rawValue)
        writer.write(info.signature.rawValue)
        writer.write(info.mode)
        writer.write(info.location)
        writer.write(info.size)
        writer.write(freeMemory)
        writer.write(info.launcher.high)
        writer.write(info.launcher.low)
        writer.write(info.launchDate)
        writer.write(info.activeTime)
        writer.write(specPointer)
        guard write(address, writer.bytes) else { return ToolboxMemoryFault(address: address, write: true) }
        if namePointer != 0, !write(namePointer, info.name.lengthPrefixed) {
            return ToolboxMemoryFault(address: namePointer, write: true)
        }
        if specPointer != 0 {
            var spec = BigEndianWriter(capacity: 70)
            spec.write(info.applicationVolume)
            spec.write(info.applicationParent)
            var bytes = spec.bytes + info.applicationName.lengthPrefixed
            bytes.append(contentsOf: [UInt8](repeating: 0, count: max(0, 70 - bytes.count)))
            if !write(specPointer, bytes) { return ToolboxMemoryFault(address: specPointer, write: true) }
        }
        return nil
    }

    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, processes: inout ProcessManager,
                         freeMemory: UInt32, read: (UInt32, Int) -> [UInt8]?, write: (UInt32, [UInt8]) -> Bool) -> Outcome {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
        func fault(_ address: UInt32, write: Bool = false) -> Outcome { .fault(ToolboxMemoryFault(address: address, write: write)) }
        func store(_ psn: ProcessSerialNumber, at address: UInt32) -> Outcome? {
            write(address, bytes(psn)) ? nil : fault(address, write: true)
        }
        switch symbol {
        case "GetCurrentProcess", "GetFrontProcess":
            let psn = symbol == "GetCurrentProcess" ? processes.currentProcess() : processes.frontProcess()
            if let failure = store(psn, at: a[0]) { return failure }
            frame.returnGPR = 0
        case "GetNextProcess":
            guard let psn = serialNumber(at: a[0], read: read) else { return fault(a[0]) }
            do throws(MacError) {
                let next = try processes.nextProcess(after: psn)
                if let failure = store(next, at: a[0]) { return failure }
                frame.returnGPR = 0
            } catch {
                // The serial number is left at kNoProcess.
                if let failure = store(.none, at: a[0]) { return failure }
                frame.returnGPR = UInt32(bitPattern: error.code)
            }
        case "GetProcessInformation":
            guard let psn = serialNumber(at: a[0], read: read) else { return fault(a[0]) }
            guard let header = read(a[1], 8), header.count == 8 else { return fault(a[1]) }
            func word(_ offset: Int) -> UInt32 { header[offset ..< offset + 4].reduce(0) { $0 << 8 | UInt32($1) } }
            let length = word(0), namePointer = word(4)
            guard let tail = read(a[1] &+ 56, 4), tail.count == 4 else { return fault(a[1] &+ 56) }
            let specPointer = tail.reduce(0) { $0 << 8 | UInt32($1) }
            do throws(MacError) {
                let info = try processes.information(for: psn, recordLength: length)
                if let failure = writeInformation(info, at: a[1], namePointer: namePointer, specPointer: specPointer,
                                                  freeMemory: freeMemory, write: write) { return .fault(failure) }
                frame.returnGPR = 0
            } catch {
                frame.returnGPR = UInt32(bitPattern: error.code)
            }
        case "SameProcess":
            guard let first = serialNumber(at: a[0], read: read) else { return fault(a[0]) }
            guard let second = serialNumber(at: a[1], read: read) else { return fault(a[1]) }
            guard write(a[2], [processes.same(first, second) ? 1 : 0]) else { return fault(a[2], write: true) }
            frame.returnGPR = 0
        case "SetFrontProcess":
            guard let psn = serialNumber(at: a[0], read: read) else { return fault(a[0]) }
            do throws(MacError) {
                try processes.setFrontProcess(psn)
                frame.returnGPR = 0
            } catch {
                frame.returnGPR = UInt32(bitPattern: error.code)
            }
        default:
            return .unsupported
        }
        return .handled
    }
}
