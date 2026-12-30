# Work model effort capability, version 2

This capability composes with the published Work Route 1.5 Mac choice and 1.6
OpenCode Go contracts. It does not change their schema exports, fixtures, or
pins. OpenCode Go still has no effort field.

An owner opts into extended selection reads and writes with
`x-atum-work-selection-effort: 2`. Version 1 continues to read and write the
legacy Low, Medium and High values. A stored level outside those three is
omitted from an older client’s selection read or sync response. The trusted
host reads the complete stored selection so the relay can enforce it before
dispatch. Omitting effort in a selection write clears the explicit override.

A native device report opts into the extended catalog by supplying a model’s
`efforts` list and optional `defaultEffort`. If present, the default must appear
in that model’s reported list. An owner includes `"modelEfforts": true` in the
subscription read to receive that metadata. Legacy reads and the separate
Connections registry carry model identities only. Reports and reads retain
the existing owner and device authorization checks.
