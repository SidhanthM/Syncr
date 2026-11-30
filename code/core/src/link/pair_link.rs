//! The pairing link in the Mac's "Pair a Phone" QR code (improve-v1 A7):
//! `syncr://pair?h=<address>&p=<port>&m=<mac_id>&n=<name>&e=<unix seconds>`. It says where the Mac listens and who it is,
//! never a secret: the four digits the Mac shows once a phone has connected are what pairs. The phone reads codes anyone
//! can print, so the reader refuses whatever is not exactly a link to an address on this network. `e` is when the Mac stops
//! offering the code. Vectors: `code/shared/link-v1/pair-link-v1.json`.
use crate::link::wire::valid_hex;
use std::{collections::HashMap, fmt::Write as _};

const HEAD: &str = "syncr://pair?";
/// The longest link read, in UTF-16 units (what the phone has always counted).
const MAX_LINK: usize = 512;
const MAX_HOST: usize = 253;
/// The longest name kept, in UTF-16 units.
const MAX_NAME: usize = 64;

/// What a pairing link holds.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct PairingCode {
    pub host: String,
    pub port: u16,
    /// 32 hex characters, lower case when read.
    pub mac_id: String,
    /// The Mac's name as shown: printable and short; empty when the link names none.
    pub name: String,
    /// Unix seconds after which the Mac no longer offers the code.
    pub expires_at: Option<u64>,
}

/// None unless `text` is a well-formed pairing link to an address on this network.
#[uniffi::export]
pub fn parse_pair_link(text: String) -> Option<PairingCode> {
    let raw = text.trim();
    if raw.encode_utf16().count() > MAX_LINK
        || !raw
            .as_bytes()
            .get(..HEAD.len())?
            .eq_ignore_ascii_case(HEAD.as_bytes())
    {
        return None;
    }
    // The head matched byte for byte in ASCII, so it ends on a character boundary.
    let query = raw.get(HEAD.len()..)?.split('#').next()?;
    let mut values: HashMap<&str, String> = HashMap::new();
    for part in query.split('&').filter(|p| !p.is_empty()) {
        let (key, value) = part.split_once('=')?;
        if key.is_empty() || values.insert(key, percent_decoded(value)?).is_some() {
            return None;
        }
    }
    let host = values
        .get("h")
        .filter(|h| h.len() <= MAX_HOST && allowed(h))?;
    let port = u16::try_from(digits(values.get("p")?, 5)?)
        .ok()
        .filter(|p| *p > 0)?;
    let mac_id = values.get("m").filter(|m| valid_hex(m, 32))?;
    let expires_at = match values.get("e") {
        Some(e) => Some(digits(e, 12)?),
        None => None,
    };
    Some(PairingCode {
        host: host.clone(),
        port,
        mac_id: mac_id.to_ascii_lowercase(),
        name: clean_name(values.get("n").map_or("", String::as_str)),
        expires_at,
    })
}

/// The link for `code`. Every byte of the name that is not an ASCII letter, digit or `-._~` is percent-encoded.
#[uniffi::export]
pub fn pair_link_url(code: PairingCode) -> String {
    let mut url = format!("{HEAD}h={}&p={}&m={}&n=", code.host, code.port, code.mac_id);
    for byte in code.name.bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            url.push(char::from(byte));
        } else {
            // Writing to a String cannot fail.
            let _ = write!(url, "%{byte:02X}");
        }
    }
    if let Some(expires) = code.expires_at {
        let _ = write!(url, "&e={expires}");
    }
    url
}

/// Whether a pairing link may point a phone at `host`: only an address on the local network, a private or link-local IPv4
/// literal or a `.local` name. A link that points anywhere else is refused, so a code stuck on a lamp post cannot send a
/// phone's link to a stranger's server.
#[uniffi::export]
pub fn pair_host_allowed(host: String) -> bool {
    allowed(&host)
}

fn allowed(host: &str) -> bool {
    let parts: Vec<&str> = host.split('.').collect();
    if parts.len() == 4 && parts.iter().all(|p| digits(p, 3).is_some()) {
        let Ok(n) = parts
            .iter()
            .map(|p| p.parse::<u8>())
            .collect::<Result<Vec<u8>, _>>()
        else {
            return false;
        };
        return matches!(
            (n.first(), n.get(1)),
            (Some(10), _)
                | (Some(172), Some(16..=31))
                | (Some(192), Some(168))
                | (Some(169), Some(254))
        );
    }
    let label = |l: &&str| {
        (1..=63).contains(&l.len())
            && !l.starts_with('-')
            && !l.ends_with('-')
            && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
    };
    parts.len() >= 2
        && parts.iter().all(label)
        && parts
            .last()
            .is_some_and(|l| l.eq_ignore_ascii_case("local"))
}

/// A number of 1 to `longest` ASCII digits and nothing else (no sign, no other script's digits).
fn digits(text: &str, longest: usize) -> Option<u64> {
    if text.is_empty() || text.len() > longest || !text.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    text.parse().ok()
}

/// Percent escapes undone; a `+` is a plus. None for a broken escape, or bytes that are not UTF-8.
fn percent_decoded(text: &str) -> Option<String> {
    let mut bytes = text.bytes();
    let mut out = Vec::with_capacity(text.len());
    let hex = |b: u8| {
        char::from(b)
            .to_digit(16)
            .and_then(|d| u8::try_from(d).ok())
    };
    while let Some(byte) = bytes.next() {
        out.push(if byte == b'%' {
            hex(bytes.next()?)? * 16 + hex(bytes.next()?)?
        } else {
            byte
        });
    }
    String::from_utf8(out).ok()
}

/// No controls, no space around it, at most [`MAX_NAME`] UTF-16 units and never half a character.
fn clean_name(raw: &str) -> String {
    let printable: String = raw.chars().filter(|c| !c.is_control()).collect();
    let mut units = 0;
    printable
        .trim()
        .chars()
        .take_while(|c| {
            units += c.len_utf16();
            units <= MAX_NAME
        })
        .collect()
}
