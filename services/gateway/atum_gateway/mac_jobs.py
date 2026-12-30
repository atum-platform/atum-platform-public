"""Mac occurrence transport: D1 P-256 signature, fresh MAS owner, durable replay.

Only the digest crosses the database boundary. Reuses cloud reservation/settlement.
"""
from __future__ import annotations

import base64
import hashlib
import json
import re
import time
import uuid
from dataclasses import dataclass, field
from typing import Any

from fastapi import HTTPException
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, utils


@dataclass
class MacHeaders:
    credential: str = field(repr=False)
    grant: str = field(repr=False)
    envelope: dict = field(repr=False)
    owner: str | None
    replay_admitted: bool = False


def deny():
    raise HTTPException(401, "atum_mac_job_unauthorized")


def decode(value: str) -> bytes:
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def mac_headers(request, api_key=None):
    raw = request.headers.get("x-atum-mac-job-signature")
    if raw is None:
        return None
    h = request.headers
    if any(h.get(k) is not None for k in ("cookie", "origin", "x-atum-principal", "x-atum-controller")):
        deny()
    auth = h.get("authorization", "")
    grant = h.get("x-atum-model-grant", "")
    if not auth.startswith("Bearer ") or not 1 <= len(auth[7:]) <= 16384 or not re.fullmatch(r"[A-Za-z0-9_-]{43}", grant):
        deny()
    if api_key is not None and api_key not in (auth, auth[7:]):
        deny()
    try:
        if len(raw) > 16384 or not re.fullmatch(r"[A-Za-z0-9_-]+", raw):
            deny()
        frame = json.loads(decode(raw))
        if set(frame) != {"meta", "home", "request"}:
            deny()
        if frame["request"] != {"method": "POST", "path": request.url.path,
                                "grantDigest": hashlib.sha256(grant.encode()).hexdigest()}:
            deny()
        if request.method != "POST" or request.url.query or request.url.path not in ("/chat/completions", "/v1/chat/completions"):
            deny()
        home = frame["home"]
        if set(home) != {"ownerUserId", "agentPrincipal", "homeId", "homeEpoch", "executorTerm", "leaseId", "leaseExpiresAtPlatform"}:
            deny()
        for name in ("homeEpoch", "executorTerm", "leaseExpiresAtPlatform"):
            if type(home[name]) is not int or not 0 <= home[name] <= 9007199254740991:
                deny()
        if not isinstance(home["ownerUserId"], str) or not re.fullmatch(r"@[!-9;-~]+:[!-~]+", home["ownerUserId"]) or len(home["ownerUserId"]) > 1024:
            deny()
        for name in ("agentPrincipal", "homeId", "leaseId"):
            if str(uuid.UUID(home[name])) != home[name]:
                deny()
        meta = frame["meta"]
        if set(meta) != {"requestId", "commandId", "signer", "signerKeyId", "deviceServiceId", "sequence", "issuedAt", "expiresAt", "nonce", "signature"} or meta["signer"] != "mac_executor":
            deny()
        for name in ("requestId", "commandId", "deviceServiceId"):
            if str(uuid.UUID(meta[name])) != meta[name]:
                deny()
        for name in ("signerKeyId", "nonce"):
            if not re.fullmatch(r"[A-Za-z0-9_-]{43}", meta[name]):
                deny()
        if not re.fullmatch(r"[A-Za-z0-9_-]{86}", meta["signature"]) or meta["sequence"] < 1:
            deny()
        for name in ("sequence", "issuedAt", "expiresAt"):
            if type(meta[name]) is not int or not 0 <= meta[name] <= 9007199254740991:
                deny()
        if not meta["issuedAt"] <= time.time()*1000 < meta["expiresAt"] <= meta["issuedAt"]+7200000:
            deny()
        return MacHeaders(auth[7:], grant, frame, getattr(request.state, "atum_mac_job_owner", None))
    except (ValueError, TypeError, KeyError, AttributeError):
        deny()


async def check_grant(conn: Any, headers: MacHeaders):
    if not headers.owner:
        deny()
    f = headers.envelope
    m = f["meta"]
    async def query(sql, args):
        row = await (await conn.execute(sql, args)).fetchone()
        return row[0] if row else None
    context = await query("select atum.matrix_agent_job_gateway_context(%s::uuid,%s::uuid,%s::uuid,%s)",
                          (headers.owner, f["home"].get("agentPrincipal"), m["deviceServiceId"], m["signerKeyId"]))
    try:
        key = context["key"]
        if key["status"] != "active" or key["keyId"] != m["signerKeyId"] or key["deviceServiceId"] != m["deviceServiceId"]:
            deny()
        public = serialization.load_der_public_key(decode(key["publicKey"]))
        if not isinstance(public, ec.EllipticCurvePublicKey) or not isinstance(public.curve, ec.SECP256R1):
            deny()
        signature = decode(m["signature"])
        if len(signature) != 64:
            deny()
        unsigned = {**f, "meta": {k:v for k,v in m.items() if k != "signature"}}
        canonical = json.dumps(unsigned, sort_keys=True, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
        public.verify(utils.encode_dss_signature(int.from_bytes(signature[:32], "big"), int.from_bytes(signature[32:], "big")),
                      ("atum.agent-home/2.1\0MacJobModel\0"+canonical).encode(), ec.ECDSA(hashes.SHA256()))
    except HTTPException:
        raise
    except Exception:
        deny()
    assistant = context["assistantId"]
    replay = {k:m[k] for k in ("commandId", "sequence", "issuedAt", "expiresAt", "nonce")}
    if not headers.replay_admitted:
        accepted = await query("select atum.matrix_agent_job_replay_admit(%s::uuid,%s::uuid,%s::uuid,%s,true,%s::jsonb)",
                              (headers.owner, assistant, m["deviceServiceId"], m["signerKeyId"], json.dumps(replay)))
        if accepted != "accepted":
            raise HTTPException(409 if accepted == "replayed" else 401, "atum_mac_job_replay_denied")
    value = await query("select atum.matrix_agent_job_model_grant_check(%s::uuid,%s::uuid,%s::jsonb,%s,true)",
                       (headers.owner, assistant, json.dumps({"meta":m,"home":f["home"],"request":{"tokenDigest":f["request"]["grantDigest"]}}),m["signerKeyId"]))
    if isinstance(value, dict) and value.get("code") == "lease_lost":
        raise HTTPException(409, value)
    return value
