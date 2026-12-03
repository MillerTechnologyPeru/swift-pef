#if os(Linux)
import Foundation
import Glibc

/// Shows the guest's 1-bit screen in a desktop window while it runs, through SDL2 loaded at run time, so
/// BlueBox neither needs SDL to build nor to run without a window. The window's mouse and keyboard don't
/// reach the guest yet; closing it is noticed.
final class GuestScreenWindow {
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

    private let screen: UnsafeRawPointer
    private let width = Int(GuestQuickDrawGlobals.screenBounds.width)
    private let height = Int(GuestQuickDrawGlobals.screenBounds.height)
    private let rowBytes = GuestQuickDrawGlobals.screenRowBytes
    private var shown: [UInt8] = []
    private var pixels: [UInt32]
    /// The eight pixels each screen byte stands for; a set bit is black.
    private let expanded: [UInt32] = (0 ..< 256).flatMap { byte in
        (0 ..< 8).map { byte & (0x80 >> $0) != 0 ? 0xFF00_0000 : 0xFFFF_FFFF }
    }
    private var nextFrame = ContinuousClock.now
    /// Whether the user has asked to close the window.
    private(set) var isClosed = false

    /// `screen` must stay mapped for as long as the window lives. A full-screen window scales the guest's
    /// screen to fit, keeping its shape.
    init(screen: UnsafeRawPointer, title: String, fullScreen: Bool) throws {
        guard let library = dlopen("libSDL2-2.0.so.0", RTLD_NOW) else {
            throw BlueBoxError.invalidArguments("--window needs SDL2 (libSDL2-2.0.so.0)")
        }
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let address = dlsym(library, name) else {
                throw BlueBoxError.invalidArguments("SDL2 has no \(name)")
            }
            return unsafeBitCast(address, to: type)
        }
        let initialize = try symbol("SDL_Init", as: Init.self)
        let createWindow = try symbol("SDL_CreateWindow", as: CreateWindow.self)
        let createRenderer = try symbol("SDL_CreateRenderer", as: CreateRenderer.self)
        let createTexture = try symbol("SDL_CreateTexture", as: CreateTexture.self)
        let getError = try symbol("SDL_GetError", as: GetError.self)
        updateTexture = try symbol("SDL_UpdateTexture", as: UpdateTexture.self)
        copy = try symbol("SDL_RenderCopy", as: Copy.self)
        present = try symbol("SDL_RenderPresent", as: Present.self)
        clear = try symbol("SDL_RenderClear", as: Clear.self)
        let setLogicalSize = try symbol("SDL_RenderSetLogicalSize", as: SetLogicalSize.self)
        pollEvent = try symbol("SDL_PollEvent", as: PollEvent.self)
        quit = try symbol("SDL_Quit", as: Quit.self)

        let video: UInt32 = 0x20, centered: Int32 = 0x2FFF_0000, software: UInt32 = 1
        let argb8888: UInt32 = 0x1636_2004, streaming: Int32 = 1
        // SDL_WINDOW_FULLSCREEN_DESKTOP: the whole screen at its own resolution.
        let flags: UInt32 = fullScreen ? 0x1001 : 0
        guard initialize(video) == 0,
              let window = createWindow(title, centered, centered, Int32(width), Int32(height), flags),
              let renderer = createRenderer(window, -1, software),
              let texture = createTexture(renderer, argb8888, streaming, Int32(width), Int32(height)) else {
            throw BlueBoxError.invalidArguments("--window could not open a window: \(String(cString: getError()))")
        }
        _ = setLogicalSize(renderer, Int32(width), Int32(height))
        self.library = library
        self.renderer = renderer
        self.texture = texture
        self.screen = screen
        pixels = [UInt32](repeating: 0, count: width * height)
    }

    /// Handles the window's events and shows the screen if it has changed, at most 30 times a second
    /// unless `force` is set. The program calls this between the guest's Toolbox calls.
    func refresh(force: Bool = false) {
        guard force || ContinuousClock.now >= nextFrame else { return }
        // Counted from when this finishes, so a slow frame can't make every call draw one.
        defer { nextFrame = ContinuousClock.now + .milliseconds(33) }
        // SDL_Event is at most 56 bytes and starts with its type; only SDL_QUIT (0x100) is acted on.
        var event = [UInt64](repeating: 0, count: 8)
        event.withUnsafeMutableBytes {
            while pollEvent($0.baseAddress!) != 0 {
                if $0.load(as: UInt32.self) == 0x100 { isClosed = true }
            }
        }
        let count = rowBytes * height
        if !force, shown.count == count, shown.withUnsafeBytes({ memcmp($0.baseAddress!, screen, count) }) == 0 {
            return
        }
        shown = [UInt8](UnsafeRawBufferPointer(start: screen, count: count))
        // Eight pixels at a time: pixel by pixel took most of a second a frame in a debug build on a G4.
        // The screen is a whole number of bytes wide.
        pixels.withUnsafeMutableBufferPointer { output in
            expanded.withUnsafeBufferPointer { table in
                shown.withUnsafeBufferPointer { input in
                    var index = 0
                    while index < input.count {
                        memcpy(output.baseAddress! + index * 8, table.baseAddress! + Int(input[index]) * 8, 32)
                        index += 1
                    }
                }
            }
        }
        pixels.withUnsafeBytes { _ = updateTexture(texture, nil, $0.baseAddress!, Int32(width * 4)) }
        _ = clear(renderer)
        _ = copy(renderer, texture, nil, nil)
        present(renderer)
    }

    deinit {
        quit()
        dlclose(library)
    }
}
#endif
