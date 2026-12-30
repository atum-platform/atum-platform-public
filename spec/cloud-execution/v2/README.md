# `atum.cloud-execution/2`

This major freezes host behavior for one persistent cloud computer per agent. A stable computer ID
owns one encrypted sparse image and one sandboxed runtime while awake; provider, volume class and
runtime implementation are descriptive placement fields, not frozen constants. The runtime mounts
the working home read/write, refreshes capabilities without changing computer identity, and stops
after 15 idle minutes only when no turn, owner session, durable job or pending sync remains.

Attachment is exclusive twice: the platform must win the attachment-epoch CAS and the host must hold
the matching lock. The watchdog fences input, remounts read-only, terminates the runtime and releases
the host lock when the lease expires. Restart recovery advances runtime epochs, verifies the mount and
reconciles jobs; it never restores process memory or invents a successful outcome.

The official Debian installer records its Debian release and verified repository signature, accepts
only `main`, executes as guest-root in a staged environment
behind the approved egress proxy, records provenance and atomically activates a per-agent package
layer. Platform, provider, Matrix, Drive and connector credentials exist only in memory/tmpfs.
Retained browser sessions are the explicit exception: they may persist only on the computer's
encrypted logical disk and expire after at most 90 days without use. Agent or account deletion erases
the disk, every sealed generation and snapshot, package layers and retained-session store. Restore
excludes browser sessions and requires fresh sign-in. Chromium and its private display remain private.
