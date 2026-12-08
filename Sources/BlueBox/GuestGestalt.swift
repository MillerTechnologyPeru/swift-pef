import Graphite

/// Explicit guest compatibility profile, independent of the host's OS, RAM and instruction set.
enum GuestGestalt {
    static func makeTable() -> Gestalt {
        var table = Gestalt()
        table.replace("sysv", with: .value(0x0900)) // Target compatibility version; API coverage is incremental.
        table.replace("sysa", with: .value(Gestalt.Architecture.powerPC.rawValue))
        table.replace("ram ", with: .value(Int32(GuestHeap.byteCount)))
        table.replace("lram", with: .value(Int32(GuestHeap.byteCount)))
        table.replace("qd  ", with: .value(0)) // Original monochrome QuickDraw, not Color QuickDraw.
        // The Script Manager's version, as GetScriptManagerVariable(smVersion) answers.
        table.replace("scri", with: .value(Int32(truncatingIfNeeded: ScriptManager.managerVariable(.version))))
        // gestaltDragMgrPresent. A program that needs Mac OS 8.6 or later takes the Drag Manager for granted:
        // BBEdit reports an error on every click in its text without it.
        table.replace("drag", with: .value(1))
        // Optional managers, CPU model/features, and unimplemented selectors remain undefined.
        return table
    }
}
