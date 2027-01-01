# swift-pef (`PEFKit` & `BlueBox`)

A native 32-bit big-endian PowerPC (`ppc32`) High-Level Emulation (HLE) loader and Code Fragment Manager (CFM) runtime written in Swift. `swift-pef` loads Classic Mac OS 9 Preferred Executable Format (`PEF`) binaries and binds their imported Toolbox and Carbon symbols directly to **`PureSwift/Graphite`** on Linux (`powerpc-unknown-linux-gnu`).

<img width="1024" height="768" alt="image" src="https://github.com/user-attachments/assets/899fd3a0-cf96-450c-8fa5-eea5c3d42da7" />

## Implementation status

PEFKit implements container/section validation and unpacking, all standard relocation opcode
families, import/export tables and CFM hash lookup, export address resolution, resource maps,
AppleDouble v1/v2, MacBinary I/II/III (including header CRC), and resource-fork xattrs.
The format parsers are Foundation-free and use caller-owned buffers. A small CResourceIO
target wraps macOS/Linux xattr system calls.

The library also prepares entire fragments in caller-owned section memory and resolves
imports through host callbacks, including weak imports. The test suite includes preparation
with nonzero preferred addresses, import ownership/weakness checks, malformed/truncated inputs, archive fixtures, and native macOS xattr reads.
Local integration tests pass against 15 real PowerPC PEF payloads from MacGzip, MacZip,
BBEdit Lite, and BBEdit plug-ins, plus their 15 resource forks. These tests cover preparation,
export lookup, and relocated entry vectors using placeholder import addresses; guest code
is not executed. Fixtures live in `.build/fixtures` (or `PEF_FIXTURES_DIR`) and the suite is
disabled when its fixture manifest is absent.
BlueBox maps prepared sections into `GuestAddressSpace`, reads the entry TVector, initializes
the stack and TOC, and executes through PPC32Core with checked memory and an instruction limit.
It reports unsupported imports by library and symbol, illegal opcodes, and memory faults.
The initial InterfaceLib dispatcher bridges `TickCount`, `GetDblTime`, `GetCaretTime`,
`InitCursor`, `HideCursor`, and `ShowCursor` to Graphite and handles `FlushEvents` against
per-run queue state. Cursor presentation remains pending.
`InitGraf` initializes packed guest QuickDraw globals, including the `qd` data import, and
Graphite shares a guest-backed 640×480 screen of 32-bit pixels. Guest destinations are checked
before host writes; invalid or read-only pointers produce memory-fault diagnostics.
`InitFonts` prepares a per-run Graphite font registry with its built-in bitmap fallback.
`GetSysFont`, `GetAppFont`, `GetDefFontSize`, and `GetFontName` expose the configured defaults
and write checked MacRoman Pascal strings. Resource fonts and host font discovery remain pending.
`InitWindows` creates a headless classic Window Manager port over the shared screen,
with packed guest GrafPort and region handles. `GetWMgrPort` returns its guest address and
`FrontWindow` reports the initial empty window list. Window creation and presentation remain pending.
`InitMenus` creates headless menu state and draws an empty 20-pixel Roman-script menu bar
through Graphite. `DrawMenuBar`, `ClearMenuBar`, and `GetMBarHeight` support that initial state;
resource menus, menu tracking, and menu color resources remain pending.
`TEInit` creates an empty private-scrap handle in guest memory; `TEScrapHandle`,
`TEGetScrapHandle`, and `TEGetScrapLength` expose that initial state. TextEdit records,
editing, hooks, scrap resizing, and system clipboard transfer remain pending.
`InitDialogs` retains the guest resume pointer and initializes empty substitution strings
and the default dialog font. `SetDialogFont`/`SetDAFont` and `ParamText` update per-run state;
Pascal-string reads are range checked and copied. Dialog creation, modal handling, alert
audio, and guest callback invocation remain pending.
A bounded 16 MiB application heap supports `MaxApplZone`, `MoreMasters`, pointer/handle
allocation and clearing, disposal, size queries, `FreeMem`, and `MemError`. Master pointers
are guest addresses; freed blocks coalesce for reuse. Resizing, compaction, purging, locking,
grow-zone callbacks, and separate system zones remain pending. CPU access checks cover the
heap mapping rather than individual allocation lifetimes.
Gestalt uses an explicit guest profile: a Mac OS 9.0 compatibility version, PowerPC
architecture, 16 MiB memory budget, and monochrome QuickDraw. It writes checked big-endian
responses; unimplemented selectors return `gestaltUndefSelectorErr` without touching the
response. Host capabilities and optional managers are not advertised.
The CLI attaches application resource forks from native attributes, AppleDouble sidecars,
or MacBinary archives. `GetIndString` uses Graphite's `STR#` reader and copies a checked
Pascal string to guest memory; `ResError` reports missing or malformed resource errors.
Missing resources and out-of-range indexes produce empty strings. Only the application's
read-only resource fork is connected; file chains and writes remain pending.
Pascal/C string conversions support in-place and copying variants, their legacy aliases,
overlapping buffers, and checked guest reads/writes. Conversion preserves bytes and bounds
C-to-Pascal strings at 255 bytes.
`BlockMove`, `BlockMoveData`, and their uncached variants copy checked guest ranges with
overlap-safe snapshots. Zero-length copies do not access either pointer; invalid sizes,
wrapped ranges, unmapped sources, and protected destinations stop with memory diagnostics.
`GetResource`, `Get1Resource`, and `GetString` load guest-heap handles with stable identity.
`ReleaseResource` frees them, and `DetachResource` transfers ownership to the application.
Resource file switching, attributes, purging, and writeback remain pending.
Standard first-stage `StopAlert` resources with buttons and static text now render through
Graphite, including `ParamText` substitution. Execution stops awaiting input without returning
a fabricated button selection. Guest filters, other item kinds/stages, alert icons, and audio
remain pending. Use `--framebuffer output.ppm` to save the headless screen.
MacGzip displays “Sorry, System 7 required” and `gestaltUndefSelectorErr` after 1,513 instructions.
This is an error-alert path, not a successful launch; the `evnt` Gestalt selector remains undefined.
`AEInstallEventHandler`, `AEGetEventHandler`, and `AERemoveEventHandler` use Graphite's
separate application and system handler tables. Flat descriptor creation, duplication, disposal,
and data access use guest heap handles; event creation and attribute/parameter reads use Graphite.
`GetNextEvent`, `EventAvail`, and zero-sleep `WaitNextEvent` expose one initial `oapp` event.
`AEProcessAppleEvent` invokes its guest TVector handler with borrowed event/reply descriptors
and the installed refcon, sharing the caller's execution budget. A synthetic PEF exercises this
path and a Toolbox call from inside the handler. Unfactored lists support creation, insertion,
replacement, counting, copied item lookup, and deletion through Graphite. Empty record creation
is also supported. Factored arrays, keyed record mutation, sending to other programs, sleeping
and event waits remain pending; `evnt` stays unadvertised.
`NewRoutineDescriptor`, `DisposeRoutineDescriptor`, and `GetCurrentISA` support prepared
PowerPC callbacks. Callback invocation decodes version-seven, single-record descriptors as
well as raw TVectors. Other architectures, relative/unprepared records, selector dispatch,
and `CallUniversalProc` remain pending.
The initial File Manager exposes a read-only volume (-100), with explicitly mounted files in
its root directory (ID 2). The CLI mounts the loaded application's logical data/resource forks
under its input basename. `FSMakeFSSpec`, `FSpOpenDF`/`FSpOpenRF`, `FSRead`, `FSClose`,
`GetEOF`, `GetFPos`, and `SetFPos` support checked guest records and independent open-file marks.
Writes, directory traversal, and a general host filesystem catalog remain pending.
Fragments with an initializer now receive a CFM initialization block before `main`, sharing
guest memory, Toolbox state, and the execution budget. The block identifies the mounted
application file, or an owned in-memory PEF container for memory-loaded fragments.
Initialization errors or execution stops prevent `main` from running. This initializes
BBEdit Lite's application `FSSpec`. Synchronous `PBReadSync` and `PBRead(..., false)` now
support packed `IOParam` records, positioning, actual counts, and partial EOF results.
`FindSymbol` and `CountSymbols` expose the prepared application's exports through connection
ID 1, with relocated section, absolute, and re-exported addresses. Lookup uses exact name
bytes and checked guest outputs; missing connections and symbols return CFM errors.
BBEdit now opens and reads its data fork, passes symbol lookup, and reaches `EqualString`
at 12,494 instructions. Dynamic library loading and symbol enumeration remain pending.
Asynchronous I/O, completion callbacks, read-mode flags, and other parameter-block calls remain pending.
Further Toolbox dispatch and full application startup remain pending, as do Linux/ppc32
and Embedded Swift validation.

Run a raw PEF or MacBinary with `bluebox --max-instructions 100000 /path/to/ClassicApp`.
Use `--entry init` or `--entry term` to select those entry vectors explicitly; termination
is not yet orchestrated automatically. Exit codes are 0 for a guest return,
124 for the instruction limit, 1 for an execution stop, and 2 for a loading or argument error.
The Graphite and device integrations below describe the intended architecture.

Native PPC32 execution is documented in [MORA_ABI_BRIDGE.md](docs/MORA_ABI_BRIDGE.md).
The CLI now selects the native fragment runner on PPC32, with initial Graphite clock imports.
The C bridge passes cross-built QEMU checks; full Swift PPC32 execution and
broader Graphite application support remain pending. Native execution has no instruction budget
or fault containment; an explicit instruction limit is rejected on PPC32.

`SetRect`, `OffsetRect`, `InsetRect`, the rectangle and oval frame, paint, erase and invert calls,
`LineTo`, `Line`, `DrawChar`, `DrawString`, `CharWidth` and `StringWidth` draw through Graphite with
the current port, into the 32-bit 640x480 screen or a 1-bit or 32-bit bitmap in guest memory.
`ExitToShell` ends the run. On PPC32 Linux, `--window` shows the program's frontmost window while it runs,
through SDL2 loaded at run time: its content, as far as it is on the guest's screen, in a desktop window of
that size and title, a Wayland one on a Wayland session. The program's other windows and its menu bar
aren't shown. The whole guest screen is off by default: the environment variable `BLUEBOX_DESKTOP=1` shows
it in a window instead, and `BLUEBOX_DESKTOP=fullscreen` scales it to the display. Its mouse and keys
reach the program, as below.
[Examples/HelloWorld](Examples/HelloWorld) is a program that runs this way on an iBook G4.

For [BigClock](https://github.com/geerlingguy/BigClock-Classic), `NewCWindow` makes a color port over
the screen, and `NewGWorld`, `SetGWorld`, `GetGWorldPixMap` and `CopyBits` work 1 bit deep or 32.
The main device says it is a color device, though Gestalt still reports the original QuickDraw and the
color calls serve only the eight old colors.
Menus are made, listed in the bar and answer `MenuKey`, but don't drop down. `FindWindow`,
Event calls deliver the launch event, activate, mouse, key, update and null events, and a `WaitNextEvent`
with nothing to report sleeps on PPC32. `--window` passes the left button, the pointer and the keys to the
guest, typed in the U.S. layout, with the GUI key as Command. `keyUp` isn't queued, as by default on a Mac.
`Button`, `StillDown`, `WaitMouseUp`, `GetMouse`, `GetKeys` and `KeyTranslate` answer from that input, and
`DragWindow` and `TrackGoAway` follow the button until it is released, without drawing as they do. The
System file's U.S. 'KCHR' resource is made up for programs that read it.
`SecondsToDate`, `FSWrite`, `FlushVol` and `GetVRefNum` are served; `OpenDeskAcc` opens nothing.
BigClock draws its clock and date and then waits, until the instruction limit or, on PPC32, until the
window is closed. None of these calls have been compared with Mac OS 9.2.2.

`ShowWindow`, `SelectWindow`, `HideWindow`, `DisposeWindow` and a new visible window leave activate events
as Mac OS 9.2.2 did (Graphite's ReferenceTests/Retro68, `ActivateEventCapture.c`): the window going inactive
first, both before update events. `ShowHide`, `SendBehind` and `HiliteWindow` leave none, with one deliberate
exception: `ShowHide` showing an unhighlighted window with no other shown activates it. BBEdit shows its first
window so and asks for the event, and is active on Mac OS 9.2.2, though a probe making the same event and
window calls got none (`LaunchSequenceCapture.c`); why isn't known. Not done: Mac OS
also highlighted, with no event, a window shown before the program's first event call.

BBEdit Lite 6.1 starts: it reaches its event loop, handles the launch event, opens its untitled window and
then idles. Weak imports are absent except `ObjectSupportLib` and `ThreadsLib`, which every Mac OS 9 has.
For it BlueBox also serves the desk scrap, the volume queue, the main graphics device, menus from
resources, `AESend` to the program itself, and a stand-in window definition procedure. Lists, records,
object specifiers and Apple events keep their data in Mac OS 9.2.2's layout, which BBEdit writes into
itself to send itself a new-document event.

That window shows its frame, title, scroll bars and grow box, and little inside: a few rules and a title
line, with `PlotIconID` drawing the program's icon resources (the large one if the rectangle holds 32 pixels, else the small),
centered whatever the alignment and half way to white when disabled; none of that is compared with Mac OS 9.2.2. It draws as the active window, through
the `ShowHide` exception above. It can be typed into, and clicking and dragging in its text move the cursor
and select, the selection shown inverted: BBEdit asks for neither `HiliteColor` nor a cleared HiliteMode in what has been traced, so it
asks for no highlight color. A program that does (`HiliteColor`, then HiliteMode's bit 7 cleared with `LMSetHiliteMode`) gets its
InvertRect and InvertRgn shown by swapping the background and the highlight color, `0xCCCC 0xCCCC 0xFFFF` to begin with, as Graphite's
color ports start; not measured on a Mac. Its scroll bars scroll: the arrows,
the pages and the thumb. Its grow box resizes it, outlining the new size with a dotted line while dragging (the classic look, not
measured on a Mac), and no further than the guest's screen reaches.

Menus work with `BLUEBOX_DESKTOP`, where the guest's menu bar is on the screen: `MenuSelect` follows the
mouse, drops the menu under the pointer down over the screen (the standard definition's sizes, with the
command key and check mark drawn by hand, as the system font has neither), moves to the next menu as the
pointer does, and answers the item the button is released on; `MenuChoice` answers the last item the pointer
was on. The dropdown's look wasn't captured on a Mac, and submenus aren't tracked.

Built with the `DBusMenus` trait on Linux (`swift build --traits DBusMenus`), the menus are also served to
the desktop's menu bar, as Cacao's apps and Perry do: `com.canonical.dbusmenu` at `/MenuBar` on the session
bus, found through the bus name `org.pureswift.Cacao.AppMenu.org.pureswift.BlueBox`. A click on an item is
heard by the guest as a click in its menu bar that `MenuSelect` answers with that item. The menus are
published when `WaitNextEvent` finds them changed, so items a program enables when the menu bar is clicked
are as they were the last time it looked. Off by default, as it links libdbus, which a PPC32 sysroot may not
have; with no session bus nothing is served. This path compiles but hasn't been run on a desktop.

BBEdit uses its text drag code only if there is a Drag Manager, and reports an error on every click without
one, so `Gestalt` answers for it and `DragLib` is offered. No drag ever starts: the drag handlers are accepted
and never called, and `WaitMouseMoved` says the mouse didn't move.

Scroll bars are the only controls served. Each is a record in guest memory laid out as Mac OS 9.2.2's, in its
window's control list, and the value and range calls change it as they did there. `TestControl` finds the part
under a point where the bar is drawn, both arrows at its end. `TrackControl` calls the program's action procedure
over and over while the button is held on an arrow or page, and drags a thumb. An arrow or thumb held down is drawn darker (its pixels at 60 percent, a stand-in: Mac OS 9.2.2's pressed
parts weren't captured) while the mouse is on it; pages aren't shown pressed. BBEdit drags its thumbs itself, asking the control definition how far one may go; that message
(`thumbCntl`) is the only one answered, and its slop of 24 pixels wasn't measured on a Mac. Document windows (procIDs 0, 4, 8 and 12), their scroll bars and grow box are drawn by
Graphite as Mac OS 9.2.2 drew them, as far as it was captured; the title is in the system font, in a break
of its own width. Other windows have no frame. `GetForeColor`, `RGBForeColor` and their background pairs serve only the eight old QuickDraw
colors, `TruncString` only a string that already fits, and `CreateObjSpecifier` only inputs it isn't to
dispose of. Apart from the data layouts, the control record and that drawing, none of these calls have been
compared with Mac OS 9.2.2.

Programs may read the low-memory `Time` global at `0x20C` directly (Retro68's `GetDateTime` does),
brought up to date at each Toolbox call. On PPC32 Linux that needs `vm.mmap_min_addr=0`; without it
bluebox warns, and such a read crashes.

## Finding what a program still needs

```bash
# Every import of one or more programs, and the calls BlueBox does not serve. A folder stands for
# every program in it; the list ends with those calls ranked by how many programs import them.
bluebox --report-imports /path/to/ClassicApp /path/to/folder

# Run past the calls BlueBox does not serve: each answers zero and is named once on standard error.
bluebox --keep-going /path/to/ClassicApp
```

The report reads the names the dispatcher matches from `Sources/BlueBox/ServedImports.swift`. After adding a
call, run the tests with `BLUEBOX_WRITE_SERVED_IMPORTS=1` to rewrite that file; the tests fail while it is stale.
A weak import of a served call now gets an address, so a program that tests for the call finds it.

A PowerPC build runs on another machine with QEMU's user mode, which is quicker to work with than a PowerPC
computer (see `docs/CORPUS.md`):

```bash
qemu-ppc-static -cpu 7447a -L "$SYSROOT" .build/powerpc-unknown-linux-gnu/release/bluebox --report-imports app
# To run a program there, move the heap: QEMU keeps its own mappings where the heap normally is.
BLUEBOX_HEAP_ADDRESS=0x50000000 qemu-ppc-static -cpu 7447a -L "$SYSROOT" .../bluebox --keep-going app
```

## Targets
- **`PEFKit`**: Foundation-free Swift library (Embedded Swift validation pending) implementing the `Joy!peff` container parser, `pidata` pattern-initialized data decompressor, 16-bit loader relocation VM, `PEFComputeHashWord` symbol lookup, and Resource Fork readers (AppleDouble `._*`, MacBinary `.bin`, Linux `xattr`).
- **`BlueBox`**: Classic Mac OS 9 HLE runner executable bridging the Mac OS Runtime for Architectures (MORA) ABI and `TVector`s to `PureSwift/Graphite`, with Musashi 68k UPP fallback (`kM68kISA`), ALSA big-endian audio, and dual presentation backends for **QEMU `mac99`** (software/SDL) and **Apple iBook G4** (Mesa `r200`/`r300` hardware OpenGL).

## Documentation Included
- `docs/BLUEPRINT.md` — Full architecture, memory map, MORA <-> SysV ABI specification, and phased execution plan.
- `docs/HOST_SETUP.md` — Kernel configuration, QEMU `mac99` launch commands, iBook G4 Mesa/AGP setup, and `ppc32` Swift build instructions.
- `docs/EMBEDDED_SWIFT.md` — Noncopyable (`~Copyable`) ownership patterns, typed throws, and existential-free CFM dispatch guidelines.

## Quick Start
```bash
# 1. Configure low-memory globals page mapping on ppc32 Linux
sudo sysctl -w vm.mmap_min_addr=0

# 2. Build PEFKit & BlueBox for powerpc-unknown-linux-gnu
swift build -c release -Xswiftc -wmo

# 3. Run a Classic Mac OS 9 PowerPC PEF application
.build/release/bluebox /path/to/ClassicApp
```
