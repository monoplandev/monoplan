import { describe, expect, test } from "bun:test";
import {
  calItemHash,
  itemHash,
  namesItem,
  parseHash,
  parseInternalUrl,
  stateHash,
  viewHash,
} from "../src/url.ts";

const ID = "0192f5c1a3b74e6c9d2f8a1b3c4d5e6f";
const OTHER = "0192f5c1a3b74e6c9d2f8a1b3c4d5e70";

describe("hash routes", () => {
  test("parses every token", () => {
    expect(parseHash("#inbox")).toEqual({ kind: "view", view: { kind: "list", id: "inbox" } });
    expect(parseHash("#list_inbox")).toEqual({ kind: "view", view: { kind: "list", id: "inbox" } });
    // The reserved `events` list's home is the calendar.
    expect(parseHash("#list_events")).toEqual({ kind: "cal" });
    expect(parseHash("#focus")).toEqual({ kind: "view", view: { kind: "focus" } });
    // The calendar, its lens left to the router.
    expect(parseHash("#cal")).toEqual({ kind: "cal" });
    expect(parseHash("#done")).toEqual({ kind: "view", view: { kind: "done" } });
    expect(parseHash("#bin")).toEqual({ kind: "view", view: { kind: "bin" } });
    expect(parseHash(`#list_${ID}`)).toEqual({ kind: "view", view: { kind: "list", id: ID } });
    expect(parseHash(`#item_${ID}`)).toEqual({ kind: "item", id: ID });
    // The calendar anchored on an item: the same item, opened over the calendar.
    expect(parseHash(`#cal_${ID}`)).toEqual({ kind: "item", id: ID, cal: true });
    expect(parseHash(calItemHash(ID))).toEqual({ kind: "item", id: ID, cal: true });
    // Leading `#` is optional.
    expect(parseHash(`item_${ID}`)).toEqual({ kind: "item", id: ID });
  });

  test("rejects malformed and unknown tokens", () => {
    expect(parseHash("")).toBeNull();
    expect(parseHash("#")).toBeNull();
    expect(parseHash("#home")).toBeNull();
    expect(parseHash("#menu")).toBeNull();
    expect(parseHash("#item_")).toBeNull();
    expect(parseHash("#item_abc")).toBeNull();
    expect(parseHash(`#item_${ID.toUpperCase()}`)).toBeNull();
    expect(parseHash(`#item_${ID}x`)).toBeNull();
    expect(parseHash(`#item_${ID}:${OTHER}`)).toBeNull();
    expect(parseHash("#list_")).toBeNull();
    expect(parseHash("#list_main")).toBeNull();
    expect(parseHash("#cal_")).toBeNull();
    expect(parseHash("#cal_2026-07-13")).toBeNull();
    expect(parseHash(`#cal_${ID}x`)).toBeNull();
    expect(parseHash("#upcoming")).toBeNull();
    expect(parseHash("#calendar")).toBeNull();
    expect(parseHash(`#upcoming_${ID}`)).toBeNull();
    expect(parseHash(`#calendar_${ID}`)).toBeNull();
    // No URL names one workspace's Inbox (`spec/inbox-plan.md` "One Inbox").
    expect(parseHash("#inbox_")).toBeNull();
    expect(parseHash("#inbox_home")).toBeNull();
    expect(parseHash("#inbox_01a15717-7622-7323-8997-af3e145454d2")).toBeNull();
  });

  test("no list hash names a doc", () => {
    const doc = "01a15717-7622-7323-8997-af3e145454d2";
    expect(viewHash({ kind: "list", id: "inbox" })).toBe("#inbox");
    // A user list's id is unique across docs, so its hash carries none.
    expect(viewHash({ kind: "list", id: ID, docId: doc })).toBe(`#list_${ID}`);
  });

  test("round-trips canonical forms", () => {
    for (const h of ["#inbox", "#focus", "#done", "#bin", `#list_${ID}`]) {
      const r = parseHash(h);
      expect(r?.kind).toBe("view");
      if (r?.kind === "view") expect(viewHash(r.view)).toBe(h);
    }
    const r = parseHash(itemHash(ID));
    expect(r).toEqual({ kind: "item", id: ID });
  });

  test("open item wins over the view", () => {
    expect(stateHash({ kind: "focus" }, null)).toBe("#focus");
    expect(stateHash({ kind: "focus" }, ID)).toBe(`#item_${ID}`);
  });

  test("an item open over either calendar lens is #cal_<id>", () => {
    expect(stateHash({ kind: "upcoming" }, ID)).toBe(`#cal_${ID}`);
    expect(stateHash({ kind: "calendar" }, ID)).toBe(`#cal_${ID}`);
    expect(stateHash({ kind: "calendar" }, null)).toBe("#cal");
    expect(stateHash({ kind: "upcoming" }, null)).toBe("#cal");
  });

  test("the calendar form names the same item as the canonical one", () => {
    expect(namesItem(`#item_${ID}`, ID)).toBe(true);
    expect(namesItem(`#cal_${ID}`, ID)).toBe(true);
    expect(namesItem(`#cal_${OTHER}`, ID)).toBe(false);
    expect(namesItem("#cal", ID)).toBe(false);
    expect(namesItem("", ID)).toBe(false);
  });
});

describe("internal links", () => {
  const base = "https://app.example/";
  test("recognises own-origin item and list links", () => {
    expect(parseInternalUrl(`${base}#item_${ID}`, base)).toEqual({ kind: "item", id: ID });
    expect(parseInternalUrl(`${base}#list_${ID}`, base)).toEqual({
      kind: "view",
      view: { kind: "list", id: ID },
    });
    expect(parseInternalUrl(`${base}#focus`, base)).toEqual({ kind: "view", view: { kind: "focus" } });
  });

  test("ignores other hosts, other paths, bare app links and junk", () => {
    expect(parseInternalUrl(`https://other.example/#item_${ID}`, base)).toBeNull();
    expect(parseInternalUrl(`${base}docs#item_${ID}`, base)).toBeNull();
    expect(parseInternalUrl(base, base)).toBeNull();
    expect(parseInternalUrl("not a url", base)).toBeNull();
  });
});

describe("assigned view", () => {
  test("round-trips #assigned", () => {
    expect(parseHash("#assigned")).toEqual({ kind: "view", view: { kind: "assigned" } });
    expect(viewHash({ kind: "assigned" })).toBe("#assigned");
  });
});
