//! SYNS sample blobs: the immutable pen samples of one stroke.
//!
//! Header (12 bytes, little-endian): `SYNS`, u16 version (`1` or `2`), u16 channel mask, u32 count.
//! The four core channels (`x`, `y`, `pressure`, `elapsed_ms`) are always present; `tilt` and
//! `orientation` are optional.
//!
//! - **v1 (raw):** each present channel as `count` 4-byte little-endian values in order `x`, `y`,
//!   `pressure` (`f32`), `elapsed_ms` (`u32`), `tilt`, `orientation` (`f32`). Kept readable forever
//!   and used as a fallback if a stroke has extreme coordinates or would not shrink in v2.
//! - **v2 (quantized delta + varint):** each present channel stored sequentially as LEB128 varints
//!   of deltas from the previous sample (starting from 0 for the first):
//!   - `x`, `y`: fixed-point `1/64` canvas unit (`0.015625` precision, exact for dyadic fractions),
//!     signed zigzag-varint deltas.
//!   - `pressure`: fixed-point `1/65536` in `0..=65536` (exact at `0`, `0.25`, `0.5`, `0.75`, `1`),
//!     signed zigzag-varint deltas.
//!   - `elapsed_ms`: lossless `u32`, unsigned varint deltas (monotonically nondecreasing).
//!   - `tilt`: fixed-point `0..=65535` over `[0, pi/2]` (exact at endpoints), signed zigzag-varint deltas.
//!   - `orientation`: fixed-point `-32768..=32768` over `[-pi, pi]` (exact at `-pi`, `0`, `pi`),
//!     signed zigzag-varint deltas.
#![deny(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_possible_wrap
)]
use crate::{
    CoreResult, SampleChannels,
    error::{invalid, limit, unsupported},
};

pub const MAX_SAMPLE_BYTES: usize = 16 * 1024 * 1024;
const MAGIC: &[u8; 4] = b"SYNS";
const VERSION_V1: u16 = 1;
const VERSION_V2: u16 = 2;
const HEADER: usize = 12;
const CORE_CHANNELS: u16 = 0x0f;
const TILT: u16 = 0x10;
const ORIENTATION: u16 = 0x20;

const XY_SCALE: f64 = 64.0;
const XY_LIMIT: f32 = 1e14;
const PRESSURE_SCALE: f64 = 65_536.0;
const PRESSURE_MAX: i64 = 65_536;
const TILT_MAX: i64 = 65_535;
const ORIENT_MAX: i64 = 32_768;

/// Why a blob is refused for its size.
pub(crate) const TOO_LARGE: &str = "Sample blob exceeds 16 MiB";

/// The uncompressed byte length of `count` samples (v1 layout), or the size refusal.
/// The one place the per-stroke sample count limit is judged.
pub(crate) fn encoded_length(count: usize, tilt: bool, orientation: bool) -> CoreResult<usize> {
    if count == 0 {
        return Err(invalid("Samples must not be empty"));
    }
    let channels = 4 + usize::from(tilt) + usize::from(orientation);
    let length = count
        .checked_mul(channels * 4)
        .and_then(|n| n.checked_add(HEADER))
        .ok_or_else(|| limit("Sample layout exceeds size limit"))?;
    if length > MAX_SAMPLE_BYTES {
        return Err(limit(TOO_LARGE));
    }
    Ok(length)
}

/// Checks channel lengths and value ranges; returns the uncompressed (v1) length.
pub(crate) fn validate(channels: &SampleChannels) -> CoreResult<usize> {
    let n = channels.x.len();
    let length = encoded_length(n, channels.tilt.is_some(), channels.orientation.is_some())?;
    if channels.y.len() != n
        || channels.pressure.len() != n
        || channels.elapsed_ms.len() != n
        || channels.tilt.as_ref().is_some_and(|v| v.len() != n)
        || channels.orientation.as_ref().is_some_and(|v| v.len() != n)
    {
        return Err(invalid("Sample channel lengths must match"));
    }
    if channels.x.iter().chain(&channels.y).any(|x| !x.is_finite()) {
        return Err(invalid("Sample coordinates must be finite"));
    }
    if channels
        .pressure
        .iter()
        .any(|x| !x.is_finite() || !(0.0..=1.0).contains(x))
    {
        return Err(invalid("Pressure must be finite and in [0,1]"));
    }
    if channels.elapsed_ms.windows(2).any(|v| v[0] > v[1]) {
        return Err(invalid("Sample times must be nondecreasing"));
    }
    if channels.tilt.as_ref().is_some_and(|v| {
        v.iter()
            .any(|x| !x.is_finite() || !(0.0..=std::f32::consts::FRAC_PI_2).contains(x))
    }) {
        return Err(invalid("Tilt must be finite and in [0,pi/2]"));
    }
    if channels.orientation.as_ref().is_some_and(|v| {
        v.iter()
            .any(|x| !x.is_finite() || !(-std::f32::consts::PI..=std::f32::consts::PI).contains(x))
    }) {
        return Err(invalid("Orientation must be finite and in [-pi,pi]"));
    }
    Ok(length)
}

fn write_uvarint(mut v: u64, out: &mut Vec<u8>) {
    while v >= 0x80 {
        out.push((v.to_le_bytes()[0] & 0x7f) | 0x80);
        v >>= 7;
    }
    out.push(v.to_le_bytes()[0]);
}

fn read_uvarint(blob: &[u8], offset: &mut usize) -> CoreResult<u64> {
    let mut out = 0u64;
    let mut shift = 0u32;
    loop {
        let byte = *blob
            .get(*offset)
            .ok_or_else(|| invalid("Sample blob is truncated"))?;
        *offset += 1;
        if shift == 63 && byte > 1 {
            return Err(invalid("Sample varint overflows u64"));
        }
        out |= u64::from(byte & 0x7f) << shift;
        if byte & 0x80 == 0 {
            return Ok(out);
        }
        shift += 7;
        if shift > 63 {
            return Err(invalid("Sample varint overflows u64"));
        }
    }
}

fn zigzag_encode(v: i64) -> u64 {
    ((v << 1) ^ (v >> 63)).cast_unsigned()
}

fn zigzag_decode(v: u64) -> i64 {
    (v >> 1).cast_signed() ^ -(v & 1).cast_signed()
}

fn write_deltas(values: impl Iterator<Item = i64>, out: &mut Vec<u8>) {
    let mut prev = 0i64;
    for q in values {
        write_uvarint(zigzag_encode(q - prev), out);
        prev = q;
    }
}

fn read_deltas(
    blob: &[u8],
    offset: &mut usize,
    n: usize,
    lo: i64,
    hi: i64,
    mut decode: impl FnMut(i64) -> f32,
) -> CoreResult<Vec<f32>> {
    let mut out = Vec::with_capacity(n);
    let mut acc = 0i64;
    for _ in 0..n {
        let delta = zigzag_decode(read_uvarint(blob, offset)?);
        acc = acc
            .checked_add(delta)
            .ok_or_else(|| invalid("Sample delta overflows i64"))?;
        if acc < lo || acc > hi {
            return Err(invalid("Sample value out of range"));
        }
        out.push(decode(acc));
    }
    Ok(out)
}

fn quantize_xy(v: f32) -> i64 {
    let scaled = (f64::from(v) * XY_SCALE).round();
    #[allow(clippy::cast_possible_truncation)]
    {
        scaled as i64
    }
}

fn quantize_pressure(v: f32) -> i64 {
    let scaled = (f64::from(v) * PRESSURE_SCALE)
        .round()
        .clamp(0.0, PRESSURE_SCALE);
    #[allow(clippy::cast_possible_truncation)]
    {
        scaled as i64
    }
}

fn quantize_tilt(v: f32) -> i64 {
    let max_rad = f64::from(std::f32::consts::FRAC_PI_2);
    let scaled = ((f64::from(v) / max_rad) * (TILT_MAX as f64))
        .round()
        .clamp(0.0, TILT_MAX as f64);
    #[allow(clippy::cast_possible_truncation)]
    {
        scaled as i64
    }
}

fn dequantize_tilt(q: i64) -> f32 {
    if q == TILT_MAX {
        return std::f32::consts::FRAC_PI_2;
    }
    #[allow(clippy::cast_possible_truncation)]
    {
        ((q as f64 / (TILT_MAX as f64)) * f64::from(std::f32::consts::FRAC_PI_2)) as f32
    }
}

fn quantize_orientation(v: f32) -> i64 {
    let max_rad = f64::from(std::f32::consts::PI);
    let scaled = ((f64::from(v) / max_rad) * (ORIENT_MAX as f64))
        .round()
        .clamp(-(ORIENT_MAX as f64), ORIENT_MAX as f64);
    #[allow(clippy::cast_possible_truncation)]
    {
        scaled as i64
    }
}

fn dequantize_orientation(q: i64) -> f32 {
    if q == ORIENT_MAX {
        return std::f32::consts::PI;
    }
    if q == -ORIENT_MAX {
        return -std::f32::consts::PI;
    }
    #[allow(clippy::cast_possible_truncation)]
    {
        ((q as f64 / (ORIENT_MAX as f64)) * f64::from(std::f32::consts::PI)) as f32
    }
}

fn encode_v1(channels: &SampleChannels, mask: u16, count: u32, length: usize) -> Vec<u8> {
    let mut blob = Vec::with_capacity(length);
    blob.extend_from_slice(MAGIC);
    blob.extend_from_slice(&VERSION_V1.to_le_bytes());
    blob.extend_from_slice(&mask.to_le_bytes());
    blob.extend_from_slice(&count.to_le_bytes());
    for values in [&channels.x, &channels.y, &channels.pressure] {
        for x in values {
            blob.extend_from_slice(&x.to_le_bytes());
        }
    }
    for time in &channels.elapsed_ms {
        blob.extend_from_slice(&time.to_le_bytes());
    }
    for values in [channels.tilt.as_ref(), channels.orientation.as_ref()]
        .into_iter()
        .flatten()
    {
        for x in values {
            blob.extend_from_slice(&x.to_le_bytes());
        }
    }
    blob
}

fn encode_v2(
    channels: &SampleChannels,
    mask: u16,
    count: u32,
    v1_length: usize,
) -> Option<Vec<u8>> {
    if channels
        .x
        .iter()
        .chain(&channels.y)
        .any(|v| v.abs() > XY_LIMIT)
    {
        return None;
    }
    let mut blob = Vec::with_capacity(HEADER + channels.x.len() * 6);
    blob.extend_from_slice(MAGIC);
    blob.extend_from_slice(&VERSION_V2.to_le_bytes());
    blob.extend_from_slice(&mask.to_le_bytes());
    blob.extend_from_slice(&count.to_le_bytes());
    write_deltas(channels.x.iter().copied().map(quantize_xy), &mut blob);
    write_deltas(channels.y.iter().copied().map(quantize_xy), &mut blob);
    write_deltas(
        channels.pressure.iter().copied().map(quantize_pressure),
        &mut blob,
    );
    let mut prev_t = 0u32;
    for &t in &channels.elapsed_ms {
        write_uvarint(u64::from(t - prev_t), &mut blob);
        prev_t = t;
    }
    if let Some(tilt) = &channels.tilt {
        write_deltas(tilt.iter().copied().map(quantize_tilt), &mut blob);
    }
    if let Some(orientation) = &channels.orientation {
        write_deltas(
            orientation.iter().copied().map(quantize_orientation),
            &mut blob,
        );
    }
    if blob.len() >= v1_length {
        return None;
    }
    Some(blob)
}

#[cfg(test)]
pub(crate) fn encode_samples_v1(channels: &SampleChannels) -> CoreResult<Vec<u8>> {
    let v1_length = validate(channels)?;
    let mut mask = CORE_CHANNELS;
    if channels.tilt.is_some() {
        mask |= TILT;
    }
    if channels.orientation.is_some() {
        mask |= ORIENTATION;
    }
    let count = crate::serialised_u32(channels.x.len(), "Sample blob exceeds 16 MiB")?;
    Ok(encode_v1(channels, mask, count, v1_length))
}

#[uniffi::export]
pub fn encode_samples(channels: SampleChannels) -> CoreResult<Vec<u8>> {
    let v1_length = validate(&channels)?;
    let mut mask = CORE_CHANNELS;
    if channels.tilt.is_some() {
        mask |= TILT;
    }
    if channels.orientation.is_some() {
        mask |= ORIENTATION;
    }
    let count = crate::serialised_u32(channels.x.len(), "Sample blob exceeds 16 MiB")?;
    if let Some(v2) = encode_v2(&channels, mask, count, v1_length) {
        return Ok(v2);
    }
    Ok(encode_v1(&channels, mask, count, v1_length))
}

#[uniffi::export]
pub fn decode_samples(blob: Vec<u8>) -> CoreResult<SampleChannels> {
    decode(&blob)
}

pub(crate) fn decode(blob: &[u8]) -> CoreResult<SampleChannels> {
    if blob.len() > MAX_SAMPLE_BYTES {
        return Err(limit(TOO_LARGE));
    }
    if blob.len() < HEADER || &blob[..4] != MAGIC {
        return Err(invalid("Invalid sample header"));
    }
    let version = u16::from_le_bytes([blob[4], blob[5]]);
    let mask = u16::from_le_bytes([blob[6], blob[7]]);
    if mask & CORE_CHANNELS != CORE_CHANNELS || mask & !(CORE_CHANNELS | TILT | ORIENTATION) != 0 {
        return Err(invalid("Invalid sample channel mask"));
    }
    let n = u32::from_le_bytes([blob[8], blob[9], blob[10], blob[11]]) as usize;
    let tilt = mask & TILT != 0;
    let orientation = mask & ORIENTATION != 0;
    // Check count, multiplication and size cap before allocating channel arrays.
    let v1_length = encoded_length(n, tilt, orientation)?;
    let channels = match version {
        VERSION_V1 => decode_v1(blob, n, tilt, orientation, v1_length)?,
        VERSION_V2 => decode_v2(blob, n, tilt, orientation)?,
        _ => return Err(unsupported("Unsupported sample encoding version")),
    };
    validate(&channels)?;
    Ok(channels)
}

fn decode_v1(
    blob: &[u8],
    n: usize,
    tilt: bool,
    orientation: bool,
    length: usize,
) -> CoreResult<SampleChannels> {
    if length != blob.len() {
        return Err(invalid("Sample blob length does not match header"));
    }
    let mut offset = HEADER;
    let mut read_words = || {
        let start = offset;
        offset += n * 4;
        blob[start..offset]
            .chunks_exact(4)
            .map(|b| [b[0], b[1], b[2], b[3]])
    };
    Ok(SampleChannels {
        x: read_words().map(f32::from_le_bytes).collect(),
        y: read_words().map(f32::from_le_bytes).collect(),
        pressure: read_words().map(f32::from_le_bytes).collect(),
        elapsed_ms: read_words().map(u32::from_le_bytes).collect(),
        tilt: tilt.then(|| read_words().map(f32::from_le_bytes).collect()),
        orientation: orientation.then(|| read_words().map(f32::from_le_bytes).collect()),
    })
}

fn decode_v2(blob: &[u8], n: usize, tilt: bool, orientation: bool) -> CoreResult<SampleChannels> {
    let mut offset = HEADER;
    #[allow(clippy::cast_possible_truncation)]
    let xy_limit_q = (f64::from(XY_LIMIT) * XY_SCALE) as i64;
    #[allow(clippy::cast_possible_truncation)]
    let x = read_deltas(blob, &mut offset, n, -xy_limit_q, xy_limit_q, |q| {
        (q as f64 / XY_SCALE) as f32
    })?;
    #[allow(clippy::cast_possible_truncation)]
    let y = read_deltas(blob, &mut offset, n, -xy_limit_q, xy_limit_q, |q| {
        (q as f64 / XY_SCALE) as f32
    })?;
    #[allow(clippy::cast_possible_truncation)]
    let pressure = read_deltas(blob, &mut offset, n, 0, PRESSURE_MAX, |q| {
        (q as f64 / PRESSURE_SCALE) as f32
    })?;
    let mut elapsed_ms = Vec::with_capacity(n);
    let mut acc_t = 0u32;
    for _ in 0..n {
        let delta = read_uvarint(blob, &mut offset)?;
        let delta_u32 =
            u32::try_from(delta).map_err(|_| invalid("Sample elapsed_ms overflows u32"))?;
        acc_t = acc_t
            .checked_add(delta_u32)
            .ok_or_else(|| invalid("Sample elapsed_ms overflows u32"))?;
        elapsed_ms.push(acc_t);
    }
    let tilt = if tilt {
        Some(read_deltas(
            blob,
            &mut offset,
            n,
            0,
            TILT_MAX,
            dequantize_tilt,
        )?)
    } else {
        None
    };
    let orientation = if orientation {
        Some(read_deltas(
            blob,
            &mut offset,
            n,
            -ORIENT_MAX,
            ORIENT_MAX,
            dequantize_orientation,
        )?)
    } else {
        None
    };
    if offset != blob.len() {
        return Err(invalid("Sample blob has trailing bytes"));
    }
    Ok(SampleChannels {
        x,
        y,
        pressure,
        elapsed_ms,
        tilt,
        orientation,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::CoreError;

    fn realistic_stroke(n: usize, extra: bool) -> SampleChannels {
        let mut x = Vec::with_capacity(n);
        let mut y = Vec::with_capacity(n);
        let mut pressure = Vec::with_capacity(n);
        let mut elapsed_ms = Vec::with_capacity(n);
        let mut tilt = extra.then(|| Vec::with_capacity(n));
        let mut orientation = extra.then(|| Vec::with_capacity(n));
        for i in 0..n {
            let t = i as f32 * 0.04;
            x.push(240.0 + i as f32 * 1.35 + (t * 0.7).sin() * 4.0);
            y.push(410.0 + (t * 0.4).cos() * 18.0 + i as f32 * 0.25);
            pressure.push((0.15 + 0.7 * (t * 0.2).sin().abs()).clamp(0.0, 1.0));
            elapsed_ms.push(u32::try_from(i).unwrap() * 4);
            if let Some(ref mut tv) = tilt {
                tv.push((0.45 + 0.12 * (t * 0.15).sin()).clamp(0.0, std::f32::consts::FRAC_PI_2));
            }
            if let Some(ref mut ov) = orientation {
                ov.push(
                    (0.8 + 0.25 * (t * 0.1).cos())
                        .clamp(-std::f32::consts::PI, std::f32::consts::PI),
                );
            }
        }
        SampleChannels {
            x,
            y,
            pressure,
            elapsed_ms,
            tilt,
            orientation,
        }
    }

    #[test]
    fn v2_shrinks_realistic_strokes_substantially_and_round_trips_within_tolerance() {
        for extra in [false, true] {
            let src = realistic_stroke(240, extra);
            let v1_len = encoded_length(src.x.len(), extra, extra).unwrap();
            let blob = encode_samples(src.clone()).unwrap();
            assert_eq!(u16::from_le_bytes([blob[4], blob[5]]), VERSION_V2);
            // Expect >60% size reduction on realistic 240Hz handwriting strokes.
            assert!(
                blob.len() * 10 < v1_len * 4,
                "expected >60% reduction (extra={extra}): v1={v1_len}, v2={}",
                blob.len()
            );
            let back = decode(&blob).unwrap();
            assert_eq!(back.elapsed_ms, src.elapsed_ms);
            for i in 0..src.x.len() {
                assert!((back.x[i] - src.x[i]).abs() <= 1.0 / 128.0 + 1e-6);
                assert!((back.y[i] - src.y[i]).abs() <= 1.0 / 128.0 + 1e-6);
                assert!((back.pressure[i] - src.pressure[i]).abs() <= 1.0 / 131_072.0 + 1e-6);
            }
            if let (Some(bt), Some(st)) = (&back.tilt, &src.tilt) {
                for (a, b) in bt.iter().zip(st) {
                    assert!((a - b).abs() <= 2e-5);
                }
            }
            if let (Some(bo), Some(so)) = (&back.orientation, &src.orientation) {
                for (a, b) in bo.iter().zip(so) {
                    assert!((a - b).abs() <= 1e-4);
                }
            }
            // Re-encoding decoded samples is bit-identical.
            assert_eq!(encode_samples(back).unwrap(), blob);
        }
    }

    #[test]
    fn v1_blobs_still_decode_bit_for_bit() {
        let src = realistic_stroke(32, true);
        let mask = CORE_CHANNELS | TILT | ORIENTATION;
        let v1_len = encoded_length(src.x.len(), true, true).unwrap();
        let v1 = encode_v1(&src, mask, 32, v1_len);
        assert_eq!(u16::from_le_bytes([v1[4], v1[5]]), VERSION_V1);
        assert_eq!(decode(&v1).unwrap(), src);
    }

    #[test]
    fn extreme_coordinates_fall_back_to_v1_cleanly() {
        let src = SampleChannels {
            x: vec![1e20, -1e20],
            y: vec![0.0, 1.0],
            pressure: vec![0.5, 1.0],
            elapsed_ms: vec![0, 8],
            tilt: None,
            orientation: None,
        };
        let blob = encode_samples(src.clone()).unwrap();
        assert_eq!(u16::from_le_bytes([blob[4], blob[5]]), VERSION_V1);
        assert_eq!(decode(&blob).unwrap(), src);
    }

    #[test]
    fn tilt_and_orientation_quantization_is_idempotent_across_full_range() {
        for q in 0..=TILT_MAX {
            let v = dequantize_tilt(q);
            assert!((0.0..=std::f32::consts::FRAC_PI_2).contains(&v));
            assert_eq!(quantize_tilt(v), q);
        }
        assert_eq!(dequantize_tilt(0), 0.0);
        assert_eq!(dequantize_tilt(TILT_MAX), std::f32::consts::FRAC_PI_2);

        for q in -ORIENT_MAX..=ORIENT_MAX {
            let v = dequantize_orientation(q);
            assert!((-std::f32::consts::PI..=std::f32::consts::PI).contains(&v));
            assert_eq!(quantize_orientation(v), q);
        }
        assert_eq!(dequantize_orientation(-ORIENT_MAX), -std::f32::consts::PI);
        assert_eq!(dequantize_orientation(0), 0.0);
        assert_eq!(dequantize_orientation(ORIENT_MAX), std::f32::consts::PI);
    }

    #[test]
    fn v2_rejects_truncation_trailing_bytes_and_bad_versions() {
        let blob = encode_samples(realistic_stroke(16, true)).unwrap();
        // Truncated
        assert!(decode(&blob[..blob.len() - 1]).is_err());
        // Trailing garbage
        let mut trailing = blob.clone();
        trailing.push(0);
        assert!(decode(&trailing).is_err());
        // Unsupported version 3
        let mut future = blob.clone();
        future[4] = 3;
        future[5] = 0;
        assert!(matches!(
            decode(&future),
            Err(CoreError::UnsupportedVersion { .. })
        ));
    }
}
