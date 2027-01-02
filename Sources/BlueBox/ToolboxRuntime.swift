import CMORA
import Graphite
import GraphiteEvents

struct ToolboxMemoryFault: Error, Equatable {
    let address: UInt32
    let write: Bool
}

private struct GuestResourceKey: Hashable {
    let reference: Int16
    let type: FourCharCode
    let id: Int16
}

/// Per-fragment Toolbox state. Guest pointers are never treated as host pointers.
struct ToolboxRuntime {
    let ticks: () -> UInt32
    /// Keyboard and mouse state: nothing is pressed until a host reports input.
    let input = InputState()
    let quickDraw: QuickDraw
    var cursor: CursorState { quickDraw.cursor }
    private(set) var handledImportCount: UInt64 = 0
    private(set) var guestMemoryFault: ToolboxMemoryFault?
    private(set) var globalsAddress: UInt32?
    var ports = GuestPorts()
    /// The guest's windows, once InitWindows has run.
    var windows: GuestWindows?
    var controls = GuestControls()
    private var currentA5: UInt32?
    private var grayRegion: UInt32?
    private(set) var fonts: FontRegistry?
    private(set) var windowManagerPort: Port?
    private(set) var menuManager: HeadlessMenuManager?
    private(set) var textEditScrapLength: UInt32?
    private(set) var dialogs: DialogManagerState?
    var heap = GuestHeap()
    private var objectSupport = GuestObjectSupport()
    /// The VCB queue header, once a program has asked for it.
    private var volumeQueue: UInt32 = 0
    private var scrap = GuestScrap()
    private var devices = GuestDevices()
    private var probeCalls = GuestProbeCalls()
    private var palettes = GuestPalettes()
    private let gestalt = GuestGestalt.makeTable()
    /// The Resource Manager's chain of open resource files, over the File Manager's file system.
    let resourceChain: ResourceChain
    private(set) var lastResourceError: Int32 = 0
    /// The file number of the application's own resource file (CurApRefNum), 0 when it has none.
    private var applicationReference: Int16 = 0
    private var resourceHandles: [GuestResourceKey: UInt32] = [:]
    /// The System file's keyboard layout, once asked for.
    private var keyboardLayoutHandle: UInt32 = 0
    private var systemCursorHandles: [Int16: UInt32] = [:]
    /// The in-memory map handle the guest sees for each open resource file, by file number.
    private var mapHandles: [Int16: UInt32] = [:]
    /// The Device Manager's unit table, with no drivers open.
    private let deviceControlTable = DeviceControlTable()
    private(set) var pendingAlert: GuestAlert?
    let appleEventHandlers = GuestAppleEventHandlers()
    private var routineDescriptors: Set<UInt32> = []
    let fileManager: GuestFileManager
    /// Graphite's Code Fragment Manager, with the application registered
    /// as connection 1 when its exports are known, then InterfaceLib, which
    /// BlueBox serves, exporting the imports the application resolved. BlueBox
    /// can't yet load other fragments, so no other library is available.
    private var fragments = CodeFragmentRegistry<UInt32>()
    private var drawSprocket = GuestDrawSprocket()
    var rave = GuestRAVE()
    var dialog: GuestDialog?

    /// ModalDialog's filter procedure, the event it is looking at, and the record that is written to for it.
    var modalDialogFilter: UInt32 = 0
    var modalDialogEvent: ClassicEvent?
    var modalDialogEventRecord: UInt32 = 0

    /// The printer that prints to files.
    var printing = GuestPrinting()

    /// The last text service document's ID.
    var nextTextServiceDocument: UInt32 = 0x5453_0000

    /// Keeps a refused access for the runner to report.
    mutating func noteFault(_ fault: ToolboxMemoryFault) { guestMemoryFault = fault }
    /// The dialogs that are windows, by their window.
    var dialogWindows: [UInt32: GuestDialogWindow] = [:]
    /// The menus a pop-up control has added its fonts or resources to.
    var filledPopUpMenus: Set<UInt32> = []

    /// A color port for a dialog: over what the screen shows, at its depth.
    mutating func dialogPort() throws(MacError) -> UInt32 {
        if let port = drawSprocket.shownPort { return port }
        return try GuestGWorlds.screenWorld(depth: GuestQuickDrawGlobals.screenDepth, &heap)
    }

    /// Puts what has been drawn where the host shows it, before waiting for input.
    mutating func showScreen() { drawSprocket.present(&heap) }
    private var inputSprocket = GuestInputSprocket()
    var sound = GuestSound()
    var quickTime = GuestQuickTime()

    /// A file's data fork.
    func fileBytes(_ spec: FileSpec) throws(MacError) -> [UInt8] {
        let reference = try fileManager.open(spec, permission: 1, resource: false)
        defer { try? fileManager.close(reference) }
        let size = try fileManager.size(reference)
        var bytes: [UInt8] = []
        do {
            _ = try fileManager.read(reference, count: Int32(clamping: size)) { bytes = $0 }
        } catch {
            throw (error as? MacError) ?? .parameter
        }
        return bytes
    }

    /// Draws with a port, the current one for nil.
    mutating func draw(into address: UInt32?, _ body: (Port) -> Void) throws(MacError) {
        guard let screen else { throw .parameter }
        _ = try ports.draw(on: screen, heap: &heap, into: address, body)
    }

    /// The calls on a picture's handle, drawn with Graphite's Picture.
    private mutating func picture(_ name: String, frame: inout MORAInvocationFrame) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
        // A picture a program got from its resources stays theirs.
        if name == "KillPicture" { return true }
        heap.memory.clearFault()
        do throws(MacError) {
            let size = heap.handleSize(a[0])
            guard size > 0 else { throw .parameter }
            let picture = try Picture(bytes: try heap.memory.read(try heap.memory.load32(a[0]), count: Int(size)))
            if name == "GetPictInfo" {
                // GetPictInfo(picture, info, ...): its frame, resolution and depth; no palette or counts.
                var info = [UInt8](repeating: 0, count: 104)
                info.replaceSubrange(14 ..< 24, with: [0, 72, 0, 0, 0, 72, 0, 0, 0, 16])
                info.replaceSubrange(24 ..< 32, with: GuestPortCodec.bytes(picture.frame))
                try heap.memory.write(info, at: a[1])
                frame.returnGPR = 0
            } else {
                let destination = GuestPortCodec.rect(try heap.memory.read(a[1], count: 8), 0)
                guard let screen else { return false }
                // A picture's text is drawn with the fonts there are.
                let fonts = initializeFonts()
                _ = try ports.draw(on: screen, heap: &heap) { picture.draw(in: $0, destination: destination, text: fonts) }
            }
        } catch {
            heap.keepMemoryFault()
            if let fault = heap.memoryFault { guestMemoryFault = fault; return false }
            frame.returnGPR = UInt32(bitPattern: error.code)
        }
        return true
    }

    private var presented = ContinuousClock.now - .seconds(1)
    private let started = ContinuousClock.now

    /// Brings the screen up to date with a front buffer of another depth: after a frame, and at a program's
    /// calls for input, no more than sixty times a second. Only a call can reach guest memory.
    private mutating func presentScreen(at symbol: String) {
        let frame = symbol == "Q3View_EndRendering"
        guard frame || ["GetKeys", "Button", "GetNextEvent", "WaitNextEvent", "ModalDialog"].contains(symbol),
              frame || ContinuousClock.now - presented >= .milliseconds(16) else { return }
        presented = .now
        drawSprocket.present(&heap)
    }
    #if QuickDraw3D
    private var quickDraw3D = GuestQuickDraw3D()
    #endif
    private var traps = GuestTrapTable()
    private var processes: ProcessManager
    private var notifications = NotificationManager()
    private var currentZone: UInt32?
    private var curApNamePointer: UInt32?
    private var growZoneProcedure: UInt32 = 0
    private var appleEventDescriptors = GuestAppleEventDescriptors()
    private var launchEventAvailable = true
    private var deliveredAppleEventRecord: [UInt8]?
    /// What finishing each guest routine now running has to do, the innermost last: a handler sends events
    /// of its own, so routines nest.
    var callbacks: [CallbackCompletion] = []
    var pendingAppleEventCallback: GuestPPCInvocation?
    /// TrackControl's action procedure is running, so the part stays pressed until it ends.
    var isTrackingAction = false


    /// Low-level event kinds in chronological order; host input delivery is still pending.
    /// The Operating System's queue: the mouse and key events the host's input made.
    let events = ClassicEventQueue()
    /// HiliteColor: what a highlighted InvertRect shows, a color nothing has captured Mac OS 9.2.2 choosing but
    /// Graphite's color ports begin with: 0xCCCC, 0xCCCC, 0xFFFF.
    var highlightColor = RGBColor(red: 0xCCCC, green: 0xCCCC, blue: 0xFFFF)
    /// The HiliteMode low-memory byte, kept for the program to read back.
    private var hiliteMode: UInt8 = 0xFF
    /// Waits for more of the host's input, for a call that follows the mouse. Nil when none can come.
    var waitForInput: () -> [HostInput]? = { nil }
    /// Input to give the program in place of a person's.
    /// Finds the host's fonts, for the families other than the system font: Times, Geneva and the rest are
    /// the host's of those names, or its nearest. With none, every family is drawn with the built-in face.
    /// It has to be set before the first call that uses a font.
    var hostFonts: FontFinder?
    /// The calls that look at the event queue, before which an event PPostEvent gave an element for is posted.
    private static let eventQueueCalls: Set<String> = [
        "WaitNextEvent", "GetNextEvent", "EventAvail", "OSEventAvail", "GetOSEvent", "FlushEvents",
    ]
    /// The queue elements PPostEvent gave out, whose events aren't posted yet.
    private var postedElements: [UInt32] = []
    var inputScript: GuestInputScript? {
        didSet {
            guard let inputScript else { return }
            waitForInput = { inputScript.nextWhileTracking() }
        }
    }

    /// Menu items chosen outside the guest, as in a desktop's menu bar, from any thread.
    let menuChoices = MenuChoiceQueue()
    /// A choice made outside the guest that the program's next MenuSelect answers.
    var pendingMenuChoice: MenuSelection?
    /// Told the guest's menus when they change, for a menu bar outside the guest to show.
    var menuObserver: (@Sendable (GuestMenuSnapshot) -> Void)?
    var lastMenuSnapshot: GuestMenuSnapshot?

    /// Called with the ticks WaitNextEvent was told it may sleep; the host decides whether to.
    var idle: (UInt32) -> Void = { _ in }

    /// Whether the program has called ExitToShell.
    private(set) var hasExited = false

    /// The screen's pixels, which the guest's ports draw into.
    var screen: PixelBuffer? { quickDraw.mainDevice?.pixels }
    /// The frontmost shown window's content box on the screen and its title, if there is one.
    var shownWindow: (content: Rect, title: [UInt8])? { windows?.shownWindow }

    /// Supplied screen memory must outlive this runtime and its QuickDraw objects.
    init(screenPixels: UnsafeMutableRawPointer? = nil,
         resources: ResourceFile? = nil,
         files: [GuestFile] = [],
         fragmentSymbols: GuestFragmentSymbols? = nil,
         interfaceLibExports: [FragmentSymbol<UInt32>]? = nil,
         ticks: @escaping () -> UInt32 = { SystemClock.ticks }) {
        self.ticks = ticks
        fileManager = GuestFileManager(files: files)
        processes = GuestProcessManager.standard(applicationName: files.first?.name)
        resourceChain = ResourceChain(fileSystem: fileManager.files)
        if let resources, let bytes = try? resources.write() { applicationReference = (try? resourceChain.open(bytes: bytes)) ?? 0 }
        if let fragmentSymbols {
            // A fresh registry gives the first connection ID 1, the one the
            // CFM init block names.
            _ = try? fragments.register(.init(libraryName: fragmentSymbols.name, architecture: "pwpc",
                                              exports: fragmentSymbols.exports))
        }
        if let interfaceLibExports {
            _ = try? fragments.register(.init(libraryName: PascalString(bytes: Array("InterfaceLib".utf8)),
                                              architecture: "pwpc", exports: interfaceLibExports))
        }
        let bounds = GuestQuickDrawGlobals.screenBounds
        let pixels = screenPixels.map {
            PixelBuffer(wrapping: $0, rowBytes: GuestQuickDrawGlobals.screenRowBytes,
                        bounds: bounds, format: .argb32)
        } ?? PixelBuffer(bounds: bounds, format: .argb32)
        // Mac OS leaves the byte before a 32-bit pixel's red zero. The screen starts white.
        pixels.alphaByte = 0
        pixels.fill(bounds, with: pixels.value(for: .white))
        quickDraw = QuickDraw(screens: [GraphicsDevice(bounds: bounds, pixels: pixels, isScreen: true)])
    }

    /// Whether a call no handler serves answers zero and the run goes on, for finding every such call in one run.
    var keepsGoing = false
    /// The calls answered that way, in the order they first came.
    private(set) var unservedCalls: [String] = []

    /// Dispatch only callable imports. Unsupported symbols remain visible to the runner, unless it keeps going.
    mutating func dispatch(_ symbol: GuestImport, frame: inout MORAInvocationFrame,
                           readGuest: ((UInt32, Int) -> [UInt8]?)? = nil,
                           writeGuest: ((UInt32, [UInt8]) -> Bool)? = nil) -> Bool {
        // The events PPostEvent gave elements for, as the program left the elements.
        if !postedElements.isEmpty, Self.eventQueueCalls.contains(symbol.symbol) {
            for element in postedElements {
                let count = Int(GuestPostedEvent.byteCount)
                if let bytes = readGuest?(element, count), bytes.count == count {
                    events.post(GuestPostedEvent.event(bytes))
                }
                heap.disposePointer(element)
            }
            postedElements = []
        }
        // A program opened from the Finder comes to the front once it asks the Event Manager for an event.
        if ["WaitNextEvent", "GetNextEvent", "EventAvail"].contains(symbol.symbol) {
            try? processes.bringToFront(processes.currentProcess())
        }
        if let inputScript, inputScript.screen == nil { inputScript.screen = screen }
        if let inputScript, ["WaitNextEvent", "GetNextEvent"].contains(symbol.symbol),
           events.next(mask: 0xFFFF, remove: false) == nil {
            // The script's next step, when the program asks for an event and has none waiting.
            for event in inputScript.next() { receive(event) }
        }
        if dispatchServed(symbol, frame: &frame, readGuest: readGuest, writeGuest: writeGuest) { return true }
        // A served call that refused, a fault and the program's exit still end the run.
        guard keepsGoing, !hasExited, guestMemoryFault == nil,
              !ServedImports.names.contains(symbol.symbol) else { return false }
        let name = "\(symbol.library):\(symbol.symbol)"
        if !unservedCalls.contains(name) {
            unservedCalls.append(name)
            ImportReport.warn("unserved \(name) answers 0")
        }
        frame.returnGPR = 0
        frame.returnFPR = 0
        return true
    }

    mutating func dispatchServed(_ symbol: GuestImport, frame: inout MORAInvocationFrame,
                                         readGuest: ((UInt32, Int) -> [UInt8]?)? = nil,
                                         writeGuest: ((UInt32, [UInt8]) -> Bool)? = nil) -> Bool {
        // Graphite's heap reaches guest memory through this dispatch's closures, and only during it.
        let outer = (heap.memory.reader, heap.memory.writer)
        heap.memory.reader = readGuest
        heap.memory.writer = writeGuest
        defer { (heap.memory.reader, heap.memory.writer) = outer }
        if symbol.library == GuestObjectSupport.library, symbol.symbol == "CreateObjSpecifier" {
            guard createObjectSpecifier(frame: &frame, read: readGuest, write: writeGuest) else { return false }
            handledImportCount += 1
            return true
        }
        if symbol.library == GuestObjectSupport.library {
            guard objectSupport.dispatch(symbol.symbol, frame: &frame, heap: &heap) else { return false }
            handledImportCount += 1
            return true
        }
        if symbol.library == GuestThreads.library {
            guard GuestThreads.dispatch(symbol.symbol, frame: &frame, heap: &heap) else { return false }
            handledImportCount += 1
            return true
        }
        if symbol.library == GuestDragManager.library {
            guard GuestDragManager.dispatch(symbol.symbol, frame: &frame) else { return false }
            handledImportCount += 1
            return true
        }
        #if QuickDraw3D
        if GuestQuickDraw3D.serves(symbol.library) {
            if quickDraw3D.arena.base == 0 {
                let size: UInt32 = 8 << 20
                quickDraw3D.arena = GuestArena(base: heap.newPointer(size: Int32(size), clear: false), size: size)
            }
            if symbol.symbol == "Q3FSSpecStorage_New" {
                let a = withUnsafeBytes(of: frame.gpr) { $0.load(as: UInt32.self) }
                heap.memory.clearFault()
                do throws(MacError) {
                    let spec = try GuestFileManager.spec(try heap.memory.read(a, count: 70))
                    let contents = try fileBytes(spec)
                    frame.returnGPR = quickDraw3D.storage(contents)
                } catch {
                    heap.keepMemoryFault()
                    if let fault = heap.memoryFault { guestMemoryFault = fault; return false }
                    frame.returnGPR = 0
                }
                handledImportCount += 1
                return true
            }
            if symbol.symbol == "Q3InteractiveRenderer_GetRAVEDrawContexts" {
                // (renderer, contexts, engines, count, destroyCallback)
                let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
                heap.memory.clearFault()
                do throws(MacError) {
                    let made = try rave.context(&heap)
                    try heap.memory.write(GuestPortCodec.bytes(made.context), at: a[1])
                    try heap.memory.write(GuestPortCodec.bytes(made.engine), at: a[2])
                    try heap.memory.write(GuestPortCodec.bytes(UInt32(1)), at: a[3])
                } catch {
                    heap.keepMemoryFault()
                    if let fault = heap.memoryFault { guestMemoryFault = fault }
                    return false
                }
                frame.returnGPR = 1
                handledImportCount += 1
                return true
            }
            guard let readGuest, let writeGuest else { return false }
            do throws(GuestQuickDraw3D.Fault) {
                let guest = GuestQuickDraw3D.Memory(read: readGuest, write: writeGuest)
                guard try quickDraw3D.dispatch(symbol.symbol, frame: &frame, memory: guest) else { return false }
            } catch {
                if case .memory(let address, let write) = error {
                    guestMemoryFault = ToolboxMemoryFault(address: address, write: write)
                }
                return false
            }
            handledImportCount += 1
            return true
        }
        #endif
        if symbol.library == GuestRAVE.engineLibrary || GuestRAVE.symbols.contains(symbol.symbol) {
            guard symbol.library == GuestRAVE.engineLibrary ? rave.method(symbol.symbol, frame: &frame, heap: &heap)
                                                            : rave.call(symbol.symbol, frame: &frame, heap: &heap) else {
                if let fault = heap.memoryFault { guestMemoryFault = fault }
                return false
            }
            handledImportCount += 1
            return true
        }
        if symbol.library == GuestInputSprocket.library {
            guard inputSprocket.dispatch(symbol.symbol, frame: &frame, heap: &heap, input: input) == true else {
                if let fault = heap.memoryFault { guestMemoryFault = fault }
                return false
            }
            handledImportCount += 1
            return true
        }
        presentScreen(at: symbol.symbol)
        if Self.soundCalls.contains(symbol.symbol) {
            guard soundCall(symbol.symbol, frame: &frame) else {
                if let fault = heap.memoryFault { guestMemoryFault = fault }
                return false
            }
            handledImportCount += 1
            return true
        }
        if Self.smallCallSymbols.contains(symbol.symbol) {
            guard smallCall(symbol.symbol, frame: &frame) else { return false }
            handledImportCount += 1
            return true
        }
        if symbol.library == "NavigationLib", Self.navigationSymbols.contains(symbol.symbol) {
            guard navigationCall(symbol.symbol, frame: &frame) else {
                if let fault = heap.memoryFault { guestMemoryFault = fault }
                return false
            }
            handledImportCount += 1
            return true
        }
        if Self.standardFileSymbols.contains(symbol.symbol) {
            guard standardFileCall(symbol.symbol, frame: &frame) else {
                if let fault = heap.memoryFault { guestMemoryFault = fault }
                return false
            }
            handledImportCount += 1
            return true
        }
        if Self.dialogWindowSymbols.contains(symbol.symbol), let served = dialogWindowCall(symbol.symbol, frame: &frame) {
            guard served else {
                if let fault = heap.memoryFault { guestMemoryFault = fault }
                return false
            }
            handledImportCount += 1
            return true
        }
        if ["GetNewDialog", "ModalDialog", "DisposeDialog", "GetDialogItem", "GetDialogItemText"].contains(symbol.symbol) {
            guard dialogCall(symbol.symbol, frame: &frame) else {
                if let fault = heap.memoryFault { guestMemoryFault = fault }
                return false
            }
            handledImportCount += 1
            return true
        }
        if symbol.library == GuestQuickTime.library || symbol.symbol == "CloseComponent" {
            guard quickTimeCall(symbol.symbol, frame: &frame) == true else {
                if let fault = heap.memoryFault { guestMemoryFault = fault }
                return false
            }
            handledImportCount += 1
            return true
        }
        if symbol.library == GuestDrawSprocket.library {
            guard let screen = quickDraw.mainDevice,
                  drawSprocket.dispatch(symbol.symbol, frame: &frame, heap: &heap, devices: &devices,
                                        screen: screen) == true else {
                if let fault = heap.memoryFault { guestMemoryFault = fault }
                return false
            }
            handledImportCount += 1
            return true
        }
        if symbol.library == GuestMathLib.library {
            guard GuestMathLib.complexDispatch(symbol.symbol, frame: &frame, heap: &heap)
                    || GuestMathLib.dispatch(symbol.symbol, frame: &frame, heap: &heap) else { return false }
            handledImportCount += 1
            return true
        }
        guard ["InterfaceLib", "AppearanceLib", "WindowsLib", "NavigationLib"].contains(symbol.library),
              symbol.symbolClass == .tVector || symbol.symbolClass == .code || symbol.symbolClass == .glue else {
            return false
        }
        if symbol.symbol == "Microseconds" {
            // Microseconds(microTickCount): an UnsignedWide since the program started.
            let address = withUnsafeBytes(of: frame.gpr) { $0.load(as: UInt32.self) }
            let elapsed = started.duration(to: .now).components
            let microseconds = UInt64(elapsed.seconds) * 1_000_000 + UInt64(elapsed.attoseconds / 1_000_000_000_000)
            heap.memory.clearFault()
            do {
                try heap.memory.write(GuestPortCodec.bytes(UInt32(truncatingIfNeeded: microseconds >> 32))
                                      + GuestPortCodec.bytes(UInt32(truncatingIfNeeded: microseconds)), at: address)
            } catch {
                heap.keepMemoryFault()
                if let fault = heap.memoryFault { guestMemoryFault = fault }
                return false
            }
            handledImportCount += 1
            return true
        }
        if GraphiteClockImports.dispatch(symbol, frame: &frame, ticks: ticks) {
            handledImportCount += 1
            return true
        }
        // These follow the mouse until the button is released, so they take input while they run.
        if symbol.symbol == "GrowWindow", windows != nil {
            trackGrowOutline(frame: frame, heap: heap)
        } else if symbol.symbol == "DragWindow" || symbol.symbol == "GrowWindow" || symbol.symbol == "TrackGoAway" {
            while input.buttonDown, let more = waitForInput() {
                for event in more { receive(event) }
            }
        }
        if GraphiteInputImports.dispatch(symbol, frame: &frame, input: input, events: events,
                                         writeGuest: writeGuest) {
            handledImportCount += 1
            return true
        }
        if GuestRegionManager.dispatch(symbol.symbol, frame: &frame, heap: &heap, port: quickDraw.currentPort) {
            handledImportCount += 1
            return true
        }
        if symbol.symbol == "FindControl" {
            guard findControl(frame: &frame) else { return false }
            handledImportCount += 1
            return true
        }
        if symbol.symbol == "TrackControl" {
            guard trackDefinition(frame: &frame) || trackControl(frame: &frame) else { return false }
            handledImportCount += 1
            return true
        }
        if let windows, GuestControls.symbols.contains(symbol.symbol) {
            guard controls.dispatch(symbol.symbol, frame: &frame, heap: &heap, windows: windows,
                                    resources: resourceChain) else { return false }
            askDefinitions(after: symbol.symbol, frame: &frame)
            handledImportCount += 1
            return true
        }
        if let windows, GuestDecorations.symbols.contains(symbol.symbol) {
            guard let screen,
                  GuestDecorations.dispatch(symbol.symbol, frame: &frame, windows: windows, heap: &heap,
                                            resources: resourceChain, ports: &ports, screen: screen) else { return false }
            handledImportCount += 1
            return true
        }
        // A window's controls go with it.
        if let windows, symbol.symbol == "DisposeWindow" || symbol.symbol == "CloseWindow" {
            let window = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            if windows.contains(window) {
                heap.memory.clearFault()
                do throws(MacError) { try controls.killControls(of: window, &heap) } catch { heap.keepMemoryFault() }
            }
        }
        if let windows, GuestWindows.symbols.contains(symbol.symbol),
           windows.dispatch(symbol.symbol, frame: &frame, heap: &heap, ports: &ports, fonts: initializeFonts(),
                            input: input, resources: resourceChain) {
            quickDraw.currentPort = ports.currentPort
            handledImportCount += 1
            return true
        }
        if symbol.symbol == "OpenPicture" || symbol.symbol == "ClosePicture" {
            // OpenPicture(picFrame) gives a picture, and until ClosePicture what the port is asked to draw
            // goes to pixels of the frame's size instead of the port's own. The picture is then those
            // pixels: an image of what was drawn, not its shapes and text.
            let port = ports.current
            if symbol.symbol == "ClosePicture" {
                if let open = ports.picturePorts.removeValue(forKey: port),
                   let frame = try? heap.memory.read(((try? heap.memory.load32(open.handle)) ?? 0) + 2, count: 8) {
                    let data = Picture.bytes(drawing: open.pixels, frame: GuestPortCodec.rect(frame, 0))
                    heap.setHandleSize(open.handle, Int32(data.count))
                    let address = ((try? heap.memory.load32(open.handle)) ?? 0)
                    if address != 0, heap.handleSize(open.handle) == Int32(data.count) {
                        try? heap.memory.write(data, at: address)
                    }
                    heap.memory.clearFault()
                }
                handledImportCount += 1
                return true
            }
            heap.memory.clearFault()
            frame.returnGPR = 0
            if let bounds = try? heap.memory.read(frame.gpr.0, count: 8) {
                // Version 2's header, then the end of the picture.
                let header: [UInt8] = [0x00, 0x11, 0x02, 0xFF, 0x0C, 0x00, 0xFF, 0xFE, 0, 0, 0, 0x48, 0, 0, 0, 0x48, 0, 0]
                let data = header + bounds + [0, 0, 0, 0, 0x00, 0xFF]
                let handle = heap.loadedHandle(bytes: [0, UInt8(10 + data.count)] + bounds + data)
                let rect = GuestPortCodec.rect(bounds, 0)
                // A frame too large to keep pixels for leaves the picture an empty one.
                if handle != 0, port != 0, ports.picturePorts[port] == nil, rect.width > 0, rect.height > 0,
                   Int(rect.width) * Int(rect.height) <= 4096 * 4096 {
                    let pixels = PixelBuffer(bounds: rect, format: .argb32)
                    pixels.fill(rect, with: 0xFFFF_FFFF)
                    ports.picturePorts[port] = GuestPorts.OpenPicture(handle: handle, pixels: pixels)
                }
                frame.returnGPR = handle
            } else {
                heap.keepMemoryFault()
            }
            handledImportCount += 1
            return true
        }
        if ["DrawPicture", "KillPicture", "GetPictInfo"].contains(symbol.symbol) {
            guard picture(symbol.symbol, frame: &frame) else { return false }
            handledImportCount += 1
            return true
        }
        if GuestGWorlds.symbols.contains(symbol.symbol) {
            if ports.mainDevice == 0 { ports.mainDevice = (try? devices.main(&heap)) ?? 0 }
            guard let screen,
                  GuestGWorlds.dispatch(symbol.symbol, frame: &frame, heap: &heap, ports: &ports, screen: screen,
                                        thePort: globalsAddress.map { $0 + GuestQuickDrawGlobals.publicPrefixLength },
                                        error: &probeCalls.error)
            else { return false }
            quickDraw.currentPort = ports.currentPort
            handledImportCount += 1
            return true
        }
        if symbol.symbol == "MenuSelect" {
            guard menuSelect(frame: &frame) else { return false }
            handledImportCount += 1
            return true
        }
        if HeadlessMenuManager.symbols.contains(symbol.symbol) {
            guard let menuManager,
                  menuManager.dispatch(symbol.symbol, frame: &frame, heap: &heap, fonts: initializeFonts(),
                                       resources: resourceChain) else { return false }
            handledImportCount += 1
            return true
        }
        if GuestMiscCalls.symbols.contains(symbol.symbol) {
            guard GuestMiscCalls.dispatch(symbol.symbol, frame: &frame, heap: &heap, files: fileManager) else {
                return false
            }
            handledImportCount += 1
            return true
        }
        if GuestUtilityCalls.symbols.contains(symbol.symbol) {
            guard GuestUtilityCalls.dispatch(symbol.symbol, frame: &frame, heap: &heap) else { return false }
            handledImportCount += 1
            return true
        }
        if symbol.symbol == "PostEvent" || symbol.symbol == "PPostEvent" {
            // PostEvent(eventNum, eventMsg) and PPostEvent(eventCode, eventMsg, qEl *), which also gives
            // the queue's element for the event. A program fills in more of that element, where the event
            // happened and with which keys, so the event is posted from it at the next call.
            let what = UInt16(truncatingIfNeeded: frame.gpr.0)
            let event = ClassicEvent(what: what, message: frame.gpr.1, when: ticks(), location: input.mouse,
                                     modifiers: eventModifiers)
            frame.returnGPR = 0
            guard symbol.symbol == "PPostEvent" else {
                events.post(event)
                handledImportCount += 1
                return true
            }
            heap.memory.clearFault()
            do throws(MacError) {
                let element = heap.newPointer(size: GuestPostedEvent.byteCount, clear: true)
                guard element != 0 else { throw .memoryFull }
                try heap.memory.write(GuestPostedEvent.bytes(event), at: element)
                try heap.memory.write(GuestPortCodec.bytes(element), at: frame.gpr.2)
                postedElements.append(element)
            } catch {
                frame.returnGPR = UInt32(bitPattern: Int32(error.code))
                heap.keepMemoryFault()
            }
            handledImportCount += 1
            return true
        }
        if symbol.symbol == "Delay" {
            // Delay(numTicks, finalTicks *): waits, and says what the time is after.
            let (count, final) = (frame.gpr.0, frame.gpr.1)
            idle(count)
            heap.memory.clearFault()
            do throws(MacError) {
                try heap.memory.write(GuestPortCodec.bytes(ticks()), at: final)
            } catch {
                heap.keepMemoryFault()
            }
            handledImportCount += 1
            return true
        }
        if GuestPalettes.symbols.contains(symbol.symbol) {
            guard palettes.dispatch(symbol.symbol, frame: &frame, heap: &heap, windows: windows,
                                    resources: resourceChain) else { return false }
            handledImportCount += 1
            return true
        }
        if symbol.symbol == "DeviceLoop" {
            // DeviceLoop(drawingRgn, drawingProc, userData, flags) calls the procedure for each screen the
            // region touches, with its depth, its flags and its device. There is one screen, and its
            // every pixel is the region's to draw in: the port's clipping isn't narrowed to the region.
            let (procedure, userData) = (frame.gpr.1, frame.gpr.2)
            heap.memory.clearFault()
            do throws(MacError) {
                let device = try devices.main(&heap)
                let flags = UInt32(GuestPortCodec.word(try heap.memory.read(try heap.memory.load32(device) &+ 20, count: 2), 0))
                if procedure != 0 {
                    pendingAppleEventCallback = GuestPPCInvocation(
                        vector: procedure,
                        arguments: [UInt32(GuestQuickDrawGlobals.screenDepth), flags, device, userData], resultSize: 0)
                    callbacks.append(.universalProc)
                }
            } catch {
                heap.keepMemoryFault()
            }
            handledImportCount += 1
            return true
        }
        if GuestDevices.symbols.contains(symbol.symbol) {
            guard devices.dispatch(symbol.symbol, frame: &frame, heap: &heap) else { return false }
            handledImportCount += 1
            return true
        }
        if GuestScrap.symbols.contains(symbol.symbol) {
            guard scrap.dispatch(symbol.symbol, frame: &frame, heap: &heap) else { return false }
            handledImportCount += 1
            return true
        }
        if GuestProbeCalls.symbols.contains(symbol.symbol) {
            guard let screen,
                  probeCalls.dispatch(symbol.symbol, frame: &frame, heap: &heap, ports: &ports, screen: screen,
                                      globals: globalsAddress,
                                      highlight: hiliteMode & 0x80 == 0 ? highlightColor : nil) else { return false }
            // QuickDraw sets the highlight bit again once a call has used it.
            if symbol.symbol.hasPrefix("Invert") { hiliteMode |= 0x80 }
            quickDraw.currentPort = ports.currentPort
            handledImportCount += 1
            return true
        }
        if GuestDrawing.symbols.contains(symbol.symbol) {
            guard let screen,
                  GuestDrawing.dispatch(symbol.symbol, frame: &frame, heap: &heap, ports: &ports,
                                        screen: screen, fonts: initializeFonts(),
                                        highlight: hiliteMode & 0x80 == 0 ? highlightColor : nil) else { return false }
            // QuickDraw sets the highlight bit again once a call has used it.
            if symbol.symbol.hasPrefix("Invert") { hiliteMode |= 0x80 }
            handledImportCount += 1
            return true
        }
        if symbol.symbol == "ExitToShell" {
            // The program is over: the runner stops here.
            hasExited = true
            handledImportCount += 1
            return false
        }
        var portCall = symbol.symbol
        if ["SaveFore", "SaveBack", "RestoreFore", "RestoreBack"].contains(portCall), ports.current != 0 {
            // The Palette Manager's SaveFore(colorSpec) and the others keep a port's color in a ColorSpec and
            // put it back: its RGB, after a value of two bytes that is left alone.
            switch portCall {
            case "SaveFore": portCall = "GetForeColor"
            case "SaveBack": portCall = "GetBackColor"
            case "RestoreFore": portCall = "RGBForeColor"
            default: portCall = "RGBBackColor"
            }
            frame.gpr.0 &+= 2
        }
        if portCall == "GetMouse", ports.current != 0 {
            // The mouse in the current port's coordinates.
            let address = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            heap.memory.clearFault()
            do throws(MacError) {
                try heap.memory.write(GuestPortCodec.bytes(input.mouse), at: address)
                portCall = "GlobalToLocal"
            } catch {
                heap.keepMemoryFault()
            }
        }
        if ports.dispatch(portCall, frame: &frame, heap: &heap,
                          thePort: globalsAddress.map { $0 + GuestQuickDrawGlobals.publicPrefixLength }) {
            quickDraw.currentPort = ports.currentPort
            handledImportCount += 1
            return true
        }
        switch symbol.symbol {
        case "FindSymbol", "CountSymbols", "GetIndSymbol", "GetSharedLibrary":
            guard let readGuest, let writeGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(6)) }
            typealias Coding = GuestAppleEventDescriptors
            do {
                switch symbol.symbol {
                case "GetSharedLibrary":
                    guard try getSharedLibrary(a, read: readGuest, write: writeGuest) else { return false }
                case "CountSymbols":
                    let count = try fragments.countSymbols(.init(rawValue: UInt64(a[0])))
                    try Coding.write(a[1], bytes: Coding.word(UInt32(count)), using: writeGuest)
                default:
                    let connection = CodeFragmentRegistry<UInt32>.ConnectionID(rawValue: UInt64(a[0]))
                    let export: FragmentSymbol<UInt32>
                    let outputs: (address: UInt32, kind: UInt32)
                    // Graphite judges the connection before any guest name is read.
                    _ = try fragments.countSymbols(connection)
                    if symbol.symbol == "FindSymbol" {
                        let name = try GuestStringConversion.pascal(at: a[1], read: readGuest)
                        export = try fragments.findSymbol(connection, name: name)
                        outputs = (a[2], a[3])
                    } else {
                        // GetIndSymbol(connection, index, name, address, class): zero-based.
                        export = try fragments.symbol(connection, index: Int(Int32(bitPattern: a[1])))
                        try Coding.write(a[2], bytes: export.name.lengthPrefixed, using: writeGuest)
                        outputs = (a[3], a[4])
                    }
                    try Coding.write(outputs.address, bytes: Coding.word(export.address), using: writeGuest)
                    try Coding.write(outputs.kind, bytes: [export.kind.rawValue], using: writeGuest)
                }
                frame.returnGPR = 0
            } catch let fault as ToolboxMemoryFault {
                guestMemoryFault = fault
                return false
            } catch let error as MacError {
                frame.returnGPR = UInt32(bitPattern: error.code)
            } catch { return false }
        case "FSpGetFInfo", "FSpOpenDF", "FSpOpenRF", "FSClose", "FSRead", "GetEOF", "GetFPos", "SetFPos", "FSMakeFSSpec", "ResolveAlias", "PBReadSync", "PBRead",
             "PBGetCatInfoSync", "PBGetCatInfo", "PBHGetVInfoSync", "PBGetVInfoSync", "PBHGetVolParmsSync", "GetVCBQHdr", "PBDTGetPath", "PBDTGetAPPLSync", "PBDTGetIconSync", "PBDTGetIconInfoSync", "PBDTGetCommentSync", "PBDirCreateSync", "DirCreate", "PBHCreateSync", "PBCreateSync",
             "PBDeleteSync", "PBHDeleteSync", "Create", "FSOpen", "FSpCreate", "FSpDirCreate", "FSpDelete", "FSpRename", "FSpCatMove",
             "FSpSetFLock", "FSpRstFLock":
            guard let readGuest, let writeGuest else { return false }
            if symbol.symbol == "PBRead" || symbol.symbol == "PBGetCatInfo" {
                let async = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[1] }
                guard UInt8(truncatingIfNeeded: async) == 0 else { return false }
            }
            do {
                try dispatchFileManager(symbol.symbol, frame: &frame, read: readGuest, write: writeGuest)
            } catch let fault as ToolboxMemoryFault {
                guestMemoryFault = fault
                return false
            } catch let error as MacError {
                frame.returnGPR = UInt32(bitPattern: error.code)
            } catch { return false }
        case "EqualString", "RelString":
            // Graphite owns the comparison; Boolean arguments are their low bytes.
            guard let readGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
            do {
                let first = try GuestStringConversion.pascal(at: a[0], read: readGuest)
                let second = try GuestStringConversion.pascal(at: a[1], read: readGuest)
                let caseSensitive = UInt8(truncatingIfNeeded: a[2]) != 0
                let diacriticSensitive = UInt8(truncatingIfNeeded: a[3]) != 0
                if symbol.symbol == "EqualString" {
                    frame.returnGPR = TextUtilities.equalString(first, second, caseSensitive: caseSensitive,
                                                                diacriticSensitive: diacriticSensitive) ? 1 : 0
                } else {
                    let order = TextUtilities.relString(first, second, caseSensitive: caseSensitive,
                                                        diacriticSensitive: diacriticSensitive)
                    frame.returnGPR = UInt32(bitPattern: Int32(order))
                }
            } catch {
                guestMemoryFault = error
                return false
            }
        case "GetCurrentISA":
            frame.returnGPR = 1
        case "NewRoutineDescriptor":
            guard let writeGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
            if a[0] == 0 { frame.returnGPR = 0; break }
            let pointer = heap.newPointer(size: Int32(GuestRoutineDescriptor.byteCount), clear: false)
            frame.returnGPR = pointer
            if pointer != 0 {
                guard writeGuest(pointer, GuestRoutineDescriptor.bytes(vector: a[0], procInfo: a[1],
                                                                    isa: UInt8(truncatingIfNeeded: a[2]))) else {
                    heap.disposePointer(pointer)
                    guestMemoryFault = ToolboxMemoryFault(address: pointer, write: true)
                    return false
                }
                routineDescriptors.insert(pointer)
            }
        case "DisposeRoutineDescriptor":
            let pointer = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            if routineDescriptors.remove(pointer) != nil { heap.disposePointer(pointer) }
        case "AECoerceDesc", "AECoercePtr", "AECreateDesc", "AEDuplicateDesc", "AEDisposeDesc", "AEGetDescData", "AEGetDescDataSize",
             "AECreateList", "AECountItems", "AEPutDesc", "AEPutPtr", "AEGetNthDesc", "AEGetNthPtr", "AEDeleteItem",
             "AEGetAttributeDesc", "AEGetParamDesc", "AEGetAttributePtr", "AEGetParamPtr", "AECreateAppleEvent", "AEProcessAppleEvent", "AESend",
             "AEPutParamPtr", "AEPutParamDesc", "AESizeOfParam", "AEDeleteParam", "AEPutAttributeDesc",
             "AEPutAttributePtr", "GetNextEvent", "EventAvail", "WaitNextEvent", "OSEventAvail":
            guard let readGuest, let writeGuest else { return false }
            do {
                try dispatchAppleEvent(symbol.symbol, frame: &frame, read: readGuest, write: writeGuest)
            } catch let fault as ToolboxMemoryFault {
                guestMemoryFault = fault
                return false
            } catch let error as MacError {
                frame.returnGPR = UInt32(bitPattern: error.code)
            } catch {
                return false
            }
        case "AEInstallEventHandler", "AEGetEventHandler", "AERemoveEventHandler":
            let arguments = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(5)) }
            do throws(MacError) {
                switch symbol.symbol {
                case "AEInstallEventHandler":
                    try appleEventHandlers.install(eventClass: arguments[0], eventID: arguments[1],
                        procedure: arguments[2], referenceConstant: arguments[3],
                        isSystem: UInt8(truncatingIfNeeded: arguments[4]) != 0)
                case "AERemoveEventHandler":
                    try appleEventHandlers.remove(eventClass: arguments[0], eventID: arguments[1],
                        procedure: arguments[2], isSystem: UInt8(truncatingIfNeeded: arguments[3]) != 0)
                default:
                    guard let entry = appleEventHandlers.entry(eventClass: arguments[0], eventID: arguments[1],
                        isSystem: UInt8(truncatingIfNeeded: arguments[4]) != 0) else { throw MacError.handlerNotFound }
                    guard let writeGuest else { return false }
                    for (address, value) in [(arguments[2], UInt32(entry.procedure)),
                                              (arguments[3], UInt32(entry.referenceConstant))] {
                        var writer = BigEndianWriter(capacity: 4)
                        writer.write(value)
                        guard writeGuest(address, writer.bytes) else {
                            guestMemoryFault = ToolboxMemoryFault(address: address, write: true)
                            return false
                        }
                    }
                }
                frame.returnGPR = 0
            } catch {
                frame.returnGPR = UInt32(bitPattern: error.code)
            }
        case "AEInstallCoercionHandler":
            // AEInstallCoercionHandler(fromType, toType, handler, refcon, fromTypeIsDesc, isSysHandler).
            let arguments = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
            do throws(MacError) {
                try appleEventHandlers.installCoercion(from: arguments[0], to: arguments[1], procedure: arguments[2])
                frame.returnGPR = 0
            } catch {
                frame.returnGPR = UInt32(bitPattern: error.code)
            }
        case "Alert", "StopAlert", "NoteAlert", "CautionAlert":
            guard resourceChain.current != 0, let dialogs, let screen = quickDraw.mainDevice else { return false }
            let arguments = withUnsafeBytes(of: frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                return (Int16(truncatingIfNeeded: registers[0]), registers[1])
            }
            // The filter procedure isn't called, as ModalDialog's isn't.
            if windows != nil {
                // With a Window Manager the alert is a dialog of its own window.
                heap.memory.clearFault()
                do throws(MacError) {
                    if let answer = try alertWindow(id: arguments.0) {
                        guard let item = answer ?? (keepsGoing ? 1 : nil) else { return false }
                        if answer == nil { ImportReport.warn("alert \(arguments.0) answered with its first item") }
                        frame.returnGPR = UInt32(item)
                        handledImportCount += 1
                        return true
                    }
                } catch {
                    heap.keepMemoryFault()
                    if let fault = heap.memoryFault { guestMemoryFault = fault; return false }
                }
            }
            do {
                let chain = resourceChain
                let alert = try GuestAlert(id: arguments.0, lookup: { type, id throws(MacError) in try chain.get(type: type, id: id).bytes ?? [] },
                                           parameters: dialogs.parameterText)
                // What the alert covers comes back when it is dismissed.
                let pixels = screen.pixels
                let byteCount = pixels.rowBytes * Int(pixels.bounds.bottom - pixels.bounds.top)
                let covered = Array(UnsafeRawBufferPointer(start: pixels.baseAddress, count: byteCount))
                alert.draw(on: screen, fonts: initializeFonts(), font: dialogs.font)
                pendingAlert = alert
                showScreen()
                let item: Int
                if let chosen = modalLoop(alert) {
                    item = chosen
                } else if keepsGoing {
                    // Nobody is there to answer: take the first item, as Return does.
                    let text = alert.items.filter { !$0.isButton }.map(\.text).joined(separator: " | ")
                    ImportReport.warn("alert \(alert.id) answered with its first item: \(text)")
                    item = 1
                } else {
                    return false // Suspend at the import; do not return an invented item number.
                }
                covered.withUnsafeBytes { pixels.baseAddress.copyMemory(from: $0.baseAddress!, byteCount: byteCount) }
                pendingAlert = nil
                showScreen()
                frame.returnGPR = UInt32(item)
            } catch {
                lastResourceError = error.code
                return false
            }
        case "SetCursor":
            guard let readGuest else { return false }
            let address = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            guard let bytes = readGuest(address, 68), let cursor = try? Cursor(curs: bytes) else {
                guestMemoryFault = ToolboxMemoryFault(address: address, write: false)
                return false
            }
            quickDraw.cursor.set(cursor)
        case "GetResource", "Get1Resource", "GetCursor", "GetPicture", "GetString", "GetNamedResource", "Get1NamedResource",
             "GetIndResource", "Get1IndResource":
            guard let writeGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
            let oneFile = symbol.symbol.hasPrefix("Get1")
            var name = PascalString()
            if symbol.symbol.hasSuffix("NamedResource") {
                guard let readGuest else { return false }
                guard let length = readGuest(a[1], 1), let bytes = readGuest(a[1] &+ 1, Int(length[0])),
                      bytes.count == Int(length[0]) else {
                    guestMemoryFault = ToolboxMemoryFault(address: a[1], write: false)
                    return false
                }
                name = PascalString(bytes: bytes)
            }
            do throws(MacError) {
                let found: ResourceChain.Found
                switch symbol.symbol {
                case "GetString": found = try resourceChain.get(type: "STR ", id: Int16(truncatingIfNeeded: a[0]))
                // GetCursor is GetResource of 'CURS'; the standard cursors live in the System file, which isn't open.
                case "GetCursor": found = try resourceChain.get(type: "CURS", id: Int16(truncatingIfNeeded: a[0]))
                case "GetNamedResource", "Get1NamedResource":
                    found = try resourceChain.get(type: FourCharCode(a[0]), named: name, oneFile: oneFile)
                case "GetIndResource", "Get1IndResource":
                    found = try resourceChain.get(type: FourCharCode(a[0]), index: Int(Int16(truncatingIfNeeded: a[1])), oneFile: oneFile)
                case "GetPicture": found = try resourceChain.get(type: "PICT", id: Int16(truncatingIfNeeded: a[0]))
                default:
                    found = try resourceChain.get(type: FourCharCode(a[0]), id: Int16(truncatingIfNeeded: a[1]), oneFile: oneFile)
                }
                frame.returnGPR = loadResource(found)
            } catch {
                lastResourceError = error.code
                frame.returnGPR = 0
                // The U.S. layout is the System file's, which isn't open; a program reads it to type with.
                if symbol.symbol == "GetResource", FourCharCode(a[0]) == "KCHR", Int16(truncatingIfNeeded: a[1]) == 0 {
                    frame.returnGPR = keyboardLayout()
                    if frame.returnGPR != 0 { lastResourceError = 0 }
                }
                // So are the I-beam, cross, plus and watch cursors.
                if symbol.symbol == "GetCursor" {
                    frame.returnGPR = systemCursor(Int16(truncatingIfNeeded: a[0]))
                    if frame.returnGPR != 0 { lastResourceError = 0 }
                }
            }
        case "GetGray":
            // GetGray(device, backGround, foreGround): the color midway between the two goes in foreGround.
            // The screen's pixels hold any color, so there is one whenever the two differ.
            guard let readGuest, let writeGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
            guard let back = readGuest(a[1], 6), back.count == 6, let fore = readGuest(a[2], 6), fore.count == 6 else {
                guestMemoryFault = ToolboxMemoryFault(address: a[1], write: false)
                return false
            }
            let middle = (0 ..< 3).flatMap { index in
                GuestPortCodec.bytes(UInt16((UInt32(GuestPortCodec.word(back, index * 2))
                                             + UInt32(GuestPortCodec.word(fore, index * 2))) / 2))
            }
            guard writeGuest(a[2], middle) else {
                guestMemoryFault = ToolboxMemoryFault(address: a[2], write: true)
                return false
            }
            frame.returnGPR = middle != back && middle != fore ? 1 : 0
        case "GetPixPat":
            // GetPixPat(patID): a PixPat record for a 'ppat' resource, NIL if there is none. The record has
            // the pattern's type and its eight rows of bits; its pixel map and data are not made, and the
            // colors are kept here for the calls that draw with it.
            let id = Int16(truncatingIfNeeded: frame.gpr.0)
            frame.returnGPR = 0
            do throws(MacError) {
                let found = try resourceChain.get(type: "ppat", id: id)
                let pattern = try Pattern(ppat: found.bytes ?? [])
                let handle = heap.newHandle(size: 28, clear: true)
                guard handle != 0 else { throw .memoryFull }
                let record = GuestPortCodec.bytes(UInt16(pattern.tile == nil ? 0 : 1)) + [UInt8](repeating: 0, count: 12)
                    + [0xFF, 0xFF, 0, 0, 0, 0] + pattern.rows
                try heap.memory.write(record, at: try heap.memory.load32(handle))
                probeCalls.pixelPatterns[handle] = pattern
                frame.returnGPR = handle
                lastResourceError = 0
            } catch {
                lastResourceError = error.code
                heap.keepMemoryFault()
            }
        case "GetIndPattern":
            // GetIndPattern(pattern *, patListID, index): the index-th (from 1) pattern of a 'PAT#' resource.
            guard let writeGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
            do throws(MacError) {
                let found = try resourceChain.get(type: "PAT#", id: Int16(truncatingIfNeeded: a[1]))
                _ = loadResource(found)
                let bytes = found.bytes ?? []
                let index = Int(Int16(truncatingIfNeeded: a[2]))
                let count = bytes.count >= 2 ? Int(bytes[0]) << 8 | Int(bytes[1]) : 0
                // An index outside the list leaves the pattern alone.
                if index >= 1, index <= count, bytes.count >= 2 + index * 8 {
                    guard writeGuest(a[0], Array(bytes[(2 + (index - 1) * 8)..<(2 + index * 8)])) else {
                        guestMemoryFault = ToolboxMemoryFault(address: a[0], write: true)
                        return false
                    }
                }
            } catch { lastResourceError = error.code }
        case "FSpOpenResFile":
            // FSpOpenResFile(spec, permission): the file's reference number, or -1 and ResError.
            guard let readGuest else { return false }
            let r = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
            guard let bytes = readGuest(r[0], 70) else {
                guestMemoryFault = ToolboxMemoryFault(address: r[0], write: false)
                return false
            }
            do throws(MacError) {
                let reference = try fileManager.openResourceFile(GuestFileManager.spec(bytes),
                                                                 permission: Int8(truncatingIfNeeded: r[1]), in: resourceChain)
                lastResourceError = 0
                frame.returnGPR = UInt32(UInt16(bitPattern: reference))
            } catch {
                lastResourceError = error.code
                frame.returnGPR = 0xFFFF
            }
        case "FSpCreateResFile":
            // FSpCreateResFile(spec, creator, fileType, scriptTag): no result but ResError's.
            guard let readGuest else { return false }
            let r = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
            guard let bytes = readGuest(r[0], 70) else {
                guestMemoryFault = ToolboxMemoryFault(address: r[0], write: false)
                return false
            }
            do throws(MacError) {
                try fileManager.createResourceFile(GuestFileManager.spec(bytes), creator: FourCharCode(r[1]),
                                                   type: FourCharCode(r[2]), in: resourceChain)
                lastResourceError = 0
            } catch { lastResourceError = error.code }
        case "CurResFile":
            frame.returnGPR = UInt32(UInt16(bitPattern: resourceChain.current))
        case "UseResFile":
            do throws(MacError) {
                try resourceChain.use(Int16(truncatingIfNeeded: withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }))
                lastResourceError = 0
            } catch { lastResourceError = error.code }
        case "CountResources", "Count1Resources":
            let type = FourCharCode(withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] })
            frame.returnGPR = UInt32(resourceChain.count(type: type, oneFile: symbol.symbol == "Count1Resources"))
            lastResourceError = 0
        case "CountTypes", "Count1Types":
            frame.returnGPR = UInt32(resourceChain.types(oneFile: symbol.symbol == "Count1Types").count)
            lastResourceError = 0
        case "GetIndType", "Get1IndType":
            guard let writeGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
            let types = resourceChain.types(oneFile: symbol.symbol == "Get1IndType")
            let index = Int(Int16(truncatingIfNeeded: a[1]))
            // A type that isn't there is 0, and resNotFound.
            let type = index >= 1 && index <= types.count ? types[index - 1] : FourCharCode(0)
            guard writeGuest(a[0], GuestAppleEventDescriptors.word(type.rawValue)) else {
                guestMemoryFault = ToolboxMemoryFault(address: a[0], write: true)
                return false
            }
            lastResourceError = type.rawValue == 0 ? MacError.resourceNotFound.code : 0
        case "UniqueID", "Unique1ID":
            let type = FourCharCode(withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] })
            frame.returnGPR = UInt32(UInt16(bitPattern: resourceChain.uniqueID(type: type, oneFile: symbol.symbol == "Unique1ID")))
            lastResourceError = 0
        case "LoadResource":
            // LoadResource(theResource): reads in a resource that SetResLoad(false) or purging left empty.
            let handle = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            guard let (key, file) = resource(of: handle) else {
                lastResourceError = MacError.resourceNotFound.code
                break
            }
            do throws(MacError) {
                lastResourceError = 0
                try fill(handle, with: try file.bytes(type: key.type, id: key.id))
            } catch { lastResourceError = error.code }
        case "LMGetCurrentA5", "SetCurrentA5", "SetA5":
            // PowerPC code reaches its globals through its TOC, so there is one A5 world; setting it changes
            // nothing. What A5 points to is, as on a Mac, a long holding the address of thePort.
            guard let globalsAddress else { return false }
            if currentA5 == nil {
                let world = heap.newPointer(size: 4, clear: true)
                let thePort = globalsAddress + GuestQuickDrawGlobals.publicPrefixLength
                guard world != 0, let writeGuest, writeGuest(world, GuestPortCodec.bytes(thePort)) else { return false }
                currentA5 = world
            }
            frame.returnGPR = currentA5 ?? 0
        case "LMGetHiliteMode":
            frame.returnGPR = UInt32(hiliteMode)
        case "LMSetHiliteMode":
            // With bit 7 clear, InvertRect and InvertRgn swap the background and the highlight color instead.
            hiliteMode = UInt8(truncatingIfNeeded: frame.gpr.0)
        case "HiliteColor":
            // HiliteColor(color): the highlight color, from three words. The port's own isn't kept apart.
            guard let readGuest, let bytes = readGuest(frame.gpr.0, 6), bytes.count == 6 else {
                guestMemoryFault = ToolboxMemoryFault(address: frame.gpr.0, write: false)
                return false
            }
            func word(_ index: Int) -> UInt16 { UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1]) }
            highlightColor = RGBColor(red: word(0), green: word(2), blue: word(4))
        case "LMGetResLoad":
            // LMGetResLoad: what SetResLoad last set.
            frame.returnGPR = resourceChain.loadsResources ? 1 : 0
        case "SetResLoad", "LMSetResLoad":
            resourceChain.loadsResources = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] } & 0xFF != 0
        case "ReleaseResource", "DetachResource":
            let handle = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            if resourceHandles.values.contains(handle) {
                if symbol.symbol == "ReleaseResource" {
                    guard let writeGuest else { return false }
                    heap.disposeHandle(handle)
                }
                if heap.memoryFault == nil {
                    resourceHandles = resourceHandles.filter { $0.value != handle }
                    lastResourceError = 0
                }
            } else {
                lastResourceError = MacError.resourceNotFound.code
            }
        case "BlockMove", "BlockMoveData", "BlockMoveUncached", "BlockMoveDataUncached":
            guard let readGuest, let writeGuest else { return false }
            let arguments = withUnsafeBytes(of: frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                return (registers[0], registers[1], registers[2])
            }
            do {
                try GuestBlockMove.copy(source: arguments.0, destination: arguments.1, count: arguments.2,
                                        read: readGuest, write: writeGuest)
            } catch {
                guestMemoryFault = error
                return false
            }
        case "p2cstr", "P2CStr", "c2pstr", "C2PStr",
             "p2cstrcpy", "c2pstrcpy", "CopyPascalStringToC", "CopyCStringToPascal":
            guard let readGuest, let writeGuest else { return false }
            let arguments = withUnsafeBytes(of: frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                return (registers[0], registers[1])
            }
            let inPlace = ["p2cstr", "P2CStr", "c2pstr", "C2PStr"].contains(symbol.symbol)
            let destinationFirst = symbol.symbol == "p2cstrcpy" || symbol.symbol == "c2pstrcpy"
            let source = destinationFirst ? arguments.1 : arguments.0
            let destination = inPlace ? arguments.0 : (destinationFirst ? arguments.0 : arguments.1)
            do {
                if ["p2cstr", "P2CStr", "p2cstrcpy", "CopyPascalStringToC"].contains(symbol.symbol) {
                    try GuestStringConversion.pascalToC(source: source, destination: destination,
                                                       read: readGuest, write: writeGuest)
                } else {
                    try GuestStringConversion.cToPascal(source: source, destination: destination,
                                                       read: readGuest, write: writeGuest)
                }
                if inPlace { frame.returnGPR = arguments.0 }
            } catch {
                guestMemoryFault = error
                return false
            }
        case "GetIndString":
            guard let writeGuest else { return false }
            let arguments = withUnsafeBytes(of: frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                return (registers[0], Int16(truncatingIfNeeded: registers[1]), Int16(truncatingIfNeeded: registers[2]))
            }
            let string: PascalString
            do throws(MacError) {
                let list = try StringList(bytes: resourceChain.get(type: StringList.resourceType, id: arguments.1).bytes ?? [])
                string = list[Int(arguments.2)]
                lastResourceError = 0
            } catch {
                lastResourceError = error.code
                string = PascalString()
            }
            guard writeGuest(arguments.0, string.lengthPrefixed) else {
                guestMemoryFault = ToolboxMemoryFault(address: arguments.0, write: true)
                return false
            }
        case "AddResource", "ChangedResource", "WriteResource", "RemoveResource", "SetResInfo", "GetResInfo",
             "SetResAttrs", "GetResAttrs", "HomeResFile", "UpdateResFile", "CloseResFile":
            guard let readGuest, let writeGuest else { return false }
            guard serveResourceWrite(symbol.symbol, &frame, readGuest, writeGuest) else { return false }
        case "ResError":
            frame.returnGPR = UInt32(bitPattern: lastResourceError)
        case "Gestalt":
            let arguments = withUnsafeBytes(of: frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                return (FourCharCode(rawValue: registers[0]), registers[1])
            }
            do {
                let response = try gestalt.response(for: arguments.0)
                guard let writeGuest else { return false }
                var writer = BigEndianWriter(capacity: 4)
                writer.write(response)
                guard writeGuest(arguments.1, writer.bytes) else {
                    guestMemoryFault = ToolboxMemoryFault(address: arguments.1, write: true)
                    return false
                }
                frame.returnGPR = 0
            } catch {
                frame.returnGPR = UInt32(bitPattern: error.code)
            }
        case "MaxApplZone":
            heap.maximizeApplicationZone()
        case "ReserveMem":
            heap.reserve(withUnsafeBytes(of: frame.gpr) { Int32(bitPattern: $0.bindMemory(to: UInt32.self)[0]) })
        case "MoreMasters":
            heap.moreMasters()
        case "MoveHHi":
            // MoveHHi only places a block to keep the heap from fragmenting; it stays where it is.
            heap.clearError()
        case "NewPtr", "NewPtrClear", "NewHandle", "NewHandleClear", "NewEmptyHandle",
             "NewPtrSys", "NewPtrSysClear", "NewHandleSys", "NewHandleSysClear":
            guard let writeGuest else { return false }
            let size = withUnsafeBytes(of: frame.gpr) { Int32(bitPattern: $0.bindMemory(to: UInt32.self)[0]) }
            // BlueBox has the one heap, so a block "in the system zone" is made in it.
            let name = symbol.symbol.replacingOccurrences(of: "Sys", with: "")
            let clear = name.hasSuffix("Clear")
            if name.hasPrefix("NewPtr") {
                frame.returnGPR = heap.newPointer(size: size, clear: clear)
            } else if name == "NewEmptyHandle" {
                frame.returnGPR = heap.newEmptyHandle()
            } else {
                frame.returnGPR = heap.newHandle(size: size, clear: clear)
            }
        case "NumToString", "StringToNum":
            guard let readGuest, let writeGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
            if symbol.symbol == "NumToString" {
                let text = PascalString(Int(Int32(bitPattern: a[0])))
                guard writeGuest(a[1], [UInt8(text.bytes.count)] + text.bytes) else { return false }
            } else {
                guard let length = readGuest(a[0], 1), let bytes = length[0] == 0 ? [] : readGuest(a[0] + 1, Int(length[0])) else {
                    return false
                }
                let value = UInt32(bitPattern: PascalString(bytes: bytes).integerValue)
                guard writeGuest(a[1], [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16),
                                        UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]) else { return false }
            }
        case "TempNewHandle", "TempDisposeHandle", "TempHLock", "TempHUnlock":
            // Temporary memory is the same heap here, so these are the plain calls with a result code
            // written through the second argument, as the real ones do.
            guard let writeGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
            heap.clearError()
            switch symbol.symbol {
            case "TempNewHandle": frame.returnGPR = heap.newHandle(size: Int32(bitPattern: a[0]), clear: false)
            case "TempDisposeHandle": heap.disposeHandle(a[0])
            case "TempHLock": heap.update(a[0], setting: .locked)
            default: heap.update(a[0], clearing: .locked)
            }
            if a[1] != 0 {
                let code = UInt16(bitPattern: heap.lastError)
                guard writeGuest(a[1], [UInt8(code >> 8), UInt8(code & 0xFF)]) else { return false }
            }
        case "DisposePtr", "DisposPtr", "DisposeHandle", "DisposHandle", "GetPtrSize", "GetHandleSize":
            let address = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            switch symbol.symbol {
            case "DisposePtr", "DisposPtr":
                heap.disposePointer(address)
                if heap.lastError == 0 { routineDescriptors.remove(address) }
            case "DisposeHandle", "DisposHandle":
                guard let writeGuest else { return false }
                heap.disposeHandle(address)
                if heap.memoryFault == nil, heap.lastError == 0 {
                    resourceHandles = resourceHandles.filter { $0.value != address }
                }
            case "GetPtrSize": frame.returnGPR = UInt32(bitPattern: heap.pointerSize(address))
            default: frame.returnGPR = UInt32(bitPattern: heap.handleSize(address))
            }
        case "SetHandleSize", "SetPtrSize", "ReallocateHandle", "ReallocHandle", "HSetState":
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
            let size = Int32(bitPattern: a[1])
            switch symbol.symbol {
            case "SetHandleSize": heap.setHandleSize(a[0], size)
            case "SetPtrSize": heap.setPointerSize(a[0], size)
            case "HSetState": heap.setState(a[0], UInt8(truncatingIfNeeded: a[1]))
            default: heap.reallocateHandle(a[0], size)
            }
        case "HLock", "HLockHi", "HUnlock", "HPurge", "HNoPurge", "HSetRBit", "HClrRBit", "EmptyHandle":
            let handle = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            switch symbol.symbol {
            // HLockHi is MoveHHi then HLock; the zone has no high end to move to, so it only locks.
            case "HLock", "HLockHi": heap.update(handle, setting: .locked)
            case "HUnlock": heap.update(handle, clearing: .locked)
            case "HPurge": heap.update(handle, setting: .purgeable)
            case "HNoPurge": heap.update(handle, clearing: .purgeable)
            case "HSetRBit": heap.update(handle, setting: .resource)
            case "HClrRBit": heap.update(handle, clearing: .resource)
            default: heap.emptyHandle(handle)
            }
        case "PtrAndHand", "PtrToHand", "HandToHand":
            guard let readGuest, let writeGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
            do throws(MacError) {
                try copyToHandle(symbol.symbol, a, read: readGuest, write: writeGuest)
                heap.clearError()
                frame.returnGPR = 0
            } catch {
                frame.returnGPR = UInt32(bitPattern: error.code)
            }
        case "GetGrayRgn", "LMGetGrayRgn":
            // The desktop: the screen below the menu bar. Its corners aren't rounded here.
            guard let readGuest, let writeGuest else { return false }
            if grayRegion == nil {
                var made: UInt32 = 0
                withGuestMemory(read: readGuest, write: writeGuest) { runtime in
                    let handle = runtime.heap.newHandle(size: 10, clear: false)
                    var desktop = GuestQuickDrawGlobals.screenBounds
                    desktop.top = 20
                    guard handle != 0,
                          (try? GuestRegionManager.store(Region(rect: desktop), in: handle, &runtime.heap)) != nil else { return }
                    made = handle
                }
                guard made != 0 else { return false }
                grayRegion = made
            }
            frame.returnGPR = grayRegion ?? 0
        case "HGetState":
            let handle = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            frame.returnGPR = UInt32(heap.state(handle))
        case "RecoverHandle":
            let pointer = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            frame.returnGPR = heap.recoverHandle(pointer)
        case "CompactMem", "CompactMemSys":
            // BlueBox's system zone is one it never allocates from, so its free space is the application's.
            frame.returnGPR = heap.compact()
        case "PurgeMem", "PurgeMemSys":
            let size = withUnsafeBytes(of: frame.gpr) { Int32(bitPattern: $0.bindMemory(to: UInt32.self)[0]) }
            heap.purge(needing: size)
        case "DisposeCTable":
            heap.disposeHandle(withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] })
        case "GetSoundHeaderOffset":
            // GetSoundHeaderOffset(sndHandle, offset).
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
            guard let readGuest, let writeGuest, let master = readGuest(a[0], 4) else { return false }
            let data = master.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard let bytes = readGuest(data, Int(max(0, heap.handleSize(a[0])))) else { return false }
            do throws(MacError) {
                let offset = UInt32(truncatingIfNeeded: try SoundResource.headerOffset(in: bytes))
                guard writeGuest(a[1], (0 ..< 4).map { UInt8(truncatingIfNeeded: offset >> UInt32(24 - 8 * $0)) }) else { return false }
                frame.returnGPR = 0
            } catch {
                frame.returnGPR = UInt32(bitPattern: Int32(error.code))
            }
        case "MaxMem":
            // MaxMem(grow): the application zone is already at its limit, so it can grow by nothing.
            let grow = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            guard let writeGuest else { return false }
            guard writeGuest(grow, [0, 0, 0, 0]) else {
                guestMemoryFault = ToolboxMemoryFault(address: grow, write: true)
                return false
            }
            frame.returnGPR = heap.maxMem()
        case "MaxBlock":
            frame.returnGPR = heap.largestBlock
        case "MemError":
            frame.returnGPR = UInt32(bitPattern: Int32(heap.lastError))
        case "GetCurrentProcess", "GetFrontProcess", "GetNextProcess", "GetProcessInformation", "SameProcess",
             "SetFrontProcess":
            guard let readGuest, let writeGuest else { return false }
            switch GuestProcessManager.dispatch(symbol.symbol, frame: &frame, processes: &processes,
                                                freeMemory: heap.freeBytes, read: readGuest, write: writeGuest) {
            case .handled: break
            case .unsupported: return false
            case .fault(let fault):
                guestMemoryFault = fault
                return false
            }
        case "GetZone", "SetZone", "ApplicationZone", "SystemZone":
            // BlueBox has the application heap and a system zone that isn't one it allocates from; a
            // zone is told by its header's address, and a guest that reads past that gets a memory fault.
            switch symbol.symbol {
            case "GetZone": frame.returnGPR = currentZone ?? GuestHeap.address
            case "ApplicationZone": frame.returnGPR = GuestHeap.address
            case "SystemZone": frame.returnGPR = GuestHeap.systemZoneAddress
            default: currentZone = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            }
            heap.clearError()
        case "SetGrowZone":
            // The application heap is fixed and never grows, so a grow-zone function is kept and never asked.
            growZoneProcedure = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            heap.clearError()
        case "GetGrowZone":
            frame.returnGPR = growZoneProcedure
        case "FreeMem":
            frame.returnGPR = heap.freeBytes
        case "InitDialogs":
            let resume = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            dialogs = DialogManagerState(resumeProcedure: resume)
        case "SetDialogFont", "SetDAFont":
            guard dialogs != nil else { return false }
            dialogs?.font = withUnsafeBytes(of: frame.gpr) { Int16(truncatingIfNeeded: $0.bindMemory(to: UInt32.self)[0]) }
        case "ParamText":
            guard var dialogs, let readGuest else { return false }
            let addresses = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
            var parameters: [PascalString] = []
            for address in addresses {
                // NIL stands for no text.
                guard address != 0 else {
                    parameters.append(PascalString(lengthPrefixed: [0]))
                    continue
                }
                guard let header = readGuest(address, 1), let length = header.first,
                      let bytes = readGuest(address, Int(length) + 1), bytes.count == Int(length) + 1 else {
                    guestMemoryFault = ToolboxMemoryFault(address: address, write: false)
                    return false
                }
                parameters.append(PascalString(lengthPrefixed: bytes))
            }
            dialogs.parameterText = parameters
            self.dialogs = dialogs
        case "TEInit":
            if textEditScrapLength == nil {
                guard let writeGuest else { return false }
                guard writeGuest(GuestTextEdit.scrapHandle, GuestTextEdit.initialBytes) else {
                    guestMemoryFault = ToolboxMemoryFault(address: GuestTextEdit.scrapHandle, write: true)
                    return false
                }
                textEditScrapLength = 0
            }
        case "TEScrapHandle", "TEGetScrapHandle":
            guard textEditScrapLength != nil else { return false }
            frame.returnGPR = GuestTextEdit.scrapHandle
        case "TEGetScrapLength":
            guard let textEditScrapLength else { return false }
            frame.returnGPR = textEditScrapLength
        case "InitMenus":
            guard windowManagerPort != nil, let screen = quickDraw.mainDevice else { return false }
            if let menuManager {
                menuManager.draw(fonts: initializeFonts())
            } else {
                menuManager = HeadlessMenuManager(screen: screen)
            }
        case "GetMBarHeight":
            frame.returnGPR = UInt32(HeadlessMenuManager.barHeight)
        case "DrawMenuBar":
            guard let menuManager else { return false }
            menuManager.draw(fonts: initializeFonts())
        case "ClearMenuBar":
            guard let menuManager else { return false }
            menuManager.clearMenuBar()
        case "InitWindows":
            if windowManagerPort == nil {
                guard let writeGuest, let screen = quickDraw.mainDevice else { return false }
                guard writeGuest(GuestWindowManager.address, GuestWindowManager.initialBytes()) else {
                    guestMemoryFault = ToolboxMemoryFault(address: GuestWindowManager.address, write: true)
                    return false
                }
                let port = Port(pixels: screen.pixels)
                port.device = screen
                windowManagerPort = port
                windows = GuestWindows(quickDraw: quickDraw)
                // InitWindows leaves the Window Manager port current: a program reads thePort's text
                // settings before it has opened a port of its own.
                try? ports.setPort(GuestWindowManager.address, heap: &heap,
                                   thePort: globalsAddress.map { $0 + GuestQuickDrawGlobals.publicPrefixLength })
            }
        case "GetWMgrPort":
            guard windowManagerPort != nil, let writeGuest else { return false }
            let address = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            var writer = BigEndianWriter(capacity: 4)
            writer.write(GuestWindowManager.address)
            guard writeGuest(address, writer.bytes) else {
                guestMemoryFault = ToolboxMemoryFault(address: address, write: true)
                return false
            }
        case "InitFonts":
            _ = initializeFonts()
        case "GetSysFont":
            frame.returnGPR = UInt32(UInt16(bitPattern: FontRegistry.systemFont))
        case "GetAppFont":
            // The application-font alias (1) maps to Geneva's actual family ID (3).
            frame.returnGPR = 3
        case "GetDefFontSize":
            frame.returnGPR = UInt32(SystemFont.nativeSize)
        case "GetFNum":
            guard let readGuest, let writeGuest else { return false }
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
            guard let length = readGuest(a[0], 1), let bytes = length[0] == 0 ? [] : readGuest(a[0] + 1, Int(length[0])) else {
                return false
            }
            // A name no font has gives 0, the system font's number.
            let number = UInt16(bitPattern: initializeFonts().number(of: PascalString(bytes: bytes).string) ?? 0)
            guard writeGuest(a[1], [UInt8(number >> 8), UInt8(number & 0xFF)]) else {
                guestMemoryFault = ToolboxMemoryFault(address: a[1], write: true)
                return false
            }
        case "GetFontName":
            guard let writeGuest else { return false }
            let arguments = withUnsafeBytes(of: frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                return (Int16(truncatingIfNeeded: registers[0]), registers[1])
            }
            let name = initializeFonts().name(of: arguments.0) ?? ""
            let bytes = (PascalString(name) ?? PascalString()).lengthPrefixed
            guard writeGuest(arguments.1, bytes) else {
                guestMemoryFault = ToolboxMemoryFault(address: arguments.1, write: true)
                return false
            }
        case "InitGraf":
            guard let writeGuest else { return false }
            let thePort = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            guard thePort >= GuestQuickDrawGlobals.publicPrefixLength else {
                guestMemoryFault = ToolboxMemoryFault(address: thePort, write: true)
                return false
            }
            let start = thePort - GuestQuickDrawGlobals.publicPrefixLength
            guard writeGuest(start, GuestQuickDrawGlobals.initialBytes()) else {
                guestMemoryFault = ToolboxMemoryFault(address: start, write: true)
                return false
            }
            globalsAddress = start
            ports = GuestPorts()
            quickDraw.currentPort = nil
            quickDraw.currentDevice = quickDraw.mainDevice
            quickDraw.random = QuickDrawRandom(seed: 1)
        case "GetScriptVariable", "GetScriptManagerVariable", "FontScript", "IntlScript", "FontToScript":
            // Short arguments arrive in the low half of their registers.
            let registers = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
            func short(_ value: UInt32) -> Int16 { Int16(truncatingIfNeeded: value) }
            switch symbol.symbol {
            case "GetScriptVariable":
                let value = ScriptManager.scriptVariable(script: short(registers[0]),
                                                         selector: ScriptVariable(rawValue: short(registers[1])))
                frame.returnGPR = UInt32(truncatingIfNeeded: value)
            case "GetScriptManagerVariable":
                let value = ScriptManager.managerVariable(ScriptManagerVariable(rawValue: short(registers[0])))
                frame.returnGPR = UInt32(truncatingIfNeeded: value)
            default:
                frame.returnGPR = UInt32(UInt16(bitPattern: ScriptManager.systemScript))
            }
        case "GetOSTrapAddress", "GetToolTrapAddress", "GetToolboxTrapAddress", "NGetTrapAddress":
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(2)) }
            // NGetTrapAddress(trapNum, trapType): type 1 is a Toolbox trap, 0 an OS trap.
            let isToolbox = symbol.symbol == "NGetTrapAddress" ? UInt8(truncatingIfNeeded: a[1]) == 1
                                                               : symbol.symbol != "GetOSTrapAddress"
            frame.returnGPR = traps.address(of: UInt16(truncatingIfNeeded: a[0]), toolbox: isToolbox)
        case "SetOSTrapAddress", "SetToolTrapAddress", "SetToolboxTrapAddress", "NSetTrapAddress":
            // SetOSTrapAddress(address, trapNum); NSetTrapAddress(address, trapNum, trapType).
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
            let isToolbox = symbol.symbol == "NSetTrapAddress" ? UInt8(truncatingIfNeeded: a[2]) == 1
                                                               : symbol.symbol != "SetOSTrapAddress"
            traps.patch(UInt16(truncatingIfNeeded: a[1]), toolbox: isToolbox, to: a[0])
        case "CallOSTrapUniversalProc", "CallUniversalProc":
            let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self)) }
            // A trap the table made an address for is served here; any other pointer is a routine of the guest's
            // own, which the runner calls with the registers after the procInfo (CallUniversalProc only).
            if a[0] != 0, a[0] == printing.idleRoutine {
                // A print dialog's standard item procedure, which a program's own calls for the items it
                // leaves alone: PrDlgMain sees to those once the program's returns.
                frame.returnGPR = 0
            } else if windows?.isDefinitionProcedure(a[0]) == true {
                // CallUniversalProc(definition, procInfo, variant, window, message, param): wCalcRgns is 2.
                if a[4] & 0xFFFF == 2 {
                    do throws(MacError) {
                        try windows?.calculateRegions(of: a[3], variant: Int16(truncatingIfNeeded: a[2]), &heap)
                    } catch {
                        frame.returnGPR = UInt32(bitPattern: error.code)
                        break
                    }
                }
                frame.returnGPR = 0
            } else if controls.isDefinitionProcedure(a[0], heap) {
                // CallUniversalProc(definition, procInfo, variant, control, message, param). Of the messages
                // only thumbCntl (6) is answered, which a program that tracks a thumb itself asks.
                guard a[4] & 0xFFFF == 6, let readGuest, let writeGuest,
                      let record = controls.record(of: a[3], heap), let bytes = readGuest(a[5], 4) else { return false }
                let start = Point(v: Int16(bitPattern: GuestPortCodec.word(bytes, 0)),
                                  h: Int16(bitPattern: GuestPortCodec.word(bytes, 2)))
                if let constraint = GuestControls.thumbConstraint(of: record, from: start),
                   !writeGuest(a[5], constraint) {
                    guestMemoryFault = ToolboxMemoryFault(address: a[5], write: true)
                    return false
                }
                frame.returnGPR = 0
            } else if let trap = traps.trap(at: a[0]) {
                guard trap.isServed else { return false }
                frame.returnGPR = 0
            } else if symbol.symbol == "CallUniversalProc" {
                // ProcInfo: the result's size in bits 4-5, then two bits for each parameter's size.
                let procInfo = a[1]
                var count = 0
                while count < 6, (procInfo >> UInt32(6 + 2 * count)) & 3 != 0 { count += 1 }
                let size: UInt8 = [0, 1, 2, 4][Int((procInfo >> 4) & 3)]
                pendingAppleEventCallback = GuestPPCInvocation(vector: a[0], arguments: Array(a[2 ..< 2 + count]),
                                                               resultSize: size)
                callbacks.append(.universalProc)
                frame.returnGPR = 0
            } else { return false }
        case "NMInstall", "NMRemove":
            // The request's NMRec is the guest's: Graphite's queue says which qLink and nmReserved fields to
            // write. BlueBox has nothing to show a notification with, so a request waits in the queue unseen.
            guard let readGuest, let writeGuest else { return false }
            let record = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            guard let typeBytes = readGuest(record &+ 4, 2), typeBytes.count == 2 else {
                guestMemoryFault = ToolboxMemoryFault(address: record &+ 4, write: false)
                return false
            }
            let type = Int16(bitPattern: UInt16(typeBytes[0]) << 8 | UInt16(typeBytes[1]))
            func word(_ value: UInt32) -> [UInt8] { [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16),
                                                     UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)] }
            do throws(MacError) {
                var links: [(address: UInt32, link: UInt32)]
                var reserved: Int16?
                if symbol.symbol == "NMInstall" {
                    let installation = try notifications.install(at: record, type: type)
                    links = installation.links
                    reserved = installation.reserved
                } else {
                    links = try notifications.remove(at: record, type: type)
                }
                for write in links where !writeGuest(write.address, word(write.link)) {
                    guestMemoryFault = ToolboxMemoryFault(address: write.address, write: true)
                    return false
                }
                if let reserved {
                    let bits = UInt16(bitPattern: reserved)
                    guard writeGuest(record &+ 12, [UInt8(bits >> 8), UInt8(truncatingIfNeeded: bits)]) else {
                        guestMemoryFault = ToolboxMemoryFault(address: record &+ 12, write: true)
                        return false
                    }
                }
                frame.returnGPR = 0
            } catch {
                frame.returnGPR = UInt32(bitPattern: error.code)
            }
        case "GetDCtlEntry":
            // BlueBox has no drivers: the unit table is empty, so every reference number gives a nil handle.
            let number = Int16(truncatingIfNeeded: withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] })
            guard deviceControlTable.entry(referenceNumber: number) == nil else { return false }
            frame.returnGPR = 0
        case "LMGetTopMapHndl":
            // The handle of the in-memory map of the most recently opened file.
            guard writeGuest != nil else { return false }
            frame.returnGPR = topMapHandle()
        case "LMSetTopMapHndl":
            // The search starts at that map. Graphite's chain has one starting point, CurMap's, so this moves it.
            let handle = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            if let reference = mapHandles.first(where: { $0.value == handle })?.key { try? resourceChain.use(reference) }
        case "LMGetCurApRefNum":
            frame.returnGPR = UInt32(UInt16(bitPattern: applicationReference))
        case "LMGetCurMap":
            frame.returnGPR = UInt32(UInt16(bitPattern: resourceChain.current))
        case "LMSetCurMap":
            try? resourceChain.use(Int16(truncatingIfNeeded: withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }))
        case "LMGetCurApName":
            // CurApName is a Str31 in low memory: made once in the heap, with the application's name.
            guard let writeGuest else { return false }
            if curApNamePointer == nil {
                let pointer = heap.newPointer(size: 32, clear: true)
                guard pointer != 0 else { frame.returnGPR = 0; break }
                let name = (try? processes.information(for: .current))?.name.lengthPrefixed ?? [0]
                guard writeGuest(pointer, Array(name.prefix(32))) else {
                    guestMemoryFault = ToolboxMemoryFault(address: pointer, write: true)
                    return false
                }
                curApNamePointer = pointer
            }
            frame.returnGPR = curApNamePointer ?? 0
        case "FindFolder":
            // FindFolder(vRefNum, folderType, createFolder, foundVRefNum, foundDirID): the folders of a System
            // Folder are in the scratch volume, made with it, so one asked to be made is already there. A
            // type with no folder is fnfErr, and the outputs are left as they were.
            guard let writeGuest else { return false }
            let r = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(5)) }
            guard let found = fileManager.folder(type: r[1]) else {
                frame.returnGPR = UInt32(bitPattern: MacError.fileNotFound.code)
                break
            }
            let volume = UInt16(bitPattern: found.volume)
            guard writeGuest(r[3], [UInt8(volume >> 8), UInt8(truncatingIfNeeded: volume)]),
                  writeGuest(r[4], GuestAppleEventDescriptors.word(found.directory)) else {
                guestMemoryFault = ToolboxMemoryFault(address: r[3], write: true)
                return false
            }
            frame.returnGPR = 0
        case "SndSoundManagerVersion":
            // NumVersion of Sound Manager 3.6, a final release, as Mac OS 9 has: programs ask for 3.1 and up.
            // It is a structure, so the PowerPC convention passes where to put it in r3.
            guard let writeGuest else { return false }
            let result = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[0] }
            guard writeGuest(result, [0x03, 0x60, 0x80, 0x00]) else {
                guestMemoryFault = ToolboxMemoryFault(address: result, write: true)
                return false
            }
        case "SysBeep":
            // No sound is made: BlueBox has no speaker to drive.
            break
        case "ObscureCursor":
            // Hidden until the mouse moves: BlueBox draws no cursor of the guest's.
            break
        case "InitCursor":
            quickDraw.cursor.initialize()
        case "HideCursor":
            quickDraw.cursor.hide()
        case "ShowCursor":
            quickDraw.cursor.show()
        case "FlushEvents":
            let masks = withUnsafeBytes(of: frame.gpr) { bytes in
                let registers = bytes.bindMemory(to: UInt32.self)
                return (UInt16(truncatingIfNeeded: registers[0]), UInt16(truncatingIfNeeded: registers[1]))
            }
            events.flush(mask: masks.0, stopMask: masks.1)
        default:
            return false
        }
        if let fault = heap.memoryFault {
            guestMemoryFault = fault
            return false
        }
        handledImportCount += 1
        return true
    }

    /// GetSharedLibrary(libName, archType, loadFlags, &connID, &mainAddr, errName), with
    /// Graphite deciding the result. False leaves the call unsupported: a request Graphite
    /// answers by asking the host to prepare a fragment, which BlueBox can't yet do.
    /// The libraries a program may ask for by name before using them, as it does of QuickDraw 3D. Each is
    /// registered when first asked for, so the connections before it keep their numbers. QuickDraw 3D's name
    /// is in MacRoman, where the trademark sign is 0xAA.
    private mutating func registerServedLibrary(_ name: PascalString) {
        var served = [GuestDrawSprocket.library, GuestInputSprocket.library, GuestQuickTime.library]
            .map { Array($0.utf8) }
        #if QuickDraw3D
        served.append(Array("QuickDraw".utf8) + [0xAA] + Array(" 3D".utf8))
        #endif
        guard served.contains(name.bytes), (try? fragments.sharedLibrary(name: name, architecture: "pwpc", retain: false)) == nil
        else { return }
        _ = try? fragments.register(.init(libraryName: name, architecture: "pwpc", exports: []))
    }

    private mutating func getSharedLibrary(_ a: [UInt32], read: (UInt32, Int) -> [UInt8]?,
                                           write: (UInt32, [UInt8]) -> Bool) throws -> Bool {
        typealias Coding = GuestAppleEventDescriptors
        let name = try GuestStringConversion.pascal(at: a[0], read: read)
        // kAnyCFragArch, '????', is the guest's own on Mac OS 9, the only one there is here. Graphite's registry
        // follows Carbon's, which is asked for 'pwpc'.
        let architecture = a[1] == 0x3F3F_3F3F ? "pwpc" : FourCharCode(a[1])
        let request: CodeFragmentRegistry<UInt32>.LibraryRequest
        registerServedLibrary(name)
        do {
            if a[2] == 2 {
                // kFindCFrag: an existing connection, without a new reference.
                let (id, main) = try fragments.sharedLibrary(name: name, architecture: architecture, retain: false)
                request = .connected(id, main)
            } else {
                request = try fragments.getSharedLibrary(name: name, architecture: architecture, loadFlags: a[2])
            }
        } catch {
            // Inside Macintosh: errName names the fragment that couldn't be found.
            if error.code == -2804, a[5] != 0 { try Coding.write(a[5], bytes: name.lengthPrefixed, using: write) }
            throw error
        }
        switch request {
        case let .connected(id, main):
            try Coding.write(a[3], bytes: Coding.word(UInt32(truncatingIfNeeded: id.rawValue)), using: write)
            try Coding.write(a[4], bytes: Coding.word(main ?? 0), using: write)
            return true
        case let .preparePrivateCopy(ticket, _), let .prepareLibrary(ticket, _, _):
            try? fragments.cancelPreparation(ticket)
            return false
        }
    }

    /// TopMapHndl: a handle to the newest open file's map, which has the header's copy, a handle to the next
    /// (older) map, the file number and the file's attributes, and the type list's and names' offsets.
    private mutating func topMapHandle() -> UInt32 {
        let open = Array(resourceChain.searched(oneFile: false))
        var next: UInt32 = 0
        for entry in open.reversed() {
            if let existing = mapHandles[entry.reference] { next = existing; continue }
            var bytes = [UInt8](repeating: 0, count: 28)
            for index in 0 ..< 4 { bytes[16 + index] = UInt8(truncatingIfNeeded: next >> UInt32(24 - 8 * index)) }
            let reference = UInt16(bitPattern: entry.reference)
            bytes[20] = UInt8(reference >> 8); bytes[21] = UInt8(reference & 0xFF)
            bytes[22] = 0; bytes[23] = entry.file.attributes.contains(.readOnly) ? 0x80 : 0
            bytes[25] = 28
            let handle = heap.loadedHandle(bytes: bytes)
            guard handle != 0 else { return 0 }
            mapHandles[entry.reference] = handle
            next = handle
        }
        return next
    }

    /// The resource a guest handle holds, if it holds one.
    /// PtrAndHand(ptr, hand, size) adds bytes to a handle's end; PtrToHand(ptr, handle *, size) and
    /// HandToHand(handle *) make a new handle of a copy. paramErr for a negative size, and nilHandleErr for
    /// a handle that holds nothing.
    private mutating func copyToHandle(_ name: String, _ a: [UInt32], read: (UInt32, Int) -> [UInt8]?,
                                       write: (UInt32, [UInt8]) -> Bool) throws(MacError) {
        func bytes(_ address: UInt32, _ count: Int) throws(MacError) -> [UInt8] {
            guard count > 0 else { return [] }
            guard let bytes = read(address, count), bytes.count == count else { throw .memoryAddress }
            return bytes
        }
        func long(_ address: UInt32) throws(MacError) -> UInt32 {
            GuestPortCodec.long(try bytes(address, 4), 0)
        }
        func put(_ data: [UInt8], at address: UInt32) throws(MacError) {
            guard data.isEmpty || write(address, data) else { throw .memoryAddress }
        }
        var source = a[0]
        var size = Int32(bitPattern: a[2])
        if name == "HandToHand" {
            let handle = try long(a[0])
            size = heap.handleSize(handle)
            guard heap.lastError == 0, size >= 0 else { throw .nilHandle }
            source = try long(handle)
        }
        guard size >= 0 else { throw .parameter }
        let data = try bytes(source, Int(size))
        guard name == "PtrAndHand" else {
            let made = heap.newHandle(size: size, clear: false)
            guard made != 0 else { throw .memoryFull }
            try put(data, at: try long(made))
            try put(GuestPortCodec.bytes(made), at: name == "HandToHand" ? a[0] : a[1])
            return
        }
        let old = heap.handleSize(a[1])
        guard heap.lastError == 0 else { throw .nilHandle }
        heap.setHandleSize(a[1], old &+ size)
        guard heap.handleSize(a[1]) == old &+ size else { throw .memoryFull }
        try put(data, at: try long(a[1]) &+ UInt32(old))
    }

    private func resource(of handle: UInt32) -> (key: GuestResourceKey, file: ResourceFile)? {
        guard let entry = resourceHandles.first(where: { $0.value == handle }),
              let file = resourceChain.file(entry.key.reference) else { return nil }
        return (entry.key, file)
    }

    /// The Resource Manager's calls that change a file, on handles and file numbers, with the results
    /// Mac OS 9.2.2 gave (Graphite's ResourceManagerWrites capture). False when guest memory faulted.
    private mutating func serveResourceWrite(_ name: String, _ frame: inout MORAInvocationFrame,
                                          _ readGuest: (UInt32, Int) -> [UInt8]?,
                                          _ writeGuest: (UInt32, [UInt8]) -> Bool) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
        func fault(_ address: UInt32, _ write: Bool) -> Bool {
            guestMemoryFault = ToolboxMemoryFault(address: address, write: write)
            return false
        }
        func pascal(_ address: UInt32) -> PascalString?? {
            guard address != 0 else { return .some(nil) }
            guard let length = readGuest(address, 1), let bytes = readGuest(address &+ 1, Int(length[0])),
                  bytes.count == Int(length[0]) else { return nil }
            return .some(PascalString(bytes: bytes))
        }
        func contents(of handle: UInt32) -> [UInt8]? {
            let size = Int(max(0, heap.handleSize(handle)))
            guard heap.lastError == 0 else { return nil }
            guard size > 0 else { return [] }
            guard let master = readGuest(handle, 4), master.count == 4 else { return nil }
            let pointer = master.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return readGuest(pointer, size)
        }
        do throws(MacError) {
            switch name {
            case "UpdateResFile":
                try resourceChain.update(Int16(truncatingIfNeeded: a[0]))
            case "CloseResFile":
                let reference = Int16(truncatingIfNeeded: a[0])
                // 0 is the System file: nothing is closed.
                if reference != 0 {
                    try resourceChain.close(reference)
                    resourceHandles = resourceHandles.filter { $0.key.reference != reference }
                    if let map = mapHandles.removeValue(forKey: reference) { heap.disposeHandle(map) }
                }
            case "AddResource":
                guard let label = pascal(a[3]) else { return fault(a[3], false) }
                guard let file = resourceChain.file(resourceChain.current) else { throw .resourceFileNotFound }
                guard resource(of: a[0]) == nil else { throw .addResourceFailed }
                guard let bytes = contents(of: a[0]) else { return fault(a[0], false) }
                let type = FourCharCode(a[1]), id = Int16(truncatingIfNeeded: a[2])
                try file.add(Resource(type: type, id: id, name: label), bytes: bytes)
                resourceHandles[GuestResourceKey(reference: resourceChain.current, type: type, id: id)] = a[0]
            case "HomeResFile":
                guard let found = resource(of: a[0]) else {
                    frame.returnGPR = 0xFFFF
                    lastResourceError = MacError.resourceNotFound.code
                    return true
                }
                frame.returnGPR = UInt32(UInt16(bitPattern: found.key.reference))
            default:
                guard let found = resource(of: a[0]) else { throw .resourceNotFound }
                let (key, file) = found
                switch name {
                case "ChangedResource", "WriteResource":
                    guard let bytes = contents(of: a[0]) else { return fault(a[0], false) }
                    if name == "ChangedResource" {
                        try file.setBytes(bytes, type: key.type, id: key.id)
                    } else {
                        try file.writeResource(bytes, type: key.type, id: key.id)
                    }
                case "RemoveResource":
                    try file.remove(type: key.type, id: key.id)
                    resourceHandles[key] = nil
                case "SetResInfo":
                    guard let label = pascal(a[2]) else { return fault(a[2], false) }
                    let id = Int16(truncatingIfNeeded: a[1])
                    try file.setInfo(type: key.type, id: key.id, newID: id, name: label.map { .some($0) } ?? .none)
                    resourceHandles[key] = nil
                    resourceHandles[GuestResourceKey(reference: key.reference, type: key.type, id: id)] = a[0]
                case "GetResInfo":
                    guard let info = file.resource(type: key.type, id: key.id) else { throw .resourceNotFound }
                    if a[1] != 0, !writeGuest(a[1], [UInt8(truncatingIfNeeded: info.id >> 8), UInt8(truncatingIfNeeded: info.id)]) {
                        return fault(a[1], true)
                    }
                    if a[2] != 0, !writeGuest(a[2], (0 ..< 4).map { UInt8(truncatingIfNeeded: info.type.rawValue >> UInt32(24 - 8 * $0)) }) { return fault(a[2], true) }
                    if a[3] != 0, !writeGuest(a[3], (info.name ?? PascalString()).lengthPrefixed) { return fault(a[3], true) }
                case "SetResAttrs":
                    try file.setAttributes(ResourceAttributes(rawValue: UInt8(truncatingIfNeeded: a[1])), type: key.type, id: key.id)
                default: // GetResAttrs
                    guard let info = file.resource(type: key.type, id: key.id) else { throw .resourceNotFound }
                    frame.returnGPR = UInt32(info.attributes.rawValue)
                }
            }
            lastResourceError = 0
        } catch {
            lastResourceError = error.code
            if name == "GetResAttrs" { frame.returnGPR = 0 }
        }
        return true
    }

    /// Keep one loaded guest handle per resource until release or detach.
    /// The handle of a 'CDEF', which a program that has the resource has too; 0 without one. ResError is
    /// left as it was.
    mutating func definitionHandle(_ id: Int16) -> UInt32 {
        let error = lastResourceError
        defer { lastResourceError = error }
        guard let found = try? resourceChain.get(type: "CDEF", id: id) else { return 0 }
        return loadResource(found)
    }

    private mutating func loadResource(_ found: ResourceChain.Found) -> UInt32 {
        let key = GuestResourceKey(reference: found.reference, type: found.resource.type, id: found.resource.id)
        if let handle = resourceHandles[key] {
            lastResourceError = 0
            if let bytes = found.bytes {
                do throws(MacError) {
                    try fill(handle, with: bytes)
                } catch { lastResourceError = error.code }
            }
            return handle
        }
        // With SetResLoad(false) the handle is empty until the resource is loaded.
        let handle = found.bytes.map { heap.loadedHandle(bytes: $0) } ?? heap.newEmptyHandle()
        guard handle != 0 else {
            lastResourceError = heap.lastError == 0 ? -108 : Int32(heap.lastError)
            return 0
        }
        resourceHandles[key] = handle
        lastResourceError = 0
        return handle
    }

    /// Reads a resource's bytes into its handle if the handle is empty; a loaded one is left as it is.
    private mutating func fill(_ handle: UInt32, with bytes: [UInt8]) throws(MacError) {
        guard try heap.memory.load32(handle) == 0 else { return }
        heap.reallocateHandle(handle, Int32(clamping: bytes.count))
        guard heap.lastError == 0 else { throw .memoryFull }
        if !bytes.isEmpty { try heap.memory.write(bytes, at: try heap.memory.load32(handle)) }
    }

    /// A handle holding the U.S. layout's 'KCHR', 0 without room for it.
    /// A handle to one of the System file's cursors, made once; zero for an ID it hasn't.
    private mutating func systemCursor(_ id: Int16) -> UInt32 {
        if let handle = systemCursorHandles[id] { return handle }
        guard let bytes = Cursor.system(id: id)?.curs else { return 0 }
        let handle = heap.newHandle(size: Int32(bytes.count), clear: false)
        guard handle != 0 else { return 0 }
        do throws(MacError) {
            try heap.memory.write(bytes, at: try heap.memory.load32(handle))
        } catch {
            heap.keepMemoryFault()
            return 0
        }
        systemCursorHandles[id] = handle
        return handle
    }

    private mutating func keyboardLayout() -> UInt32 {
        if keyboardLayoutHandle != 0 { return keyboardLayoutHandle }
        let bytes = HostKeys.keyboardResource
        let handle = heap.newHandle(size: Int32(bytes.count), clear: false)
        guard handle != 0 else { return 0 }
        do throws(MacError) {
            try heap.memory.write(bytes, at: try heap.memory.load32(handle))
        } catch {
            heap.keepMemoryFault()
            return 0
        }
        keyboardLayoutHandle = handle
        return handle
    }

    /// Load the built-in fallback once per fragment; resource and host font loading are separate.
    /// https://dev.os9.ca/techpubs/mac/Text/Text-277.html
    mutating func initializeFonts() -> FontRegistry {
        if let fonts { return fonts }
        let registry: FontRegistry
        if let hostFonts {
            registry = FontRegistry(lookUp: hostFonts.lookUp, style: { hostFonts.face(family: $0, style: $1) })
            // The system font stays the built-in one, whatever the host has under its name.
            registry.register(SystemFont.shared, number: FontRegistry.systemFont)
        } else {
            registry = FontRegistry()
        }
        _ = registry.face(family: FontRegistry.systemFont)
        GuestResourceFonts.register(from: resourceChain, into: registry)
        fonts = registry
        return registry
    }
}

/// A guest routine now running: a universal procedure needs nothing after it returns, an Apple event handler
/// has its event and reply to give back, and a control's action procedure leaves TrackControl to go on.
enum CallbackCompletion {
    case universalProc
    case controlAction(ControlTracking)
    /// A control definition's call, with those to run after it and what the call that asked returns.
    case controlDefinitions(rest: [GuestPPCInvocation], result: UInt32)
    case findControl(ControlSearch)
    case trackDefinition(DefinitionTracking)
    case appleEvent(records: UInt32, replyDestination: UInt32?)
    /// A dialog's user item being drawn, with those to draw after it and the ModalDialog to go on with.
    case userItems(rest: [GuestPPCInvocation], window: UInt32, itemHit: UInt32)
    /// ModalDialog, in the program's filter.
    case dialogFilter(window: UInt32, itemHit: UInt32)
    /// PrDlgMain, in a procedure of the program's.
    case printDialog(ToolboxRuntime.PrintDialogStep)

    var isAppleEvent: Bool {
        if case .appleEvent = self { true } else { false }
    }
}

// MARK: Guest AppleEvent descriptors and the initial host launch event
extension ToolboxRuntime {
    mutating func takeAppleEventCallback() -> GuestPPCInvocation? {
        defer { pendingAppleEventCallback = nil }
        return pendingAppleEventCallback
    }

    /// Finishes the routine that has just returned. The result is what the call that ran it returns, where
    /// that isn't the routine's own result.
    @discardableResult
    mutating func completeAppleEventCallback(result answer: UInt32 = 0, read: (UInt32, Int) -> [UInt8]?,
                                            write: (UInt32, [UInt8]) -> Bool) -> UInt32? {
        let completion = callbacks.popLast()
        switch completion {
        case .controlDefinitions(let rest, let result):
            withGuestMemory(read: read, write: write) { $0.run(rest, result: result) }
            return result
        case .findControl(let search):
            var result: UInt32?
            withGuestMemory(read: read, write: write) { result = $0.continueSearch(search, answer: answer) }
            return result
        case .trackDefinition(let tracking):
            var result: UInt32?
            withGuestMemory(read: read, write: write) { result = $0.continueTracking(tracking, answer: answer) }
            return result
        case .printDialog(let step):
            var result: UInt32?
            withGuestMemory(read: read, write: write) { result = $0.continuePrintDialog(step, answer: answer) }
            return result
        case .dialogFilter(let window, let itemHit):
            withGuestMemory(read: read, write: write) {
                $0.continueDialogFilter(window: window, itemHit: itemHit, answer: answer)
            }
            return 0
        case .userItems(let rest, let window, let itemHit):
            withGuestMemory(read: read, write: write) { $0.continueUserItems(rest: rest, window: window, itemHit: itemHit) }
            return 0
        default:
            break
        }
        if case .controlAction(let tracking) = completion {
            var result: UInt32?
            withGuestMemory(read: read, write: write) { result = $0.continueTracking(tracking) }
            return result
        }
        guard case .appleEvent(let records, let replyDestination) = completion else { return nil }
        withGuestMemory(read: read, write: write) { runtime in
            // A sender that asked for the reply gets the record the handler filled, and owns it from here.
            var lent = [records, records + 8]
            if let replyDestination {
                if let reply = read(records + 8, 8), write(replyDestination, reply) {
                    lent = [records]
                } else {
                    runtime.guestMemoryFault = ToolboxMemoryFault(address: replyDestination, write: true)
                }
            }
            for address in lent {
                do { try runtime.appleEventDescriptors.dispose(at: address, heap: &runtime.heap, read: read, write: write) }
                catch let fault as ToolboxMemoryFault { runtime.guestMemoryFault = fault }
                catch { /* A guest may already have disposed a borrowed descriptor. */ }
            }
            runtime.heap.disposePointer(records)
        }
        return nil
    }

    /// Lends Graphite's heap the guest memory closures for the length of `body`, outside a dispatch.
    private mutating func withGuestMemory(read: (UInt32, Int) -> [UInt8]?, write: (UInt32, [UInt8]) -> Bool,
                                          _ body: (inout ToolboxRuntime) -> Void) {
        withoutActuallyEscaping(read) { read in
            withoutActuallyEscaping(write) { write in
                let outer = (heap.memory.reader, heap.memory.writer)
                heap.memory.reader = read
                heap.memory.writer = write
                defer { (heap.memory.reader, heap.memory.writer) = outer }
                body(&self)
            }
        }
    }

    /// Lends an event and its reply to the guest's handler for it, which the runner calls next.
    private mutating func callAppleEventHandler(_ event: Descriptor, reply: Descriptor, replyDestination: UInt32? = nil,
                                                write: (UInt32, [UInt8]) -> Bool,
                                                read: (UInt32, Int) -> [UInt8]?) throws {
        guard let handler = appleEventHandlers.handler(for: try AppleEvent(event.fromBigEndian())) else {
            throw MacError.eventNotHandled
        }
        let records = heap.newPointer(size: 16, clear: true)
        if let fault = heap.memoryFault { throw fault }
        guard records != 0 else { throw MacError(Int32(heap.lastError)) }
        do {
            try appleEventDescriptors.store(event, at: records, heap: &heap, write: write)
            do {
                try appleEventDescriptors.store(reply, at: records + 8, heap: &heap, write: write)
            } catch {
                try? appleEventDescriptors.dispose(at: records, heap: &heap, read: read, write: write)
                throw error
            }
        } catch { heap.disposePointer(records); throw error }
        callbacks.append(.appleEvent(records: records, replyDestination: replyDestination))
        pendingAppleEventCallback = GuestPPCInvocation(vector: UInt32(handler.procedure),
            arguments: [records, records + 8, UInt32(handler.referenceConstant)],
            procInfo: GuestRoutineDescriptor.appleEventHandlerProcInfo)
    }

    /// CreateObjSpecifier(desiredClass, theContainer, keyForm, keyData, disposeInputs, objSpecifier). Disposing
    /// of the inputs isn't served: Mac OS 9.2.2 was only seen to dispose of the key data.
    private mutating func createObjectSpecifier(frame: inout MORAInvocationFrame,
                                                read: ((UInt32, Int) -> [UInt8]?)?,
                                                write: ((UInt32, [UInt8]) -> Bool)?) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(6)) }
        guard let read, let write, a[4] & 0xFF == 0 else { return false }
        heap.memory.clearFault()
        do {
            let specifier = Descriptor.objectSpecifier(
                desiredClass: FourCharCode(a[0]),
                container: try appleEventDescriptors.load(at: a[1], heap: &heap, read: read),
                keyForm: FourCharCode(a[2]),
                keyData: try appleEventDescriptors.load(at: a[3], heap: &heap, read: read))
            try appleEventDescriptors.store(specifier, at: a[5], heap: &heap, write: write)
            frame.returnGPR = 0
        } catch let fault as ToolboxMemoryFault {
            guestMemoryFault = fault
            return false
        } catch let error as MacError {
            frame.returnGPR = UInt32(bitPattern: error.code)
        } catch {
            return false
        }
        return true
    }

    private mutating func dispatchAppleEvent(_ name: String, frame: inout MORAInvocationFrame,
        read: (UInt32, Int) -> [UInt8]?, write: (UInt32, [UInt8]) -> Bool) throws {
        typealias Coding = GuestAppleEventDescriptors
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self)) }
        frame.returnGPR = 0
        switch name {
        case "GetNextEvent", "EventAvail", "WaitNextEvent", "OSEventAvail":
            if menuManager?.needsDraw == true { menuManager?.draw(fonts: initializeFonts()) }
            publishMenus()
            deliverMenuChoice()
            // WaitNextEvent's mouse region reports nothing.
            let mask = UInt16(truncatingIfNeeded: a[0])
            // OSEventAvail sees only the Operating System's queue.
            let isQueueOnly = name == "OSEventAvail"
            let launch = !isQueueOnly && launchEventAvailable && mask & 0x0400 != 0
            // activateEvt and updateEvt, whose message is the window. Activation is told before drawing.
            let activation = !isQueueOnly && !launch && mask & 0x0100 != 0
                ? windows?.activateEvent(removing: name != "EventAvail") : nil
            // Mouse and key events come before drawing.
            let queued = !launch && activation == nil
                ? events.next(mask: mask & ~0x0400, remove: name != "EventAvail" && !isQueueOnly) : nil
            let update = !isQueueOnly && !launch && activation == nil && queued == nil && mask & 0x0040 != 0
                ? windows?.windowNeedingUpdate : nil
            let where_ = GuestPortCodec.bytes(input.mouse)
            func half(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(truncatingIfNeeded: value)] }
            let record: [UInt8]
            if launch {
                record = [0, 23] + Coding.word(AppleEvent.Core.eventClass.rawValue) + Coding.word(ticks())
                    + Coding.word(AppleEvent.Core.openApplication.rawValue) + [0, 0]
            } else if let activation {
                // modifiers' activeFlag says which way.
                record = [0, 8] + Coding.word(activation.window) + Coding.word(ticks()) + where_
                    + half(eventModifiers | (activation.isActive ? 1 : 0))
            } else if let queued {
                record = half(queued.what) + Coding.word(queued.message) + Coding.word(queued.when)
                    + GuestPortCodec.bytes(queued.where_) + half(queued.modifiers)
            } else if let update {
                record = [0, 6] + Coding.word(update) + Coding.word(ticks()) + where_ + half(eventModifiers)
            } else {
                record = [0, 0] + Coding.word(0) + Coding.word(ticks()) + where_ + half(eventModifiers)
            }
            try Coding.write(a[1], bytes: record, using: write)
            if launch, name != "EventAvail" {
                launchEventAvailable = false
                deliveredAppleEventRecord = record
            }
            let hasEvent = launch || activation != nil || queued != nil || update != nil
            frame.returnGPR = hasEvent ? 1 : 0
            // With nothing to report, WaitNextEvent gives the time away.
            if name == "WaitNextEvent", !hasEvent { idle(a[2]) }
        case "AECreateDesc":
            try Coding.write(a[3], bytes: Coding.word(DescriptorType.null.rawValue) + Coding.word(0), using: write)
            guard Int32(bitPattern: a[2]) >= 0 else { throw MacError.parameter }
            // Structured descriptors require their specific creation APIs.
            let type = FourCharCode(a[0])
            guard type != DescriptorType.appleEvent, type != DescriptorType.list,
                  type != DescriptorType.record else { throw MacError.unimplemented }
            let bytes = a[2] == 0 || type == DescriptorType.null ? []
                : try Coding.read(a[1], count: Int(a[2]), using: read)
            try appleEventDescriptors.store(Descriptor(type: type, bytes: bytes), at: a[3], heap: &heap, write: write)
        case "AECoerceDesc", "AECoercePtr":
            // AECoerceDesc(theAEDesc, toType, result) and AECoercePtr(typeCode, dataPtr, dataSize, toType, result).
            // A failed coercion leaves a null descriptor.
            let isPointer = name == "AECoercePtr"
            let result = a[isPointer ? 4 : 2]
            let source: Descriptor
            if isPointer {
                guard Int32(bitPattern: a[2]) >= 0 else { throw MacError.parameter }
                source = Descriptor(type: FourCharCode(a[0]),
                                    bytes: a[2] == 0 ? [] : try Coding.read(a[1], count: Int(a[2]), using: read))
            } else {
                source = try appleEventDescriptors.load(at: a[0], heap: &heap, read: read)
            }
            // The source may be the result too, so it was read first.
            try Coding.write(result, bytes: Coding.word(DescriptorType.null.rawValue) + Coding.word(0), using: write)
            let coerced = try appleEventHandlers.coerce(source.fromBigEndian(), to: FourCharCode(a[isPointer ? 3 : 1]))
            try appleEventDescriptors.store(coerced.toBigEndian(), at: result, heap: &heap, write: write)
        case "AECreateList":
            try Coding.write(a[3], bytes: Coding.word(DescriptorType.null.rawValue) + Coding.word(0), using: write)
            guard Int32(bitPattern: a[1]) >= 0 else { throw MacError.parameter }
            guard a[1] == 0 else { throw MacError.unimplemented } // Factored arrays require a separate bridge.
            let value = UInt8(truncatingIfNeeded: a[2]) == 0 ? Descriptor.list() : Descriptor.record()
            try appleEventDescriptors.store(value, at: a[3], heap: &heap, write: write)
        case "AECountItems":
            let value = try appleEventDescriptors.load(at: a[0], heap: &heap, read: read)
            // An object specifier isn't counted, though its data is a record's items.
            guard value.type != DescriptorType.objectSpecifier else { throw MacError.notDescriptor }
            // An Apple event is a record too; its parameters are what is counted.
            guard value.isList || value.isRecord || value.isAppleEvent else { throw MacError.wrongDataType }
            try Coding.write(a[1], bytes: Coding.word(UInt32(value.count)), using: write)
        case "AEPutDesc", "AEPutPtr", "AEDeleteItem":
            var value = try appleEventDescriptors.load(at: a[0], heap: &heap, read: read)
            guard value.isList else { throw MacError.wrongDataType }
            let index = Int(Int32(bitPattern: a[1]))
            if name == "AEDeleteItem" { try value.removeItem(at: index) }
            else {
                let item: Descriptor
                if name == "AEPutDesc" {
                    item = try appleEventDescriptors.load(at: a[2], heap: &heap, read: read)
                } else {
                    guard Int32(bitPattern: a[4]) >= 0 else { throw MacError.parameter }
                    let type = FourCharCode(a[2])
                    guard type != DescriptorType.list, type != DescriptorType.record,
                          type != DescriptorType.appleEvent else { throw MacError.unimplemented }
                    let bytes = a[4] == 0 || type == DescriptorType.null ? []
                        : try Coding.read(a[3], count: Int(a[4]), using: read)
                    item = Descriptor(type: type, bytes: bytes)
                }
                try value.put(item, at: index)
            }
            try appleEventDescriptors.update(value, at: a[0], heap: &heap, read: read, write: write)
        case "AEGetNthDesc":
            let value = try appleEventDescriptors.load(at: a[0], heap: &heap, read: read)
            guard value.isList || value.isRecord else { throw MacError.wrongDataType }
            let item = try value.item(at: Int(Int32(bitPattern: a[1])))
            guard a[2] == DescriptorType.wildCard.rawValue || a[2] == item.descriptor.type.rawValue else {
                throw MacError.coercionFailed
            }
            if a[3] != 0 { try Coding.write(a[3], bytes: Coding.word(item.keyword.rawValue), using: write) }
            try appleEventDescriptors.store(item.descriptor, at: a[4], heap: &heap, write: write)
        case "AEGetNthPtr":
            // AEGetNthPtr(list, index, desiredType, keyword, typeCode, dataPtr, maximumSize, actualSize).
            let value = try appleEventDescriptors.load(at: a[0], heap: &heap, read: read)
            guard value.isList || value.isRecord else { throw MacError.wrongDataType }
            let item = try value.item(at: Int(Int32(bitPattern: a[1])))
            var descriptor = item.descriptor
            if a[2] != DescriptorType.wildCard.rawValue, a[2] != descriptor.type.rawValue {
                descriptor = try appleEventHandlers.coerce(descriptor.fromBigEndian(), to: FourCharCode(a[2])).toBigEndian()
            }
            guard Int32(bitPattern: a[6]) >= 0 else { throw MacError.parameter }
            if a[3] != 0 { try Coding.write(a[3], bytes: Coding.word(item.keyword.rawValue), using: write) }
            try Coding.write(a[4], bytes: Coding.word(descriptor.type.rawValue), using: write)
            try Coding.write(a[7], bytes: Coding.word(UInt32(descriptor.bytes.count)), using: write)
            let bytes = Array(descriptor.bytes.prefix(Int(a[6])))
            if !bytes.isEmpty { try Coding.write(a[5], bytes: bytes, using: write) }
        case "AEDuplicateDesc":
            let value = try appleEventDescriptors.load(at: a[0], heap: &heap, read: read)
            try appleEventDescriptors.store(value, at: a[1], heap: &heap, write: write)
        case "AEDisposeDesc":
            try appleEventDescriptors.dispose(at: a[0], heap: &heap, read: read, write: write)
        case "AEGetDescData", "AEGetDescDataSize":
            let value = try appleEventDescriptors.load(at: a[0], heap: &heap, read: read)
            guard !value.isAppleEvent, !value.isList, !value.isKeyed else { throw MacError.unimplemented }
            if name == "AEGetDescDataSize" { frame.returnGPR = UInt32(value.bytes.count) }
            else {
                guard Int32(bitPattern: a[2]) >= 0 else { throw MacError.parameter }
                let bytes = Array(value.bytes.prefix(Int(a[2])))
                if !bytes.isEmpty { try Coding.write(a[1], bytes: bytes, using: write) }
            }
        case "AECreateAppleEvent":
            let target = try appleEventDescriptors.load(at: a[2], heap: &heap, read: read)
            // Graphite makes the attributes in host order; the target is the guest's bytes already.
            var event = AppleEvent(eventClass: FourCharCode(a[0]), eventID: FourCharCode(a[1]),
                                   returnID: Int16(truncatingIfNeeded: a[3]), transactionID: Int32(bitPattern: a[4]))
                .descriptor.toBigEndian()
            if !target.isNull { event.setAttribute(AppleEvent.Attribute.address, target) }
            try appleEventDescriptors.store(event, at: a[5], heap: &heap, write: write)
        case "AEGetAttributeDesc", "AEGetParamDesc", "AEGetAttributePtr", "AEGetParamPtr":
            let value = try appleEventDescriptors.load(at: a[0], heap: &heap, read: read)
            let attribute = name.hasPrefix("AEGetAttribute")
            // A result that isn't found is left a null descriptor.
            if name.hasSuffix("Desc") {
                try Coding.write(a[3], bytes: Coding.word(DescriptorType.null.rawValue) + Coding.word(0), using: write)
            }
            guard value.isAppleEvent else { throw MacError.notAppleEvent }
            guard var item = attribute ? value.attribute(FourCharCode(a[1])) : value[FourCharCode(a[1])] else {
                throw MacError.descriptorNotFound
            }
            if a[2] != DescriptorType.wildCard.rawValue, a[2] != item.type.rawValue {
                if a[2] == DescriptorType.list.rawValue {
                    // Anything asked for as a list is a list of itself, as an 'odoc' event's one file is.
                    var list = Descriptor.list()
                    try list.put(item, at: 0)
                    item = list
                } else {
                    // What the standard coercions and the program's own can make of it.
                    item = try appleEventHandlers.coerce(item.fromBigEndian(), to: FourCharCode(a[2])).toBigEndian()
                }
            }
            if name.hasSuffix("Ptr") {
                guard Int32(bitPattern: a[5]) >= 0 else { throw MacError.parameter }
                try Coding.write(a[3], bytes: Coding.word(item.type.rawValue), using: write)
                try Coding.write(a[6], bytes: Coding.word(UInt32(item.bytes.count)), using: write)
                let bytes = Array(item.bytes.prefix(Int(a[5])))
                if !bytes.isEmpty { try Coding.write(a[4], bytes: bytes, using: write) }
            } else {
                try appleEventDescriptors.store(item, at: a[3], heap: &heap, write: write)
            }
        case "AEPutParamPtr", "AEPutParamDesc", "AESizeOfParam", "AEDeleteParam", "AEPutAttributeDesc",
             "AEPutAttributePtr":
            var value = try appleEventDescriptors.load(at: a[0], heap: &heap, read: read)
            let keyword = FourCharCode(a[1])
            switch name {
            case "AEDeleteParam":
                try value.deleteParameter(keyword)
                try appleEventDescriptors.update(value, at: a[0], heap: &heap, read: read, write: write)
            case "AESizeOfParam":
                guard let item = value[keyword] else { _ = try value.sizeOfParameter(keyword); break }
                if a[2] != 0 { try Coding.write(a[2], bytes: Coding.word(item.type.rawValue), using: write) }
                if a[3] != 0 { try Coding.write(a[3], bytes: Coding.word(UInt32(item.bytes.count)), using: write) }
            default:
                let item: Descriptor
                if name == "AEPutParamDesc" || name == "AEPutAttributeDesc" {
                    item = try appleEventDescriptors.load(at: a[2], heap: &heap, read: read)
                } else {
                    guard Int32(bitPattern: a[4]) >= 0 else { throw MacError.parameter }
                    let type = FourCharCode(a[2])
                    guard type != DescriptorType.list, type != DescriptorType.record,
                          type != DescriptorType.appleEvent else { throw MacError.unimplemented }
                    let bytes = a[4] == 0 || type == DescriptorType.null ? []
                        : try Coding.read(a[3], count: Int(a[4]), using: read)
                    item = Descriptor(type: type, bytes: bytes)
                }
                if name == "AEPutAttributeDesc" || name == "AEPutAttributePtr" {
                    // Only an Apple event has attributes.
                    guard value.isAppleEvent else { throw MacError.notAppleEvent }
                    value.setAttribute(keyword, item)
                } else {
                    try value.putParameter(keyword, item)
                }
                try appleEventDescriptors.update(value, at: a[0], heap: &heap, read: read, write: write)
            }
        case "AEProcessAppleEvent":
            guard !callbacks.contains(where: \.isAppleEvent) else { throw MacError.unimplemented }
            let record = try Coding.read(a[0], count: 16, using: read)
            guard record == deliveredAppleEventRecord else { throw MacError.eventNotHandled }
            deliveredAppleEventRecord = nil
            let opening = AppleEvent(eventClass: AppleEvent.Core.eventClass, eventID: AppleEvent.Core.openApplication)
            var event = opening.descriptor.toBigEndian()
            // keyEventSourceAttr: kAELocalProcess, as when the Finder launches a program.
            event.setAttribute(AppleEvent.Attribute.source, Descriptor(type: DescriptorType.sInt16, bytes: [0, 3]))
            try callAppleEventHandler(event, reply: AppleEvent.reply(to: opening).descriptor.toBigEndian(),
                                      write: write, read: read)
        case "AESend":
            // AESend(event, reply, sendMode, priority, timeout, idleProc, filterProc). Only an event a program
            // sends itself is delivered, and its handler is called at once.
            var event = try appleEventDescriptors.load(at: a[0], heap: &heap, read: read)
            guard event.isAppleEvent else { throw MacError.notAppleEvent }
            guard let address = event.attribute(AppleEvent.Attribute.address), address.type == DescriptorType.processSerialNumber,
                  address.bytes == [0, 0, 0, 0, 0, 0, 0, 2]
                    || address.bytes == Coding.word(processes.currentProcess().high)
                        + Coding.word(processes.currentProcess().low) else { throw MacError.unimplemented }
            // keyEventSourceAttr: kAEDirectCall.
            event.setAttribute(AppleEvent.Attribute.source, Descriptor(type: DescriptorType.sInt16, bytes: [0, 1]))
            // kAEQueueReply and kAEWaitReply ask for a reply; the handler of another event gets a null one.
            let wantsReply = a[2] & 3 >= 2
            try Coding.write(a[1], bytes: Coding.word(DescriptorType.null.rawValue) + Coding.word(0), using: write)
            let sent = try AppleEvent(event.fromBigEndian())
            try callAppleEventHandler(event, reply: wantsReply ? AppleEvent.reply(to: sent).descriptor.toBigEndian() : .null,
                                      replyDestination: wantsReply ? a[1] : nil, write: write, read: read)
        default: throw MacError.unimplemented
        }
    }
}

// MARK: Read-only File Manager
extension ToolboxRuntime {
    /// A QHdr and one VCB for each mounted volume, from what Graphite's File Manager reports of it: the
    /// fields up to vcbVRefNum, the rest zero. They are made once, so later changes to a volume don't show.
    private mutating func makeVolumeQueue(write: (UInt32, [UInt8]) -> Bool) throws -> UInt32 {
        typealias Coding = GuestAppleEventDescriptors
        let vcbByteCount: Int32 = 178
        func short(_ value: some BinaryInteger) -> [UInt8] { GuestPortCodec.bytes(UInt16(truncatingIfNeeded: value)) }
        func allocate(_ size: Int32) throws -> UInt32 {
            let address = heap.newPointer(size: size, clear: true)
            if let fault = heap.memoryFault { throw fault }
            guard address != 0 else { throw MacError(Int32(heap.lastError)) }
            return address
        }
        var blocks: [UInt32] = []
        for index in 1 ... Int16.max {
            var param = HVolumeParam()
            param.volumeIndex = index
            let outcome = fileManager.files.volumeInformation(param, name: nil)
            guard outcome.param.result == 0 else { break }
            let volume = outcome.param
            let block = try allocate(vcbByteCount)
            let name = Array((outcome.name?.lengthPrefixed ?? [0]).prefix(28))
            // qType (fsQType), vcbFlags, vcbSigWord, then the HFS master directory block's fields.
            var fields = short(5) + short(0) + short(volume.signature)
            fields += Coding.word(volume.creationDate) + Coding.word(volume.modificationDate)
            fields += short(volume.attributes) + short(volume.rootFileCount) + short(volume.bitmapBlock)
            fields += short(volume.allocationPointer) + short(volume.allocationBlocks)
            fields += Coding.word(volume.allocationBlockSize) + Coding.word(volume.clumpSize)
            fields += short(volume.firstAllocationBlock) + Coding.word(volume.nextCatalogID) + short(volume.freeBlocks)
            try Coding.write(block + 4, bytes: fields, using: write)
            try Coding.write(block + 44, bytes: name, using: write)
            try Coding.write(block + 72, bytes: short(volume.driveNumber) + short(volume.driverReference)
                + short(volume.fileSystemID) + short(volume.volume), using: write)
            if let previous = blocks.last { try Coding.write(previous, bytes: Coding.word(block), using: write) }
            blocks.append(block)
        }
        let header = try allocate(10)
        try Coding.write(header + 2, bytes: Coding.word(blocks.first ?? 0) + Coding.word(blocks.last ?? 0), using: write)
        return header
    }

    private mutating func dispatchFileManager(_ name: String, frame: inout MORAInvocationFrame,
        read: (UInt32, Int) -> [UInt8]?, write: (UInt32, [UInt8]) -> Bool) throws {
        typealias Coding = GuestAppleEventDescriptors
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self)) }
        let reference = Int16(truncatingIfNeeded: a[0])
        frame.returnGPR = 0
        switch name {
        case "PBReadSync", "PBRead":
            // Graphite's File Manager does the read; the fork's mark moves only if every write to the
            // guest succeeds.
            let param = try IOParamGuestCodec.decode(Coding.read(a[0], count: IOParamGuestCodec.byteCount, using: read))
            let mark = try? fileManager.position(param.reference)
            let outcome = try fileManager.read(param, copy: { bytes in
                if !bytes.isEmpty { try Coding.write(param.buffer, bytes: bytes, using: write) }
            })
            do {
                for field in outcome.resultFields { try Coding.write(a[0] + UInt32(field.offset), bytes: field.bytes, using: write) }
            } catch {
                if let mark { fileManager.restoreMark(param.reference, to: mark) }
                throw error
            }
            frame.returnGPR = UInt32(bitPattern: outcome.result.code)
        case "PBHGetVInfoSync", "PBGetVInfoSync":
            // Graphite's File Manager decides which volume the call names and what it reports; the volume's
            // description goes back through the record, and its name through ioNamePtr.
            let param = try HVolumeParamGuestCodec.decode(Coding.read(a[0], count: HVolumeParamGuestCodec.byteCount, using: read))
            var name: PascalString?
            if param.volumeIndex < 0, param.namePointer != 0 {
                let length = try Coding.read(param.namePointer, count: 1, using: read)[0]
                name = PascalString(bytes: try Coding.read(param.namePointer, count: Int(length) + 1, using: read).dropFirst())
            }
            let outcome = fileManager.files.volumeInformation(param, name: name)
            for field in try HVolumeParamGuestCodec.results(outcome.param) {
                try Coding.write(a[0] + UInt32(field.offset), bytes: field.bytes, using: write)
            }
            if let found = outcome.name, param.namePointer != 0 {
                try Coding.write(param.namePointer, bytes: found.lengthPrefixed, using: write)
            }
            frame.returnGPR = UInt32(bitPattern: outcome.result.code)
        case "GetVCBQHdr":
            // The File Manager's queue of mounted volumes: a QHdr whose VCBs a program walks itself.
            if volumeQueue == 0 { volumeQueue = try makeVolumeQueue(write: write) }
            frame.returnGPR = volumeQueue
        case "PBDTGetPath", "PBDTGetAPPLSync", "PBDTGetIconSync", "PBDTGetIconInfoSync", "PBDTGetCommentSync":
            // A DTPBRec: ioResult (16), ioVRefNum (22) and ioDTRefNum (24). Graphite gives each volume a
            // reference number and an empty desktop database, so the lookups find nothing.
            let block = try Coding.read(a[0], count: 26, using: read)
            func short(_ offset: Int) -> Int16 { Int16(bitPattern: UInt16(block[offset]) << 8 | UInt16(block[offset + 1])) }
            var result = MacError.success
            if name == "PBDTGetPath" {
                let outcome = fileManager.desktop.path(volume: short(22))
                result = outcome.result
                if let number = outcome.referenceNumber {
                    try Coding.write(a[0] + 24, bytes: [UInt8(UInt16(bitPattern: number) >> 8), UInt8(truncatingIfNeeded: number)], using: write)
                }
            } else {
                result = fileManager.desktop.lookup(referenceNumber: short(24))
            }
            let code = Int16(truncatingIfNeeded: result.code)
            try Coding.write(a[0] + 16, bytes: [UInt8(UInt16(bitPattern: code) >> 8), UInt8(truncatingIfNeeded: code)], using: write)
            frame.returnGPR = UInt32(bitPattern: result.code)
        case "PBHGetVolParmsSync":
            // ioVRefNum (22), ioBuffer (32) and ioReqCount (36); Graphite says what goes into the buffer and
            // ioActCount (40), and for a volume that isn't there leaves both alone.
            let block = try Coding.read(a[0], count: 44, using: read)
            func word(_ offset: Int) -> UInt32 { Coding.word(Array(block[offset ..< offset + 4])) }
            let volume = Int16(bitPattern: UInt16(block[22]) << 8 | UInt16(block[23]))
            let outcome = fileManager.files.volumeParameters(volume: volume, requestCount: Int32(bitPattern: word(36)))
            if let actual = outcome.actualCount {
                if !outcome.buffer.isEmpty { try Coding.write(word(32), bytes: outcome.buffer, using: write) }
                try Coding.write(a[0] + 40, bytes: Coding.word(UInt32(bitPattern: actual)), using: write)
            }
            let code = Int16(truncatingIfNeeded: outcome.result.code)
            try Coding.write(a[0] + 16, bytes: [UInt8(UInt16(bitPattern: code) >> 8), UInt8(truncatingIfNeeded: code)], using: write)
            frame.returnGPR = UInt32(bitPattern: outcome.result.code)
        case "PBGetCatInfoSync", "PBGetCatInfo":
            // Graphite's File Manager decides which item the call names and what it reports; the guest's
            // record is written back whole, and the item's name through ioNamePtr when a position was asked for.
            var param = try CatalogInfoParam(bytes: Coding.read(a[0], count: CatalogInfoParam.byteCount, using: read))
            var name: PascalString?
            if param.directoryIndex == 0, param.namePointer != 0 {
                let length = try Coding.read(param.namePointer, count: 1, using: read)[0]
                name = PascalString(bytes: try Coding.read(param.namePointer, count: Int(length) + 1, using: read).dropFirst())
            }
            let outcome = fileManager.catalogInfo(param, name: name)
            try Coding.write(a[0], bytes: outcome.param.bytes, using: write)
            if let found = outcome.name, param.namePointer != 0 {
                try Coding.write(param.namePointer, bytes: found.lengthPrefixed, using: write)
            }
            frame.returnGPR = UInt32(bitPattern: outcome.result.code)
        case "PBDirCreateSync", "PBHCreateSync", "PBCreateSync", "PBDeleteSync", "PBHDeleteSync":
            // The parameter block's ioNamePtr (18), ioVRefNum (22) and ioDirID (48) name the item; the result
            // goes to ioResult (16), and a folder made gives its ID in ioDirID.
            let block = try Coding.read(a[0], count: 52, using: read)
            func word(_ offset: Int) -> UInt32 { Coding.word(Array(block[offset ..< offset + 4])) }
            let namePointer = word(18)
            let volume = Int16(bitPattern: UInt16(block[22]) << 8 | UInt16(block[23]))
            let directory = name == "PBCreateSync" || name == "PBDeleteSync" ? 0 : word(48)
            var item = PascalString(bytes: [])
            if namePointer != 0 {
                let length = try Coding.read(namePointer, count: 1, using: read)[0]
                item = PascalString(bytes: try Coding.read(namePointer, count: Int(length) + 1, using: read).dropFirst())
            }
            var error = MacError.success
            do {
                let kind: GuestFileManager.Change = name == "PBDirCreateSync" ? .createDirectory
                    : name.hasSuffix("CreateSync") ? .createFile : .delete
                if let made = try fileManager.change(kind, volume: volume, directory: directory, name: item) {
                    try Coding.write(a[0] + 48, bytes: Coding.word(made), using: write)
                }
            } catch let thrown as MacError { error = thrown }
            let code = Int16(truncatingIfNeeded: error.code)
            try Coding.write(a[0] + 16, bytes: [UInt8(UInt16(bitPattern: code) >> 8), UInt8(truncatingIfNeeded: code)], using: write)
            frame.returnGPR = UInt32(bitPattern: error.code)
        case "FSpCreate", "FSpDirCreate", "FSpDelete", "FSpRename", "FSpCatMove", "FSpSetFLock", "FSpRstFLock":
            // The spec's volume is the catalog, which refuses writes, or the scratch volume, where Graphite's
            // File Manager gives the results Mac OS 9.2.2 does.
            let spec = try GuestFileManager.spec(Coding.read(a[0], count: 70, using: read))
            guard spec.volume == GuestFileManager.scratchVolume else { throw MacError.writeProtected }
            let routed = try fileManager.route(spec, allowingPath: name == "FSpCreate" || name == "FSpDirCreate")
            switch name {
            case "FSpCreate":
                try fileManager.files.createFile(routed, creator: FourCharCode(a[1]), type: FourCharCode(a[2]))
            case "FSpDirCreate":
                let made = try fileManager.files.createDirectory(routed)
                try Coding.write(a[2], bytes: Coding.word(fileManager.unrouted(made.rawValue)), using: write)
            case "FSpDelete": try fileManager.files.delete(routed)
            case "FSpRename":
                let length = try Coding.read(a[1], count: 1, using: read)[0]
                let new = PascalString(bytes: try Coding.read(a[1], count: Int(length) + 1, using: read).dropFirst())
                // A colon in a new name is renameErr from Graphite; "." and ".." are never names.
                guard new.bytes != [0x2E], new.bytes != [0x2E, 0x2E], !new.bytes.contains(0) else { throw MacError.fileNotFound }
                try fileManager.files.rename(routed, to: new)
            case "FSpCatMove":
                let target = try GuestFileManager.spec(Coding.read(a[1], count: 70, using: read))
                guard target.volume == GuestFileManager.scratchVolume else { throw MacError.fileNotFound }
                try fileManager.files.catMove(routed, into: fileManager.route(target))
            case "FSpSetFLock": try fileManager.files.lock(routed)
            default: try fileManager.files.unlock(routed)
            }
        case "FSpGetFInfo":
            let spec = try GuestFileManager.spec(Coding.read(a[0], count: 70, using: read))
            try Coding.write(a[1], bytes: fileManager.finderInfo(spec), using: write)
        case "FSpOpenDF", "FSpOpenRF":
            let spec = try GuestFileManager.spec(Coding.read(a[0], count: 70, using: read))
            let reference = try fileManager.open(spec, permission: Int8(truncatingIfNeeded: a[1]), resource: name == "FSpOpenRF")
            let bits = UInt16(bitPattern: reference)
            do { try Coding.write(a[2], bytes: [UInt8(bits >> 8), UInt8(truncatingIfNeeded: bits)], using: write) }
            catch { try? fileManager.close(reference); throw error }
        case "Create", "FSOpen":
            // The classic calls, by name: Create(name, vRefNum, creator, type) and FSOpen(name, vRefNum,
            // refNum). Here the default volume, 0, is the scratch volume's root, where a program can write.
            let length = try Coding.read(a[0], count: 1, using: read)[0]
            let item = PascalString(bytes: Array(try Coding.read(a[0], count: Int(length) + 1, using: read).dropFirst()))
            let volume = Int16(truncatingIfNeeded: a[1])
            let spec = FileSpec(volume: volume == 0 ? GuestFileManager.scratchVolume : volume, parent: DirectoryID(2), name: item)
            let routed = try fileManager.route(spec, allowingPath: false)
            if name == "Create" {
                try fileManager.files.createFile(routed, creator: FourCharCode(a[2]), type: FourCharCode(a[3]))
            } else {
                let opened = try fileManager.files.open(routed, fork: .data, permission: ForkPermission(0)).reference
                let bits = UInt16(bitPattern: opened)
                try Coding.write(a[2], bytes: [UInt8(bits >> 8), UInt8(truncatingIfNeeded: bits)], using: write)
            }
        case "FSClose": try fileManager.close(reference)
        case "GetEOF", "GetFPos":
            let value = try name == "GetEOF" ? fileManager.size(reference) : fileManager.position(reference)
            try Coding.write(a[1], bytes: Coding.word(value), using: write)
        case "SetFPos":
            try fileManager.seek(reference, mode: UInt16(truncatingIfNeeded: a[1]), offset: Int32(bitPattern: a[2]))
        case "FSRead":
            let count = Int32(bitPattern: Coding.word(try Coding.read(a[1], count: 4, using: read)))
            let eof = try fileManager.read(reference, count: count, output: { bytes in
                if !bytes.isEmpty { try Coding.write(a[2], bytes: bytes, using: write) }
                try Coding.write(a[1], bytes: Coding.word(UInt32(bytes.count)), using: write)
            })
            if eof { frame.returnGPR = UInt32(bitPattern: MacError.endOfFile.code) }
        case "DirCreate":
            // DirCreate(vRefNum, parentDirID, directoryName, createdDirID).
            let length = try Coding.read(a[2], count: 1, using: read)[0]
            let item = PascalString(bytes: Array(try Coding.read(a[2], count: Int(length) + 1, using: read).dropFirst()))
            let routed = try fileManager.route(volume: reference, directory: a[1], name: item)
            guard routed.volume == GuestFileManager.scratchVolume else { throw MacError.writeProtected }
            let (spec, _) = try fileManager.files.makeSpec(volume: routed.volume,
                                                           directory: Int32(bitPattern: routed.directory), name: item)
            let made = try fileManager.files.createDirectory(spec)
            try Coding.write(a[3], bytes: Coding.word(fileManager.unrouted(made.rawValue)), using: write)
        case "ResolveAlias":
            // ResolveAlias(fromFile, alias, target, wasChanged): a classic alias record, found again by name among
            // the program's own files.
            let size = Int(max(0, heap.handleSize(a[1])))
            let data = try Coding.read(a[1], count: 4, using: read).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let alias = try ClassicAlias(record: try Coding.read(data, count: size, using: read))
            let from = a[0] == 0 ? nil : try GuestFileManager.spec(try Coding.read(a[0], count: FileSpecGuestCodec.byteCount, using: read))
            let found = try alias.resolve(from: from, in: fileManager.catalog)
            try Coding.write(a[2], bytes: GuestFileManager.bytes(found), using: write)
            try Coding.write(a[3], bytes: [0], using: write)
        case "FSMakeFSSpec":
            // FSMakeFSSpec(vRefNum, dirID, fileName, spec): the spec is made even for a file that isn't there.
            let length = try Coding.read(a[2], count: 1, using: read)[0]
            let item = PascalString(bytes: Array(try Coding.read(a[2], count: Int(length) + 1, using: read).dropFirst()))
            let target = try fileManager.walk(volume: reference, directory: a[1], path: item)
            let routed = try fileManager.route(volume: reference, directory: target.directory, name: target.name)
            let (spec, exists) = routed.volume == GuestFileManager.scratchVolume
                ? try fileManager.files.makeSpec(volume: routed.volume, directory: Int32(bitPattern: routed.directory), name: target.name)
                : try fileManager.catalog.makeSpec(volume: routed.volume, directory: DirectoryID(routed.directory), name: target.name)
            try Coding.write(a[3], bytes: GuestFileManager.bytes(fileManager.unrouted(spec)), using: write)
            if !exists { throw MacError.fileNotFound }
        default: throw MacError.unimplemented
        }
    }
}

extension ToolboxRuntime {
    /// Where the program's own files are, until the run ends.
    var scratchFolder: String { fileManager.sandbox.root }
}
