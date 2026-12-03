# HelloWorld

A Toolbox program for BlueBox: it opens a window, draws a greeting and counts down 15 seconds.

Build it with [Retro68](https://github.com/autc04/Retro68)'s PowerPC toolchain:

```bash
cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=$RETRO68_TOOLCHAIN/powerpc-apple-macos/cmake/retroppc.toolchain.cmake
cmake --build build
```

Run `build/HelloWorld.bin` on PPC32 Linux, inside a Wayland or X11 session:

```bash
bluebox --window build/HelloWorld.bin
```

Elsewhere BlueBox interprets it, which is too slow to finish the countdown within an instruction limit,
but `--framebuffer screen.ppm` saves what it drew:

```bash
bluebox --max-instructions 3000000 --framebuffer screen.ppm build/HelloWorld.bin
```

BlueBox draws the window's frame on its own screen, which `--window` shows only with `BLUEBOX_DESKTOP` set;
the program also frames its content itself.
