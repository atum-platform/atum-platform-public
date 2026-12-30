# Device-local approval window — 2026-10-20

DR-3 implementation amendment: the Atum Mac device waits up to ten minutes for local owner approval. The frozen `packages/device-protocol` `approval_ms` value remains 60 seconds and its wire fixtures remain unchanged. Approval records are local device state and never cross the device-service protocol, so this local waiting policy changes no wire field or compatibility contract.

Standing grants remain scoped to the exact agent, capability and target. Legacy records without an agent identity are dropped rather than applied to another agent. Implementation and behavioral evidence: atum-app commit `1f76c9a422c919a7633a71ccd3d537a9e70e675f`, session log `2026-10-20-device-channel-just-works.md`. This amendment changes no real-device key or grant.
