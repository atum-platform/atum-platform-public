# `atum.company-workspace/1.11`: funded-wallet leave refusal

Status: frozen additive leave-error contract. Base:
`atum.company-workspace/1.10` at `0b6fd0eb4ae72f8dcce51de66e90186f230a654f720f8c750d85a8c87beedfba`. Select it with
`Atum-Company-Wire: 1.11` on the leave route only.

## Refusal

When the authenticated person is the company's last active member and the
company wallet has any balance or open hold, leaving is refused with HTTP 409:

```json
{"error":"matrix_409","details":{"reason":"company_wallet_not_empty"}}
```

The code is terminal for that leave attempt. The client should keep the person
in the company and explain that the company wallet must be emptied first.

## Compatibility

Successful leave answers keep the 1.1 `schemaVersion: 2` body. The existing
named `last_admin` refusal and every plain Matrix error body are unchanged.
Frozen 1.1 clients are not widened: they still receive a plain `matrix_409` for
this new database refusal. No non-leave route selects 1.11.
