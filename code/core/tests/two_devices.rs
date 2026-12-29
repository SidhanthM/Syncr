//! What one device does reaches the other, and neither gets stuck: phone and Mac libraries joined by copies and deltas as the
//! link joins them.
mod common;
use common::*;
use std::{collections::BTreeSet, sync::Arc};
use syncr_core::*;

struct Device {
    root: tempfile::TempDir,
    library: Arc<SyncrLibrary>,
    note: Option<Arc<Note>>,
    id: NoteId,
}

impl Device {
    fn note(&self) -> &Arc<Note> {
        self.note.as_ref().unwrap()
    }
    fn file(&self) -> String {
        path(&self.root.path().join(new_id()))
    }
    fn copy(&self) -> String {
        let file = self.file();
        self.note().export_copy(file.clone()).unwrap();
        file
    }
    fn close(&mut self) {
        self.note().close_note().unwrap();
        self.note = None;
    }
    /// The phone takes the Mac's copy: it merges, and rebases when something of its own was refused.
    fn take(&mut self, copy: &str) {
        if self
            .note()
            .merge_copy(copy.into())
            .unwrap()
            .rejected
            .is_empty()
        {
            return;
        }
        self.close();
        self.library
            .rebase_onto_copy(self.id.clone(), copy.into())
            .unwrap();
        self.note = Some(self.library.open_note(self.id.clone()).unwrap());
    }
    fn live_strokes(&self) -> usize {
        self.note()
            .snapshot()
            .unwrap()
            .strokes
            .iter()
            .filter(|s| !s.tombstone)
            .count()
    }
    fn undo(&self) -> CoreResult<Receipt> {
        let s = self.note().snapshot().unwrap();
        let target_operation_id = s.undo_target.expect("an undo is offered");
        self.note().submit(Command {
            operation_id: new_id().into(),
            dependencies: s.undo_dependencies,
            body: CommandBody::Undo {
                target_operation_id,
            },
        })
    }
}

/// The Mac made the note; the phone installed it.
fn pair() -> (Device, Device, CreateNoteRequest) {
    let (root, library, request, note) = new_note("n");
    let id = request.note_id.clone();
    let mac = Device {
        root,
        library,
        note: Some(note),
        id: id.clone(),
    };
    let root = tempfile::tempdir().unwrap();
    let library = open_library(path(root.path())).unwrap();
    library.install_copy(mac.copy()).unwrap();
    let note = library.open_note(id.clone()).unwrap();
    (
        mac,
        Device {
            root,
            library,
            note: Some(note),
            id,
        },
        request,
    )
}

/// Both ways, as when the devices connect. Whether they then hold the same operations.
fn sync(mac: &Device, phone: &mut Device) -> bool {
    mac.note().merge_copy(phone.copy()).unwrap();
    phone.take(&mac.copy());
    mac.note().sync_digest().unwrap() == phone.note().sync_digest().unwrap()
}

fn stroke(request: &CreateNoteRequest) -> (MarkId, Command) {
    let mark_id: MarkId = new_id().into();
    let add = MarkMutation::AddStroke {
        mark_id: mark_id.clone(),
        sheet_id: request.first_sheet_id.clone(),
        samples: blob(),
        brush: brush(),
    };
    (
        mark_id,
        marks(vec![add], vec![request.operation_id.clone()]),
    )
}

fn erase(mark_id: &MarkId, head: &OperationId) -> Command {
    marks(
        vec![MarkMutation::DeleteStroke {
            mark_id: mark_id.clone(),
            base: base(head),
        }],
        vec![head.clone()],
    )
}

fn write_text(device: &Device, request: &CreateNoteRequest, text: &str) -> MarkId {
    let mark_id: MarkId = new_id().into();
    let style = TextStyle {
        size: BrushSize::Medium,
        colour: InkColour::Ink,
    };
    let add = MarkMutation::AddText {
        mark_id: mark_id.clone(),
        sheet_id: request.first_sheet_id.clone(),
        role: TextRole::Document,
        origin_x: 0.0,
        origin_y: 0.0,
        width: 1000.0,
        text: text.into(),
        style,
    };
    device
        .note()
        .submit(marks(vec![add], vec![request.operation_id.clone()]))
        .unwrap();
    mark_id
}

fn ask(device: &Device, block_id: &MarkId) {
    let block_head = device.note().snapshot().unwrap().text_blocks[0]
        .head
        .operation_id
        .clone();
    let input = AskThreadInput {
        block_id: block_id.clone(),
        block_head,
        start: 0,
        end: 5,
        thread_id: new_id().into(),
        question: "why?".into(),
        answer: Some("because".into()),
    };
    device
        .note()
        .submit(ask_thread_command(input).unwrap())
        .unwrap();
}

fn messages(device: &Device) -> Vec<usize> {
    companion_threads(device.note().snapshot().unwrap().companion_items)
        .iter()
        .map(|t| t.messages.len())
        .collect()
}

#[test]
fn undo_passes_over_a_step_the_other_device_changed() {
    let (mac, mut phone, request) = pair();
    let (_, a) = stroke(&request);
    let (b_id, b) = stroke(&request);
    phone.note().submit(a.clone()).unwrap();
    phone.note().submit(b.clone()).unwrap();
    assert!(sync(&mac, &mut phone));
    mac.note().submit(erase(&b_id, &b.operation_id)).unwrap();
    assert!(sync(&mac, &mut phone));
    // B is the Mac's now: the phone's Undo takes back A, offered and applied, and there is nothing further to undo.
    assert_eq!(
        phone.note().snapshot().unwrap().undo_target,
        Some(a.operation_id)
    );
    phone.undo().unwrap();
    assert_eq!(phone.live_strokes(), 0);
    assert_eq!(phone.note().snapshot().unwrap().undo_target, None);
    // The Mac replays the same undo, and it can be put back.
    assert!(sync(&mac, &mut phone));
    assert_eq!(mac.live_strokes(), 0);
    let s = phone.note().snapshot().unwrap();
    let redo = CommandBody::Redo {
        target_operation_id: s.redo_target.expect("a redo is offered"),
    };
    phone
        .note()
        .submit(Command {
            operation_id: new_id().into(),
            dependencies: s.redo_dependencies,
            body: redo,
        })
        .unwrap();
    assert!(sync(&mac, &mut phone));
    assert_eq!((phone.live_strokes(), mac.live_strokes()), (1, 1));
}

#[test]
fn a_whole_page_of_strokes_moves_in_one_step() {
    let (_root, _library, request, note) = new_note("n");
    let strokes: Vec<_> = (0..1024).map(|_| stroke(&request)).collect();
    for (_, add) in &strokes {
        note.submit(add.clone()).unwrap();
    }
    let transform = Affine {
        a: 1.0,
        b: 0.0,
        c: 0.0,
        d: 1.0,
        tx: 5.0,
        ty: 5.0,
    };
    let moves = strokes
        .iter()
        .map(|(id, add)| MarkMutation::TransformStroke {
            mark_id: id.clone(),
            base: base(&add.operation_id),
            transform: transform.clone(),
        });
    note.submit(marks(
        moves.collect(),
        strokes
            .iter()
            .map(|(_, add)| add.operation_id.clone())
            .collect(),
    ))
    .unwrap();
    assert!(
        note.snapshot()
            .unwrap()
            .strokes
            .iter()
            .all(|s| s.transform.tx == 5.0)
    );
}

#[test]
fn a_reply_reaches_the_other_device_though_the_thread_was_pinned_there() {
    let (mac, mut phone, request) = pair();
    let text = write_text(&mac, &request, "hello world");
    ask(&mac, &text);
    assert!(sync(&mac, &mut phone));
    let items = phone.note().snapshot().unwrap().companion_items;
    let root = items
        .iter()
        .find(|i| matches!(i.body, CompanionBody::MarginNote { .. }))
        .unwrap()
        .clone();
    let reply = CompanionBody::ThreadMessage {
        margin_id: root.id.clone(),
        order: 2,
        who: MessageWho::You,
        text: "and then?".into(),
        sources: vec![],
    };
    let mutations = vec![CompanionMutation {
        id: new_id().into(),
        base: Base::Absent,
        tombstone: false,
        body: reply,
    }];
    phone
        .note()
        .submit(Command {
            operation_id: new_id().into(),
            dependencies: vec![root.head.operation_id.clone()],
            body: CommandBody::CompanionMarks { mutations },
        })
        .unwrap();
    mac.note()
        .submit(margin_state_command(items, root.id, None, MarginState::Pinned).unwrap())
        .unwrap();
    assert!(sync(&mac, &mut phone));
    assert_eq!((messages(&mac), messages(&phone)), (vec![3], vec![3]));
}

/// What "Reply" stores: one message on the thread `root`, numbered `order`.
fn say(device: &Device, root: &CompanionItemView, order: u32, text: &str) -> CoreResult<Receipt> {
    let message = CompanionMutation {
        id: new_id().into(),
        base: Base::Absent,
        tombstone: false,
        body: CompanionBody::ThreadMessage {
            margin_id: root.id.clone(),
            order,
            who: MessageWho::You,
            text: text.into(),
            sources: vec![],
        },
    };
    device.note().submit(Command {
        operation_id: new_id().into(),
        dependencies: vec![root.head.operation_id.clone()],
        body: CommandBody::CompanionMarks {
            mutations: vec![message],
        },
    })
}

#[test]
fn replies_made_to_one_thread_on_both_devices_all_arrive_in_one_order() {
    let (mac, mut phone, request) = pair();
    let text = write_text(&mac, &request, "hello world");
    ask(&mac, &text);
    assert!(sync(&mac, &mut phone));
    let root = mac
        .note()
        .snapshot()
        .unwrap()
        .companion_items
        .into_iter()
        .find(|i| matches!(i.body, CompanionBody::MarginNote { .. }))
        .unwrap();
    // Both number from what they hold, so the numbers collide.
    say(&phone, &root, 2, "phone question").unwrap();
    say(&phone, &root, 3, "phone answer").unwrap();
    say(&mac, &root, 2, "mac question").unwrap();
    say(&mac, &root, 3, "mac answer").unwrap();
    let rejected = mac.note().merge_copy(phone.copy()).unwrap().rejected;
    assert!(rejected.is_empty(), "{rejected:?}");
    assert!(sync(&mac, &mut phone));
    let rows = |d: &Device| {
        companion_threads(d.note().snapshot().unwrap().companion_items)[0]
            .messages
            .iter()
            .map(|m| m.text.clone())
            .collect::<Vec<_>>()
    };
    // Equal numbers go by message ID, which is the order they were written in here.
    assert_eq!(
        rows(&mac),
        [
            "why?",
            "because",
            "phone question",
            "mac question",
            "phone answer",
            "mac answer"
        ]
    );
    assert_eq!(rows(&phone), rows(&mac));
    // A number taken is still refused for a reply made here.
    assert!(say(&mac, &root, 3, "again").is_err());
}

fn type_at(device: &Device, block_id: &MarkId, offset: u32, delete: u32, insert: &str) {
    let head = text_head(device);
    let splice = MarkMutation::SpliceText {
        mark_id: block_id.clone(),
        base: base(&head),
        offset,
        delete,
        insert: insert.into(),
    };
    device
        .note()
        .submit(marks(vec![splice], vec![head]))
        .unwrap();
}

fn text_head(device: &Device) -> OperationId {
    device.note().snapshot().unwrap().text_blocks[0]
        .head
        .operation_id
        .clone()
}

/// What each anchored thread hangs from, in the words now there, and whether they are gone.
fn passages(device: &Device) -> Vec<(String, bool)> {
    let s = device.note().snapshot().unwrap();
    s.companion_items
        .iter()
        .filter_map(|v| match &v.body {
            CompanionBody::Anchor {
                target:
                    AnchorTarget::Text {
                        start,
                        end,
                        detached,
                        ..
                    },
                ..
            } => Some((
                s.text_blocks[0].text[*start as usize..*end as usize].to_owned(),
                *detached,
            )),
            _ => None,
        })
        .collect()
}

#[test]
fn an_answer_reaches_the_other_device_and_its_words_though_the_text_was_edited_there() {
    for asked_on_phone in [true, false] {
        let (mut mac, mut phone, request) = pair();
        let text = write_text(&mac, &request, "hello world");
        assert!(sync(&mac, &mut phone));
        let (asks, types) = if asked_on_phone {
            (&phone, &mac)
        } else {
            (&mac, &phone)
        };
        ask(asks, &text); // about "hello"
        type_at(types, &text, 0, 0, "oh, ");
        type_at(types, &text, 15, 0, "!");
        type_at(types, &text, 9, 6, "you");
        types.undo().unwrap();
        assert!(sync(&mac, &mut phone), "both hold the same operations");
        assert_eq!(messages(&mac), messages(&phone));
        assert_eq!(passages(&mac), [("hello".to_owned(), false)]);
        // The same place on both, and again once the note is read back from its log.
        let items = mac.note().snapshot().unwrap().companion_items;
        assert_eq!(phone.note().snapshot().unwrap().companion_items, items);
        mac.close();
        mac.note = Some(mac.library.open_note(mac.id.clone()).unwrap());
        assert_eq!(mac.note().snapshot().unwrap().companion_items, items);
    }
}

#[test]
fn an_answer_about_words_since_deleted_still_arrives() {
    let (mac, mut phone, request) = pair();
    let text = write_text(&mac, &request, "hello world");
    assert!(sync(&mac, &mut phone));
    ask(&phone, &text);
    type_at(&mac, &text, 0, 6, "");
    assert!(sync(&mac, &mut phone));
    assert_eq!(passages(&mac), [(String::new(), true)]);
    assert_eq!(passages(&phone), passages(&mac));
    assert_eq!(messages(&mac), messages(&phone));
    // An anchor that names no edit of its text is still refused.
    let mut wrong = ask_thread_command(AskThreadInput {
        block_id: text.clone(),
        block_head: text_head(&mac),
        start: 0,
        end: 5,
        thread_id: new_id().into(),
        question: "why?".into(),
        answer: None,
    })
    .unwrap();
    wrong.dependencies = vec![request.operation_id.clone()];
    assert!(mac.note().submit(wrong).is_err());
}

#[test]
fn undoing_an_edit_that_met_an_answer_puts_the_answer_back_on_both() {
    // The words asked about go, whole or in part, and come back; before the devices meet, or after.
    for (offset, delete, met_first) in [(0, 6, true), (0, 6, false), (3, 4, true), (3, 4, false)] {
        let (mut mac, mut phone, request) = pair();
        let text = write_text(&mac, &request, "hello world");
        assert!(sync(&mac, &mut phone));
        ask(&phone, &text); // about "hello"
        type_at(&mac, &text, offset, delete, "");
        if met_first {
            assert!(sync(&mac, &mut phone));
        }
        mac.undo().unwrap();
        assert!(sync(&mac, &mut phone));
        assert_eq!(passages(&phone), [("hello".to_owned(), false)]);
        assert_eq!(passages(&mac), passages(&phone));
        mac.close();
        mac.note = Some(mac.library.open_note(mac.id.clone()).unwrap());
        assert_eq!(passages(&mac), passages(&phone));
    }
}

#[test]
fn a_phone_that_takes_no_copies_can_be_told_which_strokes_changed() {
    let (mac, mut phone, request) = pair();
    let strokes: Vec<_> = (0..4).map(|_| stroke(&request)).collect();
    for (_, add) in &strokes {
        phone.note().submit(add.clone()).unwrap();
    }
    assert!(sync(&mac, &mut phone));
    // The strokes that are not where a phone with `heads` still shows them, as the Mac app works it out.
    let gone = |heads| {
        let now = mac.note().snapshot().unwrap().strokes;
        let places = mac.library.note_stroke_places(mac.id.clone(), heads);
        let mut gone = places.unwrap();
        gone.retain(|p| {
            let there = now.iter().find(|s| s.id == p.mark_id && !s.tombstone);
            there.is_none_or(|s| s.transform != p.transform)
        });
        gone.into_iter().map(|p| p.mark_id).collect::<BTreeSet<_>>()
    };
    let heads = phone.note().sync_heads().unwrap();
    assert_eq!(gone(heads.clone()), [].into());
    // On the Mac: one is erased, one moved, one erased and brought back, and one written and erased.
    std::thread::sleep(std::time::Duration::from_millis(3));
    let [a, b, c, _] = &strokes[..] else {
        unreachable!()
    };
    mac.note().submit(erase(&a.0, &a.1.operation_id)).unwrap();
    let transform = Affine {
        a: 1.0,
        b: 0.0,
        c: 0.0,
        d: 1.0,
        tx: 5.0,
        ty: 0.0,
    };
    let shift = MarkMutation::TransformStroke {
        mark_id: b.0.clone(),
        base: base(&b.1.operation_id),
        transform,
    };
    mac.note()
        .submit(marks(vec![shift], vec![b.1.operation_id.clone()]))
        .unwrap();
    mac.note().submit(erase(&c.0, &c.1.operation_id)).unwrap();
    mac.undo().unwrap();
    let (late, add) = stroke(&request);
    mac.note().submit(add.clone()).unwrap();
    assert_eq!(gone(heads.clone()), [a.0.clone(), b.0.clone()].into());
    mac.note().submit(erase(&late, &add.operation_id)).unwrap();
    let all: BTreeSet<_> = [a.0.clone(), b.0.clone(), late].into();
    assert_eq!(gone(heads), all);
    // A phone without the note shows only what it drew itself, and hears of the same strokes.
    assert_eq!(gone(vec![]), all);
}

#[test]
fn a_stroke_whose_id_was_made_before_the_last_one_is_still_sent() {
    let (mac, mut phone, request) = pair();
    let text = write_text(&mac, &request, "hello world");
    assert!(sync(&mac, &mut phone));
    std::thread::sleep(std::time::Duration::from_millis(3));
    let (_, early) = stroke(&request);
    std::thread::sleep(std::time::Duration::from_millis(3));
    ask(&phone, &text);
    assert!(sync(&mac, &mut phone));
    phone.note().submit(early).unwrap();
    let file = phone.file();
    let delta = phone
        .note()
        .export_delta(mac.note().sync_heads().unwrap(), file.clone())
        .unwrap();
    assert!(delta.anchored && delta.operations >= 1);
    assert!(mac.note().merge_delta(file).unwrap().complete);
    assert_eq!(mac.live_strokes(), 1);
}

#[test]
fn a_note_gone_for_good_is_still_known_as_deleted_and_leaves_no_copy() {
    let (mac, mut phone, request) = pair();
    let (id, add) = stroke(&request);
    mac.note().submit(add.clone()).unwrap();
    assert!(sync(&mac, &mut phone));
    // Five conflicts: each keeps a whole copy of the note from before it, and only the newest few stay.
    for _ in 0..5 {
        let head = phone
            .note()
            .snapshot()
            .unwrap()
            .strokes
            .iter()
            .find(|s| s.id == id)
            .unwrap()
            .head
            .operation_id
            .clone();
        for (device, tx) in [(&mac, 1.0), (&phone, 2.0)] {
            let transform = Affine {
                a: 1.0,
                b: 0.0,
                c: 0.0,
                d: 1.0,
                tx,
                ty: 0.0,
            };
            device
                .note()
                .submit(marks(
                    vec![MarkMutation::TransformStroke {
                        mark_id: id.clone(),
                        base: base(&head),
                        transform,
                    }],
                    vec![head.clone()],
                ))
                .unwrap();
        }
        assert!(sync(&mac, &mut phone));
        std::thread::sleep(std::time::Duration::from_millis(2));
    }
    let backups = || {
        std::fs::read_dir(phone.root.path().join(".backups"))
            .unwrap()
            .count()
    };
    assert_eq!(backups(), 3);
    phone.note().close_note().unwrap();
    assert!(phone.library.gone_notes().unwrap().is_empty());
    phone.library.delete_note_forever(phone.id.clone()).unwrap();
    assert_eq!(phone.library.gone_notes().unwrap(), vec![phone.id.clone()]);
    assert_eq!(backups(), 0);
}

#[test]
fn a_merged_edit_keeps_the_time_it_was_made() {
    let (mac, mut phone, request) = pair();
    phone.note().submit(stroke(&request).1).unwrap();
    let made = phone.library.list_notes().unwrap()[0].modified_at_ms;
    std::thread::sleep(std::time::Duration::from_millis(300));
    assert!(sync(&mac, &mut phone));
    let there = mac.library.list_notes().unwrap()[0].modified_at_ms;
    // Its ID was made a moment before it was committed; the sync came 300 ms after.
    assert!(
        (0..60_000).contains(&(made - there)),
        "the Mac dates it {} ms later",
        there - made
    );
}

fn text_of(device: &Device) -> String {
    device.note().snapshot().unwrap().text_blocks[0]
        .text
        .clone()
}

#[test]
fn undo_never_takes_the_other_devices_words() {
    let (mut mac, mut phone, request) = pair();
    let text = write_text(&mac, &request, "hello world");
    assert!(sync(&mac, &mut phone));
    type_at(&phone, &text, 0, 0, "abc ");
    assert!(sync(&mac, &mut phone));
    type_at(&mac, &text, 0, 0, "Mac wrote this. ");
    assert!(sync(&mac, &mut phone));
    let written = text_of(&phone);
    type_at(&phone, &text, written.len() as u32, 0, "!");
    type_at(&phone, &text, written.len() as u32 + 1, 0, "?");
    // What was typed since the Mac's words goes and comes back; what was typed before them stays, however often Undo is pressed.
    phone.undo().unwrap();
    phone.undo().unwrap();
    assert_eq!(text_of(&phone), written);
    let s = phone.note().snapshot().unwrap();
    assert_eq!(s.undo_target, None);
    phone
        .note()
        .submit(Command {
            operation_id: new_id().into(),
            dependencies: s.redo_dependencies,
            body: CommandBody::Redo {
                target_operation_id: s.redo_target.expect("a redo is offered"),
            },
        })
        .unwrap();
    assert_eq!(text_of(&phone), format!("{written}!"));
    // The same once the note is read again, and on the Mac.
    phone.close();
    phone.note = Some(phone.library.open_note(phone.id.clone()).unwrap());
    phone.undo().unwrap();
    assert_eq!(phone.note().snapshot().unwrap().undo_target, None);
    assert!(sync(&mac, &mut phone));
    assert_eq!(text_of(&mac), written);
    // The same rule for a stroke: moved here, moved there, moved here again.
    let (id, add) = stroke(&request);
    phone.note().submit(add.clone()).unwrap();
    let shift = |device: &Device, base_id: &OperationId, tx: f64| {
        let transform = Affine {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            tx,
            ty: 0.0,
        };
        let moved = MarkMutation::TransformStroke {
            mark_id: id.clone(),
            base: base(base_id),
            transform,
        };
        let command = marks(vec![moved], vec![base_id.clone()]);
        device.note().submit(command.clone()).unwrap();
        command.operation_id
    };
    assert!(sync(&mac, &mut phone));
    let there = shift(&mac, &add.operation_id, 5.0);
    assert!(sync(&mac, &mut phone));
    shift(&phone, &there, 9.0);
    phone.undo().unwrap();
    let s = phone.note().snapshot().unwrap();
    assert_eq!(s.strokes.last().unwrap().transform.tx, 5.0);
    assert_eq!(s.undo_target, None);
    mac.close();
    mac.note = Some(mac.library.open_note(mac.id.clone()).unwrap());
    assert!(sync(&mac, &mut phone));
}

/// Reads the note again with its stored projection, which holds all of the log, changed to what another build would have left.
fn stored_by_another_build(device: &mut Device, reshape: impl Fn(&mut serde_json::Value)) {
    let copy = rusqlite::Connection::open(device.copy()).unwrap();
    let state: String = copy
        .query_row("SELECT state FROM document", [], |r| r.get(0))
        .unwrap();
    let mut state: serde_json::Value = serde_json::from_str(&state).unwrap();
    reshape(&mut state);
    device.close();
    let file = doc_file(device.root.path(), &device.id);
    rusqlite::Connection::open(file)
        .unwrap()
        .execute("UPDATE document SET state=?1", [state.to_string()])
        .unwrap();
    device.note = Some(device.library.open_note(device.id.clone()).unwrap());
}

/// As a build before `since` left it: what that build did not know is missing.
fn as_an_older_build_left_it(device: &mut Device) {
    stored_by_another_build(device, |state| {
        assert_eq!(
            state.as_object_mut().unwrap().remove("knows_since"),
            Some(true.into())
        );
        for history in state["histories"].as_object_mut().unwrap().values_mut() {
            let h = history.as_object_mut().unwrap();
            h.remove("since");
            h.remove("steps");
            for stack in ["undo", "redo"] {
                if let Some(steps) = h.get_mut(stack).and_then(|v| v.as_array_mut()) {
                    for step in steps {
                        step.as_object_mut().unwrap().remove("order");
                    }
                }
            }
        }
    });
}

/// A build kept `since` as operation IDs. An unreadable projection must not keep the whole library from opening, so it is
/// rebuilt from the log.
#[test]
fn a_projection_in_an_unknown_shape_is_made_again_from_the_log() {
    let (mac, mut phone, request) = pair();
    let text = write_text(&mac, &request, "hello");
    assert!(sync(&mac, &mut phone));
    type_at(&phone, &text, 0, 0, "abc ");
    assert!(sync(&mac, &mut phone));
    type_at(&mac, &text, 0, 0, "Mac. ");
    assert!(sync(&mac, &mut phone));
    let written = text_of(&phone);
    type_at(&phone, &text, written.len() as u32, 0, "!");
    let want = phone.note().snapshot().unwrap();
    let kept = std::cell::Cell::new(0);
    stored_by_another_build(&mut phone, |state| {
        for history in state["histories"].as_object_mut().unwrap().values_mut() {
            for first in (history.get_mut("since").and_then(|v| v.as_object_mut()))
                .into_iter()
                .flat_map(|since| since.values_mut())
            {
                *first = String::from("01MAFYK42NMVRSWS77PSWYTFV6").into();
                kept.set(kept.get() + 1);
            }
        }
    });
    assert!(kept.get() > 0, "the note has steps that stop at the Mac's");
    assert_eq!(phone.library.list_notes().unwrap().len(), 1);
    let s = phone.note().snapshot().unwrap();
    assert_eq!(s.text_blocks, want.text_blocks);
    assert_eq!(
        (s.local_sequence, s.undo_target),
        (want.local_sequence, want.undo_target)
    );
    // Undo still stops at the Mac's words.
    phone.undo().unwrap();
    assert_eq!(text_of(&phone), written);
    assert_eq!(phone.note().snapshot().unwrap().undo_target, None);
    assert!(sync(&mac, &mut phone));
}

#[test]
fn a_note_from_an_older_build_offers_no_undo_that_takes_the_others_words() {
    let (mac, mut phone, request) = pair();
    let text = write_text(&mac, &request, "hello world");
    assert!(sync(&mac, &mut phone));
    let (_, first) = stroke(&request);
    let (_, second) = stroke(&request);
    phone.note().submit(first.clone()).unwrap();
    type_at(&phone, &text, 0, 0, "abc ");
    assert!(sync(&mac, &mut phone));
    type_at(&mac, &text, 0, 0, "Mac wrote this. ");
    assert!(sync(&mac, &mut phone));
    let written = text_of(&phone);
    phone.note().submit(second.clone()).unwrap();
    let CommandBody::Marks { mutations } = &second.body else {
        unreachable!()
    };
    let MarkMutation::AddStroke { mark_id, .. } = &mutations[0] else {
        unreachable!()
    };
    let gone = erase(mark_id, &second.operation_id);
    phone.note().submit(gone).unwrap();
    type_at(&phone, &text, written.len() as u32, 0, "!");
    as_an_older_build_left_it(&mut phone);
    // The last typing and both stroke steps (phone only) go; older typing stays, as the Mac's words stand on it.
    phone.undo().unwrap();
    assert_eq!(text_of(&phone), written);
    assert_eq!(phone.live_strokes(), 1);
    phone.undo().unwrap();
    assert_eq!(phone.live_strokes(), 2);
    phone.undo().unwrap();
    let s = phone.note().snapshot().unwrap();
    assert_eq!(s.undo_target, Some(first.operation_id));
    phone.undo().unwrap();
    assert_eq!(phone.live_strokes(), 0);
    assert_eq!(phone.note().snapshot().unwrap().undo_target, None);
    assert!(sync(&mac, &mut phone));
    assert_eq!(text_of(&mac), written);
}

#[test]
fn what_was_undone_in_an_older_build_is_redone_in_order() {
    let (mac, mut phone, request) = pair();
    let text = write_text(&mac, &request, "hello");
    assert!(sync(&mac, &mut phone));
    type_at(&phone, &text, 0, 0, "a");
    assert!(sync(&mac, &mut phone));
    type_at(&mac, &text, 0, 0, "Mac. ");
    assert!(sync(&mac, &mut phone));
    let end = text_of(&phone).len() as u32;
    type_at(&phone, &text, end, 0, "b");
    type_at(&phone, &text, end + 1, 0, "c");
    phone.undo().unwrap();
    phone.undo().unwrap();
    as_an_older_build_left_it(&mut phone);
    let s = phone.note().snapshot().unwrap();
    assert_eq!(s.undo_target, None, "the Mac may have typed after it");
    for expected in ["Mac. ahellob", "Mac. ahellobc"] {
        let s = phone.note().snapshot().unwrap();
        let redo = Command {
            operation_id: new_id().into(),
            dependencies: s.redo_dependencies,
            body: CommandBody::Redo {
                target_operation_id: s.redo_target.unwrap(),
            },
        };
        phone.note().submit(redo).unwrap();
        assert_eq!(text_of(&phone), expected);
    }
}

#[test]
fn a_step_under_one_that_is_out_of_reach_is_not_undone_without_it() {
    let (mac, mut phone, request) = pair();
    let text = write_text(&mac, &request, "hello");
    assert!(sync(&mac, &mut phone));
    let (untouched, alone) = stroke(&request);
    phone.note().submit(alone).unwrap();
    type_at(&phone, &text, 5, 0, " world");
    // One step writes words before those and draws a stroke, and the Mac erases the stroke.
    let (drawn, mut both) = stroke(&request);
    let head = phone.note().snapshot().unwrap().text_blocks[0].head.clone();
    let CommandBody::Marks { mutations } = &mut both.body else {
        unreachable!()
    };
    mutations.push(MarkMutation::SpliceText {
        mark_id: text.clone(),
        base: base(&head.operation_id),
        offset: 0,
        delete: 0,
        insert: "Oh, ".into(),
    });
    both.dependencies.push(head.operation_id);
    phone.note().submit(both.clone()).unwrap();
    assert!(sync(&mac, &mut phone));
    mac.note()
        .submit(erase(&drawn, &both.operation_id))
        .unwrap();
    assert!(sync(&mac, &mut phone));
    // " world" is not where it was typed any more; the stroke from before is the phone's alone.
    phone.undo().unwrap();
    assert_eq!(text_of(&phone), "Oh, hello world");
    let s = phone.note().snapshot().unwrap();
    assert!((s.strokes.iter()).any(|v| v.id == untouched && v.tombstone));
    assert_eq!(s.undo_target, None);
}

#[test]
fn a_change_after_a_pad_stroke_from_a_faster_clock_counts_as_known() {
    if !alone("a_change_after_a_pad_stroke_from_a_faster_clock_counts_as_known") {
        return;
    }
    let (mac, mut phone, request) = pair();
    let (a, add) = stroke(&request);
    mac.note().submit(add.clone()).unwrap();
    // The Mac stores a pad stroke under the phone's ID, seconds ahead; a stroke is erased here; the phone syncs by Wi-Fi.
    let (_, mut pad) = stroke(&request);
    let ahead = ulid::Ulid::from_parts(
        ulid::Ulid::generate().timestamp_ms() + 5_000,
        ulid::Ulid::generate().random(),
    );
    pad.operation_id = ahead.to_string().into();
    mac.note().submit(pad).unwrap();
    mac.note().submit(erase(&a, &add.operation_id)).unwrap();
    assert!(sync(&mac, &mut phone));
    let heads = phone.note().sync_heads().unwrap();
    let places = mac.library.note_stroke_places(mac.id.clone(), heads);
    assert!(places.unwrap().iter().all(|p| p.mark_id != a));
}

#[test]
fn undo_still_stops_at_the_others_words_past_a_two_hour_clock_jump() {
    let (mac, mut phone, request) = pair();
    let text = write_text(&mac, &request, "hello world");
    assert!(sync(&mac, &mut phone));
    // Phone types with a clock two hours ahead (past ids_follow's 1h cap), then the clock is corrected before its next edit.
    let head = phone.note().snapshot().unwrap().text_blocks[0].head.clone();
    let ahead = ulid::Ulid::from_parts(
        ulid::Ulid::generate().timestamp_ms() + 2 * 60 * 60 * 1_000,
        ulid::Ulid::generate().random(),
    );
    let mut jumped = marks(
        vec![MarkMutation::SpliceText {
            mark_id: text.clone(),
            base: base(&head.operation_id),
            offset: 0,
            delete: 0,
            insert: "abc ".into(),
        }],
        vec![head.operation_id],
    );
    jumped.operation_id = ahead.to_string().into();
    phone.note().submit(jumped).unwrap();
    assert!(sync(&mac, &mut phone));
    type_at(&mac, &text, 0, 0, "Mac wrote this. ");
    assert!(sync(&mac, &mut phone));
    let written = text_of(&phone);
    type_at(&phone, &text, written.len() as u32, 0, "!");
    // The newest edit has a smaller ULID than the jumped one, yet Undo must still stop after taking "!" back.
    phone.undo().unwrap();
    assert_eq!(text_of(&phone), written);
    assert_eq!(phone.note().snapshot().unwrap().undo_target, None);
    assert!(sync(&mac, &mut phone));
    assert_eq!(text_of(&mac), written);
}

#[test]
fn a_huge_anchor_offset_on_a_missed_edit_is_refused_without_overflow() {
    let (_root, _library, request, note) = new_note("n");
    let block_id: MarkId = new_id().into();
    let add = marks(
        vec![MarkMutation::AddText {
            mark_id: block_id.clone(),
            sheet_id: request.first_sheet_id.clone(),
            role: TextRole::Document,
            origin_x: 0.0,
            origin_y: 0.0,
            width: 1400.0,
            text: "hello".into(),
            style: TextStyle {
                size: BrushSize::Medium,
                colour: InkColour::Ink,
            },
        }],
        vec![request.operation_id.clone()],
    );
    let first_head = add.operation_id.clone();
    note.submit(add).unwrap();
    // Another edit lands on the text block after the anchor's dependency so `move_passage` runs on the missed edit.
    note.submit(marks(
        vec![MarkMutation::SpliceText {
            mark_id: block_id.clone(),
            base: base(&first_head),
            offset: 0,
            delete: 0,
            insert: "Oh, ".into(),
        }],
        vec![first_head.clone()],
    ))
    .unwrap();
    let bad_anchor = Command {
        operation_id: new_id().into(),
        dependencies: vec![first_head],
        body: CommandBody::CompanionMarks {
            mutations: vec![CompanionMutation {
                id: new_id().into(),
                base: Base::Absent,
                tombstone: false,
                body: CompanionBody::Anchor {
                    target: AnchorTarget::Text {
                        block_id,
                        start: u32::MAX - 2,
                        end: u32::MAX,
                        detached: false,
                    },
                    began: None,
                },
            }],
        },
    };
    assert!(matches!(
        note.submit_agent(bad_anchor),
        Err(CoreError::InvalidInput { .. })
    ));
}
