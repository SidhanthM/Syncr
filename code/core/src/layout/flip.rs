//! What a person does to pages, decided once for both apps (deepen link v2, part G): the numbers
//! (`page_rules`), when a pull flips or adds a page (`pull_thresholds`, `flip_decision`) and where the
//! pages of a paginated note sit (`layout_strip`, `layout_note_pages`). Pure; the apps keep the
//! per-frame work (tracking the pull, drawing the stretch, the spring and the glide) and the haptic.
//! Vectors: `code/shared/layout/flip-v1.json` and `strip-v1.json`.
use super::pages::{PageExtent, PageMode, PageRect, layout_pages};
use crate::{CANVAS_PHONE_COLUMN, CANVAS_VIEW_HEIGHT, CANVAS_WIDTH, DEFAULT_PAGE_GAP, page_sizes};

/// Between rows of a paginated strip: at least 100 dp of desk, in units at the phone's fit scale.
const FLIP_GAP: f32 = 400.0;
const SIDE_MARGIN: f32 = 20.6;
const VERTICAL_MARGIN: f32 = 62.0;
/// 1600 note units are 1240.157 xnotes px, so A4 portrait is exactly 1600 wide.
const UNITS_PER_XNOTES_PX: f32 = 1600.0 / 1240.157;
const MIN_ZOOM: f32 = 0.12;
const MAX_ZOOM: f32 = 16.0;
const CANVAS_MIN_ZOOM: f32 = 0.02;
const CANVAS_MAX_ZOOM: f32 = 64.0;
/// A ruling is 1.5 xnotes px thick, and a dot of dotted paper 2 px in radius.
const RULING_WIDTH: f32 = 1.5 * UNITS_PER_XNOTES_PX;
const DOT_RADIUS: f32 = 2.0 * UNITS_PER_XNOTES_PX;
const ZOOM_STEP: f32 = 1.25;
const FIT_SNAP: f32 = 0.05;

const FLIP_MIN_DP: f32 = 75.0;
const FLIP_FRACTION: f32 = 0.09;
const FLIP_BOOST_FROM: f32 = 125.0;
const FLIP_BOOST_TO: f32 = 250.0;
const FLIP_BOOST: f32 = 1.2;
const ADD_FRACTION: f32 = 0.22;
const RESIST: f32 = 0.5;
const MAX_STRETCH: f32 = 320.0;
const TRIGGER: f32 = 250.0;
const FLICK_DP_PER_S: f32 = 850.0;
const FLICK_SHARE: f32 = 0.55;
const FLICK_WINDOW_MS: u32 = 180;
const VETO_DP_PER_S: f32 = 170.0;
/// The most the view may be stretched sideways, as a share of its width: the phone draws the resisted
/// pull up to this, the Mac holds the resisted pull to it. Each keeps its own.
const TOUCH_CAP: f32 = 0.35;
const SCROLL_CAP: f32 = 0.4;

/// Every number a person meets in the page views, read once per app like `wire_limits()`.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct PageRules {
    /// Between pages of a layout (16 xnotes px).
    pub page_gap: f32,
    /// Between rows of a paginated strip.
    pub flip_gap: f32,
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
    /// Page paper: how thick a ruled line is, and a dot's radius, in note units.
    pub ruling_width: f32,
    pub dot_radius: f32,
    /// A note written before pages: one column this wide, this tall to start with, the phone showing
    /// `legacy_phone_column` of it.
    pub legacy_width: f32,
    pub legacy_view_height: f32,
    pub legacy_phone_column: f32,
    /// The size of a page added after the legacy page (A4, portrait).
    pub new_page_width: f32,
    pub new_page_height: f32,
    /// Paginated pull: dp or share of the view past the edge that flips, the boost between two zooms
    /// (xnotes percent), the share that adds a page past the last row.
    pub flip_min_dp: f32,
    pub flip_fraction: f32,
    pub flip_boost_from: f32,
    pub flip_boost_to: f32,
    pub flip_boost: f32,
    pub add_fraction: f32,
    /// Vertical pull: the pull is resisted by `resist`, stretches up to `max_stretch` and adds a page
    /// once the stretch reaches `trigger`.
    pub resist: f32,
    pub max_stretch: f32,
    pub trigger: f32,
    /// A flick (dp per second, within `flick_window_ms` of the last movement) needs `flick_share` of the
    /// pull; a reversal of `veto_dp_per_s` cancels the flip.
    pub flick_dp_per_s: f32,
    pub flick_share: f32,
    pub flick_window_ms: u32,
    pub veto_dp_per_s: f32,
}

#[uniffi::export]
pub fn page_rules() -> PageRules {
    let a4 = page_sizes()
        .into_iter()
        .next()
        .expect("A4 is the first named size");
    PageRules {
        page_gap: DEFAULT_PAGE_GAP,
        flip_gap: FLIP_GAP,
        side_margin: SIDE_MARGIN,
        vertical_margin: VERTICAL_MARGIN,
        units_per_xnotes_px: UNITS_PER_XNOTES_PX,
        min_zoom: MIN_ZOOM,
        max_zoom: MAX_ZOOM,
        zoom_step: ZOOM_STEP,
        fit_snap: FIT_SNAP,
        canvas_min_zoom: CANVAS_MIN_ZOOM,
        canvas_max_zoom: CANVAS_MAX_ZOOM,
        ruling_width: RULING_WIDTH,
        dot_radius: DOT_RADIUS,
        legacy_width: CANVAS_WIDTH,
        legacy_view_height: CANVAS_VIEW_HEIGHT,
        legacy_phone_column: CANVAS_PHONE_COLUMN,
        new_page_width: a4.width,
        new_page_height: a4.height,
        flip_min_dp: FLIP_MIN_DP,
        flip_fraction: FLIP_FRACTION,
        flip_boost_from: FLIP_BOOST_FROM,
        flip_boost_to: FLIP_BOOST_TO,
        flip_boost: FLIP_BOOST,
        add_fraction: ADD_FRACTION,
        resist: RESIST,
        max_stretch: MAX_STRETCH,
        trigger: TRIGGER,
        flick_dp_per_s: FLICK_DP_PER_S,
        flick_share: FLICK_SHARE,
        flick_window_ms: FLICK_WINDOW_MS,
        veto_dp_per_s: VETO_DP_PER_S,
    }
}

/// What is pulling. The two keep their own feel: a touch pull is held raw and may flick or reverse; a
/// scroll pull (trackpad) is held already resisted by half, so it needs about twice the travel, and has
/// no flick or veto.
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
#[serde(rename_all = "snake_case")]
pub enum PullInput {
    Touch,
    Scroll,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
#[serde(rename_all = "snake_case")]
pub enum PullAxis {
    /// Sideways, in a paginated note: flips a row or adds a page past the last.
    Horizontal,
    /// Down past the end of a scrolled note: adds a page.
    Vertical,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, uniffi::Enum)]
#[serde(rename_all = "snake_case")]
pub enum PageFlip {
    Stay,
    Previous,
    Next,
    Add,
}

/// The numbers one pull is judged by, in the units the pull is held in (see [`PullInput`]). Taken when
/// the pull starts and kept for the gesture; the per-event comparison and the haptic stay native.
#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct PullThresholds {
    pub input: PullInput,
    /// Sideways pull that flips a row.
    pub flip: f32,
    /// Sideways pull past the last row that adds a page.
    pub add: f32,
    /// Sideways pull that flips when the finger left in a flick; 0 when there is no flick.
    pub flick_flip: f32,
    /// Speed (px/s) of a flick; 0 when there is none.
    pub flick_speed: f32,
    /// Speed (px/s) of a reversal that cancels the flip; 0 when there is none.
    pub veto_speed: f32,
    pub flick_window_ms: u32,
    /// Downward pull that adds a page (the stretch's trigger, in the pull's own units).
    pub vertical_add: f32,
    /// The most the view is stretched sideways (resisted), in px.
    pub stretch_cap: f32,
}

/// `view_width` in px, `zoom_percent` the xnotes percent, `density` px per dp (1 where the pull is in
/// points).
#[uniffi::export]
pub fn pull_thresholds(
    view_width: f32,
    zoom_percent: f32,
    input: PullInput,
    density: f32,
) -> PullThresholds {
    let base = (FLIP_MIN_DP * density).max(FLIP_FRACTION * view_width);
    let flip = if (FLIP_BOOST_FROM..=FLIP_BOOST_TO).contains(&zoom_percent) {
        base * FLIP_BOOST
    } else {
        base
    };
    let touch = input == PullInput::Touch;
    PullThresholds {
        input,
        flip,
        add: ADD_FRACTION * view_width,
        flick_flip: if touch { flip * FLICK_SHARE } else { 0.0 },
        flick_speed: if touch { FLICK_DP_PER_S * density } else { 0.0 },
        veto_speed: if touch { VETO_DP_PER_S * density } else { 0.0 },
        flick_window_ms: FLICK_WINDOW_MS,
        vertical_add: if touch { TRIGGER / RESIST } else { TRIGGER },
        stretch_cap: view_width * if touch { TOUCH_CAP } else { SCROLL_CAP },
    }
}

/// What letting go does. `pull` is how far past the edge (px, positive toward the next row or down);
/// `velocity` the finger's speed at lift (same sign as `pull`) and `age_ms` how long ago it last moved
/// (both ignored for a scroll); `last` whether the row is the last, where a sideways pull adds a page.
#[uniffi::export]
pub fn flip_decision(
    t: PullThresholds,
    axis: PullAxis,
    pull: f32,
    velocity: f32,
    age_ms: i64,
    last: bool,
) -> PageFlip {
    if pull == 0.0 {
        return PageFlip::Stay;
    }
    if axis == PullAxis::Vertical {
        return if pull > 0.0 && pull >= t.vertical_add {
            PageFlip::Add
        } else {
            PageFlip::Stay
        };
    }
    let recent = age_ms <= i64::from(t.flick_window_ms);
    let same_way = (velocity > 0.0) == (pull > 0.0);
    if recent && t.veto_speed > 0.0 && velocity.abs() >= t.veto_speed && !same_way {
        return PageFlip::Stay;
    }
    let flick = recent && t.flick_speed > 0.0 && velocity.abs() >= t.flick_speed && same_way;
    if pull.abs() < if flick { t.flick_flip } else { t.flip } {
        return PageFlip::Stay;
    }
    if pull < 0.0 {
        return PageFlip::Previous;
    }
    if !last {
        PageFlip::Next
    } else if pull.abs() >= t.add {
        PageFlip::Add
    } else {
        PageFlip::Stay
    }
}

/// Paginated mode: the rows `layout_pages` made, side by side. Every row sits at a fixed pitch of the
/// widest row plus `gap` and starts at the top, each keeping its own horizontal centring.
#[uniffi::export]
pub fn layout_strip(rects: Vec<PageRect>, gap: f32) -> Vec<PageRect> {
    let widest = rects.iter().map(|r| r.x + r.width).fold(0.0, f32::max);
    let tops: std::collections::HashMap<u32, f32> =
        rects.iter().fold(Default::default(), |mut m, r| {
            let top = m.entry(r.row).or_insert(r.y);
            *top = top.min(r.y);
            m
        });
    rects
        .into_iter()
        .map(|r| PageRect {
            x: r.x + r.row as f32 * (widest + gap),
            y: r.y - tops[&r.row],
            ..r
        })
        .collect()
}

/// A live page's size and whether it is the old auto-height page.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct NotePageExtent {
    pub sheet_id: String,
    pub width: f32,
    pub height: f32,
    pub auto_height: bool,
}

/// Where a note's live pages sit for reading: `layout_pages` at the page gap, then `layout_strip` when
/// `flip`. An auto-height page is placed as the phone column in Single mode (so a page added after it
/// is not centred under 4800 units of paper) but keeps its own width and height in the result, and a strip is
/// spaced by those real widths.
#[uniffi::export]
pub fn layout_note_pages(pages: Vec<NotePageExtent>, mode: PageMode, flip: bool) -> Vec<PageRect> {
    let single = mode == PageMode::Single;
    let extents = pages
        .iter()
        .map(|p| PageExtent {
            sheet_id: p.sheet_id.clone(),
            width: if p.auto_height && single {
                CANVAS_PHONE_COLUMN
            } else {
                p.width
            },
            height: p.height,
        })
        .collect();
    // Placed by the column, then sized by the paper: the strip's pitch is the widest real page, so the next row
    // never lands on the old page's 4800 units.
    let sized: Vec<PageRect> = layout_pages(extents, mode, DEFAULT_PAGE_GAP)
        .into_iter()
        .zip(&pages)
        .map(|(r, p)| PageRect {
            width: p.width,
            height: p.height,
            ..r
        })
        .collect();
    if flip {
        layout_strip(sized, FLIP_GAP)
    } else {
        sized
    }
}
