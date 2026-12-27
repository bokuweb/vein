//! Lays out the trees `vein-parity` prints with gpui, and compares every element's bounds.
use std::{cell::RefCell, io::Read, rc::Rc};

use gpui::{
    AlignItems, AnyElement, App, Bounds, Context, DefiniteLength, Div, JustifyContent, Length,
    Overflow, Pixels, Render, Window, WindowBounds, WindowOptions, div, prelude::*, px, relative,
    size,
};

#[derive(Clone)]
struct Node {
    end: usize,
    f: Vec<String>,
}
type Seen = Rc<RefCell<Vec<Option<Bounds<Pixels>>>>>;

struct Tree {
    nodes: Vec<Node>,
    seen: Seen,
}

fn n(s: &str) -> f32 {
    s.parse::<i64>().unwrap() as f32 / 64.
}
fn definite(s: &str) -> Option<DefiniteLength> {
    match s.as_bytes()[0] {
        b'p' => Some(px(n(&s[1..])).into()),
        b'f' => Some(relative(n(&s[1..]))),
        _ => None,
    }
}
fn length(s: &str) -> Length {
    definite(s).map_or(Length::Auto, Length::Definite)
}
fn align(s: &str) -> Option<AlignItems> {
    Some(match s {
        "s" => AlignItems::FlexStart,
        "c" => AlignItems::Center,
        "e" => AlignItems::FlexEnd,
        "x" => AlignItems::Stretch,
        _ => return None,
    })
}

fn build(tree: &Tree, i: usize) -> Div {
    let node = &tree.nodes[i];
    let f = &node.f;
    let mut d = match f[0].as_str() {
        "r" => div().flex().flex_row(),
        "c" => div().flex().flex_col(),
        _ => div(),
    };
    let s = d.style();
    if f[0] != "b" {
        s.align_items = align(&f[1]);
        s.justify_content = Some(match f[3].as_str() {
            "c" => JustifyContent::Center,
            "e" => JustifyContent::FlexEnd,
            "b" => JustifyContent::SpaceBetween,
            "a" => JustifyContent::SpaceAround,
            "v" => JustifyContent::SpaceEvenly,
            _ => JustifyContent::FlexStart,
        });
    }
    s.align_self = align(&f[2]);
    if f[5] == "1" {
        s.overflow.x = Some(Overflow::Hidden);
        s.overflow.y = Some(Overflow::Hidden);
    }
    s.size.width = Some(length(&f[6]));
    s.size.height = Some(length(&f[7]));
    s.flex_basis = Some(length(&f[8]));
    if f[4] == "1" {
        d = d.absolute();
        let s = d.style();
        s.inset.left = Some(length(&f[9]));
        s.inset.top = Some(length(&f[10]));
        s.inset.right = Some(length(&f[11]));
        s.inset.bottom = Some(length(&f[12]));
    }
    let v: Vec<f32> = f[13..].iter().map(|s| n(s)).collect();
    if v[0] >= 0. {
        d = d.min_w(px(v[0]));
    }
    if v[1] >= 0. {
        d = d.min_h(px(v[1]));
    }
    if v[2] < 1e6 {
        d = d.max_w(px(v[2]));
    }
    if v[3] < 1e6 {
        d = d.max_h(px(v[3]));
    }
    let s = d.style();
    s.flex_grow = Some(v[4]);
    s.flex_shrink = Some(v[5]);
    d = d
        .gap(px(v[6]))
        .pl(px(v[7]))
        .pt(px(v[8]))
        .pr(px(v[9]))
        .pb(px(v[10]))
        .ml(px(v[11]))
        .mt(px(v[12]))
        .mr(px(v[13]))
        .mb(px(v[14]));
    if v[15] > 0. {
        d = d.border_1();
    }
    if i == 0 {
        d = d.size_full();
    }
    let (mut kids, mut ids) = (Vec::<AnyElement>::new(), Vec::new());
    let mut c = i + 1;
    while c < node.end {
        ids.push(c);
        kids.push(build(tree, c).into_any_element());
        c = tree.nodes[c].end;
    }
    let seen = tree.seen.clone();
    d.on_children_prepainted(move |bounds, _, _| {
        for (id, b) in ids.iter().zip(bounds) {
            seen.borrow_mut()[*id] = Some(b);
        }
    })
    .children(kids)
}

/// The style fields that aren't at their defaults.
fn describe(f: &[String]) -> String {
    const NAMES: [&str; 29] = [
        "dir", "align", "self", "justify", "abs", "clip", "w", "h", "basis", "left", "top", "right",
        "bottom", "min_w", "min_h", "max_w", "max_h", "grow", "shrink", "gap", "pl", "pt", "pr",
        "pb", "ml", "mt", "mr", "mb", "border",
    ];
    let show = |v: &str| match v.as_bytes()[0] {
        b'p' => format!("{}px", n(&v[1..])),
        b'f' => format!("{}%", n(&v[1..]) * 100.),
        _ => v.parse::<i64>().map_or(v.to_string(), |i| (i as f32 / 64.).to_string()),
    };
    let skip = |v: &str| matches!(v, "a" | "-" | "0" | "-64" | "64000000");
    // Zero is meaningful for a basis or a maximum, but those print as `p0` or are never zero.
    NAMES.iter().zip(f).filter(|(k, v)| !skip(v) && (**k, v.as_str()) != ("shrink", "64"))
        .map(|(k, v)| format!("{k}={}", if ["dir", "align", "self", "justify"].contains(k) { v.clone() } else { show(v) }))
        .collect::<Vec<_>>().join(" ")
}

impl Render for Tree {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        build(self, 0)
    }
}

fn main() {
    let mut text = String::new();
    std::io::stdin().read_to_string(&mut text).unwrap();
    let mut trees: Vec<Vec<Node>> = Vec::new();
    for line in text.lines() {
        if line.starts_with("tree") {
            trees.push(Vec::new());
            continue;
        }
        let mut parts = line.split(' ').map(str::to_string);
        let end = parts.next().unwrap().parse().unwrap();
        trees.last_mut().unwrap().push(Node { end, f: parts.collect() });
    }
    assert!(!trees.is_empty(), "no trees on stdin");
    gpui_platform::application().run(move |cx: &mut App| {
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(Bounds::centered(
                None,
                size(px(400.), px(300.)),
                cx,
            ))),
            titlebar: None,
            focus: false,
            show: false,
            ..Default::default()
        };
        let seen = Seen::default();
        let shared = seen.clone();
        let opening = cx.open_window(options, move |_, cx| {
            cx.new(|_| Tree { nodes: vec![Node { end: 1, f: "b x - s 0 0 a a a a a a a -64 -64 64000000 64000000 0 64 0 0 0 0 0 0 0 0 0 0".split(' ').map(str::to_string).collect() }], seen: shared })
        });
        cx.spawn(async move |cx| {
            let window = opening.await.unwrap();
            cx.update(|cx| {
                let (mut boxes, mut bad_boxes, mut bad_trees) = (0, 0, 0);
                let mut reports: Vec<(usize, String)> = Vec::new();
                for (t, nodes) in trees.iter().enumerate() {
                    *seen.borrow_mut() = vec![None; nodes.len()];
                    window
                        .update(cx, |tree, window, cx| {
                            tree.nodes = nodes.clone();
                            cx.notify();
                            window.refresh();
                        })
                        .unwrap();
                    cx.update_window(window.into(), |_, window, cx| window.draw(cx).clear(cx)).unwrap();
                    let mut report = format!("tree {t}\n");
                    let mut bad = false;
                    for (i, b) in seen.borrow().iter().enumerate() {
                        let f = &nodes[i].f;
                        let want: Vec<f32> = f[f.len() - 4..].iter().map(|s| n(s)).collect();
                        let mut got = vec![0., 0., 400., 300.];
                        if i > 0 {
                            let b = b.expect("every element is prepainted");
                            got = [b.origin.x, b.origin.y, b.size.width, b.size.height].map(f32::from).to_vec();
                        }
                        boxes += 1;
                        // gpui rounds to device pixels at every level.
                        let differs = got.iter().zip(&want).any(|(g, w)| (g - w).abs() > 1.01);
                        bad_boxes += differs as usize;
                        bad |= differs;
                        report += &format!(
                            "{} {i}..{} {}\n      gpui {got:?} vein {want:?}\n",
                            if differs { "!" } else { " " },
                            nodes[i].end,
                            describe(f)
                        );
                    }
                    if bad {
                        bad_trees += 1;
                        reports.push((nodes.len(), report));
                    }
                }
                reports.sort();
                for (_, report) in reports.iter().take(3) {
                    println!("{report}");
                }
                println!("parity: {} trees, {boxes} boxes; {bad_trees} trees and {bad_boxes} boxes differ", trees.len());
                std::process::exit((bad_trees > 0) as i32);
            });
        })
        .detach();
    });
}
