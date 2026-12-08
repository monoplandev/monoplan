// A small in-memory IndexedDB for the `IdbStorage` tests (Bun has
// none). It covers only what `web-db.ts` and `idb-storage.ts` use:
// versioned open with `onupgradeneeded`, object stores with in-line
// (string or array `keyPath`) or out-of-line keys, `get` / `put` /
// `delete` / `getAll` / `clear`, `IDBKeyRange.bound`, and transactions
// that commit whole or not at all.
//
// What it keeps faithful, because the tests lean on it:
//   - a transaction's writes become visible together, at commit, and an
//     aborted transaction leaves no trace;
//   - transactions run one after another in the order they were
//     created, like overlapping `readwrite` transactions do;
//   - values are structured-cloned in and out, so a caller cannot reach
//     into the store through an object it kept.
//
// Test hooks: `failNextWrite()` aborts the next `readwrite` transaction
// instead of committing it, and `commits` lists what each committed
// `readwrite` transaction wrote.

type Scalar = string | number;
type Key = Scalar | Scalar[];

function compareScalar(a: Scalar, b: Scalar): number {
  // IndexedDB orders numbers before strings.
  if (typeof a !== typeof b) return typeof a === "number" ? -1 : 1;
  return a < b ? -1 : a > b ? 1 : 0;
}

function compareKeys(a: Key, b: Key): number {
  const aa = Array.isArray(a) ? a : [a];
  const bb = Array.isArray(b) ? b : [b];
  for (let i = 0; i < Math.min(aa.length, bb.length); i++) {
    const c = compareScalar(aa[i]!, bb[i]!);
    if (c !== 0) return c;
  }
  return aa.length - bb.length;
}

interface KeyRange {
  lower: Key;
  upper: Key;
}

function isRange(v: unknown): v is KeyRange {
  return typeof v === "object" && v !== null && !Array.isArray(v) && "lower" in v;
}

type Rows = Map<string, { key: Key; value: unknown }>;

class StoreData {
  rows: Rows = new Map();
  constructor(readonly keyPath: string | string[] | null) {}
}

/** One write a committed transaction made. */
export interface FakeWrite {
  store: string;
  op: "put" | "delete" | "clear";
}

class FakeRequest<T = unknown> {
  result: T = undefined as T;
  error: unknown = null;
  onsuccess: (() => void) | null = null;
  onerror: (() => void) | null = null;
}

class FakeObjectStore {
  constructor(
    private readonly tx: FakeTransaction,
    private readonly name: string,
    private readonly keyPath: string | string[] | null,
  ) {}

  private rows(): Rows {
    return this.tx.working(this.name);
  }

  private keyOf(value: unknown, key?: Key): Key {
    if (this.keyPath === null) {
      if (key === undefined) throw new Error(`store ${this.name}: put needs a key`);
      return key;
    }
    const v = value as Record<string, Scalar>;
    return Array.isArray(this.keyPath) ? this.keyPath.map((p) => v[p]!) : v[this.keyPath]!;
  }

  get(key: Key): FakeRequest {
    return this.tx.request(() => {
      const row = this.rows().get(JSON.stringify(key));
      return row ? structuredClone(row.value) : undefined;
    });
  }

  getAll(range?: KeyRange): FakeRequest {
    return this.tx.request(() =>
      [...this.rows().values()]
        .filter(
          (r) =>
            !range ||
            (compareKeys(r.key, range.lower) >= 0 && compareKeys(r.key, range.upper) <= 0),
        )
        .sort((a, b) => compareKeys(a.key, b.key))
        .map((r) => structuredClone(r.value)),
    );
  }

  put(value: unknown, key?: Key): FakeRequest {
    // Cloned when called, as IndexedDB does.
    const stored = structuredClone(value);
    const k = this.keyOf(stored, key);
    return this.tx.request(() => {
      this.rows().set(JSON.stringify(k), { key: k, value: stored });
      this.tx.wrote(this.name, "put");
      return k;
    });
  }

  delete(keyOrRange: Key | KeyRange): FakeRequest {
    return this.tx.request(() => {
      const rows = this.rows();
      if (isRange(keyOrRange)) {
        for (const [id, r] of rows) {
          if (
            compareKeys(r.key, keyOrRange.lower) >= 0 &&
            compareKeys(r.key, keyOrRange.upper) <= 0
          ) {
            rows.delete(id);
          }
        }
      } else {
        rows.delete(JSON.stringify(keyOrRange));
      }
      this.tx.wrote(this.name, "delete");
      return undefined;
    });
  }

  clear(): FakeRequest {
    return this.tx.request(() => {
      this.rows().clear();
      this.tx.wrote(this.name, "clear");
      return undefined;
    });
  }

  /** Indexes are not modelled; old schemas create them. */
  createIndex(): void {}
}

class FakeTransaction {
  oncomplete: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onabort: (() => void) | null = null;
  error: unknown = null;
  private readonly queue: (() => void)[] = [];
  private copies = new Map<string, Rows>();
  private readonly writes: FakeWrite[] = [];

  constructor(
    private readonly db: FakeDatabase,
    private readonly names: string[],
    private readonly mode: IDBTransactionMode,
  ) {
    for (const n of names) {
      if (!db.stores.has(n)) throw new Error(`no object store ${n}`);
    }
  }

  objectStore(name: string): FakeObjectStore {
    if (!this.names.includes(name)) throw new Error(`store ${name} not in transaction scope`);
    return new FakeObjectStore(this, name, this.db.stores.get(name)!.keyPath);
  }

  working(name: string): Rows {
    const rows = this.copies.get(name);
    if (!rows) throw new Error("transaction is not active");
    return rows;
  }

  wrote(store: string, op: FakeWrite["op"]): void {
    if (this.mode === "readonly") throw new Error("write in a readonly transaction");
    this.writes.push({ store, op });
  }

  request(run: () => unknown): FakeRequest {
    const req = new FakeRequest();
    this.queue.push(() => {
      req.result = run();
      req.onsuccess?.();
    });
    return req;
  }

  /** Run every request against a private copy of the stores, then
   *  commit the copies whole, or drop them. */
  run(): void {
    for (const n of this.names) this.copies.set(n, new Map(this.db.stores.get(n)!.rows));
    // A request's `onsuccess` may issue more requests.
    for (let next = this.queue.shift(); next; next = this.queue.shift()) next();
    if (this.mode !== "readonly" && this.db.host.takeFailure()) {
      this.error = new Error("fake-idb: injected write failure");
      this.copies = new Map();
      this.onabort?.();
      return;
    }
    for (const [n, rows] of this.copies) this.db.stores.get(n)!.rows = rows;
    this.copies = new Map();
    if (this.mode !== "readonly") this.db.host.commits.push(this.writes);
    this.oncomplete?.();
  }
}

class FakeDatabase {
  version = 0;
  stores = new Map<string, StoreData>();
  onversionchange: (() => void) | null = null;
  /** Transactions run in creation order, one at a time. */
  private chain: Promise<void> = Promise.resolve();

  constructor(
    readonly name: string,
    readonly host: FakeIndexedDb,
  ) {}

  get objectStoreNames(): string[] & { contains(name: string): boolean } {
    const names = [...this.stores.keys()].sort();
    return Object.assign(names, { contains: (n: string) => this.stores.has(n) });
  }

  createObjectStore(name: string, opts?: { keyPath?: string | string[] }): { createIndex(): void } {
    if (this.stores.has(name)) throw new Error(`object store ${name} exists`);
    this.stores.set(name, new StoreData(opts?.keyPath ?? null));
    return { createIndex() {} };
  }

  deleteObjectStore(name: string): void {
    if (!this.stores.delete(name)) throw new Error(`no object store ${name}`);
  }

  transaction(names: string | string[], mode: IDBTransactionMode = "readonly"): FakeTransaction {
    const tx = new FakeTransaction(this, Array.isArray(names) ? names : [names], mode);
    // Started a microtask later at the earliest, so the caller has
    // issued its requests and set its handlers.
    this.chain = this.chain.then(() => {
      try {
        tx.run();
      } catch (e) {
        // A throwing handler aborts its own transaction only.
        tx.error = e;
        tx.onabort?.();
      }
    });
    return tx;
  }

  close(): void {}
}

export class FakeIndexedDb {
  private dbs = new Map<string, FakeDatabase>();
  private failures = 0;
  /** The writes of every committed `readwrite` transaction, in order. */
  commits: FakeWrite[][] = [];

  open(name: string, version: number): FakeRequest<FakeDatabase> & {
    onupgradeneeded: ((ev: { oldVersion: number }) => void) | null;
    onblocked: (() => void) | null;
  } {
    const req = Object.assign(new FakeRequest<FakeDatabase>(), {
      onupgradeneeded: null as ((ev: { oldVersion: number }) => void) | null,
      onblocked: null as (() => void) | null,
    });
    queueMicrotask(() => {
      let db = this.dbs.get(name);
      if (!db) {
        db = new FakeDatabase(name, this);
        this.dbs.set(name, db);
      }
      req.result = db;
      if (db.version < version) {
        const oldVersion = db.version;
        db.version = version;
        req.onupgradeneeded?.({ oldVersion });
      }
      req.onsuccess?.();
    });
    return req;
  }

  deleteDatabase(name: string): FakeRequest {
    this.dbs.delete(name);
    return new FakeRequest();
  }

  // ---------- test hooks ----------

  /** Abort the next `readwrite` transaction instead of committing it. */
  failNextWrite(): void {
    this.failures += 1;
  }

  takeFailure(): boolean {
    if (this.failures === 0) return false;
    this.failures -= 1;
    return true;
  }

  /** Every value in a store, in key order. */
  dump(dbName: string, store: string): unknown[] {
    const data = this.dbs.get(dbName)?.stores.get(store);
    if (!data) return [];
    return [...data.rows.values()]
      .sort((a, b) => compareKeys(a.key, b.key))
      .map((r) => structuredClone(r.value));
  }

  storeNames(dbName: string): string[] {
    return [...(this.dbs.get(dbName)?.stores.keys() ?? [])].sort();
  }
}

/** Install a fresh fake as the global `indexedDB` (and `IDBKeyRange`),
 *  replacing any earlier one. */
export function installFakeIndexedDb(): FakeIndexedDb {
  const fake = new FakeIndexedDb();
  const g = globalThis as unknown as Record<string, unknown>;
  g.indexedDB = fake;
  g.IDBKeyRange = {
    bound: (lower: Key, upper: Key): KeyRange => ({ lower, upper }),
  };
  return fake;
}
