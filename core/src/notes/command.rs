//! What a key or a menu does, as one call: an editor sends the text, the
//! selection and the command, and makes the edit it gets back. The
//! choices between the rules (what Backspace is at a line's start, what
//! pasting an address over a selection is) are made here, so that every
//! editor makes the same.

use serde::{Deserialize, Serialize};

use super::{
    Edit, FileRef, Inline, LineKind, Range, Style, address, backspace, caret_place, character,
    delete, file_line, indent, join_next, link, newline, paste, set_kind, shorthand, tick, toggle,
    typed, units,
};

#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase", tag = "type")]
pub enum Command {
    /// Something typed, in the style picked for it if one was.
    Typed {
        text: String,
        #[serde(default)]
        style: Option<Style>,
    },
    /// Return.
    Newline,
    /// ⇧Return: a line break and nothing else.
    LineBreak,
    /// Backspace and Delete.
    Backspace,
    Delete,
    /// Take out the selection (a cut, a word or line form of Backspace).
    Remove,
    /// Tab and ⇧Tab.
    Indent,
    Outdent,
    SetKind {
        kind: LineKind,
    },
    /// The box of the line the selection starts on.
    Tick,
    Shorthand,
    Paste {
        text: String,
    },
    Toggle {
        style: Inline,
    },
    /// The address as it is to be stored; none unlinks.
    Link {
        url: Option<String>,
    },
    /// An attachment the doc holds, on a line of its own.
    File {
        file: FileRef,
    },
}

/// The edit to make, with the text as a string.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Outcome {
    pub range: Range,
    pub text: String,
    pub selection: Range,
    /// The edit is the one a text view makes of the key by itself. A
    /// view that groups its own typing for undo is left to make it.
    #[serde(skip)]
    pub as_is: bool,
    /// The style to go on typing in, when it isn't the one of the place
    /// the caret is in.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub next: Option<Style>,
}

/// None when the command does nothing there.
pub fn run(text: &[u16], selection: Range, command: &Command) -> Option<Outcome> {
    let selection = Range::new(
        selection.start.min(text.len()),
        selection.end.min(text.len()),
    );
    let mut next = None;
    let mut as_is = false;
    let edit = match command {
        Command::Typed { text: new, style } => {
            let (edit, style) = typed(text, selection, new, style.as_ref());
            next = style;
            as_is = edit.is_none();
            Some(edit.unwrap_or_else(|| replaced(selection, new)))
        }
        Command::Newline => {
            let edit = newline(text, selection);
            as_is = edit.is_none();
            Some(edit.unwrap_or_else(|| replaced(selection, "\n")))
        }
        Command::LineBreak => Some(paste(text, selection, "\n")),
        Command::Backspace | Command::Delete | Command::Remove => {
            let forward = *command == Command::Delete;
            let range = if !selection.is_empty() {
                Some(selection)
            } else if *command == Command::Remove {
                None
            } else {
                character(text, selection.start, forward)
            };
            match range {
                Some(range) => match delete(text, range) {
                    Some((edit, style)) => {
                        next = style;
                        Some(edit)
                    }
                    None => {
                        as_is = true;
                        Some(removed(text, range))
                    }
                },
                None if *command == Command::Remove => None,
                None if forward => join_next(text, selection),
                None => backspace(text, selection),
            }
        }
        Command::Indent => indent(text, selection, true),
        Command::Outdent => indent(text, selection, false),
        Command::SetKind { kind } => set_kind(text, selection, *kind),
        Command::Tick => tick(text, selection.start),
        Command::Shorthand => shorthand(text, selection),
        Command::Paste { text: new } => {
            let new = new.replace("\r\n", "\n").replace('\r', "\n");
            let over = String::from_utf16_lossy(selection.of(text));
            match address(&new) {
                Some(url) if !selection.is_empty() && address(&over).is_none() => {
                    // Nothing to link in a selected file: it is replaced.
                    link(text, selection, Some(url)).or_else(|| Some(paste(text, selection, &new)))
                }
                _ => Some(paste(text, selection, &new)),
            }
        }
        Command::Toggle { style } => toggle(text, selection, style),
        Command::Link { url } => link(text, selection, url.as_deref()),
        Command::File { file } => Some(paste(text, selection, &file_line(file))),
    }?;
    Some(Outcome {
        range: edit.range,
        text: String::from_utf16_lossy(&edit.text),
        selection: edit.selection,
        as_is,
        next,
    })
}

fn replaced(range: Range, new: &str) -> Edit {
    let text = units(new);
    let caret = Range::caret(range.start + text.len());
    Edit {
        range,
        text,
        selection: caret,
    }
}

fn removed(text: &[u16], range: Range) -> Edit {
    let edit = replaced(range, "");
    let caret = caret_place(&edit.applied(text), range.start);
    Edit {
        selection: Range::caret(caret),
        ..edit
    }
}
