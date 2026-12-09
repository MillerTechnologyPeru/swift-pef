import Foundation
import Graphite

/// The guest's menu bar as a host's menu bar shows it: what the menus say, with an identifier for each item
/// that says which choice it is. Equatable so that a change can be noticed.
struct GuestMenuSnapshot: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        var id: Int32
        var text: String
        var isEnabled: Bool
        var isSeparator: Bool
        var isChecked: Bool
        /// The command key's character, "" for none.
        var key: String
    }

    struct Menu: Equatable, Sendable {
        var id: Int32
        var title: String
        var isEnabled: Bool
        var items: [Item]
    }

    var menus: [Menu]

    /// An identifier for a title: the menu's place in the bar, from 1, in the high half.
    static func id(menu: Int) -> Int32 { Int32(menu + 1) << 16 }

    /// An identifier for an item: its menu's, and its number from 1 in the low half.
    static func id(menu: Int, item: Int) -> Int32 { id(menu: menu) | Int32(item + 1) }

    /// The choice an item's identifier stands for, in the bar this was made from; nil for a title or a stale id.
    func choice(for id: Int32) -> MenuSelection? {
        let menuIndex = Int(id >> 16) - 1
        let itemNumber = Int(id & 0xFFFF)
        guard menuIndex >= 0, menuIndex < menus.count, itemNumber > 0 else { return nil }
        guard let menuID = menuIDs[menuIndex] else { return nil }
        return MenuSelection(menuID: menuID, itemIndex: Int16(itemNumber))
    }

    /// The menu IDs, by place in the bar.
    var menuIDs: [Int16?] = []
}

/// Choices made outside the guest, handed to it from whatever thread the host's menu bar runs on.
final class MenuChoiceQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var choices: [MenuSelection] = []

    func push(_ choice: MenuSelection) {
        lock.lock(); defer { lock.unlock() }
        choices.append(choice)
    }

    func take() -> MenuSelection? {
        lock.lock(); defer { lock.unlock() }
        return choices.isEmpty ? nil : choices.removeFirst()
    }
}

extension HeadlessMenuManager {
    var snapshot: GuestMenuSnapshot {
        markSeparators()
        var ids: [Int16?] = []
        let menus = bar.menus.enumerated().map { index, menu -> GuestMenuSnapshot.Menu in
            ids.append(menu.menuID)
            let items = menu.items.enumerated().map { number, item in
                GuestMenuSnapshot.Item(
                    id: GuestMenuSnapshot.id(menu: index, item: number),
                    text: String(decoding: HeadlessMenuManager.displayed(item.text.bytes).map { $0 == 0xC9 ? 0x2E : $0 }, as: UTF8.self),
                    isEnabled: menu.isEnabled && item.isEnabled, isSeparator: item.isSeparator,
                    isChecked: item.mark.rawValue == 0x12,
                    key: item.key == 0 || item.key == 0x1B ? "" : String(UnicodeScalar(item.key)))
            }
            return GuestMenuSnapshot.Menu(id: GuestMenuSnapshot.id(menu: index), title: String(decoding: menu.title.bytes, as: UTF8.self),
                                          isEnabled: menu.isEnabled, items: items)
        }
        var snapshot = GuestMenuSnapshot(menus: menus)
        snapshot.menuIDs = ids
        return snapshot
    }
}

extension ToolboxRuntime {
    /// Tells the observer of the menus if they changed since it was told.
    mutating func publishMenus() {
        guard let menuObserver, let menuManager else { return }
        let snapshot = menuManager.snapshot
        guard snapshot != lastMenuSnapshot else { return }
        lastMenuSnapshot = snapshot
        menuObserver(snapshot)
    }

    /// A choice made outside the guest becomes a click in the menu bar, which the program answers with
    /// MenuSelect, and that answers with the choice.
    mutating func deliverMenuChoice() {
        guard pendingMenuChoice == nil, let choice = menuChoices.take() else { return }
        pendingMenuChoice = choice
        events.post(ClassicEvent(what: 1, message: 0, when: ticks(), location: Point(v: 5, h: 5), modifiers: eventModifiers))
    }
}
