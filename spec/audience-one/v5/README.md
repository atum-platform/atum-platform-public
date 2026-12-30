# Audience-of-1 v5 — approval surface

This sibling S1b artifact freezes three real approval channels without coupling copy churn to the v4
agent-session wire. Its `derives_from.sha256` is checked against v4's pin on disk.

All three validators execute 4 positive and 11 negative vectors. They independently recompute AP-3's
primary selector, validate real offset RFC 3339 timestamps, reject fractional JSON versions, and count
Vietnamese, English, and shared-copy evidence separately. Non-command text uses Unicode scalar-value
bounds; command and digest evidence remains exact UTF-8 bytes.

Local approval is canonical JSON from Hermes Python to the signed Swift helper. Both sides independently
compute SHA-256 over the exact UTF-8 command and compare it; process ancestry/code signing remains the
trust root and there is no server signature. Grant approval consumes v4's signed command/effect.
Ordinary proposal approval fails closed because the exact command does not exist until execution time.

The artifact changes no renderer. It freezes shared vi/en copy and structural primary-slot selection
for P1/P7 to consume later. No path, handle, `selection_ref`, or P3 §11.9 attachment authority is added.
