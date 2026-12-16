/**
 * LIFE_OS_AUTH_SECRET against the accounts (src/lib/auth/secret-check.ts),
 * in the auth flow suite (docs/operations/ci.md#the-auth-flow-suite): a
 * Dashboard with another secret than the one auth_db was saved with, as
 * after a restore into a fresh ./setup.sh, is told apart by the fingerprint
 * and by the two-factor secrets it cannot read; nothing in auth_db is
 * changed for it; the old secret matches again; and only once no
 * two-factor secret needs the old one (./setup.sh recover-owner
 * --reset-2fa) is the new one noted. Against a throwaway PostgreSQL
 * (AUTH_TEST_DATABASE_URL); tools/test-auth runs it.
 */
import assert from "node:assert/strict";
import { after, before, describe, test } from "node:test";

import * as cli from "../../scripts/lifeos-auth.mjs";
import type { CheckRuntime } from "../../src/lib/auth/check";
import {
  AUTH_SECRET_FINGERPRINT_SETTING,
  authSecretFingerprint,
  checkAuthSecret,
} from "../../src/lib/auth/secret-check";
import { signInCheck } from "../../src/lib/runtime-status";
import { totp } from "./authenticators";
import { adminUrl, Browser, app, PUBLIC_URL, runtime, sql } from "./harness";
import { enableTotp, signIn, type World, world } from "./world";

const admin = adminUrl();
const skip = admin ? false : "AUTH_TEST_DATABASE_URL is not set";

async function stored(w: World): Promise<string | null> {
  const { rows } = await sql(
    w.db.url,
    "SELECT value #>> '{}' AS fingerprint FROM server_settings WHERE key = $1",
    [AUTH_SECRET_FINGERPRINT_SETTING],
  );
  return rows[0]?.fingerprint ?? null;
}

async function twoFactorRows(w: World) {
  const { rows } = await sql(
    w.db.url,
    `SELECT t.secret, t."backupCodes", u."twoFactorEnabled"
       FROM "twoFactor" t JOIN "user" u ON u.id = t."userId" ORDER BY t.id`,
  );
  return rows;
}

describe("LIFE_OS_AUTH_SECRET against the accounts", { skip }, () => {
  let w: World;
  let uri: string;
  // A Dashboard on the same auth_db with a secret of its own, as a fresh
  // ./setup.sh makes on a new server.
  let other: CheckRuntime;
  before(async () => {
    w = await world(admin!);
    ({ uri } = await enableTotp(w.owner));
    other = runtime(w.db.url);
  });
  after(async () => {
    await other?.pool.end();
    await w?.close();
  });

  test("the first start notes the secret, and the next one finds it", async () => {
    assert.equal(await stored(w), null);
    assert.deepEqual(await w.rt.authSecret!.check(), {
      state: "noted",
      replaced: false,
    });
    assert.equal(await stored(w), authSecretFingerprint(w.rt.env.secret));
    assert.deepEqual(await checkAuthSecret(w.rt.pool, w.rt.env.secret), {
      state: "matches",
    });
  });

  test("another secret differs, and nothing in auth_db is changed for it", async () => {
    assert.notEqual(other.env.secret, w.rt.env.secret);
    const before = await twoFactorRows(w);
    const result = await other.authSecret!.check();
    assert.deepEqual(result, { state: "differs", unreadable: 1, total: 1 });
    assert.equal(signInCheck(result)?.state, "problem");
    // Checked again on every ask, never written.
    assert.equal((await other.authSecret!.check()).state, "differs");
    assert.equal(await stored(w), authSecretFingerprint(w.rt.env.secret));
    assert.deepEqual(await twoFactorRows(w), before);
    assert.equal(before[0].twoFactorEnabled, true);
  });

  test("which is the trap: with the other secret, the owner's code cannot sign in", async () => {
    const b = new Browser(app(other));
    let r = await signIn(b, "owner");
    assert.equal(r.data.twoFactorRedirect, true, JSON.stringify(r.data));
    r = await b.req("/api/auth/two-factor/verify-totp", {
      method: "POST",
      body: { code: totp(uri) },
    });
    assert.notEqual(r.status, 200, JSON.stringify(r.data));
    assert.equal((await b.check()).status, 401);
    // With the secret the accounts were saved with, it does.
    const good = w.browser();
    await signIn(good, "owner");
    r = await good.req("/api/auth/two-factor/verify-totp", {
      method: "POST",
      body: { code: totp(uri) },
    });
    assert.equal(r.status, 200, JSON.stringify(r.data));
  });

  test("a backup from before the check (no fingerprint) is told by its two-factor secrets", async () => {
    await sql(w.db.url, "DELETE FROM server_settings WHERE key = $1", [
      AUTH_SECRET_FINGERPRINT_SETTING,
    ]);
    assert.deepEqual(await checkAuthSecret(other.pool, other.env.secret), {
      state: "differs",
      unreadable: 1,
      total: 1,
    });
    assert.equal(await stored(w), null, "nothing noted");
    assert.deepEqual(await checkAuthSecret(w.rt.pool, w.rt.env.secret), {
      state: "noted",
      replaced: false,
    });
  });

  test("once two-factor sign-in is reset on the server, the new secret is noted", async () => {
    const lines: string[] = [];
    const out = {
      log: (s: string) => lines.push(s),
      error: (s: string) => lines.push(s),
    };
    const code = await cli.main(
      ["recover-owner", "--reset-2fa"],
      { AUTH_DATABASE_URL: w.db.url, LIFE_OS_PUBLIC_URL: PUBLIC_URL },
      out,
    );
    assert.equal(code, 0, lines.join("\n"));
    assert.deepEqual(await twoFactorRows(w), []);
    assert.deepEqual(await other.authSecret!.check(), {
      state: "noted",
      replaced: true,
    });
    assert.equal(await stored(w), authSecretFingerprint(other.env.secret));
  });
});
