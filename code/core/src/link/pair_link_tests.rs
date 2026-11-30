//! `code/shared/link-v1/pair-link-v1.json` through the one reader and writer. The apps' tests run the same file.
use crate::{PairingCode, pair_host_allowed, pair_link_url, parse_pair_link};
use serde_json::Value;

fn table() -> Value {
    serde_json::from_str(include_str!("../../../shared/link-v1/pair-link-v1.json")).unwrap()
}

fn code(v: &Value) -> PairingCode {
    let text = |key: &str| v[key].as_str().unwrap().to_string();
    PairingCode {
        host: text("host"),
        port: u16::try_from(v["port"].as_u64().unwrap()).unwrap(),
        mac_id: text("mac_id"),
        name: text("name"),
        expires_at: v["expires"].as_u64(),
    }
}

#[test]
fn every_link_of_the_table_reads_as_written() {
    let table = table();
    let rows = table["parse"].as_array().unwrap();
    assert!(rows.len() >= 70);
    for row in rows {
        let got = parse_pair_link(row["text"].as_str().unwrap().into());
        let want = (!row["expect"].is_null()).then(|| code(&row["expect"]));
        assert_eq!(got, want, "{}", row["name"]);
    }
}

#[test]
fn every_built_link_is_written_as_the_table_has_it_and_reads_back() {
    let table = table();
    let rows = table["build"].as_array().unwrap();
    assert!(rows.len() >= 10);
    for row in rows {
        let url = row["url"].as_str().unwrap();
        assert_eq!(pair_link_url(code(&row["code"])), url, "{}", row["name"]);
        assert_eq!(
            parse_pair_link(url.into()),
            Some(code(&row["code"])),
            "{}",
            row["name"]
        );
    }
}

#[test]
fn labels_of_a_local_name_are_bounded() {
    assert!(pair_host_allowed(format!("{}.local", "a".repeat(63))));
    assert!(!pair_host_allowed(format!("{}.local", "a".repeat(64))));
    assert!(!pair_host_allowed("a-.local".into()));
    assert!(!pair_host_allowed("a..local".into()));
    assert!(!pair_host_allowed("local".into()));
    assert!(!pair_host_allowed("\u{e9}.local".into()));
    assert!(!pair_host_allowed("10.0.0.0001".into()));
}
