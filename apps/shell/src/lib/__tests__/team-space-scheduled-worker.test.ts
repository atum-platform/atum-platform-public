import { expect, it, vi } from "vitest";
import { sweepTeamSpaceScheduledPosts } from "../team-space-scheduled-worker.ts";

vi.mock("server-only", () => ({}));

const id = "00000000-0000-4000-8000-000000000010";
const lease = "00000000-0000-4000-8000-000000000011";
const retryLease = "00000000-0000-4000-8000-000000000012";

it("recovers a lost publish response with the next lease and settles the returned receipt", async () => {
  const rpc = vi.fn()
    .mockResolvedValueOnce([{ id, lease }])
    .mockResolvedValueOnce([{ id, lease: retryLease }])
    .mockResolvedValueOnce(true);
  const deliver = vi.fn()
    .mockRejectedValueOnce(new Error("response lost"))
    .mockResolvedValueOnce({ state: "sent", eventId: "$original" });
  expect(await sweepTeamSpaceScheduledPosts(rpc, deliver)).toEqual({ claimed: 1, sent: 0, failed: 0, retry: 1 });
  expect(rpc).toHaveBeenCalledTimes(1);
  expect(await sweepTeamSpaceScheduledPosts(rpc, deliver)).toEqual({ claimed: 1, sent: 1, failed: 0, retry: 0 });
  expect(deliver).toHaveBeenNthCalledWith(2, { id, lease: retryLease });
  expect(rpc).toHaveBeenLastCalledWith("team_space_scheduled_finish", {
    p_id: id, p_lease: retryLease, p_event: "$original", p_failure: null,
  });
});

it("settles an explicit revocation refusal without inventing a Matrix event", async () => {
  const rpc = vi.fn().mockResolvedValueOnce([{ id, lease }]).mockResolvedValueOnce(true);
  const result = await sweepTeamSpaceScheduledPosts(rpc, async () => ({ state: "failed", reason: "destination_unavailable" }));
  expect(result).toEqual({ claimed: 1, sent: 0, failed: 1, retry: 0 });
  expect(rpc).toHaveBeenLastCalledWith("team_space_scheduled_finish", {
    p_id: id, p_lease: lease, p_event: null, p_failure: "destination_unavailable",
  });
});

it("continues to a newer due draft after a full batch of transient failures", async () => {
  const older = Array.from({ length: 8 }, (_, index) => ({
    id: `00000000-0000-4000-8000-00000000010${index}`, lease,
  }));
  const rpc = vi.fn().mockResolvedValueOnce(older).mockResolvedValueOnce([{ id, lease }]).mockResolvedValueOnce(true);
  const result = await sweepTeamSpaceScheduledPosts(rpc, async row => {
    if (row.id !== id) throw new Error("retry later");
    return { state: "sent", eventId: "$later" };
  });
  expect(result).toEqual({ claimed: 9, sent: 1, failed: 0, retry: 8 });
});
