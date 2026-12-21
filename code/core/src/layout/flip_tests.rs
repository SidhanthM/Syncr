use super::*;

#[test]
fn the_rules_are_the_numbers_the_apps_used_to_type() {
    let r = page_rules();
    assert_eq!((r.side_margin, r.vertical_margin), (20.6, 62.0));
    assert!((r.units_per_xnotes_px - 1600.0 / 1240.157).abs() < 1e-3);
    assert_eq!(
        (r.min_zoom, r.max_zoom, r.zoom_step, r.fit_snap),
        (0.12, 16.0, 1.25, 0.05)
    );
    assert_eq!(
        (r.legacy_width, r.legacy_view_height, r.legacy_phone_column),
        (4800.0, 3000.0, 1600.0)
    );
}
