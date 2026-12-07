import Graphite

/// The bitmap fonts a program carries in its resource fork: each 'FOND' is a family (its resource ID the
/// family number, its name the family's), whose font association table lists a size, a style and the ID
/// of the 'NFNT' (or 'FONT') that holds that strike. They are registered as the Font Manager has them, so
/// GetFNum, TextFont and every measure and draw find them.
enum GuestResourceFonts {
    static func register(from chain: ResourceChain, into registry: FontRegistry) {
        let family: FourCharCode = "FOND", nfnt: FourCharCode = "NFNT", font: FourCharCode = "FONT"
        for index in 1 ... max(chain.count(type: family), 1) where index <= chain.count(type: family) {
            guard let found = try? chain.get(type: family, index: index), let bytes = found.bytes,
                  let name = found.resource.name?.string, !name.isEmpty else { continue }
            // FamRec: 52 bytes, then the association table: a count less one, and for each strike its size,
            // style and resource ID.
            func word(_ offset: Int) -> Int? {
                offset + 1 < bytes.count ? Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) : nil
            }
            guard let last = word(52), last < 0x1000 else { continue }
            for entry in 0 ... last {
                let at = 54 + entry * 6
                guard let size = word(at), let style = word(at + 2), let id = word(at + 4) else { break }
                let resourceID = Int16(truncatingIfNeeded: id)
                // A size of 0 is a TrueType entry, which this has no bitmaps for.
                guard size > 0,
                      let strike = (try? chain.get(type: nfnt, id: resourceID))?.bytes
                        ?? (try? chain.get(type: font, id: resourceID))?.bytes,
                      let face = BitmapFont(familyName: name, size: size, resource: strike) else { continue }
                registry.register(face, style: TextStyle(rawValue: UInt8(truncatingIfNeeded: style)),
                                  number: found.resource.id)
            }
        }
    }
}
