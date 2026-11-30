//! What both editors read once when they start (deepen-link v2 Y.2, Y.3.1): the slash command table and the typing
//! throttle. The actions and the typing rules themselves stay native, per keystroke.

/// One row of the slash menu, in menu order. `order` is the row's place in the table (0 first), so a group's rows stay together
/// and the app can sort a mixed list back into menu order. An app keeps its own icon and action for each `name`.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct SlashCommandRow {
    pub name: String,
    pub aliases: Vec<String>,
    pub title: String,
    pub group: String,
    pub order: u32,
}

const TABLE: [(&str, &str, &str, &str); 23] = [
    ("text", "p paragraph", "Text", "Basic"),
    ("h1", "heading1", "Heading 1", "Basic"),
    ("h2", "heading2", "Heading 2", "Basic"),
    ("h3", "heading3", "Heading 3", "Basic"),
    ("bullet", "ul list", "Bulleted list", "Basic"),
    ("number", "ol ordered", "Numbered list", "Basic"),
    ("todo", "task checkbox check", "To-do", "Basic"),
    ("quote", "blockquote", "Quote", "Basic"),
    ("code", "codeblock", "Code block", "Basic"),
    ("divider", "line hr rule", "Divider", "Basic"),
    ("dashedline", "dashed", "Dashed line", "Basic"),
    ("dots", "dotted", "Dotted line", "Basic"),
    ("bold", "b strong", "Bold", "Format"),
    ("italic", "i em", "Italic", "Format"),
    ("strike", "strikethrough", "Strikethrough", "Format"),
    ("highlight", "mark", "Highlight", "Format"),
    ("inlinecode", "mono", "Inline code", "Format"),
    ("link", "url", "Link", "Insert"),
    ("note", "wikilink", "Link to a note", "Insert"),
    ("date", "today", "Date", "Insert"),
    ("time", "now", "Time", "Insert"),
    ("ask", "syncr explain", "Ask Syncr", "Syncr"),
    ("draw", "picture sketch", "Ask for a picture", "Syncr"),
];

/// The 23 built-in commands of editor-v2 §3.5 in menu order.
#[uniffi::export]
pub fn slash_commands() -> Vec<SlashCommandRow> {
    TABLE
        .iter()
        .enumerate()
        .map(|(i, (name, aliases, title, group))| SlashCommandRow {
            name: (*name).into(),
            aliases: aliases.split(' ').map(String::from).collect(),
            title: (*title).into(),
            group: (*group).into(),
            order: i as u32,
        })
        .collect()
}

/// When typed text is stored: the first keystroke after a quiet spell at once, then at most one store per `min_gap_ms` while typing
/// goes on, and no unsaved keystroke waits more than `max_wait_ms`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct TypingThrottleNumbers {
    pub min_gap_ms: u32,
    pub max_wait_ms: u32,
}

#[uniffi::export]
pub fn typing_throttle() -> TypingThrottleNumbers {
    TypingThrottleNumbers {
        min_gap_ms: 150,
        max_wait_ms: 250,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_table_is_the_menu_of_the_editor_contract() {
        let all = slash_commands();
        assert_eq!(all.len(), 23);
        assert!(all.iter().enumerate().all(|(i, c)| c.order == i as u32));
        let groups: Vec<&str> =
            all.iter()
                .map(|c| c.group.as_str())
                .fold(Vec::new(), |mut v, g| {
                    if v.last() != Some(&g) {
                        v.push(g)
                    }
                    v
                });
        assert_eq!(
            groups,
            ["Basic", "Format", "Insert", "Syncr"],
            "a group's rows are together"
        );
        let mut taken = std::collections::HashSet::new();
        for c in &all {
            for word in std::iter::once(&c.name).chain(&c.aliases) {
                assert!(taken.insert(word.clone()), "{word} names two commands");
                assert!(
                    word.chars()
                        .all(|ch| ch.is_ascii_alphanumeric() || ch == '-'),
                    "{word} is not a token"
                );
            }
        }
        let todo = all.iter().find(|c| c.name == "todo").unwrap();
        assert_eq!(todo.aliases, ["task", "checkbox", "check"]);
        assert_eq!(todo.title, "To-do");
    }

    #[test]
    fn the_throttle_is_the_one_both_apps_typed() {
        assert_eq!(
            typing_throttle(),
            TypingThrottleNumbers {
                min_gap_ms: 150,
                max_wait_ms: 250
            }
        );
    }
}
