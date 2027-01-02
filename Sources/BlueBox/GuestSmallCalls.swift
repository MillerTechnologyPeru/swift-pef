import CMORA
import Graphite

/// Calls with little to them: the Printing Manager with no printer, script and text measuring for one
/// script written left to right, file odds and ends, and the glue that takes C strings.
extension ToolboxRuntime {
    static let smallCallSymbols: Set<String> = printingSymbols.union(shortCallSymbols)

    private static let shortCallSymbols: Set<String> = [
        "IUCompPString", "IUEqualPString", "getindstring", "getwtitle", "CharType", "CharacterType",
        "CharacterByteType", "FindScriptRun", "FindWordBreaks", "HiliteText", "GetFormatOrder", "KeyScript",
        "IsMetric", "DrawJustified", "DrawJust", "PortionLine", "PixelToChar", "CharToPixel", "FetchFontInfo",
        "NewTSMDocument", "DeleteTSMDocument", "ActivateTSMDocument", "DeactivateTSMDocument", "FixTSMDocument",
        "SetEOF", "FSpExchangeFiles", "NewAlias", "ResolveAliasFile", "GetColor", "SystemClick", "WakeUpProcess",
        "DILoad", "DIUnload", "DIBadMount", "EnableIdle", "DisableIdle", "CalcVis", "ClipAbove", "PortChanged",
        "SetStdCProcs", "LMSetWindowList", "DragGrayRgn", "GetControlAction",
        "RegisterAppearanceClient", "UnregisterAppearanceClient", "SetMenuItemModifiers", "DrawControlInCurrentPort",
        "GetDialogItemAsControl",
    ]


    /// A character's class for CharacterType: a letter with whether it is upper case, a digit, a blank or
    /// other punctuation.
    static func characterType(_ byte: UInt8) -> UInt16 {
        let scalar = MacRoman.decode([byte]).unicodeScalars.first
        let properties = scalar?.properties
        if properties?.isAlphabetic == true {
            // smCharAscii or smCharEuro, and smcUpperMask for a capital.
            return (byte < 0x80 ? 0x0001 : 0x0007) | (properties?.isUppercase == true ? 0x8000 : 0)
        }
        if (48 ... 57).contains(byte) { return 0x0100 }
        if byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0xCA { return 0x0300 }
        return byte < 0x80 && (byte < 0x20 || byte > 0x2F) && !(58 ... 64).contains(byte) ? 0x0200 : 0x0000
    }

    /// IUCompPString's order: by letters first, whatever their case or accents, then as written.
    static func compare(_ first: [UInt8], _ second: [UInt8]) -> Int16 {
        func folded(_ bytes: [UInt8]) -> [UInt8] {
            bytes.map { MacRoman.byte(MacRoman.decode([$0]).uppercased().first ?? " ") ?? $0 }
        }
        let (a, b) = (folded(first), folded(second))
        if a != b { return a.lexicographicallyPrecedes(b) ? -1 : 1 }
        return first == second ? 0 : first.lexicographicallyPrecedes(second) ? -1 : 1
    }

    /// False for a call that faulted; every name in the list is answered.
    mutating func smallCall(_ name: String, frame: inout MORAInvocationFrame) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(8)) }
        heap.memory.clearFault()
        func pascal(_ address: UInt32) throws(MacError) -> [UInt8] {
            let length = Int(try heap.memory.read(address, count: 1)[0])
            return length == 0 ? [] : try heap.memory.read(address &+ 1, count: length)
        }
        do throws(MacError) {
            frame.returnGPR = 0
            switch name {
            case _ where Self.printingSymbols.contains(name):
                return try printingCall(name, a, frame: &frame)
            case "IUCompPString", "IUEqualPString":
                // (aStr, bStr, itl2Handle): -1, 0 or 1; IUEqualPString answers 0 for equal and 1 otherwise.
                let order = Self.compare(try pascal(a[0]), try pascal(a[1]))
                frame.returnGPR = UInt32(UInt16(bitPattern: name == "IUCompPString" ? order : order == 0 ? 0 : 1))
            case "getindstring", "getwtitle":
                // The C glue: GetIndString(theString, strListID, index) and GetWTitle(window, title), the
                // string a C string.
                let buffer = name == "getindstring" ? a[0] : a[1]
                guard toolbox(name == "getindstring" ? "GetIndString" : "GetWTitle", Array(a.prefix(3))) != nil else { return false }
                let text = try pascal(buffer)
                try heap.memory.write(text + [0], at: buffer)
            case "CharType", "CharacterType":
                // (textBuf, textOffset, script).
                let byte = try heap.memory.read(a[0] &+ UInt32(UInt16(truncatingIfNeeded: a[1])), count: 1)[0]
                frame.returnGPR = UInt32(Self.characterType(byte))
            case "CharacterByteType", "KeyScript", "IsMetric", "GetColor", "SystemClick", "WakeUpProcess", "DILoad",
                 "DIUnload", "DIBadMount", "EnableIdle", "DisableIdle", "CalcVis", "ClipAbove", "PortChanged",
                 "SetStdCProcs", "LMSetWindowList":
                // One byte to a character, inches, a color picker that was canceled, and nothing to do.
                break
            case "FindScriptRun":
                // FindScriptRun(textPtr, textLen, lenUsed): all of it is one run of Roman text.
                try heap.memory.write(GuestPortCodec.bytes(a[1]), at: a[2])
            case "FindWordBreaks":
                // FindWordBreaks(textPtr, textLength, offset, leadingEdge, breaks, offsets, script): the
                // word the offset is in, or the one character there when it isn't in a word.
                let length = Int(Int16(truncatingIfNeeded: a[1]))
                let text = length > 0 ? try heap.memory.read(a[0], count: length) : []
                var at = Int(Int16(truncatingIfNeeded: a[2]))
                if a[3] & 0xFF == 0 { at -= 1 }
                at = max(0, min(at, max(0, length - 1)))
                func isWord(_ index: Int) -> Bool {
                    let type = Self.characterType(text[index])
                    return type & 0x000F != 0 || type == 0x0100
                }
                var (start, end) = (at, min(length, at + 1))
                if length > 0, isWord(at) {
                    while start > 0, isWord(start - 1) { start -= 1 }
                    while end < length, isWord(end) { end += 1 }
                }
                try heap.memory.write(GuestPortCodec.bytes(UInt16(start)) + GuestPortCodec.bytes(UInt16(end))
                                      + [UInt8](repeating: 0, count: 8), at: a[5])
            case "HiliteText":
                // HiliteText(textPtr, textLength, firstOffset, secondOffset, offsets): one run, in order.
                let first = Int16(truncatingIfNeeded: a[2]), second = Int16(truncatingIfNeeded: a[3])
                try heap.memory.write(GuestPortCodec.bytes(UInt16(bitPattern: min(first, second)))
                                      + GuestPortCodec.bytes(UInt16(bitPattern: max(first, second)))
                                      + [UInt8](repeating: 0, count: 8), at: a[4])
            case "GetFormatOrder":
                // GetFormatOrder(ordering, firstFormat, lastFormat, lineRight, ...): left to right, as stored.
                let first = Int16(truncatingIfNeeded: a[1]), last = Int16(truncatingIfNeeded: a[2])
                guard last >= first else { break }
                var order: [UInt8] = []
                for format in first ... last { order += GuestPortCodec.bytes(UInt16(bitPattern: format)) }
                try heap.memory.write(order, at: a[0])
            case "DrawJustified", "DrawJust":
                // (textPtr, textLength, slop, ...): the text as it is, the slop not spread over it.
                guard toolbox("DrawText", [a[0], 0, a[1]]) != nil else { return false }
            case "PortionLine":
                // All of a line's slop is the one run's: 1.0.
                frame.returnGPR = 0x0001_0000
            case "CharToPixel":
                // CharToPixel(textBuf, textLen, slop, offset, ...): how far along the offset is.
                guard let width = toolbox("TextWidth", [a[0], 0, a[3]]) else { return false }
                frame.returnGPR = width
            case "PixelToChar":
                // PixelToChar(textBuf, textLen, slop, pixelWidth, leadingEdge, widthRemaining, ...): the
                // character a width reaches, whether in its left half, and what is left past the text's end.
                let length = Int(Int16(truncatingIfNeeded: a[1]))
                let pixels = Int(Int32(bitPattern: a[3]) >> 16)
                var (offset, leading, remaining) = (length, true, Int32(pixels))
                var before = 0
                for index in 0 ..< max(0, length) {
                    guard let width = toolbox("TextWidth", [a[0], 0, UInt32(index + 1)]) else { return false }
                    let after = Int(Int16(truncatingIfNeeded: width))
                    if pixels < after {
                        (offset, leading, remaining) = (index, pixels - before < (after - before + 1) / 2, -1)
                        if !leading { offset = index + 1 }
                        break
                    }
                    before = after
                    remaining = Int32(pixels - after)
                }
                try heap.memory.write([leading ? 1 : 0], at: a[4])
                try heap.memory.write(GuestPortCodec.bytes(UInt32(bitPattern: remaining < 0 ? -1 : remaining << 16)), at: a[5])
                frame.returnGPR = UInt32(offset)
            case "FetchFontInfo":
                // FetchFontInfo(fontID, fontSize, fontStyle, info).
                let info = FontManager(fonts: initializeFonts())
                    .fontInfo(family: Int16(truncatingIfNeeded: a[0]), size: Int16(truncatingIfNeeded: a[1]),
                              style: TextStyle(rawValue: UInt8(truncatingIfNeeded: a[2])))
                try heap.memory.write([info.ascent, info.descent, info.widMax, info.leading].flatMap {
                    GuestPortCodec.bytes(UInt16(bitPattern: $0))
                }, at: a[3])
            case "NewTSMDocument":
                // NewTSMDocument(numOfInterface, supportedInterfaceTypes, idocID, refcon): a document is
                // made, though with no input method there is nothing for it to do: typing reaches the
                // program as keys.
                nextTextServiceDocument &+= 1
                try heap.memory.store32(nextTextServiceDocument, at: a[2])
            case "DeleteTSMDocument", "ActivateTSMDocument", "DeactivateTSMDocument", "FixTSMDocument":
                break
            case "SetEOF":
                // SetEOF(refNum, logEOF).
                var parameters = IOParam(reference: Int16(truncatingIfNeeded: a[0]))
                parameters.miscellaneous = a[1]
                frame.returnGPR = UInt32(bitPattern: FileManagerIO.setEndOfFile(parameters, in: fileManager.files).result.code)
            case "FSpExchangeFiles":
                // FSpExchangeFiles(source, dest): both on the volume a program can write.
                let first = try GuestFileManager.spec(try heap.memory.read(a[0], count: 70))
                let second = try GuestFileManager.spec(try heap.memory.read(a[1], count: 70))
                guard first.volume == GuestFileManager.scratchVolume, second.volume == GuestFileManager.scratchVolume else {
                    throw MacError.writeProtected
                }
                try fileManager.files.exchange(try fileManager.route(first), with: try fileManager.route(second))
            case "NewAlias":
                // NewAlias(fromFile, target, alias): no alias records are made: paramErr, and no handle.
                try heap.memory.store32(0, at: a[2])
                frame.returnGPR = UInt32(bitPattern: MacError.parameter.code)
            case "ResolveAliasFile":
                // ResolveAliasFile(theSpec, resolveAliasChains, targetIsFolder, wasAliased): no file here
                // is an alias, so the spec stands.
                try heap.memory.write([0], at: a[2])
                try heap.memory.write([0], at: a[3])
            case "DragGrayRgn":
                // DragGrayRgn(theRgn, startPt, limitRect, slopRect, axis, actionProc): how far the pointer
                // went by the time the button came up, kept within the limit; 0x8000 both ways when it
                // was let go outside the slop. The gray outline isn't drawn.
                while input.buttonDown, let more = waitForInput() { for event in more { receive(event) } }
                let start = Point(v: Int16(truncatingIfNeeded: a[1] >> 16), h: Int16(truncatingIfNeeded: a[1]))
                let limit = GuestPortCodec.rect(try heap.memory.read(a[2], count: 8), 0)
                let slop = GuestPortCodec.rect(try heap.memory.read(a[3], count: 8), 0)
                let end = input.mouse
                guard slop.contains(end) else {
                    frame.returnGPR = 0x8000_8000
                    break
                }
                let pinned = Point(v: max(limit.top, min(end.v, limit.bottom - 1)), h: max(limit.left, min(end.h, limit.right - 1)))
                let axis = Int16(truncatingIfNeeded: a[4])
                let moved = Point(v: axis == 1 ? 0 : pinned.v - start.v, h: axis == 2 ? 0 : pinned.h - start.h)
                frame.returnGPR = UInt32(UInt16(bitPattern: moved.v)) << 16 | UInt32(UInt16(bitPattern: moved.h))
            case "RegisterAppearanceClient", "UnregisterAppearanceClient", "SetMenuItemModifiers":
                // The look is the one there is, whoever asks for it; a menu item's key is drawn with the
                // command key alone.
                break
            case "DrawControlInCurrentPort":
                guard toolbox("Draw1Control", [a[0]]) != nil else { return false }
            case "GetDialogItemAsControl":
                // GetDialogItemAsControl(dialog, item, control): errItemNotControl for an item that is
                // text, a picture or the program's own.
                let index = Int(Int16(truncatingIfNeeded: a[1])) - 1
                let item = dialogWindows[a[0]].flatMap { $0.items.indices.contains(index) ? $0.items[index] : nil }
                let control = item.flatMap { $0.isControl ? $0.handle : nil } ?? 0
                try heap.memory.store32(control, at: a[2])
                frame.returnGPR = control != 0 ? 0 : UInt32(bitPattern: -5603)
            case "GetControlAction":
                frame.returnGPR = controls.record(of: a[0], heap)?.actionProc ?? 0
            default: return false
            }
        } catch {
            heap.keepMemoryFault()
            if let fault = heap.memoryFault { noteFault(fault); return false }
            frame.returnGPR = UInt32(bitPattern: error.code)
        }
        return true
    }
}
