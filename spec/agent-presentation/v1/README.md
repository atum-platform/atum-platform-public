# `atum.agent-presentation/1`: optional title and generated assistant mark

This frozen provider contract separates identity presentation from an
assistant's photo and model instructions. The canonical assistant row owns:

- an optional title (1–80 Unicode scalars when present);
- one mark shape and colour from the closed vocabularies below;
- the existing principal-owned photo URL, which takes visual precedence over
  the mark but never replaces it.

Existing and newly created assistants receive a deterministic default mark from
their server ID. The snapshot publishes that default separately so a client can
offer Reset without reimplementing the generation algorithm. The shared
`identity_revision` is the compare-and-set fence for name, photo, title and mark.

## Route

```
GET /api/matrix/v1/agents/{assistantId}/presentation
PUT /api/matrix/v1/agents/{assistantId}/presentation
```

The MAS domain grant derives the owner. The path supplies the assistant record;
the write body contains only the expected identity revision, optional title and
mark. It never names an owner, principal, URL, storage path or credential.

An exact retry of an accepted write returns the current snapshot. A stale write
that differs returns HTTP 409. Invalid title/mark input returns HTTP 400. Unknown
fields and secret-shaped fields fail closed.

The pack describes source behavior only. It does not prove migration apply,
deployment or a live cross-device write.
