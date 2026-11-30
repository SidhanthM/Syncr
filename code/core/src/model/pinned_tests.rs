//! Every ID-bearing thing the core writes, pinned as bytes (core-rust-v2 step A): the projection, each operation's
//! canonical bytes, payload and receipt, the other SQLite rows with the column types, a delta, the live ink frames, the
//! commit chunks and a kept stroke's file. The fixtures prove old data reads; this proves what is written has not moved.
//!
//! The table is `pinned.txt`. It changes only with an intended change of what is stored or sent:
//! `SYNCR_BLESS=1 cargo test --locked pinned`, then read its diff.
//!
//! IDs are built by [`id`], whose type is whatever the place it is put in takes, so this file does not name the ID types.
use crate::{library::sync::sha256_hex, model::canonical, test_support::hex, *};
use rusqlite::{Connection, OpenFlags, types::Value};
use std::{fmt::Write as _, path::Path};

fn id<T: From<String>>(n: u32) -> T {
    T::from(format!("{n:026}"))
}

/// The installation's author, put in the library before it is first opened.
const AUTHOR: u32 = 900;
/// The note, its first sheet, and the creation operation.
const NOTE: u32 = 2;
const SHEET: u32 = 3;
const CREATION: u32 = 1;

fn command(operation: u32, deps: &[u32], body: CommandBody) -> Command {
    Command {
        operation_id: id(operation),
        dependencies: deps.iter().map(|d| id(*d)).collect(),
        body,
    }
}

fn at(operation: u32) -> Base {
    Base::Operation {
        operation_id: id(operation),
    }
}

fn marks(operation: u32, deps: &[u32], mutations: Vec<MarkMutation>) -> Command {
    command(operation, deps, CommandBody::Marks { mutations })
}

fn companion(operation: u32, deps: &[u32], items: Vec<(u32, Base, CompanionBody)>) -> Command {
    command(
        operation,
        deps,
        CommandBody::CompanionMarks {
            mutations: items
                .into_iter()
                .map(|(item, base, body)| CompanionMutation {
                    id: id(item),
                    base,
                    tombstone: false,
                    body,
                })
                .collect(),
        },
    )
}

fn images(operation: u32, deps: &[u32], mutations: Vec<ImageMutation>) -> Command {
    command(operation, deps, CommandBody::ImageMarks { mutations })
}

fn samples() -> Vec<u8> {
    encode_samples(SampleChannels {
        x: vec![10.0, 20.5],
        y: vec![30.0, -0.0],
        pressure: vec![0.25, 1.0],
        elapsed_ms: vec![0, 8],
        tilt: None,
        orientation: None,
    })
    .unwrap()
}

fn plain() -> Brush {
    Brush::plain(BrushFamily::Pen, BrushSize::Medium, InkColour::Ink)
}

fn extended() -> Brush {
    Brush {
        look: Some(PenLook::Ballpoint),
        custom_ink: Some(Oklch {
            l: 0.5,
            c: 0.1,
            h: 200.0,
        }),
        feel: Some(PenFeel {
            pressure: 40,
            smoothing: 60,
            taper: false,
        }),
        ..plain()
    }
}

const MATRIX: Affine = Affine {
    a: 1.0,
    b: 0.25,
    c: -0.25,
    d: 1.0,
    tx: 12.5,
    ty: -0.0,
};

fn text(operation: u32, mark: u32, role: TextRole, content: &str) -> Command {
    marks(
        operation,
        &[CREATION],
        vec![MarkMutation::AddText {
            mark_id: id(mark),
            sheet_id: id(SHEET),
            role,
            origin_x: 100.0,
            origin_y: 200.0,
            width: 800.0,
            text: content.into(),
            style: TextStyle {
                size: BrushSize::Medium,
                colour: InkColour::Ink,
            },
        }],
    )
}

fn splice(operation: u32, mark: u32, base: u32, insert: &str) -> Command {
    marks(
        operation,
        &[base],
        vec![MarkMutation::SpliceText {
            mark_id: id(mark),
            base: at(base),
            offset: 0,
            delete: 0,
            insert: insert.into(),
        }],
    )
}

/// Strokes, text, pages, companion items and pictures, one command at a time. The text block `SHEET` is spelled as the
/// first sheet is, on purpose: both are keys of one map in the author's history.
fn user_commands() -> Vec<Command> {
    use MarkMutation as M;
    let add = |mark, brush| M::AddStroke {
        mark_id: id(mark),
        sheet_id: id(SHEET),
        samples: samples(),
        brush,
    };
    let anchor_text = CompanionBody::Anchor {
        target: AnchorTarget::Text {
            block_id: id(20),
            start: 0,
            end: 2,
            detached: false,
        },
    };
    let anchor_canvas = CompanionBody::Anchor {
        target: AnchorTarget::Canvas {
            sheet_id: id(SHEET),
            x: 1.0,
            y: 2.0,
            width: 30.0,
            height: 40.0,
        },
    };
    vec![
        marks(101, &[CREATION], vec![add(10, plain()), add(11, extended())]),
        marks(
            102,
            &[101],
            vec![M::TransformStroke {
                mark_id: id(10),
                base: at(101),
                transform: MATRIX,
            }],
        ),
        marks(
            103,
            &[101],
            vec![M::RestyleStroke {
                mark_id: id(11),
                base: at(101),
                brush: plain(),
            }],
        ),
        marks(
            104,
            &[102],
            vec![M::DeleteStroke {
                mark_id: id(10),
                base: at(102),
            }],
        ),
        marks(
            105,
            &[104],
            vec![M::RestoreStroke {
                mark_id: id(10),
                base: at(104),
            }],
        ),
        text(106, SHEET, TextRole::Free, "spelled as the sheet"),
        text(107, 20, TextRole::Document, "second"),
        splice(108, 20, 107, "x"),
        marks(
            109,
            &[108],
            vec![M::SetTextWidth {
                mark_id: id(20),
                base: at(108),
                width: 640.0,
            }],
        ),
        marks(
            110,
            &[109],
            vec![M::DeleteText {
                mark_id: id(20),
                base: at(109),
            }],
        ),
        marks(
            111,
            &[110],
            vec![M::RestoreText {
                mark_id: id(20),
                base: at(110),
            }],
        ),
        marks(
            112,
            &[111],
            vec![M::TransformText {
                mark_id: id(20),
                base: at(111),
                transform: MATRIX,
            }],
        ),
        marks(
            113,
            &[112],
            vec![M::RestyleText {
                mark_id: id(20),
                base: at(112),
                style: TextStyle {
                    size: BrushSize::Large,
                    colour: InkColour::Red,
                },
            }],
        ),
        // The first page command: the sheet's history key, so far the text block's, now holds this operation.
        marks(
            114,
            &[CREATION],
            vec![M::ResizePage {
                sheet_id: id(SHEET),
                base: at(CREATION),
                width: 1600.0,
                height: 2000.0,
            }],
        ),
        marks(
            115,
            &[CREATION],
            vec![M::AddPage {
                sheet_id: id(30),
                after: Some(id(SHEET)),
                width: 1600.0,
                height: 1000.0,
            }],
        ),
        marks(
            116,
            &[115],
            vec![M::AddPage {
                sheet_id: id(31),
                after: Some(id(30)),
                width: 1000.0,
                height: 1600.0,
            }],
        ),
        marks(
            117,
            &[115],
            vec![M::MovePage {
                sheet_id: id(30),
                base: at(115),
                after: None,
            }],
        ),
        marks(
            118,
            &[117],
            vec![M::DeletePage {
                sheet_id: id(30),
                base: at(117),
            }],
        ),
        marks(
            119,
            &[118],
            vec![M::RestorePage {
                sheet_id: id(30),
                base: at(118),
            }],
        ),
        companion(
            120,
            &[113, CREATION],
            vec![
                (40, Base::Absent, anchor_text),
                (41, Base::Absent, anchor_canvas),
            ],
        ),
        companion(
            121,
            &[120],
            vec![
                (
                    42,
                    Base::Absent,
                    CompanionBody::MarginNote {
                        anchor_id: id(40),
                        kind: MarginKind::Question,
                        text: "Why?".into(),
                        reader: "Editor".into(),
                        state: MarginState::Open,
                        sources: vec![CompanionSource {
                            title: "A source".into(),
                            url: "https://example.org/a".into(),
                        }],
                    },
                ),
                (
                    43,
                    Base::Absent,
                    CompanionBody::Picture {
                        anchor_id: id(41),
                        title: "Picture".into(),
                        svg: filter_picture(
                            "<svg viewBox=\"0 0 320 200\"><g data-step=\"1\" data-caption=\"One\"><line x1=\"10\" y1=\"20\" x2=\"100\" y2=\"20\" stroke=\"var(--ink)\"/><text x=\"10\" y=\"40\">Label</text></g></svg>"
                                .into(),
                        )
                        .unwrap(),
                    },
                ),
                (
                    44,
                    Base::Absent,
                    CompanionBody::Drawing {
                        anchor_id: id(41),
                        title: "Flow".into(),
                        width: 500.0,
                        height: 300.0,
                        steps: vec![CompanionDrawingStep {
                            caption: "Connect".into(),
                            primitives: vec![DrawingPrimitive::Arrow {
                                from: DrawingPoint { x: 10.0, y: 20.0 },
                                to: DrawingPoint { x: 100.0, y: 20.0 },
                            }],
                        }],
                    },
                ),
            ],
        ),
        companion(
            122,
            &[121],
            vec![(
                45,
                Base::Absent,
                CompanionBody::ThreadMessage {
                    margin_id: id(42),
                    order: 0,
                    who: MessageWho::You,
                    text: "Reply".into(),
                    sources: vec![],
                },
            )],
        ),
        // Typing before the anchor moves it, so this text edit's inverse carries the anchor's old place.
        splice(123, 20, 113, "y"),
        command(
            124,
            &[CREATION],
            CommandBody::SetCompanionSettings {
                settings: CompanionSettings {
                    tell: "Be brief".into(),
                    mode: CompanionMode::WhenAsked,
                    web: false,
                    active_reader: "Editor".into(),
                    colour: InkColour::Blue,
                },
                base: at(CREATION),
            },
        ),
        images(
            125,
            &[CREATION, 120],
            vec![
                ImageMutation::Add {
                    image_id: id(50),
                    bytes: crate::test_support::png(),
                    media_type: ImageMediaType::Png,
                    pixel_width: 1,
                    pixel_height: 1,
                    placement: ImagePlacement::Canvas {
                        sheet_id: id(SHEET),
                        x: 10.0,
                        y: 20.0,
                        width: 100.0,
                        height: 100.0,
                    },
                },
                ImageMutation::Add {
                    image_id: id(51),
                    bytes: crate::test_support::png(),
                    media_type: ImageMediaType::Png,
                    pixel_width: 1,
                    pixel_height: 1,
                    placement: ImagePlacement::Text {
                        anchor_id: id(40),
                        width: 200.0,
                        height: 100.0,
                    },
                },
            ],
        ),
        images(
            126,
            &[125, CREATION],
            vec![ImageMutation::Move {
                image_id: id(50),
                base: at(125),
                placement: ImagePlacement::Canvas {
                    sheet_id: id(SHEET),
                    x: 50.0,
                    y: 60.0,
                    width: 100.0,
                    height: 100.0,
                },
            }],
        ),
        images(
            127,
            &[126],
            vec![ImageMutation::Delete {
                image_id: id(50),
                base: at(126),
            }],
        ),
        images(
            128,
            &[127],
            vec![ImageMutation::Restore {
                image_id: id(50),
                base: at(127),
            }],
        ),
    ]
}

/// The metadata and style commands: none of them goes on an undo stack.
fn settings_commands() -> Vec<Command> {
    let style = |operation, sheet: Option<u32>| {
        command(
            operation,
            &[CREATION],
            CommandBody::SetPageStyle {
                sheet_id: sheet.map(id),
                template: PagePattern::Dots,
                paper: Some(Rgba {
                    r: 1,
                    g: 2,
                    b: 3,
                    a: 4,
                }),
                pattern_colour: None,
                spacing: Some(40.0),
                base: at(CREATION),
            },
        )
    };
    vec![
        command(
            140,
            &[CREATION],
            CommandBody::RenameNote {
                title: "Renamed".into(),
                base: at(CREATION),
            },
        ),
        command(
            141,
            &[140],
            CommandBody::SetNotebook {
                notebook: None,
                base: at(140),
            },
        ),
        command(
            142,
            &[141],
            CommandBody::SetArchived {
                archived: true,
                base: at(141),
            },
        ),
        style(143, None),
        style(144, Some(SHEET)),
    ]
}

/// Undoes (or redoes) the author's top action with exactly what the snapshot offers.
fn history(note: &Note, operation: u32, redo: bool) -> CoreResult<Receipt> {
    let s = note.snapshot().unwrap();
    let (target, dependencies) = if redo {
        (s.redo_target, s.redo_dependencies)
    } else {
        (s.undo_target, s.undo_dependencies)
    };
    let target_operation_id = target.unwrap();
    note.submit(Command {
        operation_id: id(operation),
        dependencies,
        body: if redo {
            CommandBody::Redo {
                target_operation_id,
            }
        } else {
            CommandBody::Undo {
                target_operation_id,
            }
        },
    })
}

fn request(operation: u32, note: u32, sheet: u32, kind: NoteKind) -> CreateNoteRequest {
    CreateNoteRequest {
        operation_id: id(operation),
        note_id: id(note),
        first_sheet_id: id(sheet),
        title: "Pinned".into(),
        notebook: Some("Shelf".into()),
        kind,
    }
}

fn cell(value: Value) -> String {
    match value {
        Value::Null => "null".into(),
        Value::Integer(v) => format!("integer:{v}"),
        Value::Real(v) => format!("real:{v:?}"),
        Value::Text(v) => format!("text:{v}"),
        Value::Blob(v) => format!("blob:{}", hex(&v)),
    }
}

/// Every row of `query`, each column with the type SQLite holds it as.
fn rows(out: &mut String, db: &Connection, name: &str, query: &str) {
    let mut statement = db.prepare(query).unwrap();
    let columns: Vec<String> = statement.column_names().map(String::from).collect();
    let mut found = statement.query([]).unwrap();
    while let Some(row) = found.next().unwrap() {
        let cells: Vec<String> = columns
            .iter()
            .enumerate()
            .map(|(i, c)| format!("{c}={}", cell(row.get(i).unwrap())))
            .collect();
        writeln!(out, "{name}\t{}", cells.join("\t")).unwrap();
    }
}

/// Closes `note` after an export, which stores the current projection in the file: a close alone leaves it up to 63 commits behind
/// the log (`note::SAVE_EVERY`), and these pins are the bytes of the current projection.
fn close_with_current_projection(note: &Note) {
    let copies = tempfile::tempdir().unwrap();
    note.export_copy(copies.path().join("current.syncr").to_str().unwrap().into())
        .unwrap();
    note.close_note().unwrap();
}

fn note_rows(out: &mut String, label: &str, path: &Path) {
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    rows(
        out,
        &db,
        &format!("{label}.document"),
        "SELECT state FROM document",
    );
    // The stream of a receipt's cursor is new on every open, and the commit time is the wall clock.
    let mut statement = db
        .prepare("SELECT receipt FROM operations ORDER BY local_sequence")
        .unwrap();
    let receipts: Vec<String> = statement
        .query_map([], |r| r.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    rows(
        out,
        &db,
        &format!("{label}.operation"),
        "SELECT id, local_sequence, note_id, author_id, payload_version, canonical, payload FROM operations ORDER BY local_sequence",
    );
    for receipt in receipts {
        let value: serde_json::Value = serde_json::from_str(&receipt).unwrap();
        let stream = value["cursor"]["stream_id"].as_str().unwrap();
        writeln!(
            out,
            "{label}.receipt\t{}",
            receipt.replace(stream, "STREAM")
        )
        .unwrap();
    }
    for (table, query) in [
        (
            "samples",
            "SELECT mark_id, bytes FROM samples ORDER BY mark_id",
        ),
        (
            "images",
            "SELECT image_id, bytes FROM images ORDER BY image_id",
        ),
        (
            "mark_effects",
            "SELECT operation_id, effects FROM mark_effects ORDER BY operation_id",
        ),
        (
            "text_effects",
            "SELECT operation_id, effects FROM text_effects ORDER BY operation_id",
        ),
    ] {
        let present: bool = db
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
                [table],
                |r| r.get(0),
            )
            .unwrap();
        if present {
            rows(out, &db, &format!("{label}.{table}"), query);
        }
    }
}

/// A library holding one note taken through every command, one canvas and one purged note.
fn library_bytes(out: &mut String) {
    let root = tempfile::tempdir().unwrap();
    let author: String = id(AUTHOR);
    Connection::open(root.path().join("library.sqlite3"))
        .unwrap()
        .execute_batch(&format!(
            "CREATE TABLE installation(key TEXT PRIMARY KEY, value TEXT NOT NULL);
             INSERT INTO installation VALUES ('author_id', '{author}');"
        ))
        .unwrap();
    let lib = open_library(root.path().to_str().unwrap().into()).unwrap();
    lib.create_note(request(CREATION, NOTE, SHEET, NoteKind::Note))
        .unwrap();
    let note = lib.open_note(id(NOTE)).unwrap();
    for c in user_commands() {
        let name = format!("{:?}", c.operation_id);
        note.submit(c).unwrap_or_else(|e| panic!("{name}: {e}"));
    }
    // AddPage refuses a sheet spelled as a stroke is.
    let taken = marks(
        190,
        &[CREATION],
        vec![MarkMutation::AddPage {
            sheet_id: id(10),
            after: None,
            width: 1600.0,
            height: 1000.0,
        }],
    );
    assert!(matches!(
        note.submit(taken),
        Err(CoreError::IdCollision { .. })
    ));
    // The companion's own history: a picture marked seen (no undo step) and a note of its own (one).
    note.submit_agent(images(
        129,
        &[125],
        vec![ImageMutation::MarkSeen {
            image_id: id(51),
            base: at(125),
        }],
    ))
    .unwrap();
    note.submit_agent(companion(
        130,
        &[120],
        vec![(
            46,
            Base::Absent,
            CompanionBody::MarginNote {
                anchor_id: id(41),
                kind: MarginKind::Flag,
                text: "From the companion".into(),
                reader: "Editor".into(),
                state: MarginState::Pinned,
                sources: vec![],
            },
        )],
    ))
    .unwrap();
    for c in settings_commands() {
        let name = format!("{:?}", c.operation_id);
        note.submit(c).unwrap_or_else(|e| panic!("{name}: {e}"));
    }
    // Pictures back, one redone, then down through the companion items, the pages and the text to the block spelled as
    // the sheet.
    let mut operation = 200;
    let mut step = |redo: bool| {
        operation += 1;
        history(&note, operation, redo)
    };
    step(false).unwrap();
    step(false).unwrap();
    step(true).unwrap();
    while note.snapshot().unwrap().undo_target != Some(id(106)) {
        step(false).unwrap();
    }
    // The page undo wrote the one history key the block and the sheet share, so the block's own head is no longer
    // what its history expects.
    assert!(matches!(step(false), Err(CoreError::StaleBase { .. })));

    // A delta is only written when smaller than the note file, so the file is brought up to date first.
    note.close_note().unwrap();
    let note = lib.open_note(id(NOTE)).unwrap();
    let delta = root.path().join("delta.bin");
    let receipt = note
        .export_delta(
            vec![AuthorHead {
                author_id: lib.author_id(),
                newest_id: id(CREATION),
            }],
            delta.to_str().unwrap().into(),
        )
        .unwrap();
    assert!(receipt.anchored);
    let bytes = std::fs::read(&delta).unwrap();
    writeln!(
        out,
        "delta\toperations={} bytes={} sha256={}",
        receipt.operations,
        bytes.len(),
        sha256_hex(&bytes)
    )
    .unwrap();
    close_with_current_projection(&note);
    note_rows(
        out,
        "note",
        &root.path().join(format!("{}.snote", id::<String>(NOTE))),
    );

    // A canvas: its own creation tag and its own two commands.
    lib.create_note(request(60, 61, 62, NoteKind::Canvas))
        .unwrap();
    let canvas = lib.open_note(id(61)).unwrap();
    canvas
        .submit(command(
            150,
            &[60],
            CommandBody::SetCanvasBackground {
                pattern: PagePattern::Grid,
                pattern_colour: None,
                spacing: Some(82.6),
                paper: None,
                base: at(60),
            },
        ))
        .unwrap();
    canvas
        .submit(command(
            151,
            &[60],
            CommandBody::SetWaypoints {
                waypoints: vec![Waypoint {
                    name: "Start".into(),
                    cx: 1.0,
                    cy: -2.0,
                    zoom: 1.5,
                }],
                base: at(60),
            },
        ))
        .unwrap();
    close_with_current_projection(&canvas);
    note_rows(
        out,
        "canvas",
        &root.path().join(format!("{}.scanvas", id::<String>(61))),
    );

    // AddPage does not refuse a sheet spelled as a text block is: it looks at sheets and strokes only.
    lib.create_note(request(70, 71, 72, NoteKind::Note))
        .unwrap();
    let third = lib.open_note(id(71)).unwrap();
    third
        .submit(marks(
            160,
            &[70],
            vec![MarkMutation::AddText {
                mark_id: id(73),
                sheet_id: id(72),
                role: TextRole::Free,
                origin_x: 0.0,
                origin_y: 0.0,
                width: 100.0,
                text: "t".into(),
                style: TextStyle {
                    size: BrushSize::Small,
                    colour: InkColour::Ink,
                },
            }],
        ))
        .unwrap();
    third
        .submit(marks(
            161,
            &[],
            vec![MarkMutation::AddPage {
                sheet_id: id(73),
                after: None,
                width: 1600.0,
                height: 1000.0,
            }],
        ))
        .unwrap();
    third.close_note().unwrap();
    drop(third);
    lib.delete_note(id(71)).unwrap();
    lib.purge_note(id(71)).unwrap();
    drop((note, canvas, lib));
    let db = Connection::open(root.path().join("library.sqlite3")).unwrap();
    for (table, query) in [
        ("installation", "SELECT key, value FROM installation"),
        (
            "notes",
            "SELECT id, title, local_sequence FROM notes ORDER BY id",
        ),
        (
            "purged",
            "SELECT note_id, creation_operation_id FROM purged ORDER BY note_id",
        ),
    ] {
        rows(out, &db, &format!("library.{table}"), query);
    }
}

/// What can no longer be submitted but is still in old logs, and a base only a sequencer would make.
fn unsubmitted_bytes(out: &mut String) {
    let root = tempfile::tempdir().unwrap();
    let lib = open_library(root.path().to_str().unwrap().into()).unwrap();
    let request = request(CREATION, NOTE, SHEET, NoteKind::Note);
    for (name, body) in [
        (
            "add_sheet",
            CommandBody::AddSheet {
                sheet_id: id(80),
                base: at(CREATION),
            },
        ),
        (
            "reorder_sheets",
            CommandBody::ReorderSheets {
                sheet_ids: vec![id(80), id(SHEET)],
                base: at(CREATION),
            },
        ),
        (
            "confirmed_base",
            CommandBody::RenameNote {
                title: "Confirmed".into(),
                base: Base::Confirmed { revision: 7 },
            },
        ),
    ] {
        let c = command(81, &[5, 4, 4], body);
        // The note and author IDs come from typed sources; the author here is this installation's.
        let author = lib.author_id();
        let mut bytes = hex(&canonical::command(&c, &request.note_id, &author).unwrap());
        let spelled = hex(author.to_string().as_bytes());
        bytes = bytes.replace(&spelled, "<author>");
        writeln!(
            out,
            "{name}\tcanonical={bytes}\tpayload={}",
            serde_json::to_string(&c).unwrap()
        )
        .unwrap();
    }
}

/// The three IDs of a stroke as the live path and the outbox write them, each different so a swap would show.
fn ink_bytes(out: &mut String) {
    let stroke = InkStroke::new(
        id(NOTE),
        id(SHEET),
        id(10),
        plain(),
        CoordinateSpace::Canvas,
        4,
        7,
        false,
        false,
    );
    let ink = InkOut::new();
    ink.welcomed();
    assert!(ink.begin(stroke.clone(), 0, 1_000));
    let mut batch = Vec::new();
    batch.extend_from_slice(&0u32.to_le_bytes());
    batch.extend_from_slice(&2u16.to_le_bytes());
    batch.push(0);
    for v in [10.0f32, 20.5, 30.0, -0.0, 0.25, 1.0] {
        batch.extend_from_slice(&v.to_le_bytes());
    }
    for v in [0u32, 8] {
        batch.extend_from_slice(&v.to_le_bytes());
    }
    assert!(ink.samples(stroke.clone(), batch, 1, 1_008, true, true));
    assert!(ink.end(stroke.clone(), 2, 2, 1_016));
    assert!(ink.hover(7, id(NOTE), id(SHEET), 3, 1.5, -2.0, 1_024));
    let commit = stroke.finish().unwrap().commit.unwrap();
    ink.commit(commit.clone()).unwrap();
    while let Some(send) = ink.pop() {
        writeln!(out, "ink_out\t{}", hex(&send.bytes)).unwrap();
    }
    let frame = PreviewFrame {
        epoch: 7,
        note_id: id(NOTE),
        sheet_id: id(SHEET),
        stroke_id: Some(id(10)),
        sequence: 9,
        sent_ms: 2_000,
        body: PreviewBody::Cancel,
    };
    writeln!(
        out,
        "preview\t{}",
        hex(&encode_preview_frame(frame).unwrap())
    )
    .unwrap();
    for chunk in encode_stroke_commit(commit.clone()).unwrap() {
        writeln!(out, "chunk\t{}", hex(&chunk)).unwrap();
    }
    let dir = tempfile::tempdir().unwrap();
    let outbox = StrokeOutbox::open(dir.path().to_str().unwrap().into()).unwrap();
    outbox
        .keep(KeptStroke {
            commit,
            rev: 4,
            vp: Some(vec![1.0, 2.0, 1.5, 0.0]),
        })
        .unwrap();
    assert_eq!(outbox.persist().written, 1);
    for entry in std::fs::read_dir(dir.path()).unwrap() {
        let path = entry.unwrap().path();
        if path.is_file() {
            writeln!(
                out,
                "outbox\t{}\t{}",
                path.file_name().unwrap().to_str().unwrap(),
                hex(&std::fs::read(&path).unwrap())
            )
            .unwrap();
        }
    }
}

#[test]
fn pinned_bytes_of_everything_that_carries_an_id() {
    let mut got = String::new();
    library_bytes(&mut got);
    unsubmitted_bytes(&mut got);
    ink_bytes(&mut got);
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/model/pinned.txt");
    if std::env::var_os("SYNCR_BLESS").is_some_and(|v| v == "1") {
        std::fs::write(&path, got).unwrap();
        return;
    }
    let want = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    if want == got {
        return;
    }
    let (want, got): (Vec<_>, Vec<_>) = (want.lines().collect(), got.lines().collect());
    let first = (0..want.len().max(got.len()))
        .find(|&i| want.get(i) != got.get(i))
        .unwrap_or(0);
    panic!(
        "pinned bytes moved ({} lines recorded, {} now); first at line {}:\n  was: {}\n  is:  {}",
        want.len(),
        got.len(),
        first + 1,
        want.get(first).unwrap_or(&"(none)"),
        got.get(first).unwrap_or(&"(none)")
    );
}
