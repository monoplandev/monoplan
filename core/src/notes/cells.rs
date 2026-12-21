//! Editing the notes' Markdown by what is seen (`spec/notes-plan.md` §4
//! "Editing what is seen"). The marks are never shown, so an edit cannot
//! be left to break them: a line is read as characters with styles
//! (cells), the edit is made to those, and the line is written back as
//! Markdown. Only the lines an edit touches are written, and of those
//! only what differs is replaced.

use serde::{Deserialize, Serialize};
use unicode_segmentation::UnicodeSegmentation;

use super::markdown::{indent, line, line_range, lines, spans};
use super::{Edit, Inline, Line, LineKind, Range, is_blank, units};

const NEWLINE: u16 = 10;
const TICK: u16 = 96;

/// How one character is formatted, or what is typed next will be.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Style {
    pub bold: bool,
    pub italic: bool,
    pub strike: bool,
    pub highlight: bool,
    pub code: bool,
    pub link: Option<String>,
}

impl Style {
    pub fn has(&self, style: &Inline) -> bool {
        match style {
            Inline::Bold => self.bold,
            Inline::Italic => self.italic,
            Inline::Strike => self.strike,
            Inline::Highlight => self.highlight,
            Inline::Code => self.code,
            Inline::Link(_) => self.link.is_some(),
        }
    }

    pub fn set(&mut self, style: &Inline, on: bool) {
        match style {
            Inline::Bold => self.bold = on,
            Inline::Italic => self.italic = on,
            Inline::Strike => self.strike = on,
            Inline::Highlight => self.highlight = on,
            Inline::Code => self.code = on,
            Inline::Link(url) => self.link = on.then(|| url.clone()),
        }
    }

    fn is_plain(&self) -> bool {
        *self == Style::default()
    }
}

/// The styles whose marks cannot stand against a space.
const PAIRED: [Inline; 4] = [
    Inline::Bold,
    Inline::Italic,
    Inline::Strike,
    Inline::Highlight,
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Cell {
    pub unit: u16,
    pub style: Style,
}

fn cells_of(text: &[u16], style: &Style) -> Vec<Cell> {
    text.iter()
        .map(|&unit| Cell {
            unit,
            style: style.clone(),
        })
        .collect()
}

/// What is seen of a line, and where each of it is in the text.
pub(super) struct Read {
    pub cells: Vec<Cell>,
    pub offsets: Vec<usize>,
}

impl Read {
    /// How many of the line's characters are before `at`.
    fn index(&self, at: usize) -> usize {
        self.offsets.partition_point(|&offset| offset < at)
    }
}

/// A line written as Markdown, and where each cell is in it.
pub(super) struct Written {
    pub text: Vec<u16>,
    pub offsets: Vec<usize>,
}

/// A line apart: its marks, its characters, and its text as it was
/// written when nothing has changed it.
#[derive(Clone, Default)]
struct Row {
    prefix: Vec<u16>,
    cells: Vec<Cell>,
    source: Option<Vec<u16>>,
}

impl Row {
    fn read(text: &[u16], line: &Line) -> Row {
        Row {
            prefix: line.prefix.of(text).to_vec(),
            cells: cells(text, line).cells,
            source: Some(line.content().of(text).to_vec()),
        }
    }

    fn joined(self, next: Row) -> Row {
        if self.cells.is_empty() {
            return Row {
                prefix: self.prefix,
                ..next
            };
        }
        if next.cells.is_empty() {
            return self;
        }
        let mut cells = self.cells;
        cells.extend(next.cells);
        Row {
            prefix: self.prefix,
            cells,
            source: None,
        }
    }

    fn written(&self) -> Written {
        if let Some(source) = &self.source {
            let text = [self.prefix.as_slice(), source].concat();
            let read = cells(&text, &line(&text, 0));
            if read.cells.len() == self.cells.len() {
                return Written {
                    text,
                    offsets: read.offsets,
                };
            }
        }
        let written = write(&self.cells);
        Written {
            text: [self.prefix.as_slice(), &written.text].concat(),
            offsets: written
                .offsets
                .iter()
                .map(|at| at + self.prefix.len())
                .collect(),
        }
    }
}

// ---------- reading ----------

pub(super) fn cells(text: &[u16], line: &Line) -> Read {
    let content = line.content();
    let base = content.start;
    let mut styles = vec![Style::default(); content.len()];
    let mut marks = vec![false; content.len()];
    for span in &line.spans {
        let inside = span.content();
        for style in &mut styles[inside.start - base..inside.end - base] {
            style.set(&span.style, true);
        }
        for range in [span.open, span.close] {
            marks[range.start - base..range.end - base].fill(true);
        }
    }
    let mut read = Read {
        cells: Vec::new(),
        offsets: Vec::new(),
    };
    for (i, style) in styles.into_iter().enumerate() {
        if !marks[i] {
            read.cells.push(Cell {
                unit: text[base + i],
                style,
            });
            read.offsets.push(base + i);
        }
    }
    read
}

/// What typing at `at` takes from where it stands.
pub fn style_at(text: &[u16], at: usize) -> Style {
    let mut style = Style::default();
    for span in line(text, at).spans {
        let inside = span.content();
        if inside.start <= at && at <= inside.end {
            style.set(&span.style, true);
        }
    }
    style
}

/// Where a caret put at `at` stands among marks that are not shown:
/// against the character before, so that typing goes on as it is, but
/// past the end of a link or code; at a line's start, against the
/// character after.
pub fn caret_place(text: &[u16], at: usize) -> usize {
    let line = line(text, at);
    let content = line.content();
    if at < content.start {
        return content.start;
    }
    if line.spans.is_empty() {
        return at;
    }
    let mut marks: Vec<(Range, bool, bool)> = Vec::new();
    for span in &line.spans {
        let closed = matches!(span.style, Inline::Link(_) | Inline::Code);
        marks.push((span.open, true, closed));
        marks.push((span.close, false, closed));
    }
    // The run of marks `at` is in.
    let mut start = at;
    while let Some((mark, ..)) = marks
        .iter()
        .find(|(m, ..)| m.start < start && start <= m.end)
    {
        start = mark.start;
    }
    let (mut place, mut walk) = (start, start);
    while let Some(&(mark, opens, closed)) = marks.iter().find(|(m, ..)| m.start == walk) {
        walk = mark.end;
        if start == content.start {
            if opens && closed {
                break;
            }
            place = walk;
        } else if !opens && closed {
            place = walk;
        }
    }
    place
}

// ---------- writing ----------

#[derive(Clone, PartialEq)]
enum Mark {
    Bold,
    Italic,
    Strike,
    Highlight,
    Code,
    Link(String),
}

fn marks(style: &Style) -> Vec<Mark> {
    let mut out = Vec::new();
    if let Some(url) = &style.link {
        out.push(Mark::Link(url.clone()));
    }
    for (on, mark) in [
        (style.bold, Mark::Bold),
        (style.italic, Mark::Italic),
        (style.strike, Mark::Strike),
        (style.highlight, Mark::Highlight),
        (style.code, Mark::Code),
    ] {
        if on {
            out.push(mark);
        }
    }
    out
}

/// Marks stand against a character, never a space: one that would have
/// a space inside its edge starts after it, or ends before.
/// `everywhere`: at the edges of links and code too, where a mark may
/// have to end and start again.
fn trimmed(cells: &[Cell], everywhere: bool) -> Vec<Cell> {
    let mut cells = cells.to_vec();
    for style in &PAIRED {
        let mut i = 0;
        while i < cells.len() {
            if !cells[i].style.has(style) {
                i += 1;
                continue;
            }
            let from = &cells[i].style;
            let end = i + cells[i..]
                .iter()
                .take_while(|cell| {
                    cell.style.has(style)
                        && (!everywhere
                            || (cell.style.link == from.link && cell.style.code == from.code))
                })
                .count();
            let (mut a, mut b) = (i, end);
            while a < b && is_blank(cells[a].unit) {
                cells[a].style.set(style, false);
                a += 1;
            }
            while b > a && is_blank(cells[b - 1].unit) {
                b -= 1;
                cells[b].style.set(style, false);
            }
            i = end;
        }
    }
    cells
}

pub(super) fn write(all: &[Cell]) -> Written {
    let cells = trimmed(all, false);
    if cells.iter().all(|cell| cell.style.is_plain()) {
        return Written {
            text: cells.iter().map(|cell| cell.unit).collect(),
            offsets: (0..cells.len()).collect(),
        };
    }
    if let Some(way) = reads_back(&cells).or_else(|| reads_back(&trimmed(all, true))) {
        return way;
    }
    // Styles that meet inside a word in a way Markdown has no writing
    // for: one goes, rather than marks being seen.
    for (italic, bold) in [(true, false), (false, true), (true, true)] {
        let mut fewer = all.to_vec();
        for cell in &mut fewer {
            cell.style.italic &= !italic;
            cell.style.bold &= !bold;
        }
        if let Some(way) = reads_back(&trimmed(&fewer, true)) {
            return way;
        }
    }
    emit(&cells, "**", "*")
}

/// The writing of `cells` that is read as them, if there is one. `*`
/// beside `**` can be read another way; `_` then is not.
fn reads_back(cells: &[Cell]) -> Option<Written> {
    [("**", "*"), ("**", "_"), ("__", "*"), ("__", "_")]
        .into_iter()
        .find_map(|(bold, italic)| {
            let way = emit(cells, bold, italic);
            let range = Range::new(0, way.text.len());
            let line = Line {
                kind: LineKind::Text,
                indent: 0,
                range,
                prefix: Range::caret(0),
                spans: spans(&way.text, range),
            };
            (self::cells(&way.text, &line).cells == cells).then_some(way)
        })
}

fn emit(cells: &[Cell], bold: &str, italic: &str) -> Written {
    let mut fence = "`".to_string();
    while has_run(cells, fence.len()) {
        fence.push('`');
    }
    let open = |mark: &Mark| match mark {
        Mark::Bold => bold.to_string(),
        Mark::Italic => italic.to_string(),
        Mark::Strike => "~~".to_string(),
        Mark::Highlight => "==".to_string(),
        Mark::Code => fence.clone(),
        Mark::Link(_) => "[".to_string(),
    };
    let close = |mark: &Mark| match mark {
        Mark::Link(url) => format!("]({url})"),
        _ => open(mark),
    };
    let wanted: Vec<Vec<Mark>> = cells.iter().map(|cell| marks(&cell.style)).collect();
    let extent = |mark: &Mark, from: usize| {
        from + wanted[from..]
            .iter()
            .take_while(|marks| marks.contains(mark))
            .count()
    };
    let mut out: Vec<u16> = Vec::new();
    let mut offsets = Vec::new();
    let mut stack: Vec<Mark> = Vec::new();
    let pop = |stack: &mut Vec<Mark>, out: &mut Vec<u16>| {
        if let Some(mark) = stack.pop() {
            out.extend(units(&close(&mark)));
        }
    };
    for (i, cell) in cells.iter().enumerate() {
        let target = &wanted[i];
        while stack.iter().any(|mark| !target.contains(mark)) {
            pop(&mut stack, &mut out);
        }
        // Nothing opens inside code, and a link is not split where a
        // mark around it ends.
        if stack.last() == Some(&Mark::Code) && target.iter().any(|mark| !stack.contains(mark)) {
            pop(&mut stack, &mut out);
        }
        if let Some(link) = target.iter().find(|mark| matches!(mark, Mark::Link(_)))
            && !stack.contains(link)
        {
            let end = extent(link, i);
            while stack.iter().any(|mark| extent(mark, i) < end) {
                pop(&mut stack, &mut out);
            }
        }
        let mut missing: Vec<(&Mark, usize)> = target
            .iter()
            .filter(|mark| !stack.contains(mark))
            .map(|mark| (mark, extent(mark, i)))
            .collect();
        // The longest outermost, code innermost.
        missing.sort_by_key(|(mark, end)| (**mark == Mark::Code, std::cmp::Reverse(*end)));
        for (mark, _) in missing {
            out.extend(units(&open(mark)));
            stack.push(mark.clone());
        }
        offsets.push(out.len());
        out.push(cell.unit);
    }
    while !stack.is_empty() {
        pop(&mut stack, &mut out);
    }
    Written { text: out, offsets }
}

/// Whether some code has a run of exactly `n` backticks in it.
fn has_run(cells: &[Cell], n: usize) -> bool {
    let mut run = 0;
    for cell in cells {
        if cell.style.code && cell.unit == TICK {
            run += 1;
            continue;
        }
        if run == n {
            return true;
        }
        run = 0;
    }
    run == n
}

// ---------- editing ----------

/// Replace what is seen in `range` with `new`, whose first line joins
/// the text before and last line the text after. The caret ends after
/// what was put in. `going_on`: the style of what is put in, which the
/// spaces before it take when the word before them has it (a space typed
/// at the end of bold was left outside it).
fn splice(text: &[u16], range: Range, going_on: Option<&Style>, new: Vec<Row>) -> Edit {
    let first = line(text, range.start);
    let last = line(text, range.end);
    let before = cells(text, &first);
    let after = cells(text, &last);
    let a = before.index(range.start);
    let b = after.index(range.end);

    let mut head = Row::read(text, &first);
    if a < head.cells.len() {
        head.cells.truncate(a);
        head.source = None;
    }
    if let Some(style) = going_on {
        go_on(style, &mut head);
    }
    // A selection from before the line's marks takes them too.
    if !range.is_empty() && range.start < first.content().start {
        head.prefix.clear();
    }
    let mut tail = Row::read(text, &last);
    if b > 0 {
        tail.cells.drain(..b);
        tail.source = None;
    }
    tail.prefix.clear();

    let mut rows = if new.is_empty() {
        vec![Row::default()]
    } else {
        new
    };
    if !rows[0].prefix.is_empty() {
        let prefix = std::mem::take(&mut rows[0].prefix);
        if head.cells.is_empty() {
            // Marks pasted on an empty line are the line's.
            head.prefix = prefix;
        } else {
            let mut cells = cells_of(&prefix, &Style::default());
            cells.append(&mut rows[0].cells);
            rows[0] = Row {
                cells,
                ..Row::default()
            };
        }
    }
    rows[0] = head.joined(std::mem::take(&mut rows[0]));
    let end = rows.len() - 1;
    let caret_at = rows[end].cells.len();
    rows[end] = std::mem::take(&mut rows[end]).joined(tail);

    let whole = Range::new(first.range.start, last.range.end);
    let mut out: Vec<u16> = Vec::new();
    let mut caret = whole.start;
    for (i, row) in rows.iter().enumerate() {
        if i > 0 {
            out.push(NEWLINE);
        }
        let written = row.written();
        let at = if caret_at > 0 && i == end {
            written.offsets[caret_at - 1] + 1
        } else {
            row.prefix.len()
        };
        caret = whole.start + out.len() + at;
        out.extend(written.text);
    }
    smallest(
        Edit {
            range: whole,
            text: out,
            selection: Range::caret(caret),
        },
        text,
    )
}

fn go_on(style: &Style, row: &mut Row) {
    let word_end = row
        .cells
        .iter()
        .rposition(|cell| !is_blank(cell.unit))
        .map_or(0, |i| i + 1);
    if word_end == 0 {
        return;
    }
    let word = row.cells[word_end - 1].style.clone();
    for i in word_end..row.cells.len() {
        for mark in &PAIRED {
            if style.has(mark) && word.has(mark) && !row.cells[i].style.has(mark) {
                row.cells[i].style.set(mark, true);
                row.source = None;
            }
        }
    }
}

/// The same edit, over only the characters that differ.
fn smallest(edit: Edit, text: &[u16]) -> Edit {
    let old = edit.range.of(text);
    let new = &edit.text;
    let most = old.len().min(new.len());
    let mut head = (0..most).take_while(|&i| old[i] == new[i]).count();
    if head > 0 && is_lead(old[head - 1]) {
        head -= 1;
    }
    let mut tail = (0..most - head)
        .take_while(|&i| old[old.len() - 1 - i] == new[new.len() - 1 - i])
        .count();
    if tail > 0 && is_trail(old[old.len() - tail]) {
        tail -= 1;
    }
    Edit {
        range: Range::new(edit.range.start + head, edit.range.end - tail),
        text: new[head..new.len() - tail].to_vec(),
        selection: edit.selection,
    }
}

fn is_lead(c: u16) -> bool {
    (0xD800..0xDC00).contains(&c)
}

fn is_trail(c: u16) -> bool {
    (0xDC00..0xE000).contains(&c)
}

/// `edit` with its caret where a caret may stand.
fn placed(edit: Edit, text: &[u16]) -> Edit {
    let at = caret_place(&edit.applied(text), edit.selection.start);
    Edit {
        selection: Range::caret(at),
        ..edit
    }
}

/// Whether `range` is on lines where taking characters out as they stand
/// cannot go wrong.
fn is_plain(text: &[u16], range: Range) -> bool {
    line(text, range.start).spans.is_empty() && line(text, range.end).spans.is_empty()
}

/// Something typed over the selection, in `style` when one was picked
/// for it. The edit is None when it can go in as it is; the style is the
/// one to go on typing in, when that isn't the one of the place the
/// caret ends up in (a space typed in bold stands after the bold's
/// marks; the word after it is bold again).
pub fn typed(
    text: &[u16],
    selection: Range,
    new: &str,
    style: Option<&Style>,
) -> (Option<Edit>, Option<Style>) {
    if new.contains(['\n', '\r']) {
        return (None, None);
    }
    if style.is_none()
        && (is_plain(text, selection)
            // Marks typed by hand go in as they are.
            || (selection.is_empty() && "*_~=`[]()\\".contains(new)))
    {
        return (None, None);
    }
    let first = line(text, selection.start);
    let read = cells(text, &first);
    let at = read.index(selection.start);
    let wanted = match style {
        Some(style) => style.clone(),
        None if !selection.is_empty() && at < read.cells.len() => read.cells[at].style.clone(),
        None => style_at(text, selection.start),
    };
    let put = units(new);
    let row = Row {
        cells: cells_of(&put, &wanted),
        ..Row::default()
    };
    let edit = splice(text, selection, Some(&wanted), vec![row]);
    let after = edit.applied(text);

    if selection.is_empty() {
        let caret = selection.start + put.len();
        let as_is = Edit {
            range: selection,
            text: put,
            selection: Range::caret(caret),
        }
        .applied(text);
        let seen = |text: &[u16]| cells(text, &line(text, first.range.start)).cells;
        if seen(&as_is) == seen(&after) && style_at(&as_is, caret) == wanted {
            return (None, None);
        }
    }
    let next = (style_at(&after, edit.selection.start) != wanted).then_some(wanted);
    (Some(edit), next)
}

/// Take out what is seen in `range`, and the style to go on typing in.
/// None when it can be taken out as it stands.
pub fn delete(text: &[u16], range: Range) -> Option<(Edit, Option<Style>)> {
    if range.is_empty() || is_plain(text, range) {
        return None;
    }
    let was = style_at(text, range.end);
    let edit = placed(splice(text, range, None, vec![]), text);
    let now = style_at(&edit.applied(text), edit.selection.start);
    let next =
        (now.is_plain() && !was.is_plain() && was.link.is_none() && !was.code).then_some(was);
    Some((edit, next))
}

/// The character Backspace takes, or Delete: the marks between it and
/// the caret stepped over. None at the line's start (its end).
pub fn character(text: &[u16], at: usize, forward: bool) -> Option<Range> {
    let read = cells(text, &line(text, at));
    let i = read.index(at);
    if if forward {
        i >= read.cells.len()
    } else {
        i == 0
    } {
        return None;
    }
    // By what is seen: a mark is no part of a character.
    let seen: Vec<u16> = read.cells.iter().map(|cell| cell.unit).collect();
    let wanted = if forward { i } else { i - 1 };
    let mut from = 0;
    for cluster in String::from_utf16_lossy(&seen).graphemes(true) {
        let to = from + cluster.encode_utf16().count();
        if wanted < to {
            return Some(Range::new(read.offsets[from], read.offsets[to - 1] + 1));
        }
        from = to;
    }
    None
}

/// Where an arrow key takes the caret: past the next character that is
/// seen, or on to the next line.
pub fn step(text: &[u16], at: usize, forward: bool) -> usize {
    match step_to(text, at, forward) {
        Some(to) => caret_place(text, to),
        None => at,
    }
}

/// The same for the end of a selection, which goes on to the very edge
/// of the notes.
pub fn step_end(text: &[u16], at: usize, forward: bool) -> usize {
    step_to(text, at, forward).unwrap_or(if forward { text.len() } else { 0 })
}

fn step_to(text: &[u16], at: usize, forward: bool) -> Option<usize> {
    if let Some(next) = character(text, at, forward) {
        return Some(if forward { next.end } else { next.start });
    }
    let range = line_range(text, at);
    if forward {
        (range.end < text.len()).then_some(range.end + 1)
    } else {
        range.start.checked_sub(1)
    }
}

/// Backspace at a line's start: a nested list line comes out a level,
/// another list line or a heading becomes text, and text joins the line
/// before. None when the caret isn't there.
pub fn backspace(text: &[u16], selection: Range) -> Option<Edit> {
    if !selection.is_empty() || character(text, selection.start, false).is_some() {
        return None;
    }
    let line = line(text, selection.start);
    let content = line.content().start;
    if line.kind.is_list() && line.indent > 0 {
        return indent(text, Range::caret(content), false);
    }
    if !line.prefix.is_empty() {
        let caret = caret_place(text, content) - line.prefix.len();
        return Some(Edit {
            range: line.prefix,
            text: vec![],
            selection: Range::caret(caret),
        });
    }
    let start = line.range.start;
    if start == 0 {
        return None;
    }
    Some(placed(
        splice(text, Range::new(start - 1, start), None, vec![]),
        text,
    ))
}

/// Delete at a line's end: the next line joins it, its own marks gone.
/// None when the caret isn't there.
pub fn join_next(text: &[u16], selection: Range) -> Option<Edit> {
    if !selection.is_empty() || character(text, selection.start, true).is_some() {
        return None;
    }
    let end = line_range(text, selection.start).end;
    if end >= text.len() {
        return None;
    }
    let gap = Range::new(end, line(text, end + 1).content().start);
    Some(placed(splice(text, gap, None, vec![]), text))
}

/// Return. A list goes on, an empty list line or heading becomes text, a
/// heading's next line is text, and formatting the caret is in the
/// middle of is closed and opened again. None where it is only a line
/// break.
pub fn newline(text: &[u16], selection: Range) -> Option<Edit> {
    let line = line(text, selection.start);
    if !line.prefix.is_empty() && line.content().is_empty() && selection.is_empty() {
        let caret = Range::caret(line.range.start);
        return Some(Edit {
            range: line.prefix,
            text: vec![],
            selection: caret,
        });
    }
    if matches!(line.kind, LineKind::Heading(_))
        && selection.is_empty()
        && character(text, selection.start, false).is_none()
    {
        // Before a heading: a line above it.
        return Some(Edit {
            range: Range::caret(line.range.start),
            text: vec![NEWLINE],
            selection: Range::caret(selection.start + 1),
        });
    }
    if line.kind == LineKind::Text && is_plain(text, selection) {
        return None;
    }
    let next = Row {
        prefix: continued(text, &line),
        ..Row::default()
    };
    Some(placed(
        splice(text, selection, None, vec![Row::default(), next]),
        text,
    ))
}

/// The marks of the list line after `line`.
fn continued(text: &[u16], line: &Line) -> Vec<u16> {
    let marks = String::from_utf16_lossy(line.prefix.of(text));
    match line.kind {
        LineKind::Text | LineKind::Heading(_) => vec![],
        LineKind::Bullet | LineKind::Check(false) => units(&marks),
        LineKind::Check(true) => units(&marks.replace(['x', 'X'], " ")),
        LineKind::Number(n) => {
            let lead = marks.trim_start_matches([' ', '\t']);
            let mark = lead.trim_start_matches(|c: char| c.is_ascii_digit());
            let space = &marks[..marks.len() - lead.len()];
            units(&format!("{space}{}{mark}", n + 1))
        }
    }
}

/// Markdown pasted over the selection.
pub fn paste(text: &[u16], selection: Range, markdown: &str) -> Edit {
    let new = units(markdown);
    let rows = lines(&new, Range::new(0, new.len()))
        .iter()
        .map(|line| Row::read(&new, line))
        .collect();
    splice(text, selection, None, rows)
}

/// The Markdown of what is seen in `range`: whole marks around a part of
/// a word, and a line's own marks when it is taken from its start on to
/// another line.
pub fn markdown(text: &[u16], range: Range) -> String {
    let all = lines(text, range);
    let mut out: Vec<u16> = Vec::new();
    for (i, line) in all.iter().enumerate() {
        if i > 0 {
            out.push(NEWLINE);
        }
        let read = cells(text, line);
        let a = read.index(range.start);
        let b = read.index(range.end).max(a);
        let whole = a == 0 && b == read.cells.len();
        let more = i > 0 || (all.len() > 1 && a == 0) || range.start <= line.range.start;
        if more && range.end >= line.content().start {
            out.extend(line.prefix.of(text));
        }
        if whole {
            out.extend(line.content().of(text));
        } else {
            out.extend(write(&read.cells[a..b]).text);
        }
    }
    String::from_utf16_lossy(&out)
}

// ---------- styles ----------

/// A line the selection touches: what is seen of it, and which of that
/// is selected.
struct Part {
    line: Line,
    read: Read,
    from: usize,
    to: usize,
}

fn selected(text: &[u16], selection: Range) -> Vec<Part> {
    lines(text, selection)
        .into_iter()
        .map(|line| {
            let read = cells(text, &line);
            let from = read.index(selection.start);
            let to = read.index(selection.end).max(from);
            Part {
                line,
                read,
                from,
                to,
            }
        })
        .collect()
}

/// Whether all that is selected is in `style`, or what is typed at the
/// caret would be.
pub fn styled(text: &[u16], selection: Range, style: &Inline) -> bool {
    if selection.is_empty() {
        return style_at(text, selection.start).has(style);
    }
    let mut any = false;
    for part in selected(text, selection) {
        for cell in &part.read.cells[part.from..part.to] {
            if is_blank(cell.unit) {
                continue;
            }
            if !cell.style.has(style) {
                return false;
            }
            any = true;
        }
    }
    any
}

/// ⌘B and its like over a selection: off when all of it has the style,
/// on otherwise. It stays selected.
pub fn toggle(text: &[u16], selection: Range, style: &Inline) -> Option<Edit> {
    let on = !styled(text, selection, style);
    restyle(text, selection, |cell| cell.set(style, on))
}

/// The selection linked to `url`, or no longer linked. With nothing
/// selected, the address itself is put in.
pub fn link(text: &[u16], selection: Range, url: Option<&str>) -> Option<Edit> {
    // A bracket in an address would end the link early.
    let safe = url.map(|url| url.replace('(', "%28").replace(')', "%29"));
    if selection.is_empty() {
        let style = Style {
            link: Some(safe?),
            ..Style::default()
        };
        let row = Row {
            cells: cells_of(&units(url?), &style),
            ..Row::default()
        };
        return Some(placed(splice(text, selection, None, vec![row]), text));
    }
    restyle(text, selection, |cell| cell.link = safe.clone())
}

/// The link around `at`: its label, and where it goes.
pub fn link_around(text: &[u16], at: usize) -> Option<(Range, String)> {
    line(text, at).spans.into_iter().find_map(|span| {
        let label = span.content();
        match span.style {
            Inline::Link(url) if span.open.start <= at && at <= span.close.end => {
                Some((label, url))
            }
            _ => None,
        }
    })
}

fn restyle(text: &[u16], selection: Range, change: impl Fn(&mut Style)) -> Option<Edit> {
    let all = selected(text, selection);
    let whole = Range::new(all.first()?.line.range.start, all.last()?.line.range.end);
    let mut out: Vec<u16> = Vec::new();
    let mut now: Option<Range> = None;
    for (i, part) in all.into_iter().enumerate() {
        if i > 0 {
            out.push(NEWLINE);
        }
        if part.from == part.to {
            out.extend(part.line.range.of(text));
            continue;
        }
        let at = whole.start + out.len();
        let mut cells = part.read.cells;
        for cell in &mut cells[part.from..part.to] {
            change(&mut cell.style);
        }
        let prefix = part.line.prefix.of(text).to_vec();
        let written = Row {
            prefix,
            cells,
            source: None,
        }
        .written();
        let start = now.map_or(at + written.offsets[part.from], |range| range.start);
        now = Some(Range::new(start, at + written.offsets[part.to - 1] + 1));
        out.extend(written.text);
    }
    Some(smallest(
        Edit {
            range: whole,
            text: out,
            selection: now?,
        },
        text,
    ))
}
