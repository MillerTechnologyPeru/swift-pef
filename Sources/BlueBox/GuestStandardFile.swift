import CMORA
import Graphite

/// The Standard File Package's dialogs, for a program with a Window Manager: StandardGetFile and
/// CustomGetFile, StandardPutFile and CustomPutFile. Graphite's models decide what each item does; the
/// dialog here is a window with a list of ten rows, drawn and followed as a program's own dialogs are.
///
/// A custom dialog's own template, its hooks and its filter procedures aren't used: every file of the types
/// asked for is listed.
extension ToolboxRuntime {
    static let standardFileSymbols: Set<String> = [
        "StandardGetFile", "CustomGetFile", "StandardPutFile", "CustomPutFile",
    ]

    private enum FilePicker {
        case get(StandardGetFileDialog)
        case put(StandardPutFileDialog)

        var browser: FileBrowser {
            get {
                switch self {
                case .get(let dialog): dialog.browser
                case .put(let dialog): dialog.browser
                }
            }
            set {
                switch self {
                case .get(var dialog): dialog.browser = newValue; self = .get(dialog)
                case .put(var dialog): dialog.browser = newValue; self = .put(dialog)
                }
            }
        }

        var buttonTitle: String {
            switch self {
            case .get(let dialog): dialog.defaultButtonTitle
            case .put(let dialog): dialog.defaultButtonTitle
            }
        }

        mutating func hit(_ item: Int16) throws(MacError) -> FilePickerStep<StandardFileReply> {
            switch self {
            case .get(var dialog):
                let step = try dialog.hit(item)
                self = .get(dialog)
                return step
            case .put(var dialog):
                let step = try dialog.hit(item)
                self = .put(dialog)
                return step
            }
        }

        mutating func doubleClick(_ index: Int) throws(MacError) -> FilePickerStep<StandardFileReply> {
            switch self {
            case .get(var dialog):
                let step = try dialog.doubleClick(index)
                self = .get(dialog)
                return step
            case .put(var dialog):
                let step = try dialog.doubleClick(index)
                self = .put(dialog)
                return step
            }
        }
    }

    /// The rows of the list, and the numbers of the items: Open or Save, Cancel, the button for the folder
    /// above, the folder's name, the rows, and for saving the prompt and the name.
    private static let fileRows = 10
    private static let firstRow = 5

    /// False for a program without a Window Manager, and with no input to come.
    mutating func standardFileCall(_ name: String, frame: inout MORAInvocationFrame) -> Bool {
        guard windows != nil else { return false }
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
        heap.memory.clearFault()
        do throws(MacError) {
            func string(_ address: UInt32) throws(MacError) -> String {
                guard address != 0 else { return "" }
                let length = Int(try heap.memory.read(address, count: 1)[0])
                return length == 0 ? "" : MacRoman.decode(try heap.memory.read(address &+ 1, count: length))
            }
            let browser = FileBrowser(fileSystem: fileManager.files)
            var picker: FilePicker
            let replyAddress: UInt32
            if name.hasSuffix("PutFile") {
                // (prompt, defaultName, reply, ...).
                let prompt = try string(a[0])
                picker = .put(try StandardPutFileDialog(browser: browser, prompt: prompt.isEmpty ? "Save as:" : prompt,
                                                        defaultName: try string(a[1])))
                replyAddress = a[2]
            } else {
                // (fileFilter, numTypes, typeList, reply, ...): -1 types is every file.
                let count = Int(Int16(truncatingIfNeeded: a[1]))
                var types: [GraphiteCore.FourCharCode]?
                if count > 0 {
                    types = []
                    for index in 0 ..< min(count, StandardGetFileDialog.maximumTypes) {
                        types?.append(GraphiteCore.FourCharCode(try heap.memory.load32(a[2] &+ UInt32(index * 4))))
                    }
                }
                picker = .get(try StandardGetFileDialog(browser: browser, types: types))
                replyAddress = a[3]
            }
            guard let reply = try run(&picker) else { return false }
            // StandardFileReply: sfGood, sfReplacing, sfType, sfFile, sfScript, sfFlags, sfIsFolder,
            // sfIsVolume and six bytes kept for later.
            var bytes: [UInt8] = [reply.isGood ? 1 : 0, reply.isReplacing ? 1 : 0]
            bytes += GuestPortCodec.bytes(reply.type.rawValue)
            bytes += GuestFileManager.bytes(reply.file)
            bytes += GuestPortCodec.bytes(UInt16(bitPattern: reply.script)) + GuestPortCodec.bytes(reply.finderFlags)
            bytes += [reply.isFolder ? 1 : 0, reply.isVolume ? 1 : 0, 0, 0, 0, 0, 0, 0]
            try heap.memory.write(bytes, at: replyAddress)
        } catch {
            heap.keepMemoryFault()
            if heap.memoryFault != nil { return false }
            // What couldn't be shown answers as a dialog that was canceled.
            _ = heap.memory.writer?(name.hasSuffix("PutFile") ? a[2] : a[3], [0, 0])
        }
        return true
    }

    /// Shows the dialog and follows it to its reply: nil with no input to come.
    private mutating func run(_ picker: inout FilePicker) throws(MacError) -> StandardFileReply? {
        var isPut = false
        var prompt = "", fileName = ""
        if case .put(let dialog) = picker { (isPut, prompt, fileName) = (true, dialog.prompt, dialog.fileName) }
        let rowTop: Int16 = 34
        let listBox = Rect(top: rowTop - 2, left: 12, bottom: rowTop + Int16(Self.fileRows) * 16 + 2, right: 232)
        func pascal(_ string: String) -> PascalString { PascalString(bytes: Array((MacRoman.encode(string) ?? []).prefix(255))) }
        var items: [DialogItem] = [
            DialogItem(bounds: Rect(top: 120, left: 246, bottom: 140, right: 326), kind: .button, text: pascal(picker.buttonTitle)),
            DialogItem(bounds: Rect(top: 150, left: 246, bottom: 170, right: 326), kind: .button, text: "Cancel"),
            DialogItem(bounds: Rect(top: 40, left: 246, bottom: 60, right: 326), kind: .button, text: "Up"),
            DialogItem(bounds: Rect(top: 10, left: 12, bottom: 26, right: 232), kind: .staticText, isEnabled: false),
        ]
        for row in 0 ..< Self.fileRows {
            let top = rowTop + Int16(row) * 16
            items.append(DialogItem(bounds: Rect(top: top, left: 14, bottom: top + 16, right: 230), kind: .staticText))
        }
        var height = listBox.bottom + 12
        if isPut {
            items.append(DialogItem(bounds: Rect(top: height, left: 12, bottom: height + 16, right: 232), kind: .staticText,
                                    text: pascal(prompt), isEnabled: false))
            items.append(DialogItem(bounds: Rect(top: height + 22, left: 15, bottom: height + 38, right: 229), kind: .editText,
                                    text: pascal(fileName)))
            height += 50
        }
        let window = try makeDialogWindow(bounds: Rect(top: 0, left: 0, bottom: height, right: 340), position: 0x300A,
                                          isVisible: true, items: items)
        guard window != 0 else { throw .memoryFull }
        defer { disposeDialogWindow(window) }
        dialogWindows[window]?.frames = [listBox]
        dialogWindows[window]?.arrowItems = (1000, 1001)
        var first = 0

        /// Writes what the model shows into the dialog's items.
        func refresh(_ runtime: inout ToolboxRuntime, _ picker: FilePicker) throws(MacError) {
            guard let dialog = runtime.dialogWindows[window] else { return }
            let browser = picker.browser
            if let chosen = browser.selection.first {
                if chosen < first { first = chosen }
                if chosen >= first + Self.fileRows { first = chosen - Self.fileRows + 1 }
            }
            first = max(0, min(first, browser.entries.count - 1))
            let place: String
            switch browser.location {
            case .folder(let path): place = path.split(separator: "/").last.map(String.init) ?? path
            default: place = "Desktop"
            }
            try runtime.setText(MacRoman.encode(place) ?? [], of: dialog.items[3].handle)
            for row in 0 ..< Self.fileRows {
                let index = first + row
                var text: [UInt8] = []
                if browser.entries.indices.contains(index) {
                    let entry = browser.entries[index]
                    // A folder's name ends in a colon, as it does in a path.
                    text = Array((MacRoman.encode(entry.name) ?? []).prefix(60)) + (entry.isContainer ? [0x3A] : [])
                }
                try runtime.setText(text, of: dialog.items[Self.firstRow - 1 + row].handle)
            }
            runtime.dialogWindows[window]?.selected = browser.selection.first.flatMap { chosen in
                (first ..< first + Self.fileRows).contains(chosen) ? Self.firstRow - 1 + chosen - first : nil
            }
            // The default button says what it would do.
            let title = MacRoman.encode(picker.buttonTitle) ?? []
            let scratch = runtime.heap.newPointer(size: 64, clear: true)
            if scratch != 0 {
                try runtime.heap.memory.write([UInt8(title.count)] + title, at: scratch)
                _ = runtime.toolbox("SetControlTitle", [dialog.items[0].handle, scratch])
                runtime.heap.disposePointer(scratch)
            }
            runtime.dialogWindows[window]?.needsDraw = true
        }

        try refresh(&self, picker)
        while true {
            guard let item = try modalDialog(window) else { return nil }
            var step = FilePickerStep<StandardFileReply>.idle
            do throws(MacError) {
                switch item {
                case 1:
                    if case .put(var dialog) = picker, let field = dialogWindows[window]?.items.last {
                        try dialog.setFileName(MacRoman.decode(try text(of: field.handle)))
                        picker = .put(dialog)
                    }
                    step = try picker.hit(StandardFileItem.openButton)
                case 2:
                    step = try picker.hit(StandardFileItem.cancelButton)
                case 3:
                    var browser = picker.browser
                    try browser.goToParent()
                    picker.browser = browser
                    step = .navigated
                case 1000, 1001:
                    var browser = picker.browser
                    _ = browser.selectNext(forward: item == 1001)
                    picker.browser = browser
                    step = .navigated
                case Self.firstRow ..< Self.firstRow + Self.fileRows:
                    let index = first + item - Self.firstRow
                    guard picker.browser.entries.indices.contains(index) else { break }
                    // A second click on the row that is chosen opens it.
                    if picker.browser.selection == [index] {
                        step = try picker.doubleClick(index)
                        if case .navigated = step { first = 0 }
                    } else {
                        var browser = picker.browser
                        try browser.select(index)
                        picker.browser = browser
                        step = .navigated
                    }
                default: break
                }
                if case .confirmReplace = step, case .put(var dialog) = picker {
                    // The file is there already: it is replaced only when the program's user says so.
                    guard let answer = try confirm(dialog.replacePrompt ?? "Replace the existing file?",
                                                   yes: "Replace") else { return nil }
                    step = try dialog.confirmReplace(answer)
                    picker = .put(dialog)
                }
            } catch {
                // What can't be done, a name no file could have for one, leaves the dialog as it was.
                step = .idle
            }
            switch step {
            case .finished(let reply): return reply
            case .navigated: try refresh(&self, picker)
            default: break
            }
        }
    }

    /// A question with two buttons, Cancel and the one that agrees: nil with no input to come.
    private mutating func confirm(_ question: String, yes: String) throws(MacError) -> Bool? {
        func pascal(_ string: String) -> PascalString { PascalString(bytes: Array((MacRoman.encode(string) ?? []).prefix(255))) }
        let items = [
            DialogItem(bounds: Rect(top: 70, left: 220, bottom: 90, right: 300), kind: .button, text: "Cancel"),
            DialogItem(bounds: Rect(top: 70, left: 126, bottom: 90, right: 206), kind: .button, text: pascal(yes)),
            DialogItem(bounds: Rect(top: 12, left: 16, bottom: 60, right: 300), kind: .staticText, text: pascal(question),
                       isEnabled: false),
        ]
        let window = try makeDialogWindow(bounds: Rect(top: 0, left: 0, bottom: 102, right: 316), position: 0x300A,
                                          isVisible: true, items: items)
        guard window != 0 else { throw .memoryFull }
        defer { disposeDialogWindow(window) }
        while true {
            guard let item = try modalDialog(window) else { return nil }
            if item == 1 || item == 2 { return item == 2 }
        }
    }
}
