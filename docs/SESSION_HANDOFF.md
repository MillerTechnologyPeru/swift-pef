# Native PPC32 execution: session handoff

## Objective and working rules

Continue native Classic Mac OS PowerPC PEF execution on Linux PPC32, using Graphite for
Classic API behavior. Other architectures use the Swift PPC32 interpreter; it is not a JIT.

- Keep Toolbox behavior, state, validation rules, and result-code decisions in Graphite.
  BlueBox owns loading, relocation, checked memory, ABI marshalling, and execution.
- Do not compile `EmulatedPPCBackend` on PPC32. Preserve compilation on other architectures.
- Make **one commit per file**, validate each batch, and push the feature branch.
- Keep commit and PR prose focused on technical work.
- Prefer Xcode build/test tools. Do not spawn additional agents unless requested.
- Preserve unrelated work, especially the separate Graphite working copy described below.

## Repository and branch

| Item | State at handoff |
| --- | --- |
| Workspace | `/Volumes/Crucial-2TB/Developer/swift-pef` |
| Branch | `feature/native-ppc-execution` |
| Implementation HEAD | `af3ec46` — raw import support and validation notes |
| Remote | `https://github.com/MillerTechnologyPeru/swift-pef` |
| Tracking | `origin/feature/native-ppc-execution`, pushed and clean before this document |
| Base | Native branch was created from `feature/graphite-import-dispatch` |
| Existing integration PR | <https://github.com/MillerTechnologyPeru/swift-pef/pull/4> — verify current status before PR work |
| Native PR | No native-execution PR was created in this session |

This document will add a documentation-only commit after the implementation HEAD above.
Read `git status` and the latest commits before starting; do not reset to the recorded HEAD.

## Plan overview and implementation status

| Area | Implemented | Remaining |
| --- | --- | --- |
| PEFKit | Parsing, unpacking, relocation, import resolution, resource/archive readers | Extend only for demonstrated format gaps |
| CMORA bridge | Register calls, import dispatch, nested entries, stop requests, host restoration | Full Swift PPC32 execution validation and remaining ABI audit |
| Native mappings | Alignment, writable preparation, cache synchronization, checked RX/R sealing | Writable executable-data policy and application runtime allocations |
| Native image | Actual-address relocation, TVectors, code/glue import stubs, entry checks | Broader owned data-import bindings |
| Native launch | Owned CFM InitBlock/name/FSSpec/container, init-before-main | Broader CFM lifecycle/registry integration |
| Native dispatch | Swift context, named imports, checked memory, unsupported-import stopping | Graphite services beyond initial clock imports |
| Native callbacks | Checked TVector/supported Mixed Mode invocation, register arguments | Automatic AppleEvent callback delivery |
| CLI | Native runner on PPC32; interpreter elsewhere | Real application startup on PPC32 |
| Graphite integration | Shared TickCount/GetDblTime/GetCaretTime adapter | General Classic import dispatch and pending service work |

## Important implementation files

- `Sources/CMORA/mora_bridge.c`: serialized entry ownership, thread-local nesting depth,
  active contexts, stop status, instruction-cache synchronization, nonnative fallback.
- `Sources/CMORA/mora_trampoline.S`: MORA/SysV register transport and stopped-import return.
  The host entry uses a 448-byte frame and saves r2/r13, r14–r31, CR, and f9–f31.
  Stop requests take effect after the Swift/C dispatcher returns normally, bypassing guest
  epilogues and restoring the innermost host entry. Nested stops do not stop their parent.
- `Sources/CMORA/mora_import_stub.c`: portable big-endian encoder for 64-byte PPC32 raw
  code/glue import stubs. Stubs preserve guest r2/LR and forward a symbol index to CMORA.
- `Sources/CMORA/include/mora.h`, `mora_offsets.h`: public C API and shared layout constants.
  Invocation frames are 160 bytes. Keep layout assertions synchronized with assembly.
- `Sources/BlueBox/MappedSection.swift`: noncopyable mapping ownership and checked sealing.
- `Sources/BlueBox/NativePEFImage.swift`: owns sections, vector table, executable import stubs;
  validates entry records/code; resolves data/TOC through an owner-supplied resolver.
- `Sources/BlueBox/NativeGuestMemory.swift`: complete-range reads/writes, permission checks,
  executable-range metadata, overlapping-registration rejection, retained image lifetime.
- `Sources/BlueBox/NativeLaunchContext.swift`: actual-pointer CFM initialization storage.
- `Sources/BlueBox/NativePPCBackend.swift`: synchronous Swift dispatcher context, named import
  overload, checked callback `callVector`, unsupported-import reporting.
- `Sources/BlueBox/NativePEFRunner.swift`: validates the selected entry before initialization;
  passes InitBlock in r3; suppresses main on nonzero signed 16-bit initializer results or
  stopped/failed calls. Explicit init/term run once; termination is not automatic.
- `Sources/BlueBox/GraphiteClockImports.swift`: shared ABI adapter for three Graphite clocks.
- `Sources/BlueBox/main.swift`: PPC32 selects NativePEFRunner. The bounded BlueBoxRunner API
  still rejects native execution; it is used for interpreted execution on other architectures.

## Validation and its limits

Latest Xcode build succeeds. Full host suite: **256 passed, 7 native-only skipped, 0 failed**.
The host is arm64 macOS. A passing host build does not compile active PPC32-only Swift
conditional branches or execute the complete Swift native image/launch pipeline.

The standalone C/assembly harness cross-builds with GCC 12 and runs under QEMU PPC32:

```sh
docker run --platform linux/amd64 --rm -v "$PWD:/work" -w /work debian:bookworm-slim \
  sh -c 'apt-get update -qq && apt-get install -y -qq gcc-powerpc-linux-gnu qemu-user && sh Tests/NativeBridge/run.sh'
```

On Linux with those packages installed, run `sh Tests/NativeBridge/run.sh` directly.
It links a PIE test executable against the shared bridge and checks register arguments,
TOC/returns, import dispatch, nesting, stopped-import restoration, nested-stop isolation,
f9–f31/r14 preservation, mapped-code rewriting, and raw import stub TOC restoration/stopping.
Do not present these C/assembly checks as full Swift PPC32 application validation.

Use Xcode `BuildProject(buildForTesting: true)` and `RunAllTests` for host validation.
Occasionally RunAllTests returns an incomplete result bundle; a retry has succeeded.
New source/test files sometimes require a Package.swift change before Xcode discovers them.

## Real application checkpoints

Fixtures are ignored under `.build/fixtures/`; do not commit downloaded applications.

| Application | Fixture path | Last observed interpreted result |
| --- | --- | --- |
| BBEdit Lite | `.build/fixtures/extracted/bbedit/volume/BBEdit Lite 6.1/BBEdit Lite 6.1` | Unsupported `InterfaceLib:EqualString`, 12,494 instructions, 20 serviced imports |
| MacGzip | `.build/fixtures/extracted/macgzip/MacGzip/MacGzip` | Compatibility StopAlert #151, 1,513 instructions, 19 serviced imports |
| MacZip | `.build/fixtures/extracted/maczip/MacZip 1.06 crypt final/MacZip crypt (FAT)` | Earlier checkpoint: `InitMenus`, 90 instructions, 3 imports; not rerun in the latest batch |

BBEdit and MacGzip were rerun after updating Graphite; their checkpoints were unchanged.
The Xcode Debug CLI used was:
`/Users/coleman/Library/Developer/Xcode/DerivedData/swift-pef-euidcehkqhjkxoboodovufujybgh/Build/Products/Debug/bluebox`.
Pass `--max-instructions 100000` for interpreted checks.

## Graphite state and ownership

The package tracks Graphite master. Its local resolved revision was updated to
`4a900c3e145462915f36562b8eca013a3513e40e`; Package.resolved is ignored, so verify the actual
checkout in a new session. Do not force-add that file. The update builds and passes host tests.
CLI SwiftPM commands required `--disable-sandbox` because nested sandbox creation failed.

Graphite master still lacks a general Classic import dispatcher and EqualString at this
revision. A separate working copy exists at `/Volumes/Crucial-2TB/Developer/Graphite`.
When last inspected it was on `feature/window-host-lifecycle`, ahead of its tracking branch,
with modified `CodeFragmentRegistry.swift` and its tests. That branch also contains
TextUtilities work. **Do not overwrite, reset, or duplicate that work**; inspect current
status and coordinate integration before changing Graphite. The SPM checkout is distinct.

`docs/GRAPHITE_REQUIRED_CHANGES.md` remains useful as a service handoff, but its original
checkout revision and baseline counts are historical. Do not assume proposed APIs are merged.

## Next steps, in priority order

1. **Validate the full Swift Linux PPC32 path.** Locate/establish the PPC32 Swift toolchain
   and runtime, compile active PPC32 branches, and run native suites (MORABridgeTests,
   NativePEFImageTests, callback/launch tests). First prove the synthetic image reaches its
   dispatcher and returns; then verify initialization and stopping. Record exact toolchain,
   target, commands, and results. If unavailable, report this precise gap and continue work
   that can be independently validated; do not claim native application support.
2. **Audit remaining native ABI obligations.** Current tests cover substantial scalar state,
   but not complete FPSCR/AltiVec state or every nonvolatile register. A stopped call bypasses
   guest epilogues, so audit those obligations explicitly before expanding supported code.
3. **Integrate Graphite service work.** Inspect available merged/unmerged TextUtilities and
   CFM registry work. Keep EqualString behavior and CFM validation/result decisions there.
   Add BlueBox adapters only once the corresponding Graphite APIs are available and tested.
4. **Provide native application memory/data bindings.** Required data imports currently need
   an explicit resolver; CLI supplies none. Map owner-managed data such as QuickDraw globals
   at actual addresses, register borrowed ranges, and preserve lifetime/permissions. Existing
   interpreted helpers often assume fixed synthetic addresses; do not map over host memory
   or copy their domain logic into a second native implementation.
5. **Connect callback delivery.** Use NativePPCBackend.callVector for supported callbacks,
   sharing Graphite-owned event state. Preserve nested dispatch/stop behavior and complete
   callbacks on failure as well as success. Automatic AppleEvent delivery is still pending.
6. **Run real apps on PPC32 and expand from observed stops.** Keep interpreted checkpoints
   passing, add meaningful native coverage, and update MORA_ABI_BRIDGE.md/BLUEPRINT.md.

## Explicit limitations

- Native CLI currently handles only TickCount, GetDblTime, and GetCaretTime. Other callable
  imports stop safely; required unresolved data/TOC imports fail image preparation.
- Native code has no instruction budget, memory-fault containment, or asynchronous cancellation.
  Explicit `--max-instructions` and `--framebuffer` are rejected on PPC32.
- Native execution uses the calling thread's stack and serialized entries. Same-thread nesting
  is supported; concurrent guests, signal-handler entry, external unwinding/longjmp, separate
  guest stacks, extra stack-passed arguments, and vector arguments are not supported.
- Callback checks validate registered ranges; native CPU loads/stores access process memory
  directly. Additional mappings are borrowed and must outlive their use.
- Writable executable-data sections, native resource/UI runtime setup, and full app startup
  remain pending. No successful real-application native launch has been demonstrated.

## Reference documents

- `docs/MORA_ABI_BRIDGE.md`: detailed current bridge/runner contract and primary ABI references.
- `docs/BLUEPRINT.md`: larger architecture; distinguish implemented status from future roadmap.
- `docs/HOST_SETUP.md`: intended PPC32 host setup; verify commands against the actual environment.
- `docs/GRAPHITE_REQUIRED_CHANGES.md`: proposed Graphite service ownership and behavior.
- Original architecture specification:
  `/Users/coleman/Downloads/multi_architecture_mit_ppc32core_specification.md`.
