import CMORA
import Graphite

/// The guest's menus: Graphite's menu bar and menus, each named in the guest by a handle to a MenuInfo
/// record, and the bar drawn into the screen. The record holds the ID and title; items live here and
/// aren't written to its menuData. Menus aren't dropped down: nothing feeds the mouse while a call runs.
/// https://dev.os9.ca/techpubs/mac/Toolbox/Toolbox-114.html
final class HeadlessMenuManager {
    static let barHeight: Int16 = 20

    static let symbols: Set<String> = [
        "NewMenu", "AppendMenu", "AppendResMenu", "InsertMenu", "GetMenuHandle", "GetMenuItemText",
        "HiliteMenu", "MenuKey", "MenuSelect",
    ]

    private let port: Port
    private let bar = MenuBar()
    private var menus: [UInt32: Menu] = [:]
    var menuIDs: [Int16] { bar.menus.map(\.menuID) }

    init(screen: GraphicsDevice) {
        port = Port(pixels: screen.pixels)
        port.device = screen
        draw(fonts: nil)
    }

    func clearMenuBar() {
        bar.clear()
    }

    /// DrawMenuBar: the empty bar, and each title in the system font. Each title's room is its width and
    /// 13 pixels, the first starting 10 from the left, as 9.2.2 placed them; the hilited one is inverted.
    func draw(fonts: FontRegistry?) {
        let bounds = port.portRect
        let bottom = min(bounds.bottom, bounds.top + Self.barHeight)
        port.perform(.erase, rect: Rect(top: bounds.top, left: bounds.left, bottom: bottom, right: bounds.right))
        port.perform(.paint, rect: Rect(top: bottom - 1, left: bounds.left, bottom: bottom, right: bounds.right))
        guard let fonts else { return }
        var left = bounds.left + 10
        for menu in bar.menus {
            let width = Int16(clamping: port.textWidth(macRoman: menu.title.bytes, fonts: fonts)) &+ 13
            port.move(to: Point(v: bounds.top + 14, h: left &+ 7))
            port.drawText(macRoman: menu.title.bytes, fonts: fonts)
            if menu.menuID == bar.hilitedMenuID {
                port.perform(.invert, rect: Rect(top: bounds.top, left: left, bottom: bottom - 1, right: left &+ width))
            }
            left &+= width
        }
    }

    /// Returns false for a handle that isn't a menu's.
    func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap,
                  fonts: FontRegistry, resources: ResourceChain) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(3)) }
        let short = Int16(truncatingIfNeeded: a[0])
        heap.memory.clearFault()
        do throws(MacError) {
            switch symbol {
            case "NewMenu":
                // NewMenu(menuID, menuTitle).
                let title = try Self.string(at: a[1], heap)
                let handle = heap.newHandle(size: Int32(15 + title.count), clear: true)
                guard handle != 0 else { throw .memoryFull }
                var record = GuestPortCodec.bytes(UInt16(bitPattern: short)) + [UInt8](repeating: 0, count: 8)
                record += [0xFF, 0xFF, 0xFF, 0xFF, UInt8(title.count)] + title
                try heap.memory.write(record, at: try heap.memory.load32(handle))
                menus[handle] = Menu(menuID: short, title: PascalString(bytes: title))
                frame.returnGPR = handle
            case "AppendMenu":
                guard let menu = menus[a[0]] else { return false }
                menu.append(classic: MacRoman.decode(try Self.string(at: a[1], heap)))
            case "AppendResMenu":
                // The named resources of the type in every open resource file. There are no desk
                // accessories, so DRVR adds only a program's own.
                guard let menu = menus[a[0]] else { return false }
                let type = FourCharCode(a[1])
                for open in resources.searched(oneFile: false) {
                    for resource in open.file.resources(ofType: type) {
                        guard let name = resource.name, let first = name.bytes.first,
                              first != UInt8(ascii: "."), first != UInt8(ascii: "%") else { continue }
                        menu.append(MenuItem(classic: name.string[...]))
                    }
                }
            case "InsertMenu":
                guard let menu = menus[a[0]] else { return false }
                bar.insert(menu, beforeID: Int16(truncatingIfNeeded: a[1]))
            case "GetMenuHandle":
                let menu = bar.menu(id: short)
                frame.returnGPR = menus.first { $0.value === menu }?.key ?? 0
            case "GetMenuItemText":
                // Items are numbered from 1; no item gives an empty string.
                guard let menu = menus[a[0]] else { return false }
                let item = Int(Int16(truncatingIfNeeded: a[1])) - 1
                let bytes = menu.items.indices.contains(item) ? Array(menu.items[item].text.bytes.prefix(255)) : []
                try heap.memory.write([UInt8(bytes.count)] + bytes, at: a[2])
            case "HiliteMenu":
                bar.hilite(menuID: short)
                draw(fonts: fonts)
            case "MenuKey":
                // The menu ID in the high half and the item in the low; 0 for no choice. Case doesn't
                // matter: the typed letter is taken as the capital the item names.
                var key = UInt8(truncatingIfNeeded: a[0])
                if (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(key) { key -= 32 }
                let choice = bar.find(key: key)
                if let choice {
                    bar.hilite(menuID: choice.menuID)
                    draw(fonts: fonts)
                }
                frame.returnGPR = choice.map {
                    UInt32(UInt16(bitPattern: $0.menuID)) << 16 | UInt32(UInt16(bitPattern: $0.itemIndex))
                } ?? 0
            default:
                // MenuSelect: with no mouse to follow into a menu, nothing is chosen.
                frame.returnGPR = 0
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }

    private static func string(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> [UInt8] {
        let count = Int(try heap.memory.read(address, count: 1)[0])
        return count == 0 ? [] : try heap.memory.read(address &+ 1, count: count)
    }
}
