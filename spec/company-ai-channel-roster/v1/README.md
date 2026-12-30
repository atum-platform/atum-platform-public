# Company AI channel roster / 1

POST `/api/matrix/v1/cloud/controller/company-ai/executors/{executorId}/channel-roster` uses the existing controller bearer and `x-atum-controller` credential. Body is the existing CompanyAIContextRequest: `{schemaVersion:1, taskId, leaseToken}`. Caller-provided company/channel/room/source selectors are forbidden.

Response: `{schemaVersion:1, companyId, channelId, members:[{userId, handle, kind, role}]}`. `handle` is nullable; `kind` is human or assistant. Human roles use company membership (owner is normalized); assistant roles use the native company_cos/project_reader service kinds. The server derives company/channel from the authenticated live dispatched task. `CompanyAIChannelRosterSchema` is the executable schema.

This is an additive read profile. Existing company-ai/v1 and v1.1 packs and all existing responses remain unchanged. Display names and actual joined status come from the controller's native Matrix membership read and are intersected with this admission roster before prompting. A failed read is unavailable, never an empty roster. No message bodies, email, phone, credential, principal UUID or unrelated-channel member data is returned.
