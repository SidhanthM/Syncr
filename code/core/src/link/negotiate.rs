//! What one connection carries (improve-v1 A4): both apps ask [`negotiate`] with their own offer and the other side's, so
//! neither can turn on what the other did not. Table: `code/shared/link-v1/negotiate-v1.json`.

/// The link version one side speaks and what it can do: the fields of `hello`, and of `welcome`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct LinkOffer {
    pub v: i32,
    pub delta: bool,
    pub push: bool,
    pub keep: bool,
    pub ptime: bool,
    pub tools: bool,
}

/// What a connection carries. Everything past `version` is on only when both sides offered it at link v1.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct LinkFeatures {
    /// The version both sides speak.
    pub version: i32,
    /// Note transfers may be only the operations the other side lacks.
    pub delta: bool,
    /// Such a transfer may be sent unasked. Never without `delta`.
    pub push: bool,
    /// The phone keeps pad strokes until the Mac confirms each by ID.
    pub keep: bool,
    /// The phone stamps pointer packets with its clock.
    pub ptime: bool,
    /// The tool bar's messages are carried.
    pub tools: bool,
    /// What the side answering with these features writes in its `welcome`. It is not these features: `delta` and `push`
    /// there say what the answering side can do (whatever the other offered); `keep`, `ptime` and `tools` say what was
    /// agreed. A reader that asks [`negotiate`] again with its own offer gets the same features either way.
    pub answer: LinkOffer,
}

/// What a side speaking link `version` offers. Link v0 has no capabilities, but a phone's `hello` has always carried
/// `delta` and `push` at every version, so they stay.
#[uniffi::export]
pub fn link_offer(version: i32) -> LinkOffer {
    let v1 = version >= 1;
    LinkOffer {
        v: version,
        delta: true,
        push: true,
        keep: v1,
        ptime: v1,
        tools: v1,
    }
}

/// The features of a connection between `mine` and the other side's `theirs` (its `hello`, or its `welcome`). None: its
/// version is one this side does not speak, newer than its own or below 0, and the connection is refused.
#[uniffi::export]
pub fn negotiate(mine: LinkOffer, theirs: LinkOffer) -> Option<LinkFeatures> {
    if theirs.v < 0 || theirs.v > mine.v {
        return None;
    }
    let version = theirs.v;
    let v1 = version >= 1;
    let delta = v1 && mine.delta && theirs.delta;
    let keep = v1 && mine.keep && theirs.keep;
    let ptime = v1 && mine.ptime && theirs.ptime;
    let tools = v1 && mine.tools && theirs.tools;
    Some(LinkFeatures {
        version,
        delta,
        push: delta && mine.push && theirs.push,
        keep,
        ptime,
        tools,
        answer: LinkOffer {
            v: version,
            delta: v1 && mine.delta,
            push: v1 && mine.push,
            keep,
            ptime,
            tools,
        },
    })
}
