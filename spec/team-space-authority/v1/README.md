# Team Space authority, Wave 1

See [Wave 2 discovery, scheduling and moderation](wave2.md) for wire 1.13.

Use the Shell base URL with a native **domain** bearer in `Authorization: Bearer <token>`. The configured iOS domain client or combined-grant client can use these routes. Authenticate to Synapse separately with a Matrix-capable bearer for room operations and notification rules. Shell rejects cookies and derives the actor from the introspected issuer and subject. Clients send identifiers from the relevant company's directory, never a caller principal, payer, or Matrix room binding.

In the tables, routes are relative to `/api/matrix/v1`. `C` is `/companies/{companyId}` and `H` is `C/channels/{channelId}`. A request UUID identifies one mutation and its exact input. Fetch current generations before starting a new mutation after a conflict. Retrying an already submitted mutation uses the same request UUID and unchanged body. Read responses are private and uncached.

## Company and invitations

| Operation | Request | Success |
| --- | --- | --- |
| Discover companies | `GET /companies`, no body, wire `1.1` | Caller-scoped workspace list |
| Read company | `GET C`, no body, wire `1.1` | Company snapshot for its member |
| Create company | `POST /companies`, wire `1.1`, `{requestId, displayName}` | Created workspace snapshot |
| Members | `GET C/administration?collection=members&limit=…&cursor=…`, wire `1.8` | Viewer-filtered `items` and `nextCursor`; omit cursor for first page |
| Change role | `POST C/role-change`, wire `1.3`, `{requestId, memberRef, role, expectedAuthorityGeneration}` | Updated role and authority generation |
| Transfer ownership | `POST C/ownership/transfer`, wire `1.3`, `{requestId, targetMemberRef, expectedAuthorityGeneration}` | New and prior owner refs and authority generation |
| Remove from company | `POST C/remove-member`, wire `1.1`, `{requestId, memberRef}` | Membership snapshot; revocation may await a Matrix witness |
| Leave company | `POST C/leave`, wire `1.11`, `{requestId}` | Leave receipt; explicit transfer protects the owner of a company with other members |
| Invite an existing account | `POST C/invitations`, wire `1.10`, `{requestId, memberMatrixUser, role}` | Pending invitation; `memberHandle` is the versioned alternative |
| Pending invitations for me | `GET /company-invitations`, wire `1.6`, no body | Viewer-scoped invitation directory |
| Accept, decline, cancel | `POST C/invitations/{invitationId}/{accept,decline,cancel}`, wire `1.10`, `{requestId, action}` | Updated invitation receipt; exact acceptance replays, a second request for the same terminal attempt conflicts |
| Resend | `POST C/invitations/{invitationId}/resend`, wire `1.10`, `{requestId}` | Replacement attempt and ID |
| Add a known principal directly | `POST C/member-add`, wire `1.12`, see [Direct Add](../../company-direct-add/v1/README.md) | Subject to company membership-add policy |
| Invite by email | `POST C/email-invitations`, wire `1.9`, `{requestId, email, locale}` | Private accepted receipt with invitation ID and mail status |
| Email delivery status | `GET C/email-invitations/{invitationId}`, wire `1.9`, `Atum-Company-Invites: 2` | Mail status for the authorized actor |
| Claim email invitations | `POST /email-invitations/claim`, wire `1.9`, `{requestId}` | Eligible verified-email outcomes for the caller |
| Mint a link | `POST C/invite-links`, wire `1.2`, `{requestId, role:"member", expiresInSeconds?, maxUses?}` | Link metadata plus a token only when issued |
| List or revoke links | `GET C/invite-links` or `POST C/invite-links/{linkId}/revoke` with `{requestId}`, wire `1.2` | Link summaries or revocation receipt |
| Preview or redeem a link | `POST /invite-links/preview` with `{token}` or `POST /invite-links/redeem` with `{requestId, token}`, wire `1.2` | Company preview or atomic join receipt |

Use `Atum-Company-Wire` to select a wire above. The exact envelopes and fixture vectors are in [workspace 1.1](../../company-workspace/v1.1/README.md), [links 1.2](../../company-workspace/v1.2/README.md), [administration 1.3](../../company-workspace/v1.3/README.md), [paging 1.8](../../company-workspace/v1.8/README.md), [email 1.9](../../company-workspace/v1.9/README.md), [principal invitations 1.10](../../company-workspace/v1.10/README.md) and [leave 1.11](../../company-workspace/v1.11/README.md).

Multiple admins can coexist. The workspace has one human billing owner. That owner can start a provider checkout and read any company checkout order. An active admin can poll an order they started while it is creating or pending, including orders started before Wave 1 or before an ownership transfer. The admin's wallet still reports `canTopUp: false`. Admins can read the wallet and price catalog and make voluntary Protons contributions. The organization remains the ledger payee, and each order retains its original purchaser. See [company wallet 2](../../company-funding/v2/README.md) and [voluntary contributions 2.1](../../company-funding/v2.1/README.md).

Expired, revoked or exhausted links use the closed unavailable response. Accepted invitations and redeemed links do not grant fresh authority after removal. Email delivery is distinct from command acceptance. Email claim requires verified MAS email facts.

## Channel admission and lifecycle

Use wire `1.4` for mutations. For reads, use `1.8` when paging the three collections below. The server responds with the exact [channel admission](../../company-workspace/v1.4/README.md) and [paging](../../company-workspace/v1.8/README.md) envelopes.

| Operation | Request | Success |
| --- | --- | --- |
| Browse & discover | `GET C/channels/browse` | Public channel summaries; no room IDs for unadmitted viewers |
| List admitted | `GET C/channels` | Viewer-admitted channel directory |
| Read one | `GET H` | Snapshot including current admission and provisioned room state, with the publication warning header below |
| Roster | `GET H/members` | Viewer-filtered channel membership records |
| Create | `POST C/channels`, `{requestId, operation:"create", displayName, visibility, topic?, purpose?}` | Channel ID, initial self-admission and channel generation |
| Join | `POST H/join`, `{requestId, operation:"join", expectedChannelGeneration}` | New public admission |
| Leave | `POST H/leave`, `{requestId, operation:"leave", expectedChannelGeneration, expectedAdmissionGeneration}` | Admission enters revocation |
| Invite | `POST H/invite`, `{requestId, operation:"invite", expectedChannelGeneration, memberRef}` | Pending private-channel invitation |
| Accept private invitation | `POST H/accept`, `{requestId, operation:"accept", expectedChannelGeneration, expectedAdmissionGeneration}` | Active private-channel admission |
| Decline or cancel | `POST H/decline` or `H/cancel`, `{requestId, operation, expectedChannelGeneration, invitationId}` | Terminal channel invitation receipt |
| Remove | `POST H/remove`, `{requestId, operation:"remove", expectedChannelGeneration, memberRef, expectedAdmissionGeneration}` | Target admission enters revocation |
| Edit settings | `POST H/update-metadata`, `{requestId, operation:"update_metadata", expectedChannelGeneration, displayName?, topic?, purpose?}` | Updated channel generation |
| Archive or restore | `POST H/archive` or `H/restore`, `{requestId, operation, expectedChannelGeneration}` | Archive becomes read-only once reconciled, restore reopens posting once reconciled |
| Change visibility | `POST H/set-visibility`, `{requestId, visibility, expectedChannelGeneration}` | Wave 1 privacy receipt below |

The optional direct channel member-add profile applies only to channel create and `POST H/members`. It uses `Atum-Company-Channel-Command: 1.1`; see [the existing direct-add contract](../../company-channel-command/v1.1/README.md) if using this profile.

Declining a private invitation requires the caller's exact, unexpired pending invitation. Without it, the operation returns 404 `channel_unavailable`, including on retry after the invitation has ended. A retry of a successful join or accept returns 404 `channel_unavailable` once that admission ends, even if the caller later rejoins under a new admission. Use the current channel snapshot after rejoining.

### Visibility conversion

`POST H/set-visibility` accepts only those three keys. `visibility` is `public` or `private`. `expectedChannelGeneration` is a positive safe integer. The response is:

```json
{
  "schemaVersion": 1,
  "channelId": "18000000-0000-4000-8000-000000000009",
  "visibility": "private",
  "channelGeneration": 8,
  "metadataRevision": 3,
  "replayed": false
}
```

The caller needs active channel admission. The channel creator or a company owner/admin may make it private. Only an admitted company owner/admin may make it public. The operation preserves admissions, file references and the Matrix room. The existing Matrix room policy in both modes is `m.room.join_rules: invite`, `m.room.history_visibility: shared`, and guests forbidden. Company-public self-join goes through Shell admission. A same-visibility request returns a receipt at the current generation. The protected `#general` and the configured onboarding channel (`onboarding_role='random'`) stay public because new company members are automatically enrolled.

The `GET H` response carries `Atum-Channel-Publish-Exposes-Prior-History: true`. Before submitting a private-to-public conversion, warn that company members who join after publication can read earlier messages, including messages sent while the channel was private. The header is a capability flag, and the snapshot supplies the current visibility.

| Refusal | Response |
| --- | --- |
| Invalid body, generation shape or wire | 400 `matrix_400` |
| Missing or invalid native bearer | 401 `matrix_401` |
| Admitted user lacks operation authority | 403 `matrix_403` |
| Channel unavailable to the authenticated viewer | 404 `matrix_404` with `channel_unavailable` |
| Stale generation, archived channel, duplicate public name, protected default | 409 with `admission_generation_conflict`, `channel_archived`, `channel_name_conflict`, or `default_channel_protected` |
| Reused request UUID with changed input | 409 `matrix_409` |
| Feature or provider unavailable | 503 `matrix_503` |

Other versioned operations use their pinned error contracts. A refusal with a typed reason carries it in `details.reason`; clients should handle the HTTP status even if a reason is absent.

## Direct messages and notifications

- `GET/POST C/conversations`, `GET C/conversations/{conversationId}` and `POST …/hidden` use [workspace 1.5](../../company-workspace/v1.5/README.md). A DM has two people and a new group DM has three to **eight** participants including its initiator. An oversized new room returns 409 `participant_limit`. Existing larger rooms still resolve. The pinned Mattermost application uses [`ChannelGroupMaxUsers`](https://github.com/mattermost/mattermost/blob/a956d5dacd8c4b5ae929adb5792e721726267308/server/public/model/channel.go#L38).
- For notifications use [Matrix's persisted push rules](https://spec.matrix.org/v1.19/client-server-api/#push-rules). Read `GET /_matrix/client/v3/pushrules/`. In global scope, write the existing room-specific rule `PUT …/pushrules/global/room/{roomId}` with `{"actions":["notify"]}` for all, or `{"actions":[]}` for mentions. Mention overrides match ahead of the room rule and retain their native behavior. For mute, use an override rule keyed by the room ID with `event_match` on `room_id` and empty actions. Restore the intended mode before deleting its competing rule and treat missing rules on delete as already cleared.
- For account-wide manual DND use `PUT /_matrix/client/v3/pushrules/global/override/.m.rule.master/enabled` with `{"enabled":true}`; set it to false when ending DND. This setting applies to all devices for the Matrix account, including rooms outside Team Space. A custom status flag or local quiet hours is separate. No Shell preference table or shadow push service is required.
### Add a person to a group DM

Use `POST C/conversations/{conversationId}/convert` with wire `1.5`, `1.6` or
`1.8`. Show the action for an active, ready group DM when the Shell advertises
`Atum-Group-DM-Conversion: true` on its conversation responses. Explain that
the invited member will be able to read earlier messages and files after
joining. [Mattermost's conversion guide](https://github.com/mattermost/docs/blob/bd09d959514c34e72a33c24663b5946682b656ec/source/end-user-guide/collaborate/convert-group-messages.rst#L6)
describes the same history and invitation-only behavior.

Send exactly `{requestId, expectedConversationGeneration, displayName, memberRef}`.
Pass the generation from the source group and the new person's member reference
from the same company. The name is trimmed and 1–80 characters. The source must
have three to eight original participants whose company admissions and room
witness are current. An eight-person group becomes a nine-person private
channel. Company channel-creation policy also applies. The response contains:

```json
{
  "schemaVersion": 1,
  "channelId": "18000000-0000-4000-8000-000000000009",
  "roomId": "!original:example",
  "channelGeneration": 2,
  "replayed": false
}
```

The `channelId` equals the former conversation ID. The operation atomically
moves ownership of the existing Matrix room and its immutable creation witness
to the private channel, keeps the original participants admitted, retires the
old conversation target, and adds the new member using the existing private
channel direct-add authority. The recipient belongs to the Shell channel
immediately and joins the room after the manager issues the Matrix invite. Open the channel snapshot and
wait for readiness. Refresh both directories, reclassify the room using Shell
admission, and keep the existing room timeline and unread state. The Matrix
create event keeps its group DM type permanently. The manager-owned
`io.atum.company_channel_adoption` event marks the transition for consumers
that validate room state. UI classification still requires Shell authority.

The controller verifies the exact v11 origin and digest, records the adoption
marker, and reconciles channel state while preserving `invite` join rules,
`shared` history and forbidden guests. Old file references keep their original
conversation audience shape and resolve through current channel admission. Use
channel audiences for new uploads. For existing references keep the original
file generation when requesting status, preview or a new download grant.
Legacy `…/expand` continues to open a separate immutable set. Updated clients
use `…/convert` for group DM audience changes and avoid falling back to a fresh
room when conversion is unavailable.

Repeating the same request ID and payload returns its original receipt only
while the actor retains the original conversion admission. Leaving and rejoining
creates a new admission generation, so the old replay returns
`conversation_unavailable`. Clients can discover the channel through the
current channel directory.

Conversion takes its request advisory lock, then locks the workspace,
conversation and source room in that order. Controller acknowledgements take
the workspace before the conversation and room through the target plan. If
conversion wins, the old acknowledgement fails its plan fence. If an
acknowledgement wins, conversion rechecks the committed witness. An
acknowledgement that reaches company offboarding can upgrade a shared
workspace lock. If PostgreSQL aborts a competing acknowledgement with
`40P01`, the controller work loop fetches a fresh plan on the next pass.

Operators can query `atum_private.company_channel_adoption_failures` on the
database for adopted rooms waiting over five minutes for reconciliation. The
`adoption_reconciliation_stalled` reason leaves the ordinary controller retry
path available. A successful acknowledgement clears the stall.

| Refusal | Response |
| --- | --- |
| Invalid body or route | 400, or 404 for an unsupported wire |
| Nonparticipant, wrong company or already-converted source | 404 `conversation_unavailable` or a generic authority refusal |
| Target unavailable, already in the group or in another company | 404 `participant_unavailable` |
| Company restricts channel creation | 403 `channel_creation_restricted` |
| Stale generation, unreconciled source or an oversized source | 409 `participant_set_conflict`, `conversation_read_only`, or `participant_limit` |
| Feature inactive or dependency unavailable | 503 `matrix_503` |

### History after leave or removal

Shell and Drive enforce current admission as soon as the admission enters
revocation. This includes converted-room attachments that carry the original
audience. Synapse v1.161.0 allows a departed user through some authorization
paths with `allow_departed_users`. A ban blocks `/messages` in an invite-only
room, but direct event and context reads use event-time membership and can
still expose events from a period when that user was joined. Changing
`m.room.history_visibility` today leaves historical event-time checks intact.
[Synapse room authorization](https://github.com/element-hq/synapse/blob/v1.161.0/synapse/api/auth/base.py)
· [pagination](https://github.com/element-hq/synapse/blob/v1.161.0/synapse/handlers/pagination.py)
· [context](https://github.com/element-hq/synapse/blob/v1.161.0/synapse/handlers/room.py)
· [event visibility](https://github.com/element-hq/synapse/blob/v1.161.0/synapse/visibility.py).

When enabled, the local homeserver module adds a current Matrix join check
for native Team Space channels and marked group DM adoptions. This includes
company-public channels because their native rooms also require explicit admission. The
module enforces the cutoff when Matrix membership changes and preserves the
current user's membership-change event for sync. During the interval between
Shell revocation and the reconciled Matrix ban, a device can still read through
its existing Matrix join. Clients should remove the active timeline, search,
and preview entries when Shell authority ends. The server cannot revoke
messages or files previously downloaded by the user. Mattermost likewise
checks current private-channel permission when serving posts.
[Mattermost channel-read checks](https://github.com/mattermost/mattermost/blob/a956d5dacd8c4b5ae929adb5792e721726267308/server/channels/app/authorization.go#L511).

The homeserver module and the Shell conversion route default to off
independently. For a new runtime, set `ATUM_TEAM_SPACE_HISTORY_MODULE=true`
in the environment of `deploy/chat/prepare.py` to emit the module and
its Synapse configuration. An existing runtime needs the committed module
file on its module path and an entry for
`atum_team_space_history.AtumTeamSpaceHistory` with an empty config in its
Synapse `modules` list. Run `deploy/chat/history-module-smoke.sh` against the
pinned image to exercise old tokens against event, context, pagination,
relations, search, classic sync replay, sliding sync and legacy initial sync
after kick and ban. The smoke also checks ordinary room behavior and new-member
backfill in an adopted room. Verify the controller build contains the public
SDK changes and check the managed runtime and APNs behavior before activating
`ATUM_TEAM_SPACE_GROUP_DM_CONVERSION=true`.

Disabling `ATUM_TEAM_SPACE_GROUP_DM_CONVERSION` stops new adoptions. Keep
channel authority and the verified history module in place for already
converted rooms. Migration 0578 has no down migration because changing SQL
cannot retract history already exposed to a new member. The revocation
guarantee covers local client reads and guarded Drive references. Federation
is outside this guarantee, and Matrix media URLs have independent permissions.
