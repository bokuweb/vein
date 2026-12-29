# vein

A GPU-rendered UI library written in [Blood](https://blood-lang.org), modelled on Zed's
[gpui](https://crates.io/crates/gpui) and built to spend less CPU time per frame. It is an early
core, not a drop-in replacement: see [What's missing](#whats-missing). macOS only.

```blood
@derive(Copy, Eq) enum Msg { Greet }
struct State { greeting: str }
const NAME: u64 = 1

fn draw(s: State, mut f: vein.Frame<Msg>) {
    f.el(vein.col().size_full().p(16.0).gap(8.0).text_color(vein.rgb(0xd7dae0))) { mut f =>
        f.input(NAME, vein.div().p(6.0).border(1.0, vein.rgb(0x3a4150)).focus_border(vein.rgb(0x61afef)), "Your name", .None, .Some(.Greet))
        f.el(vein.div().p(6.0).rounded(6.0).bg(vein.rgb(0x3a4150)).hover_bg(vein.rgb(0x4b5468))) { mut f =>
            f.on_click(.Greet)
            f.text("Greet")
        }
        f.text(s.greeting)
    }
}

fn on(mut s: State, mut f: vein.Frame<Msg>, move m: Msg) {
    match m { .Greet => s.greeting = "Hello, ${f.value(NAME)}" }
}

pub fn main() -> u8 {
    provide { std.sys.Host, vein.mac.Host, vein.mac.CoreText, vein.mac.Pasteboard } {
        vein.mac.run<State, Msg>("greeter", 400.0, 300.0, State { greeting: "" }, draw, on)
    }
}
```

## Running it

Needs Blood 0.0.23 and the Xcode Command Line Tools.

```sh
blood build vein_demo.main -o target/vein-demo && ./target/vein-demo
blood test
mac/test.sh              # the macOS side's keys, input method and clipboard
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

These figures are from before text inputs were added, which made a frame of the largest tree take
1.7% more instructions.

## Input

- `f.focusable(id)` lets an element take the keyboard focus, by click, Tab or `f.focus(id)`.
  `focus_border` shows it, and Enter or Space presses it if it's clickable.
- `f.on_key("cmd-k", msg)` binds a key to an element and everything in it. The innermost binding wins,
  after the keys a focused input edits with. Bindings on the root always count.
- `f.input(id, ...)` is one line and `f.text_area(id, ...)` several. The frame keeps their text: read it
  with `f.value(id)`, replace it with `f.set_value(id, text)`. They have the macOS editing keys, undo,
  copy and paste, selection by pointer, and input methods such as Japanese.
- Every edit reshapes the input's whole text, so they suit forms and notes, not a code editor.

## Layout

Same rules as gpui, including where it departs from CSS. `bench/parity.sh [SEED] [TREES]` lays out
random trees in both and compares every box. Over 11,800 trees (452,722 boxes, seeds 1 to 9) none
differed by more than 1 pt, the slack allowed for gpui's rounding to device pixels.

Those trees mix rows, columns and blocks with sizes, fractions, limits, flex factors, gaps, padding,
margins, borders, clipping and absolute boxes. They don't cover text, contradictory limits, or an
absolute box pinned on opposite sides. One known difference: vertical margins of children in a
`div()` collapse in gpui and add up here.

## What's missing

- Layout: wrapping, grid, baseline alignment, aspect ratio, reversed directions.
- Input: drag and drop, horizontal scrolling, key-up events, key sequences, right-to-left text in
  inputs.
- Drawing: images, SVG, paths, gradients, underlines, opacity, per-corner radii.
- App: custom menus, several windows, accessibility, animation. While a window is being
  resized, its content isn't redrawn until the drag ends.

## Code

- `core/`: tree, layout, text cache, scene, frame, text editing. No platform code.
- `mac/`: window, events, Metal and CoreText (`host.m`), and the app loop.
- `examples/demo/`: a form beside a list of 100,000 rows.
- `bench/`: the speed and layout comparisons with gpui.
