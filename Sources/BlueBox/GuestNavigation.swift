import CMORA
import Graphite

/// Navigation Services, for a program that finds NavigationLib: NavGetFile and NavPutFile show a dialog and answer with a NavReplyRecord, whose selection is a list of file
/// specifications; NavAskSaveChanges is an alert with Save, Cancel and Don't Save.
///
/// A program's event, preview and filter procedures aren't called, so NavCustomControl has nothing to
/// answer.
extension ToolboxRuntime {
    static let navigationSymbols: Set<String> = [
        "NavServicesCanRun", "NavLibraryVersion", "NavGetDefaultDialogOptions", "NavGetFile", "NavPutFile",
        "NavAskSaveChanges", "NavCompleteSave", "NavDisposeReply", "NavCustomControl",
    ]

    /// NavDialogOptions is 2048 bytes: the version, the flags, where the dialog goes, six strings of 256
    /// bytes each, and what is kept for later. NavReplyRecord is 256.
    private enum NavLayout {
        static let optionsSize = 2048, flags: UInt32 = 2, location: UInt32 = 6
        static let clientName: UInt32 = 10, windowTitle: UInt32 = 266
        static let actionButtonLabel: UInt32 = 522, cancelButtonLabel: UInt32 = 778
        static let savedFileName: UInt32 = 1034, message: UInt32 = 1290
        /// kNavDefaultNavDlogOptions: previews, several files, aliases left alone, the default location chosen.
        static let defaultFlags: UInt32 = 0x0000_00E4
        static let replySize = 256, selection: UInt32 = 6
        static let userCanceled: Int32 = -128
    }

    /// False with no input to come.
    mutating func navigationCall(_ name: String, frame: inout MORAInvocationFrame) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(8)) }
        heap.memory.clearFault()
        func string(_ address: UInt32) throws(MacError) -> String {
            guard address != 0 else { return "" }
            let length = Int(try heap.memory.read(address, count: 1)[0])
            return length == 0 ? "" : MacRoman.decode(try heap.memory.read(address &+ 1, count: length))
        }
        do throws(MacError) {
            switch name {
            case "NavServicesCanRun":
                frame.returnGPR = 1
            case "NavLibraryVersion":
                // Navigation Services 2.0, as a NumVersion.
                frame.returnGPR = 0x0200_8000
            case "NavGetDefaultDialogOptions":
                var bytes = [UInt8](repeating: 0, count: NavLayout.optionsSize)
                bytes.replaceSubrange(2 ..< 6, with: GuestPortCodec.bytes(NavLayout.defaultFlags))
                bytes.replaceSubrange(6 ..< 10, with: [0xFF, 0xFF, 0xFF, 0xFF])
                try heap.memory.write(bytes, at: a[0])
                frame.returnGPR = 0
            case "NavGetFile", "NavPutFile":
                // NavGetFile(defaultLocation, reply, options, eventProc, previewProc, filterProc, typeList,
                // callBackUD) and NavPutFile(defaultLocation, reply, options, eventProc, fileType,
                // fileCreator, callBackUD).
                guard windows != nil else { return false }
                let browser = fileManager.browser
                var options = NavDialogOptions()
                if a[2] != 0 {
                    options.flags = NavDialogOptionFlags(rawValue: try heap.memory.load32(a[2] &+ NavLayout.flags))
                    options.clientName = try string(a[2] &+ NavLayout.clientName)
                    options.windowTitle = try string(a[2] &+ NavLayout.windowTitle)
                    options.actionButtonLabel = try string(a[2] &+ NavLayout.actionButtonLabel)
                    options.cancelButtonLabel = try string(a[2] &+ NavLayout.cancelButtonLabel)
                    options.savedFileName = try string(a[2] &+ NavLayout.savedFileName)
                    options.message = try string(a[2] &+ NavLayout.message)
                }
                var picker: NavigationPicker
                if name == "NavPutFile" {
                    picker = .put(try NavPutFileDialog(browser: browser, options: options,
                                                       fileType: GraphiteCore.FourCharCode(a[4]),
                                                       fileCreator: GraphiteCore.FourCharCode(a[5])))
                } else {
                    // NavTypeList: the program's signature, two bytes kept, the count and the types.
                    var types: [GraphiteCore.FourCharCode]?
                    if a[6] != 0 {
                        let list = try heap.memory.load32(a[6])
                        let count = Int(Int16(truncatingIfNeeded: try heap.memory.load32(list &+ 4)))
                        if list != 0, count > 0 {
                            types = []
                            for index in 0 ..< min(count, StandardGetFileDialog.maximumTypes) {
                                types?.append(GraphiteCore.FourCharCode(try heap.memory.load32(list &+ 8 &+ UInt32(index * 4))))
                            }
                        }
                    }
                    picker = .get(NavGetFileDialog(browser: browser, options: options, types: types))
                }
                guard let reply = try run(&picker) else { return false }
                // NavReplyRecord: the version, validRecord, replacing, isStationery, translationNeeded, the
                // selection, the script of the name, and what translates the file.
                var bytes = [UInt8](repeating: 0, count: NavLayout.replySize)
                bytes[2] = reply.isValid ? 1 : 0
                bytes[3] = reply.isValid && reply.isReplacing ? 1 : 0
                bytes[4] = reply.isValid && reply.isStationery ? 1 : 0
                bytes.replaceSubrange(6 ..< 10, with: Array("null".utf8))
                bytes.replaceSubrange(14 ..< 16, with: GuestPortCodec.bytes(UInt16(bitPattern: reply.keyScript)))
                try heap.memory.write(bytes, at: a[1])
                guard reply.isValid else {
                    frame.returnGPR = UInt32(bitPattern: NavLayout.userCanceled)
                    break
                }
                // The selection is a list of file specifications.
                let list = a[1] &+ NavLayout.selection
                let specs = reply.selection.map { GuestFileManager.bytes($0) }
                let scratch = heap.newPointer(size: 70, clear: true)
                guard scratch != 0 else { throw .memoryFull }
                defer { heap.disposePointer(scratch) }
                guard toolbox("AECreateList", [0, 0, 0, list]) == 0 else { throw .memoryFull }
                for spec in specs {
                    try heap.memory.write(spec, at: scratch)
                    guard toolbox("AEPutPtr", [list, 0, 0x6673_7320, scratch, UInt32(spec.count)]) == 0 else { throw .memoryFull }
                }
                frame.returnGPR = 0
            case "NavAskSaveChanges":
                // NavAskSaveChanges(options, action, reply, eventProc, callBackUD).
                guard windows != nil else { return false }
                let document = a[0] == 0 ? "" : try string(a[0] &+ NavLayout.savedFileName)
                let message = a[0] == 0 ? "" : try string(a[0] &+ NavLayout.message)
                let alert = NavAlert.saveChanges(action: NavAskSaveChangesAction(rawValue: a[1]) ?? .other,
                                                 documentName: document, customMessage: message)
                guard let action = try ask(alert) else { return false }
                let result = action.saveChangesResult ?? .cancel
                try heap.memory.write(GuestPortCodec.bytes(result.rawValue), at: a[2])
                frame.returnGPR = 0
            case "NavCompleteSave", "NavCustomControl":
                frame.returnGPR = 0
            case "NavDisposeReply":
                // The selection goes; a reply of a dialog that was canceled has none.
                let list = a[0] &+ NavLayout.selection
                if try heap.memory.load32(list &+ 4) != 0 { _ = toolbox("AEDisposeDesc", [list]) }
                try heap.memory.write(Array("null".utf8) + [0, 0, 0, 0], at: list)
                try heap.memory.write([0], at: a[0] &+ 2)
                frame.returnGPR = 0
            default:
                return false
            }
        } catch {
            heap.keepMemoryFault()
            if heap.memoryFault != nil { return false }
            // What couldn't be shown answers as a dialog that was canceled.
            frame.returnGPR = UInt32(bitPattern: NavLayout.userCanceled)
        }
        return true
    }

    /// An alert of Navigation Services as a dialog: the default button, Cancel, and the third button if
    /// there is one. Nil with no input to come.
    private mutating func ask(_ alert: NavAlert) throws(MacError) -> NavUserAction? {
        // Straight quotation marks: the fonts a dialog is drawn in may have no others.
        func pascal(_ string: String) -> PascalString {
            let plain = string.replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
                .replacingOccurrences(of: "’", with: "'")
            return PascalString(bytes: Array((MacRoman.encode(plain) ?? []).prefix(255)))
        }
        var items = [
            DialogItem(bounds: Rect(top: 86, left: 300, bottom: 106, right: 380), kind: .button, text: pascal(alert.defaultButton.title)),
            DialogItem(bounds: Rect(top: 86, left: 206, bottom: 106, right: 286), kind: .button, text: pascal(alert.cancelButton.title)),
        ]
        if let other = alert.otherButton {
            items.append(DialogItem(bounds: Rect(top: 86, left: 16, bottom: 106, right: 116), kind: .button, text: pascal(other.title)))
        } else {
            items.append(DialogItem(bounds: Rect(top: 0, left: 0, bottom: 0, right: 0), kind: .staticText, isEnabled: false))
        }
        items.append(DialogItem(bounds: Rect(top: 12, left: 16, bottom: 46, right: 380), kind: .staticText,
                                text: pascal(alert.message), isEnabled: false))
        items.append(DialogItem(bounds: Rect(top: 50, left: 16, bottom: 80, right: 380), kind: .staticText,
                                text: pascal(alert.explanation), isEnabled: false))
        let window = try makeDialogWindow(bounds: Rect(top: 0, left: 0, bottom: 118, right: 396), position: 0x300A,
                                          isVisible: true, items: items)
        guard window != 0 else { throw .memoryFull }
        defer { disposeDialogWindow(window) }
        while true {
            guard let item = try modalDialog(window) else { return nil }
            if (1 ... 3).contains(item) { return alert.action(forItem: Int(item)) }
        }
    }
}
