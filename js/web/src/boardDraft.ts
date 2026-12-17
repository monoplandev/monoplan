// Where a board lane's draft card goes (spec/board.md "Capture"). A lane
// is a view of the list's one Open order, so a draft has two positions:
// its slot among the lane's own cards (where the card is drawn) and the
// index in the Open order its item is created at.

/** Top of the lane, its end, or straight after one of its cards. */
export type BoardDraftPlace = "top" | "end" | { after: string };

/** `open` is the list's Open order, `inLane` whether an id of it is in
 *  the draft's lane. A draft at the top is created just above the lane's
 *  first card and one at the end just below its last, so the cards of the
 *  other lanes keep their places; `after` a card that is not in the lane
 *  reads as the end. An empty lane has no neighbour to keep to: the top
 *  of the list, or its end. */
export function planBoardDraft(
  open: readonly string[],
  inLane: (id: string) => boolean,
  place: BoardDraftPlace,
): { slot: number; index: number } {
  const at: number[] = [];
  open.forEach((id, i) => {
    if (inLane(id)) at.push(i);
  });
  if (place === "top") return { slot: 0, index: at[0] ?? 0 };
  if (place !== "end") {
    const i = open.indexOf(place.after);
    const slot = at.indexOf(i);
    if (i >= 0 && slot >= 0) return { slot: slot + 1, index: i + 1 };
  }
  return {
    slot: at.length,
    index: at.length > 0 ? at[at.length - 1] + 1 : open.length,
  };
}
