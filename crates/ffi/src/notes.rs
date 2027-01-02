//! The rules of the notes' Markdown (`monoplan_core::notes`,
//! `spec/notes-plan.md` §4) for the Apple editors: plain synchronous
//! functions of the text, with no engine and no doc.
//!
//! A string is copied on its way across, which is nearly all a call
//! costs (about 2 ms for 100 KB). So the Swift side (`NotesRules.swift`
//! in `MonoplanCore`) sends only the lines a call is about, and is what
//! the apps call; nothing else calls these.
//!
//! The records are the core's with `u32` offsets, uniffi having no
//! `usize`. Offsets are UTF-16 units.

use monoplan_core::notes;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct NotesRange {
    pub start: u32,
    pub end: u32,
}

impl From<notes::Range> for NotesRange {
    fn from(r: notes::Range) -> Self {
        NotesRange {
            start: r.start as u32,
            end: r.end as u32,
        }
    }
}

impl NotesRange {
    /// The range in a text of `len` units, never past its end.
    fn within(self, len: usize) -> notes::Range {
        notes::Range::new((self.start as usize).min(len), (self.end as usize).min(len))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NotesLineKind {
    Text,
    /// 1 to 3.
    Heading(u8),
    Bullet,
    /// The number as it is written.
    Number(u32),
    /// Whether it is ticked.
    Check(bool),
    /// An attachment (`NotesLineRecord::file`).
    File,
}

impl From<notes::LineKind> for NotesLineKind {
    fn from(kind: notes::LineKind) -> Self {
        match kind {
            notes::LineKind::Text => Self::Text,
            notes::LineKind::Heading(n) => Self::Heading(n),
            notes::LineKind::Bullet => Self::Bullet,
            notes::LineKind::Number(n) => Self::Number(n),
            notes::LineKind::Check(done) => Self::Check(done),
            notes::LineKind::File => Self::File,
        }
    }
}

impl From<NotesLineKind> for notes::LineKind {
    fn from(kind: NotesLineKind) -> Self {
        match kind {
            NotesLineKind::Text => Self::Text,
            NotesLineKind::Heading(n) => Self::Heading(n),
            NotesLineKind::Bullet => Self::Bullet,
            NotesLineKind::Number(n) => Self::Number(n),
            NotesLineKind::Check(done) => Self::Check(done),
            NotesLineKind::File => Self::File,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum NotesInline {
    Bold,
    Italic,
    Strike,
    Highlight,
    Code,
    Link(String),
}

impl From<notes::Inline> for NotesInline {
    fn from(style: notes::Inline) -> Self {
        match style {
            notes::Inline::Bold => Self::Bold,
            notes::Inline::Italic => Self::Italic,
            notes::Inline::Strike => Self::Strike,
            notes::Inline::Highlight => Self::Highlight,
            notes::Inline::Code => Self::Code,
            notes::Inline::Link(url) => Self::Link(url),
        }
    }
}

impl From<NotesInline> for notes::Inline {
    fn from(style: NotesInline) -> Self {
        match style {
            NotesInline::Bold => Self::Bold,
            NotesInline::Italic => Self::Italic,
            NotesInline::Strike => Self::Strike,
            NotesInline::Highlight => Self::Highlight,
            NotesInline::Code => Self::Code,
            NotesInline::Link(url) => Self::Link(url),
        }
    }
}

/// How one character is formatted, or what is typed next will be.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NotesStyle {
    pub bold: bool,
    pub italic: bool,
    pub strike: bool,
    pub highlight: bool,
    pub code: bool,
    pub link: Option<String>,
}

impl From<notes::Style> for NotesStyle {
    fn from(s: notes::Style) -> Self {
        NotesStyle {
            bold: s.bold,
            italic: s.italic,
            strike: s.strike,
            highlight: s.highlight,
            code: s.code,
            link: s.link,
        }
    }
}

impl From<NotesStyle> for notes::Style {
    fn from(s: NotesStyle) -> Self {
        notes::Style {
            bold: s.bold,
            italic: s.italic,
            strike: s.strike,
            highlight: s.highlight,
            code: s.code,
            link: s.link,
        }
    }
}

/// `notes::Span`; Swift's own `NotesSpan` has it in `NSRange`s.
#[derive(Debug, Clone, uniffi::Record)]
pub struct NotesSpanRecord {
    pub style: NotesInline,
    pub open: NotesRange,
    pub close: NotesRange,
}

/// `notes::FileRef`: the attachment a line names.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NotesFileRef {
    pub id: String,
    /// As the text has it, for when the file is not in the doc.
    pub name: String,
    pub image: bool,
}

impl From<notes::FileRef> for NotesFileRef {
    fn from(f: notes::FileRef) -> Self {
        NotesFileRef {
            id: f.id,
            name: f.name,
            image: f.image,
        }
    }
}

impl From<NotesFileRef> for notes::FileRef {
    fn from(f: NotesFileRef) -> Self {
        notes::FileRef {
            id: f.id,
            name: f.name,
            image: f.image,
        }
    }
}

/// `notes::Line`; Swift's own `NotesLine` has it in `NSRange`s.
#[derive(Debug, Clone, uniffi::Record)]
pub struct NotesLineRecord {
    pub kind: NotesLineKind,
    pub indent: u32,
    pub range: NotesRange,
    pub prefix: NotesRange,
    pub spans: Vec<NotesSpanRecord>,
    pub file: Option<NotesFileRef>,
}

/// `notes::Command`: what a key or a menu does.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum NotesCommand {
    /// Something typed, in the style picked for it if one was.
    Typed {
        text: String,
        style: Option<NotesStyle>,
    },
    /// Return.
    Newline,
    /// ⇧Return: a line break and nothing else.
    LineBreak,
    Backspace,
    /// The Delete key.
    DeleteForward,
    /// Take out the selection.
    Remove,
    Indent,
    Outdent,
    SetKind {
        kind: NotesLineKind,
    },
    /// The box of the line the selection starts on.
    Tick,
    /// `[] ` just typed at a line's start.
    Shorthand,
    Paste {
        text: String,
    },
    Toggle {
        style: NotesInline,
    },
    /// The address as it is to be stored; none unlinks.
    Link {
        url: Option<String>,
    },
    /// An attachment the doc holds, on a line of its own.
    File {
        file: NotesFileRef,
    },
}

impl From<NotesCommand> for notes::Command {
    fn from(command: NotesCommand) -> Self {
        match command {
            NotesCommand::Typed { text, style } => Self::Typed {
                text,
                style: style.map(Into::into),
            },
            NotesCommand::Newline => Self::Newline,
            NotesCommand::LineBreak => Self::LineBreak,
            NotesCommand::Backspace => Self::Backspace,
            NotesCommand::DeleteForward => Self::Delete,
            NotesCommand::Remove => Self::Remove,
            NotesCommand::Indent => Self::Indent,
            NotesCommand::Outdent => Self::Outdent,
            NotesCommand::SetKind { kind } => Self::SetKind { kind: kind.into() },
            NotesCommand::Tick => Self::Tick,
            NotesCommand::Shorthand => Self::Shorthand,
            NotesCommand::Paste { text } => Self::Paste { text },
            NotesCommand::Toggle { style } => Self::Toggle {
                style: style.into(),
            },
            NotesCommand::Link { url } => Self::Link { url },
            NotesCommand::File { file } => Self::File { file: file.into() },
        }
    }
}

/// `notes::Outcome`; Swift's own `NotesEdit` has it in `NSRange`s.
#[derive(Debug, Clone, uniffi::Record)]
pub struct NotesOutcomeRecord {
    pub range: NotesRange,
    pub text: String,
    pub selection: NotesRange,
    pub as_is: bool,
    pub next: Option<NotesStyle>,
}

/// None when the command does nothing there.
#[uniffi::export]
pub fn notes_run(
    text: String,
    selection: NotesRange,
    command: NotesCommand,
) -> Option<NotesOutcomeRecord> {
    let text = notes::units(&text);
    let done = notes::run(&text, selection.within(text.len()), &command.into())?;
    Some(NotesOutcomeRecord {
        range: done.range.into(),
        text: done.text,
        selection: done.selection.into(),
        as_is: done.as_is,
        next: done.next.map(Into::into),
    })
}

/// `text`, which is one line without its line break, read.
#[uniffi::export]
pub fn notes_line(text: String) -> NotesLineRecord {
    let line = notes::line(&notes::units(&text), 0);
    NotesLineRecord {
        kind: line.kind.into(),
        indent: line.indent as u32,
        range: line.range.into(),
        prefix: line.prefix.into(),
        spans: line
            .spans
            .into_iter()
            .map(|span| NotesSpanRecord {
                style: span.style.into(),
                open: span.open.into(),
                close: span.close.into(),
            })
            .collect(),
        file: line.file.map(Into::into),
    }
}

/// The ids of the attachments the notes name, in order.
#[uniffi::export]
pub fn notes_files(text: String) -> Vec<String> {
    notes::files(&text)
}

/// The type of a picture the notes draw, told from the bytes (the first
/// 12 are enough); None for anything else, which is a file.
#[uniffi::export]
pub fn image_mime(bytes: Vec<u8>) -> Option<String> {
    monoplan_core::image_kind(&bytes).map(|kind| kind.mime().to_string())
}

/// Whether the picture may move: one that does is uploaded as it is.
#[uniffi::export]
pub fn image_is_animated(bytes: Vec<u8>) -> bool {
    monoplan_core::image_is_animated(&bytes)
}

/// `at`, never past the end of `text`.
fn place(text: &[u16], at: u32) -> usize {
    (at as usize).min(text.len())
}

/// Where a caret put at `at` may stand.
#[uniffi::export]
pub fn notes_caret_place(text: String, at: u32) -> u32 {
    let text = notes::units(&text);
    notes::caret_place(&text, place(&text, at)) as u32
}

/// Where an arrow key takes the caret, or (`extend`) a selection's end.
#[uniffi::export]
pub fn notes_step(text: String, at: u32, forward: bool, extend: bool) -> u32 {
    let text = notes::units(&text);
    let step = if extend { notes::step_end } else { notes::step };
    step(&text, place(&text, at), forward) as u32
}

/// Whether a character is seen between `at` and its line's end, or its
/// start.
#[uniffi::export]
pub fn notes_has_character(text: String, at: u32, forward: bool) -> bool {
    let text = notes::units(&text);
    notes::character(&text, place(&text, at), forward).is_some()
}

/// What typing at `at` takes from where it stands.
#[uniffi::export]
pub fn notes_style_at(text: String, at: u32) -> NotesStyle {
    let text = notes::units(&text);
    notes::style_at(&text, place(&text, at)).into()
}

/// Whether all that is selected is in `style`, or what is typed at the
/// caret would be.
#[uniffi::export]
pub fn notes_styled(text: String, selection: NotesRange, style: NotesInline) -> bool {
    let text = notes::units(&text);
    notes::styled(&text, selection.within(text.len()), &style.into())
}

/// A link: its label's place, and where it goes.
#[derive(Debug, Clone, uniffi::Record)]
pub struct NotesLinkRecord {
    pub label: NotesRange,
    pub url: String,
}

/// The link around `at`.
#[uniffi::export]
pub fn notes_link_around(text: String, at: u32) -> Option<NotesLinkRecord> {
    let text = notes::units(&text);
    notes::link_around(&text, place(&text, at)).map(|(label, url)| NotesLinkRecord {
        label: label.into(),
        url,
    })
}

/// `text` when it is one web or mail address and nothing else.
#[uniffi::export]
pub fn notes_address(text: String) -> Option<String> {
    notes::address(&text).map(str::to_string)
}

/// What was typed as an address, `https://` or `mailto:` put before a
/// bare one.
#[uniffi::export]
pub fn notes_typed_address(typed: String) -> Option<String> {
    notes::typed_address(&typed)
}

/// The Markdown of what is seen in `range`.
#[uniffi::export]
pub fn notes_markdown(text: String, range: NotesRange) -> String {
    let text = notes::units(&text);
    notes::markdown(&text, range.within(text.len()))
}

/// The Markdown as HTML.
#[uniffi::export]
pub fn notes_html(markdown: String) -> String {
    notes::html(&markdown)
}

/// Whether a `/` just typed at `at` opens the menu.
#[uniffi::export]
pub fn notes_slash_opens(text: String, at: u32) -> bool {
    notes::slash::opens(&notes::units(&text), at as usize)
}

/// The open menu's filter; none closes it.
#[uniffi::export]
pub fn notes_slash_filter(text: String, at: u32, selection: NotesRange) -> Option<String> {
    let text = notes::units(&text);
    notes::slash::filter(&text, at as usize, selection.within(text.len()))
}

/// The entries (indices into `labels`) that `filter` leaves; none when
/// it closes the menu.
#[uniffi::export]
pub fn notes_slash_matches(labels: Vec<String>, filter: String) -> Option<Vec<u32>> {
    (!notes::slash::closes(&labels, &filter)).then(|| {
        notes::slash::matches(&labels, &filter)
            .into_iter()
            .map(|i| i as u32)
            .collect()
    })
}
