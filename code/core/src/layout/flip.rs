//! The numbers a person meets in the page views, decided once for both apps (deepen link v2, part G):
//! `page_rules`, read once per app like `wire_limits()`.
use crate::{CANVAS_PHONE_COLUMN, CANVAS_VIEW_HEIGHT, CANVAS_WIDTH};

const SIDE_MARGIN: f32 = 20.6;
const VERTICAL_MARGIN: f32 = 62.0;
/// 1600 note units are 1240.157 xnotes px, so A4 portrait is exactly 1600 wide.
const UNITS_PER_XNOTES_PX: f32 = 1600.0 / 1240.157;
const MIN_ZOOM: f32 = 0.12;
const MAX_ZOOM: f32 = 16.0;
const CANVAS_MIN_ZOOM: f32 = 0.02;
const CANVAS_MAX_ZOOM: f32 = 64.0;
const ZOOM_STEP: f32 = 1.25;
const FIT_SNAP: f32 = 0.05;

/// Every number a person meets in the page views, read once per app like `wire_limits()`.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PageRules {
    /// Space the view may show left and right of the pages, and above and below them in scroll mode.
    pub side_margin: f32,
    pub vertical_margin: f32,
    /// Note units per xnotes px (1600 / 1240.157); xnotes zoom percentages are relative to it.
    pub units_per_xnotes_px: f32,
    /// Zoom limits and the button step, as a factor of 100%; the fit-width snap is a share.
    pub min_zoom: f32,
    pub max_zoom: f32,
    pub zoom_step: f32,
    pub fit_snap: f32,
    /// A Canvas's zoom limits, as a factor of 100%.
    pub canvas_min_zoom: f32,
    pub canvas_max_zoom: f32,
    /// The auto-height page: one column this wide, this tall to start with, the phone showing
    /// `legacy_phone_column` of it.
    pub legacy_width: f32,
    pub legacy_view_height: f32,
    pub legacy_phone_column: f32,
}

#[uniffi::export]
pub fn page_rules() -> PageRules {
    PageRules {
        side_margin: SIDE_MARGIN,
        vertical_margin: VERTICAL_MARGIN,
        units_per_xnotes_px: UNITS_PER_XNOTES_PX,
        min_zoom: MIN_ZOOM,
        max_zoom: MAX_ZOOM,
        zoom_step: ZOOM_STEP,
        fit_snap: FIT_SNAP,
        canvas_min_zoom: CANVAS_MIN_ZOOM,
        canvas_max_zoom: CANVAS_MAX_ZOOM,
        legacy_width: CANVAS_WIDTH,
        legacy_view_height: CANVAS_VIEW_HEIGHT,
        legacy_phone_column: CANVAS_PHONE_COLUMN,
    }
}
