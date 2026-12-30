import { matrixFirstRunGooglePrompt } from './first-run-google-prompt.ts';
import { validateSkillBundle, validMemorySnapshot } from './assistant-content.ts';
import { validPortableAssistantDefinition } from './assistant-portability.ts';
import { validAccountPreferencesSnapshot } from './account-preferences.ts';
import { readAssistantSkillBundle, writeAssistantSkillBundle } from './assistant-skill-storage.ts';
import { matrixAgentAvatar, matrixAgentAvatarInput } from './matrix-agent-avatar.ts';
import { canonicalAgentRows } from './canonical-room.ts';
import { MatrixAuthorityError, unavailable, type MatrixAgentDefinitions, type Rpc } from './matrix-authority.ts';
import type { createServiceRoleClient } from './supabase/service';

const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;
const hash = /^[a-f0-9]{64}$/;
const keys = ['expected_definition_revision','expected_identity_revision','display_name','avatar','definition'];
const markShapes = new Set(['circle','rounded_square','diamond','spark','clover','heart','flower',
  'drop','pebble','triangle','pentagon','star','hexagon']);
const markColors = new Set(['snow','earth','coral','orange','amber','mint','teal','blue','violet','pink','stone']);
const routineInstant=/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?(?:Z|[+-][0-9]{2}(?::[0-9]{2})?)$/;

function closed(value: unknown, keys: string[]): value is Record<string,unknown> {
  return !!value && typeof value==='object' && !Array.isArray(value)
    && Object.keys(value).sort().join(',')===[...keys].sort().join(',');
}

function routineSchedule(value: unknown): boolean {
  if (!closed(value,['kind',...((value as any)?.kind==='once' ? ['runAt']
    : (value as any)?.kind==='weekly' ? ['hour','minute','weekdays']
      : (value as any)?.kind==='monthly' ? ['day','hour','minute'] : ['hour','minute'])])) return false;
  const row=value as Record<string,unknown>;
  if (row.kind==='once') return typeof row.runAt==='string' && row.runAt.length<=40
    && routineInstant.test(row.runAt) && Number.isFinite(Date.parse(row.runAt));
  if (!['daily','weekly','monthly'].includes(String(row.kind))
    || !Number.isSafeInteger(row.hour) || Number(row.hour)<0 || Number(row.hour)>23
    || !Number.isSafeInteger(row.minute) || Number(row.minute)<0 || Number(row.minute)>59) return false;
  if (row.kind==='weekly') return Array.isArray(row.weekdays) && row.weekdays.length>=1 && row.weekdays.length<=7
    && new Set(row.weekdays).size===row.weekdays.length
    && row.weekdays.every(day=>Number.isSafeInteger(day) && Number(day)>=1 && Number(day)<=7);
  return row.kind!=='monthly' || Number.isSafeInteger(row.day) && Number(row.day)>=1 && Number(row.day)<=28;
}

function routineMutation(value: unknown): Record<string,unknown> {
  if (!value || typeof value!=='object' || Array.isArray(value)) throw new MatrixAuthorityError(400);
  const row=value as Record<string,unknown>, op=row.operation;
  if (!['create','update','delete','run'].includes(String(op)) || typeof row.requestId!=='string' || !uuid.test(row.requestId))
    throw new MatrixAuthorityError(400);
  const create=['operation','requestId','title','instruction','schedule','timezone','enabled','notifications'];
  const update=[...create,'routineId','expectedRevision'];
  const action=['operation','requestId','routineId','expectedRevision'];
  if (!closed(row,op==='create'?create:op==='update'?update:action)) throw new MatrixAuthorityError(400);
  if (op!=='create' && (typeof row.routineId!=='string' || !uuid.test(row.routineId)
    || !Number.isSafeInteger(row.expectedRevision) || Number(row.expectedRevision)<1)) throw new MatrixAuthorityError(400);
  if (op==='create' || op==='update') {
    if (typeof row.title!=='string' || !row.title.trim() || [...row.title.trim()].length>120
      || typeof row.instruction!=='string' || !row.instruction.trim()
      || [...row.instruction.trim()].length>20_000 || Buffer.byteLength(row.instruction.trim(),'utf8')>65_536
      || typeof row.timezone!=='string' || !row.timezone || row.timezone.length>64
      || typeof row.enabled!=='boolean' || typeof row.notifications!=='boolean'
      || !routineSchedule(row.schedule)) throw new MatrixAuthorityError(400);
  }
  return row;
}

function memorySnapshot(value: unknown, assistantId: string, enableAbsent: boolean,
  expectedRevision?: number): Record<string, unknown> {
  const snapshot=closed(value,['assistant_id','revision','enabled','snapshot']) ? value.snapshot : undefined;
  if (!closed(value,['assistant_id','revision','enabled','snapshot'])
    || value.assistant_id!==assistantId
    || !Number.isSafeInteger(value.revision) || Number(value.revision)<0
    || expectedRevision!==undefined && value.revision!==expectedRevision+1
    || typeof value.enabled!=='boolean' || !validMemorySnapshot(snapshot)
    || value.revision===0 && (snapshot.memory.length!==0 || snapshot.user.length!==0)) {
    throw unavailable('store_unavailable');
  }
  return { ...value, enabled: enableAbsent && value.revision===0 ? true : value.enabled };
}

function memoryMutation(value: unknown): Record<string, unknown> {
  if (!closed(value,['expected_revision','enabled','snapshot'])
    || !Number.isSafeInteger(value.expected_revision) || Number(value.expected_revision)<0
    || typeof value.enabled!=='boolean' || !validMemorySnapshot(value.snapshot)) {
    throw new MatrixAuthorityError(400);
  }
  return value;
}

/** Transport adapter only: MAS chooses the principal, SQL owns identity/CAS,
 * existing validators and immutable Storage own portable content. */
export function matrixAgentDefinitions(rpc: Rpc, service: typeof createServiceRoleClient): MatrixAgentDefinitions {
  const writeAvatar = matrixAgentAvatar(rpc,service);
  return async (owner, resource, input) => {
    // Contract 5: every active top-level row carries the canonical roomId (or
    // explicit null); tombstones never do. The projection must satisfy it.
    if (resource === 'agents') return canonicalAgentRows(await rpc('matrix_agents_projection', { p_owner: owner.principal }));
    if (resource === 'agent-profiles') {
      if (!input || typeof input !== 'object' || Array.isArray(input)) throw new MatrixAuthorityError(400);
      const body = input as Record<string, unknown>;
      if (Object.keys(body).sort().join(',') !== 'originPrincipal,request'
        || typeof body.originPrincipal !== 'string' || !uuid.test(body.originPrincipal)
        || !body.request || typeof body.request !== 'object' || Array.isArray(body.request)) {
        throw new MatrixAuthorityError(400);
      }
      return rpc('matrix_agent_profiles', {
        p_owner: owner.principal,
        p_origin: body.originPrincipal,
        p_input: body.request,
      });
    }
    if (!uuid.test(resource.id)) throw new MatrixAuthorityError(400);
    const args = { p_owner: owner.principal, p_assistant: resource.id };
    if (resource.action === 'presentation') {
      if (input === undefined) return rpc('matrix_read_agent_presentation',args);
      if (!input || typeof input !== 'object' || Array.isArray(input)) throw new MatrixAuthorityError(400);
      const body=input as Record<string,unknown>;
      const mark=body.mark;
      if (Object.keys(body).sort().join(',') !== 'expected_identity_revision,mark,title'
        || !Number.isSafeInteger(body.expected_identity_revision) || Number(body.expected_identity_revision)<1
        || !(body.title===null || typeof body.title==='string' && body.title.length<=512)
        || !mark || typeof mark!=='object' || Array.isArray(mark)
        || Object.keys(mark).sort().join(',')!=='color,shape'
        || !markShapes.has(String((mark as Record<string,unknown>).shape))
        || !markColors.has(String((mark as Record<string,unknown>).color))) throw new MatrixAuthorityError(400);
      return rpc('matrix_write_agent_presentation',{...args,
        p_expected_identity_revision:body.expected_identity_revision,p_title:body.title,
        p_mark_shape:(mark as Record<string,unknown>).shape,p_mark_color:(mark as Record<string,unknown>).color});
    }
    if (resource.action === 'routines') {
      if (input===undefined) return rpc('matrix_agent_routines',args);
      if (input && typeof input === 'object' && ['first_run_google','first_learning'].includes(String((input as Record<string,unknown>).operation))) {
        if (!closed(input,['operation','action','locale']) || !['admit','cancel'].includes(String(input.action))
          || !['en','vi','ja','zh','zh-hant'].includes(String(input.locale))) throw new MatrixAuthorityError(400);
        return rpc('matrix_first_learning', {...args, p_action:input.action,
          p_instruction:matrixFirstRunGooglePrompt(input.locale as 'en'|'vi'|'ja'|'zh'|'zh-hant')});
      }

      return rpc('matrix_agent_routine_mutate',{...args,p_input:routineMutation(input)});
    }
    if (resource.action === 'routine-runs') {
      if (input!==undefined || !uuid.test(resource.routineId)) throw new MatrixAuthorityError(400);
      return rpc('matrix_agent_routine_runs',{...args,p_routine:resource.routineId});
    }
    if (resource.action === 'memory') {
      if (input===undefined) {
        return memorySnapshot(await rpc('matrix_read_agent_memory',args),resource.id,true);
      }
      const body=memoryMutation(input);
      return memorySnapshot(await rpc('matrix_write_agent_memory',{...args,
        p_expected_revision:body.expected_revision,p_sync_enabled:body.enabled,p_snapshot:body.snapshot,
      }),resource.id,false,Number(body.expected_revision));
    }
    if (resource.action === 'avatar') {
      if (!input || typeof input !== 'object' || Array.isArray(input)) throw new MatrixAuthorityError(400);
      const body = input as Record<string, unknown>;
      if (Object.keys(body).sort().join(',') !== 'avatar,originPrincipal,targetPrincipal'
        || !(body.originPrincipal === null || typeof body.originPrincipal === 'string' && uuid.test(body.originPrincipal))
        || typeof body.targetPrincipal !== 'string' || !uuid.test(body.targetPrincipal)) {
        throw new MatrixAuthorityError(400);
      }
      const snapshot = await rpc('matrix_read_agent_definition',args);
      if (snapshot?.assistant?.principal !== body.targetPrincipal) throw new MatrixAuthorityError(400);
      const avatar = matrixAgentAvatarInput(body.avatar);
      await writeAvatar(owner.principal,body.originPrincipal as string | null,body.targetPrincipal,avatar);
      return rpc('matrix_read_agent_definition',args);
    }
    if (resource.action === 'pet') {
      if (input === undefined) return rpc('matrix_read_agent_pet', args);
      if (!input || typeof input !== 'object' || Array.isArray(input)) throw new MatrixAuthorityError(400);
      const body = input as Record<string, unknown>;
      if (Object.keys(body).length !== 2 || !Object.hasOwn(body, 'pet') || !Object.hasOwn(body, 'expected_revision')
        || !Number.isSafeInteger(body.expected_revision) || Number(body.expected_revision) < 0
        || !validAccountPreferencesSnapshot({ schema_version: 1, assistants: { [resource.id.toLowerCase()]: { pet: body.pet } } })) {
        throw new MatrixAuthorityError(400);
      }
      // SQL enforces available sources as well as ownership/CAS; the transport
      // reuses the existing portable shape, not a second preference authority.
      return rpc('matrix_write_agent_pet', { ...args, expected_revision: body.expected_revision, new_pet: body.pet });
    }
    if (resource.action === 'definition') {
      if (input === undefined) return rpc('matrix_read_agent_definition', args);
      if (!input || typeof input !== 'object' || Array.isArray(input)) throw new MatrixAuthorityError(400);
      const body = input as Record<string, unknown>;
      if (Object.keys(body).length !== keys.length || !keys.every(key => Object.hasOwn(body,key))
        || !Number.isSafeInteger(body.expected_definition_revision) || Number(body.expected_definition_revision)<0
        || !Number.isSafeInteger(body.expected_identity_revision) || Number(body.expected_identity_revision)<1
        || typeof body.display_name !== 'string' || typeof body.avatar !== 'string'
        || !validPortableAssistantDefinition(body.definition)) throw new MatrixAuthorityError(400);
      return rpc('matrix_write_agent_definition', { ...args,
        expected_definition_revision: body.expected_definition_revision, expected_identity_revision: body.expected_identity_revision,
        new_display_name: body.display_name, new_avatar: body.avatar, new_definition: body.definition });
    }
    if (!hash.test(resource.sha256)) throw new MatrixAuthorityError(400);
    const path = `p/${owner.principal}/${resource.sha256}.json`;
    const skillArgs = { ...args, p_sha256: resource.sha256 };
    if (input === undefined) {
      await rpc('matrix_agent_skill', { ...skillArgs, p_operation: 'read' });
      const storage = service();
      if (!storage) throw new MatrixAuthorityError(503);
      const bundle = await readAssistantSkillBundle(storage, path, resource.sha256);
      if (!bundle) throw new MatrixAuthorityError(503);
      return bundle;
    }
    const bundle = validateSkillBundle(input);
    if (!bundle || bundle.sha256 !== resource.sha256) throw new MatrixAuthorityError(400);
    bundle.files.sort((a,b) => Buffer.compare(Buffer.from(a.path),Buffer.from(b.path)));
    const bytes = Buffer.from(JSON.stringify(bundle),'utf8');
    await rpc('matrix_agent_skill', { ...skillArgs, p_operation: 'reserve', p_bytes: bytes.length });
    const storage = service();
    if (!storage || !await writeAssistantSkillBundle(storage,path,resource.sha256,bytes)) throw new MatrixAuthorityError(503);
    // Re-authorize and confirm only after durable bytes exist. A reservation is
    // not a usable bundle; failed or revoked uploads cannot publish definitions.
    await rpc('matrix_agent_skill', { ...skillArgs, p_operation: 'confirm', p_bytes: bytes.length });
    return { sha256: resource.sha256, status: 'available' };
  };
}
