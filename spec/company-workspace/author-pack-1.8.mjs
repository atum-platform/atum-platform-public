// Deterministic author/checker for atum.company-workspace/1.8.
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const targetDir = join(here, 'v1.8')
const baseDir = join(here, 'v1.7')
const check = process.argv.includes('--check')
const json = value => `${JSON.stringify(value, null, 2)}\n`
const cmp = (a, b) => a < b ? -1 : a > b ? 1 : 0
const digest = files => {
  const hash = createHash('sha256')
  for (const [name, body] of files) {
    const path = Buffer.from(name), pathLength = Buffer.alloc(4), bodyLength = Buffer.alloc(8)
    pathLength.writeUInt32BE(path.length); bodyLength.writeBigUInt64BE(BigInt(body.length))
    hash.update(pathLength).update(path).update(bodyLength).update(body)
  }
  return hash.digest('hex')
}
const ref = name => ({ ref: name })
const constant = value => ({ const: value })
const enumOf = values => ({ enum: values })
const integer = (min, max) => ({ type: 'integer', min, max })
const object = (required, optional) => ({ type: 'object', required, ...(optional ? { optional } : {}) })
const array = (items, min, max, unique = false) => ({ type: 'array', items, min, max, ...(unique ? { unique: true } : {}) })
const nullable = schema => ({ anyOf: [schema, { type: 'null' }] })

const basePin = readFileSync(join(baseDir, 'PINNED-SHA256'), 'utf8').trim()
const base = JSON.parse(readFileSync(join(baseDir, 'contract.json'), 'utf8'))
if (base.version !== '1.7' || basePin !== digest(base.pack_files.map(file => [file, readFileSync(join(baseDir, file))])))
  throw new Error('company-workspace/1.7 base is not pinned')

const page = (collection, item) => object({ schemaVersion: constant(9), collection: constant(collection),
  items: array(ref(item), 0, 100, true), nextCursor: nullable(ref('cursor')) })
const types = {
  uuid: { type: 'string', min: 36, max: 36, pattern: '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' },
  generation: integer(1, 9007199254740991),
  epoch: integer(0, 9007199254740991),
  cursor: { type: 'string', min: 1, max: 512, pattern: '[A-Za-z0-9_-]+' },
  member_ref: { type: 'string', min: 43, max: 43, pattern: '[A-Za-z0-9_-]{43}' },
  handle: { type: 'string', min: 3, max: 32, pattern: '[a-z][a-z0-9_]{2,31}' },
  name: { type: 'string', min: 1, max: 120 },
  channel_name: { type: 'string', min: 1, max: 80 },
  member: object({ memberRef: ref('member_ref'), role: enumOf(['owner', 'admin', 'member']),
    state: enumOf(['active', 'revoking', 'removed']), admissionEpoch: ref('generation') }),
  inviter: object({ handle: nullable(ref('handle')), displayName: nullable(ref('name')) }),
  invitation: object({ id: ref('uuid'), companyId: ref('uuid'), targetHandle: ref('handle'),
    role: enumOf(['admin', 'member']), state: enumOf(['pending', 'accepted', 'declined', 'cancelled', 'expired', 'superseded']),
    createdAt: ref('epoch'), expiresAt: ref('epoch'), inviter: ref('inviter') }, { supersededByInvitationId: ref('uuid') }),
  invite_link: object({ id: ref('uuid'), role: constant('member'),
    state: enumOf(['active', 'exhausted', 'expired', 'revoked']), createdAt: ref('epoch'), expiresAt: ref('epoch'),
    maxUses: integer(1, 100), uses: integer(0, 100) }),
  public_channel: object({ id: ref('uuid'), companyId: ref('uuid'), displayName: ref('channel_name'),
    visibility: constant('public'), topic: { type: 'string', min: 0, max: 250 },
    purpose: { type: 'string', min: 0, max: 500 }, state: enumOf(['provisioning', 'active', 'archived']),
    memberCount: integer(0, 100), joined: { type: 'boolean' }, channelGeneration: ref('generation') },
    { systemKey: constant('default') }),
  admission: object({ memberRef: ref('member_ref'), state: enumOf(['invited', 'active', 'revoking', 'left', 'removed']),
    admissionEpoch: ref('generation'), admissionGeneration: ref('generation') }),
  room: { anyOf: [object({ state: enumOf(['not_provisioned', 'provisioning', 'reconciling', 'failed']), roomId: { type: 'null' } }),
    object({ state: constant('ready'), roomId: { type: 'string', min: 3, max: 512 } })] },
  channel: object({ id: ref('uuid'), companyId: ref('uuid'), displayName: ref('channel_name'),
    visibility: enumOf(['public', 'private']), topic: { type: 'string', min: 0, max: 250 },
    purpose: { type: 'string', min: 0, max: 500 }, state: enumOf(['provisioning', 'active', 'archived']),
    ownerMemberRef: ref('member_ref'), authorityGeneration: ref('generation'), channelGeneration: ref('generation'),
    metadataRevision: ref('generation') }, { systemKey: constant('default') }),
  admitted_channel: object({ schemaVersion: constant(5), channel: ref('channel'), selfAdmission: ref('admission'),
    memberCount: integer(1, 100), room: ref('room'), actions: array(enumOf(['join', 'leave', 'invite', 'accept',
      'decline', 'cancel', 'remove', 'update_metadata', 'archive', 'restore']), 0, 10, true) }),
  participant: object({ memberRef: ref('member_ref'), admissionEpoch: ref('generation'),
    handle: nullable(ref('handle')), displayName: nullable(ref('name')) }),
  conversation: object({ id: ref('uuid'), companyId: ref('uuid'), kind: enumOf(['dm', 'group_dm']),
    state: enumOf(['provisioning', 'active', 'read_only']), participants: array(ref('participant'), 2, 9, true),
    participantSetDigest: { type: 'string', min: 64, max: 64, pattern: '[0-9a-f]{64}' },
    authorityGeneration: ref('generation'), conversationGeneration: ref('generation'), room: ref('room'), hidden: { type: 'boolean' } }),
  members_page: page('members', 'member'), invitations_page: page('invitations', 'invitation'),
  invite_links_page: page('invite_links', 'invite_link'), public_channels_page: page('public_channels', 'public_channel'),
  admitted_channels_page: page('admitted_channels', 'admitted_channel'),
  channel_members_page: page('channel_members', 'admission'), conversations_page: page('conversations', 'conversation'),
  recovery_request: object({ schemaVersion: constant(9), companyId: ref('uuid'), channelId: ref('uuid'),
    attemptId: ref('uuid'), providerAbsent: constant(true) }),
  recovery_response: object({ schemaVersion: constant(9), companyId: ref('uuid'), channelId: ref('uuid'),
    abandonedAttemptId: ref('uuid'), attemptId: ref('uuid'), state: constant('new') }),
}

const directions = {
  platform_to_native_v1_8: { from: 'Atum platform', to: 'authenticated native client',
    forbidden_fields: ['actor', '*principal*', 'userId', 'credential', 'audit*'] },
  controller_to_platform_v1_8: { from: 'trusted Team Space room controller', to: 'Atum platform',
    forbidden_fields: ['actor', 'roomId', 'roomDigest', 'credential', 'leaseToken'] },
}
const messages = {
  'members-page.response': { direction: 'platform_to_native_v1_8', schema: ref('members_page') },
  'invitations-page.response': { direction: 'platform_to_native_v1_8', schema: ref('invitations_page') },
  'invite-links-page.response': { direction: 'platform_to_native_v1_8', schema: ref('invite_links_page') },
  'public-channels-page.response': { direction: 'platform_to_native_v1_8', schema: ref('public_channels_page') },
  'admitted-channels-page.response': { direction: 'platform_to_native_v1_8', schema: ref('admitted_channels_page') },
  'channel-members-page.response': { direction: 'platform_to_native_v1_8', schema: ref('channel_members_page') },
  'conversations-page.response': { direction: 'platform_to_native_v1_8', schema: ref('conversations_page') },
  'channel-create-recovery.request': { direction: 'controller_to_platform_v1_8', schema: ref('recovery_request') },
  'channel-create-recovery.response': { direction: 'platform_to_native_v1_8', schema: ref('recovery_response') },
}

const id = suffix => `18000000-0000-4000-8000-${suffix.toString(16).padStart(12, '0')}`
const companyId=id(1),channelId=id(2),memberRef='A'.repeat(43),otherRef='B'.repeat(43),cursor='eyJ2IjoxfQ'
const room={state:'not_provisioned',roomId:null}
const publicChannel={id:channelId,companyId,displayName:'ops',visibility:'public',topic:'Operations',purpose:'Ship safely',
  state:'active',memberCount:1,joined:true,channelGeneration:2}
const admission={memberRef,state:'active',admissionEpoch:1,admissionGeneration:1}
const channel={id:channelId,companyId,displayName:'ops',visibility:'public',topic:'Operations',purpose:'Ship safely',
  state:'active',ownerMemberRef:memberRef,authorityGeneration:3,channelGeneration:2,metadataRevision:1}
const participant={memberRef,admissionEpoch:1,handle:'owner_person',displayName:null}
const otherParticipant={memberRef:otherRef,admissionEpoch:1,handle:'other_person',displayName:null}
const pageFixture=(message,collection,items,nextCursor=null)=>({message,expect:'accept',value:{schemaVersion:9,collection,items,nextCursor}})
const fixtures = {
  'fixtures/members-page.response.json': pageFixture('members-page.response','members',
    [{memberRef,role:'owner',state:'active',admissionEpoch:1}],cursor),
  'fixtures/invitations-page.response.json': pageFixture('invitations-page.response','invitations',
    [{id:id(3),companyId,targetHandle:'new_person',role:'member',state:'pending',createdAt:1793000000,
      expiresAt:1793600000,inviter:{handle:'owner_person',displayName:null}}]),
  'fixtures/invite-links-page.response.json': pageFixture('invite-links-page.response','invite_links',
    [{id:id(4),role:'member',state:'active',createdAt:1793000000,expiresAt:1793600000,maxUses:10,uses:0}]),
  'fixtures/public-channels-page.response.json': pageFixture('public-channels-page.response','public_channels',[publicChannel]),
  'fixtures/admitted-channels-page.response.json': pageFixture('admitted-channels-page.response','admitted_channels',
    [{schemaVersion:5,channel,selfAdmission:admission,memberCount:1,room,actions:['invite','update_metadata']}]),
  'fixtures/channel-members-page.response.json': pageFixture('channel-members-page.response','channel_members',[admission]),
  'fixtures/conversations-page.response.json': pageFixture('conversations-page.response','conversations',[{id:id(5),companyId,
    kind:'dm',state:'active',participants:[participant,otherParticipant],participantSetDigest:'d'.repeat(64),
    authorityGeneration:3,conversationGeneration:1,room,hidden:false}]),
  'fixtures/members-page-overflow.response.json': {message:'members-page.response',expect:'reject',violation:'bound',
    value:{schemaVersion:9,collection:'members',items:Array.from({length:101},(_,index)=>({memberRef:`${String(index).padStart(42,'0')}A`,
      role:'member',state:'removed',admissionEpoch:1})),nextCursor:null}},
  'fixtures/members-page-cursor.response.json': {message:'members-page.response',expect:'reject',violation:'variant',
    value:{schemaVersion:9,collection:'members',items:[],nextCursor:'not opaque!'}},
  'fixtures/channel-create-recovery.request.json': {message:'channel-create-recovery.request',expect:'accept',
    value:{schemaVersion:9,companyId,channelId,attemptId:id(6),providerAbsent:true}},
  'fixtures/channel-create-recovery-unproven.request.json': {message:'channel-create-recovery.request',expect:'reject',violation:'const',
    value:{schemaVersion:9,companyId,channelId,attemptId:id(6),providerAbsent:false}},
  'fixtures/channel-create-recovery-room.request.json': {message:'channel-create-recovery.request',expect:'reject',violation:'forbidden_field',
    value:{schemaVersion:9,companyId,channelId,attemptId:id(6),providerAbsent:true,roomId:'!maybe:matrix.atum.app'}},
  'fixtures/channel-create-recovery.response.json': {message:'channel-create-recovery.response',expect:'accept',
    value:{schemaVersion:9,companyId,channelId,abandonedAttemptId:id(6),attemptId:id(7),state:'new'}},
}

function pack() {
  const entries=Object.entries(fixtures).map(([file,item])=>({file,message:item.message,expect:item.expect,
    ...(item.violation?{violation:item.violation}:{})})).sort((a,b)=>cmp(a.file,b.file))
  const contract={contract_id:'atum.company-workspace',version:'1.8',status:'frozen',
    pack_files:['README.md','contract.json',...entries.map(entry=>entry.file)].sort(cmp),
    row:'bounded Team Space collections and exact-attempt channel recovery',
    providers:['Atum platform company and channel authority'],consumers:['desktop','phone','Team Space room controller'],
    base:{contract:'atum.company-workspace/1.7',path:'spec/company-workspace/v1.7',kind:'pack',sha256:basePin,
      rule:'additive minor; predecessor messages stay byte-identical and only pages/recovery use schemaVersion 9'},
    selection:{header:'Atum-Company-Wire',value:'1.8',previous:['1','1.1','1.2','1.3','1.4','1.5','1.6','1.7'],
      response_marker:{field:'schemaVersion',v1_8:9,scope:'collection pages and channel-create recovery only'}},
    limits:{company_memberships_current:100,company_channels_total:100,company_conversations_total:100,page_size_max:100,
      supported_members_claim:'up to 100 current members; 200-member teams are not supported',
      archive_releases_capacity:false,hide_releases_capacity:false,
      predecessor_projection:'at most 100, live/current first, bounded newest history',
      invite_links:{live_per_company:20,creations_per_admin_hour:10,uses_per_link:100,history:'retained and paged'}},
    pagination:{kind:'opaque keyset',cursor:'route-bound base64url; never authority',authorization:'rechecked before every page',
      complete_read:'consume until nextCursor is null',query:['cursor','limit'],administration_query:['collection=members|invitations']},
    recovery:{route:'POST /api/matrix/v1/cloud/controller/company-channel-rooms/recover-create',quiet_seconds:600,
      proof:'exact abandoned attempt plus immutable provider metadata absence',automatic:false,
      late_effect:'abandoned attempt can neither begin nor bind the fresh attempt'},
    security:{actor:'resolved authenticated caller or trusted controller; never client input',
      rpc:'SECURITY DEFINER, search_path pg_catalog and pg_temp, service-role Shell only',cache:'no-store'},
    types,directions,messages,fixtures:entries}
  const readme=readFileSync(join(here,'readme-1.8.md'),'utf8').replaceAll('{{BASE_PIN}}',basePin)
  const files=new Map([['README.md',Buffer.from(readme)],['contract.json',Buffer.from(json(contract))]])
  for(const [file,item] of Object.entries(fixtures))files.set(file,Buffer.from(json(item.value)))
  return files
}
function walk(dir){if(!existsSync(dir))return[];return readdirSync(dir,{withFileTypes:true}).flatMap(entry=>{
  const path=join(dir,entry.name);return entry.isDirectory()?walk(path):[relative(targetDir,path).split('\\').join('/')]
})}
const files=pack(),ordered=[...files.entries()].sort(([a],[b])=>cmp(a,b))
const expected=new Map([...ordered,['PINNED-SHA256',Buffer.from(`${digest(ordered)}\n`)]])
let failed=false
for(const [file,body] of expected){const path=join(targetDir,file);if(check){
  if(!existsSync(path)||!readFileSync(path).equals(body)){console.error(`drift: ${file}`);failed=true}
}else{mkdirSync(dirname(path),{recursive:true});writeFileSync(path,body)}}
for(const file of walk(targetDir))if(!expected.has(file)){console.error(`unexpected file: ${file}`);failed=true}
if(failed)process.exitCode=1
else console.log(`${check?'checked':'wrote'} atum.company-workspace/1.8 sha256=${expected.get('PINNED-SHA256').toString().trim()}`)
