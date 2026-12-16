#if os(Linux)
import Glibc
import GraphiteSound

/// Plays through SDL2, loaded at run time as the window is. SDL asks for each block on its own thread.
final class SDLAudioOutput: AudioOutput, @unchecked Sendable {
    let sampleRate = 44100
    private var render: (@Sendable (UnsafeMutableBufferPointer<Float>) -> Void)?
    private var device: UInt32 = 0
    private let library: UnsafeMutableRawPointer

    private struct Spec {
        var frequency: Int32 = 44100
        var format: UInt16
        var channels: UInt8 = 2
        var silence: UInt8 = 0
        var samples: UInt16 = 4096
        var padding: UInt16 = 0
        var size: UInt32 = 0
        var callback: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Void)?
        var userData: UnsafeMutableRawPointer?
    }

    private typealias Initialize = @convention(c) (UInt32) -> Int32
    private typealias Open = @convention(c) (UnsafePointer<CChar>?, Int32, UnsafeRawPointer, UnsafeMutableRawPointer?,
                                             Int32) -> UInt32
    private typealias Pause = @convention(c) (UInt32, Int32) -> Void
    private typealias Close = @convention(c) (UInt32) -> Void

    init?() {
        guard let library = dlopen("libSDL2-2.0.so.0", RTLD_NOW) else { return nil }
        self.library = library
    }

    private func symbol<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(library, name).map { unsafeBitCast($0, to: type) }
    }

    func start(render: @escaping @Sendable (UnsafeMutableBufferPointer<Float>) -> Void) {
        self.render = render
        guard let initialize = symbol("SDL_InitSubSystem", as: Initialize.self),
              let open = symbol("SDL_OpenAudioDevice", as: Open.self),
              let pause = symbol("SDL_PauseAudioDevice", as: Pause.self), initialize(0x10) == 0 else { return }
        // AUDIO_F32 in the host's byte order.
        var spec = Spec(format: UInt16(1).bigEndian == 1 ? 0x9120 : 0x8120)
        spec.userData = Unmanaged.passUnretained(self).toOpaque()
        spec.callback = { userData, stream, count in
            guard let userData, let stream else { return }
            let output = Unmanaged<SDLAudioOutput>.fromOpaque(userData).takeUnretainedValue()
            let samples = UnsafeMutableRawPointer(stream).bindMemory(to: Float.self, capacity: Int(count) / 4)
            output.render?(UnsafeMutableBufferPointer(start: samples, count: Int(count) / 4))
        }
        device = withUnsafeBytes(of: &spec) { open(nil, 0, $0.baseAddress!, nil, 0) }
        if device != 0 { pause(device, 0) }
    }

    func stop() {
        if device != 0 { symbol("SDL_CloseAudioDevice", as: Close.self)?(device) }
        device = 0
        render = nil
    }
}
#endif
