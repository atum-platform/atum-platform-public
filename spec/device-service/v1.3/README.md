# Device service 1.3

Additive native SSH registry. Legacy 1.2 messages and fixture bytes are preserved.

See docs/operations/native-mac-ssh-route.md for authentication, revocation and provisioning.
Public keys are canonical OpenSSH ed25519 blobs, 51 decoded bytes, with both SSH string lengths and type checked.
Publication agentId must equal the executor enrollment agent. Hosts are a single lowercase DNS label under .mac.atumplatform.com. Enrollment and route visibility require terminal scope. Duplicate keys within an owner return conflict/key_conflict.
A native route is omitted unless device and SSH enrollment are active and their epochs match.
