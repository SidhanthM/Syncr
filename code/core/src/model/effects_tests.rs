//! The `mark_effects` rows a commit writes: which strokes, in what order, with what before and after. They are stored
//! bytes, read here from the note's file after each command has gone through `Note`.
//!
//! The scripted run is pinned in `effects_golden.txt` (`SYNCR_BLESS=1 cargo test --locked effects`, then read its diff).
use crate::{
    model::reducer::MarkEffect,
    test_support::{
        base, id,
        ink::{add_stroke, blob},
        path,
    },
    *,
};
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use std::{path::Path, sync::Arc};

/// The installation's author, put in the library before it is first opened: the effects name it.
const AUTHOR: u32 = 900;

struct Run {
    note: Arc<Note>,
    /// A second connection to the note's file, to read the rows commits write.
    file: Connection,
    _lib: Arc<SyncrLibrary>,
    _root: tempfile::TempDir,
}

/// A note with fixed IDs: operation 1 creates note 2 with first sheet 3.
fn new_run() -> Run {
    let root = tempfile::tempdir().unwrap();
    let author: String = id(AUTHOR);
    Connection::open(root.path().join("library.sqlite3"))
        .unwrap()
        .execute_batch(&format!(
            "CREATE TABLE installation(key TEXT PRIMARY KEY, value TEXT NOT NULL);
             INSERT INTO installation VALUES ('author_id', '{author}');"
        ))
        .unwrap();
    let lib = open_library(path(root.path())).unwrap();
    let request = CreateNoteRequest {
        operation_id: id(1),
        note_id: id(2),
        first_sheet_id: id(3),
        title: "effects".into(),
        notebook: None,
        kind: NoteKind::Note,
    };
    lib.create_note(request.clone()).unwrap();
    let note = lib.open_note(request.note_id.clone()).unwrap();
    let file = Connection::open_with_flags(
        crate::files::doc_file(root.path(), &request.note_id),
        OpenFlags::SQLITE_OPEN_READ_ONLY,
    )
    .unwrap();
    Run {
        note,
        file,
        _lib: lib,
        _root: root,
    }
}

impl Run {
    fn snapshot(&self) -> NoteSnapshot {
        self.note.snapshot().unwrap()
    }
    fn stroke(&self, n: u32) -> StrokeView {
        let mark: MarkId = id(n);
        self.snapshot()
            .strokes
            .into_iter()
            .find(|s| s.id == mark)
            .unwrap()
    }
    fn head_of(&self, n: u32) -> OperationId {
        self.stroke(n).head.operation_id
    }
    /// The stored effects row of operation `op`: None when it wrote none.
    fn row(&self, op: &OperationId) -> Option<String> {
        self.file
            .query_row(
                "SELECT effects FROM mark_effects WHERE operation_id=?1",
                [op],
                |r| r.get(0),
            )
            .optional()
            .unwrap()
    }
    /// Submits `c`, which must commit, and returns its effects.
    fn effects(&self, c: Command) -> Vec<MarkEffect> {
        let op = c.operation_id.clone();
        self.note.submit(c).unwrap();
        self.row(&op)
            .map(|row| store::parse(&row).unwrap())
            .unwrap_or_default()
    }
}

fn add(n: u32) -> MarkMutation {
    let line = blob(&[(0.0, 0.0, 0.5, 0), (1.0, 1.0, 0.5, 4)]);
    add_stroke(id(n), id(3), line)
}
fn command(op: u32, deps: Vec<OperationId>, mutations: Vec<MarkMutation>) -> Command {
    Command {
        operation_id: id(op),
        dependencies: deps,
        body: CommandBody::Marks { mutations },
    }
}
fn ids(effects: &[MarkEffect]) -> Vec<String> {
    effects.iter().map(|e| e.mark_id.to_string()).collect()
}

#[test]
fn effects_follow_the_order_of_the_strokes_not_of_the_mutations() {
    let run = new_run();
    for (op, marks) in [(10, 11..=14), (11, 15..=18), (12, 19..=22)] {
        let effects = run.effects(command(op, vec![id(1)], marks.map(add).collect()));
        assert_eq!(effects.len(), 4);
        assert!(effects.iter().all(|e| e.before.is_none()));
    }
    // Strokes 11..=22 are twelve strokes in that order. Touch the 9th, 2nd and 5th (in that order), delete the 7th, add two.
    let (n9, n2, n5, n7) = (19, 12, 15, 17);
    let mut deps: Vec<OperationId> = vec![n9, n2, n5, n7]
        .into_iter()
        .map(|n| run.head_of(n))
        .collect();
    deps.push(id(1));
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
                mark_id: id(n9),
                base: base(&run.head_of(n9)),
                transform: flip.clone(),
            },
            MarkMutation::TransformStroke {
                mark_id: id(n2),
                base: base(&run.head_of(n2)),
                transform: flip.clone(),
            },
            add(30),
            MarkMutation::TransformStroke {
                mark_id: id(n5),
                base: base(&run.head_of(n5)),
                transform: flip,
            },
            MarkMutation::DeleteStroke {
                mark_id: id(n7),
                base: base(&run.head_of(n7)),
            },
            add(31),
        ],
    );
    let before = run.snapshot().strokes;
    let effects = run.effects(c);
    assert_eq!(ids(&effects), [n2, n5, n7, n9, 30, 31].map(id::<String>));
    for e in &effects[..4] {
        let was = before.iter().find(|s| s.id == e.mark_id).unwrap();
        assert_eq!(e.before.as_ref(), Some(was));
        assert_eq!(e.after.head.operation_id, id(20));
    }
    assert!(effects[2].after.tombstone && !effects[2].before.as_ref().unwrap().tombstone);
    assert!(effects[4].before.is_none() && effects[5].before.is_none());
    assert_eq!(run.snapshot().strokes.len(), 14);
}

#[test]
fn a_command_that_touches_no_stroke_writes_no_effects() {
    let run = new_run();
    run.effects(command(10, vec![id(1)], (11..=13).map(add).collect()));
    let head = run.snapshot().metadata_head.operation_id;
    let rename = Command {
        operation_id: id(11),
        dependencies: vec![head.clone()],
        body: CommandBody::RenameNote {
            title: "other".into(),
            base: base(&head),
        },
    };
    assert!(run.effects(rename).is_empty());
    let page = command(
        12,
        vec![id(1)],
        vec![MarkMutation::AddPage {
            sheet_id: id(40),
            after: None,
            width: 1600.0,
            height: 2263.0,
        }],
    );
    assert!(run.effects(page).is_empty());
}

/// A scripted run of every kind of stroke command, undo and redo included.
fn scripted() -> String {
    let run = new_run();
    let mut seed = 0x2545_f491_4f6c_dd1du64;
    let mut next = move |n: usize| {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        (seed % n as u64) as usize
    };
    let (mut op, mut mark) = (100u32, 1000u32);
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
        let state = run.snapshot();
        let alive = state.strokes.len();
        let head_of = |n: u32| {
            let mark: MarkId = id(n);
            let stroke = state.strokes.iter().find(|s| s.id == mark).unwrap();
            stroke.head.operation_id.clone()
        };
        let pick = |next: &mut dyn FnMut(usize) -> usize, count: usize| -> Vec<u32> {
            let mut chosen: Vec<u32> = vec![];
            for _ in 0..count {
                if alive == 0 {
                    break;
                }
                let n: u32 = state.strokes[next(alive)].id.to_string().parse().unwrap();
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
                command(op, vec![id(1)], marks)
            }
            3..=6 => {
                let count = 1 + next(3);
                let chosen = pick(&mut next, count);
                let deps = chosen.iter().map(|&n| head_of(n)).collect();
                let mutations = chosen
                    .iter()
                    .map(|&n| {
                        let b = base(&run.head_of(n));
                        let mark_id: MarkId = id(n);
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
                let s = &state;
                let redo = which == 8;
                let (target, deps) = if redo {
                    (s.redo_target.clone(), s.redo_dependencies.clone())
                } else {
                    (s.undo_target.clone(), s.undo_dependencies.clone())
                };
                let Some(target_operation_id) = target else {
                    continue;
                };
                Command {
                    operation_id: id(op),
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
                operation_id: id(op),
                dependencies: vec![state.metadata_head.operation_id.clone()],
                body: CommandBody::RenameNote {
                    title: format!("t{op}"),
                    base: base(&state.metadata_head.operation_id),
                },
            },
        };
        let operation = c.operation_id.clone();
        let outcome = match run.note.submit(c) {
            Err(_) => "refused".into(),
            Ok(_) => run.row(&operation).unwrap_or_else(|| "none".into()),
        };
        out.push_str(&format!("{operation} {outcome}\n"));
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
