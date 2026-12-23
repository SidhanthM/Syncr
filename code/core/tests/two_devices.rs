//! What one device does reaches the other, and neither gets stuck on it: a phone and a Mac, each a library of its own, joined by copies and
//! deltas as the link joins them (improve v2, the core's bug hunt).
mod common;
use common::*;
use std::sync::Arc;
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
    phone.library.delete_note(phone.id.clone()).unwrap();
    assert_eq!(phone.library.gone_notes().unwrap(), vec![phone.id.clone()]);
    phone.library.purge_note(phone.id.clone()).unwrap();
    assert!(phone.library.list_deleted_notes().unwrap().is_empty());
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
