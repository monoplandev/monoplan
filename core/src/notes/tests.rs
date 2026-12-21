//! The rules, and the commands over them, for every client. `|` in a
//! text stands for the caret, two of them for a selection.

use super::cells::{Cell, cells, write};
use super::*;

fn parse(marked: &str) -> (Vec<u16>, Range) {
    let parts: Vec<&str> = marked.split('|').collect();
    let start = units(parts[0]).len();
    let length = if parts.len() > 2 {
        units(parts[1]).len()
    } else {
        0
    };
    (units(&parts.concat()), Range::new(start, start + length))
}

fn show(text: &[u16], selection: Range) -> String {
    let mut out = text.to_vec();
    if !selection.is_empty() {
        out.insert(selection.end, u16::from(b'|'));
    }
    out.insert(selection.start, u16::from(b'|'));
    String::from_utf16(&out).unwrap()
}

#[track_caller]
fn check(from: &str, to: Option<&str>, key: impl Fn(&[u16], Range) -> Option<Edit>) {
    let (text, selection) = parse(from);
    let edit = key(&text, selection);
    let shown = edit.map(|edit| show(&edit.applied(&text), edit.selection));
    assert_eq!(shown.as_deref(), to, "from {from:?}");
}

/// The text after a command, as the editor would have it.
#[track_caller]
fn command(from: &str, to: Option<&str>, command: Command) {
    let (text, selection) = parse(from);
    let shown = run(&text, selection, &command).map(|done| {
        let edit = Edit {
            range: done.range,
            text: units(&done.text),
            selection: done.selection,
        };
        show(&edit.applied(&text), edit.selection)
    });
    assert_eq!(shown.as_deref(), to, "from {from:?}");
}

fn spans_of(s: &str) -> Vec<String> {
    let text = units(s);
    line(&text, 0)
        .spans
        .iter()
        .map(|span| {
            let content = String::from_utf16(span.content().of(&text)).unwrap();
            match &span.style {
                Inline::Link(url) => format!("link({url}):{content}"),
                style => format!("{style:?}:{content}").to_lowercase(),
            }
        })
        .collect()
}

#[test]
fn line_kinds() {
    let kind = |s: &str| line(&units(s), 0).kind;
    assert_eq!(kind("# a"), LineKind::Heading(1));
    assert_eq!(kind("##### a"), LineKind::Heading(3));
    assert_eq!(kind("#a"), LineKind::Text);
    assert_eq!(kind("- a"), LineKind::Bullet);
    assert_eq!(kind("* a"), LineKind::Bullet);
    assert_eq!(kind("*a*"), LineKind::Text);
    assert_eq!(kind("-a"), LineKind::Text);
    assert_eq!(kind("- [ ] a"), LineKind::Check(false));
    assert_eq!(kind("* [X] a"), LineKind::Check(true));
    assert_eq!(kind("12. a"), LineKind::Number(12));
    assert_eq!(kind("1.5 a"), LineKind::Text);
    assert_eq!(kind(""), LineKind::Text);
    assert_eq!(line(&units("\t- a"), 0).indent, 1);
    assert_eq!(line(&units("    - a"), 0).indent, 2);
    let kinds: Vec<_> = lines(&units("a\n- b\n"), Range::new(0, 6))
        .iter()
        .map(|line| line.kind)
        .collect();
    assert_eq!(
        kinds,
        [LineKind::Text, LineKind::Bullet, LineKind::Text],
        "the empty last line"
    );
}

#[test]
fn inline_spans() {
    assert_eq!(
        spans_of("a **b** *c* _d_ __e__"),
        ["bold:b", "italic:c", "italic:d", "bold:e"]
    );
    assert_eq!(
        spans_of("~~a~~ ==b== `*c*`"),
        ["strike:a", "highlight:b", "code:*c*"]
    );
    assert_eq!(spans_of("***a***"), ["italic:**a**", "bold:a"]);
    assert_eq!(spans_of("**a *b***"), ["bold:a *b*", "italic:b"]);
    assert_eq!(spans_of("*a **b** c*"), ["italic:a **b** c", "bold:b"]);
    assert_eq!(
        spans_of("[a *b*](https://x.y/a_b_c)"),
        ["link(https://x.y/a_b_c):a *b*", "italic:b"]
    );
    for text in [
        "2 * 3 * 4",
        "snake_case_name",
        "a ** b **",
        "**a",
        "****",
        "a == b == c",
        "\\*a\\*",
        "[a] (b)",
        "[]()",
        "`a",
    ] {
        assert!(spans_of(text).is_empty(), "{text}");
    }
    assert_eq!(spans_of("😀 **é**"), ["bold:é"]);
}

#[test]
fn marks_that_touch() {
    assert_eq!(spans_of("x**ab***cd*y"), ["bold:ab", "italic:cd"]);
    assert_eq!(spans_of("*a***b**"), ["italic:a", "bold:b"]);
    assert_eq!(
        spans_of("**[a** b](https://x.y)"),
        ["link(https://x.y):a** b"]
    );
}

#[test]
fn return_key() {
    check("- a|", Some("- a\n- |"), newline);
    check("\t- [x] a|b", Some("\t- [x] a\n\t- [ ] |b"), newline);
    check("9. a|", Some("9. a\n10. |"), newline);
    check("a\n- |", Some("a\n|"), newline);
    check("- |a|", Some("- \n- |"), newline);
    check("a|", None, newline);
    check("# a|", Some("# a\n|"), newline);
    check("# |", Some("|"), newline);
    check("# |a", Some("\n# |a"), newline);
    check("**a|b**", Some("**a**\n**|b**"), newline);
    check("- **a|**", Some("- **a**\n- |"), newline);
    command("a|b", Some("a\n|b"), Command::Newline);
    command("- a|b", Some("- a\n|b"), Command::LineBreak);
}

#[test]
fn backspace_and_indent() {
    check("- |a", Some("|a"), backspace);
    check("- [ ] |a", Some("|a"), backspace);
    check("# **|a**", Some("**|a**"), backspace);
    check("\t- |a", Some("- |a"), backspace);
    check("- a|", None, backspace);
    check("**a**\n**|b**", Some("**a|b**"), backspace);
    check("**a|**\n- **b**", Some("**a|b**"), join_next);
    let deeper = |text: &[u16], selection| indent(text, selection, true);
    let out = |text: &[u16], selection| indent(text, selection, false);
    check("- |a", Some("\t- |a"), deeper);
    check("- |a\nb\n- c|", Some("\t- |a\nb\n\t- c|"), deeper);
    check("  - a|", Some("- a|"), out);
    check("a|", None, deeper);
}

#[test]
fn delete_keys_as_commands() {
    command("a😀|b", Some("a|b"), Command::Backspace);
    command("a|👩‍👧b", Some("a|b"), Command::Delete);
    command("a\n|b", Some("a|b"), Command::Backspace);
    command("a|\n- b", Some("a|b"), Command::Delete);
    command("|a", None, Command::Backspace);
    command("a|", None, Command::Delete);
    command("a|bc|d", Some("a|d"), Command::Remove);
    command("a|b", None, Command::Remove);
    // A mark is no part of the character beside it.
    command("**a**\u{301}|", Some("|"), Command::Backspace);
}

/// `keys` typed one at a time as an editor does. `^` toggles bold, `<`
/// is Backspace.
#[track_caller]
fn types(from: &str, keys: &str, to: &str) {
    let (mut text, mut selection) = parse(from);
    let mut style: Option<Style> = None;
    for key in keys.chars() {
        let command = match key {
            '^' => {
                let mut now = style.unwrap_or_else(|| style_at(&text, selection.start));
                now.bold = !now.bold;
                style = Some(now);
                continue;
            }
            '<' => Command::Backspace,
            _ => Command::Typed {
                text: key.to_string(),
                style: style.take(),
            },
        };
        let done = run(&text, selection, &command).unwrap();
        let edit = Edit {
            range: done.range,
            text: units(&done.text),
            selection: done.selection,
        };
        text = edit.applied(&text);
        selection = edit.selection;
        style = done.next;
    }
    assert_eq!(show(&text, selection), to, "from {from:?} keys {keys:?}");
}

#[test]
fn typing_in_formatted_text() {
    types("**bold|**", "er", "**bolder|**");
    types("**bold|**", " ", "**bold** |");
    types("**bold|**", " as", "**bold as|**");
    types("**bold|**", " ^as", "**bold** as|");
    types("a |", "^b c^ d", "a **b c** d|");
    types("**ab|cd**", "^x", "**ab**x|**cd**");
    types("|", "**a** b", "**a** b|");
    types("_a_|", "b", "*a*b|");
    types("[a](https://x.y)|", "b", "[a](https://x.y)b|");
}

#[test]
fn deleting_formatted_text() {
    types("**a|** b", "<", "| b");
    types("**ab** |c", "<", "**ab|**c");
    types("**ab c|**", "<", "**ab** |");
    types("**ab c|**", "<d", "**ab d|**");
    types("**a**b|", "<<", "|");
    let cut = |text: &[u16], range| delete(text, range).map(|(edit, _)| edit);
    check("a |b **c|d** e", Some("a |**d** e"), cut);
    check("**a|b**\n- c **d|e**", Some("**a|e**"), cut);
    check("|# **a**\nb|", Some("|"), cut);
    check("a |b| c", None, cut);
}

/// The Swift tests' generator, so that both run the same mixes.
struct Random(u64);

impl Random {
    fn next(&mut self, n: usize) -> usize {
        self.0 = self
            .0
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        (self.0 >> 33) as usize % n
    }
}

/// Whatever is done, no mark is left that is not one: what is read back
/// is what was meant. Italic and bold may go; no other style does, but
/// at a space.
#[test]
fn what_is_written_reads_back() {
    let mut random = Random(42);
    for _ in 0..5000 {
        let mut mix: Vec<Cell> = Vec::new();
        for _ in 0..1 + random.next(6) {
            let style = Style {
                bold: random.next(3) == 0,
                italic: random.next(4) == 0,
                strike: random.next(6) == 0,
                code: random.next(8) == 0,
                link: (random.next(8) == 0).then(|| "https://x.y".to_string()),
                ..Style::default()
            };
            let word = ["ab", "c d", " e", "f "][random.next(4)];
            mix.extend(units(word).into_iter().map(|unit| Cell {
                unit,
                style: style.clone(),
            }));
        }
        let text = write(&mix).text;
        let shown = String::from_utf16(&text).unwrap();
        let read = cells(&text, &line(&text, 0)).cells;
        let characters = |cells: &[Cell]| cells.iter().map(|cell| cell.unit).collect::<Vec<_>>();
        assert_eq!(characters(&read), characters(&mix), "{shown}");
        for (read, meant) in read.iter().zip(&mix) {
            assert_eq!(read.style.link, meant.style.link, "{shown}");
            assert_eq!(read.style.code, meant.style.code, "{shown}");
            if !is_blank(meant.unit) {
                assert_eq!(read.style.strike, meant.style.strike, "{shown}");
            }
        }
    }
}

#[test]
fn the_carets_place() {
    let place = |marked: &str| {
        let (text, at) = parse(marked);
        show(&text, Range::caret(caret_place(&text, at.start)))
    };
    assert_eq!(place("a **b**| c"), "a **b|** c");
    assert_eq!(place("a *|*b** c"), "a |**b** c");
    assert_eq!(place("|**b**"), "**|b**");
    assert_eq!(place("|- [ ] b"), "- [ ] |b");
    assert_eq!(place("|# b"), "# |b");
    assert_eq!(place("[a|](https://x.y) b"), "[a](https://x.y)| b");
    assert_eq!(place("`a|`"), "`a`|");
}

#[test]
fn arrow_keys_step_over_marks() {
    let walk = |marked: &str, forward: bool| {
        let (text, at) = parse(marked);
        show(&text, Range::caret(step(&text, at.start, forward)))
    };
    assert_eq!(walk("a| **b** c", true), "a |**b** c");
    assert_eq!(walk("a |**b** c", true), "a **b|** c");
    assert_eq!(walk("a **b|** c", true), "a **b** |c");
    assert_eq!(walk("a **b|** c", false), "a |**b** c");
    assert_eq!(walk("a|\n- b", true), "a\n- |b");
    assert_eq!(walk("a\n- |b", false), "a|\n- b");
    assert_eq!(walk("a|", true), "a|");
    assert_eq!(walk("- |a", false), "- |a");
}

#[test]
fn line_types() {
    let set = |kind| move |text: &[u16], selection| set_kind(text, selection, kind);
    check("a|b", Some("- [ ] a|b"), set(LineKind::Check(false)));
    check("- [x] a|", Some("a|"), set(LineKind::Check(false)));
    check(
        "|a\n\n- b|",
        Some("1. |a\n\n2. b|"),
        set(LineKind::Number(1)),
    );
    check("- a|", Some("## a|"), set(LineKind::Heading(2)));
    check("# a|", Some("a|"), set(LineKind::Text));
    check("|", Some("# |"), set(LineKind::Heading(1)));
}

#[test]
fn tick_and_shorthand() {
    let ticked = |s: &str, at: usize| {
        let text = units(s);
        tick(&text, at).map(|edit| String::from_utf16(&edit.applied(&text)).unwrap())
    };
    assert_eq!(ticked("- [ ] a", 6).as_deref(), Some("- [x] a"));
    assert_eq!(ticked("\t- [X] a", 0).as_deref(), Some("\t- [ ] a"));
    assert_eq!(ticked("- a", 0), None);
    check("[] |", Some("- [ ] |"), shorthand);
    check("[ ] |a", Some("- [ ] |a"), shorthand);
    check("- [] |", Some("- [ ] |"), shorthand);
    check("a [] |", None, shorthand);
}

#[test]
fn styles() {
    let bold = |text: &[u16], selection| toggle(text, selection, &Inline::Bold);
    check("a |b| c", Some("a **|b|** c"), bold);
    check("a **|b|** c", Some("a |b| c"), bold);
    check("**a|b|c**", Some("**a**|b|**c**"), bold);
    check("**a|b**c|", Some("**a|bc|**"), bold);
    check("|a \n- b|", Some("**|a** \n- **b|**"), bold);
    check("***|a|***", Some("*|a|*"), bold);
    check("**|a|**", Some("***|a|***"), |text, selection| {
        toggle(text, selection, &Inline::Italic)
    });
    assert!(styled(&units("**a b**"), Range::new(2, 5), &Inline::Bold));
}

#[test]
fn links_copy_and_paste() {
    let to = |url: Option<&'static str>| move |text: &[u16], range| link(text, range, url);
    check(
        "a |b|",
        Some("a [|b|](https://x.y)"),
        to(Some("https://x.y")),
    );
    check("a [|b|](https://x.y)", Some("a |b|"), to(None));
    check(
        "**a |b** c|",
        Some("**a** [**|b** c|](https://x.y)"),
        to(Some("https://x.y")),
    );
    check(
        "a |",
        Some("a [https://x.y](https://x.y)|"),
        to(Some("https://x.y")),
    );
    check(
        "|b|",
        Some("[|b|](https://x.y/%28a)"),
        to(Some("https://x.y/(a")),
    );
    assert_eq!(address(" https://x.y/a \n"), Some("https://x.y/a"));
    assert_eq!(address("note: this"), None);
    assert_eq!(address("javascript:alert(1)"), None);
    assert_eq!(typed_address("x.y/a").as_deref(), Some("https://x.y/a"));
    assert_eq!(typed_address("x.y:80").as_deref(), Some("https://x.y:80"));
    assert_eq!(typed_address("a@x.y").as_deref(), Some("mailto:a@x.y"));
    assert_eq!(typed_address("javascript:alert(1)"), None);
    assert_eq!(typed_address("two words"), None);

    let put = |new: &'static str| move |text: &[u16], range| Some(paste(text, range, new));
    check("- |", Some("- a\n- b|"), put("- a\n- b"));
    check("**a|b**", Some("**a**x *y|***b**"), put("x *y*"));
    check("a|b", Some("a**x**\n- y|b"), put("__x__\n- y"));
    let pasted = |text: &str| Command::Paste {
        text: text.to_string(),
    };
    command("a |b|", Some("a [|b|](https://x.y)"), pasted("https://x.y"));
    command("|https://a.b|", Some("https://x.y|"), pasted("https://x.y"));
    command("a|", Some("ab\nc|"), pasted("b\r\nc"));

    let copied = |marked: &str| {
        let (text, range) = parse(marked);
        markdown(&text, range)
    };
    assert_eq!(copied("- |a\n- b|"), "- a\n- b");
    assert_eq!(copied("- |a|"), "a");
    assert_eq!(copied("**a|b**|"), "**b**");
    assert_eq!(copied("**a|b**\n- c|d"), "**b**\n- c");
    assert_eq!(copied("a|b\n|- c"), "b\n");
    assert_eq!(copied("|# __a__\n|b"), "# __a__\n");
}

/// What a text view would do by itself is said to be, and nothing else.
#[test]
fn edits_that_are_the_views_own() {
    let as_is = |from: &str, command: Command| {
        let (text, selection) = parse(from);
        run(&text, selection, &command).map(|done| done.as_is)
    };
    let typed = |text: &str| Command::Typed {
        text: text.into(),
        style: None,
    };
    assert_eq!(as_is("a|", typed("b")), Some(true));
    assert_eq!(as_is("- a|", typed("b")), Some(true));
    assert_eq!(as_is("**a|**", typed("b")), Some(true));
    assert_eq!(as_is("**a|**", typed(" ")), Some(false));
    assert_eq!(as_is("a|", Command::Newline), Some(true));
    assert_eq!(as_is("- a|", Command::Newline), Some(false));
    assert_eq!(as_is("- ab|", Command::Backspace), Some(true));
    assert_eq!(as_is("- |ab", Command::Backspace), Some(false));
    assert_eq!(as_is("**a|**", Command::Backspace), Some(false));
    assert_eq!(as_is("|ab", Command::Delete), Some(true));
    assert_eq!(as_is("a|\nb", Command::Delete), Some(false));
    assert_eq!(as_is("a|b|", Command::Remove), Some(true));
    assert_eq!(as_is("|", Command::Backspace), None);
}

#[test]
fn as_html() {
    assert_eq!(
        html("# A & B\n**a** [b](https://x.y)\n- c\n\t- d\n- [x] e\n1. f\n\ng"),
        "<h1>A &amp; B</h1><p><strong>a</strong> <a href=\"https://x.y\">b</a></p>\
         <ul><li>c<ul><li>d</li></ul></li><li>\u{2611} e</li></ul><ol><li>f</li></ol><p>g</p>"
    );
    assert_eq!(html("[a](javascript:x)"), "<p>a</p>");
    assert_eq!(html("<b>"), "<p>&lt;b&gt;</p>");
}

#[test]
fn the_slash_menu() {
    assert!(slash::opens(&units("/"), 0));
    assert!(slash::opens(&units("ab\n/"), 3));
    assert!(slash::opens(&units("a /"), 2));
    assert!(!slash::opens(&units("a/"), 1));
    assert!(!slash::opens(&units("x"), 0));

    let text = units("a /hea");
    assert_eq!(
        slash::filter(&text, 2, Range::caret(6)).as_deref(),
        Some("hea")
    );
    assert_eq!(
        slash::filter(&text, 2, Range::caret(3)).as_deref(),
        Some("")
    );
    assert_eq!(slash::filter(&text, 2, Range::caret(2)), None);
    assert_eq!(slash::filter(&text, 2, Range::new(3, 5)), None);
    assert_eq!(slash::filter(&units("a hea"), 2, Range::caret(5)), None);
    assert_eq!(slash::filter(&units("/h\nx"), 0, Range::caret(4)), None);

    let labels = ["Título 1", "Lista con viñetas", "Texto"];
    assert_eq!(slash::matches(&labels, "titulo"), [0]);
    assert_eq!(slash::matches(&labels, "T"), [0, 1, 2]);
    assert_eq!(slash::matches(&labels, ""), [0, 1, 2]);

    let labels = ["Heading 1", "Bulleted list"];
    assert!(slash::closes(&labels, "foo "));
    assert!(!slash::closes(&labels, "bulleted "));
    assert!(!slash::closes(&labels, "foo"));
}

#[test]
fn checklist_lines_are_counted() {
    assert_eq!(checks(""), (0, 0));
    assert_eq!(checks("- one\nsee [x] here\n- [y] no"), (0, 0));
    assert_eq!(
        checks("# Trip\n- [ ] passport\n\t* [X] charger\ntext\n- [x] **tickets**\n- [ ] "),
        (2, 3)
    );
}

// ---------- files ----------

/// `text` with `F` for a file's line.
fn with_file(text: &str) -> String {
    text.replace('F', "![a.png](file:0123456789abcdef0123456789abcdef)")
}

#[track_caller]
fn at_file(from: &str, to: Option<&str>, does: Command) {
    command(&with_file(from), to.map(with_file).as_deref(), does);
}

fn typing(text: &str) -> Command {
    Command::Typed {
        text: text.into(),
        style: None,
    }
}

#[test]
fn a_files_line() {
    let id = "0123456789abcdef0123456789abcdef";
    let read = |s: &str| line(&units(s), 0).file.map(|f| (f.id, f.name, f.image));
    let found = |name: &str, image| Some((id.to_string(), name.to_string(), image));
    assert_eq!(
        read(&format!("![a b.png](file:{id})")),
        found("a b.png", true)
    );
    assert_eq!(read(&format!("[a.pdf](file:{id})")), found("a.pdf", false));
    assert_eq!(read(&format!("[](file:{id})")), found("", false));
    for not in [
        format!("see [a.pdf](file:{id})"),
        format!("[a.pdf](file:{id}) "),
        format!("- [a.pdf](file:{id})"),
        format!("[a](file:{id})[b](file:{id})"),
        "[a.pdf](file:12)".into(),
        "[a](https://x.y)".into(),
        "![a](https://x.y/a.png)".into(),
    ] {
        assert_eq!(read(&not), None, "{not}");
        assert_ne!(line(&units(&not), 0).kind, LineKind::File, "{not}");
    }

    let file = FileRef {
        id: id.into(),
        name: " a[1]\\\n.png".into(),
        image: true,
    };
    assert_eq!(file_line(&file), format!("![a(1)_ .png](file:{id})"));
    assert!(line(&units(&file_line(&file)), 0).is_file());

    let other = id.replace('0', "f");
    let text =
        format!("a\n[x](file:{other})\n![y](file:{id})\n[x](file:{other})\nb [z](file:{id})");
    assert_eq!(files(&text), [other, id.to_string()]);
    assert_eq!(html(&with_file("a\nF")), "<p>a</p><p>a.png</p>");
}

#[test]
fn a_file_is_put_on_its_own_line() {
    let file = || Command::File {
        file: line(&units(&with_file("F")), 0).file.unwrap(),
    };
    at_file("|", Some("F|"), file());
    at_file("a|", Some("a\nF|"), file());
    at_file("a|b", Some("a\nF|\nb"), file());
    at_file("- |", Some("F|"), file());
    at_file("- a|", Some("- a\nF|"), file());
    at_file("F|", Some("F\nF|"), file());
    at_file("|F", Some("F|\nF"), file());
}

#[test]
fn keys_beside_a_file() {
    at_file("F|", Some("F\nx|"), typing("x"));
    at_file("|F", Some("x|\nF"), typing("x"));
    at_file("F|", Some("F\n*|"), typing("*"));
    at_file("F|", Some("F\n|"), Command::Newline);
    at_file("|F", Some("\n|F"), Command::Newline);
    at_file("a\nF|\nb", Some("a\n|\nb"), Command::Backspace);
    at_file("a\n|F\nb", Some("a\n|\nb"), Command::Delete);
    // An empty line beside it goes; a full one is not joined.
    at_file("\n|F", Some("|F"), Command::Backspace);
    at_file("F\n|", Some("F|"), Command::Backspace);
    at_file("a\n|F", Some("a|\nF"), Command::Backspace);
    at_file("F\n|a", Some("F|\na"), Command::Backspace);
    at_file("|F", None, Command::Backspace);
    at_file("|\nF", Some("|F"), Command::Delete);
    at_file("a|\nF", Some("a\n|F"), Command::Delete);
    at_file("F|\n- a", Some("F\n- |a"), Command::Delete);
    at_file("F|", None, Command::Delete);
    // Its marks are not a list's or a heading's.
    at_file("F\n- |a", Some("F\n|a"), Command::Backspace);
    at_file(
        "|F",
        None,
        Command::SetKind {
            kind: LineKind::Bullet,
        },
    );
    at_file(
        "|a\nF\nb|",
        Some("- |a\nF\n- b|"),
        Command::SetKind {
            kind: LineKind::Bullet,
        },
    );
    at_file("|F", None, Command::Indent);
}

#[test]
fn a_selection_over_a_file() {
    at_file("a|b\nF\nc|d", Some("a|d"), Command::Remove);
    at_file("a|b\n|F", Some("a|\nF"), Command::Remove);
    at_file("F|\na|b", Some("F|\nb"), Command::Remove);
    at_file("|F|", Some("x|"), typing("x"));
    at_file(
        "|F|",
        Some("b\nc|"),
        Command::Paste {
            text: "b\nc".into(),
        },
    );
    at_file(
        "|F|",
        Some("https://x.y|"),
        Command::Paste {
            text: "https://x.y".into(),
        },
    );
    at_file(
        "|F|",
        None,
        Command::Link {
            url: Some("https://x.y".into()),
        },
    );
    let text = units(&with_file("a\nF\nb"));
    let end = text.len();
    assert_eq!(markdown(&text, Range::new(0, end - 1)), with_file("a\nF\n"));
    assert_eq!(markdown(&text, Range::new(end - 2, end)), "\nb");
    let walk = |marked: &str, forward| {
        let (text, at) = parse(&with_file(marked));
        show(&text, Range::caret(step(&text, at.start, forward)))
    };
    for (left, right) in [("a|\nF", "a\n|F"), ("|F", "F|"), ("F|\nb", "F\n|b")] {
        assert_eq!(walk(left, true), with_file(right));
        assert_eq!(walk(right, false), with_file(left));
    }
}

/// Whatever is done, a file's line is whole or gone.
#[test]
fn a_file_is_never_broken() {
    let mut random = Random(7);
    for _ in 0..20_000 {
        let lines = ["F", "", "a **b** c", "- d", "# e", "\t- [ ] f", "**g**"];
        let mut text = (0..1 + random.next(5))
            .map(|_| with_file(lines[random.next(lines.len())]))
            .collect::<Vec<_>>()
            .join("\n");
        for _ in 0..4 {
            let now = units(&text);
            let at = random.next(now.len() + 1);
            let selection = if random.next(2) == 0 {
                Range::caret(caret_place(&now, at))
            } else {
                Range::new(at, at + random.next(now.len() + 1 - at))
            };
            let does = match random.next(13) {
                0 => typing("x"),
                1 => typing(" "),
                2 => typing("x\ny"),
                3 => Command::Newline,
                4 => Command::LineBreak,
                5 => Command::Backspace,
                6 => Command::Delete,
                7 => Command::Remove,
                8 => Command::Outdent,
                9 => Command::SetKind {
                    kind: LineKind::Check(false),
                },
                10 => Command::Toggle {
                    style: Inline::Bold,
                },
                11 => Command::Paste {
                    text: with_file("p\nF\nq"),
                },
                _ => Command::Link {
                    url: Some("https://x.y".into()),
                },
            };
            let Some(done) = run(&now, selection, &does) else {
                continue;
            };
            let edit = Edit {
                range: done.range,
                text: units(&done.text),
                selection: done.selection,
            };
            let after = edit.applied(&now);
            let shown = String::from_utf16(&after).unwrap();
            for (i, line) in shown.split('\n').enumerate() {
                assert!(
                    line == with_file("F") || !(line.contains("a.png") || line.contains("file:")),
                    "{does:?} at {selection:?} in {text:?} left line {i} of {shown:?}"
                );
            }
            assert!(done.selection.end <= after.len());
            text = shown;
        }
    }
}
