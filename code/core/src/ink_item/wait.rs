//! Single source of truth for the on-page sketch wait strip: both Mac and Android render directly from this view so
//! wording, precedence and Stop/Change availability cannot drift between platforms.

const WAITING: &str = "Still waiting — trying a backup request…";

/// What a host genuinely knows about an in-flight sketch right now.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct SketchWaitInput {
    /// What an Ask's first-line brief said it is about to draw, if any.
    pub brief: Option<String>,
    /// The drawing's first line has arrived.
    pub drawing: bool,
    /// A backup request was genuinely started beside the first.
    pub hedging: bool,
    /// A stalled attempt is genuinely being retried.
    pub restarting: bool,
    /// Marks over handwriting (the writing is being read, not a typed passage).
    pub handwriting: bool,
    /// The drawing was refused and the pass is answering in words instead.
    pub in_words: bool,
    /// The owner has the redirect field open; nothing new draws until it closes.
    pub held: bool,
    /// A redirect waiting for an Ask's written answer to finish before starting.
    pub queued: bool,
    /// False once the sketch is being stored (Stop/Change are no longer safe).
    pub stoppable: bool,
}

/// The exact words and actions a host shows on the plan strip.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct SketchWaitView {
    pub message: String,
    pub note: Option<String>,
    pub can_stop: bool,
    pub can_change: bool,
}

fn non_empty(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|s| !s.is_empty())
}

/// Pure wait-strip projection shared by Mac and Android.
#[uniffi::export]
pub fn sketch_wait_view(input: SketchWaitInput) -> SketchWaitView {
    let message = if input.queued {
        "Redrawing once the answer is written…"
    } else if input.held {
        "Held while you type a redirect"
    } else if input.in_words {
        "Answering in words…"
    } else if input.restarting {
        "First try stalled — restarting…"
    } else if let Some(brief) = non_empty(input.brief.as_deref()) {
        brief
    } else if input.drawing {
        "Drawing…"
    } else if input.hedging {
        WAITING
    } else if input.handwriting {
        "Reading your writing…"
    } else {
        "Reading passage…"
    };

    let note = (input.hedging
        && !input.queued
        && !input.held
        && !input.in_words
        && !input.restarting
        && message != WAITING)
        .then(|| WAITING.to_owned());

    SketchWaitView {
        message: message.to_owned(),
        note,
        can_stop: input.stoppable,
        can_change: input.stoppable && !input.in_words && !input.queued,
    }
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

    fn base() -> SketchWaitInput {
        SketchWaitInput {
            brief: None,
            drawing: false,
            hedging: false,
            restarting: false,
            handwriting: false,
            in_words: false,
            held: false,
            queued: false,
            stoppable: true,
        }
    }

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

    #[test]
    fn default_reading_and_handwriting_copy() {
        let v = sketch_wait_view(base());
        assert_eq!(v.message, "Reading passage…");
        assert_eq!(v.note, None);
        assert!(v.can_stop && v.can_change);

        let v = sketch_wait_view(SketchWaitInput {
            handwriting: true,
            ..base()
        });
        assert_eq!(v.message, "Reading your writing…");
    }

    #[test]
    fn precedence_and_secondary_hedge_note() {
        let v = sketch_wait_view(SketchWaitInput {
            brief: Some("How signup hashes a password".into()),
            hedging: true,
            ..base()
        });
        assert_eq!(v.message, "How signup hashes a password");
        assert_eq!(v.note.as_deref(), Some(WAITING));

        // What it is about stays up while it is drawn.
        let drawing = SketchWaitInput {
            drawing: true,
            ..base()
        };
        assert_eq!(sketch_wait_view(drawing.clone()).message, "Drawing…");
        let v = sketch_wait_view(SketchWaitInput {
            brief: Some("How signup hashes a password".into()),
            ..drawing
        });
        assert_eq!(v.message, "How signup hashes a password");

        // Hedging alone promotes to primary message without duplicating into note.
        let v = sketch_wait_view(SketchWaitInput {
            hedging: true,
            ..base()
        });
        assert_eq!(v.message, WAITING);
        assert_eq!(v.note, None);

        // Restarting, held, in_words and queued all suppress the secondary hedge note.
        let v = sketch_wait_view(SketchWaitInput {
            drawing: true,
            hedging: true,
            restarting: true,
            ..base()
        });
        assert_eq!(v.message, "First try stalled — restarting…");
        assert_eq!(v.note, None);

        let v = sketch_wait_view(SketchWaitInput {
            in_words: true,
            hedging: true,
            ..base()
        });
        assert_eq!(v.message, "Answering in words…");
        assert_eq!(v.note, None);
        assert!(v.can_stop && !v.can_change);

        // Held wins over in_words when the redirect field is already open.
        let v = sketch_wait_view(SketchWaitInput {
            held: true,
            in_words: true,
            ..base()
        });
        assert_eq!(v.message, "Held while you type a redirect");
        assert!(v.can_stop && !v.can_change);

        let v = sketch_wait_view(SketchWaitInput {
            queued: true,
            hedging: true,
            ..base()
        });
        assert_eq!(v.message, "Redrawing once the answer is written…");
        assert_eq!(v.note, None);
        assert!(v.can_stop && !v.can_change);

        // Once storing starts, both buttons vanish.
        let v = sketch_wait_view(SketchWaitInput {
            stoppable: false,
            ..base()
        });
        assert!(!v.can_stop && !v.can_change);
    }
}
