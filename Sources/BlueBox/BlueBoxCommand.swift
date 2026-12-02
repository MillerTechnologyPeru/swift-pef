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

    @Flag(help: "Print each Toolbox import as it is called.")
    var traceImports = false

    @Argument(help: "The PEF or MacBinary file.")
    var path: String

    func validate() throws {
        if let maxInstructions, maxInstructions <= 0 {
            throw ValidationError("Instruction limit must be a positive integer")
        }
    }

    func run() throws {
        let limit = maxInstructions ?? 100_000
        let framebufferPath = framebuffer
        do {
            let application = try BlueBoxApplication.load(path: path)
            let file = GuestFile(name: FileNames.specName(URL(fileURLWithPath: path).lastPathComponent, id: 16),
                                 dataFork: Array(application.dataFork), resourceFork: application.resourceFork ?? [])
            #if arch(powerpc)
            guard maxInstructions == nil else {
                throw BlueBoxError.invalidArguments("Native PPC32 execution does not support instruction limits")
            }
            guard framebufferPath == nil else {
                throw BlueBoxError.invalidArguments("Native PPC32 execution does not yet support framebuffer capture")
            }
            var unsupported: GuestImport?
            let toolboxMemory = try NativeToolboxMemory()
            let resources = try application.resourceFork.map { try ResourceFile(bytes: $0) }
            var toolbox = NativeToolbox(screenPixels: toolboxMemory.screenPixels, resources: resources, files: [file])
            let fragmentName = file.name
            let report = try application.dataFork.withUnsafeBytes { bytes in
                try NativePEFRunner.run(bytes: bytes, application: file, entry: entry,
                                        resolveData: NativeToolbox.resolveData,
                                        additionalRegions: toolboxMemory.regions,
                                        prepared: { image in
                    toolbox = NativeToolbox(screenPixels: toolboxMemory.screenPixels, resources: resources, files: [file],
                                            image: image, name: fragmentName)
                }) { imported, frame, memory in
                    if traceImports {
                        var detail = ""
                        let r4 = withUnsafeBytes(of: frame.gpr) { $0.bindMemory(to: UInt32.self)[4] }
                        if imported.symbol == "FindSymbol", let length = memory.read(at: r4, count: 1)?.first,
                           let name = memory.read(at: r4 + 1, count: Int(length)) {
                            detail = " \"\(String(decoding: name, as: UTF8.self))\""
                        }
                        print("import \(imported.library):\(imported.symbol)\(detail)")
                    }
                    guard toolbox.dispatch(imported, frame: &frame, memory: memory) else {
                        unsupported = imported
                        return false
                    }
                    if traceImports { print("  -> \(hex(frame.returnGPR))") }
                    return true
                }
            }
            let handled = toolbox.runtime.handledImportCount
            print("Native \(report.entry.rawValue): r3=\(report.r3), f1=\(report.f1)")
            if let error = report.initializationError {
                print("Fragment initialization failed with OSErr \(error)")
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
            let report = try application.dataFork.withUnsafeBytes { bytes in
                try BlueBoxRunner.run(bytes: bytes, resourceFork: application.resourceFork,
                                     captureFramebuffer: framebufferPath != nil,
                                     applicationFile: file,
                                     entry: entry, maxInstructions: limit, traceImports: traceImports)
            }
            print("Loaded \(report.sectionCount) sections; entry=\(hex(report.codeAddress)), toc=\(hex(report.toc)), sp=\(hex(report.initialStackPointer))")
            print(report.diagnostic)
            print("Serviced \(report.handledImportCount) Toolbox imports")
            if let framebufferPath, let ppm = report.framebufferPPM {
                try Data(ppm).write(to: URL(fileURLWithPath: framebufferPath))
                print("Framebuffer written to \(framebufferPath)")
            }
            switch report.execution.stop {
            case .returned: Foundation.exit(0)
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
