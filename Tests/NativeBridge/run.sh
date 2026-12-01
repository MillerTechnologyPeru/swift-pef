#!/bin/sh
# Run inside Linux with gcc-powerpc-linux-gnu and qemu-user installed.
set -eu
cd "$(dirname "$0")/../.."
build_dir=$(mktemp -d)
trap 'rm -rf "$build_dir"' EXIT HUP INT TERM
compiler=${PPC_CC:-powerpc-linux-gnu-gcc}
runner=${PPC_RUNNER:-qemu-ppc}
"$compiler" -Wall -Wextra -Werror -O2 -fPIC -I Sources/CMORA/include \
    -shared Sources/CMORA/mora_bridge.c Sources/CMORA/mora_import_stub.c Sources/CMORA/mora_trampoline.S \
    -pthread -o "$build_dir/libmora.so"
"$compiler" -Wall -Wextra -Werror -O2 -fPIE -pie -I Sources/CMORA/include \
    Tests/NativeBridge/main.c Tests/NativeBridge/preserve.S Tests/CMORATestSupport/mora_test_guests.S \
    -L "$build_dir" -lmora -Wl,-rpath,"$build_dir" -pthread -o "$build_dir/bridge-tests"
"$runner" -L /usr/powerpc-linux-gnu "$build_dir/bridge-tests"
