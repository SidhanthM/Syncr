//! The drawing language: one element a line, as the companion writes a drawing and as a sketch's record keeps it (the
//! core README, "Drawing language"). It is read loosely: a line that draws nothing is passed over, so prose or a slip
//! never costs the rest.
use super::{
    geometry::{P, distance, on_ellipse},
    glyphs,
};
use std::fmt::{self, Write as _};

/// How far from its page anything may be. A curve's control points may well lie off it.
const FAR: f64 = 5_000.0;
/// The longest line of writing, in characters.
const MAX_WRITING: usize = 120;
const MAX_CAPTION: usize = 100;
/// A curve that gives no start goes on from the line before it, if it is this near.
const NEAR: f64 = 200.0;

#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Element {
    /// Centred on `at`; `size` is the height of its capitals.
    Writing {
        at: P,
        size: f64,
        text: String,
    },
    /// Straight and curved pieces, each from where the one before ended.
    Path {
        from: P,
        pieces: Vec<Piece>,
    },
    Oval {
        at: P,
        radii: P,
    },
    Dot {
        at: P,
    },
}
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Piece {
    Straight(P),
    /// A cubic Bezier: two control points and the end.
    Curved([P; 3]),
}
impl Piece {
    fn end(&self) -> P {
        match self {
            Self::Straight(p) | Self::Curved([_, _, p]) => *p,
        }
    }
}

/// One line of a drawing.
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Line {
    Say(String),
    /// What follows is measured from this mark of the person's handwriting.
    At(u32),
    Draw(Vec<Element>),
}

/// To a tenth of a unit, as it is kept: what is drawn as it arrives is what the record draws.
fn tenth(v: f64) -> f64 {
    (v.clamp(-FAR, FAR) * 10.0).round() / 10.0 + 0.0
}

/// `SOFT` before a line draws it in the quiet grey: whether it has one, and the line without.
pub(crate) fn soft(line: &str) -> (bool, &str) {
    match line.trim_start().split_once(char::is_whitespace) {
        Some(("SOFT", rest)) => (true, rest),
        _ => (false, line),
    }
}

/// Reads one line. `pen` is where the last path ended, and `from` what the numbers are measured from.
pub(crate) fn read(line: &str, from: P, pen: &mut Option<P>) -> Option<Line> {
    let line = line.trim();
    let (kind, rest) = line.split_once(char::is_whitespace)?;
    let rest = rest.trim();
    let number = |text: &str| text.parse::<f64>().ok().filter(|v| v.is_finite());
    let place = |x: f64, y: f64| [tenth(from[0] + x), tenth(from[1] + y)];
    let element = match kind {
        "SAY" => {
            let caption = glyphs::sanitize_caption(rest, MAX_CAPTION);
            return (!caption.is_empty()).then_some(Line::Say(caption));
        }
        "AT" => {
            let digits: String = rest.chars().filter(char::is_ascii_digit).collect();
            return digits.parse().ok().map(Line::At);
        }
        "T" => {
            let mut words = rest.splitn(4, char::is_whitespace);
            let mut next = || words.next().map(|w| w.trim_end_matches(','));
            let (x, y, size) = (number(next()?)?, number(next()?)?, number(next()?)?);
            // Cleaned first, which makes curly quotes straight. Quotes round the whole writing are dropped; `"a" + "b"` keeps its own.
            let text = glyphs::clean(words.next()?.trim(), MAX_WRITING);
            let text = match text.strip_prefix('"').and_then(|t| t.strip_suffix('"')) {
                Some(inner) if !inner.contains('"') => inner.trim().to_owned(),
                _ => text,
            };
            (!text.is_empty()).then(|| Element::Writing {
                at: place(x, y),
                size: tenth(size.clamp(8.0, 200.0)),
                text,
            })
        }
        "L" | "C" | "M" => {
            let paths = paths(line, from, *pen);
            if let Some(Element::Path { pieces, .. }) = paths.last() {
                *pen = pieces.last().map(Piece::end);
            }
            return (!paths.is_empty()).then_some(Line::Draw(paths));
        }
        "O" | "D" => {
            let n: Vec<f64> = rest.split([' ', ',', '\t']).filter_map(number).collect();
            match n[..] {
                [x, y, rx, ry, ..] if kind == "O" && rx > 0.0 && ry > 0.0 => Some(Element::Oval {
                    at: place(x, y),
                    radii: [rx, ry].map(|r| tenth(r.max(0.5))),
                }),
                [x, y, ..] if kind == "D" => Some(Element::Dot { at: place(x, y) }),
                _ => None,
            }
        }
        _ => None,
    };
    element.map(|e| Line::Draw(vec![e]))
}

/// The paths of one line. A model may put more than one on it, or join straight and curved pieces with a letter between.
fn paths(line: &str, from: P, pen: Option<P>) -> Vec<Element> {
    let mut runs: Vec<(&str, Vec<f64>)> = vec![];
    for word in line.split([' ', ',', '\t']) {
        match (word.parse::<f64>(), runs.last_mut()) {
            (Ok(v), Some((_, numbers))) if v.is_finite() => numbers.push(v),
            _ if matches!(word, "L" | "C" | "M") => runs.push((word, vec![])),
            _ => {}
        }
    }
    let mut out: Vec<(P, Vec<Piece>)> = vec![];
    for (kind, numbers) in runs {
        let points: Vec<P> = numbers
            .chunks_exact(2)
            .map(|p| [tenth(from[0] + p[0]), tenth(from[1] + p[1])])
            .collect();
        let Some(first) = points.first() else {
            continue;
        };
        // Where this line has got to.
        let inside = out
            .last()
            .map(|(from, pieces)| pieces.last().map_or(*from, Piece::end));
        // Three points for every piece: this one gives no start of its own.
        let on = kind == "C" && points.len().is_multiple_of(3);
        let rest = match (inside, pen.filter(|p| distance(*p, *first) < NEAR)) {
            (Some(_), _) if on => &points[..],
            (Some(at), _) if at == *first => &points[1..],
            (Some(_), _) if kind == "L" => &points[..],
            (None, Some(at)) if on => {
                out.push((at, vec![]));
                &points[..]
            }
            _ => {
                out.push((*first, vec![]));
                &points[1..]
            }
        };
        let Some((start, pieces)) = out.last_mut() else {
            continue;
        };
        for step in rest.chunks(if kind == "C" { 3 } else { 1 }) {
            let at = pieces.last().map_or(*start, Piece::end);
            pieces.push(match *step {
                [a, b, c] => Piece::Curved([a, b, c]),
                // Too few for a piece: a curve with one control point.
                [a, b] => {
                    let toward = |p: P| [0, 1].map(|k| tenth(p[k] + (a[k] - p[k]) * 2.0 / 3.0));
                    Piece::Curved([toward(at), toward(b), b])
                }
                [a, ..] => Piece::Straight(a),
                [] => continue,
            });
        }
    }
    out.into_iter()
        .filter(|(from, pieces)| pieces.iter().any(|p| distance(*from, p.end()) >= 1.0))
        .map(|(from, pieces)| Element::Path { from, pieces })
        .collect()
}

impl fmt::Display for Element {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let point = |f: &mut fmt::Formatter<'_>, p: &P| write!(f, " {} {}", p[0], p[1]);
        match self {
            Self::Writing { at, size, text } => {
                write!(f, "T {} {} {size} {text}", at[0], at[1])
            }
            Self::Oval { at, radii } => {
                write!(f, "O {} {} {} {}", at[0], at[1], radii[0], radii[1])
            }
            Self::Dot { at } => write!(f, "D {} {}", at[0], at[1]),
            Self::Path { from, pieces } => {
                let letter = |piece: &Piece| match piece {
                    Piece::Straight(_) => 'L',
                    Piece::Curved(_) => 'C',
                };
                let mut last = pieces.first().map_or('L', letter);
                f.write_char(last)?;
                point(f, from)?;
                for piece in pieces {
                    if letter(piece) != last {
                        last = letter(piece);
                        write!(f, " {last}")?;
                    }
                    match piece {
                        Piece::Straight(p) => point(f, p)?,
                        Piece::Curved(points) => points.iter().try_for_each(|p| point(f, p))?,
                    }
                }
                Ok(())
            }
        }
    }
}

impl Element {
    /// The line the pen follows; none for writing. `seed` is where an oval starts and how far it runs past its start.
    pub fn outline(&self, seed: u32) -> Vec<P> {
        match self {
            Self::Writing { .. } => vec![],
            Self::Dot { at } => [[-2.0, -1.0], [2.0, 1.0], [-1.0, 2.0]]
                .map(|p: P| [at[0] + p[0], at[1] + p[1]])
                .to_vec(),
            Self::Oval { at, radii } => {
                let share = |n: u32| f64::from(seed.wrapping_mul(n) >> 16) / 65_536.0;
                // From near the top left, once round and a little past its own start, as a hand draws it.
                let from = 0.6 + 0.05 * share(2_654_435_761);
                let turns = 1.02 + 0.02 * share(2_246_822_519);
                let steps = ((radii[0].max(radii[1]) * 0.7) as u32).clamp(24, 96);
                (0..=steps)
                    .map(|i| {
                        let turn = from + turns * f64::from(i) / f64::from(steps);
                        on_ellipse(*at, radii[0], radii[1], turn)
                    })
                    .collect()
            }
            Self::Path { from, pieces } => {
                let mut out = vec![*from];
                for piece in pieces {
                    match piece {
                        Piece::Straight(p) => out.push(*p),
                        Piece::Curved([b, c, d]) => {
                            let a = out[out.len() - 1];
                            let reach = distance(a, *b) + distance(*b, *c) + distance(*c, *d);
                            let steps = ((reach / 8.0) as u32).clamp(4, 64);
                            out.extend((1..=steps).map(|i| {
                                let t = f64::from(i) / f64::from(steps);
                                let m = 1.0 - t;
                                [0, 1].map(|k| {
                                    m * m * m * a[k]
                                        + 3.0 * m * m * t * b[k]
                                        + 3.0 * m * t * t * c[k]
                                        + t * t * t * d[k]
                                })
                            }));
                        }
                    }
                }
                out
            }
        }
    }

    /// Whether every piece is straight, so its corners stay sharp under the pen.
    pub fn straight(&self) -> bool {
        matches!(self, Self::Path { pieces, .. } if pieces.iter().all(|p| matches!(p, Piece::Straight(_))))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `line` as it is kept, one element a line.
    fn kept(line: &str, pen: &mut Option<P>) -> String {
        match read(line, [0.0, 0.0], pen) {
            Some(Line::Draw(all)) => all
                .iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join("\n"),
            Some(other) => format!("{other:?}"),
            None => String::new(),
        }
    }

    #[test]
    fn every_element_is_kept_as_it_was_written_and_reads_back_the_same() {
        for line in [
            "T 350 300 36 C",
            "T 40 -12.5 28 e^0 = 1, not e",
            "L 0 0 100 0 100 50.5",
            "C 0 0 10 0 20 10 30 30 40 50 50 60 60 60",
            "C 0 0 10 0 20 10 30 30 L 40 40 50 30 C 60 20 70 20 80 30",
            "O 100 100 30 20.5",
            "D 5 6",
        ] {
            assert_eq!(kept(line, &mut None), line);
        }
        assert_eq!(
            read("SAY  Two\u{0}  lines ", [0.0, 0.0], &mut None),
            Some(Line::Say("Two lines".into()))
        );
        assert_eq!(read("AT 13", [0.0, 0.0], &mut None), Some(Line::At(13)));
        assert_eq!(read("AT m4", [0.0, 0.0], &mut None), Some(Line::At(4)));
    }

    #[test]
    fn a_line_is_read_loosely() {
        for (line, read) in [
            // Commas, quotes, a size out of reach, and characters the pen has not got.
            ("T 10, 20, 900 \"x² 😀\"", "T 10 20 200 x^{2}"),
            ("L 0,0 10,10", "L 0 0 10 10"),
            // More than one path on a line, and a second that starts where the first ended.
            ("L 0 0 9 9 M 20 20 30 30", "L 0 0 9 9\nL 20 20 30 30"),
            (
                "C 0 0 1 9 2 9 3 3 C 3 3 4 0 5 0 6 6",
                "C 0 0 1 9 2 9 3 3 4 0 5 0 6 6",
            ),
            // Too few numbers for the last piece: a curve with one control point, or a straight end.
            ("C 0 0 30 0 30 30", "C 0 0 20 0 30 10 30 30"),
            ("C 0 0 1 9 2 9 3 3 8 8", "C 0 0 1 9 2 9 3 3 L 8 8"),
            // Nothing to draw.
            ("Here is the drawing:", ""),
            ("```", ""),
            ("NONE", ""),
            ("L 0 0 0 0", ""),
            ("L 5 5", ""),
            ("O 5 5 0 3", ""),
            ("T 5 5 28 😀", ""),
            ("L nan inf 3", ""),
        ] {
            assert_eq!(kept(line, &mut None), read, "{line}");
        }
    }

    #[test]
    fn a_curve_with_no_start_goes_on_from_the_path_before_it() {
        let mut pen = None;
        kept("L 0 0 50 50", &mut pen);
        assert_eq!(pen, Some([50.0, 50.0]));
        assert_eq!(
            kept("C 60 60 70 60 80 50", &mut pen),
            "C 50 50 60 60 70 60 80 50"
        );
        // Far from it, the first of the three points is its start.
        assert_eq!(
            kept("C 500 0 530 0 530 30", &mut pen),
            "C 500 0 520 0 530 10 530 30"
        );
    }

    #[test]
    fn numbers_are_measured_from_a_mark_and_kept_to_a_tenth() {
        let mark = [100.25, -40.0];
        for (line, kept) in [
            ("T 10 -5 34 ok", "T 110.3 -45 34 ok"),
            ("O 10 10 40 50", "O 110.3 -30 40 50"),
            ("L 0 0 1e9 1", "L 100.3 -40 5000 -39"),
        ] {
            let Some(Line::Draw(all)) = read(line, mark, &mut None) else {
                panic!("{line}")
            };
            assert_eq!(all[0].to_string(), kept);
        }
    }

    #[test]
    fn an_oval_starts_top_left_and_runs_past_its_start() {
        let oval = Element::Oval {
            at: [50.0, 50.0],
            radii: [20.0, 20.0],
        };
        for seed in [1, 7, 4_000_000_000] {
            let ring = oval.outline(seed);
            let (from, to) = (ring[0], ring[ring.len() - 1]);
            assert!(from[0] < 45.0 && from[1] < 40.0, "{from:?}");
            assert!((1.0..6.0).contains(&distance(from, to)));
            assert!(
                ring.iter()
                    .all(|p| (distance([50.0, 50.0], *p) - 20.0).abs() < 0.01)
            );
        }
    }
}
