#!/usr/bin/env node
// Standard-library checker for Atum data-only contract packs, written
// independently of contract_pack.py. Both must pass. Rules: spec/_tools/README.md.
//
// Usage:
//   node spec/_tools/contract_pack.mjs <pack-dir> [<pack-dir> ...]
//   node spec/_tools/contract_pack.mjs --print-digest <pack-dir>

import { createHash } from "node:crypto";
import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { join, relative as relativePath, sep } from "node:path";

const CATEGORIES = new Set([
  "type", "missing", "unknown_field", "enum", "const", "bound", "pattern", "normalization",
  "unique", "variant", "forbidden_field", "invariant", "transition",
]);
const MISSING = Symbol("missing");

class PackError extends Error {}
const fail = (message) => { throw new PackError(message); };

// ------------------------------------------------------------------ strict JSON

function parseStrict(text, name) {
  let index = 0;
  const whitespace = () => { while (index < text.length && " \t\n\r".includes(text[index])) index += 1; };
  const expect = (literal) => {
    if (text.slice(index, index + literal.length) !== literal) fail(`${name}: invalid JSON at ${index}`);
    index += literal.length;
  };
  const string = () => {
    expect('"');
    let out = "";
    while (true) {
      if (index >= text.length) fail(`${name}: unterminated string`);
      const char = text[index];
      if (char === '"') { index += 1; return out; }
      if (char === "\\") {
        const next = text[index + 1];
        const simple = { '"': '"', "\\": "\\", "/": "/", b: "\b", f: "\f", n: "\n", r: "\r", t: "\t" };
        if (next in simple) { out += simple[next]; index += 2; continue; }
        if (next === "u") {
          const hex = text.slice(index + 2, index + 6);
          if (!/^[0-9a-fA-F]{4}$/.test(hex)) fail(`${name}: invalid escape`);
          out += String.fromCharCode(parseInt(hex, 16));
          index += 6;
          continue;
        }
        fail(`${name}: invalid escape`);
      }
      if (char.charCodeAt(0) < 0x20) fail(`${name}: control character in string`);
      out += char;
      index += 1;
    }
  };
  const number = () => {
    const match = /^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/.exec(text.slice(index));
    if (!match) fail(`${name}: invalid number at ${index}`);
    const token = match[0];
    if (/[.eE]/.test(token)) fail(`${name}: non-integer number ${token}`);
    const value = Number(token);
    if (!Number.isSafeInteger(value)) fail(`${name}: integer outside the safe range`);
    index += token.length;
    return value;
  };
  const value = () => {
    whitespace();
    const char = text[index];
    if (char === "{") {
      index += 1;
      const out = {};
      const seen = new Set();
      whitespace();
      if (text[index] === "}") { index += 1; return out; }
      while (true) {
        whitespace();
        const key = string();
        if (seen.has(key)) fail(`${name}: duplicate object key`);
        seen.add(key);
        whitespace();
        expect(":");
        Object.defineProperty(out, key, { value: value(), enumerable: true, writable: true, configurable: true });
        whitespace();
        if (text[index] === ",") { index += 1; continue; }
        expect("}");
        return out;
      }
    }
    if (char === "[") {
      index += 1;
      const out = [];
      whitespace();
      if (text[index] === "]") { index += 1; return out; }
      while (true) {
        out.push(value());
        whitespace();
        if (text[index] === ",") { index += 1; continue; }
        expect("]");
        return out;
      }
    }
    if (char === '"') return string();
    if (char === "t") { expect("true"); return true; }
    if (char === "f") { expect("false"); return false; }
    if (char === "n") { expect("null"); return null; }
    return number();
  };
  const result = value();
  whitespace();
  if (index !== text.length) fail(`${name}: trailing content`);
  return result;
}

function loadJson(path, name) {
  const raw = readFileSync(path);
  if (raw[0] === 0xef && raw[1] === 0xbb && raw[2] === 0xbf) fail(`${name}: byte order mark`);
  let text;
  try { text = new TextDecoder("utf-8", { fatal: true }).decode(raw); }
  catch { fail(`${name}: not UTF-8`); }
  return parseStrict(text, name);
}

const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
const has = (object, key) => Object.prototype.hasOwnProperty.call(object, key);

function canonical(value) {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (isObject(value)) {
    return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${canonical(value[key])}`).join(",")}}`;
  }
  return JSON.stringify(value);
}
const same = (left, right) => canonical(left) === canonical(right);

// ------------------------------------------------------------------ pack digest

function packDigest(root, files) {
  const digest = createHash("sha256");
  for (const file of files) {
    const encoded = Buffer.from(file, "utf8");
    const body = readFileSync(join(root, ...file.split("/")));
    const pathLength = Buffer.alloc(4);
    pathLength.writeUInt32BE(encoded.length);
    const bodyLength = Buffer.alloc(8);
    bodyLength.writeBigUInt64BE(BigInt(body.length));
    digest.update(pathLength).update(encoded).update(bodyLength).update(body);
  }
  return digest.digest("hex");
}

const safeRelative = (file) =>
  Boolean(file) && !file.startsWith("/") && !file.includes("\\") &&
  file.split("/").every((part) => part !== "" && part !== "." && part !== "..");

// ------------------------------------------------------------------ schema checks

const codePoints = (text) => [...text].length;

function check(schema, value, path, types, out) {
  if (has(schema, "ref")) { check(types[schema.ref], value, path, types, out); return; }
  if (has(schema, "anyOf")) {
    for (const option of schema.anyOf) {
      const trial = [];
      check(option, value, path, types, trial);
      if (trial.length === 0) return;
    }
    out.push(["variant", path]);
    return;
  }
  if (has(schema, "const")) { if (!same(value, schema.const)) out.push(["const", path]); return; }
  if (has(schema, "enum")) {
    if (typeof value !== "string" || !schema.enum.includes(value)) out.push(["enum", path]);
    return;
  }
  switch (schema.type) {
    case "string": {
      if (typeof value !== "string") { out.push(["type", path]); return; }
      const size = codePoints(value);
      // String payload excludes the two enclosing JSON quotation marks.
      if (has(schema, "maxEncodedBytes") && Buffer.byteLength(JSON.stringify(value), "utf8") - 2 > schema.maxEncodedBytes) {
        out.push(["bound", path]);
      }
      if (size < (schema.min ?? 0) || (has(schema, "max") && size > schema.max)) out.push(["bound", path]);
      if (has(schema, "notValues") && schema.notValues.includes(value)) out.push(["enum", path]);
      if (has(schema, "pattern") && !new RegExp(`^(?:${schema.pattern})$`, "u").test(value)) out.push(["pattern", path]);
      if (has(schema, "normalization") && value.normalize(schema.normalization) !== value) out.push(["normalization", path]);
      return;
    }
    case "integer": {
      if (typeof value !== "number" || !Number.isSafeInteger(value)) { out.push(["type", path]); return; }
      if ((has(schema, "min") && value < schema.min) || (has(schema, "max") && value > schema.max)) out.push(["bound", path]);
      return;
    }
    case "boolean": if (typeof value !== "boolean") out.push(["type", path]); return;
    case "null": if (value !== null) out.push(["type", path]); return;
    case "object": {
      if (!isObject(value)) { out.push(["type", path]); return; }
      const propertyCount = Object.keys(value).length;
      if (schema.utf8ByteCount) {
        const [field, count] = schema.utf8ByteCount;
        if (typeof value[field] !== "string" || Buffer.byteLength(value[field], "utf8") !== value[count]) {
          out.push(["bound", path]);
        }
      }
      if (schema.instantSpanMs) {
        const { start, end, min, max } = schema.instantSpanMs;
        // Child patterns require explicit offsets. Date.parse alone normalizes February 30.
        const instant = (key) => {
          if (!has(value, key)) return undefined;
          const raw = value[key];
          if (typeof raw !== "string" || raw.startsWith("0000")) return NaN;
          const date = raw.slice(0, 10);
          const midnight = Date.parse(date + "T00:00:00Z");
          return Number.isFinite(midnight) && new Date(midnight).toISOString().slice(0, 10) === date
            ? Date.parse(raw) : NaN;
        };
        const a = instant(start), b = instant(end);
        if (Number.isNaN(a) || Number.isNaN(b) ||
            (a !== undefined && b !== undefined && (b - a < min || b - a > max))) out.push(["bound", path]);
      }
      if ((has(schema, "minProperties") && propertyCount < schema.minProperties)
          || (has(schema, "maxProperties") && propertyCount > schema.maxProperties)) {
        out.push(["bound", path]);
      }
      if (has(schema, "maxEncodedBytes")
          && Buffer.byteLength(canonical(value), "utf8") > schema.maxEncodedBytes) {
        out.push(["bound", path]);
      }
      const required = schema.required ?? {};
      const optional = schema.optional ?? {};
      for (const [key, child] of Object.entries(required)) {
        if (!has(value, key)) out.push(["missing", `${path}.${key}`]);
        else check(child, value[key], `${path}.${key}`, types, out);
      }
      for (const [key, child] of Object.entries(optional)) {
        if (has(value, key)) check(child, value[key], `${path}.${key}`, types, out);
      }
      for (const key of Object.keys(value)) {
        if (has(required, key) || has(optional, key)) continue;
        if (!schema.additional) out.push(["unknown_field", `${path}.${key}`]);
        else if (isObject(schema.additional)) {
          if (schema.additionalKeys) check(schema.additionalKeys, key, `${path}.${key}#key`, types, out);
          check(schema.additional, value[key], `${path}.${key}`, types, out);
        }
      }
      return;
    }
    case "array": {
      if (!Array.isArray(value)) { out.push(["type", path]); return; }
      if (value.length < (schema.min ?? 0) || (has(schema, "max") && value.length > schema.max)) out.push(["bound", path]);
      if (has(schema, "maxEncodedBytes")
          && Buffer.byteLength(canonical(value), "utf8") > schema.maxEncodedBytes) {
        out.push(["bound", path]);
      }
      if (schema.unique && new Set(value.map(canonical)).size !== value.length) out.push(["unique", path]);
      if (has(schema, "prefixItems")) {
        value.forEach((item, index) => {
          if (index >= schema.prefixItems.length) out.push(["bound", `${path}[${index}]`]);
          else check(schema.prefixItems[index], item, `${path}[${index}]`, types, out);
        });
      } else {
        value.forEach((item, index) => check(schema.items, item, `${path}[${index}]`, types, out));
      }
      return;
    }
    default: fail(`unknown schema type ${schema.type}`);
  }
}

function forbidden(value, names, path, out) {
  if (Array.isArray(value)) { value.forEach((child, index) => forbidden(child, names, `${path}[${index}]`, out)); return; }
  if (!isObject(value)) return;
  for (const [key, child] of Object.entries(value)) {
    if (names.has(key) || [...names].some((name) => name.includes("*") &&
      new RegExp(`^${name.split("*").map((part) => part.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join(".*")}$`, "isu").test(key))) {
      out.push(["forbidden_field", `${path}.${key}`]);
    }
    forbidden(child, names, `${path}.${key}`, out);
  }
}

function lookup(value, dotted) {
  let current = value;
  for (const key of (Array.isArray(dotted) ? dotted : dotted.split("."))) {
    if (!isObject(current) || !has(current, key)) return MISSING;
    current = current[key];
  }
  return current;
}

function invariants(rules, message, body, out) {
  for (const rule of rules) {
    if (rule.message !== message) continue;
    if (rule.when) {
      const found = lookup(body, rule.when.path);
      if (found === MISSING || !same(found, rule.when.equals)) continue;
    }
    if (rule.op === "peer_funded_slice") {
      const v = lookup(body, rule.left);
      const valid = v && typeof v === "object" &&
        [v.startedAtMs, v.expiresAtMs, v.computeSeconds, v.settlementMarginMs, v.hardDeadlineMs].every(Number.isSafeInteger) &&
        v.computeSeconds >= 1 && v.computeSeconds <= 86400 && v.settlementMarginMs >= 1 &&
        Number.isSafeInteger(v.startedAtMs + v.computeSeconds * 1000) && Number.isSafeInteger(v.startedAtMs + 7200000) &&
        v.expiresAtMs <= v.startedAtMs + v.computeSeconds * 1000 && v.hardDeadlineMs > v.startedAtMs &&
        v.hardDeadlineMs === Math.min(v.expiresAtMs, v.startedAtMs + 7200000) - v.settlementMarginMs;
      if (!valid) out.push(["invariant", rule.id]);
    } else if (rule.op === "le" || rule.op === "eq") {
      const left = lookup(body, rule.left);
      const rights = rule.right.map((item) => lookup(body, item));
      const values = [left, ...rights];
      if (values.some((item) => item === MISSING)) {
        if (rule.required) out.push(["invariant", rule.id]);
        continue;
      }
      if (values.some((item) => typeof item !== "number" || !Number.isSafeInteger(item))) {
        out.push(["invariant", rule.id]);
        continue;
      }
      const total = rights.reduce((sum, item) => sum + item, 0) + (rule.offset ?? 0);
      if ((rule.op === "le" && left > total) || (rule.op === "eq" && left !== total)) out.push(["invariant", rule.id]);
    } else if (rule.op === "sum_eq") {
      const lefts = rule.left.map((item) => lookup(body, item));
      const rights = rule.right.map((item) => lookup(body, item));
      const values = [...lefts, ...rights];
      if (values.some((item) => item === MISSING)) {
        if (rule.required) out.push(["invariant", rule.id]);
        continue;
      }
      if (values.some((item) => typeof item !== "number" || !Number.isSafeInteger(item))) {
        out.push(["invariant", rule.id]);
        continue;
      }
      const left = lefts.reduce((total, item) => total + item, 0);
      const right = rights.reduce((total, item) => total + item, 0);
      if (!Number.isSafeInteger(left) || !Number.isSafeInteger(right) || left !== right) {
        out.push(["invariant", rule.id]);
      }
    } else if (rule.op === "company_board_mutation") {
      const changes = lookup(body, rule.changes);
      const operation = lookup(body, rule.operation);
      const origin = lookup(body, rule.origin);
      const actorKind = lookup(body, rule.actorKind);
      const compensates = lookup(body, rule.compensates);
      const completion = lookup(body, rule.completion);
      const marksDone = Array.isArray(changes) && changes.some((change) =>
        lookup(change, "field") === "status" && lookup(change, "after.field") === "status"
        && lookup(change, "after.value") === "done");
      if (!Array.isArray(changes) || origin !== actorKind
        || ((operation === "undo") !== (compensates !== null && compensates !== MISSING))
        || (marksDone !== (completion !== null && completion !== MISSING))) {
        out.push(["invariant", rule.id]);
      }
    } else if (rule.op === "same") {
      const left = lookup(body, rule.left);
      const right = lookup(body, rule.right);
      if (left === MISSING || right === MISSING) {
        if (rule.required || (rule.matchPresence && left !== right)) out.push(["invariant", rule.id]);
        continue;
      }
      if (!same(left, right)) out.push(["invariant", rule.id]);
    } else if (rule.op === "requires") {
      if (lookup(body, rule.left) !== MISSING && lookup(body, rule.right) === MISSING) out.push(["invariant", rule.id]);
    } else if (rule.op === "not_same") {
      const left = lookup(body, rule.left);
      const right = lookup(body, rule.right);
      if (left === MISSING || right === MISSING) {
        if (rule.required) out.push(["invariant", rule.id]);
        continue;
      }
      if (same(left, right)) out.push(["invariant", rule.id]);
    } else if (rule.op === "prefixed_same") {
      const left = lookup(body, rule.left);
      const right = lookup(body, rule.right);
      if (left === MISSING || right === MISSING) {
        if (rule.required) out.push(["invariant", rule.id]);
        continue;
      }
      if (typeof left !== "string" || typeof right !== "string" || typeof rule.prefix !== "string" || left !== `${rule.prefix}${right}`) {
        out.push(["invariant", rule.id]);
      }
    } else if (rule.op === "difference_bounds") {
      const left = lookup(body, rule.left);
      const right = lookup(body, rule.right);
      if (left === MISSING || right === MISSING) {
        if (rule.required) out.push(["invariant", rule.id]);
        continue;
      }
      if (typeof left !== "number" || typeof right !== "number"
          || !Number.isSafeInteger(left) || !Number.isSafeInteger(right)) {
        out.push(["invariant", rule.id]);
        continue;
      }
      const diff = left - right;
      if (!Number.isSafeInteger(diff)
          || (rule.min !== undefined && diff < rule.min)
          || (rule.minExclusive !== undefined && diff <= rule.minExclusive)
          || (rule.max !== undefined && diff > rule.max)
          || (rule.maxExclusive !== undefined && diff >= rule.maxExclusive)) {
        out.push(["invariant", rule.id]);
      }
    } else if (rule.op === "array_length") {
      const items = lookup(body, rule.left);
      if (items === MISSING) {
        if (rule.required) out.push(["invariant", rule.id]);
        continue;
      }
      if (!Array.isArray(items)
          || (rule.exact !== undefined && items.length !== rule.exact)
          || (rule.min !== undefined && items.length < rule.min)
          || (rule.max !== undefined && items.length > rule.max)) out.push(["invariant", rule.id]);
    } else if (rule.op === "sorted_unique") {
      const items = lookup(body, rule.left);
      if (items === MISSING) {
        if (rule.required) out.push(["invariant", rule.id]);
        continue;
      }
      if (!Array.isArray(items)) { out.push(["invariant", rule.id]); continue; }
      const values = Object.prototype.hasOwnProperty.call(rule, "element")
        ? items.map(item => lookup(item, rule.element))
        : items;
      if (values.some(value => typeof value !== "string")
          || new Set(values).size !== values.length
          || values.some((value, index) => index > 0 && Buffer.compare(Buffer.from(values[index - 1], "utf8"), Buffer.from(value, "utf8")) >= 0)) {
        out.push(["invariant", rule.id]);
      }
    } else if (rule.op === "count_match") {
      const items = lookup(body, rule.left);
      if (items === MISSING) {
        if (rule.required) out.push(["invariant", rule.id]);
        continue;
      }
      if (!Array.isArray(items)) { out.push(["invariant", rule.id]); continue; }
      const count = items.filter(item => Object.entries(rule.match).every(([path, expected]) => same(lookup(item, path), expected))).length;
      if (count !== rule.count) out.push(["invariant", rule.id]);
    } else if (rule.op === "participant_digest") {
      const companyId = lookup(body, rule.company);
      const kind = lookup(body, rule.kind);
      const participants = lookup(body, rule.participants);
      const output = lookup(body, rule.output);
      if (typeof companyId !== "string" || typeof kind !== "string" || !Array.isArray(participants) || typeof output !== "string") {
        out.push(["invariant", rule.id]);
        continue;
      }
      const rows = participants.map(item => [lookup(item, rule.member), lookup(item, rule.epoch)]);
      if (rows.some(([member, epoch]) => typeof member !== "string" || !Number.isSafeInteger(epoch))) {
        out.push(["invariant", rule.id]);
        continue;
      }
      const preimage = `${rule.prefix}\ncompanyId=${companyId}\nkind=${kind}\n${rows.map(([member, epoch]) => `member=${member}:${epoch}\n`).join("")}`;
      if (createHash("sha256").update(preimage, "utf8").digest("hex") !== output) out.push(["invariant", rule.id]);
    } else if (rule.op === "sha256_b64u_join") {
      const output = lookup(body, rule.output);
      const parts = rule.parts.map((path) => lookup(body, path));
      if (typeof output !== "string" || parts.some((part) => typeof part !== "string" && !Number.isSafeInteger(part))) {
        out.push(["invariant", rule.id]);
        continue;
      }
      const preimage = `${rule.prefix}${parts.join(rule.separator)}`;
      if (createHash("sha256").update(preimage, "utf8").digest("base64url") !== output) out.push(["invariant", rule.id]);
    } else if (rule.op === "count_priority") {
      const state = lookup(body, rule.left);
      const counts = lookup(body, rule.right);
      if (state === MISSING || counts === MISSING) {
        if (rule.required) out.push(["invariant", rule.id]);
        continue;
      }
      const names = [...rule.priority, rule.ignored];
      if (!isObject(counts) || Object.keys(counts).length !== names.length ||
          names.some((name) => !has(counts, name) || !Number.isSafeInteger(counts[name]) || counts[name] < 0)) {
        out.push(["invariant", rule.id]);
        continue;
      }
      const expected = rule.priority.find((name) => counts[name] > 0) ??
        (counts[rule.ignored] > 0 ? rule.ignored : rule.empty);
      if (!same(state, expected)) out.push(["invariant", rule.id]);
    } else if (rule.op === "all_same") {
      const items = lookup(body, rule.left);
      const right = lookup(body, rule.right);
      if (items === MISSING || right === MISSING) continue;
      if (!Array.isArray(items)) { out.push(["invariant", rule.id]); continue; }
      if (items.some((item) => { const found = lookup(item, rule.element); return found === MISSING || !same(found, right); })) {
        out.push(["invariant", rule.id]);
      }
    } else if (rule.op === "agent_sweep_v2_claim_bindings") {
      if (lookup(body, "decision") !== "claimed") continue;
      const admitted = lookup(body, rule.admitted);
      const cursors = lookup(body, rule.cursors);
      const bindings = lookup(body, rule.bindings);
      let valid = Array.isArray(admitted) && isObject(cursors) && isObject(bindings);
      if (valid) {
        const cursorKeys = Object.keys(cursors);
        const bindingKeys = Object.keys(bindings);
        const byId = new Map(admitted.map(item => [lookup(item, rule.source), lookup(item, rule.binding)]));
        valid = cursorKeys.length === bindingKeys.length
          && cursorKeys.every(id => has(bindings, id) && byId.has(id) && same(bindings[id], byId.get(id)));
      }
      if (!valid) out.push(["invariant", rule.id]);
    } else if (rule.op === "agent_sweep_v2_settlement_admission") {
      const admitted = lookup(body, rule.admitted);
      const admittedDigest = lookup(body, rule.admittedDigest);
      const settlementDigest = lookup(body, rule.settlementDigest);
      const outcomes = lookup(body, rule.outcomes);
      const deltas = lookup(body, rule.deltas);
      let valid = Array.isArray(admitted) && Array.isArray(outcomes) && isObject(deltas)
        && same(admittedDigest, settlementDigest);
      if (valid) {
        const byId = new Map(admitted.map(item => [lookup(item, rule.source), lookup(item, rule.binding)]));
        const outcomeById = new Map(outcomes.map(item => [lookup(item, rule.outcomeSource), item]));
        valid = outcomes.every(item => {
          const id = lookup(item, rule.outcomeSource);
          return typeof id === "string" && byId.has(id)
            && same(lookup(item, rule.outcomeBinding), byId.get(id));
        }) && Object.keys(deltas).every(id => {
          const outcome = outcomeById.get(id);
          const status = outcome === undefined ? MISSING : lookup(outcome, rule.outcomeStatus);
          return byId.has(id) && (status === "ok" || status === "partial");
        });
      }
      if (!valid) out.push(["invariant", rule.id]);
    } else if (rule.op === "legacy_five_key_projection") {
      const cursors = lookup(body, rule.cursors);
      const legacy = lookup(body, rule.legacy);
      const mapping = rule.mapping;
      let valid = isObject(cursors) && isObject(legacy)
        && Object.keys(legacy).length === Object.keys(mapping).length;
      if (valid) {
        valid = Object.entries(mapping).every(([legacyKey, sourceKey]) => has(legacy, legacyKey)
          && same(legacy[legacyKey], has(cursors, sourceKey) ? cursors[sourceKey] : null));
      }
      if (!valid) out.push(["invariant", rule.id]);
    } else if (rule.op === "erase_location_coverage") {
      const requested = lookup(body, rule.requested);
      const covered = lookup(body, rule.covered);
      const locations = lookup(body, rule.locations);
      const outcome = lookup(body, rule.outcome);
      if (!Array.isArray(requested) || !Array.isArray(covered) || !Array.isArray(locations)) {
        out.push(["invariant", rule.id]);
        continue;
      }
      const reported = locations.map((item) => lookup(item, rule.location));
      const states = locations.map((item) => lookup(item, rule.state));
      if (reported.some((item) => item === MISSING) || states.some((item) => item === MISSING)) {
        out.push(["invariant", rule.id]);
        continue;
      }
      const requestedKeys = requested.map(canonical);
      const coveredKeys = covered.map(canonical);
      const reportedKeys = reported.map(canonical);
      const erasedKeys = reportedKeys.filter((_, index) => states[index] === rule.erased);
      const setEqual = (left, right) => left.size === right.size && [...left].every((item) => right.has(item));
      const requestedSet = new Set(requestedKeys);
      const coveredSet = new Set(coveredKeys);
      const reportedSet = new Set(reportedKeys);
      const erasedSet = new Set(erasedKeys);
      let valid = new Set(requestedKeys).size === requestedKeys.length
        && new Set(coveredKeys).size === coveredKeys.length
        && new Set(reportedKeys).size === reportedKeys.length
        && setEqual(reportedSet, requestedSet)
        && setEqual(coveredSet, erasedSet);
      if (outcome === rule.complete) valid = valid && setEqual(coveredSet, requestedSet);
      if (!valid) out.push(["invariant", rule.id]);
    } else if (rule.op === "owner_write_authorization_v25") {
      const value = body;
      let valid = isObject(value) && isObject(value.meta) && isObject(value.authenticated);
      if (valid) {
        const { meta, authenticated, resolvedKey } = value;
        valid = meta.surface === authenticated.surface && meta.authenticatedChannel === authenticated.surface;
        if (valid && has(meta, "signature")) {
          valid = Number.isSafeInteger(authenticated.nowPlatform)
            && Number.isSafeInteger(meta.issuedAt)
            && Number.isSafeInteger(meta.expiresAt)
            && meta.issuedAt <= authenticated.nowPlatform
            && authenticated.nowPlatform < meta.expiresAt
            && meta.expiresAt <= meta.issuedAt + 7_200_000
            && isObject(resolvedKey)
            && resolvedKey.state === "active"
            && resolvedKey.ownerUserId === authenticated.ownerUserId
            && resolvedKey.signerKeyId === meta.signerKeyId
            && resolvedKey.signatureValid === true;
        } else if (valid) valid = resolvedKey === null;
      }
      if (!valid) out.push(["invariant", rule.id]);
    } else if (rule.op === "agent_home_archive_pipeline_v24") {
      const value = body;
      const sameLocation = (left, right) => same(left, right);
      let valid = isObject(value) && isObject(value.import) && isObject(value.importReceipt)
        && isObject(value.commit);
      if (valid) {
        const commonMoveIds = [value.import.moveId, value.importReceipt.moveId, value.commit.moveId];
        valid = new Set(commonMoveIds).size === 1
          && same(value.import.lineage, value.importReceipt.lineage)
          && sameLocation(value.import.target, value.commit.target)
          && sameLocation(value.importReceipt.target, value.commit.target)
          && sameLocation(value.import.lineage.source, value.commit.source)
          && value.import.portableArchiveSha256 === value.importReceipt.portableArchiveSha256
          && value.import.portableManifestSha256 === value.importReceipt.portableManifestSha256
          && value.import.lineage.manifestSha256 === value.import.portableManifestSha256
          && value.import.lineage.generation === value.commit.selectedGeneration
          && value.import.lineage.placementRevision === value.commit.expectedPlacementRevision
          && value.commit.nextPlacementRevision === value.commit.expectedPlacementRevision + 1;
      }
      if (valid && value.direction === "cloud_to_mac") {
        valid = isObject(value.export) && isObject(value.exportReceipt)
          && isObject(value.conversion) && isObject(value.conversionReceipt)
          && [value.export.moveId, value.exportReceipt.moveId, value.conversion.moveId,
            value.conversionReceipt.moveId].every((moveId) => moveId === value.commit.moveId)
          && [value.export.lineage, value.exportReceipt.lineage, value.conversion.lineage,
            value.conversionReceipt.lineage].every((lineage) => same(lineage, value.import.lineage))
          && value.export.sourceArchiveSha256 === value.exportReceipt.sourceArchiveSha256
          && value.export.sourceArchiveSha256 === value.conversion.sourceArchiveSha256
          && value.conversion.sourceArchiveSha256 === value.conversionReceipt.sourceArchiveSha256
          && value.conversion.portableArchiveSha256 === value.conversionReceipt.portableArchiveSha256
          && value.conversion.portableArchiveSha256 === value.import.portableArchiveSha256
          && value.conversion.portableManifestSha256 === value.import.portableManifestSha256;
      } else if (valid && value.direction !== "mac_to_cloud") valid = false;
      if (!valid) out.push(["invariant", rule.id]);
    } else {
      fail(`unknown invariant op ${rule.op}`);
    }
  }
}

function machineViolations(machine, steps) {
  if (!Array.isArray(steps) || steps.length === 0) return [["transition", "steps"]];
  const allowed = new Set(machine.transitions.map((edge) => JSON.stringify(edge)));
  const out = [];
  let previous;
  steps.forEach((step, index) => {
    const keys = isObject(step) ? Object.keys(step).sort().join(",") : "";
    if (keys !== "event,from,to") { out.push(["transition", `steps[${index}]`]); return; }
    if (index === 0 && !machine.initial.includes(step.from)) out.push(["transition", `steps[${index}].from`]);
    if (previous !== undefined && step.from !== previous) out.push(["transition", `steps[${index}].from`]);
    if (!allowed.has(JSON.stringify([step.from, step.to, step.event]))) out.push(["transition", `steps[${index}]`]);
    previous = step.to;
  });
  return out;
}

// ------------------------------------------------------------------ the pack

// Walk schema nodes only: field maps may use any key, and const values are data.
function walkRefs(schema, types, where) {
  if (!isObject(schema)) fail(`${where}: a schema must be an object`);
  if (has(schema, "ref")) {
    if (!has(types, schema.ref)) fail(`${where}: unknown type ${schema.ref}`);
    return;
  }
  if (has(schema, "anyOf")) { schema.anyOf.forEach((option) => walkRefs(option, types, where)); return; }
  if (has(schema, "const") || has(schema, "enum")) return;
  if (schema.type === "object") {
    for (const fieldMap of ["required", "optional"]) {
      Object.values(schema[fieldMap] ?? {}).forEach((child) => walkRefs(child, types, where));
    }
    if (isObject(schema.additional)) walkRefs(schema.additional, types, where);
    if (has(schema, "additionalKeys")) walkRefs(schema.additionalKeys, types, where);
  } else if (schema.type === "array") {
    if (has(schema, "prefixItems")) schema.prefixItems.forEach((item) => walkRefs(item, types, where));
    else walkRefs(schema.items, types, where);
  } else if (!["string", "integer", "boolean", "null"].includes(schema.type)) {
    fail(`${where}: unknown schema type ${schema.type}`);
  }
}

function listJson(directory, root) {
  const found = [];
  for (const entry of readdirSync(directory)) {
    const full = join(directory, entry);
    if (statSync(full).isDirectory()) found.push(...listJson(full, root));
    else if (entry.endsWith(".json")) found.push(relativePath(root, full).split(sep).join("/"));
  }
  return found.sort();
}

function validate(pack, printDigest) {
  const contract = loadJson(join(pack, "contract.json"), "contract.json");
  if (!isObject(contract)) fail("contract.json: expected an object");
  for (const key of ["contract_id", "version", "status", "pack_files"]) {
    if (!has(contract, key)) fail(`contract.json: missing ${key}`);
  }
  if (contract.status !== "frozen") fail("contract.json: status must be frozen");
  const files = contract.pack_files;
  if (!Array.isArray(files) || !files.every((item) => typeof item === "string")) fail("pack_files: expected a list of paths");
  const sorted = [...files].sort((a, b) => (Buffer.compare(Buffer.from(a), Buffer.from(b))));
  if (sorted.join("\n") !== files.join("\n") || new Set(files).size !== files.length) fail("pack_files must be sorted and unique");
  for (const file of files) {
    if (!safeRelative(file)) fail(`unsafe pack path ${file}`);
    const full = join(pack, ...file.split("/"));
    if (!existsSync(full) || !statSync(full).isFile()) fail(`missing pack file ${file}`);
  }
  for (const needed of ["README.md", "contract.json"]) {
    if (!files.includes(needed)) fail(`pack_files must declare ${needed}`);
  }
  const digest = packDigest(pack, files);
  if (printDigest) return digest;
  const pin = readFileSync(join(pack, "PINNED-SHA256"), "utf8").trim();
  if (pin !== digest) fail(`digest ${digest} does not match PINNED-SHA256 ${pin}`);

  const types = contract.types ?? {};
  const messages = contract.messages ?? {};
  const machines = contract.state_machines ?? {};
  const rules = contract.invariants ?? [];
  const fixtureRelations = contract.fixture_relations ?? [];
  const directions = contract.directions ?? {};
  for (const [name, schema] of Object.entries(types)) walkRefs(schema, types, `type ${name}`);
  for (const [name, message] of Object.entries(messages)) {
    if (!has(directions, message.direction)) fail(`message ${name}: unknown direction ${message.direction}`);
    walkRefs(message.schema, types, `message ${name}`);
  }
  for (const [name, machine] of Object.entries(machines)) {
    const states = new Set(machine.states);
    if (!machine.initial.every((s) => states.has(s)) || !machine.terminal.every((s) => states.has(s))) {
      fail(`machine ${name}: unknown initial or terminal state`);
    }
    for (const [source, target] of machine.transitions) {
      if (!states.has(source) || !states.has(target)) fail(`machine ${name}: transition names an unknown state`);
      if (machine.terminal.includes(source)) fail(`machine ${name}: transition out of terminal state ${source}`);
    }
  }
  for (const rule of rules) {
    if (!has(messages, rule.message)) fail(`invariant ${rule.id}: unknown message`);
    if (rule.op === "count_priority") {
      if (!Array.isArray(rule.priority) || !rule.priority.length ||
          rule.priority.some((name) => typeof name !== "string" || !name) ||
          new Set(rule.priority).size !== rule.priority.length ||
          typeof rule.ignored !== "string" || !rule.ignored || rule.priority.includes(rule.ignored) ||
          !rule.priority.includes(rule.empty)) {
        fail(`invariant ${rule.id}: invalid count_priority configuration`);
      }
    }
  }

  const declared = new Set();
  const positives = new Set();
  const invariantRejects = new Set();
  const transitionRejects = new Set();
  const counts = { accept: 0, reject: 0 };
  const fixtureEntries = contract.fixtures ?? [];
  const fixtureBodies = new Map(fixtureEntries.map(entry => [entry.file, loadJson(join(pack, ...entry.file.split("/")), entry.file)]));
  const relationViolations = new Map();
  for (const relation of fixtureRelations) {
    if (relation.op !== "projected_subset") fail(`fixture relation ${relation.id}: unknown op ${relation.op}`);
    const sourceBody = fixtureBodies.get(relation.source.file);
    const targetBody = fixtureBodies.get(relation.target.file);
    if (sourceBody === undefined || targetBody === undefined) fail(`fixture relation ${relation.id}: unknown fixture`);
    const source = lookup(sourceBody, relation.source.path);
    const target = lookup(targetBody, relation.target.path);
    let violated = !Array.isArray(source) || !Array.isArray(target);
    if (!violated) {
      const projected = source.map(item => lookup(item, relation.source.element)).filter(value => value !== MISSING);
      violated = projected.some(value => !target.some(candidate => same(candidate, value)));
    }
    if (violated) {
      const found = relationViolations.get(relation.target.file) ?? [];
      found.push(["invariant", relation.id]);
      relationViolations.set(relation.target.file, found);
    }
  }
  for (const entry of fixtureEntries) {
    const file = entry.file;
    if (!files.includes(file)) fail(`fixture ${file} is not in pack_files`);
    if (declared.has(file)) fail(`fixture ${file} declared twice`);
    declared.add(file);
    if (!has(counts, entry.expect)) fail(`fixture ${file}: expect must be accept or reject`);
    if (entry.expect === "reject" && !CATEGORIES.has(entry.violation)) fail(`fixture ${file}: reject needs a known violation category`);
    if (entry.expect === "accept" && has(entry, "violation")) fail(`fixture ${file}: accept fixtures name no violation`);
    const body = fixtureBodies.get(file);
    let found = [...(relationViolations.get(file) ?? [])];
    if (has(entry, "message")) {
      const message = messages[entry.message];
      if (!message) fail(`fixture ${file}: unknown message ${entry.message}`);
      check(message.schema, body, "$", types, found);
      forbidden(body, new Set(directions[message.direction].forbidden_fields ?? []), "$", found);
      invariants(rules, entry.message, body, found);
      if (entry.expect === "accept") positives.add(entry.message);
    } else if (has(entry, "machine")) {
      const machine = machines[entry.machine];
      if (!machine) fail(`fixture ${file}: unknown machine ${entry.machine}`);
      if (!isObject(body) || Object.keys(body).join(",") !== "steps") fail(`fixture ${file}: a sequence fixture is an object with steps only`);
      found = machineViolations(machine, body.steps);
      if (entry.expect === "accept") positives.add(`machine:${entry.machine}`);
    } else {
      fail(`fixture ${file}: names neither a message nor a machine`);
    }
    if (entry.expect === "accept" && found.length > 0) {
      fail(`fixture ${file}: expected accept, found ${JSON.stringify([...new Set(found.map(([c, p]) => `${c}@${p}`))])}`);
    }
    if (entry.expect === "reject") {
      if (found.length === 0) fail(`fixture ${file}: expected reject (${entry.violation}), found none`);
      const categories = new Set(found.map(([category]) => category));
      if (!categories.has(entry.violation)) fail(`fixture ${file}: expected ${entry.violation}, found ${[...categories].sort()}`);
      found.filter(([category]) => category === "invariant").forEach(([, id]) => invariantRejects.add(id));
      if (found.some(([category]) => category === "transition") && has(entry, "machine")) transitionRejects.add(entry.machine);
    }
    counts[entry.expect] += 1;
  }
  for (const file of files) {
    if (file.startsWith("fixtures/") && !declared.has(file)) fail(`${file} is in pack_files but no fixture entry uses it`);
  }
  const fixturesDir = join(pack, "fixtures");
  if (existsSync(fixturesDir)) {
    for (const file of listJson(fixturesDir, pack)) if (!declared.has(file)) fail(`${file} exists but is not declared`);
  }
  for (const name of Object.keys(messages)) if (!positives.has(name)) fail(`message ${name} has no accepted fixture or document`);
  for (const name of Object.keys(machines)) if (!positives.has(`machine:${name}`)) fail(`machine ${name} has no accepted sequence`);
  if (contract.require_reject_per_invariant) {
    for (const rule of rules) if (!invariantRejects.has(rule.id)) fail(`invariant ${rule.id} has no reject fixture`);
  }
  if (contract.require_illegal_transition_per_machine) {
    for (const name of Object.keys(machines)) if (!transitionRejects.has(name)) fail(`machine ${name} has no illegal-transition reject fixture`);
  }
  return `OK ${contract.contract_id}/${contract.version} sha256=${digest} messages=${Object.keys(messages).length} ` +
    `machines=${Object.keys(machines).length} accept=${counts.accept} reject=${counts.reject}`;
}

const args = process.argv.slice(2);
const printDigest = args.includes("--print-digest");
const packs = args.filter((item) => item !== "--print-digest");
if (packs.length === 0) {
  console.error("usage: node spec/_tools/contract_pack.mjs [--print-digest] <pack-dir> ...");
  process.exit(2);
}
let status = 0;
for (const pack of packs) {
  try { console.log(validate(pack, printDigest)); }
  catch (error) {
    console.error(`FAIL ${pack}: ${error instanceof PackError ? error.message : error}`);
    status = 1;
  }
}
process.exit(status);
