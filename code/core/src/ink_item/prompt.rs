//! What the companion is told when it draws: one system prompt for every drawing, and the user message both apps send.

use super::{Drawing, Page, SketchRequest, pens, rect, synthesize_sketch};
use crate::{AnchorTarget, CompanionBody, CompanionItemView, CoreResult, MarkId, error::invalid};
use std::{collections::HashSet, ops::Range};

/// What the pen can write besides ASCII and Greek.
pub(super) const SIGNS: &str = "± · × ÷ ≠ ≈ ≤ ≥ ≡ ∝ √ ∞ ° ∫ ∂ ∇ ∈ ∠ ⊥ → ← ↑ ↓ ↔ ⇌";

/// Inputs for building the user message of a companion sketch request (shared by Mac and phone).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SketchQueryInput {
    /// Note title (empty when untitled).
    pub title: String,
    /// Whole note markdown, used to extract heading path, preceding paragraph, and enclosing paragraph.
    pub markdown: String,
    /// UTF-8 byte offsets of the selected/changed passage; `start == end` is a caret, or no selection when 0.
    pub selection_start: u32,
    pub selection_end: u32,
    /// Optional user steer or Ask-generated sketch brief.
    #[uniffi(default = "")]
    pub instruction: String,
    /// The drawing this one may be a change of, as lines: `earlier_sketch`, or what was drawn so far of one that is
    /// being redirected (`SketchEvent::Drawn`). Only an instruction can ask for a change, so it is left out without
    /// one, and over handwriting.
    #[uniffi(default = "")]
    pub earlier: String,
}

/// Split context and subject blocks for a sketch request (`context` is background, `changed` is the primary target).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SketchQuery {
    pub context: String,
    pub changed: String,
}

/// The system prompt of every drawing, on a page or over handwriting. The same text every time, so it can be cached.
#[uniffi::export]
pub fn ink_prompt() -> String {
    include_str!("ink_prompt.txt").replace("{SIGNS}", SIGNS)
}

/// `ink_prompt()` for whoever draws from a note: without what ends it, on an earlier drawing, marks on handwriting and
/// answering `NONE`.
#[uniffi::export]
pub fn drawing_guide() -> String {
    let all = ink_prompt();
    match all.split_once("\nIf the request gives an earlier drawing") {
        Some((guide, _)) => guide.to_owned(),
        None => all,
    }
}

/// The lines of the sketch a request at byte `at` of a block may be a change of: the nearest hung there or above, newest on a
/// tie, without what the owner erased whole. Empty when none.
#[uniffi::export]
pub fn earlier_sketch(items: Vec<CompanionItemView>, block_id: MarkId, at: u32) -> String {
    let place = |id: &MarkId| {
        items.iter().find_map(|v| match &v.body {
            CompanionBody::Anchor {
                target:
                    AnchorTarget::Text {
                        block_id: block,
                        start,
                        detached: false,
                        ..
                    },
                ..
            } if v.id == *id && *block == block_id && *start <= at => Some(*start),
            _ => None,
        })
    };
    let found = items
        .iter()
        .filter(|v| !v.tombstone)
        .filter_map(|v| match &v.body {
            CompanionBody::Sketch { anchor_id, .. } => Some((place(anchor_id)?, &v.id, &v.body)),
            _ => None,
        })
        .max_by_key(|(at, id, _)| (*at, *id));
    found.map_or_else(String::new, |(_, _, body)| sketch_lines(body.clone()))
}

/// Whether a kept drawing stands free on the canvas, in the page's own ink: neither hung under text nor marks on
/// handwriting.
#[uniffi::export]
pub fn sketch_stands_free(body: CompanionBody) -> bool {
    matches!(body, CompanionBody::Sketch { pinned: true, lines, .. } if pens(&lines).1)
}

/// What a kept drawing draws, as its lines: without those that say which pen, and without what the owner erased whole.
/// Empty for anything but a drawing.
#[uniffi::export]
pub fn sketch_lines(body: CompanionBody) -> String {
    let CompanionBody::Sketch { lines, edits, .. } = &body else {
        return String::new();
    };
    let text = pens(lines).2;
    if edits.is_empty() {
        return text.to_owned();
    }
    let Ok(left) = synthesize_sketch(body.clone(), 0.0, 0.0) else {
        return String::new();
    };
    let drawn: HashSet<u32> = left.strokes.iter().map(|s| s.part).collect();
    let (all, mut kept) = (Drawing::read(text), Drawing::default());
    let mut says = all.says.into_iter().peekable();
    for (i, element) in all.elements.into_iter().enumerate() {
        while let Some((_, caption)) = says.next_if(|(at, _)| *at <= i) {
            kept.says.push((kept.elements.len(), caption));
        }
        if drawn.contains(&(i as u32)) {
            kept.push(element, all.soft.contains(&i));
        }
    }
    kept.text()
}

fn prefix_chars(s: &str, max: usize) -> &str {
    match s.char_indices().nth(max) {
        Some((idx, _)) => &s[..idx],
        None => s,
    }
}

fn suffix_chars(s: &str, max: usize) -> &str {
    let skip = s.chars().count().saturating_sub(max);
    s.char_indices().nth(skip).map_or(s, |(idx, _)| &s[idx..])
}

/// Parses an ATX Markdown heading (`# Heading` .. `###### Heading`), returning `(level, cleaned_text)`.
fn parse_heading(line: &str) -> Option<(usize, &str)> {
    let trimmed = line.trim_start_matches(' ');
    let hashes = trimmed.bytes().take_while(|&b| b == b'#').count();
    if !(1..=6).contains(&hashes) {
        return None;
    }
    let rest = &trimmed[hashes..];
    if !rest.starts_with(' ') && !rest.starts_with('\t') {
        return None;
    }
    let text = rest.trim().trim_end_matches('#').trim();
    if text.is_empty() {
        None
    } else {
        Some((hashes, text))
    }
}

/// Three or more backticks or tildes at the start of `line`: which, how many, and the text after them.
fn fence_mark(line: &str) -> Option<(u8, usize, &str)> {
    let ch = *line
        .as_bytes()
        .first()
        .filter(|b| matches!(b, b'`' | b'~'))?;
    let count = line.bytes().take_while(|&b| b == ch).count();
    (count >= 3).then(|| (ch, count, &line[count..]))
}

/// The note's paragraphs as byte ranges without line ends: runs of non-blank lines. A heading is its own paragraph, as is a
/// fenced code block with its blank lines and `#` comments.
fn paragraphs(markdown: &str) -> Vec<Range<usize>> {
    let mut out: Vec<Range<usize>> = vec![];
    let (mut fence, mut open, mut at) = (None, false, 0);
    for line in markdown.split_inclusive('\n') {
        let text = line.trim_end_matches(['\r', '\n']);
        let (range, trimmed) = (at..at + text.len(), text.trim_start());
        at += line.len();
        // The fence this line could be: its character, how many, and what follows them.
        let mark = fence_mark(trimmed);
        if let Some((ch, length)) = fence {
            if let (false, Some(last)) = (trimmed.is_empty(), out.last_mut()) {
                last.end = range.end;
            }
            if mark.is_some_and(|(c, n, rest)| c == ch && n >= length && rest.trim().is_empty()) {
                fence = None;
            }
            continue;
        }
        // A backtick after backticks makes it inline code, not a fence.
        let opens = mark
            .filter(|(c, _, rest)| *c != b'`' || !rest.contains('`'))
            .map(|(c, n, _)| (c, n));
        if trimmed.is_empty() {
            open = false;
        } else if opens.is_some() || parse_heading(text).is_some() {
            out.push(range);
            (fence, open) = (opens, false);
        } else if let (true, Some(last)) = (open, out.last_mut()) {
            last.end = range.end;
        } else {
            out.push(range);
            open = true;
        }
    }
    out
}

/// Enclosing heading breadcrumb (e.g. `Architecture > Cache`) active right before `before_byte`.
fn heading_path(markdown: &str, paragraphs: &[Range<usize>], before_byte: usize) -> String {
    let mut stack: Vec<(usize, &str)> = Vec::new();
    for p in paragraphs.iter().take_while(|p| p.start < before_byte) {
        if let Some((level, title)) = parse_heading(&markdown[p.clone()]) {
            while stack.last().is_some_and(|(l, _)| *l >= level) {
                stack.pop();
            }
            stack.push((level, title));
        }
    }
    let joined = stack
        .into_iter()
        .map(|(_, t)| t)
        .collect::<Vec<_>>()
        .join(" > ");
    prefix_chars(&joined, 240).to_string()
}

/// The nearest paragraph before `para_start` that is not a heading.
fn previous_paragraph<'a>(
    markdown: &'a str,
    paragraphs: &[Range<usize>],
    para_start: usize,
) -> &'a str {
    paragraphs
        .iter()
        .rev()
        .filter(|p| p.end <= para_start)
        .map(|p| markdown[p.clone()].trim())
        .find(|text| parse_heading(text).is_none())
        .map_or("", |text| suffix_chars(text, 600))
}

/// Builds the shared Mac/Phone user-message context and subject of the sketch that `request` places.
#[uniffi::export]
pub fn build_sketch_query(
    input: SketchQueryInput,
    request: SketchRequest,
) -> CoreResult<SketchQuery> {
    let md = input.markdown.as_str();
    let mut start = input.selection_start as usize;
    let mut end = input.selection_end as usize;
    // A caret past the end is at the end.
    if start == end && start > md.len() {
        (start, end) = (md.len(), md.len());
    }
    if start > end || end > md.len() || !md.is_char_boundary(start) || !md.is_char_boundary(end) {
        return Err(invalid("Invalid sketch selection span"));
    }
    // The apps trim blank edges differently, so it is done here; a blank selection is a caret at its start.
    if start < end {
        let selected = &md[start..end];
        let kept = selected.trim();
        if !kept.is_empty() {
            start += selected.len() - selected.trim_start().len();
        }
        end = start + kept.len();
    }

    let paragraphs = paragraphs(md);
    // The paragraph an offset is in; on a blank line, the one before it.
    let holding = |offset: usize| {
        paragraphs
            .iter()
            .rev()
            .find(|p| p.start <= offset)
            .or(paragraphs.first())
            .cloned()
            .unwrap_or(0..0)
    };
    let tagged = !request.clusters.is_empty();
    // The passage, the start of its paragraph, and the rest of that paragraph either side of a selection.
    let (passage, para_start, before, after) = if start < end {
        let para_start = holding(start).start.min(start);
        let after = &md[end..holding(end - 1).end.max(end)];
        (&md[start..end], para_start, &md[para_start..start], after)
    } else if tagged {
        ("", 0, "", "")
    } else {
        // A caret picks its paragraph; at 0 or the end there is none, so the last one.
        let para = match paragraphs.last() {
            Some(last) if start == 0 || start == md.len() => last.clone(),
            _ => holding(start),
        };
        (md[para.clone()].trim(), para.start, "", "")
    };

    if !tagged && passage.is_empty() {
        return Err(invalid("Select some typed text to sketch."));
    }

    let mut context_parts: Vec<String> = Vec::new();
    let title = input.title.trim();
    if !title.is_empty() {
        context_parts.push(format!("Note title (data): {}", prefix_chars(title, 200)));
    }
    if !passage.is_empty() {
        let headings = heading_path(md, &paragraphs, para_start);
        if !headings.is_empty() {
            context_parts.push(format!("Section (data): {headings}"));
        }
        let prev = previous_paragraph(md, &paragraphs, para_start);
        if !prev.is_empty() {
            context_parts.push(format!("Previous paragraph (data):\n{prev}"));
        }
        if !before.is_empty() || !after.is_empty() {
            context_parts.push(format!(
                "Its paragraph (data):\n{}{}{}",
                suffix_chars(before, 1000),
                prefix_chars(passage, 4000),
                prefix_chars(after, 1000)
            ));
        }
    }

    let instruction = input.instruction.trim();
    let earlier = input.earlier.trim();
    if !tagged && !instruction.is_empty() && !earlier.is_empty() {
        context_parts.push(format!("Earlier drawing in this note (data):\n{earlier}"));
    }

    let mut changed_parts: Vec<String> = Vec::new();
    if !passage.is_empty() {
        changed_parts.push(format!("Passage (data):\n{}", prefix_chars(passage, 4000)));
    }
    let page = Page::of(&request);
    if tagged {
        changed_parts.push(marks(&request, &page));
    } else if page.width < super::PAGE {
        changed_parts.push(format!("The page is {:.0} across.", page.width));
    }
    if !instruction.is_empty() {
        changed_parts.push(format!("User request: {}", prefix_chars(instruction, 512)));
    }

    Ok(SketchQuery {
        context: context_parts.join("\n\n").replace("\r\n", "\n"),
        changed: changed_parts.join("\n").replace("\r\n", "\n"),
    })
}

/// Where the tagged marks are, in the units the answer is in, and how large to write beside them.
fn marks(request: &SketchRequest, page: &Page) -> String {
    let boxes: Vec<_> = request.clusters.iter().map(|c| rect(&c.bounds)).collect();
    let places = request.clusters.iter().zip(&boxes).map(|(c, r)| {
        format!(
            "{}: {:.0} by {:.0} at {:.0},{:.0}",
            c.number,
            r.width(),
            r.height(),
            r.x0 - f64::from(page.offset.0),
            r.y0 - f64::from(page.offset.1),
        )
    });
    let places = places.collect::<Vec<_>>().join("; ");
    let mut heights: Vec<f64> = boxes.iter().map(|r| r.height()).collect();
    heights.sort_by(f64::total_cmp);
    // A good two fifths of the handwriting's own height, as a note beside it is written.
    let size = heights
        .get(heights.len() * 3 / 4)
        .map_or(28.0, |h| (h * 0.38).clamp(26.0, 64.0));
    format!(
        "Marks (width by height at x,y): {places}\nThe page reaches from x {:.0} to {:.0}. Write at size {size:.0}.",
        page.sides.0, page.sides.1,
    )
}

/// Convenience helper returning the combined user prompt text (`context` + `changed`) for single-message hosts.
#[uniffi::export]
pub fn build_sketch_prompt_text(
    input: SketchQueryInput,
    request: SketchRequest,
) -> CoreResult<String> {
    let q = build_sketch_query(input, request)?;
    Ok(match (q.context.is_empty(), q.changed.is_empty()) {
        (true, _) => q.changed,
        (_, true) => q.context,
        (false, false) => format!("{}\n\n{}", q.context, q.changed),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{SketchRect, StrokeCluster};

    /// A drawing under the text of a column `width` wide, or marks on `clusters`.
    fn request(width: f32, clusters: Vec<StrokeCluster>) -> SketchRequest {
        SketchRequest {
            seed: 1,
            anchor_id: crate::new_id().into(),
            column_x: 100.0,
            column_width: width,
            anchor_y: 300.0,
            obstacles: vec![],
            clusters,
        }
    }
    fn cluster(number: u32, x: f32, y: f32, width: f32, height: f32) -> StrokeCluster {
        let bounds = SketchRect {
            x,
            y,
            width,
            height,
        };
        StrokeCluster {
            number,
            tag: bounds.clone(),
            bounds,
            strokes: vec![],
        }
    }

    #[test]
    fn sketch_query_includes_title_heading_path_and_previous_paragraph() {
        let md = "# Storage\n\n## B-Trees\n\n```python\n# not a heading\n```\n\nEach node holds sorted keys up to degree M.\n\nWhen full, how it splits depends on median promotion.";
        let sel = "how it splits";
        let start = md.find(sel).unwrap() as u32;
        let end = start + sel.len() as u32;
        let input = SketchQueryInput {
            title: "Database Notes".into(),
            markdown: md.into(),
            selection_start: start,
            selection_end: end,
            instruction: "Show median moving up".into(),
            earlier: "SAY A node.\nT 500 40 28 40\n".into(),
        };
        let q = build_sketch_query(input.clone(), request(1400.0, vec![])).unwrap();
        assert!(q.context.contains("Note title (data): Database Notes"));
        assert!(q.context.contains("Section (data): Storage > B-Trees"));
        assert!(!q.context.contains("not a heading"));
        assert!(
            q.context
                .contains("Previous paragraph (data):\nEach node holds sorted keys")
        );
        assert!(q.context.contains(
            "Its paragraph (data):\nWhen full, how it splits depends on median promotion."
        ));
        assert!(
            q.context
                .ends_with("Earlier drawing in this note (data):\nSAY A node.\nT 500 40 28 40")
        );
        assert_eq!(
            q.changed,
            "Passage (data):\nhow it splits\nUser request: Show median moving up"
        );
        // A column too narrow for the usual page says so.
        let narrow = build_sketch_query(input.clone(), request(640.0, vec![])).unwrap();
        assert!(narrow.changed.contains("\nThe page is 640 across.\n"));
        // With nothing asked there is nothing to change.
        let unasked = SketchQueryInput {
            instruction: " ".into(),
            ..input
        };
        let q = build_sketch_query(unasked, request(1400.0, vec![])).unwrap();
        assert!(!q.context.contains("Earlier drawing"));
    }

    #[test]
    fn sketch_query_says_where_the_handwriting_is_and_needs_no_text() {
        let input = SketchQueryInput {
            title: "Algebra".into(),
            markdown: "".into(),
            selection_start: 0,
            selection_end: 0,
            instruction: "".into(),
            earlier: "L 0 0 9 9".into(),
        };
        let marks = vec![
            cluster(1, 400.0, 500.0, 60.0, 90.0),
            cluster(3, 480.0, 520.0, 40.0, 80.0),
        ];
        let q = build_sketch_query(input, request(1400.0, marks)).unwrap();
        assert_eq!(q.context, "Note title (data): Algebra");
        assert_eq!(
            q.changed,
            "Marks (width by height at x,y): 1: 60 by 90 at 0,0; 3: 40 by 80 at 80,20\n\
             The page reaches from x -300 to 1100. Write at size 34."
        );
    }

    #[test]
    fn sketch_query_refuses_blank_selection_without_clusters() {
        assert!(query("   ", 0, 0).is_err());
    }

    fn query(markdown: &str, start: usize, end: usize) -> CoreResult<SketchQuery> {
        let input = SketchQueryInput {
            title: String::new(),
            markdown: markdown.into(),
            selection_start: start as u32,
            selection_end: end as u32,
            instruction: String::new(),
            earlier: String::new(),
        };
        build_sketch_query(input, request(1400.0, vec![]))
    }

    #[test]
    fn blank_edges_of_a_selection_or_paragraph_change_nothing() {
        let md = "Quicksort picks a pivot.\n\n```python\nleft = []\n```\n\nThen it recurses.  \n\n  Indented end.  ";
        let at = md.find("Then it").unwrap();
        let end = at + "Then it".len();
        let trimmed = query(md, at, end).unwrap();
        // A line break before it, two, a space after it.
        for (start, end) in [
            (at - 1, end),
            (at - 2, end),
            (at, end + 1),
            (at - 2, end + 1),
        ] {
            assert_eq!(query(md, start, end).unwrap(), trimmed, "{start} {end}");
        }
        // Ending in line breaks, with the next paragraph's indent.
        let whole = at + "Then it recurses.".len();
        let next = md.find("Indented").unwrap();
        assert_eq!(query(md, at, next).unwrap(), query(md, at, whole).unwrap());
        // A blank selection is a caret at its start.
        assert_eq!(
            query(md, whole, next).unwrap(),
            query(md, whole, whole).unwrap()
        );
        // A caret gives its paragraph without its blank edges.
        assert_eq!(
            query(md, next, next).unwrap().changed,
            "Passage (data):\nIndented end."
        );
    }

    #[test]
    fn a_selection_in_a_code_fence_keeps_its_block_and_heading() {
        let md = "# Sorting\n\nQuicksort picks a pivot.\n\n```python\n# split\n\nleft = [x for x in xs if x < p]\n```";
        let at = md.find("left").unwrap();
        let q = query(md, at, at + 4).unwrap();
        assert_eq!(
            q.context,
            "Section (data): Sorting\n\nPrevious paragraph (data):\nQuicksort picks a pivot.\n\nIts paragraph (data):\n```python\n# split\n\nleft = [x for x in xs if x < p]\n```"
        );
        assert_eq!(q.changed, "Passage (data):\nleft");
    }

    #[test]
    fn a_note_that_is_only_a_heading_gives_the_heading() {
        for at in [0, 3, 9] {
            let q = query("# Osmosis", at, at).unwrap();
            assert_eq!(
                (q.context.as_str(), q.changed.as_str()),
                ("", "Passage (data):\n# Osmosis")
            );
        }
    }

    #[test]
    fn a_caret_picks_its_paragraph_and_the_last_one_only_at_0_or_past_the_end() {
        let md = "First one.\n\nSecond one.\n\nThird one.\n";
        let second = md.find("Second").unwrap();
        for (at, passage) in [
            (3, "First one."),
            (second, "Second one."),
            (second + 11, "Second one."),
            // The blank line under it.
            (second + 12, "Second one."),
            (0, "Third one."),
            (md.len(), "Third one."),
            (md.len() + 50, "Third one."),
        ] {
            assert_eq!(
                query(md, at, at).unwrap().changed,
                format!("Passage (data):\n{passage}"),
                "{at}"
            );
        }
    }

    #[test]
    fn crlf_and_lines_of_spaces_separate_paragraphs() {
        let md = "## Cells\r\nThe first\r\nparagraph.\r\n  \t \r\nThe second\r\nparagraph.\r\n";
        let at = md.find("second").unwrap();
        let q = query(md, at, at).unwrap();
        assert_eq!(
            q.context,
            "Section (data): Cells\n\nPrevious paragraph (data):\nThe first\nparagraph."
        );
        assert_eq!(q.changed, "Passage (data):\nThe second\nparagraph.");
        let q = query(md, at, at + 6).unwrap();
        assert!(
            q.context
                .ends_with("Its paragraph (data):\nThe second\nparagraph.")
        );
    }

    #[test]
    fn inline_code_in_triple_backticks_does_not_open_a_fence() {
        let md = "```ls -a``` lists hidden files.\n\n## Flags\n\nLong form is next.";
        let at = md.find("Long").unwrap();
        let q = query(md, at, at).unwrap();
        assert_eq!(q.changed, "Passage (data):\nLong form is next.");
        assert!(q.context.contains("Section (data): Flags"));
        assert!(q.context.contains("```ls -a``` lists hidden files."));
    }

    #[test]
    fn a_fence_closes_only_on_its_own_character_at_least_as_long() {
        let block = "````md\n```\n\n~~~~~\n````rust\n\nstill inside\n`````";
        let md = format!("{block}\n\nAfter it.");
        let at = md.find("still").unwrap();
        assert_eq!(
            query(&md, at, at).unwrap().changed,
            format!("Passage (data):\n{block}")
        );
        assert_eq!(
            query(&md, md.len(), md.len()).unwrap().changed,
            "Passage (data):\nAfter it."
        );
    }

    #[test]
    fn an_offset_inside_a_character_is_refused() {
        for (start, end) in [(1, 1), (1, 2), (0, 1), (2, 0), (0, 3)] {
            assert!(query("é", start, end).is_err(), "{start} {end}");
        }
    }
}
