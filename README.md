# vein

A GPU-rendered UI library written in [Blood](https://blood-lang.org), modelled on Zed's
[gpui](https://crates.io/crates/gpui) and built to spend less CPU time per frame. It is an early
core, not a drop-in replacement: see [What's missing](#whats-missing). macOS only.

```blood
@derive(Copy, Eq) enum Msg { Add }
struct State { count: i64 }

fn draw(s: State, mut f: vein.Frame<Msg>) {
    f.el(vein.row().size_full().items_center().justify_center().gap(8.0)) { mut f =>
        f.text("${s.count}")
        f.el(vein.div().p(8.0).rounded(6.0).bg(vein.rgb(0x3a4150)).hover_bg(vein.rgb(0x4b5468))) { mut f =>
            f.on_click(.Add)
            f.text("+")
        }
    }
}

fn on(mut s: State, move m: Msg) { match m { .Add => s.count += 1 } }

pub fn main() -> u8 {
    provide { std.sys.Host, vein.mac.Host, vein.mac.CoreText } {
        vein.mac.run<State, Msg>("counter", 400.0, 300.0, State { count: 0 }, draw, on)
    }
}
```

## Running it

Needs Blood 0.0.23 and the Xcode Command Line Tools.

```sh
blood build vein_demo.main -o target/vein-demo && ./target/vein-demo
blood test
bench/parity.sh          # compares layout with gpui; needs Rust
bench/run.sh             # compares speed with gpui; needs Rust
```

`./target/vein-demo out.png` draws one frame to a file without opening a window.

## Speed

CPU time to build the tree, lay it out and paint it into a scene, with something changing every
frame. Medians of 600 frames, the same in three rounds to within 2%. Apple M4, 1600×1000 at 2x,
Blood 0.0.23, gpui 0.3.0 in release mode.

| Tree | vein | gpui | |
| --- | ---: | ---: | ---: |
| 500 cells, no text | 0.15 ms | 2.07 ms | 14x |
| 500 cells with text | 0.19 ms | 2.33 ms | 12x |
| 2,000 cells with text | 0.76 ms | 9.29 ms | 12x |

Read these with care:

- gpui's figure is all of `Window::draw`, which also does things vein doesn't do at all, such as
  keyboard dispatch and accessibility. Some of the gap is missing features.
- It's one kind of tree (a dense grid), rebuilt in full each frame. gpui can cache views that
  didn't change; vein can't.
- GPU time, startup, memory and input latency haven't been compared.

Where the time goes away:

- **Flat arrays.** The tree is a few pre-order arrays that are cleared and refilled, so a warm frame
  allocates nothing (a test checks this).
- **Four linear layout passes** (widths up, widths down, heights up, positions down) in place of
  recursive measuring.
- **One draw call.** Every quad, shadow and glyph is a 64-byte instance, kept in paint order, so
  there's nothing to sort or batch.
- **Messages, not callbacks.** `on_click` stores a value; nothing is boxed.

## Layout

Same rules as gpui, including where it departs from CSS. `bench/parity.sh [SEED] [TREES]` lays out
random trees in both and compares every box. Over 9,300 trees (356,410 boxes, seeds 1 to 7) none
differed by more than 1 pt, the slack allowed for gpui's rounding to device pixels.

Those trees mix rows, columns and blocks with sizes, fractions, limits, flex factors, gaps, padding,
margins, borders, clipping and absolute boxes. They don't cover text, contradictory limits, or an
absolute box pinned on opposite sides. One known difference: vertical margins of children in a
`div()` collapse in gpui and add up here.

## What's missing

- Layout: wrapping, grid, baseline alignment, aspect ratio, reversed directions.
- Input: keyboard events, focus, text editing, IME, drag and drop. Horizontal scrolling.
- Drawing: images, SVG, paths, gradients, underlines, opacity, per-corner radii.
- App: menus (so no ⌘Q), several windows, accessibility, animation. While a window is being
  resized, its content isn't redrawn until the drag ends.

## Code

- `core/`: tree, layout, text cache, scene, frame. No platform code.
- `mac/`: window, events, Metal and CoreText (`host.m`), and the app loop.
- `examples/demo/`: a counter beside a list of 100,000 rows.
- `bench/`: the speed and layout comparisons with gpui.
