#!/bin/sh
# Tests host.m on its own, without showing a window.
set -eu
cd "$(dirname "$0")/.."
mkdir -p target
clang -fobjc-arc -O1 -fsanitize=address,undefined mac/host_test.m -o target/host-test \
    -framework AppKit -framework Metal -framework QuartzCore -framework CoreText \
    -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers
./target/host-test
