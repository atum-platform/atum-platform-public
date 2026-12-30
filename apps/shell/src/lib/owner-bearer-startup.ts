import {BoundaryError, ownerBearerRegistered, registerOwnerBearer} from './connection-device-flow';

/** Initialize in the route's Node runtime too. Startup bundles/processes need
 * not share module state with a separately traced serverless route. */
export async function ensureOwnerBearer(): Promise<void> {
  if (ownerBearerRegistered()) return;
  let stage = 'service_role';
  try {
    const {createServiceRoleClient} = await import('./supabase/service');
    const client = createServiceRoleClient();
    if (!client) throw new Error('missing');
    stage = 'matrix_config';
    const {matrixAuthorityConfig} = await import('./matrix-authority');
    const {sharedMasAuthority} = await import('./shared-mas-authority');
    const config = matrixAuthorityConfig(process.env);
    if (!config) throw new Error('disabled');
    stage = 'verifier';
    const {hostOwnerBearer} = await import('./host-owner-bearer');
    registerOwnerBearer(hostOwnerBearer(config, sharedMasAuthority(config), async (name, input) => {
      const {data, error} = await client.schema('atum').rpc(name, input);
      if (error) throw new Error('connection_authority_unavailable', {cause:error});
      return data;
    }));
    console.info('[atum.owner-bearer]', {registered:true});
  } catch {
    // Never log exception text, configuration values, tokens or identity.
    console.error('[atum.owner-bearer]', {registered:false, stage});
    throw new BoundaryError(503);
  }
}
