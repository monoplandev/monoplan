//! When the notes' `/` menu opens, what it filters on and when it
//! closes (`spec/notes-plan.md` §4).

use unicode_normalization::UnicodeNormalization;
use unicode_normalization::char::is_combining_mark;

use super::Range;

const SLASH: u16 = 47;
const NEWLINE: u16 = 10;

/// Whether a `/` just typed at `at` opens the menu: at a line's start or
/// after a space.
pub fn opens(text: &[u16], at: usize) -> bool {
    text.get(at) == Some(&SLASH) && (at == 0 || matches!(text[at - 1], NEWLINE | 32))
}

/// The open menu's filter for the text and caret now: what was typed
/// between the `/` at `at` and the caret. None closes it: the `/` is
/// gone, the caret is before it or on another line, or there is a
/// selection.
pub fn filter(text: &[u16], at: usize, selection: Range) -> Option<String> {
    let caret = selection.start;
    if !selection.is_empty() || text.get(at) != Some(&SLASH) || caret <= at || caret > text.len() {
        return None;
    }
    let typed = &text[at + 1..caret];
    (!typed.contains(&NEWLINE)).then(|| String::from_utf16_lossy(typed))
}

/// The entries (indices into `labels`) whose label holds `filter`, case
/// and accents ignored, in the menu's order.
pub fn matches<S: AsRef<str>>(labels: &[S], filter: &str) -> Vec<usize> {
    let filter = folded(filter.trim());
    (0..labels.len())
        .filter(|&i| folded(labels[i].as_ref()).contains(&filter))
        .collect()
}

/// A space with nothing left to match closes the menu, what was typed
/// kept.
pub fn closes<S: AsRef<str>>(labels: &[S], filter: &str) -> bool {
    filter.ends_with(char::is_whitespace) && matches(labels, filter).is_empty()
}

fn folded(s: &str) -> String {
    s.nfd()
        .filter(|c| !is_combining_mark(*c))
        .flat_map(char::to_lowercase)
        .collect()
}
