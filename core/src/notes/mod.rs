//! The rules of the notes' Markdown (`spec/notes-plan.md` §4), for every
//! client's editor. The notes are the Markdown itself, so nothing here
//! holds a document and nothing touches the doc: a line is read from its
//! own characters, on its own, and an edit is a stretch of text to
//! replace. Only what the notes draw is read (headings, lists,
//! checklists, bold, italic, strikethrough, highlight, code, links);
//! anything else is text as typed. A line that is a file
//! (`![name](file:<id>)`, §5) is a block: a caret stands before or after
//! it, and nothing is typed into or joined onto it.
//!
//! - `markdown`: what a line is and where its spans are; edits to a
//!   line's own marks; HTML.
//! - `cells`: edits by what is seen. The marks are never shown, so an
//!   edit is made to characters with styles and written back.
//! - `slash`: the `/` menu.
//!
//! Offsets are UTF-16 code units, as every editor counts, so the text is
//! `&[u16]` throughout.
//!
//! The web calls these through wasm (`core/web`), the Apple editors
//! through `crates/ffi/src/notes.rs`.

mod cells;
mod command;
mod markdown;
pub mod slash;
#[cfg(test)]
mod tests;

use serde::{Deserialize, Serialize};

pub use cells::{
    Style, backspace, caret_place, character, delete, join_next, link, link_around, markdown,
    newline, paste, step, step_end, style_at, styled, toggle, typed,
};
pub use command::{Command, Outcome, run};
pub use markdown::{
    address, checks, file_line, files, html, indent, line, line_range, lines, set_kind, shorthand,
    tick, typed_address,
};

/// A stretch of text, `start..end`, in UTF-16 units.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Range {
    pub start: usize,
    pub end: usize,
}

impl Range {
    pub fn new(start: usize, end: usize) -> Self {
        Range {
            start,
            end: end.max(start),
        }
    }

    pub fn caret(at: usize) -> Self {
        Range { start: at, end: at }
    }

    pub fn len(&self) -> usize {
        self.end - self.start
    }

    pub fn is_empty(&self) -> bool {
        self.start == self.end
    }

    fn of<'a>(&self, text: &'a [u16]) -> &'a [u16] {
        &text[self.start..self.end]
    }

    fn shifted(self, by: usize) -> Self {
        Range {
            start: self.start + by,
            end: self.end + by,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "type", content = "value")]
pub enum LineKind {
    Text,
    /// 1 to 3.
    Heading(u8),
    Bullet,
    /// The number as it is written.
    Number(u32),
    /// Whether it is ticked.
    Check(bool),
    /// The whole line is a reference to an attachment (`Line::file`),
    /// and all of it is the line's prefix.
    File,
}

impl LineKind {
    pub fn is_list(self) -> bool {
        matches!(
            self,
            LineKind::Bullet | LineKind::Number(_) | LineKind::Check(_)
        )
    }

    /// The same type of line, whatever its number or tick.
    pub fn same(self, other: LineKind) -> bool {
        match (self, other) {
            (LineKind::Check(_), LineKind::Check(_)) => true,
            (LineKind::Number(_), LineKind::Number(_)) => true,
            _ => self == other,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "type", content = "url")]
pub enum Inline {
    Bold,
    Italic,
    Strike,
    Highlight,
    Code,
    Link(String),
}

/// One inline span: its marks, and what stands between them.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Span {
    pub style: Inline,
    pub open: Range,
    pub close: Range,
}

impl Span {
    pub fn content(&self) -> Range {
        Range::new(self.open.end, self.close.start)
    }
}

/// The attachment a line names (`spec/attachments.md`). The id is only
/// what the text says: the doc may hold no such file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileRef {
    pub id: String,
    /// As the text has it, for when the file is not in the doc.
    pub name: String,
    /// Written to be shown as an image.
    pub image: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Line {
    pub kind: LineKind,
    /// How deep a list line is nested.
    pub indent: usize,
    /// The line without its line break.
    pub range: Range,
    /// The marks that make it what it is, with the space after them;
    /// empty on a line of text.
    pub prefix: Range,
    pub spans: Vec<Span>,
    /// With `LineKind::File`, and only then.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file: Option<FileRef>,
}

impl Line {
    pub fn is_file(&self) -> bool {
        self.file.is_some()
    }

    pub fn content(&self) -> Range {
        Range::new(self.prefix.end, self.range.end)
    }
}

/// Replace `range` with `text`, then select `selection` (in the text
/// after).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Edit {
    pub range: Range,
    pub text: Vec<u16>,
    pub selection: Range,
}

impl Edit {
    pub fn applied(&self, old: &[u16]) -> Vec<u16> {
        let mut new = old[..self.range.start].to_vec();
        new.extend(&self.text);
        new.extend(&old[self.range.end..]);
        new
    }
}

pub fn units(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

/// A blank a mark cannot stand against.
fn is_blank(c: u16) -> bool {
    matches!(c, 32 | 9 | 0xA0)
}
