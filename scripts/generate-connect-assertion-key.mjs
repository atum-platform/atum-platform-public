// Offline only. Writes a new purpose-specific seed; never prints private material.
import {generateKeyPairSync,createHash} from 'node:crypto';
import {mkdir,writeFile} from 'node:fs/promises';
import {resolve} from 'node:path';
const dir=process.argv[2];if(!dir)throw new Error('Pass a NEW private output directory');
await mkdir(dir,{mode:0o700});
const {privateKey,publicKey}=generateKeyPairSync('ed25519');
const kid=createHash('sha256').update(publicKey.export({format:'der',type:'spki'})).digest('base64url');
for(const [name,value] of Object.entries({ATUM_CONNECT_ASSERTION_PRIVATE_KEY:privateKey.export({format:'jwk'}).d,
 ATUM_CONNECT_ASSERTION_KEY_ID:kid,ATUM_CONNECT_ASSERTION_ISSUER:'https://api.atumplatform.com',
 ATUM_CONNECT_ASSERTION_AUDIENCE:'https://relay.atumplatform.com',
 'jwks.json':JSON.stringify({keys:[{...publicKey.export({format:'jwk'}),kid,alg:'EdDSA',use:'sig'}]})})){
 await writeFile(resolve(dir,name),value,{mode:0o600,flag:'wx'});
}
console.log('CONNECT_KEY_FILES_WRITTEN (private seed never printed)');
