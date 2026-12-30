// @vitest-environment node
import fs from "node:fs";
import path from "node:path";
import { beforeEach, describe, expect, it, vi } from "vitest";

const { calls, makeSpy, nextResponseRef } = vi.hoisted(() => {
  const calls: Array<{ fn: string; args: unknown[] }> = [];
  const nextResponseRef: { current: Response | null } = { current: null };
  const makeSpy = (fn: string) =>
    vi.fn((...args: unknown[]) => {
      calls.push({ fn, args: args.slice(1) });
      if (nextResponseRef.current) {
        const res = nextResponseRef.current;
        nextResponseRef.current = null;
        return res;
      }
      return new Response(JSON.stringify({ ok: true, fn }), {
        status: 200,
        headers: { "Content-Type": "application/json", "X-Handler": fn },
      });
    });
  return { calls, makeSpy, nextResponseRef };
});

vi.mock("server-only", () => ({}));
vi.mock("@/lib/matrix-domain-server", () => ({
  handleAccountDeletion: makeSpy("handleAccountDeletion"),
  handleCompanyBoardWaveA: makeSpy("handleCompanyBoardWaveA"),
  handleCompanyBotFleet: makeSpy("handleCompanyBotFleet"),
  handleCompanyPeopleRoles: makeSpy("handleCompanyPeopleRoles"),
  handleDriveShares: makeSpy("handleDriveShares"),
  handleGoogleConnectionCallback: makeSpy("handleGoogleConnectionCallback"),
  handleHostChatMemory: makeSpy("handleHostChatMemory"),
  handleHostChats: makeSpy("handleHostChats"),
  handleHostContacts: makeSpy("handleHostContacts"),
  handleHostDiscovery: makeSpy("handleHostDiscovery"),
  handleHostFiles: makeSpy("handleHostFiles"),
  handleHostGoogle: makeSpy("handleHostGoogle"),
  handleHostGoogleDriveIndexCheck: makeSpy("handleHostGoogleDriveIndexCheck"),
  handleHostGoogleDriveIndexToken: makeSpy("handleHostGoogleDriveIndexToken"),
  handleHostMatrixToken: makeSpy("handleHostMatrixToken"),
  handleHostProfiles: makeSpy("handleHostProfiles"),
  handleHostT3McpServers: makeSpy("handleHostT3McpServers"),
  handleHostWorkBundle: makeSpy("handleHostWorkBundle"),
  handleHostWorkEnrollments: makeSpy("handleHostWorkEnrollments"),
  handleHostWorkSelection: makeSpy("handleHostWorkSelection"),
  handleHostWorkSettlements: makeSpy("handleHostWorkSettlements"),
  handleHostWorkSubscriptions: makeSpy("handleHostWorkSubscriptions"),
  handleMatrixChatMemory: makeSpy("handleMatrixChatMemory"),
  handleMatrixCompanyBoardExecutionHost: makeSpy("handleMatrixCompanyBoardExecutionHost"),
  handleMatrixCompanyHost: makeSpy("handleMatrixCompanyHost"),
  handleMatrixCompanyHostBinding: makeSpy("handleMatrixCompanyHostBinding"),
  handleMatrixCompanyHostHealth: makeSpy("handleMatrixCompanyHostHealth"),
  handleMatrixCompanyHostPeople: makeSpy("handleMatrixCompanyHostPeople"),
  handleMatrixCompanyHostRooms: makeSpy("handleMatrixCompanyHostRooms"),
  handleMatrixCompanyHostSource: makeSpy("handleMatrixCompanyHostSource"),
  handleMatrixCompanyHostTurn: makeSpy("handleMatrixCompanyHostTurn"),
  handleMatrixCompanyHostRelay: makeSpy("handleMatrixCompanyHostRelay"),
  handleMatrixCompanyWork: makeSpy("handleMatrixCompanyWork"),
  handleMatrixContacts: makeSpy("handleMatrixContacts"),
  handleMatrixDomain: makeSpy("handleMatrixDomain"),
  handleMatrixWorkMobileSync: makeSpy("handleMatrixWorkMobileSync"),
  handleMatrixWorkPhone: makeSpy("handleMatrixWorkPhone"),
}));

import { MATRIX_V1_ROUTES, type MatrixV1HttpMethod } from "@/lib/matrix-v1-router";
import * as rootCatchAll from "./route";
import * as cloudHostCatchAll from "../cloud/host/[...path]/route";

const UUID = "7c9e6679-7425-40de-944b-e07fc1f90ae7";
const SAMPLES: Record<string, string | string[]> = {
  assistantId: UUID, botId: UUID, routineId: UUID, deviceServiceId: UUID,
  companyId: UUID, projectId: UUID, channelId: UUID, fileId: UUID, postId: UUID,
  cardId: UUID, proposalId: UUID, invitationId: UUID, linkId: UUID, orderId: UUID,
  taskId: UUID, runId: UUID, conversationId: UUID, entitlementId: UUID,
  purchaseId: UUID, grantId: UUID, captureId: UUID, requestId: UUID, moveId: UUID,
  contactId: UUID, memberRef: "A".repeat(43), id: UUID, sha256: "ab".repeat(32),
  slug: "moon", generation: "2", roomId: "!peer:atumplatform.com",
  sessionId: UUID, phoneId: UUID,
};

function sampleActionFor(template: string): string | string[] {
  if (template === "cloud/host/chat-memory/[...action]") return ["effect", "open"];
  if (template === "companies/[companyId]/[action]") return "leave";
  if (template === "companies/[companyId]/channels/[channelId]/[action]") return "join";
  if (template === "companies/[companyId]/invitations/[invitationId]/[action]") return "accept";
  if (template === "invite-links/[action]") return "preview";
  return "test-action";
}

function wireHeadersFor(template: string): Record<string, string> {
  if (template === "companies/[companyId]/[action]") return { "Atum-Company-Wire": "1.1" };
  if (template === "companies/[companyId]/administration") return { "Atum-Company-Wire": "1.3" };
  if (template === "companies/[companyId]/email-invitations") return { "Atum-Company-Wire": "1.9" };
  if (template === "companies/[companyId]/email-invitations/[invitationId]") return { "Atum-Company-Wire": "1.9", "Atum-Company-Invites": "2" };
  if (template === "companies/[companyId]/invitations/[invitationId]/[action]") return { "Atum-Company-Wire": "1.3" };
  if (template === "companies/[companyId]/invite-links" || template === "companies/[companyId]/invite-links/[linkId]/revoke") return { "Atum-Company-Wire": "1.2" };
  if (template === "companies/[companyId]/member-add") return { "Atum-Company-Wire": "1.12" };
  if (template === "companies/[companyId]/ownership/transfer") return { "Atum-Company-Wire": "1.3" };
  if (template === "companies/[companyId]/wallet" || template.startsWith("companies/[companyId]/wallet/")) return { "X-Atum-Company-Funding": "2" };
  if (template === "company-invitations") return { "Atum-Company-Wire": "1.6" };
  if (template === "email-invitations/claim") return { "Atum-Company-Wire": "1.9" };
  if (template === "invite-links/[action]") return { "Atum-Company-Wire": "1.2" };
  return {};
}

// Ground truth from the 285 pre-collapse routes, plus the scoped Work relay.
const EXPECTED_PARITY: Record<string, Record<string, { fn: string; args: unknown[] }>> = {
  "account/deletion": {
    "GET": {
      "fn": "handleAccountDeletion",
      "args": []
    },
    "POST": {
      "fn": "handleAccountDeletion",
      "args": []
    }
  },
  "agent-profiles": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "agent-profiles"
      ]
    }
  },
  "agents": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "agents"
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "agents"
      ]
    }
  },
  "agents/[assistantId]": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "renew"
        }
      ]
    },
    "DELETE": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "retire"
        }
      ]
    }
  },
  "agents/[assistantId]/access-policy": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "access-policy"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "access-policy"
        }
      ]
    }
  },
  "agents/[assistantId]/answering": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "answering"
        }
      ]
    }
  },
  "agents/[assistantId]/audience": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "audience",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "settings"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "audience",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "settings"
        }
      ]
    }
  },
  "agents/[assistantId]/audience/preview": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "audience",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "preview"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "audience",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "preview"
        }
      ]
    }
  },
  "agents/[assistantId]/audience/proposals": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "audience",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "proposals"
        }
      ]
    }
  },
  "agents/[assistantId]/audience/proposals/[proposalId]/approve": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "audience",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "approve",
          "cardId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/audience/proposals/[proposalId]/decline": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "audience",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "decline",
          "cardId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/audience/requests": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "audience",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "requests"
        }
      ]
    }
  },
  "agents/[assistantId]/audience/requests/[requestId]/reply": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "audience",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "reply",
          "cardId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/avatar": {
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "avatar"
        }
      ]
    }
  },
  "agents/[assistantId]/background-sweep": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "background-sweep"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "background-sweep"
        }
      ]
    }
  },
  "agents/[assistantId]/background-sweep/executor": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "background-sweep-executor"
        }
      ]
    }
  },
  "agents/[assistantId]/browser-import/erase-acknowledgements": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "browser-import-erase-acknowledgements"
        }
      ]
    }
  },
  "agents/[assistantId]/browser-import/erases": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "browser-import-erases"
        }
      ]
    }
  },
  "agents/[assistantId]/browser-import/recipient-key": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "browser-import-recipient-key"
        }
      ]
    }
  },
  "agents/[assistantId]/browser-import/removal-acknowledgements": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "browser-import-removal-acknowledgements"
        }
      ]
    }
  },
  "agents/[assistantId]/browser-import/removals": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "browser-import-removals"
        }
      ]
    }
  },
  "agents/[assistantId]/browser-import/transfers": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "browser-import-transfers"
        }
      ]
    }
  },
  "agents/[assistantId]/computer": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "computer"
        }
      ]
    }
  },
  "agents/[assistantId]/contacts/block": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "contacts-block"
        }
      ]
    }
  },
  "agents/[assistantId]/contacts/blocks": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "contacts-blocks"
        }
      ]
    }
  },
  "agents/[assistantId]/contacts/unblock": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "contacts-unblock"
        }
      ]
    }
  },
  "agents/[assistantId]/daily-cap-notice": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "daily-cap-notice"
        }
      ]
    }
  },
  "agents/[assistantId]/definition": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "definition"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "definition"
        }
      ]
    }
  },
  "agents/[assistantId]/execution-policy": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "execution-policy"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "execution-policy"
        }
      ]
    }
  },
  "agents/[assistantId]/execution-status": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "execution-status"
        }
      ]
    }
  },
  "agents/[assistantId]/google-latch": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "google-latch"
        }
      ]
    }
  },
  "agents/[assistantId]/google-token": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "google-token"
        }
      ]
    }
  },
  "agents/[assistantId]/guests": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "guests"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "guests"
        }
      ]
    }
  },
  "agents/[assistantId]/guests/intro": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "guests-intro"
        }
      ]
    }
  },
  "agents/[assistantId]/home": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home"
        }
      ]
    }
  },
  "agents/[assistantId]/home/catalogs": {
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-catalogs"
        }
      ]
    }
  },
  "agents/[assistantId]/home/catalogs/[deviceServiceId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-catalog",
          "deviceServiceId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/home/checkpoints": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-checkpoints"
        }
      ]
    }
  },
  "agents/[assistantId]/home/drain": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-drain"
        }
      ]
    }
  },
  "agents/[assistantId]/home/imports": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-imports"
        }
      ]
    }
  },
  "agents/[assistantId]/home/imports/[moveId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-import",
          "moveId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/home/key": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-key"
        }
      ]
    }
  },
  "agents/[assistantId]/home/model-choice/application": {
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-model-application"
        }
      ]
    }
  },
  "agents/[assistantId]/home/moves": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-moves"
        }
      ]
    }
  },
  "agents/[assistantId]/home/owner": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-owner"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-owner"
        }
      ]
    }
  },
  "agents/[assistantId]/home/owner/model-choice": {
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-owner-model-choice"
        }
      ]
    }
  },
  "agents/[assistantId]/home/owner/model-choice/application": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-owner-model-application"
        }
      ]
    }
  },
  "agents/[assistantId]/home/owner/moves": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-owner-moves"
        }
      ]
    },
    "DELETE": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-owner-moves"
        }
      ]
    }
  },
  "agents/[assistantId]/home/owner/moves/[moveId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-owner-progress",
          "moveId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/home/owner/preflight": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-owner-preflight"
        }
      ]
    }
  },
  "agents/[assistantId]/home/readiness": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "home-readiness"
        }
      ]
    }
  },
  "agents/[assistantId]/memory": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "memory"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "memory"
        }
      ]
    }
  },
  "agents/[assistantId]/model-choice": {
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "model-choice"
        }
      ]
    }
  },
  "agents/[assistantId]/model-daily-cap": {
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "model-daily-cap"
        }
      ]
    }
  },
  "agents/[assistantId]/model-destinations": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "model-destinations"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "model-destinations"
        }
      ]
    }
  },
  "agents/[assistantId]/models": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "models"
        }
      ]
    }
  },
  "agents/[assistantId]/peer-bots": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "peer-bots"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "peer-bots"
        }
      ]
    }
  },
  "agents/[assistantId]/peer-bots/[roomId]": {
    "PATCH": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "peer-bots-room",
          "roomId": "!peer:atumplatform.com"
        }
      ]
    }
  },
  "agents/[assistantId]/peer-bots/[roomId]/accept": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "peer-bots-accept",
          "roomId": "!peer:atumplatform.com"
        }
      ]
    }
  },
  "agents/[assistantId]/peer-bots/[roomId]/revoke": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "peer-bots-revoke",
          "roomId": "!peer:atumplatform.com"
        }
      ]
    }
  },
  "agents/[assistantId]/pet": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "pet"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "pet"
        }
      ]
    }
  },
  "agents/[assistantId]/pets": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "pets",
          "action": "catalog",
          "assistantId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/pets/visit": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "pets",
          "action": "visit",
          "assistantId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/presentation": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "presentation"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "presentation"
        }
      ]
    }
  },
  "agents/[assistantId]/routines": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "routines"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "routines"
        }
      ]
    }
  },
  "agents/[assistantId]/routines/[routineId]/runs": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "routine-runs",
          "routineId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/service-status": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "service-status"
        }
      ]
    }
  },
  "agents/[assistantId]/skills/[sha256]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "skill",
          "sha256": "abababababababababababababababababababababababababababababababab"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "skill",
          "sha256": "abababababababababababababababababababababababababababababababab"
        }
      ]
    }
  },
  "agents/[assistantId]/source-authority": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "source-authority"
        }
      ]
    }
  },
  "agents/[assistantId]/source-gates": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "source-gates"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "source-gates"
        }
      ]
    }
  },
  "agents/[assistantId]/strangers": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "strangers"
        }
      ]
    }
  },
  "agents/[assistantId]/strangers/[sessionId]/approve": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "strangers-approve",
          "sessionId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/strangers/[sessionId]/block": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "strangers-block",
          "sessionId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/strangers/[sessionId]/unblock": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "strangers-unblock",
          "sessionId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/attribution": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "agent-attribution"
      ]
    }
  },
  "agents/lifecycle": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "agent-lifecycle"
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "agent-lifecycle"
      ]
    }
  },
  "agents/model-bootstrap": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "agent-model-bootstrap"
      ]
    }
  },
  "aliases/accept": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "alias",
          "action": "accept"
        }
      ]
    }
  },
  "aliases/check": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "alias",
          "action": "check"
        }
      ]
    }
  },
  "aliases/claim": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "alias",
          "action": "claim"
        }
      ]
    }
  },
  "aliases/contacts": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "alias",
          "action": "contacts"
        }
      ]
    }
  },
  "aliases/current": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "alias",
          "action": "current"
        }
      ]
    }
  },
  "aliases/invite": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "alias",
          "action": "invite"
        }
      ]
    }
  },
  "aliases/lookup": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "alias",
          "action": "lookup"
        }
      ]
    }
  },
  "aliases/rename": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "alias",
          "action": "rename"
        }
      ]
    }
  },
  "aliases/search": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "alias",
          "action": "search"
        }
      ]
    }
  },
  "apps": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "apps"
      ]
    }
  },
  "apps/[slug]/bot": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "status"
        }
      ]
    }
  },
  "apps/[slug]/bot/chips": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "chips"
        }
      ]
    }
  },
  "apps/[slug]/bot/chips/dismiss": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "chips-dismiss"
        }
      ]
    }
  },
  "apps/[slug]/bot/consent": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "consent"
        }
      ]
    },
    "DELETE": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "consent"
        }
      ]
    }
  },
  "apps/[slug]/bot/intake": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "intake"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "intake"
        }
      ]
    }
  },
  "apps/[slug]/bot/intake/authority": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "intake-authority"
        }
      ]
    }
  },
  "apps/[slug]/bot/intake/complete": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "intake-complete"
        }
      ]
    }
  },
  "apps/[slug]/bot/intake/setup": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "intake-setup"
        }
      ]
    }
  },
  "apps/[slug]/bot/outcome": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "outcome"
        }
      ]
    }
  },
  "apps/[slug]/connect": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app",
          "slug": "moon",
          "action": "connect"
        }
      ]
    }
  },
  "apps/[slug]/connection": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app",
          "slug": "moon",
          "action": "connection"
        }
      ]
    }
  },
  "apps/[slug]/launch": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app",
          "slug": "moon",
          "action": "launch"
        }
      ]
    }
  },
  "apps/[slug]/manifest": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app",
          "slug": "moon",
          "action": "manifest"
        }
      ]
    }
  },
  "apps/[slug]/panel-link": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app",
          "slug": "moon",
          "action": "panel-link"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app",
          "slug": "moon",
          "action": "panel-link"
        }
      ]
    }
  },
  "apps/[slug]/proxy": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-proxy",
          "slug": "moon",
          "action": "executor"
        }
      ]
    },
    "DELETE": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-proxy",
          "slug": "moon",
          "action": "executor"
        }
      ]
    }
  },
  "apps/[slug]/proxy/invocations": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-proxy",
          "slug": "moon",
          "action": "invocation"
        }
      ]
    }
  },
  "apps/[slug]/proxy/turns": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-proxy",
          "slug": "moon",
          "action": "turn"
        }
      ]
    }
  },
  "assistant": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "assistant"
      ]
    }
  },
  "auth/matrix-binding": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "matrix-binding"
      ]
    }
  },
  "chat-memory": {
    "GET": {
      "fn": "handleMatrixChatMemory",
      "args": []
    },
    "PUT": {
      "fn": "handleMatrixChatMemory",
      "args": []
    }
  },
  "chatgpt-relay": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "chatgpt-relay"
      ]
    }
  },
  "chatgpt-relay/disable": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "chatgpt-relay",
          "action": "disable"
        }
      ]
    }
  },
  "chatgpt-relay/enable": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "chatgpt-relay",
          "action": "enable"
        }
      ]
    }
  },
  "chats": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "chats"
      ]
    }
  },
  "cloud/host/chat-memory/[...action]": {
    "POST": {
      "fn": "handleHostChatMemory",
      "args": [
        [
          "effect",
          "open"
        ]
      ]
    }
  },
  "cloud/host/chats": {
    "POST": {
      "fn": "handleHostChats",
      "args": []
    }
  },
  "cloud/host/company": {
    "POST": {
      "fn": "handleMatrixCompanyHost",
      "args": []
    }
  },
  "cloud/host/company/binding": {
    "POST": {
      "fn": "handleMatrixCompanyHostBinding",
      "args": []
    }
  },
  "cloud/host/company/board-execution": {
    "POST": {
      "fn": "handleMatrixCompanyBoardExecutionHost",
      "args": []
    }
  },
  "cloud/host/company/health": {
    "POST": {
      "fn": "handleMatrixCompanyHostHealth",
      "args": []
    }
  },
  "cloud/host/company/people": {
    "POST": {
      "fn": "handleMatrixCompanyHostPeople",
      "args": []
    }
  },
  "cloud/host/company/rooms": {
    "POST": {
      "fn": "handleMatrixCompanyHostRooms",
      "args": []
    }
  },
  "cloud/host/company/source": {
    "POST": {
      "fn": "handleMatrixCompanyHostSource",
      "args": []
    }
  },
  "cloud/host/company/turn": {
    "POST": {
      "fn": "handleMatrixCompanyHostTurn",
      "args": []
    }
  },
  "cloud/host/company/relay": {
    "POST": {
      "fn": "handleMatrixCompanyHostRelay",
      "args": []
    }
  },
  "cloud/host/contacts": {
    "POST": {
      "fn": "handleHostContacts",
      "args": []
    }
  },
  "cloud/host/discovery/apps": {
    "POST": {
      "fn": "handleHostDiscovery",
      "args": [
        "apps"
      ]
    }
  },
  "cloud/host/discovery/store": {
    "POST": {
      "fn": "handleHostDiscovery",
      "args": [
        "store"
      ]
    }
  },
  "cloud/host/files": {
    "POST": {
      "fn": "handleHostFiles",
      "args": []
    }
  },
  "cloud/host/google-drive-index/check": {
    "POST": {
      "fn": "handleHostGoogleDriveIndexCheck",
      "args": []
    }
  },
  "cloud/host/google-drive-index/token": {
    "POST": {
      "fn": "handleHostGoogleDriveIndexToken",
      "args": []
    }
  },
  "cloud/host/google-token": {
    "POST": {
      "fn": "handleHostGoogle",
      "args": []
    }
  },
  "cloud/host/matrix-token": {
    "POST": {
      "fn": "handleHostMatrixToken",
      "args": []
    }
  },
  "cloud/host/profiles": {
    "POST": {
      "fn": "handleHostProfiles",
      "args": []
    }
  },
  "cloud/host/t3-mcp-servers": {
    "POST": {
      "fn": "handleHostT3McpServers",
      "args": []
    }
  },
  "cloud/host/work-bundle": {
    "POST": {
      "fn": "handleHostWorkBundle",
      "args": []
    }
  },
  "cloud/host/work-enrollments": {
    "POST": {
      "fn": "handleHostWorkEnrollments",
      "args": []
    }
  },
  "cloud/host/work-selection": {
    "POST": {
      "fn": "handleHostWorkSelection",
      "args": []
    }
  },
  "cloud/host/work-settlements": {
    "POST": {
      "fn": "handleHostWorkSettlements",
      "args": []
    }
  },
  "cloud/host/work-subscriptions": {
    "POST": {
      "fn": "handleHostWorkSubscriptions",
      "args": []
    }
  },
  "companies": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "list"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "create"
        }
      ]
    }
  },
  "companies/[companyId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "read",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/agents": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "store-agents",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/ai": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "company-ai-view",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "company-ai-configure",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/ai/profile": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "company-ai-profile",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "company-ai-profile",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/ai/tasks/[taskId]/stop": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "company-ai-stop",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "taskId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/board": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "board-list",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/board/cards/[cardId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "board-card",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "cardId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/board/cards/[cardId]/activity": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "board-activity",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "cardId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/board/cards/[cardId]/executions": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "board-executions",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "cardId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "board-executions",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "cardId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/board/commands": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "board-command",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/board/execution-capability": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "board-execution-capability",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/board/revision": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "board-revision",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/board/search": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "board-search",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/board/wave-a": {
    "POST": {
      "fn": "handleCompanyBoardWaveA",
      "args": [
        "7c9e6679-7425-40de-944b-e07fc1f90ae7"
      ]
    }
  },
  "companies/[companyId]/bot-profile": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "company-bot-profile",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "company-bot-profile",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/bot-profile/handle": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "company-bot-handle",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/bot-profile/handle/check": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "company-bot-handle-check",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/bots": {
    "GET": {
      "fn": "handleCompanyBotFleet",
      "args": [
        "fleet",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleCompanyBotFleet",
      "args": [
        "fleet",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/bots/[botId]": {
    "PATCH": {
      "fn": "handleCompanyBotFleet",
      "args": [
        "bot",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "botId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "DELETE": {
      "fn": "handleCompanyBotFleet",
      "args": [
        "bot",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "botId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/bots/[botId]/channels": {
    "POST": {
      "fn": "handleCompanyBotFleet",
      "args": [
        "channels",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "botId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "DELETE": {
      "fn": "handleCompanyBotFleet",
      "args": [
        "channels",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "botId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/bots/default-cos": {
    "POST": {
      "fn": "handleCompanyBotFleet",
      "args": [
        "default",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "list-channels",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "create-channel",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels/[channelId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "read-channel",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels/[channelId]/files": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "reserve-file",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels/[channelId]/files/[fileId]/download": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "download-file",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "fileId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels/[channelId]/files/[fileId]/publish": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "publish-file",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "fileId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels/[channelId]/files/by-request/[requestId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "status-file",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "requestId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels/[channelId]/leads": {
    "POST": {
      "fn": "handleCompanyBotFleet",
      "args": [
        "leads",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "DELETE": {
      "fn": "handleCompanyBotFleet",
      "args": [
        "leads",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels/[channelId]/members": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "channel-members",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "channel-members",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels/[channelId]/moderation": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "team-space-moderation",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "team-space-moderation",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels/browse": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "browse-channels",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/conversations": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "conversation-directory",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "conversation-open",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/conversations/[conversationId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "conversation-read",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "conversationId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/conversations/[conversationId]/convert": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "conversation-convert",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "conversationId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/conversations/[conversationId]/expand": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "conversation-expand",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "conversationId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/conversations/[conversationId]/hidden": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "conversation-hidden",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "conversationId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/files/[fileId]/download-grant": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "download-grant-file-v12",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "fileId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/files/[fileId]/preview": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "preview-file-v12",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "fileId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/files/[fileId]/publish": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "publish-file-v12",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "fileId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/files/[fileId]/status": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "status-file-v12",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "fileId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/files/reserve": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "reserve-file-v12",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/onboarding": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "onboarding-status",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "onboarding-retry",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/people-roles": {
    "GET": {
      "fn": "handleCompanyPeopleRoles",
      "args": [
        "people-roles",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/people/[memberRef]/description": {
    "PATCH": {
      "fn": "handleCompanyPeopleRoles",
      "args": [
        "description",
        {
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "memberRef": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        }
      ]
    }
  },
  "companies/[companyId]/private-cos": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "private-cos-view",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "private-cos-ensure",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/private-cos/budget": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "private-cos-budget",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/private-cos/profile": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "private-cos-profile",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "private-cos-profile",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/private-cos/runs/[runId]/receipt": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "private-cos-receipt",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "taskId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/private-cos/runs/[runId]/stop": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "private-cos-stop",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "taskId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/private-cos/spend": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "private-cos-spend",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/projects/[projectId]/brain/tasks/[cardId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "project-brain-task",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "projectId": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "cardId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/projects/[projectId]/brief": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "project-brief",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "projectId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/projects/[projectId]/brief/corrections": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "project-brief-correction",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "projectId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/projects/[projectId]/reader": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "project-reader",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "projectId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/search": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "team-space-search",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/store/catalog": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "store-catalog",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/store/entitlements": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "store-entitlements",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/store/entitlements/[entitlementId]/cancel": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "store-cancel",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "storeId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/store/purchases": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "store-purchases",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/store/purchases/[purchaseId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "store-purchase",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "storeId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/store/receipts": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "store-receipts",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/theme": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "workspace-theme",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "workspace-theme",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/work": {
    "GET": {
      "fn": "handleMatrixCompanyWork",
      "args": [
        {
          "kind": "summary",
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/work/actions": {
    "GET": {
      "fn": "handleMatrixCompanyWork",
      "args": [
        {
          "kind": "actions",
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/work/assertion": {
    "POST": {
      "fn": "handleMatrixCompanyWork",
      "args": [
        {
          "kind": "assertion",
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/work/host": {
    "PATCH": {
      "fn": "handleMatrixCompanyWork",
      "args": [
        {
          "kind": "host-authority",
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "DELETE": {
      "fn": "handleMatrixCompanyWork",
      "args": [
        {
          "kind": "host-release",
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/work/host/abandon": {
    "POST": {
      "fn": "handleMatrixCompanyWork",
      "args": [
        {
          "kind": "host-abandon",
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/work/host/erase": {
    "POST": {
      "fn": "handleMatrixCompanyWork",
      "args": [
        {
          "kind": "host-erase",
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/work/settings": {
    "PUT": {
      "fn": "handleMatrixCompanyWork",
      "args": [
        {
          "kind": "settings",
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/work/tickets": {
    "POST": {
      "fn": "handleMatrixCompanyWork",
      "args": [
        {
          "kind": "tickets",
          "companyId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "company-capabilities": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "company-capabilities"
        }
      ]
    }
  },
  "contacts": {
    "GET": {
      "fn": "handleMatrixContacts",
      "args": [
        "collection"
      ]
    },
    "POST": {
      "fn": "handleMatrixContacts",
      "args": [
        "collection"
      ]
    }
  },
  "contacts/[contactId]": {
    "GET": {
      "fn": "handleMatrixContacts",
      "args": [
        "item",
        {
          "contactId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "PATCH": {
      "fn": "handleMatrixContacts",
      "args": [
        "item",
        {
          "contactId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "DELETE": {
      "fn": "handleMatrixContacts",
      "args": [
        "item",
        {
          "contactId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "device-services": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "device-services"
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "device-services"
      ]
    }
  },
  "device-services/[deviceServiceId]": {
    "DELETE": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "device-service",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "device-sessions/end": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "end-device-session"
      ]
    }
  },
  "drive-shares": {
    "GET": {
      "fn": "handleDriveShares",
      "args": [
        "list"
      ]
    }
  },
  "drive-shares/[grantId]": {
    "GET": {
      "fn": "handleDriveShares",
      "args": [
        "read",
        "7c9e6679-7425-40de-944b-e07fc1f90ae7"
      ]
    }
  },
  "drive-shares/[grantId]/confirm": {
    "POST": {
      "fn": "handleDriveShares",
      "args": [
        "confirm",
        "7c9e6679-7425-40de-944b-e07fc1f90ae7"
      ]
    }
  },
  "drive-shares/[grantId]/open": {
    "POST": {
      "fn": "handleDriveShares",
      "args": [
        "open",
        "7c9e6679-7425-40de-944b-e07fc1f90ae7"
      ]
    }
  },
  "drive-shares/[grantId]/revoke": {
    "POST": {
      "fn": "handleDriveShares",
      "args": [
        "revoke",
        "7c9e6679-7425-40de-944b-e07fc1f90ae7"
      ]
    }
  },
  "drive-shares/prepare": {
    "POST": {
      "fn": "handleDriveShares",
      "args": [
        "prepare"
      ]
    }
  },
  "drive/account": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "drive-account"
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "drive-account"
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        "drive-account"
      ]
    },
    "PATCH": {
      "fn": "handleMatrixDomain",
      "args": [
        "drive-account"
      ]
    },
    "DELETE": {
      "fn": "handleMatrixDomain",
      "args": [
        "drive-account"
      ]
    },
    "HEAD": {
      "fn": "handleMatrixDomain",
      "args": [
        "drive-account"
      ]
    },
    "OPTIONS": {
      "fn": "handleMatrixDomain",
      "args": [
        "drive-account"
      ]
    }
  },
  "google/callback": {
    "GET": {
      "fn": "handleGoogleConnectionCallback",
      "args": []
    }
  },
  "google/connect": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "google-connect"
      ]
    }
  },
  "google/disconnect": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "google-disconnect"
      ]
    }
  },
  "google/status": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "google-status"
      ]
    }
  },
  "local-hermes": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "executor"
      ]
    },
    "DELETE": {
      "fn": "handleMatrixDomain",
      "args": [
        "executor"
      ]
    }
  },
  "local-hermes/capabilities": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "local-executor-capabilities"
      ]
    }
  },
  "local-hermes/group-notice": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "group-notice"
      ]
    }
  },
  "local-hermes/identity": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "agent-identity"
      ]
    }
  },
  "local-hermes/invocations": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "invocation"
      ]
    }
  },
  "local-hermes/lease": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "lease"
      ]
    }
  },
  "official-accounts": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "official-accounts"
      ]
    }
  },
  "owner-location": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "owner-location"
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        "owner-location"
      ]
    }
  },
  "pets": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "pets",
          "action": "library"
        }
      ]
    }
  },
  "pets/chat": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "pets",
          "action": "chat"
        }
      ]
    }
  },
  "pets/chat/history": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "pets",
          "action": "chat_history"
        }
      ]
    }
  },
  "pets/content/[sha256]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "pets",
          "action": "content",
          "sha256": "abababababababababababababababababababababababababababababababab"
        }
      ]
    }
  },
  "pets/personal": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "pets",
          "action": "personal"
        }
      ]
    }
  },
  "preferences/pet-roaming": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "pet-roaming"
      ]
    }
  },
  "provider-connections": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "provider-connections"
      ]
    }
  },
  "provider-connections/connect": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "provider-connections",
          "action": "connect"
        }
      ]
    }
  },
  "provider-connections/disconnect": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "provider-connections",
          "action": "disconnect"
        }
      ]
    }
  },
  "public-agents/start": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "public-agent-start"
      ]
    }
  },
  "recall": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        "recall"
      ]
    }
  },
  "store/catalog": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "store",
          "action": "catalog"
        }
      ]
    }
  },
  "store/entitlements": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "store",
          "action": "entitlements"
        }
      ]
    }
  },
  "store/entitlements/[id]/cancel": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "store",
          "action": "cancel",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "store/purchases": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "store",
          "action": "purchases"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "store",
          "action": "purchases"
        }
      ]
    }
  },
  "store/purchases/[id]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "store",
          "action": "purchase",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "store/tasks": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "store",
          "action": "tasks"
        }
      ]
    }
  },
  "store/topups": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "proton-checkout",
          "action": "catalog"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "proton-checkout",
          "action": "create"
        }
      ]
    }
  },
  "store/topups/[id]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "proton-checkout",
          "action": "order",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "wallet": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "wallet"
      ]
    }
  },
  "wallet/history": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        "wallet-history"
      ]
    }
  },
  "work/mobile-sync/assertion": {
    "POST": {
      "fn": "handleMatrixWorkMobileSync",
      "args": [
        "assertion"
      ]
    }
  },
  "work/mobile-sync/hosts": {
    "GET": {
      "fn": "handleMatrixWorkMobileSync",
      "args": [
        "hosts"
      ]
    }
  },
  "work/pet": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "work",
          "action": "pet"
        }
      ]
    },
    "PUT": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "work",
          "action": "pet"
        }
      ]
    }
  },
  "work/pets": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "work",
          "action": "pets"
        }
      ]
    }
  },
  "work/pets/visit": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "work",
          "action": "pets-visit"
        }
      ]
    }
  },
  "work/phone/[phoneId]/assertion": {
    "POST": {
      "fn": "handleMatrixWorkPhone",
      "args": [
        {
          "kind": "assertion",
          "phoneId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "work/phone/[phoneId]/hosts": {
    "GET": {
      "fn": "handleMatrixWorkPhone",
      "args": [
        {
          "kind": "hosts",
          "phoneId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "work/phone/registration": {
    "POST": {
      "fn": "handleMatrixWorkPhone",
      "args": [
        {
          "kind": "registration"
        }
      ]
    }
  },
  "work/phone/registration/[phoneId]": {
    "DELETE": {
      "fn": "handleMatrixWorkPhone",
      "args": [
        {
          "kind": "registration-item",
          "phoneId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "agents/[assistantId]/jobs/fire": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "job-fire"
        }
      ]
    }
  },
  "agents/[assistantId]/jobs/grant": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "job-grant"
        }
      ]
    }
  },
  "agents/[assistantId]/jobs/occurrence": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "job-occurrence"
        }
      ]
    }
  },
  "agents/[assistantId]/jobs/snapshot": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "agent",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "action": "job-snapshot"
        }
      ]
    }
  },
  "apps/[slug]/bot/start": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "app-bot",
          "slug": "moon",
          "action": "start"
        }
      ]
    }
  },
  "companies/[companyId]/[action]": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "leave",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/administration": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "admin-read",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/channels/[channelId]/[action]": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "join-channel",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "channelId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/email-invitations": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "email-invitation-create",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/email-invitations/[invitationId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "email-invitation-status",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "invitationId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/invitations/[invitationId]/[action]": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "invitation-accept",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "invitationId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/invite-links": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "invite-link-list",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "invite-link-create",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/invite-links/[linkId]/revoke": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "invite-link-revoke",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "linkId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/member-add": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "member-add-readiness",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    },
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "member-add",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/ownership/transfer": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "ownership-transfer",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/wallet": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "wallet-v2",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/wallet/fund": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "wallet-fund-v2",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/wallet/orders": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "wallet-order-create-v2",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/wallet/orders/[orderId]": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "wallet-order-v2",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7",
          "orderId": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "companies/[companyId]/wallet/packs": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "wallet-packs-v2",
          "id": "7c9e6679-7425-40de-944b-e07fc1f90ae7"
        }
      ]
    }
  },
  "company-invitations": {
    "GET": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "invitation-self-directory"
        }
      ]
    }
  },
  "email-invitations/claim": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "email-invitation-claim"
        }
      ]
    }
  },
  "invite-links/[action]": {
    "POST": {
      "fn": "handleMatrixDomain",
      "args": [
        {
          "kind": "company",
          "action": "invite-link-preview"
        }
      ]
    }
  }
};

const FENCED_APP_REVIEW_ROUTES = [
  "agents/[assistantId]/sources/route.ts",
  "team-space/capabilities/route.ts",
  "team-space/bridge/route.ts",
  "companies/[companyId]/scheduled-posts/route.ts",
  "companies/[companyId]/scheduled-posts/[postId]/route.ts",
  "companies/[companyId]/scheduled-posts/[postId]/cancel/route.ts",
  "companies/[companyId]/projects/[projectId]/sources/route.ts",
  "companies/[companyId]/files/search/route.ts",
  "store/apple/products/route.ts",
  "store/apple/account-token/route.ts",
  "store/apple/transactions/route.ts",
] as const;

const PRESERVED_CUSTOM_ROUTES = [
  "app-bots/host/[...path]/route.ts",
  "apps/[slug]/disconnect/route.ts",
  "apps/[slug]/connect/confirm/route.ts",
  "agents/[assistantId]/home/publications/route.ts",
  "agents/[assistantId]/home/checkpoints/[generation]/archive/route.ts",
  "cloud/[...path]/route.ts",
  "cloud/controller/[...path]/route.ts",
  "cloud/controller-keys/route.ts",
  "looks/gallery/route.ts",
  "look-assets/[sha256]/route.ts",
  "companies/[companyId]/base-mac/route.ts",
  "me/route.ts",
] as const;

const ALL_VERBS: readonly MatrixV1HttpMethod[] = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"];

describe("/api/matrix/v1/[...path] route-table parity (W6)", () => {
  beforeEach(() => {
    calls.length = 0;
    nextResponseRef.current = null;
    vi.stubEnv("ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN", "verifier-token");
  });

  it("dispatches all 286 routes and 347 path+verb pairs to their exact matrix-domain-server handler and args", async () => {
    expect(MATRIX_V1_ROUTES.length).toBe(286);
    expect(Object.keys(EXPECTED_PARITY).length).toBe(286);

    let verifiedPairs = 0;
    for (const spec of MATRIX_V1_ROUTES) {
      const expectedVerbs = EXPECTED_PARITY[spec.template];
      expect(expectedVerbs, `Missing parity expectation for ${spec.template}`).toBeDefined();
      expect([...spec.methods].sort()).toEqual(Object.keys(expectedVerbs!).sort());

      const segs = spec.template.split("/").flatMap((seg) => {
        const catchAll = /^\[\.\.\.(\w+)\]$/.exec(seg);
        if (catchAll) return sampleActionFor(spec.template) as string[];
        const dyn = /^\[(\w+)\]$/.exec(seg);
        if (dyn) {
          const name = dyn[1]!;
          return [name === "action" ? (sampleActionFor(spec.template) as string) : (SAMPLES[name] as string)];
        }
        return [seg];
      });

      const isCloudHost = segs[0] === "cloud" && segs[1] === "host";
      const mod = isCloudHost ? cloudHostCatchAll : rootCatchAll;
      const catchAllPath = isCloudHost ? segs.slice(2) : segs;
      const headers = wireHeadersFor(spec.template);

      for (const verb of spec.methods) {
        calls.length = 0;
        const req = new Request(`https://api.atum.test/api/matrix/v1/${segs.join("/")}`, { method: verb, headers });
        const res = await mod[verb](req, { params: Promise.resolve({ path: catchAllPath }) });
        expect(res.status, `${verb} ${spec.template}`).toBe(200);
        expect(calls, `${verb} ${spec.template}`).toEqual([expectedVerbs![verb]]);
        verifiedPairs += 1;
      }

      // Unsupported verbs return 405 with Allow header (excluding auto-HEAD on GET routes and auto-OPTIONS)
      const unsupported = ALL_VERBS.filter(
        (v) => !spec.methods.includes(v) && v !== "OPTIONS" && !(v === "HEAD" && spec.methods.includes("GET")),
      );
      if (unsupported.length > 0) {
        const badVerb = unsupported[0]!;
        calls.length = 0;
        const req = new Request(`https://api.atum.test/api/matrix/v1/${segs.join("/")}`, { method: badVerb, headers });
        const res = await mod[badVerb](req, { params: Promise.resolve({ path: catchAllPath }) });
        expect(res.status, `405 check ${badVerb} ${spec.template}`).toBe(405);
        expect(res.headers.get("Allow"), `Allow header ${spec.template}`).toContain(spec.methods[0]!);
        expect(calls).toEqual([]);
      }
    }
    expect(verifiedPairs).toBe(347);
  });

  it("returns 404 for unknown paths and supports auto-HEAD and auto-OPTIONS on matched paths", async () => {
    const notFound = await rootCatchAll.GET(
      new Request("https://api.atum.test/api/matrix/v1/does-not-exist/at-all"),
      { params: Promise.resolve({ path: ["does-not-exist", "at-all"] }) },
    );
    expect(notFound.status).toBe(404);
    expect(notFound.headers.get("Cache-Control")).toBe("no-store");
    expect(await notFound.json()).toEqual({ error: "matrix_404" });

    const headRes = await rootCatchAll.HEAD(
      new Request("https://api.atum.test/api/matrix/v1/agents", { method: "HEAD" }),
      { params: Promise.resolve({ path: ["agents"] }) },
    );
    expect(headRes.status).toBe(200);
    expect(await headRes.text()).toBe("");
    expect(headRes.headers.get("X-Handler")).toBe("handleMatrixDomain");

    const optRes = await rootCatchAll.OPTIONS(
      new Request("https://api.atum.test/api/matrix/v1/agents", { method: "OPTIONS" }),
      { params: Promise.resolve({ path: ["agents"] }) },
    );
    expect(optRes.status).toBe(204);
    expect(optRes.headers.get("Allow")).toBe("GET, POST, HEAD, OPTIONS");
  });

  it("preserves wire-version refusal headers, bot/start gate, and macJobFailure wrapping", async () => {
    const missingWire = await rootCatchAll.GET(
      new Request(`https://api.atum.test/api/matrix/v1/companies/${UUID}/member-add`),
      { params: Promise.resolve({ path: ["companies", UUID, "member-add"] }) },
    );
    expect(missingWire.status).toBe(404);
    expect(missingWire.headers.get("Vary")).toBe("Atum-Company-Wire");
    expect(missingWire.headers.get("X-Content-Type-Options")).toBe("nosniff");

    vi.stubEnv("ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN", "");
    const botStart = await rootCatchAll.POST(
      new Request("https://api.atum.test/api/matrix/v1/apps/moon/bot/start", {
        method: "POST",
        headers: { authorization: "Bearer test" },
      }),
      { params: Promise.resolve({ path: ["apps", "moon", "bot", "start"] }) },
    );
    expect(botStart.status).toBe(404);
    expect(await botStart.json()).toEqual({ error: "matrix_404", details: { reason: "not_found" } });

    nextResponseRef.current = new Response(JSON.stringify({ error: "matrix_503" }), {
      status: 503,
      headers: { "Content-Type": "application/json" },
    });
    const macJob = await rootCatchAll.POST(
      new Request(`https://api.atum.test/api/matrix/v1/agents/${UUID}/jobs/fire`, { method: "POST" }),
      { params: Promise.resolve({ path: ["agents", UUID, "jobs", "fire"] }) },
    );
    expect(macJob.status).toBe(503);
    expect((await macJob.json()).profile).toBe("atum.mac-job-fire/1");
  });

  it("keeps all 11 App Review fenced routes and all 12 preserved custom/maxDuration routes untouched on disk", () => {
    const v1Root = path.resolve(__dirname, "..");
    for (const rel of [...FENCED_APP_REVIEW_ROUTES, ...PRESERVED_CUSTOM_ROUTES]) {
      expect(fs.existsSync(path.join(v1Root, rel)), `Expected preserved route on disk: ${rel}`).toBe(true);
    }
  });
});
