import assert from "node:assert/strict";
import test from "node:test";

import { AUTH_SECRET_DOCS } from "./auth/secret-check";
import { memberStatus } from "./member-status";
import {
  SIGN_IN_SECRET_ACTION,
  signInCheck,
  statusAlerts,
  toRuntimeStatus,
  type RuntimeSignals,
} from "./runtime-status";

const now = new Date("2026-12-16T12:00:00Z");

const base: RuntimeSignals = {
  inbox: { pendingCount: 0, retryingCount: 0, humanReviewCount: 0 },
  services: [
    { name: "Tasks", ready: true },
    { name: "Backup", ready: true },
  ],
};

test("Sign-in is ok while LIFE_OS_AUTH_SECRET is the accounts' secret", () => {
  for (const result of [
    { state: "matches" as const },
    { state: "noted" as const, replaced: false },
    { state: "noted" as const, replaced: true },
  ]) {
    const check = signInCheck(result);
    assert.equal(check?.id, "sign-in");
    assert.equal(check?.title, "Sign-in");
    assert.equal(check?.state, "ok");
    assert.equal(check?.action, undefined);
  }
});

test("another secret is a problem that says what to do", () => {
  const check = signInCheck({ state: "differs", unreadable: 1, total: 2 });
  assert.equal(check?.state, "problem");
  assert.equal(
    check?.summary,
    "The accounts were saved with a different LIFE_OS_AUTH_SECRET than the one in .env: two-factor sign-in and existing sessions cannot work.",
  );
  assert.equal(check?.action, SIGN_IN_SECRET_ACTION);
  assert.ok(
    SIGN_IN_SECRET_ACTION.startsWith(
      "Put the LIFE_OS_AUTH_SECRET from the old server's .env back into .env, then restart Life OS: ./setup.sh up.",
    ),
  );
  assert.ok(SIGN_IN_SECRET_ACTION.includes(AUTH_SECRET_DOCS));
  assert.deepEqual(check?.facts, [
    { label: "Two-factor secrets it cannot read", value: "1 of 2" },
  ]);
});

test("Sign-in is left out when it cannot be said or was not checked", () => {
  assert.equal(signInCheck(null), null);
  const ids = (signals: RuntimeSignals) =>
    toRuntimeStatus(signals, now, "Europe/Berlin").checks.map((c) => c.id);
  assert.ok(!ids(base).includes("sign-in"));
  assert.ok(!ids({ ...base, signIn: null }).includes("sign-in"));
});

test("Sign-in comes before Backups, and another secret leads the alerts", () => {
  // Backups that cannot be read, a problem too.
  const status = toRuntimeStatus(
    {
      ...base,
      backups: null,
      signIn: { state: "differs", unreadable: 1, total: 1 },
    },
    now,
    "Europe/Berlin",
  );
  const ids = status.checks.map((check) => check.id);
  assert.deepEqual(ids, ["inbox", "sign-in", "backups", "services"]);
  assert.equal(status.overall, "problem");
  assert.equal(statusAlerts(status)[0].id, "sign-in");
  const ok = toRuntimeStatus(
    { ...base, signIn: { state: "matches" } },
    now,
    "Europe/Berlin",
  );
  assert.equal(ok.overall, "ok");
});

test("members see no module with a problem for it: it is the admins' to fix", () => {
  const status = toRuntimeStatus(
    { ...base, signIn: { state: "differs", unreadable: 1, total: 1 } },
    now,
    "Europe/Berlin",
  );
  assert.deepEqual(memberStatus(status).problems, []);
});
