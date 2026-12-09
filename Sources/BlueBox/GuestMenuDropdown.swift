import Graphite

/// A menu dropped down from its title: drawn over the screen, with the pixels it covers kept to put back.
/// Mac OS 9.2.2's menus weren't captured, so the look is the standard definition's sizes, a white menu in a
/// black frame with a shadow, the item under the pointer inverted.
struct MenuDropdown {
    let menu: Menu
    /// The items' area.
    let bounds: Rect
    let saved: [UInt32]
    let covered: Rect

    /// The frame, one pixel around the items, and the shadow past it.
    static func area(of bounds: Rect) -> Rect {
        Rect(top: bounds.top - 1, left: bounds.left - 1, bottom: bounds.bottom + 2, right: bounds.right + 2)
    }
}

extension HeadlessMenuManager {
    /// The font has no ellipsis or command key glyph, so an ellipsis is drawn as three periods.
    static func displayed(_ text: [UInt8]) -> [UInt8] {
        text.flatMap { $0 == 0xC9 ? [UInt8(ascii: "."), UInt8(ascii: "."), UInt8(ascii: ".")] : [$0] }
    }

    private static let commandKey = [
        ".#.....#.",
        "#.#...#.#",
        ".#######.",
        "..#...#..",
        "..#...#..",
        ".#######.",
        "#.#...#.#",
        ".#.....#.",
    ]

    private static let checkMark = [
        ".......#",
        "......##",
        ".....##.",
        "#...##..",
        "##.##...",
        ".###....",
        "..#.....",
    ]

    /// Where a menu is when it is open: under its title, kept on the screen.
    func dropdownBounds(of menu: Menu, title: Rect, fonts: FontRegistry) -> Rect {
        let screen = port.portRect
        var width = menu.definition.menuWidth(of: menu.items, attributes: menu.attributes) {
            Int16(clamping: self.port.textWidth(macRoman: Self.displayed($0.bytes), fonts: fonts))
        }
        // The command key's glyph and its letter take more than the definition's column.
        if menu.items.contains(where: { $0.key != 0 && $0.key != 0x1B }) { width += 14 }
        let height = menu.definition.menuHeight(of: menu.items)
        let left = max(screen.left + 1, min(title.left, screen.right - width - 3))
        return Rect(top: Self.barHeight + 1, left: left, bottom: Self.barHeight + 1 + height, right: left + width)
    }

    /// Draws a menu, keeping what it covers.
    func open(_ menu: Menu, bounds: Rect, hilited: Int?, fonts: FontRegistry) -> MenuDropdown? {
        guard let pixels = port.pixels else { return nil }
        let covered = MenuDropdown.area(of: bounds)
        var saved: [UInt32] = []
        for v in covered.top ..< covered.bottom {
            for h in covered.left ..< covered.right { saved.append(pixels.value(at: Point(v: v, h: h)) ?? 0) }
        }
        let dropdown = MenuDropdown(menu: menu, bounds: bounds, saved: saved, covered: covered)
        draw(dropdown, hilited: hilited, fonts: fonts)
        return dropdown
    }

    /// Puts back what a menu covered.
    func close(_ dropdown: MenuDropdown) {
        guard let pixels = port.pixels else { return }
        let area = dropdown.covered
        var index = 0
        for v in area.top ..< area.bottom {
            for h in area.left ..< area.right {
                pixels.setValue(dropdown.saved[index], at: Point(v: v, h: h))
                index += 1
            }
        }
    }

    /// Draws the menu's frame, shadow and items.
    func draw(_ dropdown: MenuDropdown, hilited: Int?, fonts: FontRegistry) {
        let menu = dropdown.menu, bounds = dropdown.bounds
        let frame = Rect(top: bounds.top - 1, left: bounds.left - 1, bottom: bounds.bottom + 1, right: bounds.right + 1)
        let black = RGBColor.black
        port.paint(Rect(top: frame.top + 2, left: frame.right, bottom: frame.bottom + 1, right: frame.right + 1), color: black)
        port.paint(Rect(top: frame.bottom, left: frame.left + 2, bottom: frame.bottom + 1, right: frame.right + 1), color: black)
        port.paint(frame, color: black)
        port.paint(bounds, color: .white)
        let definition = menu.definition
        let items = menu.items
        let hasMarks = items.contains { $0.mark != .none }
        for (index, item) in items.enumerated() {
            let rect = definition.itemRect(at: index, in: bounds, items: items)
            if item.isSeparator {
                port.paint(Rect(top: rect.top + 2, left: rect.left + 1, bottom: rect.top + 3, right: rect.right - 1),
                           color: RGBColor(red: 0x8888, green: 0x8888, blue: 0x8888))
                continue
            }
            let enabled = menu.isEnabled && item.isEnabled
            port.foreColor = enabled ? .black : RGBColor(red: 0x8888, green: 0x8888, blue: 0x8888)
            let base = rect.top + 12
            let colors: [Character: RGBColor] = ["#": port.foreColor]
            // Only a check mark is drawn of the marks; the font has no glyph for the rest.
            if item.mark.rawValue == 0x12 { port.paint(Self.checkMark, at: Point(v: rect.top + 4, h: rect.left + 4), colors: colors) }
            port.move(to: Point(v: base, h: rect.left + (hasMarks ? 18 : 2)))
            port.drawText(macRoman: Self.displayed(item.text.bytes), fonts: fonts)
            if item.key != 0, item.key != 0x1B {
                port.paint(Self.commandKey, at: Point(v: rect.top + 4, h: rect.right - 24), colors: colors)
                port.move(to: Point(v: base, h: rect.right - 13))
                port.drawText(macRoman: [item.key], fonts: fonts)
            }
            if index == hilited { port.perform(.invert, rect: rect) }
        }
        port.foreColor = .black
    }
}
