import assert from 'node:assert/strict';
import test from 'node:test';
import { matrixGroupNoticeInput } from './matrix-group-notice.ts';
const executorId='20600000-0000-4000-9000-000000000099',leaseToken='20600000-0000-4000-8000-000000000001';
const binding={executorId,leaseToken,roomId:'!room:test',day:'2026-10-07'};
test('closed free publication requests have no client-owned provenance',()=>{
  const claim={...binding,operation:'claim',dailyTurns:3};
  const receipt={...binding,operation:'published',publishedEvent:'$notice'};
  assert.equal(matrixGroupNoticeInput(claim),true);
  assert.equal(matrixGroupNoticeInput(receipt),true);
  for(const value of [null,[],{}, {...claim,owner:executorId},{...claim,agentPrincipal:executorId},
    {...claim,deviceId:'MAC'},{...claim,transactionId:'client'}, {...claim,publishedEvent:'$notice'},
    {...receipt,dailyTurns:3},{...receipt,publishedEvent:'notice'}, {...claim,dailyTurns:'3'},
    {...claim,dailyTurns:0},{...claim,dailyTurns:201},{...claim,dailyTurns:1.5}, {...claim,dailyTurns:true},
    {...claim,roomId:'! '},{...claim,roomId:'!foo bar'},{...claim,roomId:'!room\n'},
    {...receipt,publishedEvent:'$ '},{...receipt,publishedEvent:'$notice\n'}, {...claim,leaseToken:'invalid'}, {...claim,roomId:'not-room'}, {...claim,day:'today'}])
    assert.equal(matrixGroupNoticeInput(value),false);
});
