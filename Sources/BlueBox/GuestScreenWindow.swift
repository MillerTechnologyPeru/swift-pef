#if os(Linux)
#if DBusMenus && os(Linux)
import CacaoWayland
#endif
import Foundation
import Glibc
import Graphite

/// Shows the guest in a desktop window while it runs, through SDL2 loaded at run time, so BlueBox neither
/// needs SDL to build nor to run without a window. The window is the program's frontmost window: its
/// content at its own size under its title, with the desktop's own frame around it, and none until the
/// program shows one. Asked to by the environment, it is the whole of the guest's screen, its desktop,
/// instead. On a Wayland session it is a Wayland window, not an X one. Its left button, pointer and keys are
/// collected for the guest, and closing it is noticed.
final class GuestScreenWindow {
    /// What the window shows, which `BLUEBOX_DESKTOP` chooses.
    enum Presentation: Equatable {
        /// The program's frontmost window: the variable unset, empty or 0.
        case application
        /// The guest's whole screen at its own size.
        case desktop
        /// The guest's screen scaled to fill the display, keeping its shape: the variable `fullscreen`.
        case fullScreenDesktop

        init(environment value: String?) {
            self = switch value {
            case nil, "", "0": .application
            case "fullscreen": .fullScreenDesktop
            default: .desktop
            }
        }
    }

    private typealias Init = @convention(c) (UInt32) -> Int32
    private typealias CreateWindow = @convention(c) (UnsafePointer<CChar>, Int32, Int32, Int32, Int32, UInt32)
        -> OpaquePointer?
    private typealias CreateRenderer = @convention(c) (OpaquePointer, Int32, UInt32) -> OpaquePointer?
    private typealias CreateTexture = @convention(c) (OpaquePointer, UInt32, Int32, Int32, Int32) -> OpaquePointer?
    private typealias UpdateTexture = @convention(c) (OpaquePointer, UnsafeRawPointer?, UnsafeRawPointer, Int32) -> Int32
    private typealias Copy = @convention(c) (OpaquePointer, OpaquePointer, UnsafeRawPointer?, UnsafeRawPointer?) -> Int32
    private typealias Present = @convention(c) (OpaquePointer) -> Void
    private typealias Clear = @convention(c) (OpaquePointer) -> Int32
    private typealias SetLogicalSize = @convention(c) (OpaquePointer, Int32, Int32) -> Int32
    private typealias PollEvent = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias Quit = @convention(c) () -> Void
    private typealias SetWindowSize = @convention(c) (OpaquePointer, Int32, Int32) -> Void
    private typealias SetWindowTitle = @convention(c) (OpaquePointer, UnsafePointer<CChar>) -> Void
    private typealias ShowWindow = @convention(c) (OpaquePointer) -> Void
    private typealias GetError = @convention(c) () -> UnsafePointer<CChar>

    private let library: UnsafeMutableRawPointer
    private let renderer: OpaquePointer
    private let texture: OpaquePointer
    private let updateTexture: UpdateTexture
    private let copy: Copy
    private let present: Present
    private let clear: Clear
    private let pollEvent: PollEvent
    private let quit: Quit
    private let window: OpaquePointer
    private let setLogicalSize: SetLogicalSize
    private let setWindowSize: SetWindowSize
    private let setWindowTitle: SetWindowTitle
    private let showWindow: ShowWindow
    private let presentation: Presentation
    /// The part of the screen the window shows, as SDL_Rect has it (x, y, w, h), and its title.
    private var source: [Int32] = []
    private var title: [UInt8]?

    private let screen: UnsafeRawPointer
    private let width = Int(GuestQuickDrawGlobals.screenBounds.width)
    private let height = Int(GuestQuickDrawGlobals.screenBounds.height)
    private let rowBytes = GuestQuickDrawGlobals.screenRowBytes
    private var shown: [UInt8] = []
    private var nextFrame = ContinuousClock.now
    /// Whether the user has asked to close the window.
    private(set) var isClosed = false
    /// The mouse and key input not yet taken.
    private var pending: [HostInput] = []

    /// `screen` must stay mapped for as long as the window lives. A window for the program's own stays
    /// hidden until `refresh` is given one of them, and `title` is only its name until then.
    init(screen: UnsafeRawPointer, title: String, presentation: Presentation) throws {
        guard let library = dlopen("libSDL2-2.0.so.0", RTLD_NOW) else {
            throw BlueBoxError.invalidArguments("--window needs SDL2 (libSDL2-2.0.so.0)")
        }
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let address = dlsym(library, name) else {
                throw BlueBoxError.invalidArguments("SDL2 has no \(name)")
            }
            return unsafeBitCast(address, to: type)
        }
        // SDL 2 takes X, through Xwayland, over Wayland when a session has both.
        if getenv("WAYLAND_DISPLAY") != nil { setenv("SDL_VIDEODRIVER", "wayland", 0) }
        let initialize = try symbol("SDL_Init", as: Init.self)
        let createWindow = try symbol("SDL_CreateWindow", as: CreateWindow.self)
        let createRenderer = try symbol("SDL_CreateRenderer", as: CreateRenderer.self)
        let createTexture = try symbol("SDL_CreateTexture", as: CreateTexture.self)
        let getError = try symbol("SDL_GetError", as: GetError.self)
        updateTexture = try symbol("SDL_UpdateTexture", as: UpdateTexture.self)
        copy = try symbol("SDL_RenderCopy", as: Copy.self)
        present = try symbol("SDL_RenderPresent", as: Present.self)
        clear = try symbol("SDL_RenderClear", as: Clear.self)
        setLogicalSize = try symbol("SDL_RenderSetLogicalSize", as: SetLogicalSize.self)
        setWindowSize = try symbol("SDL_SetWindowSize", as: SetWindowSize.self)
        setWindowTitle = try symbol("SDL_SetWindowTitle", as: SetWindowTitle.self)
        showWindow = try symbol("SDL_ShowWindow", as: ShowWindow.self)
        pollEvent = try symbol("SDL_PollEvent", as: PollEvent.self)
        quit = try symbol("SDL_Quit", as: Quit.self)

        let video: UInt32 = 0x20, centered: Int32 = 0x2FFF_0000, software: UInt32 = 1
        // SDL_PIXELFORMAT_RGB888: a host word of an unused byte, red, green and blue, which on this big-endian
        // host is the guest's own pixel.
        let rgb888: UInt32 = 0x1616_1804, streaming: Int32 = 1
        // SDL_WINDOW_HIDDEN, or SDL_WINDOW_FULLSCREEN_DESKTOP: the whole display at its own resolution.
        // The renderer is made now either way, before low memory is mapped.
        let flags: UInt32 = switch presentation {
        case .application: 0x8
        case .desktop: 0
        case .fullScreenDesktop: 0x1001
        }
        guard initialize(video) == 0,
              let window = createWindow(title, centered, centered, Int32(width), Int32(height), flags),
              let renderer = createRenderer(window, -1, software),
              let texture = createTexture(renderer, rgb888, streaming, Int32(width), Int32(height)) else {
            throw BlueBoxError.invalidArguments("--window could not open a window: \(String(cString: getError()))")
        }
        _ = setLogicalSize(renderer, Int32(width), Int32(height))
        self.library = library
        self.renderer = renderer
        self.texture = texture
        self.screen = screen
        self.window = window
        self.presentation = presentation
    }

    #if DBusMenus && os(Linux)
    private var menuService: GuestMenuBarService?
    private var menuManager: OpaquePointer?
    private var windowMenu: OpaquePointer?

    /// Ties the window to the guest's menus with the compositor's appmenu protocol, as Cacao's windows are,
    /// so its menu bar shows them while the window has focus. Waits until they are served.
    func showsMenus(of service: GuestMenuBarService) {
        menuService = service
    }

    private func tieMenu() {
        // A window for the program's own is tied once it is shown.
        guard windowMenu == nil, presentation != .application || !source.isEmpty,
              let service = menuService, let address = service.address else { return }
        // Asked once: a compositor without the protocol still has the bus name to go by.
        menuService = nil
        // SDL_SysWMinfo: the version asked with, the subsystem, then for Wayland the display and surface.
        typealias GetInfo = @convention(c) (OpaquePointer, UnsafeMutableRawPointer) -> Int32
        guard let symbol = dlsym(library, "SDL_GetWindowWMInfo") else { return }
        var info = [UInt64](repeating: 0, count: 16)
        info.withUnsafeMutableBytes { bytes in
            bytes[0] = 2
            bytes[1] = 32
            guard unsafeBitCast(symbol, to: GetInfo.self)(window, bytes.baseAddress!) != 0,
                  bytes.load(fromByteOffset: 4, as: Int32.self) == 6 else { return }
            let union = max(8, MemoryLayout<UnsafeRawPointer>.stride)
            let pointer = MemoryLayout<UnsafeRawPointer>.stride
            guard let display = bytes.load(fromByteOffset: union, as: UnsafeMutableRawPointer?.self),
                  let surface = bytes.load(fromByteOffset: union + pointer, as: UnsafeMutableRawPointer?.self),
                  let manager = cacao_wayland_appmenu_manager_create(display) else { return }
            menuManager = manager
            windowMenu = cacao_wayland_appmenu_create(manager, surface, address.service, address.path)
        }
    }
    #endif

    /// Collects the window's input and notices a request to close it.
    func poll() {
        #if DBusMenus && os(Linux)
        tieMenu()
        #endif
        // SDL_Event is at most 56 bytes and starts with its type; SDL_QUIT is 0x100.
        var event = [UInt64](repeating: 0, count: 8)
        // The renderer's logical size makes the mouse's place one within the part of the screen shown.
        let origin = source.isEmpty ? Point.zero : Point(v: Int16(source[1]), h: Int16(source[0]))
        event.withUnsafeMutableBytes {
            while pollEvent($0.baseAddress!) != 0 {
                if $0.load(as: UInt32.self) == 0x100 { isClosed = true }
                pending += HostKeys.input(sdlEvent: UnsafeRawBufferPointer($0), origin: origin)
            }
        }
    }

    /// The input collected since the last time.
    func takeInput() -> [HostInput] {
        defer { pending = [] }
        return pending
    }

    var hasInput: Bool { !pending.isEmpty }

    /// Handles the window's events and shows the screen if it has changed, at most 30 times a second
    /// unless `force` is set. The program calls this between the guest's Toolbox calls. `front` is the
    /// program's frontmost window.
    func refresh(front: (content: Rect, title: [UInt8])?, force: Bool = false) {
        guard force || ContinuousClock.now >= nextFrame else { return }
        // Counted from when this finishes, so a slow frame can't make every call draw one.
        defer { nextFrame = ContinuousClock.now + .milliseconds(33) }
        poll()
        var force = force
        if presentation == .application, let front, follow(front) { force = true }
        let count = rowBytes * height
        if !force, shown.count == count, shown.withUnsafeBytes({ memcmp($0.baseAddress!, screen, count) }) == 0 {
            return
        }
        shown = [UInt8](UnsafeRawBufferPointer(start: screen, count: count))
        _ = shown.withUnsafeBytes { updateTexture(texture, nil, $0.baseAddress!, Int32(rowBytes)) }
        _ = clear(renderer)
        if source.isEmpty {
            _ = copy(renderer, texture, nil, nil)
        } else {
            _ = source.withUnsafeBytes { copy(renderer, texture, $0.baseAddress, nil) }
        }
        present(renderer)
    }

    /// Makes the window the program's: its size, title and place on the guest's screen, as far as the
    /// window is on it. Returns whether the part of the screen shown changed.
    private func follow(_ front: (content: Rect, title: [UInt8])) -> Bool {
        let content = front.content
        let left = max(0, Int32(content.left)), top = max(0, Int32(content.top))
        let right = min(Int32(width), Int32(content.right)), bottom = min(Int32(height), Int32(content.bottom))
        guard right > left, bottom > top else { return false }
        if front.title != title {
            title = front.title
            let text = String(bytes: front.title, encoding: .macOSRoman) ?? ""
            text.withCString { setWindowTitle(window, $0) }
        }
        let area = [left, top, right - left, bottom - top]
        guard area != source else { return false }
        let isFirst = source.isEmpty
        if isFirst || area[2] != source[2] || area[3] != source[3] {
            setWindowSize(window, area[2], area[3])
            _ = setLogicalSize(renderer, area[2], area[3])
        }
        if isFirst { showWindow(window) }
        source = area
        return true
    }

    deinit {
        #if DBusMenus && os(Linux)
        cacao_wayland_appmenu_destroy(windowMenu)
        cacao_wayland_appmenu_manager_destroy(menuManager)
        #endif
        quit()
        dlclose(library)
    }
}
#endif
