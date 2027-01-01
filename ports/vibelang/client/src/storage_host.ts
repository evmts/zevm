// Bun host bindings for a single-writer, numbered record store. Only typed
// values from the application are encoded here. RPC text is never deserialized.
import { Database } from "bun:sqlite"
import { mkdirSync } from "node:fs"
import { createHash } from "node:crypto"

function encodeValue(_key: string, v: unknown): unknown {
  if (typeof v === "bigint") return { $integer: String(v) }
  if (v instanceof Uint8Array) return { $bytes: Buffer.from(v).toString("base64") }
  if (v instanceof Map) return { $map: [...v] }
  if (v instanceof Set) return { $set: [...v] }
  return v
}
function decodeValue(_key: string, v: unknown): unknown {
  if (v === null || typeof v !== "object") return v
  if ("$integer" in v && typeof v.$integer === "string") return BigInt(v.$integer)
  if ("$bytes" in v && typeof v.$bytes === "string") return new Uint8Array(Buffer.from(v.$bytes, "base64"))
  if ("$map" in v && Array.isArray(v.$map)) return new Map(v.$map)
  if ("$set" in v && Array.isArray(v.$set)) return new Set(v.$set)
  return v
}
function digest(key: number, text: string): string {
  return createHash("sha256").update(String(key) + "\n" + text).digest("hex")
}

export interface RecordStore {
  last(): number
  read(key: number): unknown
  replaceAfter(key: number, records: readonly unknown[], metadata: unknown): void
}
/** Key zero is the metadata. One transaction replaces the suffix and metadata. */
export function openRecords(directory: string, file: string): RecordStore {
  mkdirSync(directory, { recursive: true, mode: 0o700 })
  const db = new Database(directory + "/" + file, { create: true, strict: true })
  db.exec("PRAGMA trusted_schema=OFF; PRAGMA locking_mode=EXCLUSIVE; PRAGMA synchronous=FULL; BEGIN EXCLUSIVE")
  db.exec("CREATE TABLE IF NOT EXISTS records (id INTEGER PRIMARY KEY, body TEXT NOT NULL, checksum TEXT NOT NULL); COMMIT")
  const load = db.query<{ body: string, checksum: string }, [number]>("SELECT body, checksum FROM records WHERE id=?")
  const save = db.query("INSERT OR REPLACE INTO records VALUES(?,?,?)")
  function write(id: number, data: unknown): void {
    const text = JSON.stringify(data, encodeValue)
    save.run(id, text, digest(id, text))
  }
  return {
    last() { return db.query<{ n: number }, []>("SELECT coalesce(max(id), -1) n FROM records").get()!.n },
    read(id) {
      const row = load.get(id)
      if (!row || digest(id, row.body) !== row.checksum) throw new Error("invalid record " + id)
      return JSON.parse(row.body, decodeValue)
    },
    replaceAfter: db.transaction((key: number, records: readonly unknown[], metadata: unknown) => {
      db.query("DELETE FROM records WHERE id > ?").run(key)
      for (const record of records) write(++key, record)
      write(0, metadata)
    })
  }
}
