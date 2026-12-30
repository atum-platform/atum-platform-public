# Scheduled jobs v1

This pack freezes N3's projection of owner-visible routines into the definition-bearing fields of Hermes v0.22.5 `cron/jobs.py`. The original routine schedule and timezone remain in the Atum extension, while the native schedule is ready for Hermes execution. Definition revisions are immutable and resolvable by ID, revision and digest.

The platform is still the only clock. Every projected job has `executionGeneration: 0` and `clockState: projection_only`; these routes cannot arm, claim or execute it. Existing routine CRUD, manual-run requests and occurrence claims are unchanged.

Protocol release: `@atum/protocol` 0.7.67.
