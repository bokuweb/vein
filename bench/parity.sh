#!/bin/sh
# Compares vein's layout of random trees with gpui's: bench/parity.sh [SEED] [TREES]
set -eu
cd "$(dirname "$0")/.."
blood build vein_parity.main -o target/vein-parity >/dev/null
(cd bench/gpui && cargo build -q --profile quick --bin parity)
./target/vein-parity "${1:-1}" "${2:-300}" | ./bench/gpui/target/quick/parity
