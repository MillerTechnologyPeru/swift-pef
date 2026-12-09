import CMORA
import Graphite

/// MenuSelect follows the mouse, so it runs here with the host's input, as DragWindow does. Pressed in the
/// menu bar, it drops the menu under the pointer down, moves from one menu to the next as the pointer does,
/// and answers the item the button is released on: the menu ID in the high half, the item in the low, or 0
/// for none. A click on a title that is released there leaves the menu open for the next click. The title of a
/// menu that was chosen from stays inverted until the program calls HiliteMenu(0).
extension ToolboxRuntime {
    /// MenuSelect(startPt). Returns false when no menu bar has been made.
    mutating func menuSelect(frame: inout MORAInvocationFrame) -> Bool {
        guard let menuManager else { return false }
        let fonts = initializeFonts()
        let start = Point(v: Int16(truncatingIfNeeded: frame.gpr.0 >> 16), h: Int16(truncatingIfNeeded: frame.gpr.0))
        // A choice made outside the guest answers at once, with its title hilited as a chosen one's is.
        if let choice = pendingMenuChoice {
            pendingMenuChoice = nil
            menuManager.bar.hilite(menuID: choice.menuID)
            menuManager.lastChoice = UInt32(UInt16(bitPattern: choice.menuID)) << 16 | UInt32(UInt16(bitPattern: choice.itemIndex))
            frame.returnGPR = menuManager.lastChoice
            menuManager.draw(fonts: fonts)
            return true
        }
        menuManager.markSeparators()
        let titles = menuManager.titleRects(fonts: fonts)
        var tracker = MenuTracker(menuBar: menuManager.bar, titles: titles) { menu in
            menuManager.dropdownBounds(of: menu, title: titles[menu.menuID] ?? .zero, fonts: fonts)
        }
        var shown: (menu: Menu, item: Int?, dropdown: MenuDropdown)?
        /// Redraws what the tracker says is open.
        func show() {
            let item = tracker.hilitedItem
            if let current = shown, current.menu === tracker.openMenu, current.item == item { return }
            if let current = shown { menuManager.close(current.dropdown) }
            shown = nil
            menuManager.draw(fonts: fonts)
            guard let menu = tracker.openMenu else { return }
            let bounds = menuManager.dropdownBounds(of: menu, title: titles[menu.menuID] ?? .zero, fonts: fonts)
            if let dropdown = menuManager.open(menu, bounds: bounds, hilited: item, fonts: fonts) {
                shown = (menu, item, dropdown)
            }
        }
        /// More of the host's input, or false when there is none to come.
        func follow() -> Bool {
            guard let more = waitForInput() else { return false }
            for event in more { receive(event) }
            return true
        }

        var answer: MenuSelection?
        _ = tracker.mouseDown(at: start)
        tracker.move(to: input.buttonDown ? input.mouse : start)
        show()
        while answer == nil {
            if input.buttonDown {
                guard follow() else { answer = MenuSelection.none; break }
                tracker.move(to: input.mouse)
                show()
            } else {
                // Released: a choice ends it, but a click on the title leaves the menu open until the next press.
                answer = tracker.mouseUp(at: input.mouse == .zero ? start : input.mouse)
                show()
                while answer == nil, !input.buttonDown {
                    guard follow() else { answer = MenuSelection.none; break }
                    tracker.move(to: input.mouse)
                    show()
                }
                if answer == nil { answer = tracker.mouseDown(at: input.mouse) }
                show()
            }
        }
        if let shown { menuManager.close(shown.dropdown) }
        let selection = answer ?? .none
        // MenuChoice answers with the last item the pointer was on, as the tracker kept it.
        let choice = tracker.menuChoice
        menuManager.lastChoice = UInt32(UInt16(bitPattern: choice.menuID)) << 16 | UInt32(UInt16(bitPattern: choice.itemIndex))
        frame.returnGPR = UInt32(UInt16(bitPattern: selection.menuID)) << 16 | UInt32(UInt16(bitPattern: selection.itemIndex))
        menuManager.draw(fonts: fonts)
        return true
    }
}
