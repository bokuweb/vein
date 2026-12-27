//! gpui side of the frame benchmark. `bench/vein` builds the same tree; keep the two in step.
//! Times `Window::draw`: element construction, layout, prepaint, paint and `Scene::finish`.
use std::time::Instant;

use gpui::{
    App, Bounds, Context, SharedString, Window, WindowBounds, WindowOptions, div, prelude::*, px,
    rgb, size,
};

struct Grid {
    cols: usize,
    rows: usize,
    text: bool,
    frame: usize,
    labels: Vec<SharedString>,
}

const PALETTE: [u32; 6] = [0xe06c75, 0x98c379, 0xe5c07b, 0x61afef, 0xc678dd, 0x56b6c2];

impl Render for Grid {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div()
            .size_full()
            .flex()
            .flex_row()
            .gap(px(4.))
            .p(px(8.))
            .bg(rgb(0x1e2127))
            .text_size(px(10.))
            .line_height(px(14.))
            .text_color(rgb(0xd7dae0))
            .children((0..self.cols).map(|c| {
                div()
                    .flex()
                    .flex_col()
                    .flex_1()
                    .gap(px(1.))
                    .children((0..self.rows).map(|r| {
                        let i = c * self.rows + r;
                        div()
                            .flex()
                            .flex_row()
                            .items_center()
                            .h(px(18.))
                            .px(px(4.))
                            .gap(px(4.))
                            .rounded(px(4.))
                            .border_1()
                            .border_color(rgb(0x3a3f4b))
                            .bg(rgb(if i % 2 == 0 { 0x282c34 } else { 0x2c313a }))
                            .child(div().size(px(10.)).rounded(px(5.)).bg(rgb(PALETTE[i % 6])))
                            .child(
                                div()
                                    .flex_1()
                                    .when(self.text, |d| d.child(self.labels[i].clone())),
                            )
                            .child(
                                div()
                                    .w(px(30.))
                                    .h(px(4.))
                                    .rounded(px(2.))
                                    .bg(rgb(0x3a3f4b))
                                    .child(
                                        div()
                                            .h(px(4.))
                                            .w(px(((i * 7 + self.frame) % 31) as f32))
                                            .rounded(px(2.))
                                            .bg(rgb(0x61afef)),
                                    ),
                            )
                    }))
            }))
    }
}

fn main() {
    let args: Vec<usize> = std::env::args()
        .skip(1)
        .filter_map(|a| a.parse().ok())
        .collect();
    let [cols, rows, text, frames] = args[..] else {
        eprintln!("usage: vein-gpui-baseline COLS ROWS TEXT(0|1) FRAMES");
        std::process::exit(2);
    };
    gpui_platform::application().run(move |cx: &mut App| {
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(Bounds::centered(
                None,
                size(px(1600.), px(1000.)),
                cx,
            ))),
            focus: false,
            show: false,
            ..Default::default()
        };
        let opening = cx.open_window(options, move |_, cx| {
            cx.new(|_| Grid {
                cols,
                rows,
                text: text == 1,
                frame: 0,
                labels: (0..cols * rows)
                    .map(|i| format!("Item {i}").into())
                    .collect(),
            })
        });
        cx.spawn(async move |cx| {
            let window = opening.await.unwrap();
            cx.update(|cx| {
                let mut ns = Vec::with_capacity(frames);
                for f in 0..frames + 60 {
                    window
                        .update(cx, |grid, window, cx| {
                            grid.frame = f;
                            cx.notify();
                            window.refresh();
                        })
                        .unwrap();
                    let elapsed = cx
                        .update_window(window.into(), |_, window, cx| {
                            let t = Instant::now();
                            window.draw(cx).clear(cx);
                            t.elapsed()
                        })
                        .unwrap();
                    if f >= 60 {
                        ns.push(elapsed.as_nanos() as u64);
                    }
                }
                ns.sort_unstable();
                println!(
                    "gpui cells={} text={} median_us={:.1} p95_us={:.1} min_us={:.1}",
                    cols * rows,
                    text,
                    ns[ns.len() / 2] as f64 / 1e3,
                    ns[ns.len() * 95 / 100] as f64 / 1e3,
                    ns[0] as f64 / 1e3
                );
                std::process::exit(0);
            });
        })
        .detach();
    });
}
