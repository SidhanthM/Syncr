//! What `State::mark_effects_since` returns: which strokes, in what order, with what before and after.
//! Each effect becomes a row of the `mark_effects` table, so a change here is a change of stored bytes.
//!
//! The scripted run is pinned in `effects_golden.txt` (`SYNCR_BLESS=1 cargo test --locked effects`, then read its diff) and is also
//! compared, command by command, with the first implementation kept below as the reference.
use crate::model::reducer::{MarkEffect, State};
use crate::test_support::{base, brush};
use crate::*;
use std::path::Path;

fn id(n: u64) -> String {
    format!("{n:026}")
}
fn author() -> AuthorId {
    id(900).into()
}
fn request() -> CreateNoteRequest {
    CreateNoteRequest {
        operation_id: id(1).into(),
        note_id: id(2).into(),
        first_sheet_id: id(3).into(),
        title: "effects".into(),
        notebook: None,
        kind: NoteKind::Note,
    }
}
fn samples() -> Vec<u8> {
    encode_samples(SampleChannels {
        x: vec![0.0, 1.0],
        y: vec![0.0, 1.0],
        pressure: vec![0.5, 0.5],
        elapsed_ms: vec![0, 4],
        tilt: None,
        orientation: None,
    })
    .unwrap()
}
fn add(n: u64) -> MarkMutation {
    MarkMutation::AddStroke {
        mark_id: id(n).into(),
        sheet_id: id(3).into(),
        samples: samples(),
        brush: brush(),
    }
}
fn head_of(state: &State, n: u64) -> OperationId {
    let mark: MarkId = id(n).into();
    state
        .strokes
        .iter()
        .find(|s| s.id == mark)
        .unwrap()
        .head
        .operation_id
        .clone()
}
fn command(op: u64, deps: Vec<OperationId>, mutations: Vec<MarkMutation>) -> Command {
    Command {
        operation_id: id(op).into(),
        dependencies: deps,
        body: CommandBody::Marks { mutations },
    }
}
/// The first implementation: for every stroke, a search of the previous state.
fn reference(now: &State, previous: &State) -> Vec<MarkEffect> {
    now.strokes
        .iter()
        .filter_map(|after| {
            let before = previous.strokes.iter().find(|s| s.id == after.id);
            (before != Some(after)).then(|| MarkEffect {
                mark_id: after.id.clone(),
                before: before.cloned(),
                after: after.clone(),
            })
        })
        .collect()
}
fn json(effects: &[MarkEffect]) -> String {
    serde_json::to_string(effects).unwrap()
}
/// Applies `c` to a copy, as `submit` does; returns the new state and its effects.
fn step(state: &State, c: &Command) -> Option<(State, Vec<MarkEffect>)> {
    let mut candidate = state.clone();
    candidate.apply(c, &author()).ok()?;
    let effects = candidate.mark_effects_since(state);
    assert_eq!(
        json(&effects),
        json(&reference(&candidate, state)),
        "effects of {} differ from the reference",
        c.operation_id
    );
    Some((candidate, effects))
}
fn ids(effects: &[MarkEffect]) -> Vec<String> {
    effects.iter().map(|e| e.mark_id.to_string()).collect()
}

#[test]
fn effects_follow_the_order_of_the_strokes_not_of_the_mutations() {
    let mut state = State::new(&request());
    for (op, marks) in [(10, 11..=14), (11, 15..=18), (12, 19..=22)] {
        let c = command(op, vec![id(1).into()], marks.map(add).collect());
        let (next, effects) = step(&state, &c).unwrap();
        assert_eq!(effects.len(), 4);
        assert!(effects.iter().all(|e| e.before.is_none()));
        state = next;
    }
    // Strokes 11..=22 are twelve strokes in that order. Touch the 9th, 2nd and 5th (in that order), delete the 7th, add two.
    let (n9, n2, n5, n7) = (19, 12, 15, 17);
    let mut deps: Vec<OperationId> = vec![n9, n2, n5, n7]
        .into_iter()
        .map(|n| head_of(&state, n))
        .collect();
    deps.push(id(1).into());
    let flip = Affine {
        a: 1.0,
        b: 0.0,
        c: 0.0,
        d: -1.0,
        tx: 0.0,
        ty: 5.0,
    };
    let c = command(
        20,
        deps,
        vec![
            MarkMutation::TransformStroke {
                mark_id: id(n9).into(),
                base: base(&head_of(&state, n9)),
                transform: flip.clone(),
            },
            MarkMutation::TransformStroke {
                mark_id: id(n2).into(),
                base: base(&head_of(&state, n2)),
                transform: flip.clone(),
            },
            add(30),
            MarkMutation::TransformStroke {
                mark_id: id(n5).into(),
                base: base(&head_of(&state, n5)),
                transform: flip,
            },
            MarkMutation::DeleteStroke {
                mark_id: id(n7).into(),
                base: base(&head_of(&state, n7)),
            },
            add(31),
        ],
    );
    let before = state.clone();
    let (next, effects) = step(&state, &c).unwrap();
    assert_eq!(ids(&effects), [n2, n5, n7, n9, 30, 31].map(id));
    for e in &effects[..4] {
        let was = before.strokes.iter().find(|s| s.id == e.mark_id).unwrap();
        assert_eq!(e.before.as_ref(), Some(was));
        assert_eq!(e.after.head.operation_id, id(20).into());
    }
    assert!(effects[2].after.tombstone && !effects[2].before.as_ref().unwrap().tombstone);
    assert!(effects[4].before.is_none() && effects[5].before.is_none());
    assert_eq!(next.strokes.len(), 14);
}

#[test]
fn a_command_that_touches_no_stroke_has_no_effects() {
    let mut state = State::new(&request());
    let (next, _) = step(
        &state,
        &command(10, vec![id(1).into()], (11..=13).map(add).collect()),
    )
    .unwrap();
    state = next;
    let rename = Command {
        operation_id: id(11).into(),
        dependencies: vec![state.metadata_head.operation_id.clone()],
        body: CommandBody::RenameNote {
            title: "other".into(),
            base: base(&state.metadata_head.operation_id),
        },
    };
    assert!(step(&state, &rename).unwrap().1.is_empty());
    let page = command(
        12,
        vec![id(1).into()],
        vec![MarkMutation::AddPage {
            sheet_id: id(40).into(),
            after: None,
            width: 1600.0,
            height: 2263.0,
        }],
    );
    assert!(step(&state, &page).unwrap().1.is_empty());
}

/// A scripted run of every kind of stroke command, undo and redo included.
fn scripted() -> String {
    let mut state = State::new(&request());
    let mut seed = 0x2545_f491_4f6c_dd1du64;
    let mut next = move |n: usize| {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        (seed % n as u64) as usize
    };
    let (mut op, mut mark) = (100u64, 1000u64);
    let mut out = String::new();
    let flip = |k: usize| Affine {
        a: 1.0,
        b: 0.0,
        c: 0.0,
        d: 1.0,
        tx: k as f64,
        ty: 2.0 * k as f64,
    };
    for _ in 0..400 {
        op += 1;
        let alive = state.strokes.len();
        let pick =
            |state: &State, next: &mut dyn FnMut(usize) -> usize, count: usize| -> Vec<u64> {
                let mut chosen: Vec<u64> = vec![];
                for _ in 0..count {
                    if alive == 0 {
                        break;
                    }
                    let n: u64 = state.strokes[next(alive)].id.to_string().parse().unwrap();
                    if !chosen.contains(&n) {
                        chosen.push(n);
                    }
                }
                chosen
            };
        let which = next(10);
        let c = match which {
            0..=2 => {
                let count = 1 + next(3);
                let marks: Vec<_> = (0..count)
                    .map(|_| {
                        mark += 1;
                        add(mark)
                    })
                    .collect();
                command(op, vec![id(1).into()], marks)
            }
            3..=6 => {
                let count = 1 + next(3);
                let chosen = pick(&state, &mut next, count);
                let deps = chosen.iter().map(|&n| head_of(&state, n)).collect();
                let mutations = chosen
                    .iter()
                    .map(|&n| {
                        let b = base(&head_of(&state, n));
                        let mark_id: MarkId = id(n).into();
                        match which {
                            3 => MarkMutation::TransformStroke {
                                mark_id,
                                base: b,
                                transform: flip(next(9)),
                            },
                            4 => MarkMutation::DeleteStroke { mark_id, base: b },
                            5 => MarkMutation::RestoreStroke { mark_id, base: b },
                            _ => MarkMutation::RestyleStroke {
                                mark_id,
                                base: b,
                                brush: Brush::plain(
                                    BrushFamily::Pen,
                                    BrushSize::Large,
                                    InkColour::Red,
                                ),
                            },
                        }
                    })
                    .collect();
                command(op, deps, mutations)
            }
            7 | 8 => {
                let s = state.snapshot(
                    &author(),
                    EventCursor {
                        stream_id: id(5).into(),
                        sequence: 0,
                    },
                    0.0,
                );
                let redo = which == 8;
                let (target, deps) = if redo {
                    (s.redo_target, s.redo_dependencies)
                } else {
                    (s.undo_target, s.undo_dependencies)
                };
                let Some(target_operation_id) = target else {
                    continue;
                };
                Command {
                    operation_id: id(op).into(),
                    dependencies: deps,
                    body: if redo {
                        CommandBody::Redo {
                            target_operation_id,
                        }
                    } else {
                        CommandBody::Undo {
                            target_operation_id,
                        }
                    },
                }
            }
            _ => Command {
                operation_id: id(op).into(),
                dependencies: vec![state.metadata_head.operation_id.clone()],
                body: CommandBody::RenameNote {
                    title: format!("t{op}"),
                    base: base(&state.metadata_head.operation_id),
                },
            },
        };
        let Some((after, effects)) = step(&state, &c) else {
            out.push_str(&format!("{} refused\n", id(op)));
            continue;
        };
        state = after;
        if effects.is_empty() {
            out.push_str(&format!("{} none\n", id(op)));
        } else {
            out.push_str(&format!("{} {}\n", id(op), json(&effects)));
        }
    }
    out
}

#[test]
fn the_scripted_run_keeps_its_effects() {
    let got = scripted();
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/model/effects_golden.txt");
    if std::env::var_os("SYNCR_BLESS").is_some_and(|v| v == "1") {
        std::fs::write(&path, got).unwrap();
        return;
    }
    let want = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    if want != got {
        let (w, g): (Vec<_>, Vec<_>) = (want.lines().collect(), got.lines().collect());
        let first = (0..w.len().max(g.len()))
            .find(|&i| w.get(i) != g.get(i))
            .unwrap_or(0);
        panic!(
            "effects moved; first at line {}:\n  was: {}\n  is:  {}",
            first + 1,
            w.get(first).unwrap_or(&"(none)"),
            g.get(first).unwrap_or(&"(none)")
        );
    }
}
