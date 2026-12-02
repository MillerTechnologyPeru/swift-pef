import Foundation
import PEFKit
import Graphite
import CMORA
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

let usage = "Usage: bluebox [--max-instructions N] [--entry main|init|term] [--framebuffer output.ppm] [--trace-imports] <PEF-or-MacBinary-path>"
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.contains("--help") || arguments.contains("-h") {
    print(usage)
    exit(0)
}

do {
    var path: String?
    var limit = 100_000
    var entry = BlueBoxEntry.main
    var framebufferPath: String?
    let traceImports = arguments.contains("--trace-imports")
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--max-instructions" || argument == "--entry" || argument == "--framebuffer" {
            index += 1
            guard index < arguments.count else { throw BlueBoxError.invalidArguments(usage) }
            if argument == "--max-instructions" {
                guard let value = Int(arguments[index]), value > 0 else {
                    throw BlueBoxError.invalidArguments("Instruction limit must be a positive integer")
                }
                limit = value
            } else if argument == "--framebuffer" {
                framebufferPath = arguments[index]
            } else {
                guard let value = BlueBoxEntry(rawValue: arguments[index]) else {
                    throw BlueBoxError.invalidArguments("Entry must be main, init, or term")
                }
                entry = value
            }
        } else {
            guard argument != "--trace-imports" else { index += 1; continue }
            guard !argument.hasPrefix("--"), path == nil else { throw BlueBoxError.invalidArguments(usage) }
            path = argument
        }
        index += 1
    }
    guard let path else { throw BlueBoxError.invalidArguments(usage) }
    let application = try BlueBoxApplication.load(path: path)
    let file = GuestFile(name: FileNames.specName(URL(fileURLWithPath: path).lastPathComponent, id: 16),
                         dataFork: Array(application.dataFork), resourceFork: application.resourceFork ?? [])
    #if arch(powerpc)
    guard !arguments.contains("--max-instructions") else {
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
    exit(report.call.status == MORA_STATUS_SUCCESS && report.initializationError == nil ? 0 : 1)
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
    case .returned: exit(0)
    case .instructionLimit: exit(124)
    default: exit(1)
    }
    #endif
} catch {
    FileHandle.standardError.write(Data("bluebox: \(error)\n".utf8))
    exit(2)
}
