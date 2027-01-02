import CMORA
import Graphite
import GraphiteSound
#if canImport(Glibc)
import Foundation
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// The fixed-address memory the Toolbox services use (QuickDraw globals, the screen, the Window
/// Manager's port, the TextEdit scrap and the application heap), mapped at those addresses in this
/// process for a natively executed fragment, whose accesses are real. A mapping that cannot be
/// placed exactly where the services expect it fails the launch rather than moving.
final class NativeToolboxMemory {
    /// A zero-filled page that data imports other than `qd` point at, so an application that names
    /// one (BBEdit's `CallComponentUPP`) still loads. Reading one gives zero; the emulated runner
    /// faults on the access instead.
    static let unresolvedDataAddress: UInt32 = 0x2400_0000
    static let unresolvedDataByteCount = 4096

    private static let layout: [(address: UInt32, byteCount: Int)] = [
        (GuestQuickDrawGlobals.address, Int(GuestQuickDrawGlobals.byteCount)),
        (GuestQuickDrawGlobals.screenAddress, GuestQuickDrawGlobals.screenByteCount),
        (GuestWindowManager.address, Int(GuestWindowManager.byteCount)),
        (GuestTextEdit.scrapHandle, Int(GuestTextEdit.byteCount)),
        (unresolvedDataAddress, unresolvedDataByteCount),
        (GuestHeap.address, Int(GuestHeap.byteCount)),
    ]

    private var mappings: [(pointer: UnsafeMutableRawPointer, byteCount: Int)] = []
    private(set) var regions: [NativeMemoryRegion] = []

    /// Where the screen's pixels are, for the QuickDraw screen device.
    let screenPixels: UnsafeMutableRawPointer

    init() throws {
        let pageSize = Int(sysconf(Int32(_SC_PAGESIZE)))
        guard pageSize > 0 else { throw BlueBoxError.addressSpaceReservationFailed }
        var screen: UnsafeMutableRawPointer?
        do {
            for (address, byteCount) in Self.layout {
                let size = (byteCount + pageSize - 1) / pageSize * pageSize
                // A hint, not MAP_FIXED: an address already in use must not be replaced.
                guard let hint = UnsafeMutableRawPointer(bitPattern: UInt(address)),
                      let pointer = mmap(hint, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
                      pointer != MAP_FAILED else { throw BlueBoxError.mmapFailed }
                guard UInt(bitPattern: pointer) == UInt(address) else {
                    _ = munmap(pointer, size)
                    throw BlueBoxError.guestLayoutTooLarge
                }
                mappings.append((pointer, size))
                regions.append(NativeMemoryRegion(address: address,
                                                  bytes: UnsafeMutableRawBufferPointer(start: pointer, count: byteCount),
                                                  writable: true))
                if address == GuestQuickDrawGlobals.screenAddress { screen = pointer }
            }
        } catch {
            for mapping in mappings { _ = munmap(mapping.pointer, mapping.byteCount) }
            throw error
        }
        screenPixels = screen!
        try mapNullFunction(pageSize: pageSize)
        // The fragment's own stack: guests pass pointers to locals to the Toolbox.
        if let stack = Self.stackRegion() { regions.append(stack) }
    }

    /// The guest function that returns 0 (`GuestRAVE`): its two instructions and its transition vector,
    /// written and then sealed as code.
    private func mapNullFunction(pageSize: Int) throws {
        let address = GuestRAVE.nullFunctionAddress
        guard let hint = UnsafeMutableRawPointer(bitPattern: UInt(address)),
              let pointer = mmap(hint, pageSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              pointer != MAP_FAILED else { throw BlueBoxError.mmapFailed }
        mappings.append((pointer, pageSize))
        guard UInt(bitPattern: pointer) == UInt(address) else { throw BlueBoxError.guestLayoutTooLarge }
        for (index, word) in [0x3860_0000, 0x4E80_0020, address, 0].enumerated() {
            pointer.storeBytes(of: word.bigEndian, toByteOffset: index * 4, as: UInt32.self)
        }
        mora_flush_instruction_cache(pointer, 16)
        guard mprotect(pointer, pageSize, PROT_READ | PROT_EXEC) == 0 else { throw BlueBoxError.sectionProtectionFailed }
        regions.append(NativeMemoryRegion(address: address,
                                          bytes: UnsafeMutableRawBufferPointer(start: pointer, count: 16),
                                          writable: false, executable: true))
    }

    /// The lines of /proc/self/maps. Read with stdio: procfs files report no size, so reading them
    /// whole through Foundation can stop early.
    private static func mapsLines() -> [String] {
        #if canImport(Glibc)
        guard let file = fopen("/proc/self/maps", "r") else { return [] }
        defer { fclose(file) }
        var lines: [String] = []
        var buffer = [CChar](repeating: 0, count: 1024)
        while fgets(&buffer, Int32(buffer.count), file) != nil {
            lines.append(String(cString: buffer).trimmingCharacters(in: .newlines))
        }
        return lines
        #else
        return []
        #endif
    }

    /// The top of the process's stack, where the guest's frames are, up to 8 MB down (the usual stack
    /// limit; pages not yet grown are mapped by the kernel on access). Only where /proc reports the
    /// stack, and only if it lies in the 32-bit address space the guest has.
    private static func stackRegion() -> NativeMemoryRegion? {
        #if canImport(Glibc)
        guard let line = Self.mapsLines().first(where: { $0.hasSuffix("[stack]") }),
              let range = line.split(separator: " ").first?.split(separator: "-"), range.count == 2,
              let high = UInt(range[1], radix: 16), UInt64(high) <= 1 << 32 else { return nil }
        let count = 8 << 20
        guard high >= UInt(count), let start = UnsafeMutableRawPointer(bitPattern: high - UInt(count)),
              let address = UInt32(exactly: high - UInt(count)) else { return nil }
        return NativeMemoryRegion(address: address, bytes: UnsafeMutableRawBufferPointer(start: start, count: count),
                                  writable: true)
        #else
        return nil
        #endif
    }

    deinit {
        for mapping in mappings { _ = munmap(mapping.pointer, mapping.byteCount) }
    }
}

/// Toolbox services for a natively executed fragment: the same ToolboxRuntime the emulated runner
/// uses, reached through the native memory's checked reads and writes.
struct NativeToolbox {
    private(set) var runtime: ToolboxRuntime

    /// Whether a call no handler serves answers zero and the run goes on.
    var hostFonts: FontFinder? {
        get { runtime.hostFonts }
        set { runtime.hostFonts = newValue }
    }

    var keepsGoing: Bool {
        get { runtime.keepsGoing }
        set { runtime.keepsGoing = newValue }
    }

    /// `screenPixels` is the native screen mapping, which must outlive the toolbox.
    /// `image` gives the Code Fragment Manager the fragment's exports and the InterfaceLib imports.
    init(screenPixels: UnsafeMutableRawPointer? = nil, resources: ResourceFile? = nil, files: [GuestFile] = [],
         image: NativePEFImage? = nil, name: PascalString? = nil) {
        var symbols = image?.fragmentSymbols
        if let name { symbols?.name = name }
        runtime = ToolboxRuntime(screenPixels: screenPixels, resources: resources, files: files,
                                 fragmentSymbols: symbols, interfaceLibExports: image?.interfaceLibExports)
        runtime.rave.methodVectors = image?.raveVectors ?? 0
    }

    /// The addresses of the data imports: QuickDraw's globals for `qd`, and a zero page for the rest.
    static func resolveData(_ imported: GuestImport) -> UInt32? {
        guard imported.library == "InterfaceLib" else { return nil }
        return imported.symbol == "qd" ? GuestQuickDrawGlobals.address : NativeToolboxMemory.unresolvedDataAddress
    }

    /// Maps the low-memory globals. False if the kernel doesn't allow a mapping at address zero.
    static func mapLowMemory(writable: Bool = false) -> Bool {
        guard mora_low_memory_map() != 0, !writable || mora_low_memory_allow_writes() != 0 else { return false }
        updateLowMemory()
        return true
    }

    private static func updateLowMemory() {
        mora_low_memory_set_time(MacDate.now.classicSeconds)
    }

    /// Called with the ticks a WaitNextEvent with nothing to report may sleep.
    mutating func onIdle(_ idle: @escaping (UInt32) -> Void) { runtime.idle = idle }
    mutating func receive(_ input: HostInput) { runtime.receive(input) }
    /// Choices made outside the guest, such as in a desktop's menu bar, from any thread.
    var menuChoices: MenuChoiceQueue { runtime.menuChoices }
    /// Tells the observer of the guest's menus when they change.
    mutating func onMenus(_ observer: @escaping @Sendable (GuestMenuSnapshot) -> Void) { runtime.menuObserver = observer }
    /// Plays the guest's sounds through the device this opens.
    mutating func onSound(_ open: @escaping () -> (any AudioOutput)?) { runtime.sound.makeOutput = open }
    mutating func onWaitForInput(_ wait: @escaping () -> [HostInput]?) { runtime.waitForInput = wait }

    /// The guest routine the last call asked to have run, if it asked for one. The caller runs it, with the
    /// toolbox free to serve the routine's own calls, then calls `completeCallback`.
    mutating func takeCallback() -> GuestPPCInvocation? { runtime.takeAppleEventCallback() }

    mutating func completeCallback(result: UInt32 = 0, memory: NativeGuestMemory) -> UInt32? {
        runtime.completeAppleEventCallback(result: result, read: { memory.read(at: $0, count: $1) },
                                           write: { memory.write(at: $0, bytes: $1) })
    }

    mutating func dispatch(_ imported: GuestImport, frame: inout MORAInvocationFrame, memory: NativeGuestMemory) -> Bool {
        // Programs read Time directly, so it is as current as their last Toolbox call.
        Self.updateLowMemory()
        return runtime.dispatch(imported, frame: &frame,
                                readGuest: { memory.read(at: $0, count: $1) },
                                writeGuest: { memory.write(at: $0, bytes: $1) })
    }
}
