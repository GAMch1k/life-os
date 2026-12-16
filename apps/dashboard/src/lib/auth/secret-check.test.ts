import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";
import test from "node:test";

import { symmetricEncrypt } from "better-auth/crypto";

import {
  AUTH_SECRET_DIFFERS_LOG,
  AUTH_SECRET_DOCS,
  AUTH_SECRET_FINGERPRINT_LABEL,
  AUTH_SECRET_FINGERPRINT_SETTING,
  AuthSecretWatch,
  authSecretFingerprint,
  checkAuthSecret,
} from "./secret-check";

/** Two secrets as ./setup.sh makes them (openssl rand -hex 32). */
const OLD = "0123456789abcdef".repeat(4);
const NEW = "fedcba9876543210".repeat(4);

const SETUP_SH = path.join(__dirname, "..", "..", "..", "..", "..", "setup.sh");

/** setup.sh's auth_secret_fingerprint, run by bash with the secret on stdin. */
function setupFingerprint(secret: string): string {
  const script = readFileSync(SETUP_SH, "utf8");
  const code = script.match(
    /^auth_secret_label=.*\n(?:.*\n)*?auth_secret_fingerprint\(\) \{\n(?:.*\n)*?\}\n/m,
  );
  assert.ok(code, "setup.sh has auth_secret_label and auth_secret_fingerprint");
  return execFileSync(
    "bash",
    ["-c", `set -euo pipefail\n${code[0]}auth_secret_fingerprint "$(cat)"`],
    { input: secret, encoding: "utf8" },
  ).trim();
}

test("the fingerprint is HMAC-SHA256 of the label under the secret, its first 32 hex digits", () => {
  assert.equal(
    AUTH_SECRET_FINGERPRINT_LABEL,
    "life-os auth secret fingerprint v1",
  );
  // tools/test-setup checks setup.sh against the same vector.
  assert.equal(authSecretFingerprint(OLD), "df79f46bbb0819bebb8eeb5257b25469");
  assert.match(authSecretFingerprint(NEW), /^[0-9a-f]{32}$/);
  assert.notEqual(authSecretFingerprint(NEW), authSecretFingerprint(OLD));
  // One-way: nothing of the secret is in it.
  for (const part of [OLD.slice(0, 8), OLD.slice(-8)]) {
    assert.ok(!authSecretFingerprint(OLD).includes(part));
  }
});

test("./setup.sh computes the same fingerprint", () => {
  const secrets = [
    OLD,
    NEW,
    randomBytes(32).toString("hex"),
    randomBytes(48).toString("base64"),
    // Longer than SHA-256's block: hashed first, by both.
    randomBytes(100).toString("hex"),
    "6".repeat(64),
    `a$b"c'd\\e f`,
  ];
  for (const secret of secrets) {
    assert.equal(setupFingerprint(secret), authSecretFingerprint(secret));
  }
  // The Dashboard reads LIFE_OS_AUTH_SECRET without the spaces around it,
  // and so does setup.sh.
  assert.equal(setupFingerprint(`  ${OLD}\t `), authSecretFingerprint(OLD));
});

/** auth_db as checkAuthSecret sees it: the setting and the two-factor rows. */
function fakeDb(fingerprint: string | null, twoFactorSecrets: string[] = []) {
  const state = { fingerprint, twoFactorSecrets, queries: [] as string[] };
  const db = {
    async query(text: string, values: unknown[] = []) {
      const sql = text.trim();
      state.queries.push(sql.split(/\s+/).slice(0, 2).join(" "));
      if (sql.startsWith("SELECT value")) {
        assert.equal(values[0], AUTH_SECRET_FINGERPRINT_SETTING);
        return {
          rows:
            state.fingerprint === null
              ? []
              : [{ fingerprint: state.fingerprint }],
        };
      }
      if (sql === 'SELECT secret FROM "twoFactor"') {
        return { rows: state.twoFactorSecrets.map((secret) => ({ secret })) };
      }
      if (sql.startsWith("INSERT INTO server_settings")) {
        assert.match(sql, /ON CONFLICT \(key\) DO NOTHING$/);
        state.fingerprint ??= values[1] as string;
        return { rows: [] };
      }
      if (sql.startsWith("UPDATE server_settings")) {
        if (state.fingerprint === values[2]) {
          state.fingerprint = values[1] as string;
        }
        return { rows: [] };
      }
      throw new Error(`unexpected query: ${sql}`);
    },
  };
  return { db: db as unknown as Parameters<typeof checkAuthSecret>[0], state };
}

const encrypt = (key: string) =>
  symmetricEncrypt({ key, data: randomBytes(16).toString("hex") });

test("the same fingerprint: nothing else is read or written", async () => {
  const { db, state } = fakeDb(authSecretFingerprint(NEW), [
    await encrypt(OLD),
  ]);
  assert.deepEqual(await checkAuthSecret(db, NEW), { state: "matches" });
  assert.deepEqual(state.queries, ["SELECT value"]);
});

test("no fingerprint and no two-factor secret: this secret's is noted", async () => {
  const { db, state } = fakeDb(null);
  assert.deepEqual(await checkAuthSecret(db, NEW), {
    state: "noted",
    replaced: false,
  });
  assert.equal(state.fingerprint, authSecretFingerprint(NEW));
  assert.deepEqual(await checkAuthSecret(db, NEW), { state: "matches" });
});

test("no fingerprint, two-factor secrets this secret reads: noted", async () => {
  const { db, state } = fakeDb(null, [await encrypt(NEW), await encrypt(NEW)]);
  assert.deepEqual(await checkAuthSecret(db, NEW), {
    state: "noted",
    replaced: false,
  });
  assert.equal(state.fingerprint, authSecretFingerprint(NEW));
});

test("another secret's fingerprint and two-factor secrets this one cannot read: differs, and nothing is changed", async () => {
  const secrets = [await encrypt(OLD)];
  const { db, state } = fakeDb(authSecretFingerprint(OLD), [...secrets]);
  assert.deepEqual(await checkAuthSecret(db, NEW), {
    state: "differs",
    unreadable: 1,
    total: 1,
  });
  assert.equal(state.fingerprint, authSecretFingerprint(OLD));
  assert.deepEqual(state.twoFactorSecrets, secrets);
  assert.deepEqual(state.queries, ["SELECT value", "SELECT secret"]);
  // The old secret still matches.
  assert.deepEqual(await checkAuthSecret(db, OLD), { state: "matches" });
});

test("a backup from before the check (no fingerprint) with another secret's two-factor secrets: differs, nothing noted", async () => {
  const { db, state } = fakeDb(null, [await encrypt(OLD), await encrypt(NEW)]);
  assert.deepEqual(await checkAuthSecret(db, NEW), {
    state: "differs",
    unreadable: 1,
    total: 2,
  });
  assert.equal(state.fingerprint, null);
  assert.ok(!state.queries.includes("INSERT INTO"));
});

test("another secret's fingerprint, but no two-factor secret needs it any more: this one is noted over it", async () => {
  // As after ./setup.sh recover-owner --reset-2fa, or with no two-factor
  // sign-in at all: only the sessions were the old secret's.
  for (const twoFactor of [[], [await encrypt(NEW)]]) {
    const { db, state } = fakeDb(authSecretFingerprint(OLD), twoFactor);
    assert.deepEqual(await checkAuthSecret(db, NEW), {
      state: "noted",
      replaced: true,
    });
    assert.equal(state.fingerprint, authSecretFingerprint(NEW));
  }
});

test("the watch logs another secret once, checks it again each time, and stops checking once it matches", async () => {
  const { db, state } = fakeDb(authSecretFingerprint(OLD), [
    await encrypt(OLD),
  ]);
  const errors: string[] = [];
  const warnings: string[] = [];
  const watch = new AuthSecretWatch(db, NEW, {
    error: (message: string) => errors.push(message),
    warn: (message: string) => warnings.push(message),
  });
  const [first, second] = await Promise.all([watch.check(), watch.check()]);
  assert.equal(first, second, "one check at a time");
  assert.equal(first.state, "differs");
  assert.equal((await watch.check()).state, "differs");
  assert.deepEqual(errors, [AUTH_SECRET_DIFFERS_LOG]);
  assert.ok(AUTH_SECRET_DIFFERS_LOG.includes("LIFE_OS_AUTH_SECRET"));
  assert.ok(AUTH_SECRET_DIFFERS_LOG.includes(AUTH_SECRET_DOCS));
  assert.ok(!AUTH_SECRET_DIFFERS_LOG.includes(NEW));
  assert.equal(state.queries.filter((q) => q === "SELECT value").length, 2);

  // Two-factor sign-in reset on the server: noted, and settled.
  state.twoFactorSecrets = [];
  assert.deepEqual(await watch.check(), { state: "noted", replaced: true });
  assert.equal(warnings.length, 1);
  const reads = state.queries.length;
  assert.deepEqual(await watch.check(), { state: "noted", replaced: true });
  assert.equal(state.queries.length, reads, "not checked again");
  assert.equal(errors.length, 1);
});

test("a check that fails is tried again next time", async () => {
  let fail = true;
  const { db: inner } = fakeDb(null);
  const db = {
    query: (text: string, values?: unknown[]) =>
      fail
        ? Promise.reject(new Error("auth_db is not there"))
        : (inner.query as (t: string, v?: unknown[]) => Promise<unknown>)(
            text,
            values,
          ),
  } as unknown as Parameters<typeof checkAuthSecret>[0];
  const watch = new AuthSecretWatch(db, NEW, { error() {}, warn() {} });
  await assert.rejects(watch.check(), /auth_db is not there/);
  fail = false;
  assert.deepEqual(await watch.check(), { state: "noted", replaced: false });
});
