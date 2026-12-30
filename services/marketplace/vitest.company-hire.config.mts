import { defineConfig } from 'vitest/config';
export default defineConfig({ test: { globals: true, include: [
  'services/marketplace/tests/company-hire.integration.test.ts',
  'services/marketplace/packages/api/src/modules/atum-store/__tests__/service.unit.spec.ts',
  'services/marketplace/packages/api/src/modules/atum-store/__tests__/service-assertion.unit.spec.ts',
] } });
