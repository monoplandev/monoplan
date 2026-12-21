export type Key = string | number;

export type TxnId = string;

export type DndOp<T = any> =
  /** `depth`: under a depth policy (`depth.ts`), how deep the drop
   *  lands; absent for a flat list and for a keyboard move. */
  | { type: "move"; keys: Key[]; beforeKey: Key | null; depth?: number }
  | { type: "insert"; items: T[]; beforeKey: Key | null }
  | { type: "remove"; keys: Key[] }
  | { type: "update"; key: Key; patch: any }
  | { type: "reset"; keys: Key[] };

export type Block = {
  anchor: Key;
  to: Key;
};

export type Selection = {
  blocks: Block[];
  active: Block | null;
};

export interface DndSourceArgs<T> {
  getKey: (item: T) => Key;
  getOrder: () => readonly Key[];
  getItem: (key: Key) => T | undefined;
}

export interface DndRenderer<T> {
  mount(key: Key, item: T, container: HTMLElement): () => void;
  /** Called by the container when the expanded item changes. */
  setExpanded?(key: Key | null): void;
  getNativeDropData?(
    keys: Key[],
    items: T[],
  ): Array<{ type: string; data: string }>;
}

/** Payload of `primavera-dnd-drag{start,move,end}`. `keys` and `items`
 *  are lazy getters — a whole-selection drag can carry thousands of
 *  entries and this event fires per pointermove, so per-move handlers
 *  should classify the drag via `firstItem` and leave the full arrays
 *  unread until drop time. */
export interface DndDragEventDetail<T = unknown> {
  readonly keys: Key[];
  readonly items: T[];
  /** First dragged item that resolves, without materializing `items`. */
  readonly firstItem: T | undefined;
  x: number;
  y: number;
  /** The y a drop target derives its slot from: the centre of the lead
   *  dragged row (or the pointer, under `HOVER_PROBE = "pointer"`). */
  probeY: number;
}
