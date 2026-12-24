use super::*;
use crate::{test_support::id, *};

fn item(n: u32, op: u32, body: CompanionBody) -> CompanionItemView {
    CompanionItemView {
        id: id(n),
        author_id: id(1),
        head: EntityHead {
            operation_id: id(op),
            confirmed_revision: None,
        },
        tombstone: false,
        body,
    }
}
fn anchor() -> CompanionBody {
    CompanionBody::Anchor {
        target: AnchorTarget::Text {
            block_id: id(90),
            start: 0,
            end: 5,
            detached: false,
        },
        began: None,
    }
}
fn words(anchor_id: u32, state: MarginState) -> CompanionBody {
    CompanionBody::MarginNote {
        anchor_id: id(anchor_id),
        kind: MarginKind::Question,
        text: "q".into(),
        reader: "You".into(),
        state,
        sources: vec![],
    }
}
fn drawing(anchor_id: u32, pinned: bool) -> CompanionBody {
    CompanionBody::Sketch {
        anchor_id: id(anchor_id),
        lines: "l".into(),
        seed: 0,
        offset_x: 0.0,
        offset_y: 0.0,
        pinned,
        edits: vec![],
    }
}
fn stand(anchor_id: u32, how: Standing) -> CompanionBody {
    CompanionBody::Stand {
        anchor_id: id(anchor_id),
        how,
    }
}

#[test]
fn an_answer_is_what_hangs_from_one_anchor_and_its_newest_record_says_where_it_stands() {
    let aside = Standing::Aside {
        by: Some(id(3)),
        side: AsideSide::Right,
        x: 40.0,
        y: 8.0,
    };
    let mut items = vec![
        item(2, 10, anchor()),
        item(3, 10, anchor()),
        item(4, 10, drawing(2, false)),
        item(5, 10, words(2, MarginState::Open)),
        item(6, 10, drawing(3, true)),
        item(7, 10, words(3, MarginState::Dismissed)),
        // The newer record was made with the smaller ID: the head decides.
        item(9, 11, stand(2, Standing::Folded)),
        item(8, 12, stand(2, aside.clone())),
    ];
    let answers = companion_answers(items.clone());
    assert_eq!(answers.len(), 1, "{answers:?}");
    assert_eq!(
        (&answers[0].words, &answers[0].drawings),
        (&vec![id(5)], &vec![id(4)])
    );
    assert_eq!(answers[0].stand, aside);
    assert!(matches!(
        answers[0].by,
        Some(AnchorTarget::Text { end: 5, .. })
    ));
    // Undone, the record before it stands again; with none, the answer is in the text.
    items[7].tombstone = true;
    assert_eq!(companion_answers(items.clone())[0].stand, Standing::Folded);
    items[6].tombstone = true;
    assert_eq!(companion_answers(items)[0].stand, Standing::InText);
}

/// Their JSON is part of stored identities: a change here changes what older notes hold.
#[test]
fn the_two_records_are_stored_as_this_json() {
    let aside = stand(
        2,
        Standing::Aside {
            by: None,
            side: AsideSide::Inside,
            x: 1.5,
            y: -2.0,
        },
    );
    let ink = CompanionBody::Ink {
        anchor_id: id(2),
        strokes: vec![id(3)],
        x: 100.0,
        y: 317.0,
        room: None,
    };
    let (two, three) = (id::<MarkId>(2), id::<MarkId>(3));
    assert_eq!(
        serde_json::to_string(&aside).unwrap(),
        format!(
            r#"{{"Stand":{{"anchor_id":"{two}","how":{{"Aside":{{"by":null,"side":"Inside","x":1.5,"y":-2.0}}}}}}}}"#
        )
    );
    assert_eq!(
        serde_json::to_string(&ink).unwrap(),
        format!(r#"{{"Ink":{{"anchor_id":"{two}","strokes":["{three}"],"x":100.0,"y":317.0}}}}"#)
    );
}

#[test]
fn an_anchor_stored_before_syncr_said_why_reads_as_asked_for() {
    let stored = format!(
        r#"{{"Anchor":{{"target":{{"Text":{{"block_id":"{}","start":0,"end":5,"detached":false}}}}}}}}"#,
        id::<MarkId>(90)
    );
    let body: CompanionBody = serde_json::from_str(&stored).unwrap();
    assert_eq!(body, anchor());
    // And is still written the same, so its identity holds.
    assert_eq!(serde_json::to_string(&body).unwrap(), stored);
}
