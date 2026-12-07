import {
  mkdir,
  open,
  readFile,
  readdir,
  rename,
  link,
  unlink,
} from "node:fs/promises";
import { resolve } from "node:path";
import { createHash, randomUUID } from "node:crypto";
export const digest = (value) =>
  createHash("sha256").update(JSON.stringify(value)).digest("hex");
export const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
export async function writeJson(path, value) {
  const temporary = path + ".tmp-" + randomUUID();
  const file = await open(temporary, "wx", 0o600);
  try {
    await file.writeFile(JSON.stringify(value) + "\n");
    await file.sync();
  } finally {
    await file.close();
  }
  await rename(temporary, path);
  const directory = await open(resolve(path, ".."), "r");
  try {
    await directory.sync();
  } finally {
    await directory.close();
  }
}
// Publish one owner capability without racing another freshly started instance.
export async function createJson(path, value) {
  const temporary = path + ".owner-" + randomUUID();
  await writeJson(temporary, value);
  try {
    await link(temporary, path);
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
  } finally {
    await unlink(temporary);
  }
  const directory = await open(resolve(path, ".."), "r");
  try {
    await directory.sync();
  } finally {
    await directory.close();
  }
  return readJson(path);
}
export async function readJson(path, fallback) {
  try {
    return JSON.parse(await readFile(path, "utf8"));
  } catch (error) {
    if (error.code === "ENOENT") return fallback;
    throw error;
  }
}
export const record = (value) =>
  value !== null && typeof value === "object" && !Array.isArray(value);
export const nonempty = (value) => typeof value === "string" && value.length > 0;
export const hexDigest = (value) => typeof value === "string" && /^[a-f0-9]{64}$/.test(value);
export const positiveInt = (value) => Number.isSafeInteger(value) && value > 0;

export async function openRows(root, accept, reject) {
  await mkdir(root, { recursive: true, mode: 0o700 });
  const names = (await readdir(root)).filter(name => /^\d+-[a-f0-9]{64}\.json$/.test(name));
  names.sort((first, second) => parseInt(first, 10) - parseInt(second, 10));
  for (const name of names) {
    const key = name.slice(name.indexOf("-") + 1, -5);
    let row;
    try {
      row = await readJson(resolve(root, name));
    } catch (error) {
      if (!(error instanceof SyntaxError)) throw error;
    }
    // Keep the original snapshot on disk. A broken newer snapshot must also
    // supersede the previous revision, or recovery could replay a native turn.
    if (!record(row) || row.key !== key || !accept(row)) reject(key, row);
  }
}

export function validConsumptionScope(scope) {
  return record(scope) && record(scope.identity) && record(scope.conversation) &&
    hexDigest(scope.home_instance_id) && hexDigest(scope.target_ref?.instance_id) &&
    nonempty(scope.conversation.id) && (
      scope.conversation.type === "group"
        ? /^group:[a-f0-9]{32}$/.test(scope.target_ref?.group_id) &&
          positiveInt(scope.membership_revision)
        : scope.conversation.type === "direct" && nonempty(scope.target_ref?.user_id) &&
          scope.membership_revision === null
    );
}

const journalStates = new Set([
  "awaiting_read", "claimed", "prepared", "dispatching", "presented",
  "uncertain", "completed",
]);

function validJournalRow(row, identity) {
  if (row.version !== 1 || row.account !== identity.account ||
      row.consumer !== identity.consumer_id || !journalStates.has(row.state) ||
      !positiveInt(row.position) || !nonempty(row.session) || !nonempty(row.messageId))
    return false;
  if (row.state === "completed") return true;
  if (row.kind === "download" || row.kind === "voice")
    return record(row.event);
  return (row.kind === undefined || row.kind === "message") &&
    (row.keylessRef === undefined || (hexDigest(row.keylessRef?.instance_id) &&
      (nonempty(row.keylessRef?.group_id) || nonempty(row.keylessRef?.user_id)))) &&
    nonempty(row.peer) && (row.scope === undefined || (
      validConsumptionScope(row.scope) && row.scope.identity.account === identity.account &&
      row.scope.identity.consumer_id === identity.consumer_id
    )) && (row.state !== "presented" ||
      (nonempty(row.receiptId) && nonempty(row.attempt) && hexDigest(row.requestDigest)));
}

export class Journal {
  constructor(root, identity) {
    this.root = resolve(
      root,
      "journal",
      digest([identity.account, identity.consumer_id]),
    );
    this.identity = identity;
    this.rows = new Map();
    this.unreadable = new Set();
  }
  async open() {
    await openRows(this.root, (row) => {
      if (!validJournalRow(row, this.identity)) return false;
      this.unreadable.delete(row.key);
      this.rows.set(row.key, row);
      return true;
    }, (key) => {
      this.rows.delete(key);
      this.unreadable.add(key);
    });
  }
  async put(row) {
    if (
      !row.key ||
      !Number.isSafeInteger(row.position) ||
      row.position < 1 ||
      row.account !== this.identity.account ||
      row.consumer !== this.identity.consumer_id
    )
      throw new Error("Invalid BB journal write");
    const value = structuredClone({
      ...row,
      version: 1,
      revision: this.identity.binding_revision,
    });
    await writeJson(
      resolve(this.root, `${value.revision}-${value.key}.json`),
      value,
    );
    this.rows.set(value.key, value);
    return value;
  }
  get(key) {
    return structuredClone(this.rows.get(key));
  }
  list() {
    return [...this.rows.values()].map((x) => structuredClone(x));
  }
}
