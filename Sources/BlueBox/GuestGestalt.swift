import Graphite

/// Explicit guest compatibility profile, independent of the host's OS, RAM and instruction set.
enum GuestGestalt {
    static func makeTable() -> Gestalt {
        var table = Gestalt()
        table.replace("sysv", with: .value(0x0900)) // Target compatibility version; API coverage is incremental.
        table.replace("sysa", with: .value(Gestalt.Architecture.powerPC.rawValue))
        table.replace("ram ", with: .value(Int32(GuestHeap.byteCount)))
        table.replace("lram", with: .value(Int32(GuestHeap.byteCount)))
        // gestalt32BitQD13, as Mac OS 9.2.2 answers: the screen is a color device and GWorlds are served.
        table.replace("qd  ", with: .value(0x0230))
        // The Script Manager's version, as GetScriptManagerVariable(smVersion) answers.
        table.replace("scri", with: .value(Int32(truncatingIfNeeded: ScriptManager.managerVariable(.version))))
        // gestaltDragMgrPresent. A program that needs Mac OS 8.6 or later takes the Drag Manager for granted:
        // BBEdit reports an error on every click in its text without it.
        table.replace("drag", with: .value(1))
        // gestaltAppearanceExists: the calls of the first Appearance Manager that programs were seen to
        // make are served. Its version, 'apvr', isn't told, so nothing later than 1.0 is taken for granted.
        table.replace("appr", with: .value(1))
        // QuickDraw 3D 1.6, served by swift-scene's: gestaltQD3DPresent, and its version, 'q3v '.
        #if QuickDraw3D
        table.replace("qd3d", with: .value(1))
        table.replace("q3v ", with: .value(0x0001_0600))
        #endif
        // QuickTime 6.0, as a NumVersion in the high word: programs ask for 3.0 and up. Only the graphics
        // importer draws; movies are over as soon as they start.
        table.replace("qtim", with: .value(0x0600_8000))
        // Optional managers, CPU model/features, and unimplemented selectors remain undefined.
        return table
    }
}
