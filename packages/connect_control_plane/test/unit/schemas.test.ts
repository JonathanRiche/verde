import { describe, expect, test } from "bun:test";
import { parse as parseYaml } from "yaml";

import { assertSchemasCompile, validateSchema } from "../../src/schemas.ts";

describe("published contract", () => {
  test("all runtime validators and OpenAPI document compile", async () => {
    expect(() => assertSchemasCompile()).not.toThrow();
    const source = await Bun.file(
      new URL("../../../../specs/control-plane/v1/openapi.yaml", import.meta.url),
    ).text();
    expect(parseYaml(source)).toMatchObject({ openapi: "3.1.0" });
  });

  test("runtime challenge requires distinct signing and encryption keys", () => {
    const signingJwk = {
      kty: "OKP",
      crv: "Ed25519",
      x: "11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo",
      kid: "test-runtime-signing-v1",
    };
    const encryptionJwk = {
      kty: "OKP",
      crv: "X25519",
      x: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
      kid: "test-runtime-encryption-v1",
    };
    const base = {
      contract_version: "1",
      request_id: "req_22222222222222222222222222222222",
      runtime_id: "0123456789abcdef0123456789abcdef",
      instance_id: "abcdef0123456789abcdef0123456789",
      runtime_signing_jwk: signingJwk,
    };
    expect(() => validateSchema("challengeRequest", base)).toThrow();
    expect(() =>
      validateSchema("challengeRequest", { ...base, runtime_encryption_jwk: signingJwk }),
    ).toThrow();
    expect(() =>
      validateSchema("challengeRequest", { ...base, runtime_encryption_jwk: encryptionJwk }),
    ).not.toThrow();
  });
});
