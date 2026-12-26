use super::*;
use crate::SketchRect;

fn rect(x: f32, y: f32, width: f32, height: f32) -> SketchRect {
    SketchRect {
        x,
        y,
        width,
        height,
    }
}

/// A box 100 square wanted at 0,0, with a gap of 10.
fn input(taken: Vec<SketchRect>) -> ClearSpotInput {
    ClearSpotInput {
        width: 100.0,
        height: 100.0,
        near: rect(50.0, 50.0, 0.0, 0.0),
        taken,
        gap: 10.0,
        left: None,
        right: None,
        top: None,
    }
}

fn spot(input: ClearSpotInput) -> (f32, f32) {
    let at = clear_spot(input).unwrap();
    (at.x, at.y)
}

/// Whether the box at `at` keeps the gap from everything.
fn keeps_off(input: &ClearSpotInput, at: (f32, f32)) -> bool {
    let (x, y) = (f64::from(at.0), f64::from(at.1));
    let (w, h, gap) = (
        f64::from(input.width),
        f64::from(input.height),
        f64::from(input.gap),
    );
    input.taken.iter().all(|t| {
        let (left, top) = (f64::from(t.x), f64::from(t.y));
        x + w <= left - gap
            || x >= left + f64::from(t.width) + gap
            || y + h <= top - gap
            || y >= top + f64::from(t.height) + gap
    })
}

#[test]
fn a_clear_box_stands_where_it_is_wanted() {
    assert_eq!(spot(input(vec![])), (0.0, 0.0));
    // Under what it belongs by, left edges level, the gap between.
    let under = ClearSpotInput {
        near: rect(30.0, 40.0, 200.0, 50.0),
        ..input(vec![rect(30.0, 40.0, 200.0, 50.0)])
    };
    assert_eq!(spot(under), (30.0, 100.0));
    // What is exactly the gap away is not in the way.
    assert_eq!(spot(input(vec![rect(110.0, 0.0, 50.0, 50.0)])), (0.0, 0.0));
}

#[test]
fn one_box_in_the_way_moves_it_off_by_the_shortest_side() {
    for (taken, at) in [
        (rect(-500.0, -50.0, 1000.0, 70.0), (0.0, 30.0)),
        (rect(-50.0, -500.0, 70.0, 1000.0), (30.0, 0.0)),
        (rect(80.0, -500.0, 120.0, 1000.0), (-30.0, 0.0)),
        (rect(-500.0, 80.0, 1000.0, 120.0), (0.0, -30.0)),
    ] {
        assert_eq!(spot(input(vec![taken.clone()])), at, "{taken:?}");
    }
    // The same way out in every direction: down.
    let square = input(vec![rect(0.0, 0.0, 100.0, 100.0)]);
    assert_eq!(spot(square), (0.0, 110.0));
}

#[test]
fn hemmed_in_on_all_sides_it_goes_past_them() {
    let ring = vec![
        rect(-200.0, -200.0, 500.0, 190.0),
        rect(-200.0, 110.0, 500.0, 190.0),
        rect(-200.0, -10.0, 190.0, 120.0),
        rect(95.0, -10.0, 205.0, 120.0),
    ];
    let round = input(ring);
    let at = spot(round.clone());
    assert_eq!(at, (0.0, 310.0));
    assert!(keeps_off(&round, at));
}

#[test]
fn three_thousand_boxes_are_never_overlapped() {
    let mut seed = 0x2545_f491_4f6c_dd1d_u64;
    let mut random = move |below: f32| {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        (seed % 1_000_000) as f32 / 1_000_000.0 * below
    };
    let taken: Vec<_> = (0..3000)
        .map(|_| {
            rect(
                random(2000.0),
                random(6000.0),
                1.0 + random(60.0),
                1.0 + random(40.0),
            )
        })
        .collect();
    let start = std::time::Instant::now();
    for n in 0..20 {
        let asked = ClearSpotInput {
            width: 1.0 + random(600.0),
            height: 1.0 + random(400.0),
            near: rect(random(2000.0), random(6000.0), 0.0, 0.0),
            left: (n % 2 == 0).then_some(100.0),
            right: (n % 2 == 0).then_some(1500.0),
            ..input(taken.clone())
        };
        let at = spot(asked.clone());
        assert!(keeps_off(&asked, at), "{n} {at:?}");
    }
    // Far more than a busy Mac needs in a debug build; merging the nearest boxes first took minutes.
    assert!(start.elapsed().as_secs() < 5, "{:?}", start.elapsed());
}

/// What `clear_spot` counts a step away from the wanted place.
fn cost(wanted: (f32, f32), at: (f32, f32)) -> f64 {
    let (dx, dy) = (f64::from(at.0 - wanted.0), f64::from(at.1 - wanted.1));
    let dx = dx * if dx > 0.0 { 1.1 } else { 1.5 };
    let dy = dy * if dy > 0.0 { 1.0 } else { 2.0 };
    dx * dx + dy * dy
}

#[test]
fn no_clear_place_is_nearer() {
    let mut seed = 0x9e37_79b9_7f4a_7c15_u64;
    // Whole numbers, so that nothing is rounded.
    let mut random = move |below: u64| {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        (seed % below) as f32
    };
    for n in 0..300 {
        let taken: Vec<_> = (0..12)
            .map(|_| {
                rect(
                    random(600),
                    random(600),
                    10.0 + random(200),
                    10.0 + random(120),
                )
            })
            .collect();
        let asked = ClearSpotInput {
            near: rect(50.0 + random(500), 50.0 + random(500), 0.0, 0.0),
            left: (n % 3 == 0).then_some(0.0),
            right: (n % 3 == 0).then_some(700.0),
            top: (n % 2 == 0).then_some(0.0),
            ..input(taken)
        };
        let (left, top) = (
            asked.left.unwrap_or(f32::MIN),
            asked.top.unwrap_or(f32::MIN),
        );
        let far = asked.right.map_or(f32::MAX, |r| r - 100.0);
        let wanted = (
            (asked.near.x - 50.0).min(far).max(left),
            (asked.near.y - 50.0).max(top),
        );
        // Every pair of an edge across and an edge down.
        let (mut xs, mut ys) = (vec![wanted.0], vec![wanted.1]);
        for t in &asked.taken {
            xs.extend([t.x + t.width + 10.0, t.x - 110.0]);
            ys.extend([t.y + t.height + 10.0, t.y - 110.0]);
        }
        let nearest = xs
            .iter()
            .flat_map(|x| ys.iter().map(|y| (*x, *y)))
            .filter(|(x, y)| *x >= left && *x <= far && *y >= top && keeps_off(&asked, (*x, *y)))
            .map(|at| cost(wanted, at))
            .fold(f64::INFINITY, f64::min);
        let at = spot(asked.clone());
        assert!(keeps_off(&asked, at), "{n} {at:?}");
        assert_eq!(cost(wanted, at), nearest, "{n} {at:?}");
    }
}

#[test]
fn it_stays_inside_its_bounds() {
    let held = |taken| ClearSpotInput {
        left: Some(0.0),
        right: Some(150.0),
        top: Some(0.0),
        ..input(taken)
    };
    // Wanted outside them.
    let outside = ClearSpotInput {
        near: rect(900.0, -900.0, 0.0, 0.0),
        ..held(vec![])
    };
    assert_eq!(spot(outside), (50.0, 0.0));
    // No room beside and none above.
    let below = held(vec![rect(0.0, 0.0, 150.0, 80.0)]);
    assert_eq!(spot(below), (0.0, 90.0));
    // Wider than they allow: at the left one, below everything.
    let wide = ClearSpotInput {
        width: 400.0,
        ..held(vec![rect(900.0, 500.0, 10.0, 10.0)])
    };
    assert_eq!(spot(wide.clone()), (0.0, 520.0));
    assert!(keeps_off(&wide, spot(wide.clone())));
}

#[test]
fn far_off_coordinates_are_as_good() {
    let far = ClearSpotInput {
        near: rect(-1_000_000.0, -2_000_000.0, 100.0, 40.0),
        ..input(vec![rect(-1_000_000.0, -2_000_000.0, 100.0, 40.0)])
    };
    assert_eq!(spot(far), (-1_000_000.0, -1_999_950.0));
    let odd = ClearSpotInput {
        width: 100.3,
        height: 33.7,
        near: rect(-77_777.3, -55_555.7, 12.1, 9.9),
        ..input(vec![
            rect(-77_790.9, -55_545.3, 200.7, 71.1),
            rect(-77_900.1, -55_600.5, 90.9, 300.3),
        ])
    };
    let at = spot(odd.clone());
    assert!(keeps_off(&odd, at), "{at:?}");
}

#[test]
fn what_is_not_a_number_is_refused() {
    let bad = [
        ClearSpotInput {
            width: f32::NAN,
            ..input(vec![])
        },
        ClearSpotInput {
            height: -1.0,
            ..input(vec![])
        },
        ClearSpotInput {
            top: Some(f32::INFINITY),
            ..input(vec![])
        },
        input(vec![rect(0.0, f32::NAN, 1.0, 1.0)]),
    ];
    assert!(bad.into_iter().all(|b| clear_spot(b).is_err()));
}

#[test]
#[cfg_attr(debug_assertions, ignore = "timed: cargo test --release")]
fn a_full_page_gives_a_place_in_milliseconds() {
    let taken: Vec<_> = (0..3000)
        .map(|i| rect((i % 50) as f32 * 30.0, (i / 50) as f32 * 40.0, 28.0, 36.0))
        .collect();
    let asked = ClearSpotInput {
        near: rect(700.0, 1200.0, 0.0, 0.0),
        ..input(taken)
    };
    let mut times: Vec<_> = (0..11)
        .map(|_| {
            let input = asked.clone();
            let start = std::time::Instant::now();
            std::hint::black_box(spot(input));
            start.elapsed()
        })
        .collect();
    times.sort();
    println!("a place among 3,000 boxes: {:?}", times[5]);
    assert!(times[5].as_millis() < 50, "{:?}", times[5]);
}
