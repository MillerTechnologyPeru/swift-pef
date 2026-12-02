#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// The folder on the host that holds the guest's writable volume, made for one run and removed with it.
/// It has the folders an application finds with FindFolder, so one that wants its Preferences folder
/// finds it there and can make things in it. The guest never sees the folder's path: it names items by
/// volume, folder ID and name, and `GuestFileManager` keeps every one of those inside this folder.
final class GuestSandbox {
    let root: String

    /// The folders FindFolder can give, by type, as paths from the root.
    static let folders: [(type: UInt32, path: String)] = [
        (0x6D61_6373, "System Folder"),                    // 'macs'
        (0x7072_6566, "System Folder/Preferences"),        // 'pref'
        (0x6578_746E, "System Folder/Extensions"),         // 'extn'
        (0x6374_726C, "System Folder/Control Panels"),     // 'ctrl'
        (0x666E_7420, "System Folder/Fonts"),              // 'fnt '
        (0x7465_6D70, "Temporary Items"),                  // 'temp'
        (0x6465_736B, "Desktop Folder"),                   // 'desk'
        (0x656D_7074, "Trash"),                            // 'empt'
    ]

    init?() {
        let base = getenv("TMPDIR").map { String(cString: $0) } ?? "/tmp"
        var template = Array((base + "/bluebox-XXXXXX").utf8CString)
        guard let made = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }),
              let real = realpath(made, nil) else { return nil }
        root = String(cString: real)
        free(real)
        for (_, path) in Self.folders {
            var folder = root
            for part in path.split(separator: "/") {
                folder += "/" + part
                mkdir(folder, 0o755)
            }
        }
    }

    deinit {
        Self.remove(root)
    }

    private static func remove(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        if info.st_mode & S_IFMT == S_IFDIR, let directory = opendir(path) {
            var names: [String] = []
            while let entry = readdir(directory) {
                let name = withUnsafePointer(to: entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
                }
                if name != "." && name != ".." { names.append(name) }
            }
            closedir(directory)
            for name in names { remove(path + "/" + name) }
            rmdir(path)
        } else {
            unlink(path)
        }
    }
}
