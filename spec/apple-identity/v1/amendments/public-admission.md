# Proposed v1 amendment for Apple admission at public launch

Replace the registration policy paragraph in §3 with the following policy.
Every Apple newcomer gets an opaque `user-<32 hex>` localpart. The server
defaults to `roster` and requires the exact verified Apple-asserted email on
the private roster. The operator can select `public` with Apple enabled in
the public signup mode. In that mode, a verified Apple email, including a
Private Relay alias, is eligible without a roster entry. The provider disable,
in-flight authorization cutoff and closed-registration conditions still apply.
Leaving public signup mode or turning Apple off resets the saved admission
policy to `roster`.

Keep §4.2's provider-and-subject lookup for returning sign-in. Switching from
public to roster admission leaves existing Apple sign-in available. Apply
§4.3 with the implemented operator approval requirement. The member first
signs in with Google to the intended account in the same browser. The operator
verifies that account independently and approves the exact Apple authorization
and Google session. The member confirms within ten minutes of Google sign-in.
The Google sign-in must predate the Apple authorization and the approval is
single-use.

Keep §4.4's occupied-email stop. An Apple assertion with an already-used
address cannot link to the account that holds it. The member can return with
Google and follow §4.3. If two concurrent first registrations beat MAS's
database lookup for the same address, each receives its own user and link.

This proposal changes the registration-policy prose and clarifies the existing
linking procedure. The provider IDs, claims imports, discovery format and
revocation contracts retain the existing v1 wire format. The frozen v1
`pack_files` and digest remain pinned pending review of this amendment.
