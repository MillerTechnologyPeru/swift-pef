import CMORA
import Graphite

/// The Printing Manager with a printer that prints to files: each page a program draws becomes a 'PICT'
/// file, "Printed Page 1" and on, at the root of the volume the program can write. The page is 7.5 by 10
/// inches at 72 dots an inch, on US Letter paper. The style and job dialogs aren't shown: they answer
/// as if confirmed, for every page and one copy.
struct GuestPrinting {
    /// PrError's answer.
    var error: Int16 = 0
    /// The printing port of the document that is open, and whether its record is the program's own.
    var port: UInt32 = 0
    var ownsPort = false
    /// The pages printed since the program began, which number the files.
    var pageCount = 0
    /// A routine of one instruction that returns, which a print dialog's item procedure starts as.
    var idleRoutine: UInt32 = 0

    static let page = Rect(top: 0, left: 0, bottom: 730, right: 552)
    static let paper = Rect(top: -31, left: -30, bottom: 761, right: 582)

    /// A TPrint record's 120 bytes: the version, the page and paper rectangles at 72 dots an inch, and a job
    /// of every page, once, drawn straight to the printer.
    static var defaultRecord: [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 120)
        func put(_ value: Int16, at offset: Int) {
            bytes.replaceSubrange(offset ..< offset + 2, with: GuestPortCodec.bytes(UInt16(bitPattern: value)))
        }
        func put(_ rect: Rect, at offset: Int) { bytes.replaceSubrange(offset ..< offset + 8, with: GuestPortCodec.bytes(rect)) }
        put(3, at: 0)                       // iPrVersion
        put(72, at: 4); put(72, at: 6)      // prInfo: iVRes, iHRes
        put(page, at: 8)                    // prInfo.rPage
        put(paper, at: 16)                  // rPaper
        put(72, at: 34); put(72, at: 36)    // prInfoPT
        put(page, at: 38)
        put(1, at: 62)                      // prJob: iFstPage
        put(9999, at: 64)                   // iLstPage
        put(1, at: 66)                      // iCopies
        return bytes
    }
}

extension ToolboxRuntime {
    static let printingSymbols: Set<String> = [
        "PrOpen", "PrClose", "PrError", "PrSetError", "PrintDefault", "PrValidate", "PrStlInit", "PrJobInit", "PrDlgMain",
        "PrOpenDoc", "PrCloseDoc", "PrOpenPage", "PrClosePage", "PrPicFile", "PrStlDialog", "PrJobDialog",
    ]

    /// A TPrDlg: a dialog's record, then the filter and item procedures, the print record, whether to go
    /// ahead and whether the dialog is done, and four longs for the program.
    private static let printDialogByteCount: Int32 = 204
    private static let itemProcedureOffset: UInt32 = 174, printRecordOffset: UInt32 = 178
    private static let goesAheadOffset: UInt32 = 182, isDoneOffset: UInt32 = 183

    /// PrJobInit and PrStlInit: a dialog not yet shown, with OK and Cancel and a line saying where the pages
    /// go. Its item procedure is a routine that does nothing, for a program that calls the one it replaces.
    private mutating func newPrintDialog(isJob: Bool, record: UInt32) throws(MacError) -> UInt32 {
        let storage = heap.newPointer(size: Self.printDialogByteCount, clear: true)
        guard storage != 0 else { throw .memoryFull }
        let text = isJob ? "Each page is saved as a picture file." : "Pages are 7.5 by 10 inches."
        let items = [
            DialogItem(bounds: Rect(top: 60, left: 250, bottom: 80, right: 330), kind: .button,
                       text: PascalString(bytes: Array((isJob ? "Print" : "OK").utf8))),
            DialogItem(bounds: Rect(top: 60, left: 160, bottom: 80, right: 240), kind: .button, text: "Cancel"),
            DialogItem(bounds: Rect(top: 12, left: 14, bottom: 44, right: 330), kind: .staticText,
                       text: PascalString(bytes: Array(text.utf8)), isEnabled: false),
        ]
        let window = try makeDialogWindow(bounds: Rect(top: 0, left: 0, bottom: 92, right: 344), position: 0x300A,
                                          isVisible: false, items: items, storage: storage)
        guard window != 0 else {
            heap.disposePointer(storage)
            return 0
        }
        if printing.idleRoutine == 0 {
            // A transition vector whose code is a single blr.
            let routine = heap.newPointer(size: 12, clear: true)
            guard routine != 0 else { throw .memoryFull }
            try heap.memory.write(GuestPortCodec.bytes(routine &+ 8) + [0, 0, 0, 0, 0x4E, 0x80, 0x00, 0x20], at: routine)
            printing.idleRoutine = routine
        }
        try heap.memory.store32(printing.idleRoutine, at: window &+ Self.itemProcedureOffset)
        try heap.memory.store32(record, at: window &+ Self.printRecordOffset)
        return window
    }

    /// Where PrDlgMain is after a procedure of the program's returns.
    enum PrintDialogStep {
        /// Its dialog is made: the answer is the dialog.
        case made
        /// Its item procedure has seen an item.
        case hit(dialog: UInt32, item: Int)
    }

    /// Goes on with PrDlgMain. nil while another of the program's procedures is to run first; otherwise
    /// what PrDlgMain answers.
    mutating func continuePrintDialog(_ step: PrintDialogStep, answer: UInt32) -> UInt32? {
        heap.memory.clearFault()
        do throws(MacError) {
            let dialog: UInt32
            switch step {
            case .made:
                dialog = answer
                guard dialogWindows[dialog] != nil else { return 0 }
                _ = toolbox("ShowWindow", [dialog])
            case .hit(let window, let item):
                dialog = window
                if let done = try finishPrintDialogItem(dialog, item) { return done }
            }
            while true {
                // With nobody to answer, the pages are printed.
                let item = try modalDialog(dialog) ?? 1
                let procedure = try heap.memory.load32(dialog &+ Self.itemProcedureOffset)
                let memory = heap.memory
                if procedure != 0, procedure != printing.idleRoutine,
                   let vector = try? GuestRoutineDescriptor.resolve(procedure, expectedProcInfo: nil,
                                                                    read: { try? memory.read($0, count: $1) }) {
                    pendingAppleEventCallback = GuestPPCInvocation(vector: vector, arguments: [dialog, UInt32(item)],
                                                                   resultSize: 0)
                    callbacks.append(.printDialog(.hit(dialog: dialog, item: item)))
                    return nil
                }
                if let done = try finishPrintDialogItem(dialog, item) { return done }
            }
        } catch {
            heap.keepMemoryFault()
            return 0
        }
    }

    /// What the standard item procedure does with an item: the first confirms and the second cancels,
    /// unless the program's procedure already ended the dialog. The answer once it is done.
    private mutating func finishPrintDialogItem(_ dialog: UInt32, _ item: Int) throws(MacError) -> UInt32? {
        var flags = try heap.memory.read(dialog &+ Self.goesAheadOffset, count: 2)
        if flags[1] == 0, item == 1 || item == 2 {
            flags = [item == 1 ? 1 : 0, 1]
            try heap.memory.write(flags, at: dialog &+ Self.goesAheadOffset)
        }
        guard flags[1] != 0 else { return nil }
        disposeDialogWindow(dialog, freeing: false)
        heap.disposePointer(dialog)
        return UInt32(flags[0])
    }

    mutating func printingCall(_ name: String, _ a: [UInt32], frame: inout MORAInvocationFrame) throws(MacError) -> Bool {
        switch name {
        case "PrOpen", "PrClose": printing.error = 0
        case "PrError": frame.returnGPR = UInt32(UInt16(bitPattern: printing.error))
        case "PrSetError": printing.error = Int16(truncatingIfNeeded: a[0])
        case "PrintDefault":
            try heap.memory.write(GuestPrinting.defaultRecord, at: try heap.memory.load32(a[0]))
        case "PrValidate":
            // PrValidate(hPrint): true when the record had to be changed, as one that was never filled has.
            let record = try heap.memory.load32(a[0])
            let isFilled = try heap.memory.read(record, count: 2) == Array(GuestPrinting.defaultRecord[0 ..< 2])
            if !isFilled { try heap.memory.write(GuestPrinting.defaultRecord, at: record) }
            frame.returnGPR = isFilled ? 0 : 1
        case "PrStlDialog", "PrJobDialog":
            frame.returnGPR = 1
        case "PrStlInit", "PrJobInit":
            frame.returnGPR = try newPrintDialog(isJob: name == "PrJobInit", record: a[0])
        case "PrDlgMain":
            // PrDlgMain(hPrint, pDlgInit): the program's procedure makes the dialog, with PrJobInit or
            // PrStlInit and items of its own; then the dialog is run, and whether it was confirmed is
            // the answer.
            let memory = heap.memory
            guard let vector = try? GuestRoutineDescriptor.resolve(a[1], expectedProcInfo: nil,
                                                                   read: { try? memory.read($0, count: $1) }) else {
                frame.returnGPR = 1
                break
            }
            pendingAppleEventCallback = GuestPPCInvocation(vector: vector, arguments: [a[0]], resultSize: 4)
            callbacks.append(.printDialog(.made))
        case "PrOpenDoc":
            // PrOpenDoc(hPrint, pPrPort, pIOBuf): a port the size of the page, in the program's record or
            // one made here. A TPrPort is a port, its drawing procedures and a few words more.
            guard printing.port == 0 else {
                printing.error = Int16(truncatingIfNeeded: MacError.parameter.code)
                frame.returnGPR = 0
                break
            }
            let port = a[1] != 0 ? a[1] : heap.newPointer(size: 178, clear: true)
            guard port != 0, toolbox("OpenPort", [port]) != nil else {
                printing.error = Int16(truncatingIfNeeded: MacError.memoryFull.code)
                frame.returnGPR = 0
                break
            }
            try heap.memory.write(GuestPortCodec.bytes(GuestPrinting.page), at: port &+ 16)
            (printing.port, printing.ownsPort, printing.error) = (port, a[1] == 0, 0)
            frame.returnGPR = port
        case "PrOpenPage":
            // PrOpenPage(pPrPort, pPageFrame): what is drawn in the port from here is the page.
            guard a[0] == printing.port, a[0] != 0 else { break }
            _ = toolbox("SetPort", [a[0]])
            let pixels = PixelBuffer(bounds: GuestPrinting.page, format: .argb32)
            pixels.fill(GuestPrinting.page, with: 0xFFFF_FFFF)
            ports.picturePorts[a[0]] = GuestPorts.OpenPicture(handle: 0, pixels: pixels)
        case "PrClosePage":
            guard let page = ports.picturePorts.removeValue(forKey: a[0]) else { break }
            printing.pageCount += 1
            // A 'PICT' file is 512 bytes for the program that made it, then the picture.
            let data = [UInt8](repeating: 0, count: 512) + Picture.bytes(drawing: page.pixels, frame: GuestPrinting.page)
            let title = Array("Printed Page \(printing.pageCount)".utf8)
            let scratch = heap.newPointer(size: Int32(72 + data.count), clear: true)
            guard scratch != 0 else {
                printing.error = Int16(truncatingIfNeeded: MacError.memoryFull.code)
                break
            }
            defer { heap.disposePointer(scratch) }
            try heap.memory.write([UInt8(title.count)] + title, at: scratch)
            try heap.memory.write(GuestPortCodec.bytes(UInt32(data.count)), at: scratch &+ 68)
            try heap.memory.write(data, at: scratch &+ 72)
            // Create, FSOpen, FSWrite and FSClose, on the default volume: the one a program can write.
            let created = toolbox("Create", [scratch, 0, FourCharCode("ttxt").rawValue, FourCharCode("PICT").rawValue])
            var result = created == 0 || created == UInt32(bitPattern: MacError.duplicateFileName.code)
                ? toolbox("FSOpen", [scratch, 0, scratch &+ 64]) : created
            if result == 0 {
                let reference = UInt32(GuestPortCodec.word(try heap.memory.read(scratch &+ 64, count: 2), 0))
                result = toolbox("FSWrite", [reference, scratch &+ 68, scratch &+ 72])
                _ = toolbox("FSClose", [reference])
            }
            printing.error = Int16(truncatingIfNeeded: result ?? UInt32(bitPattern: -36))
        case "PrCloseDoc":
            guard a[0] == printing.port, a[0] != 0 else { break }
            ports.picturePorts[a[0]] = nil
            _ = toolbox("ClosePort", [a[0]])
            if printing.ownsPort { heap.disposePointer(a[0]) }
            (printing.port, printing.ownsPort) = (0, false)
        default:
            // PrPicFile: the pages were drawn straight to the printer, and none is spooled.
            break
        }
        return true
    }
}
