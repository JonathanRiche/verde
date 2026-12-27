import { describe, expect, test } from "bun:test";

import { validateOidcUrl } from "../../src/config.ts";

describe("exact URL validation", () => {
  test("rejects normalization-prone or ambiguous configured URLs", () => {
    expect(() => validateOidcUrl(" https://id.example.test", "production", "issuer")).toThrow();
    expect(() => validateOidcUrl("https://user@id.example.test", "production", "issuer")).toThrow();
    expect(() =>
      validateOidcUrl("https://id.example.test?tenant=a", "production", "issuer"),
    ).toThrow();
    expect(() =>
      validateOidcUrl("https://id.example.test#fragment", "production", "issuer"),
    ).toThrow();
  });

  test("accepts every loopback spelling over HTTP in test mode only", () => {
    for (const host of ["127.0.0.1", "localhost", "[::1]", "[0:0:0:0:0:0:0:1]"]) {
      const url = `http://${host}:8787`;
      expect(validateOidcUrl(url, "test", "issuer").protocol).toBe("http:");
      expect(() => validateOidcUrl(url, "production", "issuer")).toThrow();
    }
    for (const host of [
      "[::2]",
      "[fe80::1]",
      "[::ffff:127.0.0.1]",
      "localhost.example.test",
      "128.0.0.1",
      "0.0.0.0",
    ]) {
      expect(() => validateOidcUrl(`http://${host}:8787`, "test", "issuer")).toThrow();
    }
  });
});
