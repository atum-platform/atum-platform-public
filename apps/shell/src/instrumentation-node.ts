/** Node-only composition. Missing configuration leaves routes on their existing 503 path. */
export async function registerNode() {
 try {
 const {ensureOwnerBearer}=await import('./lib/owner-bearer-startup');
 await ensureOwnerBearer();
 const {createServiceRoleClient}=await import('./lib/supabase/service');
 const client=createServiceRoleClient();
 if(!client) return;
 const rpc=async(name:string,input:Record<string,unknown>)=>{
  const {data,error}=await client.schema('atum').rpc(name,input);
   if(error) throw new Error('connection_authority_unavailable',{cause:error});
  return data;
 };
 const {matrixAuthorityConfig}=await import('./lib/matrix-authority');
 const {sharedMasAuthority}=await import('./lib/shared-mas-authority');
 const config=matrixAuthorityConfig(process.env);
 if(!config) return;
 const mas=sharedMasAuthority(config);
 const {ownerAuthentication}=await import('./lib/connection-device-flow');
 const authenticateOwnerBearer=ownerAuthentication().authenticateOwnerBearer;
 if(!config.roomVerifierAccessToken) return;
 // Host secret files are independent of native MAS bearer admission.
 (await import('./lib/connection-env')).materializeEnvFiles();
 const {startConnectionServices}=await import('./lib/connection-startup');
 startConnectionServices(rpc,{
  primaryRuntime:(owner)=>rpc('owner_mcp_primary_assistant',{p_owner:owner}),
  async runtime(owner,agent){
   const current=await rpc('agent_runtime_read',{p_owner:owner,p_agent:agent});
   if(!current || typeof current.computer!=='string') return null;
   // G12 supplies the existing active-human + active/trusted cloud enrollment guard.
   const rows=await rpc('agent_runtime_snapshot',{p_owner:owner,p_computer:current.computer});
   if(!Array.isArray(rows)) throw new Error('connection_authority_unavailable');
   return rows.find(row=>row.owner===owner && row.agent===agent && row.computer===current.computer
    && row.incarnation===current.incarnation && row.runtime==='hermes') ?? null;
  },
  async identities(owner,agent){
   const [identity,ownedAgent]=await Promise.all([
    client.schema('atum').from('principal_identities').select('issuer,subject').eq('principal',owner).maybeSingle(),
    client.schema('atum').from('matrix_agents').select('owner,principal,issuer,matrix_user').eq('owner',owner).eq('principal',agent).maybeSingle(),
   ]);
   if(identity.error || ownedAgent.error) throw new Error('connection_identity_unavailable');
   if(!identity.data || !ownedAgent.data || identity.data.issuer!==config.issuer || ownedAgent.data.issuer!==config.issuer) return null;
   const ownerMatrixUser=await mas.userMatrixId!({issuer:identity.data.issuer,masUser:identity.data.subject});
   return {owner,agent,ownerMatrixUser,agentMatrixUser:ownedAgent.data.matrix_user};
  },
  roomEvent:(room,event)=>mas.synapseRoomEvent!(room,event),
  roomState:room=>mas.synapseRoomState!(room),
 },process.env,authenticateOwnerBearer);
 } catch { console.error('[atum.connection-startup]', {registered:false}); }
}
