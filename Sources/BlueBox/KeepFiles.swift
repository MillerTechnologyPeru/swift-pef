import Foundation

/// With BLUEBOX_KEEP_FILES set to a folder, copies the files a program left at the root of its writable
/// volume into it, before the volume goes.
func keepProgramFiles(from root: String) {
    guard let folder = ProcessInfo.processInfo.environment["BLUEBOX_KEEP_FILES"] else { return }
    for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root + "/" + name, isDirectory: &isDirectory),
              !isDirectory.boolValue else { continue }
        try? FileManager.default.removeItem(atPath: folder + "/" + name)
        try? FileManager.default.copyItem(atPath: root + "/" + name, toPath: folder + "/" + name)
    }
}
