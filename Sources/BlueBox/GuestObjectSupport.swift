import PEFKit
import CMORA
import Graphite

/// ObjectSupportLib, the Apple Event object model. It is a library a program imports weakly, but every Mac
/// OS 9 has it, and programs (BBEdit Lite) give up without it, so BlueBox offers it. Accessors are kept for
/// the program to get back; nothing resolves an object specifier through them yet.
struct GuestObjectSupport {
    static let library = "ObjectSupportLib"

    private struct Key: Hashable {
        let desiredClass: UInt32
        let containerType: UInt32
        let isSystem: Bool
    }

    private var accessors: [Key: (procedure: UInt32, referenceConstant: UInt32)] = [:]

    mutating func dispatch(_ symbol: String, frame: inout MORAInvocationFrame, heap: inout GuestHeap) -> Bool {
        let a = withUnsafeBytes(of: frame.gpr) { Array($0.bindMemory(to: UInt32.self).prefix(5)) }
        heap.memory.clearFault()
        switch symbol {
        case "AEObjectInit", "AESetObjectCallbacks":
            frame.returnGPR = 0
        case "AEInstallObjectAccessor":
            // AEInstallObjectAccessor(desiredClass, containerType, theAccessor, accessorRefcon, isSysHandler).
            let key = Key(desiredClass: a[0], containerType: a[1], isSystem: a[4] & 0xFF != 0)
            accessors[key] = (a[2], a[3])
            frame.returnGPR = 0
        case "AEGetObjectAccessor":
            // AEGetObjectAccessor(desiredClass, containerType, accessor, accessorRefcon, isSysHandler).
            guard let found = accessors[Key(desiredClass: a[0], containerType: a[1], isSystem: a[4] & 0xFF != 0)] else {
                frame.returnGPR = UInt32(bitPattern: MacError.handlerNotFound.code)
                return true
            }
            do throws(MacError) {
                try heap.memory.write(GuestPortCodec.bytes(found.procedure), at: a[2])
                try heap.memory.write(GuestPortCodec.bytes(found.referenceConstant), at: a[3])
                frame.returnGPR = 0
            } catch {
                // A refused access is the runner's fault to report.
                heap.keepMemoryFault()
            }
        default:
            return false
        }
        return true
    }
}

extension GuestImport {
    /// The libraries BlueBox serves, which a program may import weakly: some import all of them that way,
    /// InterfaceLib included, and would otherwise find nothing there.
    private static let weakLibraries: Set<String> = [
        "InterfaceLib", GuestMathLib.library, GuestObjectSupport.library, GuestThreads.library,
        GuestDragManager.library, GuestDrawSprocket.library, GuestInputSprocket.library,
        GuestQuickTime.library,
        // The first Appearance Manager's library, for the calls of it that are served.
        "AppearanceLib",
        // The Window Manager of Mac OS 8.5.
        "WindowsLib",
        // Navigation Services, which Mac OS 8.5 put in Standard File's place.
        "NavigationLib",
    ]

    /// Whether BlueBox offers a library imported weakly; the others resolve to zero, as absent.
    static func providesWeakLibrary(_ name: String) -> Bool {
        #if QuickDraw3D
        if GuestQuickDraw3D.serves(name) { return true }
        #endif
        return weakLibraries.contains(name) || GuestRAVE.serves(name)
    }

    /// Whether a weak import gets an address: a call BlueBox serves does, so a program that tests for it
    /// finds it. The rest resolve to zero, as absent.
    ///
    /// Every call of InterfaceLib and MathLib is there on Mac OS 9.2.2, and some programs import them all
    /// weakly and call them untested. One BlueBox does not serve gets an address too, so calling it stops
    /// the run by name as a strong import does, where zero would be a read of nowhere.
    static func providesWeakSymbol(_ name: String, _ symbolClass: PEFSymbolClass?, library: String) -> Bool {
        switch symbolClass {
        case .tVector, .code, .glue: ServedImports.names.contains(name) || completeLibraries.contains(library)
        case .data, .toc: library == "InterfaceLib" && name == "qd"
        default: false
        }
    }

    /// The libraries whose every call Mac OS 9.2.2 has.
    private static let completeLibraries: Set<String> = ["InterfaceLib", GuestMathLib.library]
}
