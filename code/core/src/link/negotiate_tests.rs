//! `code/shared/link-v1/negotiate-v1.json` through [`negotiate`]: the rows both apps' tests run against their own sessions.
use crate::{LinkOffer, link_offer, negotiate};
use serde_json::Value;

const FLAGS: [&str; 5] = ["delta", "push", "keep", "ptime", "tools"];

fn offer(side: &Value) -> LinkOffer {
    let on = |flag: &str| side["on"].as_array().unwrap().iter().any(|f| f == flag);
    LinkOffer {
        v: i32::try_from(side["v"].as_i64().unwrap()).unwrap(),
        delta: on(FLAGS[0]),
        push: on(FLAGS[1]),
        keep: on(FLAGS[2]),
        ptime: on(FLAGS[3]),
        tools: on(FLAGS[4]),
    }
}

fn table() -> Value {
    serde_json::from_str(include_str!("../../../shared/link-v1/negotiate-v1.json")).unwrap()
}

#[test]
fn a_phone_offers_what_its_hello_has_always_said() {
    let table = table();
    let rows = table["hello"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    for row in rows {
        let version = i32::try_from(row["phone"].as_i64().unwrap()).unwrap();
        assert_eq!(link_offer(version), offer(&row["offer"]), "{row}");
    }
}

/// The Mac's side: refused, or its features and what its welcome says.
#[test]
fn every_hello_row_gives_the_macs_features_and_welcome() {
    let table = table();
    let rows = table["mac"].as_array().unwrap();
    assert_eq!(rows.len(), 128);
    for row in rows {
        let got = negotiate(link_offer(1), offer(&row["hello"]));
        if row["refused"] == true {
            assert_eq!(got, None, "{row}");
            continue;
        }
        let got = got.unwrap_or_else(|| panic!("{row}"));
        assert_eq!(got.answer, offer(&row["welcome"]), "{row}");
        let f = LinkOffer {
            v: got.version,
            delta: got.delta,
            push: got.push,
            keep: got.keep,
            ptime: got.ptime,
            tools: got.tools,
        };
        assert_eq!(f, offer(&row["features"]), "{row}");
    }
}

/// The phone's side; and the welcome a Mac writes for a phone's own hello gives the phone the Mac's features.
#[test]
fn every_welcome_row_gives_the_phones_features_and_both_sides_agree() {
    let table = table();
    let rows = table["phone"].as_array().unwrap();
    assert_eq!(rows.len(), 256);
    for row in rows {
        let version = i32::try_from(row["phone"].as_i64().unwrap()).unwrap();
        let got = negotiate(link_offer(version), offer(&row["welcome"]));
        if row["refused"] == true {
            assert_eq!(got, None, "{row}");
            continue;
        }
        let got = got.unwrap_or_else(|| panic!("{row}"));
        let f = LinkOffer {
            v: got.version,
            delta: got.delta,
            push: got.push,
            keep: got.keep,
            ptime: got.ptime,
            tools: got.tools,
        };
        assert_eq!(f, offer(&row["features"]), "{row}");
    }
    for hello in table["mac"].as_array().unwrap() {
        let phone = offer(&hello["hello"]);
        let Some(mac) = negotiate(link_offer(1), phone) else {
            continue;
        };
        let back = negotiate(phone, mac.answer).expect("the Mac never answers above the hello");
        assert_eq!(
            (
                back.version,
                back.delta,
                back.push,
                back.keep,
                back.ptime,
                back.tools
            ),
            (
                mac.version,
                mac.delta,
                mac.push,
                mac.keep,
                mac.ptime,
                mac.tools
            ),
            "{hello}"
        );
    }
}
