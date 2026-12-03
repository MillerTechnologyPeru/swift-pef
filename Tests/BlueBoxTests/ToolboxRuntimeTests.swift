import CMORA
import PEFKit
import Testing
@testable import BlueBox

@Suite struct ToolboxRuntimeTests {
    private func symbol(_ name: String, library: String = "InterfaceLib",
                        kind: PEFSymbolClass = .tVector) -> GuestImport {
        GuestImport(library: library, symbol: name, symbolClass: kind)
    }

    @Test func bridgesClockReturnValues() {
        var runtime = ToolboxRuntime(ticks: { 0xFEDCBA98 })
        var frame = MORAInvocationFrame()
        #expect(runtime.dispatch(symbol("TickCount"), frame: &frame))
        #expect(frame.returnGPR == 0xFEDCBA98)
        #expect(runtime.dispatch(symbol("GetDblTime"), frame: &frame))
        #expect(frame.returnGPR == 30)
        #expect(runtime.dispatch(symbol("GetCaretTime"), frame: &frame))
        #expect(frame.returnGPR == 30)
        #expect(runtime.handledImportCount == 3)
    }

    @Test func keepsCursorStatePerRuntime() {
        var runtime = ToolboxRuntime()
        let other = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(runtime.dispatch(symbol("HideCursor"), frame: &frame))
        #expect(runtime.dispatch(symbol("HideCursor"), frame: &frame))
        #expect(runtime.dispatch(symbol("ShowCursor"), frame: &frame))
        #expect(!runtime.cursor.isVisible)
        #expect(other.cursor.isVisible)
        #expect(runtime.dispatch(symbol("InitCursor"), frame: &frame))
        #expect(runtime.cursor.isVisible)
        #expect(runtime.cursor.hideCount == 0)
    }

    @Test func flushesOnlySelectedEventsBeforeStopEvent() {
        var runtime = ToolboxRuntime()
        runtime.pendingEventKinds = [1, 4, 3, 1]
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            registers[0] = 0xFFFF0002 // Only the low 16 bits of an EventMask are significant.
            registers[1] = 1 << 3
        }
        #expect(runtime.dispatch(symbol("FlushEvents"), frame: &frame))
        #expect(runtime.pendingEventKinds == [4, 3, 1])
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            registers[0] = 0xFFFF
            registers[1] = 0
        }
        #expect(runtime.dispatch(symbol("FlushEvents"), frame: &frame))
        #expect(runtime.pendingEventKinds.isEmpty)
    }

    @Test func preservesEventsGeneratedOutsideLowLevelQueue() {
        var runtime = ToolboxRuntime()
        runtime.pendingEventKinds = [1, 6, 8, 15, 23]
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[0] = 0xFFFF }
        #expect(runtime.dispatch(symbol("FlushEvents"), frame: &frame))
        #expect(runtime.pendingEventKinds == [6, 8, 15, 23])
    }

    @Test func rejectsUnknownLibrariesSymbolsAndDataImports() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        frame.returnGPR = 0x1234
        #expect(!runtime.dispatch(symbol("TickCount", library: "OtherLib"), frame: &frame))
        #expect(!runtime.dispatch(symbol("UnknownToolboxCall"), frame: &frame))
        #expect(!runtime.dispatch(symbol("TickCount", kind: .data), frame: &frame))
        #expect(frame.returnGPR == 0x1234)
        #expect(runtime.handledImportCount == 0)
    }

    @Test func initializesPackedGlobalsFromThePortPointer() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        let pointer: UInt32 = 0x01000202
        withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[0] = pointer }
        var writes: [(UInt32, [UInt8])] = []
        #expect(runtime.dispatch(symbol("InitGraf"), frame: &frame, writeGuest: { address, bytes in
            writes.append((address, bytes))
            return true
        }))
        #expect(writes.count == 1)
        guard let (address, bytes) = writes.first else { return }
        #expect(address == pointer - 126)
        #expect(bytes.count == 130)
        #expect(Array(bytes[0..<4]) == [0, 0, 0, 1]) // randSeed
        #expect(Array(bytes[4..<10]) == [0x30, 0, 0, 0, 0x0A, 0]) // screenBits address and rowBytes
        #expect(Array(bytes[10..<18]) == [0, 0, 0, 0, 1, 0xE0, 2, 0x80]) // 640 x 480
        #expect(Array(bytes[110..<118]) == Array(repeating: 255, count: 8)) // black
        #expect(Array(bytes[118..<130]) == Array(repeating: 0, count: 12)) // white, nil thePort
        #expect(runtime.globalsAddress == address)
        #expect(runtime.quickDraw.currentPort == nil)
        #expect(runtime.quickDraw.random.seed == 1)
    }

    @Test func initGrafRejectsUnderflowWithoutWriting() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        var wrote = false
        #expect(!runtime.dispatch(symbol("InitGraf"), frame: &frame, writeGuest: { _, _ in
            wrote = true
            return true
        }))
        #expect(!wrote)
        #expect(runtime.guestMemoryFault == ToolboxMemoryFault(address: 0, write: true))
        #expect(runtime.globalsAddress == nil)
        #expect(runtime.handledImportCount == 0)
    }

    @Test func graphitesScreenSharesGuestPixels() throws {
        let memory = try GuestAddressSpace()
        try memory.commit(at: GuestQuickDrawGlobals.screenAddress, byteCount: GuestQuickDrawGlobals.screenByteCount)
        let runtime = ToolboxRuntime(screenPixels: memory.hostPointer(for: GuestQuickDrawGlobals.screenAddress))
        let screen = try #require(runtime.quickDraw.mainDevice)
        // The screen starts white, and a pixel is a zero byte, red, green and blue.
        #expect(screen.pixels.value(column: 1, row: 0) == 0x00FF_FFFF)
        memory.writeBigEndian(UInt32(0x0012_3456), at: GuestQuickDrawGlobals.screenAddress)
        #expect(screen.pixels.value(column: 0, row: 0) == 0x0012_3456)
        #expect(screen.pixels.baseAddress == memory.hostPointer(for: GuestQuickDrawGlobals.screenAddress))
    }

    @Test func initializesFontsOncePerRuntime() throws {
        var runtime = ToolboxRuntime()
        var other = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(runtime.fonts == nil)
        #expect(runtime.dispatch(symbol("InitFonts"), frame: &frame))
        let registry = try #require(runtime.fonts)
        #expect(registry.face(family: 0).familyName == "Chicago")
        #expect(runtime.dispatch(symbol("InitFonts"), frame: &frame))
        #expect(runtime.fonts === registry)
        #expect(other.fonts == nil)
        #expect(other.dispatch(symbol("InitFonts"), frame: &frame))
        #expect(other.fonts !== registry)
    }

    @Test func returnsActualFontFamiliesAndDefaultSize() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(runtime.dispatch(symbol("GetSysFont"), frame: &frame))
        #expect(frame.returnGPR == 0)
        #expect(runtime.dispatch(symbol("GetAppFont"), frame: &frame))
        #expect(frame.returnGPR == 3) // Actual Geneva ID, rather than the application-font alias 1.
        #expect(runtime.dispatch(symbol("GetDefFontSize"), frame: &frame))
        #expect(frame.returnGPR == 12)
    }

    @Test func writesPascalFontNamesAndEmptyUnknownName() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        for (family, expected): (UInt32, [UInt8]) in [
            (0, [7] + Array("Chicago".utf8)),
            (1, [6] + Array("Geneva".utf8)),
            (0xFFFFFFFF, [0])
        ] {
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                registers[0] = family
                registers[1] = 0x12345678
            }
            var result: [UInt8] = []
            let handled = runtime.dispatch(symbol("GetFontName"), frame: &frame, writeGuest: { address, bytes in
                #expect(address == 0x12345678)
                result = bytes
                return true
            })
            #expect(handled)
            #expect(result == expected)
        }
    }

    @Test func findsFontNumbersByName() {
        var runtime = ToolboxRuntime()
        for (name, expected): (String, [UInt8]) in [
            ("Chicago", [0, 0]), ("geneva", [0, 3]), ("No Such Font", [0, 0])
        ] {
            var frame = MORAInvocationFrame()
            withUnsafeMutableBytes(of: &frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                registers[0] = 0x100
                registers[1] = 0x200
            }
            let text = [UInt8(name.utf8.count)] + Array(name.utf8)
            var result: [UInt8] = []
            let handled = runtime.dispatch(symbol("GetFNum"), frame: &frame, readGuest: { address, count in
                address >= 0x100 ? Array(text[Int(address - 0x100)...].prefix(count)) : nil
            }, writeGuest: { address, bytes in
                #expect(address == 0x200)
                result = bytes
                return true
            })
            #expect(handled)
            #expect(result == expected, "\(name)")
        }
    }

    @Test func reportsRejectedFontNameWrite() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[1] = 0x12345678 }
        #expect(!runtime.dispatch(symbol("GetFontName"), frame: &frame, writeGuest: { _, _ in false }))
        #expect(runtime.guestMemoryFault == ToolboxMemoryFault(address: 0x12345678, write: true))
        #expect(runtime.handledImportCount == 0)
    }

    @Test func initializesScreenSizedWindowPortAndGuestRegionHandles() throws {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        var bytes: [UInt8] = []
        var destination: UInt32 = 0
        let initialized = runtime.dispatch(symbol("InitWindows"), frame: &frame, writeGuest: { address, data in
            destination = address
            bytes = data
            return true
        })
        #expect(initialized)
        #expect(destination == GuestWindowManager.address)
        #expect(bytes.count == 136)
        func word(at offset: Int) -> UInt32 {
            bytes.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        #expect(word(at: 2) == GuestQuickDrawGlobals.screenAddress)
        #expect(Array(bytes[6..<8]) == [0x0A, 0])
        #expect(Array(bytes[16..<24]) == [0, 0, 0, 0, 1, 0xE0, 2, 0x80])
        #expect(word(at: 24) == GuestWindowManager.visibleHandle)
        #expect(word(at: 28) == GuestWindowManager.clipHandle)
        #expect(word(at: 108) == GuestWindowManager.visibleRegion)
        #expect(word(at: 112) == GuestWindowManager.clipRegion)
        #expect(Array(bytes[116..<126]) == [0, 10, 0, 0, 0, 0, 1, 0xE0, 2, 0x80])
        let port = try #require(runtime.windowManagerPort)
        #expect(port.portRect == runtime.quickDraw.mainDevice?.bounds)
        #expect(port.pixels === runtime.quickDraw.mainDevice?.pixels)
        #expect(runtime.dispatch(symbol("InitWindows"), frame: &frame)) // Preserve an existing port.
        #expect(runtime.windowManagerPort === port)
        var returned: [UInt8] = []
        withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[0] = 0x01000000 }
        let queried = runtime.dispatch(symbol("GetWMgrPort"), frame: &frame, writeGuest: { address, data in
            #expect(address == 0x01000000)
            returned = data
            return true
        })
        #expect(queried)
        #expect(returned == [0x22, 0, 0, 0])
        #expect(runtime.dispatch(symbol("FrontWindow"), frame: &frame))
        #expect(frame.returnGPR == 0)
    }

    @Test func failedWindowInitializationDoesNotPublishPort() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(!runtime.dispatch(symbol("InitWindows"), frame: &frame, writeGuest: { _, _ in false }))
        #expect(runtime.windowManagerPort == nil)
        #expect(runtime.guestMemoryFault == ToolboxMemoryFault(address: GuestWindowManager.address, write: true))
        #expect(runtime.handledImportCount == 0)
    }

    @Test func windowQueriesRequireInitializedManager() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(!runtime.dispatch(symbol("GetWMgrPort"), frame: &frame, writeGuest: { _, _ in true }))
        #expect(!runtime.dispatch(symbol("FrontWindow"), frame: &frame))
        #expect(runtime.handledImportCount == 0)
    }

    @Test func rejectsWindowPortOutputPointer() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(runtime.dispatch(symbol("InitWindows"), frame: &frame, writeGuest: { _, _ in true }))
        withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[0] = 0x12345678 }
        #expect(!runtime.dispatch(symbol("GetWMgrPort"), frame: &frame, writeGuest: { _, _ in false }))
        #expect(runtime.guestMemoryFault == ToolboxMemoryFault(address: 0x12345678, write: true))
        #expect(runtime.handledImportCount == 1)
    }

    private var black: UInt32 { 0 }
    private var white: UInt32 { 0x00FF_FFFF }

    @Test func drawsEmptyMenuBarWithoutChangingDesktopOrCurrentPort() throws {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(runtime.dispatch(symbol("InitWindows"), frame: &frame, writeGuest: { _, _ in true }))
        let screen = try #require(runtime.quickDraw.mainDevice)
        screen.pixels.fill(screen.bounds, with: black)
        runtime.quickDraw.currentPort = runtime.windowManagerPort
        let previousPort = runtime.quickDraw.currentPort
        #expect(runtime.dispatch(symbol("InitMenus"), frame: &frame))
        #expect(screen.pixels.value(column: 10, row: 0) == white)
        #expect(screen.pixels.value(column: 10, row: 18) == white)
        #expect(screen.pixels.value(column: 10, row: 19) == black)
        #expect(screen.pixels.value(column: 10, row: 20) == black)
        #expect(runtime.quickDraw.currentPort === previousPort)
        #expect(runtime.menuManager?.menuIDs.isEmpty == true)
        let manager = try #require(runtime.menuManager)
        #expect(runtime.dispatch(symbol("InitMenus"), frame: &frame))
        #expect(runtime.menuManager === manager)
        #expect(runtime.dispatch(symbol("GetMBarHeight"), frame: &frame))
        #expect(frame.returnGPR == 20)
    }

    @Test func clearMenuBarWaitsForExplicitRedraw() throws {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(runtime.dispatch(symbol("InitWindows"), frame: &frame, writeGuest: { _, _ in true }))
        #expect(runtime.dispatch(symbol("InitMenus"), frame: &frame))
        let screen = try #require(runtime.quickDraw.mainDevice)
        screen.pixels.fill(screen.bounds, with: black)
        #expect(runtime.dispatch(symbol("ClearMenuBar"), frame: &frame))
        #expect(screen.pixels.value(column: 10, row: 0) == black)
        #expect(runtime.dispatch(symbol("DrawMenuBar"), frame: &frame))
        #expect(screen.pixels.value(column: 10, row: 0) == white)
        #expect(screen.pixels.value(column: 10, row: 19) == black)
    }

    @Test func menuCallsRequireTheirManagerAndRemainPerRuntime() {
        var runtime = ToolboxRuntime()
        var other = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(!runtime.dispatch(symbol("InitMenus"), frame: &frame))
        #expect(!runtime.dispatch(symbol("DrawMenuBar"), frame: &frame))
        #expect(!runtime.dispatch(symbol("ClearMenuBar"), frame: &frame))
        #expect(runtime.handledImportCount == 0)
        #expect(runtime.dispatch(symbol("InitWindows"), frame: &frame, writeGuest: { _, _ in true }))
        #expect(runtime.dispatch(symbol("InitMenus"), frame: &frame))
        #expect(other.menuManager == nil)
        #expect(!other.dispatch(symbol("DrawMenuBar"), frame: &frame))
    }

    @Test func initializesEmptyTextEditScrapOnceAndReturnsGuestHandle() {
        var runtime = ToolboxRuntime()
        let other = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        var writes: [(UInt32, [UInt8])] = []
        let initialized = runtime.dispatch(symbol("TEInit"), frame: &frame, writeGuest: { address, bytes in
            writes.append((address, bytes))
            return true
        })
        #expect(initialized)
        #expect(writes.count == 1)
        #expect(writes.first?.0 == GuestTextEdit.scrapHandle)
        #expect(writes.first?.1 == [0, 0, 0, 0])
        #expect(runtime.textEditScrapLength == 0)
        #expect(other.textEditScrapLength == nil)
        #expect(runtime.dispatch(symbol("TEInit"), frame: &frame)) // Existing scrap is preserved.
        for name in ["TEScrapHandle", "TEGetScrapHandle"] {
            #expect(runtime.dispatch(symbol(name), frame: &frame))
            #expect(frame.returnGPR == GuestTextEdit.scrapHandle)
        }
        #expect(runtime.dispatch(symbol("TEGetScrapLength"), frame: &frame))
        #expect(frame.returnGPR == 0)
    }

    @Test func failedTextEditInitializationDoesNotPublishScrap() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(!runtime.dispatch(symbol("TEInit"), frame: &frame, writeGuest: { _, _ in false }))
        #expect(runtime.textEditScrapLength == nil)
        #expect(runtime.guestMemoryFault == ToolboxMemoryFault(address: GuestTextEdit.scrapHandle, write: true))
        #expect(runtime.handledImportCount == 0)
    }

    @Test func textEditScrapQueriesRequireInitialization() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        frame.returnGPR = 0x1234
        for name in ["TEScrapHandle", "TEGetScrapHandle", "TEGetScrapLength"] {
            #expect(!runtime.dispatch(symbol(name), frame: &frame))
        }
        #expect(frame.returnGPR == 0x1234)
        #expect(runtime.handledImportCount == 0)
    }

    @Test func initializesPerRunDialogDefaultsAndRetainsGuestResumePointer() {
        var runtime = ToolboxRuntime()
        let other = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[0] = 0x12345678 }
        #expect(runtime.dispatch(symbol("InitDialogs"), frame: &frame))
        #expect(runtime.dialogs?.resumeProcedure == 0x12345678)
        #expect(runtime.dialogs?.font == 0)
        #expect(runtime.dialogs?.parameterText.map(\.bytes) == [[], [], [], []])
        #expect(other.dialogs == nil)
    }

    @Test func setsDialogFontThroughBothSpellings() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(!runtime.dispatch(symbol("SetDialogFont"), frame: &frame))
        #expect(runtime.dispatch(symbol("InitDialogs"), frame: &frame))
        for name in ["SetDialogFont", "SetDAFont"] {
            withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[0] = 0xFFFFFFFF }
            #expect(runtime.dispatch(symbol(name), frame: &frame))
            #expect(runtime.dialogs?.font == -1)
        }
    }

    @Test func copiesAllFourDialogParametersAsMacRomanBytes() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(runtime.dispatch(symbol("InitDialogs"), frame: &frame))
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            for index in 0..<4 { registers[index] = UInt32(100 + index) }
        }
        var strings: [[UInt8]] = [[1, 0x8E], [0], [3, 65, 66, 67], [1, 90]]
        let handled = runtime.dispatch(symbol("ParamText"), frame: &frame, readGuest: { address, count in
            Array(strings[Int(address) - 100].prefix(count))
        })
        #expect(handled)
        strings[0] = [0] // The manager owns its copy, independent of the guest source.
        #expect(runtime.dialogs?.parameterText.map(\.bytes) == [[0x8E], [], [65, 66, 67], [90]])
    }

    @Test func truncatedDialogParameterDoesNotPublishPartialChanges() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        #expect(runtime.dispatch(symbol("InitDialogs"), frame: &frame))
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            for index in 0..<4 { registers[index] = UInt32(100 + index) }
        }
        #expect(!runtime.dispatch(symbol("ParamText"), frame: &frame, readGuest: { address, count in
            address == 101 ? [3] : Array([1, 65].prefix(count))
        }))
        #expect(runtime.guestMemoryFault == ToolboxMemoryFault(address: 101, write: false))
        #expect(runtime.dialogs?.parameterText.map(\.bytes) == [[], [], [], []])
        #expect(runtime.handledImportCount == 1)
    }

    @Test func gestaltWritesBigEndianGuestResponseAndReturnsNoErr() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { bytes in
            let registers = bytes.bindMemory(to: UInt32.self)
            registers[0] = 0x73797361 // sysa
            registers[1] = 0x01000000
        }
        var result: [UInt8] = []
        let handled = runtime.dispatch(symbol("Gestalt"), frame: &frame, writeGuest: { address, bytes in
            #expect(address == 0x01000000)
            result = bytes
            return true
        })
        #expect(handled)
        #expect(frame.returnGPR == 0)
        #expect(result == [0, 0, 0, 2])
    }

    @Test func unknownGestaltSelectorLeavesResponseUntouched() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[0] = 0x7174696D } // qtim
        var wrote = false
        #expect(runtime.dispatch(symbol("Gestalt"), frame: &frame, writeGuest: { _, _ in wrote = true; return true }))
        #expect(!wrote)
        #expect(Int32(bitPattern: frame.returnGPR) == -5551)
        #expect(runtime.guestMemoryFault == nil)
    }

    @Test func gestaltRejectsInvalidResponseDestination() {
        var runtime = ToolboxRuntime()
        var frame = MORAInvocationFrame()
        withUnsafeMutableBytes(of: &frame.gpr) { $0.bindMemory(to: UInt32.self)[0] = 0x73797361 }
        #expect(!runtime.dispatch(symbol("Gestalt"), frame: &frame, writeGuest: { _, _ in false }))
        #expect(runtime.guestMemoryFault == ToolboxMemoryFault(address: 0, write: true))
        #expect(runtime.handledImportCount == 0)
    }

    @Test func guestProfileDoesNotAdvertiseHostOSOrOptionalManagers() {
        let table = GuestGestalt.makeTable()
        #expect(table["sysv"] == 0x0900)
        #expect(table["ram "] == Int32(GuestHeap.byteCount))
        #expect(table["lram"] == Int32(GuestHeap.byteCount))
        #expect(table["qd  "] == 0)
        for selector: UInt32 in [0x7174696D, 0x70706366, 0x73797331, 0x63617262] { // qtim, ppcf, sys1, carb
            // No QuickTime, processor feature bitmap, modern OS version parts, or Carbon claim.
            #expect(table[.init(rawValue: selector)] == nil)
        }
    }
}
