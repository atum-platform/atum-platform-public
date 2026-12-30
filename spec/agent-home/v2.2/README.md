# `atum.agent-home/2.2`

This minimal additive amendment keeps the portable-home boundary exact: browser profiles, cookies and browser sessions remain excluded from every portable checkpoint.

Retained browser sessions live in the separate encrypted store. Their restore, expiry, revocation, per-site removal tombstones and erase semantics are governed by atum.cloud-execution/2.1. Restoring that separate store never makes browser profiles part of an agent-home checkpoint.

Account restore emits browser session state exactly once as browser.restore.record. The cloud restore.record carries no browser session state for 2.1 consumers.

Every 2.1 fixture remains byte-identical.
