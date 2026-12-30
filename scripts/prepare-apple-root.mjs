// Generate the same build input as the release tree, without redistributing the certificate.
import { createHash } from 'node:crypto'
import { writeFile } from 'node:fs/promises'

const response = await fetch('https://www.apple.com/certificateauthority/AppleRootCA-G3.cer', {
  redirect: 'error',
  signal: AbortSignal.timeout(30000),
})
if (!response.ok) throw new Error('Apple certificate download failed')
const der = Buffer.from(await response.arrayBuffer())
if (createHash('sha256').update(der).digest('hex') !== '63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179') {
  throw new Error('Unexpected Apple Root CA G3 fingerprint')
}
await writeFile(new URL('../apps/shell/src/lib/apple/root-ca.ts', import.meta.url),
  'export const APPLE_ROOT_CA_G3 = "' + der.toString('base64') + '";\n')
