import { Readable } from "node:stream";
import type { DriveIngressConfig } from "./ingress.ts";
import {
  isPersonalNodeId,
  isSha1Checksum,
  isUuid,
  personalRootId,
  type CurrentObservation,
  type WriteKind,
} from "./drive-write-types.ts";

export interface SpaceQuotaInfo {
  eligible: boolean;
  state: "finite" | "unlimited" | "unknown";
  remainingBytes: number | null;
}

export type ParentListResult =
  | { status: "ok"; childNames: string[] }
  | { status: "stale_parent" }
  | { status: "listing_incomplete" }
  | { status: "unreachable" };

export type FolderCreateResult =
  | { status: "created"; proof: ParsedFolderProof | null }
  | { status: "conflict" }
  | { status: "stale_parent" }
  | { status: "quota_exceeded" }
  | { status: "missing_echo" }
  | { status: "ambiguous" };

export type TusSessionCreateResult =
  | { status: "created"; transferUrl: string }
  | { status: "conflict" }
  | { status: "stale_parent" }
  | { status: "quota_exceeded" }
  | { status: "unreachable" };

export type TusBindResult =
  | { status: "bound"; nodeId: string; providerSessionId: string; sessionDeadlineMs: number }
  | { status: "conflict" }
  | { status: "missing_echo" }
  | { status: "unreachable" };

export type TusHeadResult =
  | { status: "alive"; offset: number; length: number; expiresAt: string | null }
  | { status: "gone" }
  | { status: "unreachable" };

export type TusPatchResult =
  | { status: "ok"; offset: number }
  | { status: "offset_mismatch"; offset: number | null }
  | { status: "conflict" }
  | { status: "stale_parent" }
  | { status: "quota_exceeded" }
  | { status: "checksum_mismatch" }
  | { status: "session_gone" }
  | { status: "ambiguous" };

export interface ParsedFileProof {
  kind: "file";
  operationKey: string;
  parentIdAtCreation: string;
  checksum: string;
  size: number;
  publishedAt: string;
}

export interface ParsedFolderProof {
  kind: "folder";
  operationKey: string;
  parentIdAtCreation: string;
  createdAt: string;
}

export type ParsedProof = ParsedFileProof | ParsedFolderProof;

export type EvidenceReadResult =
  | {
      status: "found";
      inTrash: boolean;
      proof: ParsedProof | null;
      current: CurrentObservation;
      currentChecksum: string | null;
    }
  | { status: "processing" }
  | { status: "absent" }
  | { status: "unreachable" };

export interface DriveWriteProvider {
  readSpaceQuota(token: string, spaceId: string, signal?: AbortSignal): Promise<SpaceQuotaInfo>;
  verifyParentAndList(token: string, spaceId: string, parentId: string, signal?: AbortSignal): Promise<ParentListResult>;
  createFolder(
    token: string,
    parentId: string,
    leaf: string,
    operationKey: string,
    nodeId: string,
    deadlineEpochSec: number,
    signal?: AbortSignal,
  ): Promise<FolderCreateResult>;
  createTusSession(
    token: string,
    parentId: string,
    leaf: string,
    byteLength: number,
    checksum: string,
    signal?: AbortSignal,
  ): Promise<TusSessionCreateResult>;
  bindTusSession(
    token: string,
    spaceId: string,
    transferUrl: string,
    operationKey: string,
    deadlineEpochSec: number,
    signal?: AbortSignal,
  ): Promise<TusBindResult>;
  headTusSession(token: string, transferUrl: string, signal?: AbortSignal): Promise<TusHeadResult>;
  patchTusChunk(
    token: string,
    transferUrl: string,
    offset: number,
    body: Buffer | Readable,
    contentLength: number,
    completing: { operationKey: string; finalizeDeadlineEpochSec: number } | null,
    signal?: AbortSignal,
  ): Promise<TusPatchResult>;
  terminateTusSession(token: string, transferUrl: string, signal?: AbortSignal): Promise<boolean>;
  readNodeEvidence(
    token: string,
    spaceId: string,
    nodeId: string,
    kind: WriteKind,
    signal?: AbortSignal,
  ): Promise<EvidenceReadResult>;
}

const SAFE_SESSION_ID = /^[A-Za-z0-9._-]{1,256}$/;
const FILE_PROOF_RE =
  /^v1:([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}):([^:]+):([0-9a-f]{40}):([1-9][0-9]{0,15}):([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z)$/;
const FOLDER_PROOF_RE =
  /^v1:([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}):([^:]+):([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z)$/;

export function parseSeamEcho(headerValue: string | null): Map<string, string> | null {
  if (!headerValue || headerValue.length > 1024) return null;
  const parts = headerValue.split(";").map(p => p.trim()).filter(Boolean);
  const map = new Map<string, string>();
  for (const part of parts) {
    const eq = part.indexOf("=");
    if (eq <= 0) return null;
    const key = part.slice(0, eq).trim();
    const val = part.slice(eq + 1).trim();
    if (!key || !val || map.has(key)) return null;
    map.set(key, val);
  }
  if (map.get("v") !== "1") return null;
  return map;
}

export function parsePublicationProof(raw: string | null | undefined, kind: WriteKind): ParsedProof | null {
  if (typeof raw !== "string") return null;
  if (kind === "folder") {
    const m = FOLDER_PROOF_RE.exec(raw.trim());
    if (!m) return null;
    return { kind: "folder", operationKey: m[1]!, parentIdAtCreation: m[2]!, createdAt: m[3]! };
  }
  const m = FILE_PROOF_RE.exec(raw.trim());
  if (!m) return null;
  const size = Number(m[4]);
  if (!Number.isSafeInteger(size) || size < 1) return null;
  const checksum = `sha1 ${m[3]!}`;
  if (!isSha1Checksum(checksum)) return null;
  return {
    kind: "file",
    operationKey: m[1]!,
    parentIdAtCreation: m[2]!,
    checksum,
    size,
    publishedAt: m[5]!,
  };
}

function resolveTransferEndpoint(config: DriveIngressConfig, transferUrl: string): URL | null {
  try {
    const origin = new URL(config.openCloudTransferOrigin);
    const parsed = new URL(transferUrl, origin);
    if (parsed.origin !== origin.origin || parsed.username || parsed.password || parsed.hash) return null;
    return parsed;
  } catch {
    return null;
  }
}

function extractTransferPathAndQuery(config: DriveIngressConfig, locationHeader: string | null): string | null {
  if (!locationHeader) return null;
  try {
    const transferOrigin = new URL(config.openCloudTransferOrigin).origin;
    const cloudOrigin = new URL(config.openCloudOrigin).origin;
    const parsed = new URL(locationHeader, config.openCloudOrigin);
    if (parsed.username || parsed.password || parsed.hash) return null;
    if (parsed.origin !== transferOrigin && parsed.origin !== cloudOrigin) return null;
    if (!parsed.pathname.startsWith("/")) return null;
    return parsed.pathname + parsed.search;
  } catch {
    return null;
  }
}

export interface XmlElement {
  name: string;
  namespaceUri: string;
  localName: string;
  children: XmlElement[];
  text: string;
}

const NS_XML = "http://www.w3.org/XML/1998/namespace";
const NS_XMLNS = "http://www.w3.org/2000/xmlns/";
const NS_DAV = "DAV:";
const NS_OWNCLOUD = "http://owncloud.org/ns";
const NS_OPENCLOUD = "http://opencloud.eu/ns";
const NS_SABRE = "http://sabredav.org/ns";
const NS_ATUM = "https://atumplatform.com/ns";
const EVIDENCE_PROPFIND = `<d:propfind xmlns:d="DAV:"><d:allprop/><d:include><atum-create-proof xmlns="${NS_ATUM}"/></d:include></d:propfind>`;
const ALLOWED_ERROR_NAMESPACES = new Set([NS_DAV, NS_SABRE, NS_OWNCLOUD, NS_OPENCLOUD, NS_ATUM]);
const OC_VENDOR_NAMESPACES = new Set([NS_OWNCLOUD, NS_OPENCLOUD]);
const DAV_ALLOWED_PROPS = new Set(["getetag", "getcontentlength", "getlastmodified", "displayname"]);
const OC_ALLOWED_PROPS = new Set([
  "id",
  "fileid",
  "path",
  "size",
  "checksums",
  "checksum",
  "name",
  "parent-id",
  "space-root",
  "processing",
  "trashbin-original-filename",
]);
const ATUM_ALLOWED_PROPS = new Set(["atum-create-proof", "publication-proof", "space-root", "processing"]);

const XML_NAME_RE = /^[A-Za-z_][A-Za-z0-9._-]*(?::[A-Za-z_][A-Za-z0-9._-]*)?$/;
const XML_DECL_RE =
  /^<\?xml[ \t\r\n]+version[ \t\r\n]*=[ \t\r\n]*(?:"1\.0"|'1\.0')(?:[ \t\r\n]+encoding[ \t\r\n]*=[ \t\r\n]*(?:"[A-Za-z][A-Za-z0-9._-]*"|'[A-Za-z][A-Za-z0-9._-]*'))?(?:[ \t\r\n]+standalone[ \t\r\n]*=[ \t\r\n]*(?:"(?:yes|no)"|'(?:yes|no)'))?[ \t\r\n]*\?>/;
const PI_INNER_RE = /^([A-Za-z_][A-Za-z0-9._-]*)(?:$|[ \t\r\n][\s\S]*)$/;
const HTTP_STATUS_LINE_RE = /^HTTP\/\d\.\d (\d{3})(?: [\t\x20-\x7e\x80-\xff]*)?$/;
const MAX_XML_DEPTH = 64;
const MAX_XML_NODES = 100_000;

function isValidXml10Char(cp: number): boolean {
  return (
    cp === 0x9 ||
    cp === 0xa ||
    cp === 0xd ||
    (cp >= 0x20 && cp <= 0xd7ff) ||
    (cp >= 0xe000 && cp <= 0xfffd) ||
    (cp >= 0x10000 && cp <= 0x10ffff)
  );
}

function propKey(namespaceUri: string, localName: string): string {
  return `{${namespaceUri}}${localName}`;
}

function getProp(props: ReadonlyMap<string, string>, namespaces: readonly string[], localName: string): string | null {
  for (const ns of namespaces) {
    const val = props.get(propKey(ns, localName));
    if (val !== undefined) return val;
  }
  return null;
}

function decodeXmlEntities(raw: string): string | null {
  let out = "";
  let i = 0;
  while (i < raw.length) {
    const amp = raw.indexOf("&", i);
    if (amp === -1) {
      out += raw.slice(i);
      break;
    }
    out += raw.slice(i, amp);
    const semi = raw.indexOf(";", amp + 1);
    if (semi === -1 || semi - amp > 12) return null;
    const entity = raw.slice(amp + 1, semi);
    if (entity === "amp") out += "&";
    else if (entity === "lt") out += "<";
    else if (entity === "gt") out += ">";
    else if (entity === "quot") out += '"';
    else if (entity === "apos") out += "'";
    else if (entity.startsWith("#x")) {
      const hex = entity.slice(2);
      if (!/^[0-9a-fA-F]{1,6}$/.test(hex)) return null;
      const cp = parseInt(hex, 16);
      if (!isValidXml10Char(cp)) return null;
      out += String.fromCodePoint(cp);
    } else if (entity.startsWith("#")) {
      const dec = entity.slice(1);
      if (!/^[0-9]{1,7}$/.test(dec)) return null;
      const cp = parseInt(dec, 10);
      if (!isValidXml10Char(cp)) return null;
      out += String.fromCodePoint(cp);
    } else {
      return null;
    }
    i = semi + 1;
  }
  return out;
}

/**
 * Strict, zero-dependency XML 1.0 + Namespaces-in-XML element parser (fail-closed -> returns null on
 * illegal XML 1.0 chars / lone surrogates, invalid XMLDecl/PI syntax, malformed/unbalanced XML,
 * duplicate raw or namespace-resolved attributes, unbound prefixes, DOCTYPE/ENTITY declarations,
 * or multiple roots). Properly skips comments and valid PIs, keeps CDATA strictly as literal
 * character data, and resolves scoped namespace URIs down the element stack.
 */
export function parseXmlDocument(input: string): XmlElement | null {
  const startOffset = input.startsWith("\uFEFF") ? 1 : 0;
  let pos = startOffset;
  const len = input.length;

  // Reject any illegal XML 1.0 character or lone UTF-16 surrogate anywhere in the document.
  for (let idx = startOffset; idx < len; idx += 1) {
    const cu = input.charCodeAt(idx);
    if (cu >= 0xd800 && cu <= 0xdbff) {
      if (idx + 1 >= len) return null;
      const low = input.charCodeAt(idx + 1);
      if (low < 0xdc00 || low > 0xdfff) return null;
      idx += 1;
      continue;
    }
    if (cu >= 0xdc00 && cu <= 0xdfff) return null;
    if (!isValidXml10Char(cu)) return null;
  }

  // XML declaration (`<?xml ...?>`) is allowed ONLY at offset 0 (immediately after optional BOM).
  if (input.startsWith("<?", pos)) {
    const end = input.indexOf("?>", pos + 2);
    if (end === -1) return null;
    const inner = input.slice(pos + 2, end);
    const piMatch = PI_INNER_RE.exec(inner);
    if (!piMatch) return null;
    if (piMatch[1]!.toLowerCase() === "xml") {
      const declMatch = XML_DECL_RE.exec(input.slice(pos, end + 2));
      if (!declMatch || declMatch[0].length !== end + 2 - pos) return null;
    }
    pos = end + 2;
  }

  const consumePi = (): boolean => {
    const end = input.indexOf("?>", pos + 2);
    if (end === -1) return false;
    const inner = input.slice(pos + 2, end);
    const piMatch = PI_INNER_RE.exec(inner);
    if (!piMatch || piMatch[1]!.toLowerCase() === "xml") return false;
    pos = end + 2;
    return true;
  };

  let root: XmlElement | null = null;
  const stack: XmlElement[] = [];
  const baseScope = new Map<string, string>([
    ["xml", NS_XML],
    ["xmlns", NS_XMLNS],
  ]);
  const nsStack: Array<Map<string, string>> = [baseScope];
  let nodeCount = 0;

  const isWs = (ch: string): boolean => ch === " " || ch === "\t" || ch === "\n" || ch === "\r";
  const skipWs = (): boolean => {
    const start = pos;
    while (pos < len && isWs(input[pos]!)) pos += 1;
    return pos > start;
  };
  const readName = (): string | null => {
    const start = pos;
    while (pos < len) {
      const ch = input[pos]!;
      if (isWs(ch) || ch === "/" || ch === ">" || ch === "=" || ch === "<") break;
      pos += 1;
    }
    const name = input.slice(start, pos);
    return XML_NAME_RE.test(name) ? name : null;
  };
  const splitQName = (qname: string): { prefix: string | null; local: string } => {
    const colon = qname.indexOf(":");
    if (colon === -1) return { prefix: null, local: qname };
    return { prefix: qname.slice(0, colon), local: qname.slice(colon + 1) };
  };

  while (pos < len) {
    if (stack.length === 0) {
      skipWs();
      if (pos >= len) break;
      if (input[pos] !== "<") return null;
      if (input.startsWith("<!--", pos)) {
        const end = input.indexOf("-->", pos + 4);
        if (end === -1 || input.slice(pos + 4, end).includes("--")) return null;
        pos = end + 3;
        continue;
      }
      if (input.startsWith("<?", pos)) {
        if (!consumePi()) return null;
        continue;
      }
      if (input.startsWith("<!", pos)) return null; // Reject DOCTYPE / ENTITY / root-level CDATA
      if (root !== null) return null; // Only one root element allowed
    } else if (input[pos] !== "<") {
      const nextTag = input.indexOf("<", pos);
      const rawText = nextTag === -1 ? input.slice(pos) : input.slice(pos, nextTag);
      if (nextTag === -1) return null; // Unclosed element at EOF
      if (rawText.includes("]]>")) return null;
      const decoded = decodeXmlEntities(rawText);
      if (decoded === null) return null;
      stack[stack.length - 1]!.text += decoded;
      pos = nextTag;
      continue;
    }

    // At '<'
    if (input.startsWith("<!--", pos)) {
      const end = input.indexOf("-->", pos + 4);
      if (end === -1 || input.slice(pos + 4, end).includes("--")) return null;
      pos = end + 3;
      continue;
    }
    if (input.startsWith("<![CDATA[", pos)) {
      if (stack.length === 0) return null;
      const end = input.indexOf("]]>", pos + 9);
      if (end === -1) return null;
      stack[stack.length - 1]!.text += input.slice(pos + 9, end);
      pos = end + 3;
      continue;
    }
    if (input.startsWith("<?", pos)) {
      if (!consumePi()) return null;
      continue;
    }
    if (input.startsWith("<!", pos)) return null;

    if (input.startsWith("</", pos)) {
      pos += 2;
      const closeName = readName();
      if (!closeName) return null;
      skipWs();
      if (pos >= len || input[pos] !== ">") return null;
      pos += 1;
      const top = stack.pop();
      nsStack.pop();
      if (!top || top.name !== closeName) return null;
      continue;
    }

    // Opening or self-closing tag
    pos += 1;
    const tagName = readName();
    if (!tagName) return null;

    const rawAttrs: Array<{ name: string; value: string }> = [];
    const seenRawAttrNames = new Set<string>();
    let selfClosing = false;
    while (pos < len) {
      const hadWs = skipWs();
      if (pos >= len) return null;
      if (input.startsWith("/>", pos)) {
        selfClosing = true;
        pos += 2;
        break;
      }
      if (input[pos] === ">") {
        pos += 1;
        break;
      }
      // XML 1.0 requires whitespace before every attribute name.
      if (!hadWs) return null;
      const attrName = readName();
      if (!attrName) return null;
      // Reject duplicate raw attribute names.
      if (seenRawAttrNames.has(attrName)) return null;
      seenRawAttrNames.add(attrName);
      skipWs();
      if (pos >= len || input[pos] !== "=") return null;
      pos += 1;
      skipWs();
      if (pos >= len) return null;
      const quote = input[pos]!;
      if (quote !== '"' && quote !== "'") return null;
      pos += 1;
      const endQuote = input.indexOf(quote, pos);
      if (endQuote === -1) return null;
      const rawAttrVal = input.slice(pos, endQuote);
      if (rawAttrVal.includes("<")) return null;
      const decodedVal = decodeXmlEntities(rawAttrVal);
      if (decodedVal === null) return null;
      rawAttrs.push({ name: attrName, value: decodedVal });
      pos = endQuote + 1;
    }

    // Build scoped namespace bindings for this element.
    const scope = new Map(nsStack[nsStack.length - 1]!);
    for (const attr of rawAttrs) {
      if (attr.name === "xmlns") {
        if (attr.value === NS_XML || attr.value === NS_XMLNS) return null;
        scope.set("", attr.value);
      } else if (attr.name.startsWith("xmlns:")) {
        const prefix = attr.name.slice(6);
        if (!prefix || prefix === "xmlns") return null;
        if (prefix === "xml" && attr.value !== NS_XML) return null;
        if (prefix !== "xml" && (attr.value === "" || attr.value === NS_XML || attr.value === NS_XMLNS)) return null;
        scope.set(prefix, attr.value);
      }
    }

    // Resolve all non-xmlns attributes and reject duplicate expanded `{namespaceUri}localName` names.
    const seenExpandedAttrs = new Set<string>();
    for (const attr of rawAttrs) {
      if (attr.name === "xmlns" || attr.name.startsWith("xmlns:")) continue;
      const { prefix, local } = splitQName(attr.name);
      let attrNs = "";
      if (prefix !== null) {
        const bound = scope.get(prefix);
        if (bound === undefined) return null; // Unbound attribute prefix!
        attrNs = bound;
      }
      const expanded = `{${attrNs}}${local}`;
      if (seenExpandedAttrs.has(expanded)) return null;
      seenExpandedAttrs.add(expanded);
    }

    // Resolve element's own namespace URI and localName.
    const { prefix: tagPrefix, local: tagLocal } = splitQName(tagName);
    let tagNs: string;
    if (tagPrefix !== null) {
      if (tagPrefix === "xmlns") return null;
      const bound = scope.get(tagPrefix);
      if (bound === undefined) return null; // Unbound element prefix!
      tagNs = bound;
    } else {
      tagNs = scope.get("") ?? "";
    }

    nodeCount += 1;
    if (nodeCount > MAX_XML_NODES) return null;
    const elem: XmlElement = {
      name: tagName,
      namespaceUri: tagNs,
      localName: tagLocal,
      children: [],
      text: "",
    };
    if (stack.length === 0) {
      root = elem;
    } else {
      stack[stack.length - 1]!.children.push(elem);
    }
    if (!selfClosing) {
      if (stack.length >= MAX_XML_DEPTH) return null;
      stack.push(elem);
      nsStack.push(scope);
    }
  }

  return stack.length === 0 ? root : null;
}

function directChildNs(el: XmlElement, namespaceUri: string, localName: string): XmlElement | undefined {
  return el.children.find(c => c.namespaceUri === namespaceUri && c.localName === localName);
}

function directChildrenNs(el: XmlElement, namespaceUri: string, localName: string): XmlElement[] {
  return el.children.filter(c => c.namespaceUri === namespaceUri && c.localName === localName);
}

interface ParsedDavResponse {
  has425Status: boolean;
  hasValid200Propstat: boolean;
  isCollection: boolean;
  inTrash: boolean;
  props: Map<string, string>;
}

function parseMultistatus(xml: string): ParsedDavResponse[] | null {
  const root = parseXmlDocument(xml);
  if (!root || root.namespaceUri !== NS_DAV || root.localName !== "multistatus") return null;
  const responses: ParsedDavResponse[] = [];
  for (const resEl of directChildrenNs(root, NS_DAV, "response")) {
    let has425Status = false;
    let hasValid200Propstat = false;
    let isCollection = false;
    let inTrash = false;
    const props = new Map<string, string>();
    for (const ps of directChildrenNs(resEl, NS_DAV, "propstat")) {
      const statusEl = directChildNs(ps, NS_DAV, "status");
      if (!statusEl) continue;
      const statusMatch = HTTP_STATUS_LINE_RE.exec(statusEl.text.trim());
      if (!statusMatch) continue;
      const statusCode = Number(statusMatch[1]);
      if (statusCode === 425) {
        has425Status = true;
        continue;
      }
      if (statusCode !== 200) continue;
      const propEl = directChildNs(ps, NS_DAV, "prop");
      if (!propEl) continue;
      hasValid200Propstat = true;
      for (const child of propEl.children) {
        if (child.namespaceUri === NS_DAV && child.localName === "resourcetype") {
          if (directChildNs(child, NS_DAV, "collection")) isCollection = true;
        } else {
          if (OC_VENDOR_NAMESPACES.has(child.namespaceUri) && child.localName.startsWith("trashbin")) {
            inTrash = true;
          }
          if (child.children.length === 0) {
            const allowed =
              (child.namespaceUri === NS_DAV && DAV_ALLOWED_PROPS.has(child.localName)) ||
              (OC_VENDOR_NAMESPACES.has(child.namespaceUri) && OC_ALLOWED_PROPS.has(child.localName)) ||
              (child.namespaceUri === NS_ATUM && ATUM_ALLOWED_PROPS.has(child.localName));
            if (!allowed) continue;
            const key = propKey(child.namespaceUri, child.localName);
            if (!props.has(key)) props.set(key, child.text);
          }
        }
      }
    }
    responses.push({ has425Status, hasValid200Propstat, isCollection, inTrash, props });
  }
  return responses;
}

function parseIntHeader(value: string | null): number | null {
  if (value === null || !/^(?:0|[1-9][0-9]{0,15})$/.test(value)) return null;
  const n = Number(value);
  return Number.isSafeInteger(n) ? n : null;
}

function extractStructuredErrorCode(res: Response, bodyText: string): string | null {
  const headerCode = res.headers.get("x-atum-error")?.trim();
  if (headerCode) return headerCode.toLowerCase();

  const trimmed = bodyText.trim();
  if (trimmed.startsWith("{")) {
    try {
      const parsed = JSON.parse(trimmed) as { code?: unknown; error?: { code?: unknown } | unknown };
      if (typeof parsed.code === "string" && parsed.code.trim()) return parsed.code.trim().toLowerCase();
      if (parsed.error && typeof parsed.error === "object" && !Array.isArray(parsed.error)) {
        const nested = (parsed.error as { code?: unknown }).code;
        if (typeof nested === "string" && nested.trim()) return nested.trim().toLowerCase();
      }
    } catch {
      return null;
    }
    return null;
  }

  // P1-4: Parse real XML element tree with exact namespace resolution.
  // Require root <error> in exact `DAV:` namespace and structured error children in exact
  // DAV / Sabre / OwnCloud / OpenCloud / Atum namespaces (never foreign or empty namespaces!).
  const root = parseXmlDocument(bodyText);
  if (!root || root.namespaceUri !== NS_DAV || root.localName !== "error") return null;
  for (const child of root.children) {
    if (!ALLOWED_ERROR_NAMESPACES.has(child.namespaceUri)) continue;
    if (child.localName === "error-code" && child.children.length === 0) {
      const code = child.text.trim().toLowerCase();
      if (code) return code;
    }
    if (child.localName === "item-already-exists" || child.localName === "already-exists") {
      return "already_exists";
    }
    if (child.localName === "offset-mismatch") {
      return "offset_mismatch";
    }
    if (child.localName === "checksum-mismatch") {
      return "checksum_mismatch";
    }
  }
  return null;
}

export function classify409Error(res: Response, bodyText: string): "offset_mismatch" | "conflict" | "ambiguous" {
  const code = extractStructuredErrorCode(res, bodyText);
  if (code === "offset_mismatch" || code === "err_offset_mismatch") return "offset_mismatch";
  if (code === "already_exists" || code === "item_already_exists" || code === "namealreadyexists") return "conflict";
  return "ambiguous";
}

function classifyChecksumError(res: Response, bodyText: string): "checksum_mismatch" | "ambiguous" {
  if (res.status === 460) return "checksum_mismatch";
  const code = extractStructuredErrorCode(res, bodyText);
  if (code === "checksum_mismatch" || code === "err_checksum_mismatch") return "checksum_mismatch";
  return "ambiguous";
}

const MAX_XML_BYTES = 2 * 1024 * 1024;
async function readBoundedText(response: Response, limit = MAX_XML_BYTES): Promise<string | null> {
  const buf = new Uint8Array(await response.arrayBuffer());
  if (buf.byteLength > limit) return null;
  return new TextDecoder("utf-8").decode(buf);
}

/**
 * Default OpenCloud HTTP provider implementation for `atum.drive-write/1`.
 * Adds `X-Atum-Create` seam headers strictly on its own upstream calls without
 * modifying `ingress.ts`'s `FORWARDED` allow-list.
 */
export function openCloudDriveWriteProvider(
  config: DriveIngressConfig,
  fetchImpl: typeof fetch = fetch,
  now: () => number = Date.now,
): DriveWriteProvider {
  const authHeaders = (token: string, extra: Record<string, string> = {}): Headers => {
    const headers = new Headers(extra);
    headers.set("authorization", `Bearer ${token}`);
    headers.set("accept-encoding", "identity");
    return headers;
  };

  return {
    async readSpaceQuota(token, spaceId, signal) {
      try {
        const url = new URL(`/graph/v1.0/drives/${encodeURIComponent(spaceId)}`, config.openCloudOrigin);
        const res = await fetchImpl(url, {
          method: "GET",
          headers: authHeaders(token, { accept: "application/json" }),
          redirect: "error",
          signal: signal ?? AbortSignal.timeout(5000),
        });
        if (!res.ok) return { eligible: false, state: "unknown", remainingBytes: null };
        const text = await readBoundedText(res, 65536);
        if (!text) return { eligible: false, state: "unknown", remainingBytes: null };
        const data = JSON.parse(text) as {
          driveType?: string;
          quota?: { remaining?: number; total?: number; state?: string };
        };
        if (data.driveType && data.driveType !== "personal") {
          return { eligible: false, state: "unknown", remainingBytes: null };
        }
        const total = data.quota?.total;
        const remaining = data.quota?.remaining;
        if (total === 0 || data.quota?.state === "unlimited") {
          return { eligible: true, state: "unlimited", remainingBytes: null };
        }
        if (typeof remaining === "number" && Number.isSafeInteger(remaining) && remaining >= 0) {
          return { eligible: true, state: "finite", remainingBytes: remaining };
        }
        return { eligible: true, state: "unknown", remainingBytes: null };
      } catch {
        return { eligible: false, state: "unknown", remainingBytes: null };
      }
    },

    async verifyParentAndList(token, spaceId, parentId, signal) {
      try {
        const metaUrl = new URL(`/dav/meta/${encodeURIComponent(parentId)}`, config.openCloudOrigin);
        const metaRes = await fetchImpl(metaUrl, {
          method: "PROPFIND",
          body: EVIDENCE_PROPFIND,
          headers: authHeaders(token, { depth: "0", "content-type": "application/xml" }),
          redirect: "error",
          signal: signal ?? AbortSignal.timeout(10000),
        });
        if (metaRes.status === 404 || metaRes.status === 410 || metaRes.status === 403) {
          return { status: "stale_parent" };
        }
        if (metaRes.status !== 207) return { status: "unreachable" };
        const metaXml = await readBoundedText(metaRes, 65536);
        if (!metaXml) return { status: "unreachable" };
        const metaResponses = parseMultistatus(metaXml);
        if (!metaResponses || metaResponses.length === 0 || !metaResponses[0]!.hasValid200Propstat) return { status: "stale_parent" };
        const parentMeta = metaResponses[0]!;
        const actualId =
          getProp(parentMeta.props, [NS_OWNCLOUD, NS_OPENCLOUD], "id") ??
          getProp(parentMeta.props, [NS_OWNCLOUD, NS_OPENCLOUD], "fileid");
        const isCollection = parentMeta.isCollection;
        const inTrash = parentMeta.inTrash || metaRes.headers.get("x-atum-in-trash") === "1";
        const rootId = personalRootId(spaceId);
        const rawPath = getProp(parentMeta.props, [NS_OWNCLOUD, NS_OPENCLOUD], "path");
        const isExplicitRoot =
          rootId !== null &&
          parentId === rootId &&
          actualId === rootId &&
          (getProp(parentMeta.props, [NS_OWNCLOUD, NS_OPENCLOUD, NS_ATUM], "space-root") === "true" ||
            metaRes.headers.get("x-atum-space-root") === "1" ||
            rawPath === "/" ||
            rawPath === "");

        let pathValid = false;
        if (rawPath !== null) {
          const normalized = rawPath.trim();
          const segments = normalized.split("/").filter(Boolean);
          const hasBadSegment = segments.some(seg => seg === "." || seg === ".." || seg.startsWith("."));
          if (!hasBadSegment) {
            // Non-root parent MUST present a non-empty explicit path; root may be "/" or "".
            pathValid = segments.length > 0 || isExplicitRoot;
          }
        } else if (isExplicitRoot) {
          pathValid = true;
        }

        if (!actualId || actualId !== parentId || !isPersonalNodeId(spaceId, actualId) || !isCollection || inTrash || !pathValid) {
          return { status: "stale_parent" };
        }

        const listUrl = new URL(`/dav/spaces/${encodeURIComponent(parentId)}`, config.openCloudOrigin);
        const listRes = await fetchImpl(listUrl, {
          method: "PROPFIND",
          headers: authHeaders(token, { depth: "1", "content-type": "application/xml" }),
          redirect: "error",
          signal: signal ?? AbortSignal.timeout(15000),
        });
        if (listRes.status === 404 || listRes.status === 410) return { status: "stale_parent" };
        if (listRes.status !== 207) return { status: "unreachable" };
        if (listRes.headers.get("x-atum-listing-truncated") === "1") return { status: "listing_incomplete" };
        const listXml = await readBoundedText(listRes, MAX_XML_BYTES);
        if (listXml === null) return { status: "listing_incomplete" };

        // P1-6: Parse real <multistatus> element tree; require at least the parent's own
        // parsed <response> entry matching parentId (ignoring comments/CDATA).
        const listResponses = parseMultistatus(listXml);
        if (!listResponses || listResponses.length === 0 || !listResponses[0]!.hasValid200Propstat) return { status: "listing_incomplete" };
        const parentEntryId =
          getProp(listResponses[0]!.props, [NS_OWNCLOUD, NS_OPENCLOUD], "id") ??
          getProp(listResponses[0]!.props, [NS_OWNCLOUD, NS_OPENCLOUD], "fileid");
        if (parentEntryId !== parentId) return { status: "listing_incomplete" };

        const childNames: string[] = [];
        for (let i = 1; i < listResponses.length; i += 1) {
          const entry = listResponses[i]!;
          const name =
            getProp(entry.props, [NS_OWNCLOUD, NS_OPENCLOUD], "name") ??
            getProp(entry.props, [NS_DAV], "displayname");
          if (name) childNames.push(name);
        }
        return { status: "ok", childNames };
      } catch {
        return { status: "unreachable" };
      }
    },

    async createFolder(token, parentId, leaf, operationKey, nodeId, deadlineEpochSec, signal) {
      try {
        const url = new URL(`/dav/spaces/${encodeURIComponent(parentId)}/${encodeURIComponent(leaf)}`, config.openCloudOrigin);
        const res = await fetchImpl(url, {
          method: "MKCOL",
          headers: authHeaders(token, {
            "x-atum-create": `v=1; op=${operationKey}; node=${nodeId}; deadline=${deadlineEpochSec}`,
          }),
          redirect: "error",
          signal: signal ?? AbortSignal.timeout(15000),
        });
        if (res.status >= 200 && res.status < 300) {
          const echo = parseSeamEcho(res.headers.get("x-atum-create-bound"));
          if (!echo || echo.get("op") !== operationKey || echo.get("node") !== nodeId) {
            return { status: "missing_echo" };
          }
          // P1-5: NEVER synthesize createdAt from ingress clock; accept ONLY a verified provider creation proof
          // (otherwise caller must fetch the proof via native by-ID lookup before committing).
          const inlineProof = parsePublicationProof(res.headers.get("x-atum-create-proof"), "folder");
          return { status: "created", proof: inlineProof?.kind === "folder" ? inlineProof : null };
        }
        if (res.status === 405 || res.status === 409) return { status: "conflict" };
        if (res.status === 412 || res.status === 404) return { status: "stale_parent" };
        if (res.status === 507) return { status: "quota_exceeded" };
        return { status: "ambiguous" };
      } catch {
        return { status: "ambiguous" };
      }
    },

    async createTusSession(token, parentId, leaf, byteLength, checksum, signal) {
      try {
        const url = new URL(`/dav/spaces/${encodeURIComponent(parentId)}/`, config.openCloudOrigin);
        const metadata = [
          `filename ${Buffer.from(leaf, "utf8").toString("base64")}`,
          `checksum ${Buffer.from(checksum, "utf8").toString("base64")}`,
        ].join(",");
        const res = await fetchImpl(url, {
          method: "POST",
          headers: authHeaders(token, {
            "tus-resumable": "1.0.0",
            "upload-length": String(byteLength),
            "upload-metadata": metadata,
          }),
          redirect: "error",
          signal: signal ?? AbortSignal.timeout(15000),
        });
        if (res.status === 201) {
          const transferUrl = extractTransferPathAndQuery(config, res.headers.get("location"));
          if (!transferUrl) return { status: "unreachable" };
          return { status: "created", transferUrl };
        }
        if (res.status === 409 || res.status === 405) return { status: "conflict" };
        if (res.status === 412 || res.status === 404) return { status: "stale_parent" };
        if (res.status === 507) return { status: "quota_exceeded" };
        return { status: "unreachable" };
      } catch {
        return { status: "unreachable" };
      }
    },

    async bindTusSession(token, spaceId, transferUrl, operationKey, deadlineEpochSec, signal) {
      const endpoint = resolveTransferEndpoint(config, transferUrl);
      if (!endpoint) return { status: "unreachable" };
      try {
        const res = await fetchImpl(endpoint, {
          method: "HEAD",
          headers: authHeaders(token, {
            "tus-resumable": "1.0.0",
            "x-atum-create": `v=1; op=${operationKey}; deadline=${deadlineEpochSec}`,
          }),
          redirect: "error",
          signal: signal ?? AbortSignal.timeout(10000),
        });
        if (res.status === 412) return { status: "conflict" };
        if (res.status >= 200 && res.status < 300) {
          const echo = parseSeamEcho(res.headers.get("x-atum-create-bound"));
          const nodeId = res.headers.get("oc-fileid");
          const sessionId = echo?.get("session");
          if (
            !echo ||
            echo.get("op") !== operationKey ||
            !sessionId ||
            !SAFE_SESSION_ID.test(sessionId) ||
            !isPersonalNodeId(spaceId, nodeId)
          ) {
            return { status: "missing_echo" };
          }
          const expiresHeader = res.headers.get("upload-expires");
          const parsedExp = expiresHeader ? Date.parse(expiresHeader) : NaN;
          const sessionDeadlineMs = Number.isFinite(parsedExp) ? parsedExp : now() + 24 * 3_600_000;
          return { status: "bound", nodeId, providerSessionId: sessionId, sessionDeadlineMs };
        }
        return { status: "unreachable" };
      } catch {
        return { status: "unreachable" };
      }
    },

    async headTusSession(token, transferUrl, signal) {
      const endpoint = resolveTransferEndpoint(config, transferUrl);
      if (!endpoint) return { status: "unreachable" };
      try {
        const res = await fetchImpl(endpoint, {
          method: "HEAD",
          headers: authHeaders(token, { "tus-resumable": "1.0.0" }),
          redirect: "error",
          signal: signal ?? AbortSignal.timeout(10000),
        });
        if (res.status === 404 || res.status === 410) return { status: "gone" };
        if (res.status >= 200 && res.status < 300) {
          const offset = parseIntHeader(res.headers.get("upload-offset"));
          const length = parseIntHeader(res.headers.get("upload-length"));
          if (offset === null || length === null) return { status: "unreachable" };
          const expiresHeader = res.headers.get("upload-expires");
          const parsedExp = expiresHeader ? Date.parse(expiresHeader) : NaN;
          return {
            status: "alive",
            offset,
            length,
            expiresAt: Number.isFinite(parsedExp) ? new Date(parsedExp).toISOString() : null,
          };
        }
        return { status: "unreachable" };
      } catch {
        return { status: "unreachable" };
      }
    },

    async patchTusChunk(token, transferUrl, offset, body, contentLength, completing, signal) {
      const endpoint = resolveTransferEndpoint(config, transferUrl);
      if (!endpoint) return { status: "ambiguous" };
      try {
        const extra: Record<string, string> = {
          "tus-resumable": "1.0.0",
          "upload-offset": String(offset),
          "content-type": "application/offset+octet-stream",
          "content-length": String(contentLength),
        };
        if (completing) {
          extra["x-atum-create"] = `v=1; op=${completing.operationKey}; deadline=${completing.finalizeDeadlineEpochSec}`;
        }
        const fetchBody = Buffer.isBuffer(body) ? new Uint8Array(body) : (Readable.toWeb(body) as ReadableStream<Uint8Array>);
        const res = await fetchImpl(endpoint, {
          method: "PATCH",
          headers: authHeaders(token, extra),
          body: fetchBody,
          redirect: "error",
          signal,
          ...(!Buffer.isBuffer(body) ? { duplex: "half" } : {}),
        } as RequestInit & { duplex?: "half" });

        if (res.status === 204 || res.status === 200) {
          const newOffset = parseIntHeader(res.headers.get("upload-offset"));
          if (newOffset === null) return { status: "ambiguous" };
          return { status: "ok", offset: newOffset };
        }
        if (res.status === 409) {
          const text = (await readBoundedText(res, 16384)) ?? "";
          const kind = classify409Error(res, text);
          if (kind === "offset_mismatch") {
            return { status: "offset_mismatch", offset: parseIntHeader(res.headers.get("upload-offset")) };
          }
          if (kind === "conflict") return { status: "conflict" };
          // §4.6 / P1-4: never infer refusal from bare 409 status or arbitrary message text.
          return { status: "ambiguous" };
        }
        if (res.status === 412) return { status: "stale_parent" };
        if (res.status === 507) return { status: "quota_exceeded" };
        if (res.status === 460 || res.status === 400 || res.status === 422) {
          const text = (await readBoundedText(res, 16384)) ?? "";
          return { status: classifyChecksumError(res, text) };
        }
        if (res.status === 404 || res.status === 410) return { status: "session_gone" };
        return { status: "ambiguous" };
      } catch {
        return { status: "ambiguous" };
      }
    },

    async terminateTusSession(token, transferUrl, signal) {
      const endpoint = resolveTransferEndpoint(config, transferUrl);
      if (!endpoint) return false;
      try {
        const res = await fetchImpl(endpoint, {
          method: "DELETE",
          headers: authHeaders(token, { "tus-resumable": "1.0.0" }),
          redirect: "error",
          signal: signal ?? AbortSignal.timeout(10000),
        });
        return (res.status >= 200 && res.status < 300) || res.status === 404 || res.status === 410;
      } catch {
        return false;
      }
    },

    async readNodeEvidence(token, spaceId, nodeId, kind, signal) {
      const trashKey = extractOpaqueNodeId(spaceId, nodeId);
      const probe = async (inTrash: boolean): Promise<EvidenceReadResult> => {
        const path = inTrash
          ? `/dav/spaces/trash-bin/${encodeURIComponent(spaceId)}/${encodeURIComponent(trashKey)}`
          : `/dav/meta/${encodeURIComponent(nodeId)}`;
        try {
          const url = new URL(path, config.openCloudOrigin);
          const res = await fetchImpl(url, {
            method: "PROPFIND",
            body: EVIDENCE_PROPFIND,
            headers: authHeaders(token, { depth: "0", "content-type": "application/xml" }),
            redirect: "error",
            signal: signal ?? AbortSignal.timeout(10000),
          });
          if (res.status === 425) return { status: "processing" };
          if (res.status === 404 || res.status === 410) return { status: "absent" };
          if (res.status !== 207) return { status: "unreachable" };
          const xml = await readBoundedText(res, 65536);
          if (!xml) return { status: "unreachable" };
          const parsedResponses = parseMultistatus(xml);
          if (!parsedResponses || parsedResponses.length === 0) return { status: "unreachable" };
          const item = parsedResponses[0]!;
          if (item.has425Status || getProp(item.props, [NS_OWNCLOUD, NS_OPENCLOUD, NS_ATUM], "processing") === "true") {
            return { status: "processing" };
          }
          // P1-6: Never report `present: true` from a <d:response> lacking a valid 200 DAV:propstat + DAV:prop!
          if (!item.hasValid200Propstat) return { status: "unreachable" };
          const rawProof =
            res.headers.get("x-atum-create-proof") ??
            getProp(item.props, [NS_ATUM], "atum-create-proof") ??
            getProp(item.props, [NS_ATUM], "publication-proof");
          const proof = parsePublicationProof(rawProof, kind);
          const name =
            getProp(item.props, [NS_OWNCLOUD, NS_OPENCLOUD], "name") ??
            getProp(item.props, [NS_OWNCLOUD, NS_OPENCLOUD], "trashbin-original-filename") ??
            getProp(item.props, [NS_DAV], "displayname") ??
            "";
          const parentId =
            getProp(item.props, [NS_OWNCLOUD, NS_OPENCLOUD], "parent-id") ?? `${spaceId}!${spaceId.split("$")[1]}`;
          const etag = getProp(item.props, [NS_DAV], "getetag") ?? "";
          const sizeStr =
            getProp(item.props, [NS_OWNCLOUD, NS_OPENCLOUD], "size") ??
            getProp(item.props, [NS_DAV], "getcontentlength") ??
            "0";
          const size = parseIntHeader(sizeStr) ?? 0;
          const currentChecksumRaw =
            getProp(item.props, [NS_OWNCLOUD, NS_OPENCLOUD], "checksums") ??
            getProp(item.props, [NS_OWNCLOUD, NS_OPENCLOUD], "checksum");
          const currentChecksum = currentChecksumRaw && isSha1Checksum(currentChecksumRaw.toLowerCase())
            ? currentChecksumRaw.toLowerCase()
            : null;
          return {
            status: "found",
            inTrash,
            proof,
            current: {
              present: true,
              inTrash,
              name,
              parentId,
              etag,
              size,
              sameContentAsReceipt: null,
            },
            currentChecksum,
          };
        } catch {
          return { status: "unreachable" };
        }
      };

      const live = await probe(false);
      if (live.status !== "absent") return live;
      return probe(true);
    },
  };
}

/**
 * Native POSIX trashbin stores and looks up items by opaque node ID (`n.ID`),
 * whereas `/dav/meta/` uses the compound resource ID (`storageId$spaceId!opaqueId`).
 */
export function extractOpaqueNodeId(spaceId: string, nodeId: string): string {
  const prefix = `${spaceId}!`;
  if (nodeId.startsWith(prefix) && nodeId.length > prefix.length) {
    return nodeId.slice(prefix.length);
  }
  const bang = nodeId.lastIndexOf("!");
  if (bang >= 0 && bang + 1 < nodeId.length) {
    return nodeId.slice(bang + 1);
  }
  return nodeId;
}

export function isValidOpKeyHeader(value: unknown): value is string {
  return isUuid(value);
}
