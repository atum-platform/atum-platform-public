# Company policy 1.1

Additive profile over the existing administration read and policy-update endpoints.
Send `Atum-Company-Wire: 1.3` and `Atum-Company-Policy: 1.1` on
GET `/api/matrix/v1/companies/{companyId}/administration` and
POST `/api/matrix/v1/companies/{companyId}/policy`.
Unknown profile values or incompatible wires fail with 400.

Policy contains `channelCreation` (`members` or `admins_only`, unchanged),
`publicChannelMembership` and `privateChannelMembership` (each `members` or
`admins`). Both membership settings default to `members` for new and existing
companies through NOT NULL DEFAULT columns in migration 0402. Reads return all
three fields. Updates require all three, the existing requestId and
expectedAuthorityGeneration. Owners/admins alone update. Generation conflicts,
request conflict/replay, service-only execution and administration audit remain
in force. Exact retries recheck current owner/admin authority.

The frozen company-workspace/1.3 shape remains unchanged without the profile.
Legacy channelCreation updates preserve both membership policies. New clients
must negotiate this profile to read or update them. No existing frozen pack is
modified. Schema version remains 4, matching the administration envelope.

## Direct additions

The existing company-channel-command/1.1 add request and response bytes remain
unchanged. This profile changes authorization through company policy, without
changing the direct admission, generation and Matrix reconciliation contracts.
For either visibility, a current channel member may add under `members`.
Under `admins`, a current channel member must also be the channel creator.
Current company owners/admins may add under either policy, including channels
they have not joined. Non-admins outside the channel are denied for either
visibility. Revoking/old-epoch membership never confers authority. Every added
person must remain an active company member. Removed company members cannot
replay. Tightened policy is checked on an add replay. Archive and generation
checks retain their existing ordering for fresh requests. Replay remains a
receipt and does not mutate membership again. Removal and legacy invitations
retain their existing separate authorization checks.

Desktop uses the direct add command for both public/private channels. Company
settings exposes the two membership selectors with members as recommended
default, and submits all policy fields using this profile.

Rollback consumers first, then apply 0402 down. It restores the creator/admin
command, drops the two policy columns, and preserves admissions and audit/request
history. Reapplying restores membership defaults, so save restricted policy values
before rollback and explicitly restore them after reapply if needed.
