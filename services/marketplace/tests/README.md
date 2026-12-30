# Company-hire integration tests

These Vitest proofs run from the repository root using
`services/marketplace/vitest.company-hire.config.mts` or
`services/marketplace/vitest.company-hire-assembly.config.mts` with a disposable
`ATUM_STORE_TEST_DSN`. The full assembly uses the existing opt-in
`ATUM_NATIVE_COMPANY_HIRE_ASSEMBLY=1 scripts/test-generic-pgtap-native.sh` harness.

Keep these tests outside `packages/api`: Medusa compiles that package's entire
TypeScript tree, whereas these proofs use Vitest/ESM and the assembly intentionally
imports real Shell routes. Shell must not enter the Marketplace backend build.
