import { readFileSync } from 'node:fs';
import { CompanyAgentBindingSchema, CompanyAgentHomePointerSchema, CompanyNativeModelGrantSchema } from '@atum/protocol/company-agent';
const lines = readFileSync(process.argv[2], 'utf8').split('\n');
let count = 0;
let dispatchCount = 0;
for (const line of lines.filter(line => line.startsWith('NATIVE_DISPATCH_JSON '))) {
  const dispatch = JSON.parse(line.slice('NATIVE_DISPATCH_JSON '.length));
  CompanyAgentBindingSchema.parse(dispatch.binding);
  dispatchCount++;
  // The transport carries C2a restore metadata beside the frozen pointer fields.
  const pointer = dispatch.pointer;
  const manifest = pointer.manifest === null ? null : {
    key: pointer.manifest.key,
    sha256: pointer.manifest.sha256,
    committedAtMs: pointer.manifest.committedAtMs,
  };
  CompanyAgentHomePointerSchema.parse({ ...pointer, manifest });
}
for (const line of lines.filter(line => line.startsWith('NATIVE_GRANT_JSON '))) {
  CompanyNativeModelGrantSchema.parse(JSON.parse(line.slice('NATIVE_GRANT_JSON '.length)));
  count++;
}
if (count < 1 || dispatchCount < 1) throw Error('native grant seam executed no cases');
console.log(`COMPANY_AGENT_NATIVE_CONTRACT_OK cases=${count}`);
