//! Themes (themes-v1): what a theme is, the blended colours an app draws with, whether its words can be read, and its text form
//! for a file or the clipboard. One set of rules for both apps, run when a theme is chosen or edited.
//!
//! A theme is ten named colours and a mark, dark or light. It colours what surrounds a note, never the note: the page, its
//! typed text and its marks come from `code/shared/paper.json`, dark or light, and ink keeps its own colours.
//! The themes both apps offer are `code/shared/themes.json`. No theme is stored in a note or sent over the link; the link only
//! says whether the Mac's paper is dark (`LinkMessage::Paper`).
use crate::error::{invalid, limit, unsupported};
use crate::{CoreError, CoreResult};
use serde::{Deserialize, Serialize};
use std::sync::OnceLock;

/// The longest theme name, in characters.
const MAX_NAME: usize = 40;
/// The longest text read as a theme.
const MAX_TEXT: usize = 8 * 1024;
const TEXT_VERSION: u32 = 1;
/// The contrast body text needs, and the least a hint may have before its owner is told.
const TEXT_CONTRAST: f64 = 4.5;
const QUIET_CONTRAST: f64 = 3.0;

/// One of a theme's ten colours, in the order the editors list them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum ThemeColour {
    Sidebar,
    Panel,
    Raised,
    Text,
    Quiet,
    Accent,
    Button,
    Connected,
    NeedsYou,
    Disconnected,
}

/// The ten colours, each `0xFFRRGGBB`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ThemeColours {
    pub sidebar: u32,
    pub panel: u32,
    pub raised: u32,
    pub text: u32,
    pub quiet: u32,
    pub accent: u32,
    pub button: u32,
    pub connected: u32,
    pub needs_you: u32,
    pub disconnected: u32,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct Theme {
    /// A preset's fixed name in `themes.json`, or what the app files a person's own theme under.
    pub id: String,
    pub name: String,
    /// Marked by whoever made it, never worked out from its colours: the page follows it.
    pub dark: bool,
    pub colours: ThemeColours,
}

/// What an editor shows for one colour.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ThemeColourRow {
    pub colour: ThemeColour,
    pub title: String,
    pub detail: String,
}

/// Every colour an app draws its window with, `0xAARRGGBB`. The see-through ones lie over whatever is under them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ThemePalette {
    pub dark: bool,
    pub sidebar: u32,
    pub panel: u32,
    pub raised: u32,
    /// Floating chrome and the chosen part of a strip: a step above `panel`.
    pub lifted: u32,
    /// Menus and dialogs: the highest step.
    pub highest: u32,
    pub text: u32,
    /// Between `text` and `quiet`.
    pub soft: u32,
    pub quiet: u32,
    /// Disabled words and decoration. Not for reading.
    pub faint: u32,
    pub hairline: u32,
    pub hairline_strong: u32,
    pub hover: u32,
    pub pressed: u32,
    /// The selected row: a light tint of the accent.
    pub selected: u32,
    pub accent: u32,
    pub accent_soft: u32,
    pub button: u32,
    /// The words on `button`: near-black or near-white, whichever reads better.
    pub button_text: u32,
    pub connected: u32,
    pub needs_you: u32,
    pub needs_you_soft: u32,
    pub disconnected: u32,
    /// Dims the window behind a sheet.
    pub scrim: u32,
}

/// Words that are hard to read in a theme. It may be used all the same.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct ThemeWarning {
    /// The words' colour, and the ground they are hard to read on.
    pub colour: ThemeColour,
    pub on: ThemeColour,
    pub message: String,
}

const ROWS: [(ThemeColour, &str, &str); 10] = [
    (
        ThemeColour::Sidebar,
        "Sidebar",
        "The furthest back: the file list and the home page.",
    ),
    (
        ThemeColour::Panel,
        "Panels",
        "Settings, cards and the bar at the bottom.",
    ),
    (
        ThemeColour::Raised,
        "Raised",
        "What sits on a panel, like keycaps and tool bars.",
    ),
    (ThemeColour::Text, "Text", "Names and headings."),
    (ThemeColour::Quiet, "Quiet text", "Labels and hints."),
    (
        ThemeColour::Accent,
        "Accent",
        "What is chosen or focused, and the selected row's tint.",
    ),
    (
        ThemeColour::Button,
        "Buttons",
        "The button that goes ahead, and switches that are on.",
    ),
    (ThemeColour::Connected, "Connected", "The phone link is up."),
    (
        ThemeColour::NeedsYou,
        "Needs you",
        "Something waits for you or went wrong.",
    ),
    (
        ThemeColour::Disconnected,
        "Disconnected",
        "The link is down, and actions that delete.",
    ),
];

impl ThemeColours {
    fn get(&self, colour: ThemeColour) -> u32 {
        match colour {
            ThemeColour::Sidebar => self.sidebar,
            ThemeColour::Panel => self.panel,
            ThemeColour::Raised => self.raised,
            ThemeColour::Text => self.text,
            ThemeColour::Quiet => self.quiet,
            ThemeColour::Accent => self.accent,
            ThemeColour::Button => self.button,
            ThemeColour::Connected => self.connected,
            ThemeColour::NeedsYou => self.needs_you,
            ThemeColour::Disconnected => self.disconnected,
        }
    }
    fn slot(&mut self, colour: ThemeColour) -> &mut u32 {
        match colour {
            ThemeColour::Sidebar => &mut self.sidebar,
            ThemeColour::Panel => &mut self.panel,
            ThemeColour::Raised => &mut self.raised,
            ThemeColour::Text => &mut self.text,
            ThemeColour::Quiet => &mut self.quiet,
            ThemeColour::Accent => &mut self.accent,
            ThemeColour::Button => &mut self.button,
            ThemeColour::Connected => &mut self.connected,
            ThemeColour::NeedsYou => &mut self.needs_you,
            ThemeColour::Disconnected => &mut self.disconnected,
        }
    }
}

// ---- Colour arithmetic, on 0xAARRGGBB in sRGB ----

const WHITE: u32 = 0xffff_ffff;
/// The words a button may take: the two papers' own ends.
const NEAR_BLACK: u32 = 0xff13_1312;
const NEAR_WHITE: u32 = 0xfff7_f5f0;

fn opaque(argb: u32) -> u32 {
    argb | 0xff00_0000
}
fn alpha(argb: u32, a: u32) -> u32 {
    argb & 0x00ff_ffff | a << 24
}
fn channel(argb: u32, shift: u32) -> f64 {
    f64::from(argb >> shift & 255)
}
/// `share` of `to` in `from`, opaque.
fn mix(from: u32, to: u32, share: f64) -> u32 {
    [16, 8, 0].iter().fold(0xff00_0000, |out, &shift| {
        let v = channel(from, shift) * (1.0 - share) + channel(to, shift) * share;
        out | (v.round().clamp(0.0, 255.0) as u32) << shift
    })
}
fn luminance(argb: u32) -> f64 {
    let linear = |shift| {
        let v = channel(argb, shift) / 255.0;
        if v <= 0.040_45 {
            v / 12.92
        } else {
            ((v + 0.055) / 1.055).powf(2.4)
        }
    };
    0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
}
/// WCAG contrast, 1 to 21.
fn contrast(a: u32, b: u32) -> f64 {
    let (a, b) = (luminance(a), luminance(b));
    (a.max(b) + 0.05) / (a.min(b) + 0.05)
}

// ---- What the apps call ----

/// The colours of a theme in the editors' order, with their names.
#[uniffi::export]
pub fn theme_colour_rows() -> Vec<ThemeColourRow> {
    ROWS.iter()
        .map(|&(colour, title, detail)| ThemeColourRow {
            colour,
            title: title.into(),
            detail: detail.into(),
        })
        .collect()
}

#[uniffi::export]
pub fn theme_colour(theme: &Theme, colour: ThemeColour) -> u32 {
    theme.colours.get(colour)
}

/// `theme` with one colour changed (`0xRRGGBB`, made opaque).
#[uniffi::export]
pub fn theme_with_colour(theme: Theme, colour: ThemeColour, argb: u32) -> Theme {
    let mut theme = theme;
    *theme.colours.slot(colour) = opaque(argb);
    theme
}

/// The themes both apps offer, dark ones first; the first of each kind is Syncr's own and the default.
#[uniffi::export]
pub fn preset_themes() -> Vec<Theme> {
    presets().to_vec()
}

/// The colours to draw `theme` with.
#[uniffi::export]
pub fn theme_palette(theme: &Theme) -> ThemePalette {
    let c = &theme.colours;
    // Up is lighter: on a dark theme a step towards the text, on a light one towards white.
    let (lifted, highest) = if theme.dark {
        (c.raised, mix(c.raised, c.text, 0.05))
    } else {
        (mix(c.panel, WHITE, 0.5), mix(c.panel, WHITE, 0.8))
    };
    ThemePalette {
        dark: theme.dark,
        sidebar: c.sidebar,
        panel: c.panel,
        raised: c.raised,
        lifted,
        highest,
        text: c.text,
        soft: mix(c.text, c.quiet, 0.5),
        quiet: c.quiet,
        faint: mix(c.quiet, c.panel, 0.3),
        hairline: alpha(c.text, 0x17),
        hairline_strong: alpha(c.text, 0x29),
        hover: alpha(c.text, 0x0f),
        pressed: alpha(c.text, 0x1a),
        selected: alpha(c.accent, 0x29),
        accent: c.accent,
        accent_soft: alpha(c.accent, if theme.dark { 0x33 } else { 0x29 }),
        button: c.button,
        button_text: if contrast(NEAR_BLACK, c.button) >= contrast(NEAR_WHITE, c.button) {
            NEAR_BLACK
        } else {
            NEAR_WHITE
        },
        connected: c.connected,
        needs_you: c.needs_you,
        needs_you_soft: alpha(c.needs_you, if theme.dark { 0x2e } else { 0x24 }),
        disconnected: c.disconnected,
        scrim: if theme.dark {
            alpha(mix(c.sidebar, 0xff00_0000, 0.5), 0xb3)
        } else {
            alpha(c.text, 0x4d)
        },
    }
}

/// The words of `theme` that are hard to read, worst ground first for each; none when all is well.
#[uniffi::export]
pub fn theme_warnings(theme: &Theme) -> Vec<ThemeWarning> {
    let title = |colour| ROWS.iter().find(|r| r.0 == colour).map_or("", |r| r.1);
    let grounds = [
        ThemeColour::Sidebar,
        ThemeColour::Panel,
        ThemeColour::Raised,
    ];
    [
        (ThemeColour::Text, TEXT_CONTRAST),
        (ThemeColour::Quiet, QUIET_CONTRAST),
    ]
    .into_iter()
    .filter_map(|(colour, least)| {
        let (on, ratio) = grounds
            .map(|on| {
                (
                    on,
                    contrast(theme.colours.get(colour), theme.colours.get(on)),
                )
            })
            .into_iter()
            .min_by(|a, b| a.1.total_cmp(&b.1))?;
        (ratio < least).then(|| ThemeWarning {
            colour,
            on,
            message: format!(
                "{} is hard to read on {}.",
                title(colour),
                title(on).to_lowercase()
            ),
        })
    })
    .collect()
}

/// `#rrggbb`, as the editors show a colour.
#[uniffi::export]
pub fn colour_hex(argb: u32) -> String {
    format!("#{:06x}", argb & 0x00ff_ffff)
}

/// A colour a person typed: three or six hex digits, with or without `#`, spaces around it ignored. None when it is not one.
#[uniffi::export]
pub fn parse_colour_hex(text: &str) -> Option<u32> {
    let text = text.trim();
    let digits = text.strip_prefix('#').unwrap_or(text);
    if !digits.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let full = match digits.len() {
        6 => digits.to_owned(),
        3 => digits.chars().flat_map(|c| [c, c]).collect(),
        _ => return None,
    };
    u32::from_str_radix(&full, 16).ok().map(opaque)
}

/// A theme's name as it is kept: one line, no control characters, 1 to 40 characters.
#[uniffi::export]
pub fn clean_theme_name(name: &str) -> String {
    let words: Vec<&str> = name
        .split(|c: char| c.is_whitespace() || c.is_control())
        .filter(|w| !w.is_empty())
        .collect();
    let name: String = words.join(" ").chars().take(MAX_NAME).collect();
    match name.trim_end() {
        "" => "My theme".into(),
        name => name.into(),
    }
}

// ---- Text ----

#[derive(Serialize, Deserialize)]
struct TextColours {
    sidebar: String,
    panel: String,
    raised: String,
    text: String,
    quiet: String,
    accent: String,
    button: String,
    connected: String,
    needs_you: String,
    disconnected: String,
}

#[derive(Serialize, Deserialize)]
struct ThemeText {
    syncr_theme: u32,
    name: String,
    dark: bool,
    colours: TextColours,
}

impl TextColours {
    fn write(c: &ThemeColours) -> Self {
        Self {
            sidebar: colour_hex(c.sidebar),
            panel: colour_hex(c.panel),
            raised: colour_hex(c.raised),
            text: colour_hex(c.text),
            quiet: colour_hex(c.quiet),
            accent: colour_hex(c.accent),
            button: colour_hex(c.button),
            connected: colour_hex(c.connected),
            needs_you: colour_hex(c.needs_you),
            disconnected: colour_hex(c.disconnected),
        }
    }
    fn read(&self) -> Option<ThemeColours> {
        Some(ThemeColours {
            sidebar: parse_colour_hex(&self.sidebar)?,
            panel: parse_colour_hex(&self.panel)?,
            raised: parse_colour_hex(&self.raised)?,
            text: parse_colour_hex(&self.text)?,
            quiet: parse_colour_hex(&self.quiet)?,
            accent: parse_colour_hex(&self.accent)?,
            button: parse_colour_hex(&self.button)?,
            connected: parse_colour_hex(&self.connected)?,
            needs_you: parse_colour_hex(&self.needs_you)?,
            disconnected: parse_colour_hex(&self.disconnected)?,
        })
    }
}

/// `theme` as text, for its file or to paste into Syncr on another device. The ID stays behind: it is this device's.
#[uniffi::export]
pub fn theme_to_text(theme: &Theme) -> CoreResult<String> {
    serde_json::to_string_pretty(&ThemeText {
        syncr_theme: TEXT_VERSION,
        name: clean_theme_name(&theme.name),
        dark: theme.dark,
        colours: TextColours::write(&theme.colours),
    })
    .map_err(|_| crate::error::internal())
}

/// The theme `text` describes, filed under `id`. The text comes from a file or a paste, so nothing in it is trusted.
#[uniffi::export]
pub fn theme_from_text(text: &str, id: String) -> CoreResult<Theme> {
    if text.len() > MAX_TEXT {
        return Err(limit("This is too long to be a Syncr theme."));
    }
    let not_a_theme = |_| invalid("This is not a Syncr theme.");
    let value: serde_json::Value = serde_json::from_str(text.trim()).map_err(not_a_theme)?;
    match value["syncr_theme"].as_u64() {
        None => return Err(invalid("This is not a Syncr theme.")),
        Some(v) if v != u64::from(TEXT_VERSION) => {
            return Err(unsupported("This theme is from a newer Syncr."));
        }
        Some(_) => {}
    }
    let read: ThemeText = serde_json::from_value(value)
        .map_err(|_| invalid("This theme is missing a colour or its name."))?;
    let colours = read.colours.read().ok_or_else(bad_colour)?;
    Ok(Theme {
        id,
        name: clean_theme_name(&read.name),
        dark: read.dark,
        colours,
    })
}

fn bad_colour() -> CoreError {
    invalid("A colour in this theme is not a hex code like #d39999.")
}

// ---- Presets ----

#[derive(Deserialize)]
struct Preset {
    id: String,
    name: String,
    dark: bool,
    colours: TextColours,
}
#[derive(Deserialize)]
struct Presets {
    themes: Vec<Preset>,
}

/// The committed file, read once. A mistake in it fails the tests; an app that somehow has one gets no presets, never a crash.
fn presets() -> &'static [Theme] {
    static THEMES: OnceLock<Vec<Theme>> = OnceLock::new();
    THEMES.get_or_init(|| {
        let file: Option<Presets> =
            serde_json::from_str(include_str!("../../shared/themes.json")).ok();
        file.map_or_else(Vec::new, |f| f.themes)
            .into_iter()
            .filter_map(|p| {
                Some(Theme {
                    colours: p.colours.read()?,
                    id: p.id,
                    name: p.name,
                    dark: p.dark,
                })
            })
            .collect()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn syncr(dark: bool) -> Theme {
        presets().iter().find(|t| t.dark == dark).unwrap().clone()
    }

    #[test]
    fn every_preset_loads_reads_well_and_is_marked_for_what_it_is() {
        let raw: serde_json::Value =
            serde_json::from_str(include_str!("../../shared/themes.json")).unwrap();
        let all = preset_themes();
        assert_eq!(all.len(), raw["themes"].as_array().unwrap().len());
        assert_eq!(all[0].id, "syncr-dark");
        assert_eq!(syncr(false).id, "syncr-light");
        let ids: std::collections::HashSet<_> = all.iter().map(|t| &t.id).collect();
        assert_eq!(ids.len(), all.len());
        for t in &all {
            assert_eq!(theme_warnings(t), [], "{}", t.id);
            assert_eq!(t.dark, luminance(t.colours.panel) < 0.2, "{}", t.id);
            let p = theme_palette(t);
            assert!(contrast(p.button_text, p.button) >= 4.0, "{} button", t.id);
            for mark in [p.accent, p.connected, p.needs_you, p.disconnected] {
                let seen = contrast(mark, p.panel);
                assert!(seen >= 1.9, "{} {mark:08x} {seen:.2}", t.id);
            }
        }
    }

    #[test]
    fn the_palette_rises_and_tints() {
        for dark in [true, false] {
            let p = theme_palette(&syncr(dark));
            assert!(luminance(p.highest) > luminance(p.lifted));
            assert!(luminance(p.lifted) > luminance(p.panel));
            assert_eq!(p.selected & 0x00ff_ffff, p.accent & 0x00ff_ffff);
            assert!(p.selected >> 24 < 0x40, "a light tint");
            for solid in [
                p.sidebar, p.panel, p.raised, p.lifted, p.highest, p.soft, p.faint,
            ] {
                assert_eq!(solid >> 24, 0xff);
            }
        }
        assert_eq!(theme_palette(&syncr(true)).button_text, NEAR_BLACK);
        assert_eq!(theme_palette(&syncr(false)).button_text, NEAR_WHITE);
    }

    #[test]
    fn a_colour_is_changed_alone_and_hard_words_are_named() {
        let t = syncr(true);
        for row in theme_colour_rows() {
            let edited = theme_with_colour(t.clone(), row.colour, 0x0012_3456);
            assert_eq!(theme_colour(&edited, row.colour), 0xff12_3456);
            let back = theme_with_colour(edited, row.colour, theme_colour(&t, row.colour));
            assert_eq!(back, t);
        }
        let dim = theme_with_colour(t.clone(), ThemeColour::Text, 0x0033_3333);
        let warnings = theme_warnings(&dim);
        assert_eq!(warnings.len(), 1);
        assert_eq!(warnings[0].message, "Text is hard to read on raised.");
    }

    #[test]
    fn typed_colours() {
        for (text, colour) in [
            ("#DDD40F", Some(0xffdd_d40f)),
            (" ddd40f ", Some(0xffdd_d40f)),
            ("#abc", Some(0xffaa_bbcc)),
            ("", None),
            ("#", None),
            ("#ddd4of", None),
            ("#ddd40f0", None),
            ("+12345", None),
            ("ééé", None),
        ] {
            assert_eq!(parse_colour_hex(text), colour, "{text:?}");
        }
        assert_eq!(colour_hex(0xffdd_d40f), "#ddd40f");
    }

    #[test]
    fn a_theme_goes_through_text_and_bad_text_is_refused() {
        for t in presets() {
            let text = theme_to_text(t).unwrap();
            assert_eq!(theme_from_text(&text, t.id.clone()).unwrap(), *t);
        }
        let good = theme_to_text(&syncr(true)).unwrap();
        for (bad, says) in [
            (String::new(), "not a Syncr theme"),
            ("[1]".into(), "not a Syncr theme"),
            ("{\"background\":\"#000000\"}".into(), "not a Syncr theme"),
            (
                good.replace("\"syncr_theme\": 1", "\"syncr_theme\": 2"),
                "newer",
            ),
            (good.replace("\"accent\"", "\"accemt\""), "missing"),
            (good.replace("#d39999", "salmon"), "hex code"),
            (good.clone() + &" ".repeat(MAX_TEXT), "too long"),
        ] {
            let error = theme_from_text(&bad, "x".into()).unwrap_err().to_string();
            assert!(error.contains(says), "{bad:.40}: {error}");
        }
    }

    #[test]
    fn names_are_one_short_line() {
        assert_eq!(clean_theme_name("  My\n\u{7}dark   one "), "My dark one");
        assert_eq!(clean_theme_name(" \n"), "My theme");
        assert_eq!(clean_theme_name(&"é".repeat(90)).chars().count(), MAX_NAME);
    }
}
