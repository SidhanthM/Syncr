//! Single source of truth for the on-page sketch wait strip: both Mac and Android render directly from this view so
//! wording, precedence and Stop/Change availability cannot drift between platforms.

const WAITING: &str = "Still waiting — trying a backup request…";

/// What a host genuinely knows about an in-flight sketch right now.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct SketchWaitInput {
    /// What an Ask's first-line brief said it is about to draw, if any.
    pub brief: Option<String>,
    /// What the arriving item's `Header` named so far, if any.
    pub label: Option<String>,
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
    } else if let Some(label) = non_empty(input.label.as_deref()) {
        label
    } else if let Some(brief) = non_empty(input.brief.as_deref()) {
        brief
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

#[cfg(test)]
mod tests {
    use super::*;

    fn base() -> SketchWaitInput {
        SketchWaitInput {
            brief: None,
            label: None,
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

        // Header label supersedes brief once bytes arrive.
        let v = sketch_wait_view(SketchWaitInput {
            brief: Some("How signup hashes a password".into()),
            label: Some("Flow diagram".into()),
            hedging: true,
            ..base()
        });
        assert_eq!(v.message, "Flow diagram");
        assert_eq!(v.note.as_deref(), Some(WAITING));

        // Hedging alone promotes to primary message without duplicating into note.
        let v = sketch_wait_view(SketchWaitInput {
            hedging: true,
            ..base()
        });
        assert_eq!(v.message, WAITING);
        assert_eq!(v.note, None);

        // Restarting, held, in_words and queued all suppress the secondary hedge note.
        let v = sketch_wait_view(SketchWaitInput {
            label: Some("Tree".into()),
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
