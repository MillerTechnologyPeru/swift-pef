import ArgumentParser
import Foundation
import PEFKit
import Graphite
import CMORA
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

extension BlueBoxEntry: ExpressibleByArgument {}

/// Runs a PEF application, or a MacBinary file holding one.
@main
struct BlueBoxCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bluebox",
        abstract: "Run a PowerPC PEF application, or a MacBinary file holding one."
    )

    @Option(help: "The most instructions to interpret before stopping (100000 by default; not with native execution).")
    var maxInstructions: Int?

    @Option(help: "The entry point to call: main, init or term.")
    var entry: BlueBoxEntry = .main

    @Option(help: "Write the screen to this file as a PPM image when the run ends.")
    var framebuffer: String?

    @Option(help: """
        Give the program input from this file, a step on each line: "type y=x^2", "key return", \
        "click 520 440" (h v on the screen), "wait 20" and "snapshot shot.ppm" (not with native execution).
        """)
    var inputScript: String?

    @Flag(help: """
        Show the program's window on the desktop while it runs (native PPC32 Linux, with SDL2). \
        BLUEBOX_DESKTOP=1 shows the guest's whole screen instead, and =fullscreen fills the display with it.
        """)
    var window = false

    @Flag(help: """
        Draw text in this computer's fonts: Times, Geneva and the other families by their names or the \
        nearest it has. The system font stays the built-in one. Without this every family is drawn with it.
        """)
    var hostFonts = false

    @Flag(help: "Mount the rest of the application's folder beside it, read-only, for a program with data files.")
    var mountFolder = false

    @Flag(help: """
        Let the program write to low memory, as Mac OS 9 does, for one that writes through a null pointer \
        and goes on (native PPC32 Linux).
        """)
    var writableLowMemory = false

    @Flag(help: "Print each Toolbox import as it is called.")
    var traceImports = false

    @Flag(help: "Answer zero to a call BlueBox does not serve and go on, naming each such call once.")
    var keepGoing = false

    @Flag(help: """
        List what the programs import and which calls BlueBox does not serve, without running them. \
        A folder stands for every program in it.
        """)
    var reportImports = false

    @Argument(help: "The PEF or MacBinary file. With --report-imports, any number of files and folders.")
    var paths: [String]

    var path: String { paths[0] }

    func validate() throws {
        if paths.isEmpty { throw ValidationError("Missing the PEF or MacBinary file") }
        if !reportImports, paths.count > 1 {
            throw ValidationError("Only --report-imports takes more than one file")
        }
        if let maxInstructions, maxInstructions <= 0 {
            throw ValidationError("Instruction limit must be a positive integer")
        }
    }

    func run() throws {
        if reportImports {
            let (reports, skipped) = ImportReport.load(paths: paths)
            for report in reports { print(report.text) }
            if reports.count > 1 || reports.contains(where: { $0.count(.unserved) > 0 }) {
                print(ImportReport.summary(reports))
            }
            for line in skipped { FileHandle.standardError.write(Data("bluebox: \(line)\n".utf8)) }
            Foundation.exit(reports.isEmpty ? 2 : 0)
        }
        let limit = maxInstructions ?? 100_000
        let framebufferPath = framebuffer
        do {
            let application = try BlueBoxApplication.load(path: path)
            let file = GuestFile(name: FileNames.specName(URL(fileURLWithPath: path).lastPathComponent, id: 16),
                                 dataFork: Array(application.dataFork), resourceFork: application.resourceFork ?? [])
            let folder = mountFolder ? try GuestFile.siblings(ofApplication: path) : []
            #if arch(powerpc)
            guard maxInstructions == nil else {
                throw BlueBoxError.invalidArguments("Native PPC32 execution does not support instruction limits")
            }
            var unsupported: GuestImport?
            let toolboxMemory = try NativeToolboxMemory()
            // Not required to launch: only a program that reads a low-memory global needs it.
            func mapLowMemory() {
                if !NativeToolbox.mapLowMemory(writable: writableLowMemory) {
                    FileHandle.standardError.write(Data(("bluebox: no low memory (vm.mmap_min_addr is above 0); "
                        + "a program that reads it will crash\n").utf8))
                }
            }
            // With a window it waits until the window is open: with page zero mapped, Mesa takes a null
            // pointer for one it can follow while it sets up, and crashes.
            if !window { mapLowMemory() }
            let resources = try application.resourceFork.map { try ResourceFile(bytes: $0) }
            var toolbox = NativeToolbox(screenPixels: toolboxMemory.screenPixels, resources: resources, files: [file] + folder)
            toolbox.keepsGoing = keepGoing
            if hostFonts { toolbox.hostFonts = FontFinder() }
            let fragmentName = file.name
            let showsWindow = window
            #if os(Linux)
            if showsWindow { toolbox.onSound { SDLAudioOutput() } }
            #endif
            let presentation = GuestScreenWindow.Presentation(
                environment: ProcessInfo.processInfo.environment["BLUEBOX_DESKTOP"])
            #if DBusMenus && os(Linux)
            // The guest's menus go to the desktop's menu bar too, when there is a session bus to serve them on.
            let menuBar = GuestMenuBarService(appID: "org.pureswift.BlueBox", choices: toolbox.menuChoices)
            toolbox.onMenus { menuBar.publish($0) }
            #endif
            var screenWindow: GuestScreenWindow?
            var windowError: (any Error)?
            var loadedImage: NativePEFImage?
            // A function so that the calls a callback makes are served as the program's own are.
            func serve(_ imported: GuestImport, _ frame: inout MORAInvocationFrame, _ memory: NativeGuestMemory) -> Bool {
                if traceImports {
                    var detail = ""
                    let r4 = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[4] }
                    if imported.symbol == "FindSymbol", let length = memory.read(at: r4, count: 1)?.first,
                       let name = memory.read(at: r4 + 1, count: Int(length)) {
                        detail = " \"\(String(decoding: name, as: UTF8.self))\""
                    }
                    print("import \(imported.library):\(imported.symbol)\(detail)")
                }
                // Opened at the first call, when everything the guest needs is already mapped.
                if showsWindow, screenWindow == nil, windowError == nil {
                    do {
                        screenWindow = try GuestScreenWindow(screen: toolboxMemory.screenPixels,
                                                             title: "BlueBox",
                                                             presentation: presentation)
                        #if DBusMenus && os(Linux)
                        screenWindow?.showsMenus(of: menuBar)
                        #endif
                        mapLowMemory()
                    } catch {
                        windowError = error
                        return false
                    }
                }
                guard toolbox.dispatch(imported, frame: &frame, memory: memory) else {
                    unsupported = imported
                    return false
                }
                // A call may run several routines one after another, as TrackControl does its action.
                while let callback = toolbox.takeCallback() {
                    if !run(callback, for: &frame, memory) { return false }
                }
                screenWindow?.refresh(front: toolbox.runtime.shownWindow)
                for input in screenWindow?.takeInput() ?? [] { toolbox.receive(input) }
                // Nothing tells the program its window went away, so the run ends here.
                if screenWindow?.isClosed == true { return false }
                if traceImports { print("  -> \(hex(frame.returnGPR))") }
                return true
            }
            /// Runs a routine of the guest's that a call asked for, and gives the call its result.
            func run(_ callback: GuestPPCInvocation, for frame: inout MORAInvocationFrame,
                     _ memory: NativeGuestMemory) -> Bool {
                guard let image = loadedImage else { return false }
                var child = MORAInvocationFrame()
                do {
                    let result = try NativePPCBackend.callVector(
                        at: callback.vector, arguments: callback.arguments, frame: &child, in: memory,
                        expectedProcInfo: callback.procInfo) { index, frame in
                        guard UInt64(index) < UInt64(image.imports.count) else { return false }
                        return serve(image.imports[Int(index)], &frame, memory)
                    }
                    guard result.status == MORA_STATUS_SUCCESS else { return false }
                } catch {
                    FileHandle.standardError.write(Data("bluebox: callback at \(hex(callback.vector)): \(error)\n".utf8))
                    return false
                }
                frame.returnGPR = toolbox.completeCallback(result: child.returnGPR, memory: memory) ?? callback.result(child.returnGPR)
                return true
            }
            let report = try application.dataFork.withUnsafeBytes { bytes in
                try NativePEFRunner.run(bytes: bytes, application: file, entry: entry,
                                        resolveData: NativeToolbox.resolveData,
                                        additionalRegions: toolboxMemory.regions,
                                        prepared: { image in
                    toolbox = NativeToolbox(screenPixels: toolboxMemory.screenPixels, resources: resources, files: [file] + folder,
                                            image: image, name: fragmentName)
                    toolbox.keepsGoing = keepGoing
                    if hostFonts { toolbox.hostFonts = FontFinder() }
                    #if os(Linux)
                    if showsWindow { toolbox.onSound { SDLAudioOutput() } }
                    #endif
                    loadedImage = image
                    // A tick is about a sixtieth of a second. Capped so the window stays answered, and cut
                    // short by the window's input.
                    toolbox.onIdle { ticks in
                        for _ in 0 ..< min(ticks, 30) {
                            screenWindow?.poll()
                            if screenWindow?.hasInput == true { return }
                            usleep(16_626)
                        }
                    }
                    toolbox.onWaitForInput {
                        guard let screenWindow, !screenWindow.isClosed else { return nil }
                        usleep(10_000)
                        // What a call draws while it waits (an alert, a menu held open, a dialog) is shown
                        // as it changes: the program makes no call of its own meanwhile.
                        screenWindow.refresh(front: nil)
                        return screenWindow.takeInput()
                    }
                }) { serve($0, &$1, $2) }
            }
            if let windowError { throw windowError }
            screenWindow?.refresh(front: toolbox.runtime.shownWindow, force: true)
            keepProgramFiles(from: toolbox.runtime.scratchFolder)
            if let framebufferPath {
                let screen = UnsafeRawBufferPointer(start: toolboxMemory.screenPixels,
                                                    count: GuestQuickDrawGlobals.screenByteCount)
                try Data(GuestFramebuffer.ppm(screen)).write(to: URL(fileURLWithPath: framebufferPath))
                print("Framebuffer written to \(framebufferPath)")
            }
            let handled = toolbox.runtime.handledImportCount
            print("Native \(report.entry.rawValue): r3=\(report.r3), f1=\(report.f1)")
            if let error = report.initializationError {
                print("Fragment initialization failed with OSErr \(error)")
            }
            if toolbox.runtime.hasExited {
                print("Exited to the shell")
                print("Serviced \(handled) Toolbox imports")
                Foundation.exit(0)
            }
            if screenWindow?.isClosed == true {
                print("Window closed")
                print("Serviced \(handled) Toolbox imports")
                Foundation.exit(0)
            }
            if let unsupported {
                print("Unsupported import \(unsupported.library):\(unsupported.symbol)")
            }
            if let fault = toolbox.runtime.guestMemoryFault {
                print("Guest memory \(fault.write ? "write" : "read") refused at \(hex(fault.address))")
            }
            print("Serviced \(handled) Toolbox imports")
            Foundation.exit(report.call.status == MORA_STATUS_SUCCESS && report.initializationError == nil ? 0 : 1)
            #else
            guard !window else {
                throw BlueBoxError.invalidArguments("--window is only available with native PPC32 execution")
            }
            let script = try inputScript.map { try GuestInputScript(String(contentsOfFile: $0, encoding: .utf8)) }
            let report = try application.dataFork.withUnsafeBytes { bytes in
                try BlueBoxRunner.run(bytes: bytes, resourceFork: application.resourceFork,
                                     captureFramebuffer: framebufferPath != nil,
                                     files: folder, applicationFile: file,
                                     entry: entry, maxInstructions: limit, traceImports: traceImports,
                                     keepGoing: keepGoing, inputScript: script,
                                     hostFonts: hostFonts ? FontFinder() : nil)
            }
            print("Loaded \(report.sectionCount) sections; entry=\(hex(report.codeAddress)), toc=\(hex(report.toc)), sp=\(hex(report.initialStackPointer))")
            print(report.diagnostic)
            print("Serviced \(report.handledImportCount) Toolbox imports")
            if let framebufferPath, let ppm = report.framebufferPPM {
                try Data(ppm).write(to: URL(fileURLWithPath: framebufferPath))
                print("Framebuffer written to \(framebufferPath)")
            }
            switch report.execution.stop {
            case .returned, .exited: Foundation.exit(0)
            case .instructionLimit: Foundation.exit(124)
            default: Foundation.exit(1)
            }
            #endif
        } catch {
            FileHandle.standardError.write(Data("bluebox: \(error)\n".utf8))
            Foundation.exit(2)
        }
    }
}
