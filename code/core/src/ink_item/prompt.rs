//! Lean split prompts, JSON schemas, and shared user-query builder for companion ink items.
//!
//! Sketches (`graph`, `grid`, `axes`, `freehand`) use `ink_prompt()` / `ink_schema()`.
//! Handwriting annotations (`canvas_anchor`) use `ink_marks_prompt()` / `ink_marks_schema()`.
//! Both apps build a sketch's user message with `build_sketch_query`, so the ink model gets the same context from each.

use crate::{CoreResult, error::invalid};
use std::ops::Range;

/// Frozen text and its version.
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct FrozenInk {
    pub version: u32,
    pub bytes: Vec<u8>,
}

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
    /// Numbered handwriting clusters tagged in the attached crop (empty for text sketches).
    #[uniffi(default = [])]
    pub clusters: Vec<u32>,
    /// Optional user steer or Ask-generated sketch brief.
    #[uniffi(default = "")]
    pub instruction: String,
    /// Optional frame hint (`graph`, `grid`, `axes`, `freehand`); anything else is ignored.
    #[uniffi(default = "")]
    pub preferred_frame: String,
}

/// Split context and subject blocks for a sketch request (`context` is background, `changed` is the primary target).
#[derive(Clone, Debug, PartialEq, uniffi::Record)]
pub struct SketchQuery {
    pub context: String,
    pub changed: String,
}

const PROMPT: (u32, &[u8]) = (5, include_bytes!("ink_prompt.txt"));
const SCHEMA: (u32, &[u8]) = (5, include_bytes!("ink_schema.json"));
const MARKS_PROMPT: (u32, &[u8]) = (3, include_bytes!("ink_marks_prompt.txt"));
const MARKS_SCHEMA: (u32, &[u8]) = (3, include_bytes!("ink_marks_schema.json"));

fn frozen((version, bytes): (u32, &[u8])) -> FrozenInk {
    FrozenInk {
        version,
        bytes: bytes.to_vec(),
    }
}

/// Lean system prompt for diagram sketches (`graph`, `grid`, `axes`, `freehand`).
#[uniffi::export]
pub fn ink_prompt() -> FrozenInk {
    frozen(PROMPT)
}

/// JSON Schema for diagram sketches (`graph`, `grid`, `axes`, `freehand`, or `none`).
#[uniffi::export]
pub fn ink_schema() -> FrozenInk {
    frozen(SCHEMA)
}

/// Lean system prompt for handwriting annotations (`canvas_anchor`).
#[uniffi::export]
pub fn ink_marks_prompt() -> FrozenInk {
    frozen(MARKS_PROMPT)
}

/// JSON Schema for handwriting annotations (`canvas_anchor`, or `none`).
#[uniffi::export]
pub fn ink_marks_schema() -> FrozenInk {
    frozen(MARKS_SCHEMA)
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

/// The note's paragraphs as byte ranges, line ends left out: runs of lines that are not blank. A heading is a
/// paragraph of its own, and so is a fenced code block, with the blank lines and `#` comments inside it.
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

/// Builds the shared Mac/Phone user-message context and subject for a sketch pass.
#[uniffi::export]
pub fn build_sketch_query(input: SketchQueryInput) -> CoreResult<SketchQuery> {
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
    let tagged = !input.clusters.is_empty();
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

    let mut changed_parts: Vec<String> = Vec::new();
    if !passage.is_empty() {
        changed_parts.push(format!("Passage (data):\n{}", prefix_chars(passage, 4000)));
    }
    if tagged {
        let names = input
            .clusters
            .iter()
            .map(|c| format!("m{c}"))
            .collect::<Vec<_>>()
            .join(", ");
        changed_parts.push(format!("Tagged clusters: {names}"));
    }
    let frame = input.preferred_frame.trim().to_ascii_lowercase();
    if matches!(frame.as_str(), "graph" | "grid" | "axes" | "freehand") {
        changed_parts.push(format!("Preferred frame: {frame}"));
    }
    let instruction = input.instruction.trim();
    if !instruction.is_empty() {
        changed_parts.push(format!("User request: {}", prefix_chars(instruction, 512)));
    }

    Ok(SketchQuery {
        context: context_parts.join("\n\n").replace("\r\n", "\n"),
        changed: changed_parts.join("\n").replace("\r\n", "\n"),
    })
}

/// Convenience helper returning the combined user prompt text (`context` + `changed`) for single-message hosts.
#[uniffi::export]
pub fn build_sketch_prompt_text(input: SketchQueryInput) -> CoreResult<String> {
    let q = build_sketch_query(input)?;
    Ok(match (q.context.is_empty(), q.changed.is_empty()) {
        (true, _) => q.changed,
        (_, true) => q.context,
        (false, false) => format!("{}\n\n{}", q.context, q.changed),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sketch_query_includes_title_heading_path_and_previous_paragraph() {
        let md = "# Storage\n\n## B-Trees\n\n```python\n# not a heading\n```\n\nEach node holds sorted keys up to degree M.\n\nWhen full, how it splits depends on median promotion.";
        let sel = "how it splits";
        let start = md.find(sel).unwrap() as u32;
        let end = start + sel.len() as u32;
        let q = build_sketch_query(SketchQueryInput {
            title: "Database Notes".into(),
            markdown: md.into(),
            selection_start: start,
            selection_end: end,
            clusters: vec![],
            instruction: "Show median moving up".into(),
            preferred_frame: "graph".into(),
        })
        .unwrap();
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
        assert!(q.changed.contains("Passage (data):\nhow it splits"));
        assert!(q.changed.contains("Preferred frame: graph"));
        assert!(q.changed.contains("User request: Show median moving up"));
    }

    #[test]
    fn sketch_query_handles_handwriting_marks_without_text() {
        let q = build_sketch_query(SketchQueryInput {
            title: "Algebra".into(),
            markdown: "".into(),
            selection_start: 0,
            selection_end: 0,
            clusters: vec![1, 3],
            instruction: "".into(),
            preferred_frame: "invalid_ignored".into(),
        })
        .unwrap();
        assert_eq!(q.context, "Note title (data): Algebra");
        assert_eq!(q.changed, "Tagged clusters: m1, m3");
    }

    #[test]
    fn sketch_query_refuses_blank_selection_without_clusters() {
        assert!(query("   ", 0, 0).is_err());
    }

    fn query(markdown: &str, start: usize, end: usize) -> CoreResult<SketchQuery> {
        build_sketch_query(SketchQueryInput {
            title: String::new(),
            markdown: markdown.into(),
            selection_start: start as u32,
            selection_end: end as u32,
            clusters: vec![],
            instruction: String::new(),
            preferred_frame: String::new(),
        })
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
