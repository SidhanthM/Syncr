//! Single-stroke lettering for labels (companion ink v1 K4), from the Hershey table in `hershey.rs`.
use super::{geometry::P, hershey::GLYPHS};

/// Hershey units: capitals run from y -12 to the baseline at 9.
const CAP_UNITS: f64 = 21.0;
const BASELINE: f64 = 9.0;
const CAP_MIDDLE: f64 = -1.5;
/// How far a stroke leans right per unit above the baseline.
const SLANT: f64 = 0.08;
/// Room added between glyphs, which Hershey sets tight for small sizes.
const TRACKING: f64 = 1.0;
/// Pairs that stand too far apart or too close as the bearings alone set them, in Hershey units.
const KERNING: &[(char, char, f64)] = &[
    ('A', 'T', -3.0),
    ('A', 'V', -3.0),
    ('A', 'Y', -3.0),
    ('L', 'T', -3.0),
    ('L', 'V', -3.0),
    ('T', 'A', -3.0),
    ('T', 'a', -3.0),
    ('T', 'e', -3.0),
    ('T', 'o', -3.0),
    ('V', 'A', -3.0),
    ('Y', 'A', -3.0),
    ('f', '(', 2.0),
    ('f', ')', 2.0),
    ('r', '.', -2.0),
    ('r', ',', -2.0),
];

/// Typographic forms a model writes for characters the table has.
fn plain(c: char) -> char {
    match c {
        '‘' | '’' => '\'',
        '“' | '”' => '"',
        '–' | '—' | '−' => '-',
        'á' | 'à' | 'â' | 'ä' | 'ã' | 'å' => 'a',
        'Á' | 'À' | 'Â' | 'Ä' | 'Ã' | 'Å' => 'A',
        'é' | 'è' | 'ê' | 'ë' => 'e',
        'É' | 'È' | 'Ê' | 'Ë' => 'E',
        'í' | 'ì' | 'î' | 'ï' => 'i',
        'Í' | 'Ì' | 'Î' | 'Ï' => 'I',
        'ó' | 'ò' | 'ô' | 'ö' | 'õ' | 'ø' => 'o',
        'Ó' | 'Ò' | 'Ô' | 'Ö' | 'Õ' | 'Ø' => 'O',
        'ú' | 'ù' | 'û' | 'ü' => 'u',
        'Ú' | 'Ù' | 'Û' | 'Ü' => 'U',
        'ñ' => 'n',
        'Ñ' => 'N',
        'ç' => 'c',
        'Ç' => 'C',
        'ý' | 'ÿ' => 'y',
        'Ý' => 'Y',
        '·' | '•' => '*',
        '≈' => '~',
        _ => c,
    }
}
fn glyph(c: char) -> Option<&'static [u8]> {
    let c = plain(c);
    GLYPHS
        .iter()
        .find(|(g, _)| *g == c)
        .map(|(_, data)| data.as_bytes())
}
#[cfg(test)]
pub(crate) fn can_write(c: char) -> bool {
    glyph(c).is_some()
}

/// Normalises a label so the Hershey pen can always write it, clamping at `max_chars` on a word boundary when possible.
pub(crate) fn sanitize_label(text: &str, max_chars: usize) -> String {
    let mut out = String::with_capacity(text.len());
    let mut last_space = true;
    for c in text.chars() {
        let expanded: Option<&str> = match c {
            '⁰' => Some("^0"),
            '¹' => Some("^1"),
            '²' => Some("^2"),
            '³' => Some("^3"),
            '⁴' => Some("^4"),
            '⁵' => Some("^5"),
            '⁶' => Some("^6"),
            '⁷' => Some("^7"),
            '⁸' => Some("^8"),
            '⁹' => Some("^9"),
            'ⁿ' => Some("^n"),
            '…' => Some("..."),
            '±' => Some("+-"),
            _ => None,
        };
        if let Some(s) = expanded {
            out.push_str(s);
            last_space = false;
            continue;
        }
        let mapped = plain(c);
        if mapped.is_whitespace() {
            if !last_space {
                out.push(' ');
                last_space = true;
            }
        } else if glyph(mapped).is_some() {
            out.push(mapped);
            last_space = false;
        }
    }
    let trimmed = out.trim();
    if trimmed.chars().count() <= max_chars {
        return trimmed.to_string();
    }
    let cut: String = trimmed.chars().take(max_chars).collect();
    if let Some(pos) = cut.rfind(' ')
        && pos >= max_chars / 2
    {
        return cut[..pos].trim_end().to_string();
    }
    cut.trim_end().to_string()
}

/// Cleans a serif caption (normalising newlines/control chars) and clamps it cleanly to `max_chars`.
pub(crate) fn sanitize_caption(text: &str, max_chars: usize) -> String {
    let mut out = String::with_capacity(text.len());
    let mut last_space = true;
    for c in text.chars() {
        if c == '\0' {
            continue;
        }
        if c.is_whitespace() || c.is_control() {
            if !last_space {
                out.push(' ');
                last_space = true;
            }
        } else {
            out.push(c);
            last_space = false;
        }
    }
    let trimmed = out.trim();
    if trimmed.chars().count() <= max_chars {
        return trimmed.to_string();
    }
    let budget = max_chars.saturating_sub(1);
    let cut: String = trimmed.chars().take(budget).collect();
    let base = if let Some(pos) = cut.rfind(' ')
        && pos >= budget / 2
    {
        cut[..pos].trim_end()
    } else {
        cut.trim_end()
    };
    format!("{base}…")
}
fn coordinate(byte: u8) -> f64 {
    f64::from(i16::from(byte) - i16::from(b'R'))
}

/// A line of lettering `cap` units tall: its width and its pen paths, with x from the left edge and y (down) from
/// the middle of the capitals.
pub(crate) fn write(text: &str, cap: f64) -> (f64, Vec<Vec<P>>) {
    let scale = cap / CAP_UNITS;
    let (mut x, mut previous) = (0.0, None);
    let mut strokes = vec![];
    for c in text.chars() {
        let Some(data) = glyph(c) else { continue };
        let kern = KERNING
            .iter()
            .find(|k| Some(k.0) == previous && k.1 == c)
            .map_or(0.0, |k| k.2);
        x += kern;
        let (left, right) = (coordinate(data[0]), coordinate(data[1]));
        let mut path = vec![];
        for pair in data[2..].chunks_exact(2) {
            if pair == b" R" {
                strokes.push(std::mem::take(&mut path));
            } else {
                let (gx, gy) = (coordinate(pair[0]), coordinate(pair[1]));
                path.push([
                    (x + gx - left + SLANT * (BASELINE - gy)) * scale,
                    (gy - CAP_MIDDLE) * scale,
                ]);
            }
        }
        strokes.push(path);
        x += right - left + TRACKING;
        previous = Some(c);
    }
    strokes.retain(|s: &Vec<P>| !s.is_empty());
    ((x - TRACKING).max(0.0) * scale, strokes)
}

pub(crate) fn width(text: &str, cap: f64) -> f64 {
    write(text, cap).0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_character_the_contract_names_can_be_written() {
        let named = "+−×÷=≠<>≤≥()[]/^√πΣ∞θΔ→,.?!:";
        let letters = ('a'..='z').chain('A'..='Z').chain('0'..='9');
        for c in letters.chain(named.chars()) {
            assert!(can_write(c), "{c}");
            assert!(!write(&c.to_string(), 21.0).1.is_empty(), "{c}");
        }
        assert!(can_write('°') && can_write('é'));
        assert!(!can_write('😀') && !can_write('\n'));
        assert_eq!(sanitize_label("85°C café x²", 18), "85°C cafe x^2");
        assert_eq!(
            sanitize_label("a very long diagram node label", 18),
            "a very long"
        );
        assert_eq!(
            sanitize_caption("line one\nline two", 90),
            "line one line two"
        );
    }

    #[test]
    fn lettering_is_sized_by_its_capitals_and_spaced_left_to_right() {
        let (width, strokes) = write("H", 42.0);
        let ys = || strokes.iter().flatten().map(|p| p[1]);
        assert_eq!(ys().fold(f64::MAX, f64::min), -21.0);
        assert_eq!(ys().fold(f64::MIN, f64::max), 21.0);
        assert!(width > 20.0 && write("HH", 42.0).0 > width * 1.8);
        assert!(super::width("AV", 21.0) < super::width("A", 21.0) + super::width("V", 21.0));
        assert_eq!(write(" ", 21.0).1.len(), 0);
    }
}
