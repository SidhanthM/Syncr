use crate::{test_support::id, *};
#[test]
fn independent_companion_canonical_vectors() {
    let fixtures = [
        (
            include_str!("../../fixtures/companion-v1/anchor.hex"),
            CompanionBody::Anchor {
                target: AnchorTarget::Text {
                    block_id: id(5),
                    start: 7,
                    end: 31,
                    detached: false,
                },
                began: None,
            },
        ),
        (
            include_str!("../../fixtures/companion-v1/margin.hex"),
            CompanionBody::MarginNote {
                anchor_id: id(5),
                kind: MarginKind::Flag,
                text: "Question?".into(),
                reader: "Editor".into(),
                state: MarginState::Pinned,
                sources: vec![],
            },
        ),
        (
            include_str!("../../fixtures/companion-v1/message.hex"),
            CompanionBody::ThreadMessage {
                margin_id: id(5),
                order: 0,
                who: MessageWho::Companion,
                text: "Reply".into(),
                sources: vec![],
            },
        ),
    ];
    for (hex, body) in fixtures {
        let c = Command {
            operation_id: id(3),
            dependencies: vec![],
            body: CommandBody::CompanionMarks {
                mutations: vec![CompanionMutation {
                    id: id(4),
                    base: Base::Absent,
                    tombstone: false,
                    body,
                }],
            },
        };
        let bytes = crate::model::canonical::command(&c, &id(1), &id(2)).unwrap();
        let encoded = bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
        assert_eq!(encoded, hex.trim());
    }
    let c = Command {
        operation_id: id(3),
        dependencies: vec![],
        body: CommandBody::SetCompanionSettings {
            base: Base::Absent,
            settings: CompanionSettings {
                tell: "Be brutal".into(),
                mode: CompanionMode::WhenAsked,
                web: false,
                active_reader: "editor".into(),
                colour: InkColour::Blue,
            },
        },
    };
    let bytes = crate::model::canonical::command(&c, &id(1), &id(2)).unwrap();
    assert_eq!(
        bytes.iter().map(|b| format!("{b:02x}")).collect::<String>(),
        include_str!("../../fixtures/companion-v1/settings.hex").trim()
    );
}
