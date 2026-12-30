import { defineConfig } from 'vitest/config';
export default defineConfig({ test: { include: [
 'services/marketplace/tests/company-hire-assembly.integration.test.ts',
], testTimeout: 30000 } });
