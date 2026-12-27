import { describe, expect, test } from "bun:test";

import { MemoryStore } from "../../src/memory_store.ts";
import type { AuditEvent, BootstrapRecord } from "../../src/types.ts";

const principal = { issuer: "https://idp.example.test", subject: "user-1" };

function bootstrapRecord(
  overrides: Partial<BootstrapRecord> = {},
): BootstrapRecord {
  const now = new Date("2030-01-01T00:00:00.000Z");
  return {
    grantId: `grt_${"a".repeat(32)}`,
    requestId: `req_${"1".repeat(32)}`,
    requestDigest: "D".repeat(43),
    linkId: `lnk_${"9".repeat(32)}`,
    principal,
    runtimeId: "a".repeat(32),
    instanceId: "b".repeat(32),
    deviceId: `dev_${"5".repeat(32)}`,
    deviceSigningJwk: {
      kty: "OKP",
      crv: "Ed25519",
      x: "11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo",
      kid: "test-device-key-01",
    },
    deviceKeyThumbprint: "A".repeat(43),
    audience: "https://runtime.example.test",
    clientNonce: "N".repeat(43),
    scopes: ["runtime:read"],
    issuedAtSeconds: 1893456000,
    expiresAtSeconds: 1893456030,
    createdAt: now,
    ...overrides,
  };
}

const audit: AuditEvent = {
  eventId: `evt_${"e".repeat(32)}`,
  eventType: "bootstrap.issued",
  outcome: "success",
  actor: principal,
  correlationId: `cor_${"c".repeat(32)}`,
  requestId: `req_${"1".repeat(32)}`,
  runtimeId: "a".repeat(32),
  instanceId: "b".repeat(32),
  deviceId: `dev_${"5".repeat(32)}`,
  linkId: `lnk_${"9".repeat(32)}`,
  grantId: `grt_${"a".repeat(32)}`,
  occurredAt: new Date("2030-01-01T00:00:00.000Z"),
};

describe("MemoryStore.reserveBootstrap", () => {
  test("does not persist a device entry when bootstrap fails because link is unavailable", async () => {
    const store = new MemoryStore();
    await expect(
      store.reserveBootstrap(bootstrapRecord({ deviceKeyThumbprint: "A".repeat(43) }), audit),
    ).rejects.toMatchObject({ code: "link_unavailable" });

    // A subsequent attempt for the same device_id with another key must not fail
    // with device_key_mismatch because the failed attempt should not have saved it.
    await expect(
      store.reserveBootstrap(
        bootstrapRecord({
          requestId: `req_${"2".repeat(32)}`,
          deviceKeyThumbprint: "B".repeat(43),
        }),
        audit,
      ),
    ).rejects.toMatchObject({ code: "link_unavailable" });
  });
});
