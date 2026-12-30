import { mkdirSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
const { z } = createRequire(new URL('../packages/protocol/package.json', import.meta.url))('zod');
import * as profile from '@atum/protocol/company-cos-profile';
const out = new URL('../spec/company-cos-profile/v1.1/mobile/', import.meta.url);
mkdirSync(out, { recursive: true });
for (const key of ['CompanyAIProfileViewSchema', 'CompanyPrivateCosProfileViewSchema',
 'CompanyAIProfileWriteRequestSchema', 'CompanyPrivateCosProfileWriteRequestSchema']) {
 const schema = z.toJSONSchema(profile[key], { io: 'input' });
 // Zod refinements are represented explicitly for portable mobile validators.
 if (key.endsWith('WriteRequestSchema')) schema.anyOf = (key.startsWith('CompanyAI')
  ? ['displayName', 'notes', 'avatarMxc'] : ['nameOverride', 'memberNotes']).map(k => ({ required: [k] }));
 writeFileSync(new URL(`${key}.json`, out), JSON.stringify(schema, null, 2) + '\n');
}
