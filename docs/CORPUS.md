# The program corpus

BlueBox's coverage is measured against real programs. None of them is in this repository: put your own
copies in one folder, each as a PEF file with its resource fork beside it (`._name`) or as a MacBinary file,
and point `PEF_FIXTURES_DIR` at it (`.build/fixtures` by default).

| Group | Programs | Milestone |
|---|---|---|
| Productivity | BBEdit Lite 6.1, SimpleText, MacGzip, BigClock | opens, edits and saves a file |
| 3D games | Nanosaur, Bugdom | a level plays with sound |
| 2D games and shareware | to be chosen | a level plays with sound |
| CarbonLib | to be chosen | reaches its event loop |

## Measuring

```bash
Scripts/corpus-report.sh                 # the gap report for every program in the folder
Scripts/corpus-report.sh --run           # also runs each one with --keep-going
```

`BLUEBOX` names the `bluebox` to run (`.build/debug/bluebox` by default). For a PowerPC build on another
machine set it to the QEMU command, with the toolchain's sysroot:

```bash
BLUEBOX_HEAP_ADDRESS=0x50000000 BLUEBOX="qemu-ppc-static -cpu 7447a -L $SYSROOT $BUILD/bluebox" Scripts/corpus-report.sh --run
```

A run writes `<program>.log` under `.build/corpus`, and `<program>.ppm` if the program ends by itself. Each
run is stopped after `CORPUS_SECONDS` (60 by default), since a program that reaches its event loop never
returns; one stopped that way leaves no picture of its screen yet.
