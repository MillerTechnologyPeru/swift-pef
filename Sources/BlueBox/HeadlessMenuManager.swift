import CMORA
import Graphite

/// The guest's menus: Graphite's menu bar and menus, each named in the guest by a handle to a MenuInfo
/// record, and the bar drawn into the screen. The record holds the ID and title; items live here and
/// aren't written to its menuData. MenuSelect drops menus down while the host's input follows the mouse.
/// https://dev.os9.ca/techpubs/mac/Toolbox/Toolbox-114.html
final class HeadlessMenuManager {
    static let barHeight: Int16 = 20

    static let symbols: Set<String> = [
        "NewMenu", "AppendMenu", "AppendResMenu", "InsertMenu", "GetMenuHandle", "GetMenuItemText",
        "HiliteMenu", "MenuKey", "MenuSelect", "GetMenu", "InsertMenuItem", "DeleteMenuItem", "DeleteMenu",
        "DisposeMenu", "SetMenuItemText", "EnableMenuItem", "DisableMenuItem", "IsMenuItemEnabled", "SetItemCmd",
        "GetItemCmd", "SetItemMark", "SetItemStyle", "GetItemStyle", "SetItemIcon", "GetItemIcon",
        "SetMenuItemHierarchicalID", "SetMenuItemTextEncoding", "SetMCEntries", "CalcMenuSize", "InvalMenuBar",
        "CountMItems", "CountMenuItems", "HMGetHelpMenuHandle", "MenuChoice",
        "EnableItem", "DisableItem", "GetNewMBar", "SetMenuBar", "GetMenuBar",
    ]

    let port: Port
    let bar = MenuBar()
    /// MenuChoice: what MenuSelect last chose from, as it answered, the menu ID high and the item low.
    var lastChoice: UInt32 = 0
    /// InvalMenuBar was called: the bar is drawn at the next event call.
    var needsDraw = false
    private var menus: [UInt32: Menu] = [:]
    /// The handles GetMenu gave, by resource ID, so that asking again gives the same one.
    private var resourceMenus: [Int16: UInt32] = [:]
    /// The Help menu's handle, made when a program first asks for it.
    private var helpMenu: UInt32?
    var menuIDs: [Int16] { bar.menus.map(\.menuID) }

    init(screen: GraphicsDevice) {
        port = Port(pixels: screen.pixels)
        port.device = screen
        draw(fonts: nil)
    }

    /// An item whose text is a hyphen divides, however the menu was made: the bar's menus are checked
    /// before one is dropped down.
    func markSeparators() {
        for menu in bar.menus {
            for index in menu.items.indices where menu.items[index].text.bytes == [UInt8(ascii: "-")] {
                menu[index].isSeparator = true
            }
        }
    }

    func clearMenuBar() {
        bar.clear()
    }

    /// DrawMenuBar: the empty bar, and each title in the system font. Each title's room is its width and
    /// 13 pixels, the first starting 10 from the left, as 9.2.2 placed them; the hilited one is inverted.
    func draw(fonts: FontRegistry?) {
        needsDraw = false
        let bounds = port.portRect
        let bottom = min(bounds.bottom, bounds.top + Self.barHeight)
        port.perform(.erase, rect: Rect(top: bounds.top, left: bounds.left, bottom: bottom, right: bounds.right))
        port.perform(.paint, rect: Rect(top: bottom - 1, left: bounds.left, bottom: bottom, right: bounds.right))
        guard let fonts else { return }
        let titles = titleRects(fonts: fonts)
        for menu in bar.menus {
            guard let title = titles[menu.menuID] else { continue }
            if menu.title.bytes == [0x14] {
                // The Apple menu's title is the apple character, which the font doesn't have.
                port.paint(Self.apple, at: Point(v: bounds.top + 4, h: title.left &+ 7), colors: ["#": .black])
            } else {
                port.move(to: Point(v: bounds.top + 14, h: title.left &+ 7))
                port.drawText(macRoman: menu.title.bytes, fonts: fonts)
            }
            if menu.menuID == bar.hilitedMenuID { port.perform(.invert, rect: title) }
        }
    }

    /// The apple, 13 pixels wide and 14 tall.
    static let apple = [
        "......##....",
        "......##.....",
        "...##.#.##...",
        "......##....",
        "......##....",
        "......##....",
        "......##....",
        "......##....",
        "......##....",
        "......##....",
        "......##....",
        "....###.###..",
        ".....##..##..",
    ]

    /// Where each title is in the bar, by menu ID: its width and 13 pixels, the first starting 10 from the left.
    func titleRects(fonts: FontRegistry) -> [Int16: Rect] {
        let bounds = port.portRect
        let bottom = min(bounds.bottom, bounds.top + Self.barHeight)
        var left = bounds.left + 10
        var rects: [Int16: Rect] = [:]
        for menu in bar.menus {
            let width = Int16(clamping: port.textWidth(macRoman: menu.title.bytes, fonts: fonts)) &+ 13
            rects[menu.menuID] = Rect(top: bounds.top, left: left, bottom: bottom - 1, right: left &+ width)
            left &+= width
        }
        return rects
    }

    /// Returns false for a handle that isn't a menu's.
    /// A menu list for the guest: a count and that many menu IDs, as an 'MBAR' has them.
    private func menuList(_ ids: [Int16], _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        let bytes = GuestPortCodec.bytes(UInt16(ids.count)) + ids.flatMap { GuestPortCodec.bytes(UInt16(bitPattern: $0)) }
        let handle = heap.newHandle(size: Int32(bytes.count), clear: false)
        guard handle != 0 else { throw .memoryFull }
        try heap.memory.write(bytes, at: try heap.memory.load32(handle))
        return handle
    }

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
                frame.returnGPR = try handle(for: Menu(menuID: short, title: PascalString(bytes: title)), &heap)
            case "GetMenu":
                // GetMenu(resourceID): nil for a resource that isn't there or isn't a menu.
                frame.returnGPR = 0
                if let handle = resourceMenus[short], menus[handle] != nil {
                    frame.returnGPR = handle
                } else if let bytes = try? resources.get(type: "MENU", id: short).bytes, let menu = try? Menu(bytes: bytes) {
                    let handle = try handle(for: menu, &heap)
                    resourceMenus[short] = handle
                    frame.returnGPR = handle
                }
            case "GetNewMBar":
                // GetNewMBar(menuBarID): an 'MBAR' is a count and that many 'MENU' IDs. Each menu is read as
                // GetMenu reads it, and the list is the bar the handle stands for until SetMenuBar.
                frame.returnGPR = 0
                guard let list = try? resources.get(type: "MBAR", id: short).bytes, list.count >= 2 else { break }
                let count = min(Int(GuestPortCodec.word(list, 0)), (list.count - 2) / 2)
                var ids: [Int16] = []
                for index in 0 ..< count {
                    let id = Int16(bitPattern: GuestPortCodec.word(list, 2 + index * 2))
                    if resourceMenus[id].flatMap({ menus[$0] }) == nil {
                        guard let bytes = try? resources.get(type: "MENU", id: id).bytes,
                              let menu = try? Menu(bytes: bytes) else { continue }
                        resourceMenus[id] = try handle(for: menu, &heap)
                    }
                    ids.append(id)
                }
                frame.returnGPR = try menuList(ids, &heap)
            case "GetMenuBar":
                frame.returnGPR = try menuList(bar.menus.map(\.menuID), &heap)
            case "SetMenuBar":
                // SetMenuBar(menuList): the bar becomes the list's menus, in its order.
                guard a[0] != 0 else { break }
                let size = Int(max(0, heap.handleSize(a[0])))
                let list = try heap.memory.read(heap.memory.load32(a[0]), count: size)
                guard list.count >= 2 else { break }
                bar.clear()
                for index in 0 ..< min(Int(GuestPortCodec.word(list, 0)), (list.count - 2) / 2) {
                    let id = Int16(bitPattern: GuestPortCodec.word(list, 2 + index * 2))
                    guard let menu = menus.values.first(where: { $0.menuID == id }) else { continue }
                    bar.insert(menu, beforeID: 0)
                }
                needsDraw = true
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
            case "InsertMenuItem":
                // InsertMenuItem(menu, itemString, afterItem): the string reads as AppendMenu's does.
                guard let menu = menus[a[0]] else { return false }
                let parsed = Menu(menuID: 0, title: PascalString())
                parsed.append(classic: MacRoman.decode(try Self.string(at: a[1], heap)))
                let after = max(0, Int(Int16(truncatingIfNeeded: a[2])))
                for (offset, item) in parsed.items.enumerated() { menu.insert(item, at: min(after, menu.count - offset) + offset) }
            case "DeleteMenuItem", "SetMenuItemText", "SetItemCmd", "GetItemCmd", "SetItemMark", "SetItemStyle",
                 "GetItemStyle", "SetItemIcon", "GetItemIcon", "IsMenuItemEnabled", "SetMenuItemHierarchicalID",
                 "SetMenuItemTextEncoding":
                // (menu, item, ...), items numbered from 1. A number no item has changes nothing.
                guard let menu = menus[a[0]] else { return false }
                let index = Int(Int16(truncatingIfNeeded: a[1])) - 1
                frame.returnGPR = 0
                guard menu.items.indices.contains(index) else { break }
                switch symbol {
                case "DeleteMenuItem": menu.remove(at: index)
                case "SetMenuItemText": menu[index].text = PascalString(bytes: try Self.string(at: a[2], heap))
                case "SetItemCmd": menu[index].key = UInt8(truncatingIfNeeded: a[2])
                case "GetItemCmd": try heap.memory.write(GuestPortCodec.bytes(UInt16(menu[index].key)), at: a[2])
                case "SetItemMark": menu[index].mark = MenuMark(rawValue: UInt16(a[2] & 0xFF))
                case "SetItemStyle": menu[index].style = MenuItemStyle(rawValue: UInt8(truncatingIfNeeded: a[2]))
                case "GetItemStyle": try heap.memory.write([menu[index].style.rawValue], at: a[2])
                case "SetItemIcon": menu[index].icon = UInt8(truncatingIfNeeded: a[2])
                case "GetItemIcon": try heap.memory.write(GuestPortCodec.bytes(UInt16(menu[index].icon)), at: a[2])
                case "IsMenuItemEnabled": frame.returnGPR = menu.isEnabled(at: index) ? 1 : 0
                case "SetMenuItemHierarchicalID": menu[index].submenuID = Int16(truncatingIfNeeded: a[2])
                default: break // Every item's text is drawn as MacRoman.
                }
            case "EnableMenuItem", "DisableMenuItem", "EnableItem", "DisableItem":
                // Item 0 is the whole menu.
                guard let menu = menus[a[0]] else { return false }
                let index = Int(Int16(truncatingIfNeeded: a[1])) - 1
                if index < 0 {
                    menu.isEnabled = symbol.hasPrefix("Enable")
                } else if menu.items.indices.contains(index) {
                    menu.setEnabled(symbol.hasPrefix("Enable"), at: index)
                }
            case "HMGetHelpMenuHandle":
                // HMGetHelpMenuHandle(mh): the system's Help menu, ID -16490, which programs add items to.
                if helpMenu == nil {
                    helpMenu = try handle(for: Menu(menuID: -16490, title: PascalString("Help")), &heap)
                }
                try heap.memory.write(GuestPortCodec.bytes(helpMenu!), at: a[0])
                frame.returnGPR = 0
            case "CountMItems", "CountMenuItems":
                guard let menu = menus[a[0]] else { return false }
                frame.returnGPR = UInt32(menu.count)
            case "DeleteMenu":
                bar.remove(menuID: short)
            case "DisposeMenu":
                guard menus.removeValue(forKey: a[0]) != nil else { return false }
                resourceMenus = resourceMenus.filter { $0.value != a[0] }
                heap.disposeHandle(a[0])
            case "InvalMenuBar":
                // The bar is drawn again the next time the program looks for an event, as the classic did.
                needsDraw = true
            case "SetMCEntries", "CalcMenuSize":
                // No menu colors or measured menus are kept, and the bar is drawn when DrawMenuBar asks.
                break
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
            case "MenuChoice":
                frame.returnGPR = lastChoice
            default:
                // MenuSelect follows the mouse, so the runtime runs it (`menuSelect`); with no mouse to follow
                // into a menu, nothing is chosen.
                frame.returnGPR = 0
            }
        } catch {
            // A refused access is the runner's fault to report.
            heap.keepMemoryFault()
        }
        return true
    }

    /// A handle to a MenuInfo record naming the menu: its ID, no size yet, all items enabled, its title.
    /// The menu a handle stands for.
    func menu(_ handle: UInt32) -> Menu? { menus[handle] }

    private func handle(for menu: Menu, _ heap: inout GuestHeap) throws(MacError) -> UInt32 {
        let title = menu.title.bytes
        let handle = heap.newHandle(size: Int32(15 + title.count), clear: true)
        guard handle != 0 else { throw .memoryFull }
        var record = GuestPortCodec.bytes(UInt16(bitPattern: menu.menuID)) + [UInt8](repeating: 0, count: 8)
        record += [0xFF, 0xFF, 0xFF, 0xFF, UInt8(title.count)] + title
        try heap.memory.write(record, at: try heap.memory.load32(handle))
        menus[handle] = menu
        return handle
    }

    private static func string(at address: UInt32, _ heap: GuestHeap) throws(MacError) -> [UInt8] {
        let count = Int(try heap.memory.read(address, count: 1)[0])
        return count == 0 ? [] : try heap.memory.read(address &+ 1, count: count)
    }
}
