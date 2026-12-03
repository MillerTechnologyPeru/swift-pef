import CMORA
import Graphite

/// The calls that draw a window's trimmings: the grow box, which the window draws, and icons, accepted
/// without drawing anything, as their transforms and alignments haven't been compared with Mac OS 9.2.2.
enum GuestDecorations {
    static let symbols: Set<String> = ["DrawGrowIcon", "PlotIconID"]

    /// The icon families a program's resources hold.
    private static let iconTypes: [FourCharCode] = ["ICN#", "ics#", "icm#", "icl4", "icl8", "ics4", "ics8"]

    /// Returns false for a window this didn't make, and an icon the resources don't hold.
    static func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, windows: GuestWindows,
                         heap: inout GuestHeap, resources: ResourceChain) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(4)) }
        if symbol == "DrawGrowIcon" {
            heap.memory.clearFault()
            do throws(MacError) {
                return try windows.drawGrowIcon(a[0], heap)
            } catch {
                // A refused access is the runner's fault to report.
                heap.keepMemoryFault()
                return true
            }
        }
        // PlotIconID(theRect, align, transform, theResID).
        let id = Int16(truncatingIfNeeded: a[3])
        guard iconTypes.contains(where: { (try? resources.get(type: $0, id: id)) != nil }) else { return false }
        frame.returnGPR = 0
        return true
    }
}
