//! Canvas-card layout in note units; pure, shared by phone and Mac through `code/shared/layout/canvas-cards-v1.json`.
/// The text an annotation card hangs from, as a canvas rectangle.
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CardAnchor {
    pub id: String,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CanvasCard {
    pub id: String,
    /// The `CardAnchor::id` it hangs from. An unknown anchor places the card at the origin.
    pub anchor_id: String,
    pub width: f32,
    pub height: f32,
}

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize, uniffi::Record)]
pub struct CardPlacement {
    pub id: String,
    pub x: f32,
    pub y: f32,
}

/// Each card goes `gap` right of its anchor's box, level with its top, then is pushed down below earlier cards it would
/// overlap. Placed in the order given.
#[uniffi::export]
pub fn layout_canvas_cards(
    anchors: Vec<CardAnchor>,
    cards: Vec<CanvasCard>,
    gap: f32,
) -> Vec<CardPlacement> {
    let mut placed: Vec<(f32, f32, f32, f32)> = Vec::with_capacity(cards.len());
    let mut out = Vec::with_capacity(cards.len());
    for card in &cards {
        let (x, mut y) = anchors
            .iter()
            .find(|a| a.id == card.anchor_id)
            .map_or((0.0, 0.0), |a| (a.x + a.width + gap, a.y));
        // Each push moves y strictly down past one placed card, so this ends.
        loop {
            let hit = placed.iter().find(|&&(px, py, pw, ph)| {
                x < px + pw && px < x + card.width && y < py + ph && py < y + card.height
            });
            match hit {
                Some(&(_, py, _, ph)) => y = py + ph + gap,
                None => break,
            }
        }
        placed.push((x, y, card.width, card.height));
        out.push(CardPlacement {
            id: card.id.clone(),
            x,
            y,
        });
    }
    out
}
