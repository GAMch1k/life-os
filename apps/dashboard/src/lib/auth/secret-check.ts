import { createHmac } from "node:crypto";

import { symmetricDecrypt } from "better-auth/crypto";
import type { Pool, PoolClient } from "pg";

/**
 * Whether LIFE_OS_AUTH_SECRET is the secret the accounts were saved with
 * (docs/install/backups.md#the-accounts-secret). It encrypts the two-factor
 * secrets in auth_db and signs the session cookies, so a backup restored
 * into an install with another one (a fresh ./setup.sh on a new server, a
 * lost .env) locks every account with two-factor sign-in out, and nothing
 * else says why.
 *
 * auth_db keeps a fingerprint of the secret in server_settings: an HMAC
 * that cannot be turned back into it. ./setup.sh restore compares it with
 * .env's (auth_secret_fingerprint there computes the same), and the
 * Dashboard at start (src/instrumentation.ts) and on Status:
 *
 * - the same fingerprint: nothing to do;
 * - another fingerprint, or none (a backup from before this check): every
 *   two-factor secret is tried with this secret. One it cannot read means
 *   the accounts were saved with another secret: Status shows a problem,
 *   the log says what to do, and nothing in auth_db is changed. Nothing
 *   here re-encrypts or deletes two-factor secrets, ever.
 * - otherwise nothing depends on another secret any more (none was noted,
 *   or every account's two-factor sign-in was reset, such as with
 *   ./setup.sh recover-owner --reset-2fa after the old secret was lost):
 *   this secret's fingerprint is noted.
 */

type Queryable = Pick<Pool | PoolClient, "query">;

/** The server setting that holds the fingerprint. */
export const AUTH_SECRET_FINGERPRINT_SETTING = "auth_secret_fingerprint";

/** What the fingerprint is an HMAC of; setup.sh's auth_secret_label too. */
export const AUTH_SECRET_FINGERPRINT_LABEL =
  "life-os auth secret fingerprint v1";

/** Where the docs say what to do about another secret. */
export const AUTH_SECRET_DOCS = "docs/install/backups.md#the-accounts-secret";

/**
 * The fingerprint of an accounts' secret: HMAC-SHA256 of the label under
 * the secret (as Better Auth gets it: LIFE_OS_AUTH_SECRET without the
 * spaces around it), the first 32 hex digits. One-way: it tells two
 * secrets apart and gives nothing of either away.
 */
export function authSecretFingerprint(secret: string): string {
  return createHmac("sha256", secret)
    .update(AUTH_SECRET_FINGERPRINT_LABEL)
    .digest("hex")
    .slice(0, 32);
}

export type AuthSecretCheck =
  /** auth_db's fingerprint is this secret's. */
  | { state: "matches" }
  /**
   * This secret's fingerprint is noted now: auth_db had none (replaced:
   * false), or one of a secret no two-factor secret needs any more.
   */
  | { state: "noted"; replaced: boolean }
  /**
   * The accounts were saved with another secret: of the two-factor secrets
   * (total), this one cannot read unreadable.
   */
  | { state: "differs"; unreadable: number; total: number };

async function storedFingerprint(db: Queryable): Promise<string | null> {
  const { rows } = await db.query<{ fingerprint: string | null }>(
    "SELECT value #>> '{}' AS fingerprint FROM server_settings WHERE key = $1",
    [AUTH_SECRET_FINGERPRINT_SETTING],
  );
  return rows[0]?.fingerprint ?? null;
}

/** How many of the two-factor secrets in auth_db the secret cannot read. */
async function unreadableTwoFactorSecrets(db: Queryable, secret: string) {
  const { rows } = await db.query<{ secret: string }>(
    'SELECT secret FROM "twoFactor"',
  );
  let unreadable = 0;
  for (const row of rows) {
    try {
      await symmetricDecrypt({ key: secret, data: row.secret });
    } catch {
      unreadable += 1;
    }
  }
  return { unreadable, total: rows.length };
}

/** Checks the secret against auth_db once (see the top of this file). */
export async function checkAuthSecret(
  db: Queryable,
  secret: string,
): Promise<AuthSecretCheck> {
  const fingerprint = authSecretFingerprint(secret);
  const stored = await storedFingerprint(db);
  if (stored === fingerprint) return { state: "matches" };
  const { unreadable, total } = await unreadableTwoFactorSecrets(db, secret);
  if (unreadable > 0) return { state: "differs", unreadable, total };
  if (stored === null) {
    await db.query(
      `INSERT INTO server_settings (key, value, updated_at)
       VALUES ($1, to_jsonb($2::text), now())
       ON CONFLICT (key) DO NOTHING`,
      [AUTH_SECRET_FINGERPRINT_SETTING, fingerprint],
    );
  } else {
    // Only over the fingerprint read above.
    await db.query(
      `UPDATE server_settings SET value = to_jsonb($2::text), updated_at = now()
        WHERE key = $1 AND value #>> '{}' = $3`,
      [AUTH_SECRET_FINGERPRINT_SETTING, fingerprint, stored],
    );
  }
  return { state: "noted", replaced: stored !== null };
}

/** What the Dashboard's log says when the accounts need another secret. */
export const AUTH_SECRET_DIFFERS_LOG = `Life OS's sign-in: the accounts were saved with a different LIFE_OS_AUTH_SECRET than the one in .env, so two-factor sign-in and existing sessions cannot work. Put the LIFE_OS_AUTH_SECRET from the old .env back into .env and restart Life OS (./setup.sh up); ${AUTH_SECRET_DOCS}. Nothing in the accounts was changed.`;

type Log = Pick<Console, "error" | "warn">;

/**
 * The check as the Dashboard runs it: one at a time, and once the secret
 * matches (or is noted), not again while the process lives. Another
 * secret is checked again each time it is asked, so Status sees a reset
 * of two-factor sign-in on the server at once; the log says it once.
 */
export class AuthSecretWatch {
  private settled: AuthSecretCheck | null = null;
  private running: Promise<AuthSecretCheck> | null = null;
  private reported = false;

  constructor(
    private readonly db: Queryable,
    private readonly secret: string,
    private readonly log: Log = console,
  ) {}

  check(): Promise<AuthSecretCheck> {
    if (this.settled) return Promise.resolve(this.settled);
    this.running ??= checkAuthSecret(this.db, this.secret)
      .then((result) => {
        this.report(result);
        if (result.state !== "differs") this.settled = result;
        return result;
      })
      .finally(() => {
        this.running = null;
      });
    return this.running;
  }

  private report(result: AuthSecretCheck) {
    if (result.state === "differs") {
      if (!this.reported) this.log.error(AUTH_SECRET_DIFFERS_LOG);
      this.reported = true;
    } else if (result.state === "noted" && result.replaced) {
      this.log.warn(
        "Life OS's sign-in: LIFE_OS_AUTH_SECRET is not the one the accounts noted before, but no two-factor secret needs the old one any more, so this one is noted now. Sessions signed with the old one are signed out.",
      );
    }
  }
}
