import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { BotApiSendMessageRequestSchema } from "../src/bot-api.js";
import {
  AppIntakeAuthorityRequestSchema,
  AppIntakeAuthorityResponseSchema,
  AppIntakeFormSchema,
  AppIntakeProviderCompleteSchema,
  AppIntakeProviderRequestSchema,
  AppIntakeReceiptSchema,
  AppIntakeRedemptionResponseSchema,
  AppIntakeSetupResponseSchema,
  AppIntakeSubmitSchema,
  AppIntakeValidationErrorSchema,
  AppIntakeVerificationResponseSchema,
} from "../src/app-intake-direct.js";

const fixture = JSON.parse(readFileSync(new URL("../../../spec/app-intake-direct/v1/fixtures.json", import.meta.url), "utf8"));

describe("provider-owned intake vectors", () => {
  it("accepts the provider-facing form, schema revision and a different app's field vocabulary", () => {
    const moon = AppIntakeFormSchema.parse(fixture.moon_form);
    const updated = AppIntakeFormSchema.parse(fixture.moon_schema_changed);
    const other = AppIntakeFormSchema.parse(fixture.alternate_form);
    expect(updated.binding).toEqual(moon.binding);
    expect(updated.schema_revision).not.toBe(moon.schema_revision);
    expect(updated.fields.at(-1)).toMatchObject({ options: expect.arrayContaining([{ value: "unspecified", label: "Không muốn trả lời" }]) });
    expect(other.binding.app_version_id).not.toBe(moon.binding.app_version_id);
    expect(other.fields.map(field => field.name)).toEqual(["focus", "daily_time"]);
    expect(AppIntakeSubmitSchema.parse(fixture.provider_submission)).toEqual(fixture.provider_submission);
    expect(AppIntakeValidationErrorSchema.parse(fixture.provider_validation_error)).toEqual(fixture.provider_validation_error);
  });

  it("accepts the Moon Bot API welcome button without interpreting it as a native notice", () => {
    const welcome = { chat_id: 42, text: "Đăng nhập Moon", reply_markup: {
      inline_keyboard: [[{ text: "Đăng nhập Moon", url: "https://moon.example/atum/bot-link" }]],
    } };
    expect(BotApiSendMessageRequestSchema.safeParse(welcome).success).toBe(true);
    expect(BotApiSendMessageRequestSchema.safeParse({
      ...welcome, notice: { code: "needs_intake", action: { kind: "open_setup", app: "moon" } },
    }).success).toBe(false);
  });

  it("keeps every Atum request and response closed to answer values", () => {
    const wire = [
      [AppIntakeSetupResponseSchema, fixture.setup_responses[2]],
      [AppIntakeAuthorityRequestSchema, fixture.authority_request],
      [AppIntakeAuthorityResponseSchema, fixture.authority_response],
      [AppIntakeProviderRequestSchema, fixture.provider_request],
      [AppIntakeVerificationResponseSchema, fixture.provider_verification],
      [AppIntakeReceiptSchema, fixture.provider_attestation],
      [AppIntakeRedemptionResponseSchema, fixture.room_response],
    ] as const;
    for (const [schema, sample] of wire) {
      expect(schema.parse(sample)).toEqual(sample);
      expect(schema.safeParse({ ...sample, values: fixture.provider_submission.values }).success).toBe(false);
    }
    expect(AppIntakeProviderCompleteSchema.parse(fixture.provider_complete)).toEqual(fixture.provider_complete);
  });

  it("keeps the receipt through room recovery and rotates only a terminal Start request", () => {
    const recovery = fixture.room_pending_recovery;
    expect(recovery.terminal_start_response.state).toBe("unavailable");
    expect(recovery.new_start.requestId).not.toBe(recovery.first_start.requestId);
    expect(recovery.ambiguous_start_retry).toEqual(recovery.new_start);
    expect(recovery.start_continuation).toEqual({
      requestId: recovery.new_start.requestId, roomId: fixture.room_response.room_id,
    });
    expect(AppIntakeReceiptSchema.parse(recovery.redeem_after_start)).toEqual(fixture.provider_attestation);
  });

  it("refuses unbounded authority, a non-origin URL and duplicate provider fields", () => {
    expect(AppIntakeAuthorityResponseSchema.safeParse({ ...fixture.authority_response, origin: "broken" }).success).toBe(false);
    expect(AppIntakeAuthorityResponseSchema.safeParse({ ...fixture.authority_response, origin: "https://moon.example/path" }).success).toBe(false);
    expect(AppIntakeAuthorityResponseSchema.safeParse({
      ...fixture.authority_response, expires_at: "2026-12-04T02:05:00.001Z",
    }).success).toBe(false);
    expect(AppIntakeFormSchema.safeParse({
      ...fixture.alternate_form, fields: [...fixture.alternate_form.fields, fixture.alternate_form.fields[0]],
    }).success).toBe(false);
    expect(AppIntakeValidationErrorSchema.safeParse({ ...fixture.provider_validation_error, field: "1990-01-01" }).success).toBe(false);
  });
});
