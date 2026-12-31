# Atum Platform

Source-visible development and CI snapshot. See LICENSE and NOTICE for rights and exceptions.
External contributions are closed. Please do not submit patches.
Use Node 24 and pnpm 10.28.2. Run node scripts/prepare-apple-root.mjs to obtain the pinned public
trust anchor from Apple. Then run pnpm install --frozen-lockfile, pnpm --filter @atum/protocol... build,
pnpm typecheck, pnpm test and pnpm build in that order.

Use only disposable local databases. This tree contains synthetic project identifiers, synthetic
review holds, empty legacy production approvals and digest references to private promotion records.
Four external roster logos use neutral test pixels.
The free Hub listings in `catalog/store` are inputs to the Store publisher test.
After installing the Marketplace dependencies, run
`services/marketplace/scripts/prove-atum-store-postgres.sh --local` from the
repository root with Bun and PostgreSQL 17. It creates and removes a disposable
database and checks that publishing free listings creates no purchases or grants.
The OpenRouter fixtures contain only selected model facts. The fixture hash is sha256 and the
original response hash is sourceSha256. Full response verification stays in the private release checks.
The deployment scripts under deploy and the planner under ops are test dependencies, including a
pin-only host-ops fixture.
Never apply this snapshot to an existing database or use it as a release artifact.
Release verification, deployment and complete frozen pack checks remain private.
