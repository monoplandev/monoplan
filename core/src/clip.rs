//! The item clipboard: what a copy of items puts on the system
//! clipboard and how a paste reads it back. The web's
//! `js/web/src/itemClip.ts` writes and reads the same shape, so a copy
//! in one client pastes in the other.
//!
//! A clipboard entry is a bag of typed payloads, not one string, so one
//! copy carries three representations and each reader takes the one it
//! understands:
//!
//! - plain text: bare titles, one per line (an untitled item has no
//!   line). What lands in a text editor; pasted back it still makes
//!   items through [`plain_lines`], without their details.
//! - html: a `<ul>` of titles with the full payload in a
//!   `data-monoplan` attribute on the list. The portable carrier: every
//!   browser and every Mac app passes html through.
//! - json ([`ITEM_CLIP_TYPE`]): the payload alone, as its own type.
//!
//! The payload carries what defines a clone (title, notes, the dates,
//! event flag, duration, place, subtasks, workflow state) and no
//! identity: no id, no timestamps. `origin` (its doc and list) is a
//! hint for a paste into a view that owns no items (Starred), and the
//! condition on `assignee`, which only means something in the doc it
//! was copied from. Fields are additive within `v: 1`: a reader drops
//! what it does not know.

use serde_json::{Map, Value, json};

use crate::doc::{ItemView, Place, WorkflowState};
use crate::zone;

/// The json payload's own clipboard type.
pub const ITEM_CLIP_TYPE: &str = "application/x-monoplan+json";

/// One copied item: the clone-defining fields of an [`ItemView`].
#[derive(Debug, Clone, PartialEq)]
pub struct ClipItem {
    pub text: String,
    pub notes: Option<String>,
    /// The copying device's wall time, as `ItemView::when`.
    pub when: Option<String>,
    /// The IANA zone a timed `when` is fixed to.
    pub when_zone: Option<String>,
    /// Only carried with a `when`.
    pub event: bool,
    pub duration: Option<u32>,
    pub place: Option<Place>,
    pub state: WorkflowState,
    /// `(text, done)`, in order.
    pub subtasks: Vec<(String, bool)>,
    /// The assignee's account id; a paste keeps it only in `origin`'s doc.
    pub assignee: Option<String>,
    /// `(doc id, list id)` of where the copied item was filed.
    pub origin: Option<(String, String)>,
}

impl ClipItem {
    /// A title alone, as a plain-text paste makes.
    pub fn plain(text: impl Into<String>) -> Self {
        ClipItem {
            text: text.into(),
            notes: None,
            when: None,
            when_zone: None,
            event: false,
            duration: None,
            place: None,
            state: WorkflowState::Backlog,
            subtasks: Vec::new(),
            assignee: None,
            origin: None,
        }
    }

    /// `item` as copied out of the doc `doc_id` names.
    pub fn of(item: &ItemView, doc_id: Option<&str>) -> Self {
        let when = item.when.clone();
        let dated = when.is_some();
        ClipItem {
            text: item.text.clone(),
            notes: Some(item.notes.clone()).filter(|n| !n.is_empty()),
            when_zone: item.when_zone().filter(|_| dated).map(str::to_string),
            event: dated && item.event,
            duration: item.duration.filter(|_| dated),
            place: item.place.clone(),
            state: item.state,
            subtasks: item
                .subtasks
                .iter()
                .map(|s| (s.text.clone(), s.done))
                .collect(),
            assignee: item.assignee.clone(),
            origin: doc_id.map(|d| (d.to_string(), item.list_id.clone())),
            when,
        }
    }

    /// The `when` register value to write: the fixed form when the copy
    /// carried a zone this device can convert to, else the wall time.
    pub fn stored_when(&self) -> Option<String> {
        let when = self.when.as_deref()?;
        Some(
            self.when_zone
                .as_deref()
                .and_then(|z| zone::wall_in_zone(when, z).map(|wall| zone::join(&wall, z)))
                .unwrap_or_else(|| when.to_string()),
        )
    }

    fn to_json(&self) -> Value {
        let mut m = Map::new();
        m.insert("text".into(), json!(self.text));
        if let Some(notes) = &self.notes {
            m.insert("notes".into(), json!(notes));
        }
        if let Some(when) = &self.when {
            m.insert("when".into(), json!(when));
            if let Some(z) = &self.when_zone {
                m.insert("whenZone".into(), json!(z));
            }
            if self.event {
                m.insert("event".into(), json!(true));
            }
            if let Some(d) = self.duration {
                m.insert("duration".into(), json!(d));
            }
        }
        if let Some(place) = &self.place {
            m.insert(
                "place".into(),
                serde_json::to_value(place).unwrap_or(Value::Null),
            );
        }
        m.insert("state".into(), json!(self.state.name()));
        if !self.subtasks.is_empty() {
            let subs: Vec<Value> = self
                .subtasks
                .iter()
                .map(|(text, done)| {
                    if *done {
                        json!({ "text": text, "done": true })
                    } else {
                        json!({ "text": text })
                    }
                })
                .collect();
            m.insert("subtasks".into(), Value::Array(subs));
        }
        if let Some(a) = &self.assignee {
            m.insert("assignee".into(), json!(a));
        }
        if let Some((doc, list)) = &self.origin {
            m.insert("origin".into(), json!({ "docId": doc, "listId": list }));
        }
        Value::Object(m)
    }

    /// One entry of a payload, as leniently as the web reads it: a bad
    /// field is dropped, a bad state is Backlog; only a missing title
    /// spoils the entry.
    fn from_json(v: &Value) -> Option<Self> {
        let e = v.as_object()?;
        let mut item = ClipItem::plain(e.get("text")?.as_str()?);
        let str_of = |k: &str| e.get(k).and_then(Value::as_str).filter(|s| !s.is_empty());
        item.state = str_of("state")
            .and_then(WorkflowState::parse_name)
            .unwrap_or(WorkflowState::Backlog);
        item.notes = str_of("notes").map(str::to_string);
        item.when = str_of("when").map(str::to_string);
        if item.when.is_some() {
            item.when_zone = str_of("whenZone").map(str::to_string);
            item.event = e.get("event") == Some(&Value::Bool(true));
            item.duration = e
                .get("duration")
                .and_then(Value::as_u64)
                .filter(|d| *d > 0)
                .and_then(|d| u32::try_from(d).ok());
        }
        item.place = e.get("place").and_then(parse_place);
        if let Some(subs) = e.get("subtasks").and_then(Value::as_array) {
            item.subtasks = subs
                .iter()
                .filter_map(|s| {
                    let text = s.get("text")?.as_str()?;
                    Some((text.to_string(), s.get("done") == Some(&Value::Bool(true))))
                })
                .collect();
        }
        item.assignee = str_of("assignee").map(str::to_string);
        item.origin = e.get("origin").and_then(|o| {
            let doc = o.get("docId")?.as_str().filter(|s| !s.is_empty())?;
            let list = o.get("listId")?.as_str().filter(|s| !s.is_empty())?;
            Some((doc.to_string(), list.to_string()))
        });
        Some(item)
    }
}

/// A pasted place: a non-empty label, coordinates as an in-range pair
/// or not at all, optional non-empty address and ref.
fn parse_place(raw: &Value) -> Option<Place> {
    let p = raw.as_object()?;
    let label = p.get("label")?.as_str().filter(|l| !l.trim().is_empty())?;
    let lat = p.get("lat").filter(|v| !v.is_null());
    let lon = p.get("lon").filter(|v| !v.is_null());
    let (lat, lon) = match (lat, lon) {
        (None, None) => (None, None),
        (Some(lat), Some(lon)) => {
            let (lat, lon) = (lat.as_f64()?, lon.as_f64()?);
            if !lat.is_finite() || !lon.is_finite() || lat.abs() > 90.0 || lon.abs() > 180.0 {
                return None;
            }
            (Some(lat), Some(lon))
        }
        _ => return None,
    };
    let s = |k: &str| {
        p.get(k)
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    };
    Some(Place {
        label: label.to_string(),
        lat,
        lon,
        address: s("address"),
        reference: s("ref"),
    })
}

/// The three representations of a copy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClipPayloads {
    pub text: String,
    pub html: String,
    pub json: String,
}

/// `items` as the clipboard takes them. `lines`, when given, is the
/// plain text in place of the titles (the Done view's log lines).
pub fn render(items: &[ClipItem], lines: Option<&[String]>) -> ClipPayloads {
    let payload =
        json!({ "v": 1, "items": items.iter().map(ClipItem::to_json).collect::<Vec<_>>() });
    let json = payload.to_string();
    let titled: Vec<&ClipItem> = items.iter().filter(|i| !i.text.is_empty()).collect();
    let text = match lines {
        Some(lines) => lines.join("\n"),
        None => titled
            .iter()
            .map(|i| i.text.as_str())
            .collect::<Vec<_>>()
            .join("\n"),
    };
    let mut html = format!(r#"<ul data-monoplan="{}">"#, escape_html(&json));
    for i in titled {
        html.push_str("<li>");
        html.push_str(&escape_html(&i.text));
        html.push_str("</li>");
    }
    html.push_str("</ul>");
    ClipPayloads { text, html, json }
}

/// The items of a json payload; `None` when it is not one (or another
/// version's).
pub fn parse(raw: &str) -> Option<Vec<ClipItem>> {
    let v: Value = serde_json::from_str(raw).ok()?;
    if v.get("v")?.as_i64()? != 1 {
        return None;
    }
    v.get("items")?
        .as_array()?
        .iter()
        .map(ClipItem::from_json)
        .collect()
}

/// The payload inside an html copy, where an app or a browser passed
/// ours through (re-serialised, with the standard entity escapes).
pub fn from_html(html: &str) -> Option<Vec<ClipItem>> {
    let start = html.find(r#"data-monoplan=""#)? + r#"data-monoplan=""#.len();
    let len = html[start..].find('"')?;
    parse(&unescape_html(&html[start..start + len]))
}

/// A paste: the json payload first, then the html one, then one item
/// per non-empty line of the plain text (a Markdown task marker
/// dropped, so a Done log pastes back as titles). The flag says whether
/// the items are structured copies.
pub fn read(json: Option<&str>, html: Option<&str>, text: Option<&str>) -> (Vec<ClipItem>, bool) {
    if let Some(items) = json.and_then(parse).or_else(|| html.and_then(from_html)) {
        return (items, true);
    }
    let items = text
        .map(plain_lines)
        .unwrap_or_default()
        .into_iter()
        .map(ClipItem::plain)
        .collect();
    (items, false)
}

/// The titles a plain-text paste makes: one per non-empty line, a
/// leading `- ` or `- [x] ` dropped.
pub fn plain_lines(text: &str) -> Vec<String> {
    text.lines()
        .map(|l| {
            let l = l.trim();
            let Some(rest) = l.strip_prefix("- ") else {
                return l;
            };
            let rest = rest.trim_start();
            match rest
                .strip_prefix('[')
                .and_then(|r| r.find(']').map(|at| &r[at + 1..]))
            {
                Some(after) => after.trim_start(),
                None => rest,
            }
        })
        .filter(|l| !l.is_empty())
        .map(str::to_string)
        .collect()
}

/// The Done view's plain-text line for a closed item: a Markdown task
/// line stamped with when it was closed, in the device's time, as the
/// web's `closedLogLine`: `- [x] (2026-03-07 12:34) Replace the boiler`.
/// Cancelled is `[-]`.
pub fn closed_log_line(item: &ItemView) -> String {
    let stamp = jiff::Timestamp::from_millisecond(item.lifecycle_at)
        .map(|t| {
            let d = zone::device_tz().to_datetime(t);
            format!(
                "{:04}-{:02}-{:02} {:02}:{:02}",
                d.year(),
                d.month(),
                d.day(),
                d.hour(),
                d.minute()
            )
        })
        .unwrap_or_default();
    let mark = if item.state == WorkflowState::Cancelled {
        "-"
    } else {
        "x"
    };
    format!("- [{mark}] ({stamp}) {}", item.text)
        .trim_end()
        .to_string()
}

fn escape_html(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

fn unescape_html(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(at) = rest.find('&') {
        out.push_str(&rest[..at]);
        rest = &rest[at..];
        let decoded = rest.find(';').filter(|end| *end <= 10).and_then(|end| {
            let ent = &rest[1..end];
            let ch = if let Some(hex) = ent.strip_prefix("#x").or_else(|| ent.strip_prefix("#X")) {
                u32::from_str_radix(hex, 16).ok().and_then(char::from_u32)
            } else if let Some(dec) = ent.strip_prefix('#') {
                dec.parse().ok().and_then(char::from_u32)
            } else {
                match ent.to_ascii_lowercase().as_str() {
                    "amp" => Some('&'),
                    "quot" => Some('"'),
                    "lt" => Some('<'),
                    "gt" => Some('>'),
                    "apos" => Some('\''),
                    "nbsp" => Some(' '),
                    _ => None,
                }
            };
            ch.map(|c| (c, end))
        });
        match decoded {
            Some((c, end)) => {
                out.push(c);
                rest = &rest[end + 1..];
            }
            None => {
                out.push('&');
                rest = &rest[1..];
            }
        }
    }
    out.push_str(rest);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn full() -> ClipItem {
        ClipItem {
            text: "Dentist <8am> & \"co\"".into(),
            notes: Some("Bring the form\nand the card".into()),
            when: Some("2026-12-20T09:00".into()),
            when_zone: Some("Europe/Madrid".into()),
            event: true,
            duration: Some(45),
            place: Some(Place {
                label: "Clinic".into(),
                lat: Some(40.4),
                lon: Some(-3.7),
                address: Some("Calle 1".into()),
                reference: Some("osm:node/1".into()),
            }),
            state: WorkflowState::InProgress,
            subtasks: vec![("Call".into(), true), ("Pay".into(), false)],
            assignee: Some("acct".into()),
            origin: Some(("doc".into(), "list".into())),
        }
    }

    #[test]
    fn every_carrier_round_trips_the_item() {
        let items = vec![full(), ClipItem::plain("Second")];
        let p = render(&items, None);
        assert_eq!(p.text, "Dentist <8am> & \"co\"\nSecond");
        assert_eq!(parse(&p.json), Some(items.clone()));
        assert_eq!(from_html(&p.html), Some(items.clone()));
        // As a browser hands html back: a charset meta in front.
        let wrapped = format!("<meta charset='utf-8'>{}", p.html);
        assert_eq!(read(None, Some(&wrapped), Some(&p.text)), (items, true));
    }

    #[test]
    fn a_fixed_time_is_stored_on_its_own_zone_clock() {
        zone::set_thread_device_zone(Some("UTC"));
        let mut item = ClipItem::plain("Call");
        item.when = Some("2026-12-20T08:00".into());
        item.when_zone = Some("Europe/Madrid".into());
        assert_eq!(
            item.stored_when().as_deref(),
            Some("2026-12-20T09:00[Europe/Madrid]")
        );
        item.when_zone = None;
        assert_eq!(item.stored_when().as_deref(), Some("2026-12-20T08:00"));
        zone::set_thread_device_zone(None);
    }

    #[test]
    fn reads_the_web_payload() {
        // `renderClip` in js/web/src/itemClip.ts, unknown fields and all.
        let raw = r#"{"v":1,"items":[{"text":"A","state":"todo","when":"2026-12-20","duration":0,"place":{"label":"X","lat":1},"future":3,"origin":{"docId":"d","listId":"l"}},{"text":"B","state":"weird"}]}"#;
        let items = parse(raw).unwrap();
        assert_eq!(items[0].state, WorkflowState::Todo);
        assert_eq!(items[0].when.as_deref(), Some("2026-12-20"));
        assert_eq!(items[0].duration, None);
        assert_eq!(items[0].place, None);
        assert_eq!(items[0].origin, Some(("d".into(), "l".into())));
        assert_eq!(items[1].state, WorkflowState::Backlog);
        assert_eq!(parse(r#"{"v":2,"items":[]}"#), None);
    }

    #[test]
    fn plain_text_pastes_one_title_a_line() {
        let (items, structured) = read(
            None,
            Some("<p>no payload</p>"),
            Some("one\n\n- two\n- [x] (2026-03-07 12:34) three\r\n"),
        );
        assert!(!structured);
        let titles: Vec<&str> = items.iter().map(|i| i.text.as_str()).collect();
        assert_eq!(titles, ["one", "two", "(2026-03-07 12:34) three"]);
    }
}
