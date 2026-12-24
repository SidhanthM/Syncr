//! The words beside the waiting pen, shared by both apps so that they say the same thing.

fn non_empty(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|s| !s.is_empty())
}

/// What a host knows is true while Syncr works: the line beside the waiting pen.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct WaitInput {
    /// Handwriting is read, not typed words.
    pub handwriting: bool,
    /// Syncr began by itself: nobody asked.
    pub by_itself: bool,
    /// It began after a written `=`.
    pub after_equals: bool,
    /// A second request was really started, beside the first or in place of a stalled one.
    pub again: bool,
    /// What Syncr has decided to do: the answer's brief for a drawing, or a drawing's first caption.
    #[uniffi(default = None)]
    pub decision: Option<String>,
    /// How many characters the line has room for.
    pub max_chars: u32,
}

/// `shown` fits the line; `spoken` is the whole sentence, for a screen reader.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct WaitWords {
    pub shown: String,
    pub spoken: String,
}

/// The words while Syncr works (answers-v1, "The words are true or absent").
#[uniffi::export]
pub fn wait_words(input: WaitInput) -> WaitWords {
    let decided = non_empty(input.decision.as_deref())
        .map(|d| d.split_whitespace().collect::<Vec<_>>().join(" "));
    let spoken = match decided {
        Some(decision) => decision.trim_end_matches('.').to_owned(),
        None => match (
            input.again,
            input.by_itself,
            input.after_equals,
            input.handwriting,
        ) {
            (true, ..) => "No answer yet, asking again",
            (_, true, true, _) => "Working it out",
            (_, true, false, _) => "Finding an answer",
            (.., true) => "Reading your writing",
            _ => "Reading your question",
        }
        .to_owned(),
    };
    WaitWords {
        shown: cut(&spoken, input.max_chars as usize),
        spoken,
    }
}

/// `text` in at most `max` characters, cut at a whole word where one fits, with "…".
fn cut(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_owned();
    }
    let head: String = text.chars().take(max.saturating_sub(1)).collect();
    // The character after the head tells whether the head ends with a whole word.
    let whole = text[head.len()..].starts_with(' ');
    let kept = match head.rfind(' ') {
        Some(space) if !whole => &head[..space],
        _ => &head,
    };
    format!("{}…", kept.trim_end_matches([' ', ',', ':', ';']))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_words_say_only_what_is_known() {
        let known = WaitInput {
            handwriting: false,
            by_itself: false,
            after_equals: false,
            again: false,
            decision: None,
            max_chars: 60,
        };
        let says = |change: fn(&mut WaitInput)| {
            let mut input = known.clone();
            change(&mut input);
            wait_words(input).shown
        };
        assert_eq!(says(|_| {}), "Reading your question");
        assert_eq!(says(|i| i.handwriting = true), "Reading your writing");
        assert_eq!(says(|i| i.by_itself = true), "Finding an answer");
        let equals = |i: &mut WaitInput| (i.by_itself, i.after_equals) = (true, true);
        assert_eq!(says(equals), "Working it out");
        // An `=` in what was asked about changes nothing.
        assert_eq!(says(|i| i.after_equals = true), "Reading your question");
        assert_eq!(says(|i| i.again = true), "No answer yet, asking again");
        let decided = |i: &mut WaitInput| {
            (i.again, i.decision) = (true, Some(" Drawing the calls\n f(3) makes. ".into()));
        };
        assert_eq!(says(decided), "Drawing the calls f(3) makes");
        assert_eq!(
            says(|i| i.decision = Some("  ".into())),
            "Reading your question"
        );
    }

    #[test]
    fn a_long_decision_is_cut_at_a_whole_word_and_spoken_whole() {
        let decision = "Drawing two resistors in parallel across a 9 V battery";
        let words = |max_chars| {
            wait_words(WaitInput {
                handwriting: false,
                by_itself: false,
                after_equals: false,
                again: false,
                decision: Some(decision.into()),
                max_chars,
            })
        };
        assert_eq!(words(54).shown, decision);
        for (max, shown) in [
            (53, "Drawing two resistors in parallel across a 9 V…"),
            (47, "Drawing two resistors in parallel across a 9 V…"),
            (46, "Drawing two resistors in parallel across a 9…"),
            (12, "Drawing two…"),
            (5, "Draw…"),
        ] {
            assert_eq!(words(max).shown, shown, "{max}");
            assert_eq!(words(max).spoken, decision);
        }
    }
}
