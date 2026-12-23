//! Single-stroke lettering, from the Hershey table in `hershey.rs`. `^` raises and `_` lowers what follows, at the
//! letters' own widths, which whoever wrote the text cannot know.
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

/// How large a raised or lowered character is, and how far its middle moves, in capitals.
const SCRIPT_SCALE: f64 = 0.62;
const SCRIPT_SHIFT: f64 = 0.55;

/// Raised and lowered characters as Unicode has them, and what each is written as.
const RAISED: (&str, &str) = ("⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ⁿⁱ", "0123456789+-=()ni");
const LOWERED: (&str, &str) = ("₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑₒₓₙₘₖᵢₜ", "0123456789+-=()aeoxnmkit");

/// Other forms of characters the table has.
fn plain(c: char) -> char {
    match c {
        '‘' | '’' | '′' => '\'',
        '“' | '”' | '″' => '"',
        '–' | '—' | '−' => '-',
        'á' | 'à' | 'â' | 'ä' | 'ã' | 'å' => 'a',
        'Á' | 'À' | 'Â' | 'Ä' | 'Ã' | 'Å' => 'A',
        'é' | 'è' | 'ê' | 'ë' => 'e',
        'É' | 'È' | 'Ê' | 'Ë' => 'E',
        'í' | 'ì' | 'î' | 'ï' | 'ι' => 'i',
        'Í' | 'Ì' | 'Î' | 'Ï' => 'I',
        'ó' | 'ò' | 'ô' | 'ö' | 'õ' | 'ø' | 'ο' => 'o',
        'Ó' | 'Ò' | 'Ô' | 'Ö' | 'Õ' | 'Ø' => 'O',
        'ú' | 'ù' | 'û' | 'ü' | 'υ' => 'u',
        'Ú' | 'Ù' | 'Û' | 'Ü' => 'U',
        'ñ' => 'n',
        'Ñ' => 'N',
        'ç' => 'c',
        'Ç' => 'C',
        'ý' | 'ÿ' => 'y',
        'Ý' => 'Y',
        '•' | '⋅' | '∙' => '·',
        'µ' => 'μ',
        'ϕ' => 'φ',
        'ϵ' => 'ε',
        '∆' => 'Δ',
        '∑' => 'Σ',
        '∏' => 'Π',
        '\u{2126}' => 'Ω',
        '⇒' | '⟶' => '→',
        '⇔' | '⟷' => '↔',
        '⇄' => '⇌',
        '⟂' => '⊥',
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

/// `text` as the pen can write it: other forms made plain, Unicode's raised and lowered characters marked with `^` and
/// `_`, and what the table does not have left out. At most `max` characters.
pub(crate) fn clean(text: &str, max: usize) -> String {
    let script = |c: char| {
        [('^', RAISED), ('_', LOWERED)]
            .into_iter()
            .find_map(|(mark, (from, to))| {
                let at = from.chars().position(|f| f == c)?;
                Some((mark, to.chars().nth(at)?))
            })
    };
    let mut out = String::with_capacity(text.len());
    // The mark of the braces that are open.
    let mut open = None;
    for c in text.chars().take(max) {
        let found = script(c);
        let mark = found.map(|(mark, _)| mark);
        if open != mark {
            if open.is_some() {
                out.push('}');
            }
            if let Some(mark) = mark {
                out.extend([mark, '{']);
            }
            open = mark;
        }
        let c = found.map_or(plain(c), |(_, c)| c);
        if c == '…' {
            out.push_str("...");
        } else if c.is_whitespace() {
            if !out.ends_with(' ') {
                out.push(' ');
            }
        } else if glyph(c).is_some() {
            out.push(c);
        }
    }
    if open.is_some() {
        out.push('}');
    }
    out.trim().to_owned()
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

/// Where what the `^` or `_` at `at` moves ends, or `at` when the mark is only itself: something in braces, a number with
/// its sign, brackets, or letters. In `user_id` and `MAX_SIZE` the mark joins two words, so it is only itself.
fn script_end(text: &[char], at: usize) -> usize {
    let from = at + 1;
    let run = |from: usize, of: fn(char) -> bool| {
        from + text[from.min(text.len())..]
            .iter()
            .take_while(|c| of(**c))
            .count()
    };
    let digit = |c: char| c.is_ascii_digit();
    match text.get(from) {
        Some(open @ ('{' | '(')) => {
            let close = if *open == '{' { '}' } else { ')' };
            let mut depth = 0;
            for (i, c) in text.iter().enumerate().skip(from) {
                depth += i32::from(c == open) - i32::from(*c == close);
                if depth == 0 {
                    return i + 1;
                }
            }
            text.len()
        }
        Some('+' | '-') => {
            run(from + 1, digit).max(run(from + 1, char::is_alphabetic).min(from + 2))
        }
        Some(c) if digit(*c) => run(from, digit),
        Some(c) if c.is_alphabetic() => {
            let end = run(from, char::is_alphabetic);
            let word = text[..at].iter().rev().take_while(|c| c.is_alphabetic());
            if text[at] == '_' && end - from > 1 && word.count() > 1 {
                at
            } else {
                end
            }
        }
        _ => at,
    }
}

/// The characters of `text` with each one's scale and how far down it is moved, in capitals.
fn set(text: &[char], scale: f64, down: f64, out: &mut Vec<(char, f64, f64)>) {
    let mut i = 0;
    while i < text.len() {
        let end = if matches!(text[i], '^' | '_') {
            script_end(text, i)
        } else {
            i
        };
        if end == i {
            out.push((text[i], scale, down));
            i += 1;
            continue;
        }
        let shift = if text[i] == '^' {
            -SCRIPT_SHIFT
        } else {
            SCRIPT_SHIFT
        };
        let inner = match &text[i + 1..end] {
            ['{', inner @ .., '}'] | ['{', inner @ ..] => inner,
            inner => inner,
        };
        set(inner, scale * SCRIPT_SCALE, down + shift * scale, out);
        i = end;
    }
}

/// A line of lettering `cap` units tall: its width and its pen paths, with x from the left edge and y (down) from
/// the middle of the capitals.
pub(crate) fn write(text: &str, cap: f64) -> (f64, Vec<Vec<P>>) {
    let mut placed = vec![];
    set(&text.chars().collect::<Vec<_>>(), 1.0, 0.0, &mut placed);
    let (mut x, mut previous) = (0.0, None);
    let mut strokes = vec![];
    for (c, scale, down) in placed {
        let Some(data) = glyph(c) else { continue };
        let scale = scale * cap / CAP_UNITS;
        let kern = KERNING
            .iter()
            .find(|k| Some(k.0) == previous && k.1 == c)
            .map_or(0.0, |k| k.2);
        x += kern * scale;
        let (left, right) = (coordinate(data[0]), coordinate(data[1]));
        let mut path = vec![];
        for pair in data[2..].chunks_exact(2) {
            if pair == b" R" {
                strokes.push(std::mem::take(&mut path));
            } else {
                let (gx, gy) = (coordinate(pair[0]), coordinate(pair[1]));
                path.push([
                    x + (gx - left + SLANT * (BASELINE - gy)) * scale,
                    (gy - CAP_MIDDLE) * scale + down * cap,
                ]);
            }
        }
        strokes.push(path);
        x += (right - left + TRACKING) * scale;
        previous = Some(c);
    }
    strokes.retain(|s: &Vec<P>| !s.is_empty());
    ((x - TRACKING * cap / CAP_UNITS).max(0.0), strokes)
}

#[cfg(test)]
pub(crate) fn width(text: &str, cap: f64) -> f64 {
    write(text, cap).0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_character_the_prompt_names_can_be_written() {
        let ascii = (b' '..=b'~').map(char::from);
        let greek = "αβγδεζηθικλμνξοπρστυφχψωΓΔΘΛΞΠΣΦΨΩ".chars();
        let signs = super::super::prompt::SIGNS.chars();
        for c in ascii.chain(greek).chain(signs) {
            assert!(can_write(c), "{c}");
            assert!(c == ' ' || !write(&c.to_string(), 21.0).1.is_empty(), "{c}");
        }
        assert!(!can_write('😀') && !can_write('\n'));
    }

    #[test]
    fn text_is_cleaned_to_what_the_pen_can_write() {
        for (text, clean) in [
            ("85°C  café\n😀", "85°C cafe"),
            ("x² + 10⁻³ H₂O…", "x^{2} + 10^{-3} H_{2}O..."),
            ("∑µ⋅∆", "Σμ·Δ"),
        ] {
            assert_eq!(super::clean(text, 80), clean);
        }
        assert_eq!(super::clean("abcdef", 3), "abc");
        assert_eq!(
            sanitize_caption("line one\nline two", 90),
            "line one line two"
        );
    }

    /// The characters of `text` that are moved up or down, in brackets with the direction.
    fn scripts(text: &str) -> String {
        let mut placed = vec![];
        set(&text.chars().collect::<Vec<_>>(), 1.0, 0.0, &mut placed);
        placed
            .iter()
            .map(|(c, _, down)| match down.total_cmp(&0.0) {
                std::cmp::Ordering::Less => format!("↑{c}"),
                std::cmp::Ordering::Equal => c.to_string(),
                std::cmp::Ordering::Greater => format!("↓{c}"),
            })
            .collect()
    }

    #[test]
    fn a_caret_raises_and_an_underscore_lowers_what_belongs_to_it() {
        for (text, set) in [
            ("e^0 = 1", "e↑0 = 1"),
            ("e^{2x}dx", "e↑2↑xdx"),
            ("10^-3 m", "10↑-↑3 m"),
            ("O^- Na^+", "O↑- Na↑+"),
            ("e^-x", "e↑-↑x"),
            ("(1.07)^(t+1)-1", "(1.07)↑(↑t↑+↑1↑)-1"),
            ("C_6H_12O_6", "C↓6H↓1↓2O↓6"),
            ("v_max, log_2 n", "v↓m↓a↓x, log↓2 n"),
            ("2^nd", "2↑n↑d"),
            // Between two words it is only an underscore, and at the end nothing follows.
            ("user_id MAX_SIZE", "user_id MAX_SIZE"),
            ("a ^ b_", "a ^ b_"),
            ("e^{x", "e↑x"),
        ] {
            assert_eq!(scripts(text), set, "{text}");
        }
        let (plain, raised) = (write("e2", 42.0), write("e^2", 42.0));
        let top = |s: &[Vec<P>]| s.iter().flatten().map(|p| p[1]).fold(f64::MAX, f64::min);
        assert!(top(&raised.1) < top(&plain.1) - 10.0 && raised.0 < plain.0);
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
