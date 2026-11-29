# MORA ↔ Linux PPC32 SysV bridge

## Scope

CMORA now exposes a register-call bridge API for big-endian Linux PPC32. It remains separate
from the native PEF runner: BlueBox still reports nativeExecutionUnavailable on ppc32 until
native section mapping, import-vector construction, and execution integration are implemented.
Toolbox behavior belongs in Graphite; this layer only transports ABI state and dispatches calls.

`MappedPEFSection` now reserves writable, page-rounded memory with checked power-of-two
alignment for unpacking and relocation. `sealExecutable()` flushes the instruction cache,
changes the section to read/execute, and reports protection failures. The original mapping
and its alignment padding are released together.

`NativePEFImage` owns section mappings and a read-only synthetic import-vector table on
Linux PPC32. It passes actual pointer addresses to PEFKit for unpacking and relocation,
validates every declared entry TVector and its code target, then seals code and constants.
Transition-vector imports carry the CMORA thunk address and the image's dispatcher index.
Data/TOC imports require an explicit owner-provided resolver. Missing required imports fail;
missing weak imports resolve to zero. Raw code/glue imports use dedicated 64-byte PPC32
forwarding stubs which preserve guest r2/LR and enter the same symbol-index dispatcher.
Stub mappings are writable during preparation, then cache-synchronized and sealed read/execute.
Writable executable-data sections remain unsupported. The image must remain alive throughout
calls using its vectors or code stubs.

`NativeLaunchContext` owns the CFM InitBlock, fragment name/FSSpec storage, and an in-memory
container copy when no application file is supplied. All embedded pointers use actual native
mapping addresses. These read-only mappings remain alive throughout native fragment execution.

`NativePEFRunner.run` prepares the image and launch context, validates the requested entry,
then runs initialization before main in the same image. Initializers receive the InitBlock
in r3. A nonzero signed 16-bit initialization result or a stopped/failed native call prevents
main from running. Explicit init/term entries run once; termination is not automatic. The
owner supplies imported API behavior and any additional borrowed data mappings.

The CLI selects this runner on PPC32 and the bounded interpreter elsewhere. The initial
native CLI dispatcher handles only TickCount, GetDblTime, and GetCaretTime through the same
Graphite clock adapter used by interpreted execution. Other callable imports stop at the
native boundary; required data imports fail preparation. Broader application support still
requires Graphite-owned services, guest callbacks, and application runtime memory.

Native CLI calls have no instruction budget or fault containment. Explicit
`--max-instructions` and `--framebuffer` options are rejected on PPC32. Resource/UI runtime
integration is pending. The complete Swift PPC32 CLI path is not yet execution-validated.
Graphite master was updated locally to `4a900c3e145462915f36562b8eca013a3513e40e` for this
integration; it has no general Classic import dispatcher. The fragment runner also accepts
an owner-supplied dispatcher without adding Toolbox behavior to the execution layer.

The C entry point is:

```c
MORAStatus mora_call(const MORATVector *vector, MORAInvocationFrame *frame,
                     MORADispatchFunction dispatch, void *context);
```

The host supplies a Classic PowerPC TVector, register arguments, a C ABI dispatcher, and an
opaque context. mora_import_thunk_address() returns the import entry address on the native
target and zero elsewhere. A synthetic native import TVector contains that code address
and the import symbol index in its TOC word. The dispatcher receives the symbol index,
captured register frame, and the supplied context, then fills returnGPR/returnGPR2/returnFPR.

All other targets return MORA_STATUS_UNAVAILABLE without entering guest code. Invalid null
arguments, null code addresses, and unaligned code addresses return MORA_STATUS_INVALID_ARGUMENT.
These checks do not validate that a nonnull native pointer refers to mapped memory.

## Frame contract

| MORAInvocationFrame field | Offset | Size |
| --- | --- | --- |
| gpr: r3–r10 | 0 | 32 |
| fpr: f1–f13 | 32 | 104 |
| callerSP | 136 | 4 |
| returnGPR | 140 | 4 |
| returnGPR2 | 144 | 4 |
| alignment padding | 148 | 4 |
| returnFPR | 152 | 8 |
| Total | 0 | 160 |

mora_offsets.h shares layout constants with the assembler. C static assertions check the
actual structure offsets and size, including native context offsets on PPC32. Swift tests
also check the imported layout. Host calls populate callerSP with the actual guest call
frame; import calls capture the guest caller's stack pointer.

The host-to-guest trampoline allocates a 16-byte-aligned, 448-byte stack frame. It reserves
the MORA linkage and homes for the captured register arguments, preserves host r2/r13,
r14–r31, condition registers, and f9–f31. f9–f13 are volatile under MORA but nonvolatile
under Linux SysV. Saving the other nonvolatile registers also permits a stopped import
to bypass guest epilogues. It loads
the target code/TOC, argument registers, and captures integer and floating-point results.

The import trampoline captures guest arguments before restoring host r2/r13 from the active
entry context. It calls the provided C dispatcher and restores the guest context before
returning. The active-context pointer is addressed through a PC-relative GOT entry so it
can be recovered while r2 holds a guest TOC/symbol index rather than host TLS state.

## Entry ownership and restrictions

Native entries are serialized with a pthread mutex. A thread-local entry depth permits
same-thread nested calls without reacquiring the mutex; stacked entry contexts restore the
outer dispatcher and host registers on return. This is an initial serialization strategy,
not concurrent execution of multiple guests.

A dispatcher can call `mora_request_stop()` and return normally. The import trampoline
then restores the innermost entry's host stack and registers without resuming guest code;
`mora_call` returns `MORA_STATUS_STOPPED` with the dispatcher's result registers. A nested
stop does not stop its outer entry. This is not asynchronous cancellation or unwinding.
Requests outside an active native call on the current thread are rejected.

`NativePPCBackend` owns a synchronous Swift dispatcher context and transports invocation
frames to its callback. An unsupported import requests this stop and records its index.
It adds no Toolbox implementation. The CLI's PPC32 path uses this backend through NativePEFRunner;
BlueBoxRunner's bounded API remains reserved for interpreted execution.

The image-based backend overload resolves dispatcher indices to `GuestImport` records and
provides a `NativeGuestMemory` adapter. The adapter retains the image, validates complete
read/write ranges, rejects overlapping registrations, and enforces code/constant/vector
write protection before copying any bytes. Additional owner-managed mappings remain borrowed.
These checks protect host dispatch callbacks; native guest instructions still access process
memory directly. No Toolbox behavior is added by either adapter.

`NativePPCBackend.callVector` invokes callbacks through the same nested native bridge. It
resolves a direct TVector or the supported version-seven absolute PowerPC RoutineDescriptor,
checks an optional expected ProcInfo value, validates the complete vector and executable code
range, and marshals up to eight integer register arguments. It uses the calling thread's
stack; separate callback stacks and stack-passed arguments remain unsupported. The memory
owner must register actual native addresses and retain borrowed mappings throughout the call.
Automatic AppleEvent callback delivery is not yet connected to the native CLI.

Dispatchers must return normally. Exceptions/unwinding across the boundary, longjmp,
signal-handler entry, thread migration, or invoking an import thunk outside an active
mora_call are unsupported. Native execution uses the calling thread's stack and provides
no instruction budget, memory-fault containment, or cancellation mechanism.

Additional stack-passed arguments, vector arguments, separate guest stacks, and general
cross-architecture calls remain pending. The frame contains register snapshots; it does
not infer argument types or rearrange arbitrary C/MORA signatures automatically.

## Validation

The host suite checks section mapping, fixture parsing/relocation, and rejection of native
preparation on unsupported hosts. Native-only Swift tests cover register calls, opaque
import contexts, synthetic PEF image execution, and rejection of invalid entry vectors and
missing data imports; they require a working Swift Linux PPC32 environment and are skipped
on arm64 macOS. The complete Swift native image preparation path has not run under QEMU.

The bridge and Linux-only C implementation also cross-build with GCC 12 for big-endian
Linux PPC32. A standalone PIE test executable loads the bridge as a shared library and
passes under QEMU user-mode emulation. It checks all register arguments, TOC access,
integer/floating-point results, import symbols/context, repeated same-thread nested entry,
and explicit f9–f13 sentinels across a guest that clobbers those registers.
Stopped-import fixtures dirty nonvolatile guest state and trap if execution resumes;
the harness verifies f9–f31 and r14 preservation, subsequent calls, and nested stop isolation.
Raw import fixtures verify return registers, restoration of the caller's TOC, and stopped
dispatch through generated executable stubs. Swift native-image code/glue tests remain
PPC32-only; host interpreter tests verify all three callable import fixture layouts.
The harness also executes an anonymous mapping, rewrites its instructions while writable,
and republishes it as read/execute through the instruction-cache helper.

Run the standalone harness on Linux with `gcc-powerpc-linux-gnu` and `qemu-user` installed:

```sh
sh Tests/NativeBridge/run.sh
```

From a Docker-capable host, the amd64 Debian image provides those cross-toolchain packages:

```sh
docker run --platform linux/amd64 --rm -v "$PWD:/work" -w /work debian:bookworm-slim \
    sh -c 'apt-get update -qq && apt-get install -y -qq gcc-powerpc-linux-gnu qemu-user && sh Tests/NativeBridge/run.sh'
```

This validates the native assembly independently of Swift's PPC32 runtime. It does not
establish that a complete Swift PPC32 application or the native PEF runner works.

On a Linux PPC32 toolchain, first assemble the bridge and fixtures, then run:

```sh
swift test --filter MORABridgeTests
```

Before integrating the native runner, also verify concurrent host entry serialization,
the remaining nonvolatile registers, and execution on real PPC32 hardware.

## References

- [PowerPC SysV ABI supplement](https://refspecs.linuxbase.org/elf/elfspec_ppc.pdf)
- [Apple: Mac OS Runtime Architectures](https://dev.os9.ca/techpubs/mac/pdf/MacOS_RT_Architectures.pdf)
