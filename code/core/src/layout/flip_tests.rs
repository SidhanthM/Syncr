use super::*;

fn read(name: &str) -> serde_json::Value {
    let path = format!("{}/../shared/layout/{name}", env!("CARGO_MANIFEST_DIR"));
    serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap()
}
fn close(a: f32, b: f32) -> bool {
    (a - b).abs() < 1e-3
}
fn num(v: &serde_json::Value, key: &str) -> f32 {
    v[key].as_f64().unwrap_or_else(|| panic!("{key} in {v}")) as f32
}
fn input(v: &serde_json::Value) -> PullInput {
    serde_json::from_value(v["kind"].clone()).unwrap()
}

#[test]
fn the_rules_are_the_numbers_the_apps_used_to_type() {
    let r = page_rules();
    assert_eq!(
        (r.page_gap, r.flip_gap, r.side_margin, r.vertical_margin),
        (20.6, 400.0, 20.6, 62.0)
    );
    assert!(close(r.units_per_xnotes_px, 1600.0 / 1240.157));
    assert_eq!(
        (r.min_zoom, r.max_zoom, r.zoom_step, r.fit_snap),
        (0.12, 16.0, 1.25, 0.05)
    );
    assert_eq!(
        (r.legacy_width, r.legacy_view_height, r.legacy_phone_column),
        (4800.0, 3000.0, 1600.0)
    );
    assert_eq!(r.new_page_width, 1600.0);
    assert!(
        (r.new_page_height - 2262.9).abs() < 0.05,
        "A4 is {}",
        r.new_page_height
    );
    assert_eq!(
        (r.flip_min_dp, r.flip_fraction, r.add_fraction),
        (75.0, 0.09, 0.22)
    );
    assert_eq!(
        (r.flip_boost_from, r.flip_boost_to, r.flip_boost),
        (125.0, 250.0, 1.2)
    );
    assert_eq!((r.resist, r.max_stretch, r.trigger), (0.5, 320.0, 250.0));
    assert_eq!(
        (
            r.flick_dp_per_s,
            r.flick_share,
            r.flick_window_ms,
            r.veto_dp_per_s
        ),
        (850.0, 0.55, 180, 170.0)
    );
}

#[test]
fn shared_thresholds_vectors() {
    let file = read("flip-v1.json");
    let all = file["thresholds"].as_array().unwrap();
    assert!(all.len() >= 8);
    for v in all {
        let i = &v["input"];
        let got = pull_thresholds(
            num(i, "view_width"),
            num(i, "zoom_percent"),
            input(i),
            num(i, "density"),
        );
        let e = &v["expected"];
        let name = &v["name"];
        for (key, g) in [
            ("flip", got.flip),
            ("add", got.add),
            ("flick_flip", got.flick_flip),
            ("flick_speed", got.flick_speed),
            ("veto_speed", got.veto_speed),
            ("vertical_add", got.vertical_add),
            ("stretch_cap", got.stretch_cap),
        ] {
            assert!(
                close(g, num(e, key)),
                "{name}: {key} {g} vs {}",
                num(e, key)
            );
        }
    }
}

#[test]
fn shared_decision_vectors() {
    let file = read("flip-v1.json");
    let all = file["decisions"].as_array().unwrap();
    assert!(all.len() >= 25);
    for v in all {
        let i = &v["input"];
        let t = pull_thresholds(
            num(i, "view_width"),
            num(i, "zoom_percent"),
            input(i),
            num(i, "density"),
        );
        let axis: PullAxis = serde_json::from_value(i["axis"].clone()).unwrap();
        let got = flip_decision(
            t,
            axis,
            num(i, "pull"),
            num(i, "velocity"),
            i["age_ms"].as_i64().unwrap(),
            i["last"].as_bool().unwrap(),
        );
        let want: PageFlip = serde_json::from_value(v["expected"].clone()).unwrap();
        assert_eq!(got, want, "{}", v["name"]);
    }
}

fn rects(v: &serde_json::Value) -> Vec<PageRect> {
    v.as_array()
        .unwrap()
        .iter()
        .map(|r| PageRect {
            sheet_id: r["sheet_id"].as_str().unwrap().into(),
            row: r["row"].as_u64().unwrap() as u32,
            x: num(r, "x"),
            y: num(r, "y"),
            width: num(r, "width"),
            height: num(r, "height"),
        })
        .collect()
}
fn same(name: &str, got: &[PageRect], want: &[PageRect]) {
    assert_eq!(got.len(), want.len(), "{name}");
    for (g, e) in got.iter().zip(want) {
        assert_eq!((&g.sheet_id, g.row), (&e.sheet_id, e.row), "{name}");
        for (a, b) in [
            (g.x, e.x),
            (g.y, e.y),
            (g.width, e.width),
            (g.height, e.height),
        ] {
            assert!(close(a, b), "{name}: {g:?} vs {e:?}");
        }
    }
}

#[test]
fn shared_strip_vectors() {
    let file = read("strip-v1.json");
    let all = file["strips"].as_array().unwrap();
    assert!(all.len() >= 6);
    for v in all {
        let got = layout_strip(rects(&v["input"]["rects"]), num(&v["input"], "gap"));
        same(v["name"].as_str().unwrap(), &got, &rects(&v["expected"]));
    }
}

#[test]
fn shared_note_layout_vectors() {
    let file = read("strip-v1.json");
    let all = file["note_layouts"].as_array().unwrap();
    assert!(all.len() >= 5);
    for v in all {
        let i = &v["input"];
        let pages: Vec<NotePageExtent> = serde_json::from_value(i["pages"].clone()).unwrap();
        let mode: PageMode = serde_json::from_value(i["mode"].clone()).unwrap();
        let got = layout_note_pages(pages, mode, i["flip"].as_bool().unwrap());
        same(v["name"].as_str().unwrap(), &got, &rects(&v["expected"]));
    }
}
