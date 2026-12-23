# Hershey Fonts acknowledgement

`hershey.rs` is glyph data derived from the Hershey Fonts, converted to a Rust table.

- The Hershey Fonts were originally created by Dr. A. V. Hershey while working at the U. S. National Bureau of Standards.
- The format of the Font data in this distribution was originally created by James Hurt, Cognition, Inc., 900 Technology Park Drive, Billerica, MA 01821 (mit-eddie!ci-dandelion!hurt).

Terms: the data may be used by anyone for any purpose, provided these acknowledgements are distributed with it, and may be converted into any format except the one distributed by the U.S. NTIS.

Source: the `.jhf` files of <https://github.com/kamalmostafa/hershey-fonts> (`hershey-fonts/`, terms in `hershey-fonts.notes`), fetched 2026-12-08:

- `futural.jhf` (Roman Simplex, one stroke, no serifs): ASCII. Chosen over `rowmans.jhf`, whose `^` is an up arrow.
- `mathlow.jhf`: `× ÷ ≠ ≤ ≥ ∞ → ± · ≡ ∝ ∈ ↑ ← ↓ ∠ ⊥`.
- `greeks.jhf`: `π Σ Δ` and, fetched 2026-12-23, the other Greek letters.

Changed here: `[ ] √` are redrawn as single strokes, `θ` is drawn here (Hershey's is the looped `ϑ`), `∫ ≈ ∇ ↔ ⇌ ∂` are drawn here (Hershey's are heavy, or missing), and `≤ ≥` drop the second bar of Hershey's `≦ ≧`.
