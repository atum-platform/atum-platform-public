"""Read-only physical check that a departed person's OpenCloud home is gone from the volume.

The posix driver keeps a personal space at storage/users/users/<User.Id.OpaqueId> (see
space_usage.py). Graph answering 404 for the user and the space is not physical erasure:
storage-users can drop both and still fail to remove a non-empty home ("directory not empty").
This reads the volume and never deletes, renames or retries anything.

    verify_erasure.py [--wait SECONDS] DATA DEPARTING PEER
        CI D3: the named surviving peer home must remain a directory.
    verify_erasure.py --receipt [--wait SECONDS] DATA REQUEST GENERATION DEPARTING
        host-ops.sh verify-erasure, before the operator's Drive tombstone: at least one other
        personal home must remain a directory; prints one DRIVE_ERASURE_READBACK line holding
        counts and a scoped SHA-256 digest only (no raw ID).
"""

import hashlib
import json
import os
from pathlib import Path
import re
import sys
import time

# The operator's own userId check (scripts/account-deletion/drive.mjs): no dot, no slash.
SAFE_ID = re.compile(r"[A-Za-z0-9-]{1,255}")
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
MAX_WAIT = 30


def verify(data, departing, peer=None, *, wait=MAX_WAIT, clock=time.monotonic, sleep=time.sleep):
    """Return the number of surviving peer homes once DEPARTING is absent; raise otherwise."""
    if not isinstance(departing, str) or not SAFE_ID.fullmatch(departing):
        raise ValueError("D3 needs a safe pre-deletion storage ID")
    if peer is not None and (not isinstance(peer, str) or not SAFE_ID.fullmatch(peer) or peer == departing):
        raise ValueError("D3 needs two distinct pre-deletion storage IDs")
    if not 0 <= wait <= MAX_WAIT:
        raise ValueError("D3 wait out of range")
    root = Path(data) / "storage" / "users" / "users"
    # A restart can rediscover a retained root by its xattrs. Each subsequent
    # rename wraps the previous basename in another .oc-purge- prefix.
    purge = re.compile(r"(?:\.oc-purge-)+" + re.escape(departing) + "-")
    start = clock()
    while True:
        # Unlike the quota metrics walker, a missing or unreadable parent
        # must fail the proof. Even an empty home or symlink counts as present.
        with os.scandir(root) as entries:
            homes = {entry.name: entry.is_dir(follow_symlinks=False) for entry in entries}
        residue = any(name == departing or purge.match(name) for name in homes)
        # Only a real personal home (a safe ID, never a dot entry) proves the live volume.
        peers = sum(1 for name, is_dir in homes.items()
                    if is_dir and name != departing and SAFE_ID.fullmatch(name) and (peer is None or name == peer))
        if not peers:
            raise RuntimeError("D3 surviving peer home unavailable")
        elapsed = clock() - start
        if not residue:
            print(f"D3 personal home and purge directories absent after {elapsed:.3f}s")
            return peers
        if elapsed >= wait:
            raise RuntimeError(f"D3 personal home or purge residue still present after {wait}s")
        sleep(min(0.5, wait - elapsed))


def receipt(data, request, generation, departing, *, wait=MAX_WAIT, **timing):
    if not UUID.fullmatch(request) or not (generation == "initial" or UUID.fullmatch(generation)):
        raise ValueError("D3 receipt scope invalid")
    peers = verify(data, departing, wait=wait, **timing)
    canonical = f"atum.drive.erasure-readback/v1\n{request}\n{generation}\n{departing}"
    return {"schemaVersion": 1, "homeAbsent": True, "peerHomes": peers,
            "scopeDigest": hashlib.sha256(canonical.encode("utf-8")).hexdigest()}


if __name__ == "__main__":
    args = sys.argv[1:]
    scoped = args[:1] == ["--receipt"]
    if scoped:
        args = args[1:]
    wait = MAX_WAIT
    if args[:1] == ["--wait"]:
        if len(args) < 2 or not args[1].isdigit():
            sys.exit("expected --wait SECONDS")
        wait, args = int(args[1]), args[2:]
    if scoped:
        if len(args) != 4:
            sys.exit("usage: verify_erasure.py --receipt [--wait SECONDS] DATA REQUEST GENERATION DEPARTING")
        print("DRIVE_ERASURE_READBACK " + json.dumps(receipt(*args, wait=wait), separators=(",", ":")))
    else:
        if len(args) != 3:
            sys.exit("usage: verify_erasure.py [--wait SECONDS] DATA DEPARTING PEER")
        verify(*args, wait=wait)
