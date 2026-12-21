//! What a line of the notes is, where its inline spans are, and the
//! edits made to a line's own marks (`spec/notes-plan.md` §4).

use super::{Edit, FileRef, Inline, Line, LineKind, Range, Span, is_blank, units};

const NEWLINE: u16 = 10;
const SPACE: u16 = 32;
const TAB: u16 = 9;
const STAR: u16 = 42;
const UNDERSCORE: u16 = 95;
const TILDE: u16 = 126;
const EQUALS: u16 = 61;
const TICK: u16 = 96;
const BACKSLASH: u16 = 92;
const OPEN_BRACKET: u16 = 91;
const CLOSE_BRACKET: u16 = 93;
const OPEN_PAREN: u16 = 40;
const CLOSE_PAREN: u16 = 41;

/// Deeper than this is drawn no further in.
const DEEPEST: usize = 6;

// ---------- lines ----------

/// The line `at` is on, without its line break. `\n` is the only one.
pub fn line_range(text: &[u16], at: usize) -> Range {
    let at = at.min(text.len());
    let start = text[..at]
        .iter()
        .rposition(|&c| c == NEWLINE)
        .map_or(0, |i| i + 1);
    let end = text[at..]
        .iter()
        .position(|&c| c == NEWLINE)
        .map_or(text.len(), |i| at + i);
    Range::new(start, end)
}

/// Every line touching `range`, a last empty one included.
pub fn lines(text: &[u16], range: Range) -> Vec<Line> {
    let mut out = Vec::new();
    let mut at = range.start;
    loop {
        let found = line(text, at);
        let end = found.range.end;
        out.push(found);
        if end >= text.len() || end + 1 > range.end {
            return out;
        }
        at = end + 1;
    }
}

/// How many checklist lines the notes have, `(ticked, all)`: the count
/// on an item's row. A box with nothing after it is not counted.
pub fn checks(text: &str) -> (usize, usize) {
    let mut count = (0, 0);
    // Only a line with a box is read: this is asked of every row.
    for text in text.split('\n').filter(|l| l.contains("] ")) {
        let text = units(text);
        let line = line(&text, 0);
        let LineKind::Check(ticked) = line.kind else {
            continue;
        };
        if line.content().of(&text).iter().all(|c| is_blank(*c)) {
            continue;
        }
        count.0 += usize::from(ticked);
        count.1 += 1;
    }
    count
}

/// The line that names a file, as it is written in the notes. What
/// would end the name early is replaced in it: the name that is shown
/// is the attachment's own.
pub fn file_line(file: &FileRef) -> String {
    let name: String = file
        .name
        .trim()
        .chars()
        .map(|c| match c {
            '[' => '(',
            ']' => ')',
            '\\' => '_',
            c if c.is_control() => ' ',
            c => c,
        })
        .collect();
    let mark = if file.image { "!" } else { "" };
    format!("{mark}[{name}](file:{})", file.id)
}

/// The attachments the notes name, in order, each once.
pub fn files(text: &str) -> Vec<String> {
    let mut ids: Vec<String> = Vec::new();
    for line in text.split('\n').filter(|l| l.contains("](file:")) {
        if let Some(file) = file_ref(&units(line))
            && !ids.contains(&file.id)
        {
            ids.push(file.id);
        }
    }
    ids
}

/// A whole line read as a file: `[name](file:<id>)`, `!` before it for
/// an image, and nothing else.
fn file_ref(line: &[u16]) -> Option<FileRef> {
    // Asked of every line: most are ruled out by their two ends.
    if line.last() != Some(&CLOSE_PAREN) || !matches!(line.first(), Some(&(33 | OPEN_BRACKET))) {
        return None;
    }
    let line = String::from_utf16(line).ok()?;
    let rest = line.strip_prefix('!');
    let image = rest.is_some();
    let rest = rest.unwrap_or(&line).strip_prefix('[')?;
    let (name, id) = rest.strip_suffix(')')?.split_once("](file:")?;
    if name.contains(['[', ']']) || !crate::doc::is_well_formed_id(id) {
        return None;
    }
    Some(FileRef {
        id: id.to_string(),
        name: name.to_string(),
        image,
    })
}

pub fn line(text: &[u16], at: usize) -> Line {
    let range = line_range(text, at);
    let Range { start, end } = range;
    let char = |i: usize| if i < end { text[i] } else { 0 };
    let made = |kind: LineKind, indent: usize, content: usize| Line {
        kind,
        indent,
        range,
        prefix: Range::new(start, content),
        spans: spans(text, Range::new(content, end)),
        file: None,
    };
    if let Some(file) = file_ref(range.of(text)) {
        return Line {
            file: Some(file),
            ..made(LineKind::File, 0, end)
        };
    }

    let mut i = start;
    while char(i) == 35 && i - start < 7 {
        i += 1;
    }
    if i > start && i - start <= 6 && char(i) == SPACE {
        return made(LineKind::Heading((i - start).min(3) as u8), 0, i + 1);
    }

    // A tab is a level, and so are two spaces.
    i = start;
    let mut width = 0;
    while char(i) == SPACE || char(i) == TAB {
        width += if char(i) == TAB { 2 } else { 1 };
        i += 1;
    }
    let indent = (width / 2).min(DEEPEST);
    let mark = char(i);
    if (mark == 45 || mark == STAR || mark == 43) && char(i + 1) == SPACE {
        let at = i + 2;
        if char(at) == OPEN_BRACKET && char(at + 2) == CLOSE_BRACKET && char(at + 3) == SPACE {
            match char(at + 1) {
                SPACE => return made(LineKind::Check(false), indent, at + 4),
                120 | 88 => return made(LineKind::Check(true), indent, at + 4),
                _ => {}
            }
        }
        return made(LineKind::Bullet, indent, i + 2);
    }
    let mut digits = i;
    let mut number: u32 = 0;
    while (48..=57).contains(&char(digits)) && digits - i < 9 {
        number = number * 10 + u32::from(char(digits)) - 48;
        digits += 1;
    }
    if digits > i
        && (char(digits) == 46 || char(digits) == CLOSE_PAREN)
        && char(digits + 1) == SPACE
    {
        return made(LineKind::Number(number), indent, digits + 2);
    }
    made(LineKind::Text, 0, start)
}

// ---------- inline ----------

/// The spans in a stretch of one line, outer before inner.
pub(super) fn spans(text: &[u16], range: Range) -> Vec<Span> {
    let chars = &text[range.start..range.end];
    InlineScan {
        chars,
        base: range.start,
        closed: vec![false; chars.len()],
        found: Vec::new(),
        labels: Vec::new(),
    }
    .run()
}

struct InlineScan<'a> {
    chars: &'a [u16],
    base: usize,
    /// Characters no emphasis mark is looked for in: code, a link's
    /// address, an escaped character.
    closed: Vec<bool>,
    found: Vec<Span>,
    labels: Vec<Range>,
}

/// A run of marks: what is left of it, and what it can do.
struct Run {
    char: u16,
    start: usize,
    count: usize,
    whole: usize,
    opens: bool,
    closes: bool,
}

struct FoundLink {
    url: String,
    close: usize,
    end: usize,
}

impl InlineScan<'_> {
    fn run(mut self) -> Vec<Span> {
        self.escapes();
        self.code();
        self.links();
        // A link's label is its own: no span runs across its edge.
        let mut from = 0;
        let mut outside = Vec::new();
        for label in self.labels.clone() {
            self.emphasis(&[label]);
            outside.push(Range::new(from, label.start));
            from = label.end;
        }
        outside.push(Range::new(from, self.chars.len()));
        self.emphasis(&outside);
        self.found
            .sort_by(|a, b| (a.open.start.cmp(&b.open.start)).then(b.close.end.cmp(&a.close.end)));
        self.found
    }

    fn add(&mut self, style: Inline, open: Range, close: Range) {
        self.found.push(Span {
            style,
            open: open.shifted(self.base),
            close: close.shifted(self.base),
        });
    }

    fn escapes(&mut self) {
        let mut i = 0;
        while i + 1 < self.chars.len() {
            let next = self.chars[i + 1];
            let punctuation = next < 128 && !is_word(next) && next != SPACE && next != TAB;
            if self.chars[i] == BACKSLASH && punctuation {
                self.closed[i] = true;
                self.closed[i + 1] = true;
                i += 2;
            } else {
                i += 1;
            }
        }
    }

    fn length(&self, c: u16, at: usize, end: usize) -> usize {
        (at..end)
            .take_while(|&i| self.chars[i] == c && !self.closed[i])
            .count()
    }

    fn code(&mut self) {
        let len = self.chars.len();
        let mut i = 0;
        while i < len {
            let n = self.length(TICK, i, len);
            if n == 0 {
                i += 1;
                continue;
            }
            let mut j = i + n;
            let mut end = None;
            while j < len {
                let m = self.length(TICK, j, len);
                if m == n {
                    end = Some(j);
                    break;
                }
                j += m.max(1);
            }
            let Some(end) = end else {
                i += n;
                continue;
            };
            self.add(Inline::Code, Range::new(i, i + n), Range::new(end, end + n));
            self.closed[i..end + n].fill(true);
            i = end + n;
        }
    }

    fn links(&mut self) {
        let mut i = 0;
        while i < self.chars.len() {
            let link = (self.chars[i] == OPEN_BRACKET && !self.closed[i])
                .then(|| self.link(i))
                .flatten();
            let Some(link) = link else {
                i += 1;
                continue;
            };
            self.add(
                Inline::Link(link.url),
                Range::new(i, i + 1),
                Range::new(link.close, link.end),
            );
            self.labels.push(Range::new(i + 1, link.close));
            self.closed[i] = true;
            self.closed[link.close..link.end].fill(true);
            i = link.end;
        }
    }

    fn link(&self, i: usize) -> Option<FoundLink> {
        let chars = self.chars;
        let mut depth = 0;
        let mut j = i;
        while j < chars.len() {
            if !self.closed[j] && chars[j] == OPEN_BRACKET {
                depth += 1;
            }
            if !self.closed[j] && chars[j] == CLOSE_BRACKET {
                depth -= 1;
                if depth == 0 {
                    break;
                }
            }
            j += 1;
        }
        if j <= i + 1 || j + 1 >= chars.len() || chars[j + 1] != OPEN_PAREN {
            return None;
        }
        let mut k = j + 2;
        let mut parens = 1;
        while k < chars.len() {
            match chars[k] {
                SPACE | TAB => return None,
                OPEN_PAREN => parens += 1,
                CLOSE_PAREN => parens -= 1,
                _ => {}
            }
            if parens == 0 {
                break;
            }
            k += 1;
        }
        if k >= chars.len() || k <= j + 2 {
            return None;
        }
        Some(FoundLink {
            url: String::from_utf16_lossy(&chars[j + 2..k]),
            close: j,
            end: k + 1,
        })
    }

    /// CommonMark's way of pairing marks ("process emphasis"), so that
    /// what is bold here is bold elsewhere; `~~` and `==` are paired
    /// beside them. One leniency: a mark may stand between a letter and
    /// punctuation, where CommonMark has it be text.
    fn emphasis(&mut self, ranges: &[Range]) {
        let chars = self.chars;
        let mut runs: Vec<Run> = Vec::new();
        for range in ranges {
            let mut i = range.start;
            while i < range.end {
                let c = chars[i];
                if self.closed[i] || !matches!(c, STAR | UNDERSCORE | TILDE | EQUALS) {
                    i += 1;
                    continue;
                }
                let n = self.length(c, i, range.end);
                let before = if i > 0 { chars[i - 1] } else { SPACE };
                let after = chars.get(i + n).copied().unwrap_or(SPACE);
                let mut opens = !is_blank(after);
                let mut closes = !is_blank(before);
                if c == UNDERSCORE {
                    opens = opens && !is_word(before);
                    closes = closes && !is_word(after);
                }
                if (c == STAR || c == UNDERSCORE || n == 2) && (opens || closes) {
                    runs.push(Run {
                        char: c,
                        start: i,
                        count: n,
                        whole: n,
                        opens,
                        closes,
                    });
                }
                i += n;
            }
        }
        let mut at = 0;
        while at < runs.len() {
            let from = if runs[at].closes && runs[at].count > 0 {
                runs[..at].iter().rposition(|open| pairs(open, &runs[at]))
            } else {
                None
            };
            let Some(from) = from else {
                at += 1;
                continue;
            };
            let (open, close) = (&runs[from], &runs[at]);
            let size = open.count.min(close.count).min(2);
            let style = match (close.char, size) {
                (TILDE, _) => Inline::Strike,
                (EQUALS, _) => Inline::Highlight,
                (_, 2) => Inline::Bold,
                _ => Inline::Italic,
            };
            let inner = open.start + open.count - size;
            let closing = close.start;
            self.add(
                style,
                Range::new(inner, inner + size),
                Range::new(closing, closing + size),
            );
            runs[from].count -= size;
            runs[at].start += size;
            runs[at].count -= size;
            runs.drain(from + 1..at);
            at = from + 1;
            if runs[from].count == 0 {
                runs.remove(from);
                at -= 1;
            }
        }
    }
}

fn pairs(open: &Run, close: &Run) -> bool {
    if open.char != close.char || !open.opens || open.count == 0 {
        return false;
    }
    if open.char == TILDE || open.char == EQUALS {
        return true;
    }
    // CommonMark's "multiple of 3" rule.
    !(open.closes || close.opens)
        || !(open.whole + close.whole).is_multiple_of(3)
        || (open.whole.is_multiple_of(3) && close.whole.is_multiple_of(3))
}

fn is_word(c: u16) -> bool {
    c >= 128 || matches!(c, 48..=57 | 65..=90 | 97..=122)
}

// ---------- lines' marks ----------

/// Tab and ⇧Tab on list lines. None when none of the lines is one.
pub fn indent(text: &[u16], selection: Range, deeper: bool) -> Option<Edit> {
    rewrite(text, selection, |line| {
        if !line.kind.is_list() {
            return None;
        }
        let old = line.prefix.of(text);
        if deeper {
            let mut new = if line.indent < DEEPEST {
                vec![TAB]
            } else {
                vec![]
            };
            new.extend(old);
            return Some(new);
        }
        if old.first() == Some(&TAB) {
            return Some(old[1..].to_vec());
        }
        let spaces = old.iter().take(2).take_while(|&&c| c == SPACE).count();
        Some(old[spaces..].to_vec())
    })
}

/// Make the selected lines `kind`; they become text when they all are
/// that already. A file stays one.
pub fn set_kind(text: &[u16], selection: Range, kind: LineKind) -> Option<Edit> {
    let all = lines(text, selection);
    let several = all.len() > 1;
    let off = kind == LineKind::Text
        || kind == LineKind::File
        || all
            .iter()
            .filter(|line| !line.is_file())
            .all(|line| line.kind.same(kind));
    let mut n = 0;
    rewrite(text, selection, |line| {
        if line.is_file() {
            return None;
        }
        // A blank line among several stays one.
        if off || (several && line.range.is_empty()) {
            return Some(vec![]);
        }
        let mark = match kind {
            LineKind::Text | LineKind::File => return Some(vec![]),
            LineKind::Heading(level) => return Some(units(&("#".repeat(level.into()) + " "))),
            LineKind::Bullet => "- ".to_string(),
            LineKind::Check(_) => "- [ ] ".to_string(),
            LineKind::Number(_) => {
                n += 1;
                format!("{n}. ")
            }
        };
        let prefix = line.prefix.of(text);
        let mut new: Vec<u16> = prefix
            .iter()
            .copied()
            .take_while(|&c| c == SPACE || c == TAB)
            .collect();
        new.extend(units(&mark));
        Some(new)
    })
}

/// Give the selected lines the marks `prefix` answers, None leaving one
/// as it is, the selection staying on the characters it was on.
fn rewrite(
    text: &[u16],
    selection: Range,
    mut prefix: impl FnMut(&Line) -> Option<Vec<u16>>,
) -> Option<Edit> {
    let all = lines(text, selection);
    let whole = Range::new(all.first()?.range.start, all.last()?.range.end);
    let mut out: Vec<u16> = Vec::new();
    let mut any = false;
    let (mut start, mut end) = (selection.start, selection.end);
    for (i, line) in all.iter().enumerate() {
        if i > 0 {
            out.push(NEWLINE);
        }
        let new = prefix(line);
        any |= new.is_some();
        let marks = new.unwrap_or_else(|| line.prefix.of(text).to_vec());
        // Where the line, and its text, start in the text after.
        let line_at = whole.start + out.len();
        let content_at = line_at + marks.len();
        let moved = |old: usize, now: usize| {
            if old < line.range.start || old > line.range.end {
                return now;
            }
            if line.is_file() {
                return line_at + old - line.range.start;
            }
            content_at + old.saturating_sub(line.content().start)
        };
        start = moved(selection.start, start);
        end = moved(selection.end, end);
        out.extend(marks);
        out.extend(line.content().of(text));
    }
    any.then(|| Edit {
        range: whole,
        text: out,
        selection: Range::new(start, end.max(start)),
    })
}

/// Tick or untick the check line at `at`: one character.
pub fn tick(text: &[u16], at: usize) -> Option<Edit> {
    let line = line(text, at);
    let LineKind::Check(done) = line.kind else {
        return None;
    };
    let inside = Range::new(line.prefix.end - 3, line.prefix.end - 2);
    Some(Edit {
        range: inside,
        text: units(if done { " " } else { "x" }),
        selection: Range::caret(inside.end),
    })
}

/// `[] ` and `[ ] ` typed at the start of a line: a checklist line,
/// without its dash. Asked once the space has been typed.
pub fn shorthand(text: &[u16], selection: Range) -> Option<Edit> {
    if !selection.is_empty() {
        return None;
    }
    let line = line(text, selection.start);
    let content = line.content().start;
    if !matches!(line.kind, LineKind::Text | LineKind::Bullet) || selection.start < content {
        return None;
    }
    let range = Range::new(content, selection.start);
    let typed = String::from_utf16_lossy(range.of(text));
    let marks = if line.kind == LineKind::Bullet {
        "[ ] "
    } else {
        "- [ ] "
    };
    if (typed != "[] " && typed != "[ ] ") || typed == marks {
        return None;
    }
    Some(Edit {
        range,
        text: units(marks),
        selection: Range::caret(content + marks.len()),
    })
}

/// `text` when it is one web or mail address and nothing else.
pub fn address(text: &str) -> Option<&str> {
    let text = text.trim();
    if text.contains(char::is_whitespace) {
        return None;
    }
    let (scheme, rest) = text.split_once(':')?;
    let rest = match scheme.to_ascii_lowercase().as_str() {
        "http" | "https" => rest.strip_prefix("//")?,
        "mailto" => rest,
        _ => return None,
    };
    (!rest.is_empty()).then_some(text)
}

/// What was typed as an address, `https://` (or `mailto:`) put before a
/// bare one.
pub fn typed_address(typed: &str) -> Option<String> {
    let typed = typed.trim();
    if typed.is_empty() {
        return None;
    }
    if let Some(whole) = address(typed) {
        return Some(whole.to_string());
    }
    // Another scheme is not a bare address.
    let scheme = typed.split_once(':').is_some_and(|(scheme, rest)| {
        !scheme.contains('.')
            && scheme
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '+' || c == '-')
            && !rest.starts_with(|c: char| c.is_ascii_digit())
    });
    if scheme {
        return None;
    }
    let scheme = if typed.contains('@') {
        "mailto:"
    } else {
        "https://"
    };
    address(&format!("{scheme}{typed}")).map(str::to_string)
}

// ---------- HTML ----------

/// The Markdown as HTML, for a copy into an app that takes formatted
/// text.
pub fn html(markdown: &str) -> String {
    let text = units(markdown);
    let mut out = String::new();
    // The lists open, outermost first.
    let mut open: Vec<&str> = Vec::new();
    fn close(out: &mut String, open: &mut Vec<&str>, depth: usize) {
        while open.len() > depth {
            let tag = open.pop().unwrap_or_default();
            out.push_str(&format!("</li></{tag}>"));
        }
    }
    for line in lines(&text, Range::new(0, text.len())) {
        let inside = inline_html(&text, &line);
        if !line.kind.is_list() {
            close(&mut out, &mut open, 0);
            if let LineKind::Heading(level) = line.kind {
                out.push_str(&format!("<h{level}>{inside}</h{level}>"));
            } else if let Some(file) = &line.file {
                // The bytes are not in the notes: another app gets the name.
                out.push_str(&format!("<p>{}</p>", escaped(&file.name)));
            } else if !line.range.is_empty() {
                out.push_str(&format!("<p>{inside}</p>"));
            }
            continue;
        }
        let (mut tag, mut mark, mut start) = ("ul", "", String::new());
        match line.kind {
            LineKind::Number(n) => {
                tag = "ol";
                if n != 1 {
                    start = format!(" start=\"{n}\"");
                }
            }
            LineKind::Check(done) => mark = if done { "\u{2611} " } else { "\u{2610} " },
            _ => {}
        }
        let depth = line.indent.min(open.len()) + 1;
        close(&mut out, &mut open, depth);
        if open.len() == depth {
            if open[depth - 1] == tag {
                out.push_str("</li>");
            } else {
                close(&mut out, &mut open, depth - 1);
            }
        }
        if open.len() < depth {
            open.push(tag);
            out.push_str(&format!("<{tag}{start}>"));
        }
        out.push_str(&format!("<li>{mark}{inside}"));
    }
    close(&mut out, &mut open, 0);
    out
}

fn inline_html(text: &[u16], line: &Line) -> String {
    let mut tags: Vec<(Range, String)> = Vec::new();
    for span in &line.spans {
        let (open, close) = match &span.style {
            Inline::Bold => ("<strong>".into(), "</strong>"),
            Inline::Italic => ("<em>".into(), "</em>"),
            Inline::Strike => ("<s>".into(), "</s>"),
            Inline::Highlight => ("<mark>".into(), "</mark>"),
            Inline::Code => ("<code>".into(), "</code>"),
            Inline::Link(url) if address(url).is_some() => {
                (format!("<a href=\"{}\">", escaped(url)), "</a>")
            }
            Inline::Link(_) => (String::new(), ""),
        };
        tags.push((span.open, open));
        tags.push((span.close, close.to_string()));
    }
    tags.sort_by_key(|(range, _)| range.start);
    let seen = |from: usize, to: usize| escaped(&String::from_utf16_lossy(&text[from..to]));
    let mut out = String::new();
    let mut plain = line.content().start;
    for (range, tag) in tags {
        out.push_str(&seen(plain, range.start));
        out.push_str(&tag);
        plain = range.end;
    }
    out.push_str(&seen(plain, line.range.end));
    out
}

fn escaped(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}
