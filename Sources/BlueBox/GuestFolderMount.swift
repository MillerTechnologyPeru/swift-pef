import Foundation
import Graphite

/// The application's folder, mounted beside it on the guest's read-only volume, for a program whose data
/// is in files of its own. Read once, into memory, when the run starts.
extension GuestFile {
    /// The files and folders of the folder an application is in, without the application itself, sidecars
    /// and hidden files. A name HFS can't hold isn't mounted.
    static func siblings(ofApplication path: String) throws -> [GuestFile] {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return try contents(of: url.deletingLastPathComponent(), except: url.lastPathComponent)
    }

    private static func contents(of folder: URL, except: String? = nil) throws -> [GuestFile] {
        var files: [GuestFile] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        where !name.hasPrefix(".") && name != except {
            // A colon in a host name is HFS's slash.
            let guestName = name.precomposedStringWithCanonicalMapping.replacingOccurrences(of: ":", with: "/")
            guard let encoded = guestName.data(using: .macOSRoman), encoded.count <= 31 else { continue }
            let url = folder.appendingPathComponent(name)
            // Symbolic links aren't followed: they can lead anywhere on the host.
            let type = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if type.isDirectory == true {
                files.append(GuestFile(name: PascalString(bytes: Array(encoded)), dataFork: [],
                                       contents: try contents(of: url)))
            } else if type.isRegularFile == true {
                files.append(GuestFile(name: PascalString(bytes: Array(encoded)), dataFork: Array(try Data(contentsOf: url)),
                                       resourceFork: try BlueBoxApplication.resourceFork(path: url.path) ?? []))
            }
        }
        return files
    }
}
