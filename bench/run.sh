#!/bin/sh
# Times one CPU frame (build, layout, paint) in vein and gpui on the same tree: bench/run.sh [FRAMES] [ROUNDS]
set -eu
cd "$(dirname "$0")/.."
blood build vein_bench.main -o target/vein-bench >/dev/null
(cd bench/gpui && cargo build -q --release --bin vein-gpui-baseline)
round=0
while [ "$round" -lt "${2:-3}" ]; do
    for grid in "20 25 0" "20 25 1" "40 50 1"; do
        # shellcheck disable=SC2086
        ./target/vein-bench $grid "${1:-600}"
        ./bench/gpui/target/release/vein-gpui-baseline $grid "${1:-600}"
    done
    round=$((round + 1))
done
