#if DBusMenus && os(Linux)
import CacaoDBusMenu
import Foundation
import DBus

/// Serves the guest's menus to the desktop's menu bar, as Cacao apps and Perry do: the menus are at
/// `/MenuBar` on the session bus, and the bus name made from `appID` lets a menu bar that knows only the
/// focused window's `app_id` find them. A click on an item is queued for the guest, which hears it as a
/// click in its menu bar that MenuSelect answers. With no session bus nothing is served.
final class GuestMenuBarService: @unchecked Sendable {
    private let choices: MenuChoiceQueue
    private let lock = NSLock()
    private var snapshot = GuestMenuSnapshot(menus: [])
    private var exporter: DBusMenuExporter?
    private var pending: GuestMenuSnapshot?
    private var busName: String?

    /// Where the menus are served, once the bus is reached: what a window is tied to.
    var address: (service: String, path: String)? {
        lock.withLock { busName }.map { ($0, AppMenuDiscovery.path.rawValue) }
    }

    init(appID: String, choices: MenuChoiceQueue) {
        self.choices = choices
        Task.detached { [self] in await run(appID: appID) }
    }

    /// Serves newer menus; the latest published before the bus is reached is served once it is.
    func publish(_ menus: GuestMenuSnapshot) {
        let exporter = lock.withLock { () -> DBusMenuExporter? in
            snapshot = menus
            pending = menus
            return self.exporter
        }
        guard let exporter else { return }
        Task { await exporter.update(Self.tree(of: menus)) }
    }

    private func run(appID: String) async {
        guard let connection = try? await DBusConnection.connect(to: .session) else { return }
        let exporter = DBusMenuExporter(connection: connection, menu: .root([])) { [weak self] event in
            guard event.kind == .clicked, let self else { return }
            let choice = self.lock.withLock { self.snapshot.choice(for: event.id) }
            if let choice { self.choices.push(choice) }
        }
        await exporter.export()
        let latest = lock.withLock { () -> GuestMenuSnapshot? in
            self.exporter = exporter
            defer { pending = nil }
            return pending
        }
        if let latest { await exporter.update(Self.tree(of: latest)) }
        _ = try? await AppMenuDiscovery.claimName(forAppID: appID, on: connection)
        if let name = await connection.uniqueName {
            lock.withLock { busName = name.rawValue }
        }
    }

    /// The bar as a menu tree: a submenu for each menu, its items inside.
    static func tree(of snapshot: GuestMenuSnapshot) -> DBusMenuItem {
        .root(snapshot.menus.map { menu in
            DBusMenuItem(id: menu.id, title: menu.title, isEnabled: menu.isEnabled, children: menu.items.map { item in
                if item.isSeparator { return .separator(id: item.id) }
                var entry = DBusMenuItem(id: item.id, title: item.text, isEnabled: item.isEnabled,
                                         shortcut: item.key.first.map { DBusMenuShortcut(character: Character($0.lowercased()), modifiers: [.control]) })
                if item.isChecked { entry.toggleType = .checkmark; entry.toggleState = .on }
                return entry
            })
        })
    }
}
#endif
