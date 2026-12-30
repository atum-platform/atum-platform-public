import { expect, it } from "vitest";
import { WorkConsentSetSchema, WorkConsentRecordSchema, workPlanLaunchDecision } from "../src/work-route.js";
import { WorkRelayConsentSchema, WorkRelayConsentSetSchema } from "../src/work-relay.js";
const id="d1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d";
it("accepts current/future owner consent and legacy named scopes for each plan",()=>{
 for(const provider of ["codex","claude","antigravity"]) for(const agents of ["all",[id]]) {
  const value={provider,agents,devices:[id],alsoWhenScheduled:true};
  expect(WorkRelayConsentSetSchema.safeParse(value).success).toBe(true);
  expect(WorkRelayConsentSchema.safeParse({...value,state:"on",revision:1,grantedAt:1}).success).toBe(true);
 }
 expect(WorkConsentSetSchema.safeParse({provider:"codex",agents:"all",devices:[id],alsoWhenScheduled:false}).success).toBe(true);
 for(const agents of ["all_owner_agents","any",{},[],[id,id],Array(257).fill(id)])
  expect(WorkConsentSetSchema.safeParse({provider:"codex",agents,devices:[id],alsoWhenScheduled:false}).success).toBe(false);
});
it("revocation has no scope and Mac switch remains authoritative",()=>{
 const off={provider:"codex",state:"off",agents:[],devices:[],alsoWhenScheduled:false,revision:2,revokedAt:2};
 expect(WorkConsentRecordSchema.safeParse(off).success).toBe(true);
 expect(WorkRelayConsentSchema.safeParse(off).success).toBe(true);
 expect(WorkRelayConsentSchema.safeParse({...off,agents:"all"}).success).toBe(false);
 expect(workPlanLaunchDecision({consent:"on",agentNamed:true,macNamed:true,snapshotAgeSeconds:0,headRegressed:false,localSwitch:false,scheduled:false,alsoWhenScheduled:true})).toBe("plan_switch_off");
});
