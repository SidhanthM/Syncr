//! Drawings from their lines to strokes, a stored record and back.
use super::{geometry::Rect, *};
use crate::{test_support::*, *};

/// A tree told in three stages.
const TREE: &str = "\
SAY Start at f(3).
T 500 40 28 f(3)
O 500 40 62 34
SAY It asks for f(2) and f(1).
L 468 72 330 160
L 532 72 670 160
T 320 200 28 f(2)
T 680 200 28 f(1)
SAY f(2) asks again.
C 300 240 280 260 250 290 240 320
L 340 240 400 320
T 230 360 28 f(1)
T 410 360 28 f(0)
";
/// A picture of a thing: no writing, one stage.
const KITE: &str = "\
SAY A kite on its string.
L 500 20 700 200 500 420 300 200 500 20
L 500 20 500 420
C 500 420 560 480 480 520 540 560 600 600 500 620 520 700
O 500 200 12 12
D 520 705
";
/// Marks on the first two of `written_marks`.
const MARKS: &str = "\
SAY The lower limit gives e^0.
AT 2
O 30 45 45 60
AT 1
L 0 100 60 100
SAY So it comes to e^3 - 1.
T 430 -60 34 e^0 = 1
";

fn request() -> SketchRequest {
    SketchRequest {
        seed: 7,
        anchor_id: id(1),
        column_x: 100.0,
        column_width: 1400.0,
        anchor_y: 600.0,
        obstacles: vec![],
        clusters: vec![],
    }
}
/// Handwriting at two places, tagged 1 and 2.
fn marking() -> SketchRequest {
    let cluster = |number: u32, x: f32| {
        let bounds = SketchRect {
            x,
            y: 900.0,
            width: 60.0,
            height: 90.0,
        };
        StrokeCluster {
            number,
            tag: bounds.clone(),
            bounds,
            strokes: vec![],
        }
    };
    SketchRequest {
        clusters: vec![cluster(1, 400.0), cluster(2, 700.5)],
        ..request()
    }
}
fn run(lines: &str, chunk: usize) -> Vec<SketchEvent> {
    run_with(request(), lines, chunk)
}
fn run_with(request: SketchRequest, lines: &str, chunk: usize) -> Vec<SketchEvent> {
    let sketcher = InkSketcher::new(request).unwrap();
    let mut events: Vec<_> = lines
        .as_bytes()
        .chunks(chunk)
        .flat_map(|c| sketcher.feed(c.to_vec()))
        .collect();
    events.extend(sketcher.finish());
    events
}
fn strokes(events: &[SketchEvent]) -> Vec<SketchStroke> {
    events
        .iter()
        .flat_map(|e| match e {
            SketchEvent::Drawn { strokes, .. } => strokes.clone(),
            _ => vec![],
        })
        .collect()
}
fn record(events: &[SketchEvent]) -> CompanionBody {
    match events.last() {
        Some(SketchEvent::Done { record }) => record.clone(),
        other => panic!("not done: {other:?}"),
    }
}
fn lines_of(record: &CompanionBody) -> &str {
    match record {
        CompanionBody::Sketch { lines, .. } => lines
            .strip_prefix(FINE_PEN)
            .expect("a new drawing is kept as the fine pen's"),
        other => panic!("{other:?}"),
    }
}
fn refusal(lines: &str) -> String {
    let events = run(lines, 1 << 20);
    match events.last() {
        Some(SketchEvent::Refused { reason }) => reason.clone(),
        other => panic!("accepted: {other:?}"),
    }
}
/// Strokes with their fresh IDs left out.
fn anonymous(strokes: Vec<SketchStroke>) -> Vec<SketchStroke> {
    let same = |s| SketchStroke {
        mark_id: id(0),
        ..s
    };
    strokes.into_iter().map(same).collect()
}

#[test]
fn a_drawing_gives_the_same_strokes_however_it_is_cut_and_its_record_draws_them_again() {
    for (request, lines) in [(request(), TREE), (request(), KITE), (marking(), MARKS)] {
        let whole = run_with(request.clone(), lines, 1 << 20);
        let drawn = anonymous(strokes(&whole));
        for chunk in [1, 7, 64] {
            let cut = run_with(request.clone(), lines, chunk);
            assert_eq!(anonymous(strokes(&cut)), drawn, "{chunk}");
            assert_eq!(record(&cut), record(&whole));
        }
        // With no last line break it is whole too.
        let open = run_with(request.clone(), lines.trim_end(), 64);
        assert_eq!(record(&open), record(&whole));

        let again = synth_at(&record(&whole), request.column_x, request.anchor_y);
        assert_eq!(anonymous(again.strokes), drawn);
        for (n, stroke) in drawn.iter().enumerate() {
            assert_eq!((stroke.index, stroke.piece), (n as u32, None));
            let samples = decode_samples(stroke.samples.clone()).unwrap();
            assert_eq!(samples.elapsed_ms[0], 0);
            let style = default_stroke_style(stroke.brush.clone());
            tessellate_stroke(stroke.samples.clone(), style, by(0.0, 0.0)).unwrap();
        }
        crate::companion::validate(&record(&whole)).unwrap();
    }
}

#[test]
fn each_line_is_drawn_where_it_stays_as_soon_as_it_ends() {
    let sketcher = InkSketcher::new(request()).unwrap();
    let (mut drawn, mut said, mut room) = (0, vec![], 0.0);
    for line in TREE.split_inclusive('\n') {
        // Nothing before its line break: a number may still grow.
        assert_eq!(sketcher.feed(line.trim_end().as_bytes().to_vec()), []);
        for event in sketcher.feed(b"\n".to_vec()) {
            match event {
                SketchEvent::Say { step, caption } => {
                    said.push(caption);
                    assert_eq!(step as usize, said.len());
                }
                SketchEvent::Drawn {
                    line: kept,
                    strokes,
                } => {
                    assert_eq!(kept, line.trim_end());
                    drawn += strokes.len();
                    for s in &strokes {
                        assert_eq!(s.step as usize, said.len());
                        let lowest = points(s).iter().map(|p| p[1]).fold(0.0, f32::max);
                        assert!(lowest <= room, "{line} {lowest} {room}");
                    }
                }
                SketchEvent::Room { bounds } => {
                    // From the page's corner, 40 under the text and in the middle of the column.
                    assert_eq!((bounds.x, bounds.y, bounds.width), (300.0, 640.0, 1000.0));
                    assert!(bounds.y + bounds.height > room && bounds.height % 120.0 == 0.0);
                    room = bounds.y + bounds.height;
                }
                other => panic!("{other:?}"),
            }
        }
    }
    let events = sketcher.finish();
    assert_eq!(said.len(), 3);
    assert!(matches!(events[..], [SketchEvent::Done { .. }]));
    let kept = synth_at(&record(&events), 100.0, 600.0);
    assert_eq!((kept.strokes.len(), kept.captions), (drawn, said));
    // Its bounds are what it takes up, no more.
    assert!((640.0..700.0).contains(&kept.bounds.y));
    assert!((1000.0..1040.0).contains(&(kept.bounds.y + kept.bounds.height)));
    // The same when it is over.
    assert_eq!(sketcher.feed(b"D 5 5\n".to_vec()), []);
    assert_eq!(sketcher.finish(), []);
}

#[test]
fn three_hands_draw_a_picture_and_one_draws_all_from_the_first_word_on() {
    let lanes = |events: &[SketchEvent]| -> Vec<(char, u32)> {
        let of = |e: &SketchEvent| match e {
            SketchEvent::Drawn { line, strokes } => {
                assert!(strokes.iter().all(|s| s.lane == strokes[0].lane));
                Some((line.chars().next().unwrap(), strokes[0].lane))
            }
            _ => None,
        };
        events.iter().filter_map(of).collect()
    };
    assert_eq!(
        lanes(&run(KITE, 64)),
        [('L', 0), ('L', 1), ('C', 2), ('O', 0), ('D', 1)]
    );
    let one = |events: &[SketchEvent]| lanes(events).iter().all(|(_, lane)| *lane == 0);
    assert!(one(&run(TREE, 64)));
    let labelled = format!("{KITE}T 300 300 28 kite\nL 340 300 400 260\nL 340 310 400 330\n");
    assert_eq!(
        lanes(&run(&labelled, 64))[4..],
        [('D', 1), ('T', 0), ('L', 0), ('L', 0)]
    );
    let marks = run_with(marking(), MARKS, 64);
    assert!(one(&marks));
    for (events, ink) in [(&marks, Some(ACCENT)), (&run(TREE, 64), None)] {
        for s in strokes(events) {
            assert_eq!((s.brush.size, s.brush.custom_ink), (BrushSize::Small, ink));
        }
    }
}

/// The flows sheet of the design, three drawings.
const SHEET: [&str; 3] = [
    include_str!("../../fixtures/flows/login.txt"),
    include_str!("../../fixtures/flows/a-tangle.txt"),
    include_str!("../../fixtures/flows/not-a-flow.txt"),
];

#[test]
fn the_sheet_is_drawn_with_one_fine_pen_even_straight_lines_and_one_quiet_grey() {
    for lines in SHEET {
        let events = run(lines, 64);
        let mut drawn = 0;
        for event in &events {
            let SketchEvent::Drawn { line, strokes } = event else {
                continue;
            };
            drawn += 1;
            let (soft, rest) = lines::soft(line);
            // Straight: an `L` line, or a `C` line that went on straight and has no curve.
            let straight = rest.starts_with('L');
            for s in strokes {
                assert_eq!(s.brush.size, BrushSize::Small, "{line}");
                assert_eq!(s.brush.custom_ink, soft.then_some(SOFT), "{line}");
                let look = straight.then_some(PenLook::Fineliner);
                assert_eq!(s.brush.look, look, "{line}");
            }
        }
        // Every line but the captions is drawn, and the grey stays in what is kept.
        let asked: Vec<&str> = lines.lines().filter(|l| !l.starts_with("SAY")).collect();
        let soft = |l: &&str| l.starts_with("SOFT ");
        let kept = record(&events);
        assert_eq!(drawn, asked.len());
        assert_eq!(
            lines_of(&kept).lines().filter(soft).count(),
            asked.iter().filter(|l| soft(l)).count()
        );
        // The record draws the same ink again.
        let again = synth_at(&kept, request().column_x, request().anchor_y);
        let looks =
            |all: &[SketchStroke]| (all.iter().map(|s| s.brush.clone())).collect::<Vec<_>>();
        assert_eq!(looks(&again.strokes), looks(&strokes(&events)));
    }
}

#[test]
fn a_drawing_kept_before_the_fine_pen_keeps_its_ink() {
    let mut body = record(&run(TREE, 64));
    let CompanionBody::Sketch { lines, .. } = &mut body else {
        panic!()
    };
    *lines = lines.strip_prefix(FINE_PEN).unwrap().to_owned() + "T 100 900 18 small\n";
    let strokes = synth_at(&body, 0.0, 0.0).strokes;
    let (small, rest) = strokes.split_last().unwrap();
    assert!(rest.iter().any(|s| s.brush.size == BrushSize::Medium));
    assert!(strokes.iter().all(|s| s.brush.look.is_none()));
    assert_eq!(small.brush.size, BrushSize::Small);
}

#[test]
fn prose_and_slips_cost_nothing_and_nothing_to_draw_is_refused() {
    let messy = format!("Here is the drawing:\n```\n{TREE}```\nHope it helps!");
    assert_eq!(record(&run(&messy, 64)), record(&run(TREE, 64)));
    for nothing in [
        "",
        "NONE",
        "SAY Only words.\n",
        "L 5 5\nO 1 2\nT 1 2 28",
        "\u{0}\u{0}",
    ] {
        assert!(refusal(nothing).contains("answer in words"), "{nothing}");
    }
    assert!(refusal(&"D 5 5\n".repeat(6000)).contains("longer"));
    assert!(refusal(&"L 0 0 1000 1000\n".repeat(200)).contains("too much"));
    // Once refused, it is over.
    let sketcher = InkSketcher::new(request()).unwrap();
    assert_eq!(sketcher.feed(vec![b' '; MAX_BYTES + 1]).len(), 1);
    assert_eq!(sketcher.feed(b"D 5 5\n".to_vec()), []);
    assert_eq!(sketcher.finish(), []);
    assert!(
        InkSketcher::new(SketchRequest {
            column_width: f32::NAN,
            ..request()
        })
        .is_err()
    );
}

#[test]
fn marks_are_measured_from_the_mark_they_name_and_stay_on_the_handwriting() {
    let events = run_with(marking(), MARKS, 64);
    let kept = record(&events);
    // The page starts at the first mark; the second is 300.5 to its right.
    assert_eq!(
        lines_of(&kept),
        "SAY The lower limit gives e^0.\nO 330.5 45 45 60\nL 0 100 60 100\n\
         SAY So it comes to e^3 - 1.\nT 430 -60 34 e^0 = 1\n"
    );
    let CompanionBody::Sketch {
        offset_x,
        offset_y,
        pinned,
        ..
    } = kept
    else {
        panic!()
    };
    assert_eq!((offset_x, offset_y, pinned), (400.0, 900.0, true));
    let (a, b) = (synth_at(&kept, 0.0, 0.0), synth_at(&kept, 3000.0, 2000.0));
    assert_eq!(anonymous(a.strokes.clone()), anonymous(b.strokes));
    let ring = Rect::around(&points(&a.strokes[0]).map64());
    assert!((ring.centre()[0] - 730.5).abs() < 3.0 && (ring.centre()[1] - 945.0).abs() < 3.0);
    // What hangs from a mark that is not there is left out, and all of it is refused.
    let stray = run_with(marking(), "AT 9\nO 5 5 9 9\nAT 1\nD 5 5\n", 64);
    assert_eq!(lines_of(&record(&stray)), "D 5 5\n");
    let lost = run_with(marking(), "AT 9\nO 5 5 9 9\n", 64);
    assert!(matches!(lost[..], [SketchEvent::Refused { .. }]));
}

#[test]
fn writing_keeps_off_the_persons_ink_and_off_lines_drawn_after_it() {
    let ink = SketchRect {
        x: 700.0,
        y: 640.0,
        width: 200.0,
        height: 90.0,
    };
    let near = SketchRequest {
        obstacles: vec![ink.clone()],
        ..request()
    };
    let written = |events: &[SketchEvent]| -> (Rect, Rect) {
        let kept = synth_at(&record(events), 100.0, 600.0);
        let all = |s: Vec<SketchStroke>| {
            let of = |s: &SketchStroke| Rect::around(&points(s).map64());
            s.iter()
                .filter(|s| s.part == 0)
                .map(of)
                .reduce(Rect::union)
                .unwrap()
        };
        (all(strokes(events)), all(kept.strokes))
    };
    let (drawn, kept) = written(&run_with(near, "T 500 45 28 a label\n", 64));
    assert!(
        drawn.overlap(&rect(&ink)) == 0.0 && drawn == kept,
        "{drawn:?}"
    );
    // The line that crosses it comes later: it is drawn where it was put, and kept beside the line.
    let (drawn, kept) = written(&run("T 500 200 28 a label\nL 300 200 700 200\n", 64));
    assert!(drawn.y0 < 840.0 && drawn.y1 > 840.0, "{drawn:?}");
    assert!(kept.y1 <= 840.0 || kept.y0 >= 840.0, "{kept:?}");
}

#[test]
fn writing_is_kept_as_it_played_never_shrunk_twice_and_with_its_own_quotes() {
    let played = |line: &str| {
        let events = run(line, 1 << 20);
        lines_of(&record(&events)).to_owned()
    };
    // Too wide for its ring: written smaller once as it plays, and no smaller when it is kept.
    let kept = played("O 500 300 90 30\nT 500 300 28 19 tests + more\n");
    let size: f64 = kept
        .lines()
        .last()
        .unwrap()
        .split(' ')
        .nth(3)
        .unwrap()
        .parse()
        .unwrap();
    assert!(size >= 0.7 * 28.0 - 0.1, "{kept}");
    for (asked, written) in [
        ("\u{201c}hello\u{201d}", "hello"),
        ("\"hello\"", "hello"),
        ("\"a\" + \"b\"", "\"a\" + \"b\""),
    ] {
        let line = played(&format!("T 500 300 28 {asked}\n"));
        assert!(
            line.trim_end().ends_with(&format!(" 28 {written}")),
            "{asked}: {line}"
        );
        // What is kept reads back to itself.
        assert_eq!(played(&line), line, "{asked}");
    }
}

#[test]
fn a_change_is_asked_of_the_nearest_drawing_above_without_what_was_erased() {
    let anchor = |n: u32, start: u32, detached: bool| CompanionBody::Anchor {
        target: AnchorTarget::Text {
            block_id: id(n),
            start,
            end: start + 4,
            detached,
        },
        began: None,
    };
    let sketch = |anchor_id: u32, lines: &str| {
        let mut body = record(&run(lines, 64));
        let CompanionBody::Sketch { anchor_id: a, .. } = &mut body else {
            panic!()
        };
        *a = id(anchor_id);
        body
    };
    let item = |n: u32, body: CompanionBody| CompanionItemView {
        id: id(n),
        author_id: id(900),
        head: EntityHead {
            operation_id: id(1),
            confirmed_revision: None,
        },
        tombstone: false,
        body,
    };
    let mut items = vec![
        item(10, anchor(50, 0, false)),
        item(11, sketch(10, "D 1 1")),
        item(20, anchor(50, 40, false)),
        item(21, sketch(20, KITE)),
        item(22, sketch(20, "D 2 2")),
        item(30, anchor(50, 60, true)),
        item(31, sketch(30, "D 3 3")),
        item(40, anchor(51, 0, false)),
        item(41, sketch(40, "D 4 4")),
    ];
    let earlier = |items: &[CompanionItemView], at| earlier_sketch(items.to_vec(), id(50), at);
    assert_eq!(earlier(&items, 30), "D 1 1\n");
    // Two under one passage: the newer. One whose words are gone, or in another text, is not above it.
    assert_eq!(earlier(&items, 90), "D 2 2\n");
    items[4].tombstone = true;
    assert_eq!(earlier(&items, 90), KITE);
    let erase = |index| SketchChange::Replace {
        index,
        piece: None,
        pieces: vec![],
    };
    let body = items[3].body.clone();
    items[3].body = edit_sketch(body, 0.0, 0.0, vec![erase(1), erase(2)]).unwrap();
    assert_eq!(
        earlier(&items, 90),
        "SAY A kite on its string.\nL 500 20 700 200 500 420 300 200 500 20\n\
         O 500 200 12 12\nD 520 705\n"
    );
    assert_eq!(earlier_sketch(items, id(77), 90), "");
}

/// Sketches as the core before the drawing language stored them: made by it, one record a line.
const OLD: &str = include_str!("../../fixtures/sketch-v1/records.jsonl");

#[test]
fn sketches_of_older_builds_keep_their_bytes_open_and_sync_but_draw_nothing() {
    let (_root, _lib, request, note) = new_note("Old", NoteKind::Note);
    let (command, _) = keep(&note, &request, &run(TREE, 64));
    let CommandBody::Marks { mutations } = command.body else {
        panic!()
    };
    let MarkMutation::SetCompanionItem { mutation: anchor } = &mutations[0] else {
        panic!()
    };
    let head = |note: &Note| {
        let items = note.snapshot().unwrap().companion_items;
        let found = items.into_iter().find(|v| v.id == anchor.id).unwrap();
        found.head.operation_id
    };
    let mut ids: Vec<MarkId> = vec![];
    for line in OLD.lines() {
        let mut body: CompanionBody = serde_json::from_str(line).unwrap();
        // Its JSON is part of the operation's identity.
        assert_eq!(serde_json::to_string(&body).unwrap(), line);
        assert!(synthesize_sketch(body.clone(), 0.0, 0.0).is_err());
        let CompanionBody::OldSketch { anchor_id, .. } = &mut body else {
            panic!("{line}")
        };
        *anchor_id = anchor.id.clone();
        ids.push(new_id().into());
        let add = marks(
            vec![MarkMutation::SetCompanionItem {
                mutation: CompanionMutation {
                    id: ids[ids.len() - 1].clone(),
                    base: Base::Absent,
                    tombstone: false,
                    body,
                },
            }],
            vec![head(&note)],
        );
        // The companion no longer makes them; what is there comes in with a merge.
        assert!(note.submit_agent(add.clone()).is_err());
        note.submit(add).unwrap();
    }
    let (_other_root, other_lib, ..) = new_note("Other", NoteKind::Note);
    let outbox = tempfile::tempdir().unwrap();
    let copy = outbox.path().join("copy.snote");
    note.export_copy(path(&copy)).unwrap();
    other_lib.install_copy(path(&copy)).unwrap();
    let there = other_lib.open_note(request.note_id).unwrap();
    assert_eq!(shared_snapshot(&there), shared_snapshot(&note));
}

/// The command a host builds when a sketch is done: the anchor and the parametric record, zero `AddStroke` rows.
fn keep(note: &Note, request: &CreateNoteRequest, events: &[SketchEvent]) -> (Command, MarkId) {
    let anchor: MarkId = new_id().into();
    let sketch: MarkId = new_id().into();
    let item = |id: &MarkId, body| MarkMutation::SetCompanionItem {
        mutation: CompanionMutation {
            id: id.clone(),
            base: Base::Absent,
            tombstone: false,
            body,
        },
    };
    let mut record = record(events);
    let CompanionBody::Sketch { anchor_id, .. } = &mut record else {
        panic!()
    };
    *anchor_id = anchor.clone();
    let mutations = vec![
        item(
            &anchor,
            CompanionBody::Anchor {
                target: AnchorTarget::Canvas {
                    sheet_id: request.first_sheet_id.clone(),
                    x: 100.0,
                    y: 500.0,
                    width: 1400.0,
                    height: 100.0,
                },
                began: None,
            },
        ),
        item(&sketch, record),
    ];
    let command = marks(mutations, vec![request.operation_id.clone()]);
    note.submit_agent(command.clone()).unwrap();
    (command, sketch)
}

fn history(note: &Note, redo: bool) -> CoreResult<Receipt> {
    let s = note.agent_snapshot().unwrap();
    let (body, dependencies) = if redo {
        let target_operation_id = s.redo_target.unwrap();
        (
            CommandBody::Redo {
                target_operation_id,
            },
            s.redo_dependencies,
        )
    } else {
        let target_operation_id = s.undo_target.unwrap();
        (
            CommandBody::Undo {
                target_operation_id,
            },
            s.undo_dependencies,
        )
    };
    note.submit_agent(command(body, dependencies))
}

fn live(note: &Note) -> (usize, usize) {
    let s = note.snapshot().unwrap();
    (
        s.strokes.iter().filter(|s| !s.tombstone).count(),
        s.companion_items.iter().filter(|s| !s.tombstone).count(),
    )
}

fn mine(note: &Note, request: &CreateNoteRequest) -> StrokeView {
    let mark: MarkId = new_id().into();
    let samples = encode_samples(super::pen::stroke(&[[0.0, 0.0], [50.0, 0.0]], 0, false, 1));
    note.submit(marks(
        vec![MarkMutation::AddStroke {
            mark_id: mark.clone(),
            sheet_id: request.first_sheet_id.clone(),
            samples: samples.unwrap(),
            brush: Brush::plain(BrushFamily::Pen, BrushSize::Medium, InkColour::Ink),
        }],
        vec![request.operation_id.clone()],
    ))
    .unwrap();
    note.snapshot()
        .unwrap()
        .strokes
        .into_iter()
        .find(|s| s.id == mark)
        .unwrap()
}

fn moved(stroke: &StrokeView) -> MarkMutation {
    MarkMutation::TransformStroke {
        mark_id: stroke.id.clone(),
        base: base(&stroke.head.operation_id),
        transform: Affine {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            tx: 30.0,
            ty: 0.0,
        },
    }
}

#[test]
fn a_sketch_is_one_step_to_undo_redo_reopen_and_sync() {
    let (root, lib, request, note) = new_note("Sketch", NoteKind::Note);
    let _user = mine(&note, &request);
    let events = run(KITE, 40);
    let (command, sketch) = keep(&note, &request, &events);
    assert!(note.submit_agent(command).unwrap().duplicate);
    // Parametric sketch adds zero strokes to s.strokes — only the owner's 1 stroke and 2 companion items.
    assert_eq!(live(&note), (1, 2));
    // The user's undo takes back the user's stroke alone, and leaves the sketch.
    note.submit(history_command(&note, false)).unwrap();
    assert_eq!(live(&note), (0, 2));
    note.submit(history_command(&note, true)).unwrap();
    history(&note, false).unwrap();
    assert_eq!(live(&note), (1, 0));
    history(&note, true).unwrap();
    assert_eq!(live(&note), (1, 2));

    // A copy taken before and one taken after both hold it, through the file and the merge.
    let (_other_root, other_lib, ..) = new_note("Other", NoteKind::Note);
    let outbox = tempfile::tempdir().unwrap();
    let copy = outbox.path().join("copy.snote");
    note.export_copy(path(&copy)).unwrap();
    other_lib.install_copy(path(&copy)).unwrap();
    let there = other_lib.open_note(request.note_id.clone()).unwrap();
    assert_eq!(live(&there), (1, 2));
    let second = run(TREE, 40);
    keep(&note, &request, &second);
    let report = merge_copy(&note, &there);
    assert!(report.rejected.is_empty(), "{:?}", report.rejected);
    assert_eq!(
        shared_snapshot(&there).companion_items,
        shared_snapshot(&note).companion_items
    );
    assert_eq!(live(&there), live(&note));

    let before = note.snapshot().unwrap().companion_items;
    note.close_note().unwrap();
    drop((note, lib));
    let reopened = open_library(path(root.path()))
        .unwrap()
        .open_note(request.note_id)
        .unwrap();
    let after = reopened.snapshot().unwrap().companion_items;
    assert_eq!(after, before);
    let kept = after.iter().find(|v| v.id == sketch).unwrap();
    let synth = synthesize_sketch(kept.body.clone(), 100.0, 600.0).unwrap();
    assert_eq!(synth.strokes.len(), strokes(&events).len());
}

#[test]
fn a_sketch_is_removed_in_one_mutation_and_can_explode_to_ink() {
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    let (_, sketch) = keep(&note, &request, &run(TREE, 40));
    let snapshot = note.snapshot().unwrap();
    let item = snapshot
        .companion_items
        .iter()
        .find(|v| v.id == sketch)
        .unwrap();
    let anchor_head = snapshot
        .companion_items
        .iter()
        .find(|v| matches!(v.body, CompanionBody::Anchor { .. }))
        .unwrap()
        .head
        .operation_id
        .clone();
    // Single-mutation removal.
    note.submit_agent(marks(
        vec![MarkMutation::SetCompanionItem {
            mutation: CompanionMutation {
                id: sketch.clone(),
                base: base(&item.head.operation_id),
                tombstone: true,
                body: item.body.clone(),
            },
        }],
        vec![item.head.operation_id.clone(), anchor_head.clone()],
    ))
    .unwrap();
    assert_eq!(live(&note), (0, 1), "the anchor stays");
    history(&note, false).unwrap();
    assert_eq!(live(&note), (0, 2));

    // Explode to editable strokes as the owner in one undoable command.
    let snapshot = note.snapshot().unwrap();
    let item = snapshot
        .companion_items
        .iter()
        .find(|v| v.id == sketch)
        .unwrap();
    let synth = synthesize_sketch(item.body.clone(), 100.0, 600.0).unwrap();
    let mut explode: Vec<MarkMutation> = synth
        .strokes
        .iter()
        .map(|s| MarkMutation::AddStroke {
            mark_id: s.mark_id.clone(),
            sheet_id: request.first_sheet_id.clone(),
            samples: s.samples.clone(),
            brush: s.brush.clone(),
        })
        .collect();
    explode.push(MarkMutation::SetCompanionItem {
        mutation: CompanionMutation {
            id: sketch.clone(),
            base: base(&item.head.operation_id),
            tombstone: true,
            body: item.body.clone(),
        },
    });
    note.submit(marks(
        explode,
        vec![
            request.operation_id.clone(),
            item.head.operation_id.clone(),
            anchor_head,
        ],
    ))
    .unwrap();
    assert_eq!(live(&note), (synth.strokes.len(), 1));
    note.submit(history_command(&note, false)).unwrap();
    assert_eq!(live(&note), (0, 2));
}

#[test]
fn the_companion_cannot_touch_the_users_strokes_text_or_settings() {
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    let user = mine(&note, &request);
    keep(&note, &request, &run(TREE, 40));
    let before = shared_snapshot(&note);
    let deps = vec![request.operation_id.clone(), user.head.operation_id.clone()];
    let at = base(&user.head.operation_id);
    let delete = MarkMutation::DeleteStroke {
        mark_id: user.id.clone(),
        base: at.clone(),
    };
    let restyle = |s: &StrokeView| MarkMutation::RestyleStroke {
        mark_id: s.id.clone(),
        base: base(&s.head.operation_id),
        brush: s.brush.clone(),
    };
    let add = |mark_id: MarkId| MarkMutation::AddStroke {
        mark_id,
        sheet_id: request.first_sheet_id.clone(),
        samples: strokes(&run(TREE, 40))[0].samples.clone(),
        brush: user.brush.clone(),
    };
    let text = MarkMutation::AddText {
        mark_id: new_id().into(),
        sheet_id: request.first_sheet_id.clone(),
        role: TextRole::Free,
        origin_x: 0.0,
        origin_y: 0.0,
        width: 400.0,
        text: "x".into(),
        style: TextStyle {
            size: BrushSize::Medium,
            colour: InkColour::Ink,
        },
    };
    for mutations in [
        vec![delete.clone()],
        vec![moved(&user)],
        vec![restyle(&user)],
        vec![MarkMutation::RestoreStroke {
            mark_id: user.id.clone(),
            base: at,
        }],
        vec![add(user.id.clone())],
        vec![add(new_id().into()), delete.clone()],
        vec![text.clone()],
        vec![add(new_id().into()), text],
    ] {
        let refused = note.submit_agent(marks(mutations.clone(), deps.clone()));
        assert!(refused.is_err(), "{mutations:?}");
    }
    let settings = command(
        CommandBody::SetCompanionSettings {
            settings: CompanionSettings {
                tell: String::new(),
                mode: CompanionMode::Off,
                web: false,
                active_reader: String::new(),
                colour: InkColour::Ink,
            },
            base: base(&request.operation_id),
        },
        deps,
    );
    assert!(note.submit_agent(settings).is_err());
    assert_eq!(shared_snapshot(&note), before);
}

/// Made-up handwriting in the core's own lettering: each stroke's ID, box and word. A stroke a quarter second, a line every two
/// capitals.
fn handwriting(lines: &[&str]) -> Vec<(ClusterStroke, String)> {
    let cap = 60.0;
    let mut out: Vec<(ClusterStroke, String)> = vec![];
    for (row, line) in lines.iter().enumerate() {
        let mut from = 0;
        for word in line.split(' ') {
            let before = &line[..from];
            let x = if before.is_empty() {
                200.0
            } else {
                200.0 + glyphs::width(before, cap) + cap / 21.0
            };
            let y = 700.0 + row as f64 * 2.0 * cap;
            for stroke in glyphs::write(word, cap).1 {
                let points: Vec<_> = stroke.iter().map(|p| [x + p[0], y + p[1]]).collect();
                let n = out.len() as u64;
                out.push((
                    written(1_000 + 250 * n, n, Rect::around(&points)),
                    word.to_string(),
                ));
            }
            from += word.len() + 1;
        }
    }
    out
}
fn written(ms: u64, n: u64, bounds: Rect) -> ClusterStroke {
    ClusterStroke {
        mark_id: MarkId::from(ulid::Ulid::from_parts(ms, n.into()).to_string()),
        author_id: AuthorId::from("owner".to_string()),
        highlighter: false,
        bounds: sketch_rect(bounds),
    }
}
const MATHS: [&str; 3] = ["2x + 3 = 7", "2x = 10", "x = 5"];
fn everywhere() -> SketchRect {
    sketch_rect(Rect {
        x0: 0.0,
        y0: 0.0,
        x1: 1600.0,
        y1: 4000.0,
    })
}
fn clustered(strokes: Vec<ClusterStroke>) -> Vec<StrokeCluster> {
    stroke_clusters(
        strokes,
        AuthorId::from("companion".to_string()),
        everywhere(),
    )
}

#[test]
fn handwriting_clusters_by_word_in_reading_order_with_a_clear_tag() {
    let hand = handwriting(&MATHS);
    let strokes: Vec<ClusterStroke> = hand.iter().map(|s| s.0.clone()).collect();
    let clusters = clustered(strokes.clone());
    let words: Vec<String> = clusters
        .iter()
        .map(|c| {
            let mut of: Vec<&str> = c
                .strokes
                .iter()
                .map(|id| hand.iter().find(|s| s.0.mark_id == *id).unwrap().1.as_str())
                .collect();
            of.dedup();
            of.join("|")
        })
        .collect();
    assert_eq!(
        words,
        ["2x", "+", "3", "=", "7", "2x", "=", "10", "x", "=", "5"]
    );
    assert!(
        clusters
            .iter()
            .enumerate()
            .all(|(i, c)| c.number == i as u32 + 1)
    );
    for (i, a) in clusters.iter().enumerate() {
        let tag = rect(&a.tag);
        for b in &clusters {
            assert_eq!(tag.overlap(&rect(&b.bounds)), 0.0, "tag {i}");
        }
        for b in &clusters[..i] {
            assert_eq!(tag.overlap(&rect(&b.tag)), 0.0, "tag {i}");
        }
    }
    let mut reversed = strokes.clone();
    reversed.reverse();
    assert_eq!(clustered(reversed), clusters);

    // The companion's ink, highlighting and what is outside the rectangle are not the owner's writing.
    let mut more = strokes.clone();
    let blot = Rect::centred([500.0, 700.0], 300.0, 60.0);
    more.push(ClusterStroke {
        author_id: AuthorId::from("companion".to_string()),
        ..written(2_000, 900, blot)
    });
    more.push(ClusterStroke {
        highlighter: true,
        ..written(2_000, 901, blot)
    });
    more.push(written(
        2_000,
        902,
        Rect::centred([500.0, 9000.0], 9.0, 9.0),
    ));
    assert_eq!(clustered(more), clusters);
    assert!(clustered(vec![]).is_empty());
}

#[test]
fn strokes_written_much_later_stay_apart_unless_they_nearly_touch() {
    let bar = |x: f64| Rect::centred([x, 500.0], 20.0, 60.0);
    let two = |later: u64, gap: f64| {
        clustered(vec![
            written(1_000, 1, bar(300.0)),
            written(1_000 + later, 2, bar(320.0 + gap)),
        ])
        .len()
    };
    assert_eq!(
        (two(500, 30.0), two(60_000, 30.0), two(60_000, 10.0)),
        (1, 2, 1)
    );
    // An underline does not tie the words above it together.
    let line = Rect::centred([500.0, 540.0], 500.0, 4.0);
    let underlined = vec![
        written(1_000, 1, bar(300.0)),
        written(1_100, 2, bar(700.0)),
        written(1_200, 3, line),
    ];
    assert_eq!(clustered(underlined).len(), 3);
}

fn scattered(count: u64) -> Vec<ClusterStroke> {
    (0..count)
        .map(|i| {
            let at = [
                100.0 + (i % 20) as f64 * 70.0,
                100.0 + (i / 20) as f64 * 140.0,
            ];
            written(1_000 + i, i, Rect::centred(at, 20.0, 40.0))
        })
        .collect()
}

#[test]
fn past_twenty_four_the_nearest_are_merged_and_no_stroke_is_lost() {
    let clusters = clustered(scattered(100));
    assert_eq!(clusters.len(), 24);
    let mut ids: Vec<&MarkId> = clusters.iter().flat_map(|c| &c.strokes).collect();
    ids.sort();
    ids.dedup();
    assert_eq!(ids.len(), 100);
}

#[test]
#[cfg_attr(debug_assertions, ignore = "timed: cargo test --release")]
fn five_hundred_strokes_cluster_in_under_five_milliseconds() {
    let strokes = scattered(500);
    let mut times: Vec<_> = (0..21)
        .map(|_| {
            let input = strokes.clone();
            let start = std::time::Instant::now();
            std::hint::black_box(clustered(input));
            start.elapsed()
        })
        .collect();
    times.sort();
    println!("500 strokes into clusters: {:?}", times[10]);
    assert!(times[10].as_micros() < 5000, "{:?}", times[10]);
}

// The owner's edits to a stored sketch.

fn synth_at(record: &CompanionBody, x: f32, y: f32) -> SynthesizedSketch {
    synthesize_sketch(record.clone(), x, y).unwrap()
}
fn points(stroke: &SketchStroke) -> Vec<[f32; 2]> {
    let s = decode_samples(stroke.samples.clone()).unwrap();
    s.x.iter().zip(&s.y).map(|(x, y)| [*x, *y]).collect()
}
trait Map64 {
    fn map64(&self) -> Vec<[f64; 2]>;
}
impl Map64 for Vec<[f32; 2]> {
    fn map64(&self) -> Vec<[f64; 2]> {
        self.iter().map(|p| p.map(f64::from)).collect()
    }
}
fn shifted(a: &SketchStroke, b: &SketchStroke, dx: f32, dy: f32) {
    let (a, b) = (points(a), points(b));
    assert_eq!(a.len(), b.len());
    for (a, b) in a.iter().zip(&b) {
        let off = (b[0] - a[0] - dx).abs().max((b[1] - a[1] - dy).abs());
        assert!(off < 0.05, "{a:?} {b:?}");
    }
}
fn by(tx: f64, ty: f64) -> Affine {
    Affine {
        a: 1.0,
        b: 0.0,
        c: 0.0,
        d: 1.0,
        tx,
        ty,
    }
}
/// The first and second halves of a stroke's samples, as an eraser through the middle leaves them.
fn halves(stroke: &SketchStroke) -> Vec<Vec<u8>> {
    let s = decode_samples(stroke.samples.clone()).unwrap();
    let mid = s.x.len() / 2;
    [0..mid, mid..s.x.len()]
        .into_iter()
        .map(|r| {
            encode_samples(SampleChannels {
                x: s.x[r.clone()].to_vec(),
                y: s.y[r.clone()].to_vec(),
                pressure: s.pressure[r.clone()].to_vec(),
                elapsed_ms: s.elapsed_ms[r].to_vec(),
                tilt: None,
                orientation: None,
            })
            .unwrap()
        })
        .collect()
}

/// Edits name a stroke by its index, so the same record must always draw the same strokes in the same order.
#[test]
fn a_record_draws_the_same_strokes_in_the_same_order_wherever_it_is() {
    for lines in [TREE, KITE] {
        let rec = record(&run(lines, 64));
        let (a, b) = (synth_at(&rec, 0.0, 0.0), synth_at(&rec, 160.0, 2400.0));
        assert_eq!(a.strokes.len(), b.strokes.len());
        for (n, (a, b)) in a.strokes.iter().zip(&b.strokes).enumerate() {
            assert_eq!((a.index, a.piece), (n as u32, None));
            shifted(a, b, 160.0, 2400.0);
        }
        // Every stroke cut in two still fits the record's limit, with room to spare.
        let changes: Vec<SketchChange> = a
            .strokes
            .iter()
            .map(|s| SketchChange::Replace {
                index: s.index,
                piece: None,
                pieces: halves(s),
            })
            .collect();
        let cut = edit_sketch(rec, 0.0, 0.0, changes).unwrap();
        let stored = serde_json::to_vec(&cut).unwrap().len();
        assert!(stored < 256 * 1024, "{stored} bytes stored");
        crate::companion::validate(&cut).unwrap();
    }
}

#[test]
fn the_owners_edits_stay_in_the_one_record_and_the_companion_cannot_change_them() {
    let (root, lib, request, note) = new_note("Sketch", NoteKind::Note);
    let (_, sketch) = keep(&note, &request, &run(TREE, 40));
    let held = |note: &Note| {
        let s = note.snapshot().unwrap();
        s.companion_items
            .into_iter()
            .find(|v| v.id == sketch)
            .unwrap()
    };
    let set = |note: &Note, body: CompanionBody, tombstone: bool| {
        let s = note.snapshot().unwrap();
        let anchor = s
            .companion_items
            .iter()
            .find(|v| matches!(v.body, CompanionBody::Anchor { .. }))
            .unwrap();
        let head = held(note).head.operation_id;
        marks(
            vec![MarkMutation::SetCompanionItem {
                mutation: CompanionMutation {
                    id: sketch.clone(),
                    base: base(&head),
                    tombstone,
                    body,
                },
            }],
            vec![head, anchor.head.operation_id.clone()],
        )
    };
    let original = held(&note).body;
    let before = synth_at(&original, 100.0, 600.0);

    // One gesture at the live place: erase, cut in two, move far down and recolour.
    let red = Brush::plain(BrushFamily::Pen, BrushSize::Large, InkColour::Red);
    let edited = edit_sketch(
        original.clone(),
        100.0,
        600.0,
        vec![
            SketchChange::Replace {
                index: 0,
                piece: None,
                pieces: vec![],
            },
            SketchChange::Replace {
                index: 1,
                piece: None,
                pieces: halves(&before.strokes[1]),
            },
            SketchChange::Transform {
                index: 2,
                piece: None,
                transform: by(0.0, 2000.0),
            },
            SketchChange::Restyle {
                index: 2,
                piece: None,
                brush: red.clone(),
            },
        ],
    )
    .unwrap();
    // The same command may change ordinary ink.
    let stroke = mine(&note, &request);
    let mut gesture = set(&note, edited.clone(), false);
    let CommandBody::Marks { mutations } = &mut gesture.body else {
        panic!()
    };
    mutations.push(moved(&stroke));
    gesture.dependencies.push(stroke.head.operation_id.clone());
    note.submit(gesture).unwrap();
    assert_eq!(live(&note), (1, 2), "one record, and no stroke rows added");

    let after = synth_at(&held(&note).body, 100.0, 600.0);
    let ids: Vec<_> = after.strokes.iter().map(|s| (s.index, s.piece)).collect();
    assert_eq!(ids[..4], [(1, Some(0)), (1, Some(1)), (2, None), (3, None)]);
    assert_eq!(after.strokes.len(), before.strokes.len());
    shifted(&before.strokes[2], &after.strokes[2], 0.0, 2000.0);
    assert_eq!(after.strokes[2].brush, red);
    shifted(&before.strokes[3], &after.strokes[3], 0.0, 0.0);
    let joined = [points(&after.strokes[0]), points(&after.strokes[1])].concat();
    for (a, b) in points(&before.strokes[1]).iter().zip(&joined) {
        assert!((a[0] - b[0]).abs() + (a[1] - b[1]).abs() < 0.05);
    }
    // The room covers what was moved down, and follows the text with everything else.
    let lowest = points(&after.strokes[2])
        .iter()
        .fold(0.0f32, |m, p| m.max(p[1]));
    let foot = |s: &SynthesizedSketch| s.bounds.y + s.bounds.height;
    assert!(foot(&after) >= lowest - 0.05 && foot(&after) > foot(&before) + 500.0);
    let lower = synth_at(&held(&note).body, 100.0, 1000.0);
    for (a, b) in after.strokes.iter().zip(&lower.strokes) {
        shifted(a, b, 0.0, 400.0);
    }

    // A second gesture names the pieces as drawn: one piece goes, the other moves.
    let again = edit_sketch(
        held(&note).body,
        100.0,
        600.0,
        vec![
            SketchChange::Replace {
                index: 1,
                piece: Some(0),
                pieces: vec![],
            },
            SketchChange::Transform {
                index: 1,
                piece: Some(1),
                transform: by(50.0, 0.0),
            },
            SketchChange::Transform {
                index: 2,
                piece: None,
                transform: by(0.0, -2000.0),
            },
        ],
    )
    .unwrap();
    let twice = synth_at(&again, 100.0, 600.0);
    let first = &twice.strokes[0];
    assert_eq!((first.index, first.piece), (1, Some(0)));
    shifted(&after.strokes[1], first, 50.0, 0.0);
    shifted(&before.strokes[2], &twice.strokes[1], 0.0, 0.0);
    assert_eq!(twice.strokes[1].brush, red);
    assert!((foot(&twice) - foot(&before)).abs() < 5.0);

    // Only strokes the sketch draws, and only changes that can be stored.
    let refused = |change| edit_sketch(held(&note).body, 100.0, 600.0, vec![change]).is_err();
    assert!(refused(SketchChange::Replace {
        index: 0,
        piece: None,
        pieces: vec![],
    }));
    assert!(refused(SketchChange::Replace {
        index: 3,
        piece: None,
        pieces: vec![vec![1, 2, 3]],
    }));
    assert!(refused(SketchChange::Transform {
        index: 3,
        piece: None,
        transform: by(f64::NAN, 0.0),
    }));
    // A stored edit past the end is ignored.
    let mut stray = held(&note).body;
    let CompanionBody::Sketch { edits, .. } = &mut stray else {
        panic!()
    };
    edits.push(SketchEdit {
        index: 4000,
        parts: vec![],
    });
    crate::companion::validate(&stray).unwrap();
    let shape = |body: &CompanionBody| -> Vec<_> {
        let strokes = synth_at(body, 100.0, 600.0).strokes;
        strokes
            .into_iter()
            .map(|s| (s.index, s.piece, s.samples))
            .collect()
    };
    assert_eq!(shape(&stray), shape(&edited));

    // The companion may neither drop the edits, remove a record that holds them, nor undo past them.
    for (body, tombstone) in [(original.clone(), false), (edited.clone(), true)] {
        assert!(note.submit_agent(set(&note, body, tombstone)).is_err());
    }
    assert_eq!(note.agent_snapshot().unwrap().undo_target, None);
    assert_eq!(held(&note).body, edited);

    // The record with its edits survives reopening, and one undo takes the whole gesture back.
    note.close_note().unwrap();
    drop((note, lib));
    let note = open_library(path(root.path()))
        .unwrap()
        .open_note(request.note_id)
        .unwrap();
    assert_eq!(held(&note).body, edited);
    let s = note.snapshot().unwrap();
    note.submit(command(
        CommandBody::Undo {
            target_operation_id: s.undo_target.unwrap(),
        },
        s.undo_dependencies,
    ))
    .unwrap();
    assert_eq!(held(&note).body, original);
    // Nor add edits of its own.
    assert!(note.submit_agent(set(&note, edited, false)).is_err());
}

#[test]
fn a_gesture_over_more_than_1024_sketch_strokes_is_stored() {
    // `#` is four strokes: 1,600 in all.
    let lines: String = (0..20)
        .map(|i| format!("T 500 {} 28 {}\n", 40 + 60 * i, "#".repeat(20)))
        .collect();
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    let (_, sketch) = keep(&note, &request, &run(&lines, 500));
    let held = |id: &MarkId| {
        let s = note.snapshot().unwrap();
        s.companion_items.into_iter().find(|v| &v.id == id).unwrap()
    };
    let drawn = synth_at(&held(&sketch).body, 100.0, 600.0).strokes;
    assert_eq!(drawn.len(), 1600);
    let original = held(&sketch).body;
    let store = |changes: Vec<SketchChange>| {
        let item = held(&sketch);
        let CompanionBody::Sketch { anchor_id, .. } = &item.body else {
            panic!()
        };
        let anchor = held(anchor_id).head.operation_id;
        let body = edit_sketch(item.body.clone(), 100.0, 600.0, changes).unwrap();
        let head = item.head.operation_id;
        note.submit(marks(
            vec![MarkMutation::SetCompanionItem {
                mutation: CompanionMutation {
                    id: sketch.clone(),
                    base: base(&head),
                    tombstone: false,
                    body,
                },
            }],
            vec![head, anchor],
        ))
        .unwrap();
    };
    let all = |transform: Affine| -> Vec<SketchChange> {
        drawn
            .iter()
            .map(|s| SketchChange::Transform {
                index: s.index,
                piece: None,
                transform: transform.clone(),
            })
            .collect()
    };
    store(all(by(0.0, 10.0)));
    // The worst a lasso writes: every stroke turned, resized and restyled, after an earlier gesture.
    let (sin, cos) = (0.3f64.sin() * 1.1, 0.3f64.cos() * 1.1);
    let mut turned = all(Affine {
        a: cos,
        b: sin,
        c: -sin,
        d: cos,
        tx: 12.3,
        ty: -45.6,
    });
    turned.extend(drawn.iter().map(|s| SketchChange::Restyle {
        index: s.index,
        piece: None,
        brush: Brush::plain(BrushFamily::Pen, BrushSize::Large, InkColour::Red),
    }));
    store(turned);
    assert_eq!(
        synth_at(&held(&sketch).body, 100.0, 600.0).strokes.len(),
        1600
    );
    // And an eraser that cuts every one of them, from the drawing as made.
    let cuts = drawn
        .iter()
        .map(|s| SketchChange::Replace {
            index: s.index,
            piece: None,
            pieces: halves(s),
        })
        .collect();
    let cut = edit_sketch(original, 100.0, 600.0, cuts).unwrap();
    let item = held(&sketch);
    let CompanionBody::Sketch { anchor_id, .. } = &item.body else {
        panic!()
    };
    let head = item.head.operation_id;
    note.submit(marks(
        vec![MarkMutation::SetCompanionItem {
            mutation: CompanionMutation {
                id: sketch.clone(),
                base: base(&head),
                tombstone: false,
                body: cut,
            },
        }],
        vec![head, held(anchor_id).head.operation_id],
    ))
    .unwrap();
    assert_eq!(
        synth_at(&held(&sketch).body, 100.0, 600.0).strokes.len(),
        2 * 1600
    );
}

#[test]
fn the_companion_cannot_undo_the_owners_removal_or_move_an_edited_sketchs_anchor() {
    let (_root, _lib, request, note) = new_note("Sketch", NoteKind::Note);
    let (_, sketch) = keep(&note, &request, &run(TREE, 40));
    let anchor = note
        .snapshot()
        .unwrap()
        .companion_items
        .into_iter()
        .find(|v| matches!(v.body, CompanionBody::Anchor { .. }))
        .unwrap()
        .id;
    let held = |id: &MarkId| {
        let s = note.snapshot().unwrap();
        s.companion_items.into_iter().find(|v| &v.id == id).unwrap()
    };
    let set = |id: &MarkId, body: CompanionBody, tombstone: bool| {
        let head = held(id).head.operation_id;
        let mut deps = vec![head.clone()];
        deps.push(match id == &anchor {
            true => request.operation_id.clone(),
            false => held(&anchor).head.operation_id,
        });
        marks(
            vec![MarkMutation::SetCompanionItem {
                mutation: CompanionMutation {
                    id: id.clone(),
                    base: base(&head),
                    tombstone,
                    body,
                },
            }],
            deps,
        )
    };
    let retargeted = |mut body: CompanionBody| {
        let CompanionBody::Anchor {
            target: AnchorTarget::Canvas { x, .. },
            ..
        } = &mut body
        else {
            panic!()
        };
        *x += 1.0;
        body
    };
    // Its own removal is its own to take back.
    let body = held(&sketch).body;
    note.submit_agent(set(&sketch, body.clone(), true)).unwrap();
    note.submit_agent(set(&sketch, body.clone(), false))
        .unwrap();
    // The owner's is not, neither directly nor by removing the item again first.
    note.submit(set(&sketch, body.clone(), true)).unwrap();
    for tombstone in [false, true] {
        assert!(
            note.submit_agent(set(&sketch, body.clone(), tombstone))
                .is_err()
        );
    }
    note.submit(set(&sketch, body.clone(), false)).unwrap();

    let edited = edit_sketch(
        body,
        100.0,
        600.0,
        vec![SketchChange::Replace {
            index: 0,
            piece: None,
            pieces: vec![],
        }],
    )
    .unwrap();
    note.submit(set(&sketch, edited.clone(), false)).unwrap();
    let target = held(&anchor).body;
    for (body, tombstone) in [(target.clone(), true), (retargeted(target.clone()), false)] {
        assert!(note.submit_agent(set(&anchor, body, tombstone)).is_err());
    }
    // Once the owner removes the sketch, the anchor holds nothing of theirs.
    note.submit(set(&sketch, edited, true)).unwrap();
    note.submit_agent(set(&anchor, target, true)).unwrap();
}

#[test]
#[cfg_attr(debug_assertions, ignore = "timed: cargo test --release")]
fn a_full_drawing_is_read_placed_and_penned_in_a_few_milliseconds() {
    // Twelve labels among forty lines and curves, about the fullest a model draws.
    let mut lines = String::new();
    for i in 0..40 {
        let (x, y) = (
            f64::from(i % 8) * 120.0 + 60.0,
            f64::from(i / 8) * 150.0 + 60.0,
        );
        lines += &format!(
            "C {x} {y} {} {} {} {} {} {y} {} {} {} {} {x} {y}\n",
            x + 30.0,
            y - 40.0,
            x + 70.0,
            y - 40.0,
            x + 100.0,
            x + 70.0,
            y + 60.0,
            x + 30.0,
            y + 60.0,
        );
        if i % 3 == 0 {
            lines += &format!("T {x} {y} 28 a longer label\n");
        }
    }
    let mut times: Vec<_> = (0..21)
        .map(|_| {
            let start = std::time::Instant::now();
            std::hint::black_box(run(&lines, 64));
            start.elapsed()
        })
        .collect();
    times.sort();
    println!("a full drawing: {:?}", times[10]);
    assert!(times[10].as_millis() < 25, "{:?}", times[10]);
}

/// The record of `lines` pinned at 300,400, headed by `pens`.
fn pinned_at(pens: &str, lines: &str) -> CompanionBody {
    CompanionBody::Sketch {
        anchor_id: id(1),
        lines: format!("{pens}{lines}"),
        seed: 7,
        offset_x: 300.0,
        offset_y: 400.0,
        pinned: true,
        edits: vec![],
    }
}
const FREE: &str = "PEN FINE\nPEN INK\n";

#[test]
fn a_pinned_drawing_in_the_pages_ink_is_not_penned_as_marks() {
    let free = synth_at(&pinned_at(FREE, KITE), 0.0, 0.0);
    let marks = synth_at(&pinned_at(FINE_PEN, KITE), 0.0, 0.0);
    // The page's ink and several hands, against red and one hand.
    assert!(free.strokes.iter().all(|s| s.brush.custom_ink.is_none()));
    assert!(free.strokes.iter().any(|s| s.lane > 0));
    assert!(
        marks
            .strokes
            .iter()
            .all(|s| s.brush.custom_ink == Some(ACCENT) && s.lane == 0)
    );
    // The same place and the same lines, wherever the column and the text are.
    assert_eq!(free.bounds, marks.bounds);
    assert_eq!(
        anonymous(synth_at(&pinned_at(FREE, KITE), 100.0, 900.0).strokes),
        anonymous(free.strokes)
    );
    assert!((free.bounds.x - 600.0).abs() < 1.0 && (free.bounds.y - 420.0).abs() < 1.0);
    // SOFT stays grey.
    let soft = synth_at(&pinned_at(FREE, "SOFT L 0 0 90 90\n"), 0.0, 0.0);
    assert_eq!(soft.strokes[0].brush.custom_ink, Some(SOFT));
    // A record from before either line is penned as it was: medium, red where it marks.
    let old = synth_at(&pinned_at("", KITE), 0.0, 0.0);
    assert!(
        old.strokes
            .iter()
            .all(|s| s.brush.custom_ink == Some(ACCENT))
    );

    assert!(sketch_stands_free(pinned_at(FREE, KITE)));
    assert!(!sketch_stands_free(pinned_at(FINE_PEN, KITE)));
    assert!(!sketch_stands_free(pinned_at("", KITE)));
    assert!(!sketch_stands_free(record(&run(KITE, 64))));
}

#[test]
fn a_model_cannot_make_its_marks_the_pages_ink() {
    let events = run_with(marking(), &format!("PEN INK\n{MARKS}"), 1 << 20);
    let kept = record(&events);
    assert!(!sketch_stands_free(kept.clone()));
    let drawn = synth_at(&kept, 0.0, 0.0).strokes;
    assert!(drawn.iter().all(|s| s.brush.custom_ink == Some(ACCENT)));
}

#[test]
fn a_free_drawings_edits_land_on_its_strokes() {
    let body = pinned_at(FREE, TREE);
    let before = synth_at(&body, 0.0, 0.0).strokes;
    let green = Brush::plain(BrushFamily::Pen, BrushSize::Large, InkColour::Green);
    let changes = vec![
        SketchChange::Replace {
            index: 0,
            piece: None,
            pieces: vec![],
        },
        SketchChange::Restyle {
            index: 1,
            piece: None,
            brush: green.clone(),
        },
        SketchChange::Transform {
            index: 2,
            piece: None,
            transform: by(40.0, -30.0),
        },
    ];
    let edited = edit_sketch(body, 0.0, 0.0, changes).unwrap();
    assert!(sketch_stands_free(edited.clone()));
    let after = synth_at(&edited, 0.0, 0.0).strokes;
    assert_eq!(after.len(), before.len() - 1);
    assert_eq!((after[0].index, &after[0].brush), (1, &green));
    shifted(&before[1], &after[0], 0.0, 0.0);
    shifted(&before[2], &after[1], 40.0, -30.0);
    shifted(&before[3], &after[2], 0.0, 0.0);
}

#[test]
fn a_drawings_lines_leave_out_the_pens_and_what_was_erased() {
    assert_eq!(sketch_lines(pinned_at(FREE, KITE)), KITE);
    assert_eq!(sketch_lines(pinned_at(FINE_PEN, KITE)), KITE);
    assert_eq!(sketch_lines(pinned_at("", KITE)), KITE);
    // The dot and the little oval are each one stroke, drawn last.
    let body = pinned_at(FREE, KITE);
    let all = synth_at(&body, 0.0, 0.0).strokes.len() as u32;
    let erase = |index| SketchChange::Replace {
        index,
        piece: None,
        pieces: vec![],
    };
    let body = edit_sketch(body, 0.0, 0.0, vec![erase(all - 1), erase(all - 2)]).unwrap();
    assert_eq!(
        sketch_lines(body),
        "SAY A kite on its string.\nL 500 20 700 200 500 420 300 200 500 20\n\
         L 500 20 500 420\nC 500 420 560 480 480 520 540 560 600 600 500 620 520 700\n"
    );
    let anchor = CompanionBody::Stand {
        anchor_id: id(1),
        how: Standing::Folded,
    };
    assert_eq!(sketch_lines(anchor), "");
}

/// Wanted centred on 700,500, in a column from 100 to 1500.
fn spot_in(taken: Vec<SketchRect>) -> ClearSpotInput {
    ClearSpotInput {
        width: 0.0,
        height: 0.0,
        near: SketchRect {
            x: 700.0,
            y: 500.0,
            width: 0.0,
            height: 0.0,
        },
        taken,
        gap: 24.0,
        left: Some(100.0),
        right: Some(1500.0),
        top: None,
    }
}
fn free(lines: &str, taken: Vec<SketchRect>) -> CoreResult<FreeSketch> {
    free_sketch(id(1), lines.into(), 7, 600.0, 180.0, spot_in(taken))
}
fn near(a: f32, b: f32) -> bool {
    (a - b).abs() < 0.1
}

#[test]
fn a_whole_drawing_is_pinned_at_a_clear_place_with_room_for_its_card() {
    let drawn = free(KITE, vec![]).unwrap();
    assert!(sketch_stands_free(drawn.record.clone()));
    assert_eq!(sketch_lines(drawn.record.clone()), KITE);
    crate::companion::validate(&drawn.record).unwrap();
    let synth = synth_at(&drawn.record, 100.0, 600.0);
    let (b, s) = (&drawn.bounds, &synth.bounds);
    assert!(near(b.x, s.x) && near(b.y, s.y) && near(b.width, s.width) && near(b.height, s.height));
    assert!(synth.strokes.iter().all(|s| s.brush.custom_ink.is_none()));
    // The kite is narrower than its card: the card's box, 600 wide and as tall as both, is centred on the point.
    assert!(b.width < 600.0 && near(b.x, 400.0) && near(b.y, 500.0 - (b.height + 180.0) / 2.0));

    // Something just under where the drawing alone would end is where its card goes: the whole box keeps off it.
    let line = SketchRect {
        x: 100.0,
        y: b.y + b.height + 100.0,
        width: 1400.0,
        height: 2.0,
    };
    let moved = free(KITE, vec![line.clone()]).unwrap().bounds;
    let clear = moved.y + moved.height + 180.0 <= line.y - 24.0 || moved.y >= line.y + 2.0 + 24.0;
    assert!(clear, "{moved:?} {line:?}");
    assert!(moved.y != b.y);
}

#[test]
fn a_whole_drawing_is_refused_with_what_to_do() {
    let why = |lines: &str| match free(lines, vec![]) {
        Err(CoreError::InvalidInput { detail, .. }) => detail,
        other => panic!("{lines:?} {other:?}"),
    };
    let checked = |lines: &str| match check_drawing_lines(lines.into()) {
        Err(CoreError::InvalidInput { detail, .. }) => detail,
        other => panic!("{lines:?} {other:?}"),
    };
    for lines in ["AT 1\nL 0 0 9 9\n", "L 0 0 9 9\n  SOFT AT 2\n", "AT\nD 1 1"] {
        let reason = "AT is for marks on handwriting. Give the lines without it.";
        assert_eq!((why(lines), checked(lines)), (reason.into(), reason.into()));
    }
    for lines in [
        "",
        "NONE",
        "SAY A kite.\n",
        "Here it is:\n```\n```",
        "L 5 5",
    ] {
        let reason = "None of the lines draws anything.";
        assert_eq!((why(lines), checked(lines)), (reason.into(), reason.into()));
    }
    assert_eq!(
        why(&"D 1 1\n".repeat(6000)),
        "The drawing is longer than one may be"
    );
    assert!(free_sketch(id(1), KITE.into(), 7, f32::NAN, 180.0, spot_in(vec![])).is_err());
    check_drawing_lines(TREE.into()).unwrap();
    // A header a model wrote itself is not kept twice.
    let kept = free(&format!("PEN INK\n{KITE}"), vec![]).unwrap().record;
    assert_eq!(sketch_lines(kept), KITE);
}

/// The sketch prompt is cached by its bytes; the guide is it without what only a request over handwriting needs.
#[test]
fn the_guide_is_the_prompt_without_marks_and_earlier_drawings() {
    let fnv = |text: &str| {
        text.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |h, b| {
            (h ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3)
        })
    };
    assert_eq!(
        (ink_prompt().len(), fnv(&ink_prompt())),
        (3170, 0xf1d9_dd60_bdf5_11b6)
    );
    let guide = drawing_guide();
    assert!(ink_prompt().starts_with(&guide));
    for word in ["AT", "NONE", "mark", "Mark", "earlier"] {
        assert!(!guide.contains(word), "{word}");
    }
    for word in [
        "SAY sentence",
        "T x y size text",
        "D x y",
        "SOFT",
        "near y 20",
    ] {
        assert!(guide.contains(word), "{word}");
    }
}
