//! SYNO v1 canonical operation bytes: the identity of an operation for idempotency
//! (an ID retried with different bytes is an `IdCollision`). Never JSON equality. The
//! byte grammar is in README.md; any change here breaks every stored operation.
use crate::{error::limit, ink::samples::MAX_SAMPLE_BYTES, *};

/// Budget for everything except sample bytes: prefix, tags, counts, strings, lengths. Room for the most marks one command may change
/// (1,024), each an operation of its own to depend on.
const MAX_METADATA_BYTES: usize = 256 * 1024;
/// One name, title or label.
const MAX_STRING_BYTES: usize = 64 * 1024 - 1;
const PREFIX: &[u8] = b"SYNO\x01\x00";

struct Encoder {
    bytes: Vec<u8>,
    metadata: usize,
    samples: usize,
    text: usize,
}
impl Encoder {
    fn new() -> Self {
        Self {
            bytes: PREFIX.to_vec(),
            metadata: PREFIX.len(),
            samples: 0,
            text: 0,
        }
    }
    fn raw(&mut self, bytes: &[u8]) {
        self.bytes.extend_from_slice(bytes);
        self.metadata += bytes.len();
    }
    fn tag(&mut self, tag: u8) {
        self.raw(&[tag]);
    }
    fn length(&mut self, len: usize) -> CoreResult<()> {
        let len = u32::try_from(len).map_err(|_| limit("Operation exceeds size limit"))?;
        self.raw(&len.to_le_bytes());
        Ok(())
    }
    fn string(&mut self, value: &str) -> CoreResult<()> {
        if value.len() > MAX_STRING_BYTES
            || self.metadata.saturating_add(4).saturating_add(value.len()) > MAX_METADATA_BYTES
        {
            return Err(limit("Operation metadata exceeds its size limit"));
        }
        self.length(value.len())?;
        self.raw(value.as_bytes());
        Ok(())
    }
    fn blob(&mut self, value: &[u8]) -> CoreResult<()> {
        self.length(value.len())?;
        self.samples = self
            .samples
            .checked_add(value.len())
            .ok_or_else(|| limit("Gesture samples exceed size limit"))?;
        if self.samples > MAX_SAMPLE_BYTES {
            return Err(limit("Gesture samples exceed 16 MiB"));
        }
        self.bytes.extend_from_slice(value);
        Ok(())
    }
    fn text(&mut self, value: &str) -> CoreResult<()> {
        if value.len() > crate::model::text::MAX_TEXT_BYTES {
            return Err(limit("Text exceeds 1 MiB"));
        }
        self.text = self.text.saturating_add(value.len());
        if self.text > crate::model::text::MAX_GESTURE_TEXT_BYTES {
            return Err(limit("Gesture text exceeds 16 MiB"));
        }
        self.length(value.len())?;
        self.bytes.extend_from_slice(value.as_bytes());
        Ok(())
    }
    fn text_style(&mut self, style: &TextStyle) {
        self.tag(crate::ink::brush::size_tag(&style.size));
        self.tag(crate::ink::brush::colour_tag(&style.colour));
    }
    /// Exact IEEE bits: -0.0 and 0.0 are different operations.
    fn affine(&mut self, t: &Affine) {
        for v in [t.a, t.b, t.c, t.d, t.tx, t.ty] {
            self.raw(&v.to_bits().to_le_bytes());
        }
    }
    fn optional(&mut self, value: Option<&str>) -> CoreResult<()> {
        match value {
            None => self.tag(0),
            Some(value) => {
                self.tag(1);
                self.string(value)?;
            }
        }
        Ok(())
    }
    /// IEEE bits, like transforms: -0.0 and 0.0 are different operations.
    fn f32s(&mut self, values: &[f32]) {
        for v in values {
            self.raw(&v.to_bits().to_le_bytes());
        }
    }
    fn rgba(&mut self, value: &Option<Rgba>) {
        match value {
            None => self.tag(0),
            Some(c) => {
                self.tag(1);
                self.raw(&[c.r, c.g, c.b, c.a]);
            }
        }
    }
    fn optional_f32(&mut self, value: Option<f32>) {
        match value {
            None => self.tag(0),
            Some(v) => {
                self.tag(1);
                self.f32s(&[v]);
            }
        }
    }
    fn pattern(&mut self, pattern: PagePattern) {
        self.tag(match pattern {
            PagePattern::None => 0,
            PagePattern::Lines => 1,
            PagePattern::Dots => 2,
            PagePattern::Grid => 3,
        });
    }
    fn base(&mut self, base: &Base) -> CoreResult<()> {
        match base {
            Base::Absent => self.tag(0),
            Base::Operation { operation_id } => {
                self.tag(1);
                self.string(operation_id.as_str())?;
            }
            Base::Confirmed { revision } => {
                self.tag(2);
                self.raw(&revision.to_le_bytes());
            }
        }
        Ok(())
    }
    fn brush(&mut self, brush: &Brush) {
        let mut bytes = Vec::with_capacity(crate::ink::brush::MAX_BRUSH_BYTES);
        crate::ink::brush::encode(brush, &mut bytes);
        self.raw(&bytes);
    }
    fn companion_mutation(&mut self, m: &CompanionMutation) -> CoreResult<()> {
        self.string(m.id.as_str())?;
        self.base(&m.base)?;
        self.tag(u8::from(m.tombstone));
        let json = serde_json::to_string(&m.body)
            .map_err(|_| crate::error::invalid("Invalid companion body"))?;
        self.text(&json)
    }
    fn mutation(&mut self, m: &MarkMutation) -> CoreResult<()> {
        match m {
            MarkMutation::SetCompanionItem { mutation } => {
                self.tag(17);
                self.companion_mutation(mutation)?;
            }
            MarkMutation::AddStroke {
                mark_id,
                sheet_id,
                samples,
                brush,
            } => {
                self.tag(0);
                self.string(mark_id.as_str())?;
                self.string(sheet_id.as_str())?;
                self.blob(samples)?;
                self.brush(brush);
            }
            MarkMutation::DeleteStroke { mark_id, base } => {
                self.tag(1);
                self.string(mark_id.as_str())?;
                self.base(base)?;
            }
            MarkMutation::RestoreStroke { mark_id, base } => {
                self.tag(2);
                self.string(mark_id.as_str())?;
                self.base(base)?;
            }
            MarkMutation::TransformStroke {
                mark_id,
                base,
                transform,
            } => {
                self.tag(3);
                self.string(mark_id.as_str())?;
                self.base(base)?;
                self.affine(transform);
            }
            MarkMutation::RestyleStroke {
                mark_id,
                base,
                brush,
            } => {
                self.tag(4);
                self.string(mark_id.as_str())?;
                self.base(base)?;
                self.brush(brush);
            }
            MarkMutation::AddText {
                mark_id,
                sheet_id,
                role,
                origin_x,
                origin_y,
                width,
                text,
                style,
            } => {
                self.tag(5);
                self.string(mark_id.as_str())?;
                self.string(sheet_id.as_str())?;
                self.tag(match role {
                    TextRole::Document => 0,
                    TextRole::Free => 1,
                });
                for value in [origin_x, origin_y, width] {
                    self.raw(&value.to_bits().to_le_bytes());
                }
                self.text(text)?;
                self.text_style(style);
            }
            MarkMutation::SpliceText {
                mark_id,
                base,
                offset,
                delete,
                insert,
            } => {
                self.tag(6);
                self.string(mark_id.as_str())?;
                self.base(base)?;
                self.raw(&offset.to_le_bytes());
                self.raw(&delete.to_le_bytes());
                self.text(insert)?;
            }
            MarkMutation::SetTextWidth {
                mark_id,
                base,
                width,
            } => {
                self.tag(7);
                self.string(mark_id.as_str())?;
                self.base(base)?;
                self.raw(&width.to_bits().to_le_bytes());
            }
            MarkMutation::DeleteText { mark_id, base }
            | MarkMutation::RestoreText { mark_id, base } => {
                self.tag(if matches!(m, MarkMutation::DeleteText { .. }) {
                    8
                } else {
                    9
                });
                self.string(mark_id.as_str())?;
                self.base(base)?;
            }
            MarkMutation::TransformText {
                mark_id,
                base,
                transform,
            } => {
                self.tag(10);
                self.string(mark_id.as_str())?;
                self.base(base)?;
                self.affine(transform);
            }
            MarkMutation::RestyleText {
                mark_id,
                base,
                style,
            } => {
                self.tag(11);
                self.string(mark_id.as_str())?;
                self.base(base)?;
                self.text_style(style);
            }
            MarkMutation::AddPage {
                sheet_id,
                after,
                width,
                height,
            } => {
                self.tag(12);
                self.string(sheet_id.as_str())?;
                self.optional(after.as_ref().map(SheetId::as_str))?;
                self.f32s(&[*width, *height]);
            }
            MarkMutation::ResizePage {
                sheet_id,
                base,
                width,
                height,
            } => {
                self.tag(13);
                self.string(sheet_id.as_str())?;
                self.base(base)?;
                self.f32s(&[*width, *height]);
            }
            MarkMutation::MovePage {
                sheet_id,
                base,
                after,
            } => {
                self.tag(14);
                self.string(sheet_id.as_str())?;
                self.base(base)?;
                self.optional(after.as_ref().map(SheetId::as_str))?;
            }
            MarkMutation::DeletePage { sheet_id, base }
            | MarkMutation::RestorePage { sheet_id, base } => {
                self.tag(if matches!(m, MarkMutation::DeletePage { .. }) {
                    15
                } else {
                    16
                });
                self.string(sheet_id.as_str())?;
                self.base(base)?;
            }
        }
        Ok(())
    }
    fn image_placement(&mut self, placement: &ImagePlacement) -> CoreResult<()> {
        match placement {
            ImagePlacement::Canvas {
                sheet_id,
                x,
                y,
                width,
                height,
            } => {
                self.tag(0);
                self.string(sheet_id.as_str())?;
                for v in [x, y, width, height] {
                    self.raw(&v.to_bits().to_le_bytes());
                }
            }
            ImagePlacement::Text {
                anchor_id,
                width,
                height,
            } => {
                self.tag(1);
                self.string(anchor_id.as_str())?;
                for v in [width, height] {
                    self.raw(&v.to_bits().to_le_bytes());
                }
            }
        }
        Ok(())
    }
    fn image_mutation(&mut self, mutation: &ImageMutation) -> CoreResult<()> {
        match mutation {
            ImageMutation::Add {
                image_id,
                bytes,
                media_type,
                pixel_width,
                pixel_height,
                placement,
            } => {
                self.tag(0);
                self.string(image_id.as_str())?;
                self.blob(bytes)?;
                self.tag(match media_type {
                    ImageMediaType::Png => 0,
                    ImageMediaType::Jpeg => 1,
                });
                self.raw(&pixel_width.to_le_bytes());
                self.raw(&pixel_height.to_le_bytes());
                self.image_placement(placement)?;
            }
            ImageMutation::Delete { image_id, base }
            | ImageMutation::Restore { image_id, base }
            | ImageMutation::MarkSeen { image_id, base } => {
                self.tag(match mutation {
                    ImageMutation::Delete { .. } => 1,
                    ImageMutation::Restore { .. } => 2,
                    _ => 4,
                });
                self.string(image_id.as_str())?;
                self.base(base)?;
            }
            ImageMutation::Move {
                image_id,
                base,
                placement,
            } => {
                self.tag(3);
                self.string(image_id.as_str())?;
                self.base(base)?;
                self.image_placement(placement)?;
            }
        }
        Ok(())
    }
    fn finish(self) -> CoreResult<Vec<u8>> {
        if self.metadata > MAX_METADATA_BYTES {
            return Err(limit("Operation metadata exceeds its size limit"));
        }
        Ok(self.bytes)
    }
}
/// The creation tag. 4: the five strings, the initial notebook and a kind byte (Note 0, Canvas 1).
const CREATION: u8 = 4;
/// A creation's identity: a retry matches only the same bytes.
pub(crate) fn creation(request: &CreateNoteRequest, author: &AuthorId) -> CoreResult<Vec<u8>> {
    let mut e = Encoder::new();
    e.tag(CREATION);
    for s in [
        request.note_id.as_str(),
        author.as_str(),
        request.operation_id.as_str(),
        request.first_sheet_id.as_str(),
        &request.title,
    ] {
        e.string(s)?;
    }
    e.optional(request.notebook.as_deref())?;
    e.tag(match request.kind {
        NoteKind::Note => 0,
        NoteKind::Canvas => 1,
    });
    e.finish()
}
const SEALED: &[u8] = b"SYNH\x01\x00";
/// What the log stores for a command: `SYNH` `u16 1` + SHA-256 of its canonical bytes, so a stroke's samples and a
/// picture's bytes are not stored (or synced) a second time beside the `samples` and `images` tables.
pub(crate) fn seal(bytes: &[u8]) -> Vec<u8> {
    [SEALED, &crate::library::sync::sha256(bytes)].concat()
}
/// A command's identity. Dependencies are sorted and deduplicated here, so their order
/// and repetition never change identity.
pub(crate) fn command(
    command: &Command,
    note_id: &NoteId,
    author: &AuthorId,
) -> CoreResult<Vec<u8>> {
    let mut e = Encoder::new();
    e.tag(1);
    for s in [
        note_id.as_str(),
        author.as_str(),
        command.operation_id.as_str(),
    ] {
        e.string(s)?;
    }
    let mut dependencies = command.dependencies.iter().collect::<Vec<_>>();
    dependencies.sort();
    dependencies.dedup();
    e.length(dependencies.len())?;
    for d in dependencies {
        e.string(d.as_str())?;
    }
    match &command.body {
        CommandBody::ImageMarks { mutations } => {
            e.tag(10);
            e.length(mutations.len())?;
            for mutation in mutations {
                e.image_mutation(mutation)?;
            }
        }
        // Companion bodies and settings are in SYNO as their serde JSON, not field by field. That JSON is therefore
        // part of every stored identity: renaming, reordering or adding a field of `CompanionBody`,
        // `CompanionSettings` or anything in them changes it (`pinned.txt` holds the bytes).
        CommandBody::CompanionMarks { mutations } => {
            e.tag(8);
            e.length(mutations.len())?;
            for m in mutations {
                e.companion_mutation(m)?;
            }
        }
        CommandBody::SetCompanionSettings { settings, base } => {
            e.tag(9);
            e.base(base)?;
            let json = serde_json::to_string(settings)
                .map_err(|_| crate::error::invalid("Invalid companion settings"))?;
            e.text(&json)?;
        }
        CommandBody::Marks { mutations } => {
            e.tag(0);
            e.length(mutations.len())?;
            for m in mutations {
                e.mutation(m)?;
            }
        }
        CommandBody::RenameNote { title, base } => {
            e.tag(3);
            e.string(title)?;
            e.base(base)?;
        }
        CommandBody::SetNotebook { notebook, base } => {
            e.tag(6);
            e.optional(notebook.as_deref())?;
            e.base(base)?;
        }
        CommandBody::SetArchived { archived, base } => {
            e.tag(7);
            e.tag(u8::from(*archived));
            e.base(base)?;
        }
        CommandBody::SetPageStyle {
            sheet_id,
            template,
            paper,
            pattern_colour,
            spacing,
            base,
        } => {
            e.tag(11);
            e.optional(sheet_id.as_ref().map(SheetId::as_str))?;
            e.pattern(*template);
            e.rgba(paper);
            e.rgba(pattern_colour);
            e.optional_f32(*spacing);
            e.base(base)?;
        }
        CommandBody::SetCanvasBackground {
            pattern,
            pattern_colour,
            spacing,
            paper,
            base,
        } => {
            e.tag(12);
            e.pattern(*pattern);
            e.rgba(pattern_colour);
            e.optional_f32(*spacing);
            e.rgba(paper);
            e.base(base)?;
        }
        CommandBody::SetWaypoints { waypoints, base } => {
            e.tag(13);
            e.length(waypoints.len())?;
            for w in waypoints {
                e.string(&w.name)?;
                e.f32s(&[w.cx, w.cy, w.zoom]);
            }
            e.base(base)?;
        }
        CommandBody::Undo {
            target_operation_id,
        } => {
            e.tag(4);
            e.string(target_operation_id.as_str())?;
        }
        CommandBody::Redo {
            target_operation_id,
        } => {
            e.tag(5);
            e.string(target_operation_id.as_str())?;
        }
    }
    e.finish()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::hex;
    #[test]
    fn reviewed_canonical_golden_and_dependency_normalization() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures/offline-v1");
        let input: serde_json::Value =
            serde_json::from_slice(&std::fs::read(root.join("canonical.input.json")).unwrap())
                .unwrap();
        let expected: serde_json::Value =
            serde_json::from_slice(&std::fs::read(root.join("canonical.expected.json")).unwrap())
                .unwrap();
        let mut c: Command = serde_json::from_value(input["command"].clone()).unwrap();
        let note: NoteId = input["note_id"].as_str().unwrap().into();
        let author: AuthorId = input["author_id"].as_str().unwrap().into();
        let bytes = command(&c, &note, &author).unwrap();
        let hex: String = bytes.iter().map(|v| format!("{v:02x}")).collect();
        assert_eq!(hex, expected["canonical_hex"]);
        assert_eq!(bytes.len(), expected["canonical_length"]);
        c.dependencies.sort();
        c.dependencies.dedup();
        assert_eq!(command(&c, &note, &author).unwrap(), bytes);
    }
    #[test]
    fn creation_and_metadata_golden() {
        let id = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
        // The same text is also the author.
        let author: AuthorId = id.into();
        let note_id: NoteId = id.into();
        let mut r = CreateNoteRequest {
            operation_id: id.into(),
            note_id: id.into(),
            first_sheet_id: id.into(),
            title: "T".into(),
            notebook: Some("P".into()),
            kind: NoteKind::Note,
        };
        let ids = format!("1a000000{}", hex(id.as_bytes())).repeat(4);
        // Tag 4, the four IDs, title "T", the notebook, the kind byte.
        let head = format!("53594e4f010004{ids}0100000054");
        assert_eq!(
            hex(&creation(&r, &author).unwrap()),
            format!("{head}01010000005000")
        );
        r.kind = NoteKind::Canvas;
        assert_eq!(
            hex(&creation(&r, &author).unwrap()),
            format!("{head}01010000005001")
        );
        // Inbox: optional-None.
        r.notebook = None;
        assert_eq!(hex(&creation(&r, &author).unwrap()), format!("{head}0001"));
        let c = Command {
            operation_id: id.into(),
            dependencies: vec![],
            body: CommandBody::SetNotebook {
                notebook: Some("P".into()),
                base: Base::Absent,
            },
        };
        // Body tag 6, Some("P"), Base::Absent.
        assert!(
            hex(&command(&c, &note_id, &author).unwrap()).ends_with("000000000601010000005000")
        );
        let none = Command {
            body: CommandBody::SetNotebook {
                notebook: None,
                base: Base::Absent,
            },
            ..c
        };
        // Zero dependencies, body tag 6, None, Base::Absent.
        assert!(hex(&command(&none, &note_id, &author).unwrap()).ends_with("00000000060000"));
        let archive = Command {
            body: CommandBody::SetArchived {
                archived: true,
                base: Base::Absent,
            },
            ..none.clone()
        };
        // Zero dependencies, body tag 7, archived=1, Base::Absent.
        assert!(hex(&command(&archive, &note_id, &author).unwrap()).ends_with("00000000070100"));
        let unarchive = Command {
            body: CommandBody::SetArchived {
                archived: false,
                base: Base::Operation {
                    operation_id: id.into(),
                },
            },
            ..none
        };
        // Body tag 7, archived=0, Base::Operation(id).
        assert!(
            hex(&command(&unarchive, &note_id, &author).unwrap())
                .ends_with(&format!("0700011a000000{}", hex(id.as_bytes())))
        );
    }
    #[test]
    fn page_commands_golden() {
        let id = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
        let author: AuthorId = id.into();
        let note_id: NoteId = id.into();
        // Mutation tags 12..16, in a Marks command (body tag 0, one mutation).
        let marks = |m: MarkMutation| {
            hex(&command(
                &Command {
                    operation_id: id.into(),
                    dependencies: vec![],
                    body: CommandBody::Marks { mutations: vec![m] },
                },
                &note_id,
                &author,
            )
            .unwrap())
        };
        let sid = format!("1a000000{}", hex(id.as_bytes()));
        // 1000.0 = 0x447a0000, 2000.0 = 0x44fa0000.
        let head = "00000000" /* dependencies */.to_string() + "00" /* Marks */ + "01000000";
        let some = format!("01{sid}");
        let abs = "00"; // Base::Absent
        let cases = [
            (
                MarkMutation::AddPage {
                    sheet_id: id.into(),
                    after: None,
                    width: 1000.0,
                    height: 2000.0,
                },
                format!("0c{sid}0000007a440000fa44"),
            ),
            (
                MarkMutation::AddPage {
                    sheet_id: id.into(),
                    after: Some(id.into()),
                    width: 1000.0,
                    height: 2000.0,
                },
                format!("0c{sid}{some}00007a440000fa44"),
            ),
            (
                MarkMutation::ResizePage {
                    sheet_id: id.into(),
                    base: Base::Absent,
                    width: 1000.0,
                    height: 2000.0,
                },
                format!("0d{sid}{abs}00007a440000fa44"),
            ),
            (
                MarkMutation::MovePage {
                    sheet_id: id.into(),
                    base: Base::Absent,
                    after: None,
                },
                format!("0e{sid}{abs}00"),
            ),
            (
                MarkMutation::DeletePage {
                    sheet_id: id.into(),
                    base: Base::Absent,
                },
                format!("0f{sid}{abs}"),
            ),
            (
                MarkMutation::RestorePage {
                    sheet_id: id.into(),
                    base: Base::Absent,
                },
                format!("10{sid}{abs}"),
            ),
        ];
        for (m, tail) in cases {
            assert!(
                marks(m.clone()).ends_with(&format!("{head}{tail}")),
                "{m:?}"
            );
        }
        let body = |b: CommandBody| {
            hex(&command(
                &Command {
                    operation_id: id.into(),
                    dependencies: vec![],
                    body: b,
                },
                &note_id,
                &author,
            )
            .unwrap())
        };
        let rgba = Some(Rgba {
            r: 1,
            g: 2,
            b: 3,
            a: 4,
        });
        let none = "00000000"; // zero dependencies
        // Body 11: sheet_id None, Lines, paper None, colour Some, spacing Some(1000.0), base.
        assert!(
            body(CommandBody::SetPageStyle {
                sheet_id: None,
                template: PagePattern::Lines,
                paper: None,
                pattern_colour: rgba,
                spacing: Some(1000.0),
                base: Base::Absent
            })
            .ends_with(&format!("{none}0b00010001010203040100007a4400"))
        );
        // Body 12: Grid, colour None, spacing None, paper Some, base.
        assert!(
            body(CommandBody::SetCanvasBackground {
                pattern: PagePattern::Grid,
                pattern_colour: None,
                spacing: None,
                paper: rgba,
                base: Base::Absent
            })
            .ends_with(&format!("{none}0c030000010102030400"))
        );
        // Body 13: one waypoint "A" (1, 2, 3), base.
        let wp = Waypoint {
            name: "A".into(),
            cx: 1.0,
            cy: 2.0,
            zoom: 3.0,
        };
        assert!(
            body(CommandBody::SetWaypoints {
                waypoints: vec![wp],
                base: Base::Absent
            })
            .ends_with(&format!(
                "{none}0d0100000001000000410000803f000000400000404000"
            ))
        );
    }
    #[test]
    fn numeric_bits_sample_bytes_and_mutation_order_are_identity() {
        let id = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
        let author: AuthorId = id.into();
        let note_id: NoteId = id.into();
        let transform = Affine {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            tx: -0.0,
            ty: 0.0,
        };
        let mut c = Command {
            operation_id: id.into(),
            dependencies: vec![],
            body: CommandBody::Marks {
                mutations: vec![MarkMutation::TransformStroke {
                    mark_id: id.into(),
                    base: Base::Absent,
                    transform,
                }],
            },
        };
        let bytes = command(&c, &note_id, &author).unwrap();
        assert_eq!(
            &bytes[bytes.len() - 16..bytes.len() - 8],
            &(-0.0f64).to_bits().to_le_bytes()
        );
        if let CommandBody::Marks { mutations } = &mut c.body
            && let MarkMutation::TransformStroke { transform, .. } = &mut mutations[0]
        {
            transform.tx = 0.0;
        }
        assert_ne!(command(&c, &note_id, &author).unwrap(), bytes);
        let m = MarkMutation::AddStroke {
            mark_id: id.into(),
            sheet_id: id.into(),
            samples: vec![1, 2, 3],
            brush: Brush::plain(
                BrushFamily::Highlighter,
                BrushSize::Large,
                InkColour::Orange,
            ),
        };
        let n = MarkMutation::DeleteStroke {
            mark_id: id.into(),
            base: Base::Absent,
        };
        c.body = CommandBody::Marks {
            mutations: vec![m.clone(), n.clone()],
        };
        let first = command(&c, &note_id, &author).unwrap();
        c.body = CommandBody::Marks {
            mutations: vec![n, m],
        };
        assert_ne!(command(&c, &note_id, &author).unwrap(), first);
    }
}
