#!/usr/bin/env node
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(fileURLToPath(import.meta.url));
const read = relative => JSON.parse(readFileSync(join(root, relative), "utf8"));
const requireInvariant = (condition, message) => { if (!condition) throw new Error(message); };
const contract = read("contract.json");
const unavailable = read("fixtures/lookup-unavailable.response.json");
const flow = read("fixtures/s5-social-flow.json");
const epochError = read("fixtures/account-epoch-mismatch.response.json");
const versionError = read("fixtures/unsupported-version.response.json");

requireInvariant(contract.contract_id === "atum.social" && contract.version === 1, "contract identity drifted");
requireInvariant(contract.profile === "s5.1-social-v1" && contract.status === "frozen", "fixture profile drifted");
requireInvariant(JSON.stringify(contract.pack_files) === JSON.stringify([...contract.pack_files].sort()), "pack files are not sorted");
requireInvariant(JSON.stringify(contract.fixtures) === JSON.stringify(contract.pack_files), "fixture manifest drifted");
requireInvariant(contract.identity.auth_subject_exposed === false, "auth subject exposure enabled");
requireInvariant(contract.identity.account_epoch_required_on_mutation_and_sync === true, "epoch fence removed");
requireInvariant(contract.scope_exclusions.includes("message_delivery") && contract.scope_exclusions.includes("attachments"), "scope broadened");

const neutral = contract.lookup.neutral_unavailable_projection;
requireInvariant(JSON.stringify(unavailable.projection) === JSON.stringify(neutral), "neutral unavailable bytes drifted");
requireInvariant(!("reason" in unavailable.projection), "unavailable response became an oracle");
for (const forbidden of contract.lookup.forbidden_fields) {
  requireInvariant(!JSON.stringify(unavailable).includes(`\"${forbidden}\"`), `forbidden lookup field ${forbidden}`);
}

const steps = new Map(flow.steps.map(step => [step.event, step]));
requireInvariant(flow.profile === contract.profile, "flow profile mismatch");
requireInvariant(steps.get("lookup").response.account_epoch === flow.accounts.alice_epoch
  && steps.get("lookup").response.projection.state === "none", "lookup envelope drifted");
requireInvariant(steps.get("request_ack").state === "outgoing_pending", "request sender state drifted");
requireInvariant(steps.get("request_ack").peer_state === "incoming_pending", "request peer state drifted");
requireInvariant(steps.get("accept_ack").state === "connected" && steps.get("accept_ack").can_message === true, "accept semantics drifted");
requireInvariant(steps.get("block_ack").can_message === false && steps.get("block_ack").history_retained === true, "block acknowledgement drifted");
requireInvariant(steps.get("unblock_ack").state === "none" && steps.get("unblock_ack").reconnected === false, "unblock reconnected the pair");
requireInvariant(steps.get("accept_ack").direct_thread_id === steps.get("block_ack").direct_thread_id
  && steps.get("block_ack").direct_thread_id === steps.get("unblock_ack").direct_thread_id, "direct thread identity drifted");
requireInvariant(JSON.stringify(steps.get("restart_sync").states_in_order)
  === JSON.stringify(["outgoing_pending", "connected", "blocked_by_me", "none"]), "restart projection drifted");
const decodedCursor = Buffer.from(steps.get("restart_sync").next_cursor, "base64url").toString("utf8");
requireInvariant(decodedCursor === `${flow.accounts.alice_epoch}:7`, "restart cursor is not epoch/final-change bound");
requireInvariant(epochError.error.code === contract.sync.epoch_mismatch_code, "epoch error drifted");
requireInvariant(versionError.error.details.minimum_supported === 1
  && versionError.error.details.maximum_supported === 1, "supported-version window drifted");

console.log(`SOCIAL_V1_OK profile=${contract.profile} fixtures=${contract.fixtures.length}`);
