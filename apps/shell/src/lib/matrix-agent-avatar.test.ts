import assert from "node:assert/strict";
import { test } from "node:test";

import { matrixAgentAvatar, matrixAgentAvatarInput } from "./matrix-agent-avatar.ts";
import { MatrixAuthorityError } from "./matrix-authority.ts";

const owner = "22100000-0000-4000-8000-000000000001";
const origin = "22100000-0000-4000-8000-000000000002";
const target = "22100000-0000-4000-8000-000000000003";
const uploadId = "22100000-0000-4000-8000-000000000004";
const storagePath = `assistants/principals/${owner}/22100000-0000-4000-8000-000000000005/${uploadId}.png`;
const bytes = Buffer.from([137,80,78,71,13,10,26,10,1,2,3]);
const avatar = { type: "image/png" as const, base64: bytes.toString("base64") };

function fixture(uploadError = false) {
  const calls: Array<{ name: string; args: unknown }> = [];
  const rpc = async (name: string,args: Record<string,unknown>) => {
    calls.push({name,args});
    if (name === "matrix_reserve_agent_avatar_upload") return {
      uploadId,storageBucket:"atum-avatars-v1",storagePath,contentType:"image/png",
      expiresAt:new Date(Date.now()+60_000).toISOString(),
    };
    if (name === "matrix_complete_agent_avatar_upload") return {
      avatarUrl:`https://cdn.atum.test/storage/v1/object/public/atum-avatars-v1/${storagePath}`,
    };
    if (name === "matrix_clear_agent_avatar") return {avatarUrl:null};
    throw new Error(`unexpected ${name}`);
  };
  const bucket = {
    async upload(path:string,value:Buffer,options:unknown) {
      calls.push({name:"upload",args:{path,value:Buffer.from(value),options}});
      return {error:uploadError ? new Error("private storage detail") : null};
    },
    getPublicUrl(path:string) {
      return {data:{publicUrl:`https://cdn.atum.test/storage/v1/object/public/atum-avatars-v1/${path}`}};
    },
  };
  const write = matrixAgentAvatar(rpc,() => ({storage:{from:(name:string) => {
    assert.equal(name,"atum-avatars-v1");
    return bucket;
  }}}) as never);
  return {calls,write};
}

test("a principal-owned photo is reserved, uploaded once, and completed through the canonical path", async () => {
  const f=fixture();
  assert.deepEqual(await f.write(owner,origin,target,avatar),{
    avatarUrl:`https://cdn.atum.test/storage/v1/object/public/atum-avatars-v1/${storagePath}`,
  });
  assert.deepEqual(f.calls.map(call=>call.name),[
    "matrix_reserve_agent_avatar_upload","upload","matrix_complete_agent_avatar_upload",
  ]);
  assert.deepEqual((f.calls[1]!.args as {value:Buffer}).value,bytes);
  assert.deepEqual(f.calls[2]!.args,{
    p_owner:owner,p_origin:origin,p_target:target,p_upload:uploadId,
    p_public_url:`https://cdn.atum.test/storage/v1/object/public/atum-avatars-v1/${storagePath}`,
    p_observed_content_type:"image/png",p_observed_byte_size:bytes.length,
  });
});

test("clearing an avatar uses the same origin and target authority", async () => {
  const f=fixture();
  assert.deepEqual(await f.write(owner,origin,target,null),{avatarUrl:null});
  assert.deepEqual(f.calls,[{name:"matrix_clear_agent_avatar",args:{
    p_owner:owner,p_origin:origin,p_target:target,
  }}]);
});

test("the native owner path is explicit and carries no fabricated agent origin", async () => {
  const f=fixture();
  assert.deepEqual(await f.write(owner,null,target,null),{avatarUrl:null});
  assert.deepEqual(f.calls,[{name:"matrix_clear_agent_avatar",args:{
    p_owner:owner,p_origin:null,p_target:target,
  }}]);
});

test("malformed bytes fail before storage or authority calls", async () => {
  for (const value of [
    {type:"image/png",base64:"aGVsbG8="},
    {type:"image/gif",base64:avatar.base64},
    {type:"image/png",base64:"not base64"},
    {...avatar,owner},
  ]) {
    assert.throws(() => matrixAgentAvatarInput(value),MatrixAuthorityError);
  }
  const f=fixture();
  await assert.rejects(f.write(owner,origin,target,{type:"image/png",base64:"aGVsbG8="}),MatrixAuthorityError);
  assert.deepEqual(f.calls,[]);
});

test("a storage failure never publishes the avatar", async () => {
  const f=fixture(true);
  await assert.rejects(f.write(owner,origin,target,avatar),MatrixAuthorityError);
  assert.deepEqual(f.calls.map(call=>call.name),["matrix_reserve_agent_avatar_upload","upload"]);
});
