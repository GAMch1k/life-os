# Backups and restore

Life OS backs itself up. Every night at 03:15 in your timezone (`LIFE_OS_BACKUP_TIME`), the `backup` service saves every database, each from one consistent snapshot, and the photos you captured, into `backups/` next to `setup.sh`. It keeps one backup of each of the last 7 days, 4 weeks, and 12 months. Every Sunday it restores the newest backup into a scratch database and checks that nothing is missing. The first backup runs about a minute after the first start.

The **Status** page shows the last backup, the last restore check, and the free disk space, and has **Back up now**. If backups stop working, Status says so (and your phone, if [notifications](notifications.md) reach it).

## From the server

```sh
docker compose exec -T backup /service now             # back up now, and wait for the result
docker compose exec -T backup /service restore-check   # check the newest backup now
./setup.sh restore list                                 # the backups, newest first, in your timezone
```

`./setup.sh update` backs up before it updates, and stops if the backup fails. In `backups/auto`, each backup is a directory named by its start time in UTC, such as `20261121T021500Z`.

## What is not in the backups

- **`.env`**, with every password and key. Keep your own copy, apart from the backups, such as in a password manager. The restored accounts need its `LIFE_OS_AUTH_SECRET` ([The accounts' secret](#the-accounts-secret)), and the bank and Google connections need its token keys (without them, connect them again). [On a new server](#from-a-fresh-setupsh) lists what else to keep.
- **`codex-home/`**, the AI sign-in: sign in again with `./setup.sh codex`.
- **The bank's key file**, if you set up [bank sync](bank-sync.md).
- Voice recordings (their text is in Inbox), the Whisper model (downloaded again), and ntfy's data (made again from `.env`).

## Keep a copy elsewhere

The backups sit on the same disk as the database. They protect you from mistakes and broken updates, not from losing the server. Copy them somewhere else regularly, for example with `rsync` to another machine:

```sh
rsync -a backups/ you@other-machine:life-os-backups/
```

The directory is readable only by you; keep the copy private too, since it holds everything in Life OS. Store `.env` separately, encrypted.

## Restore

`./setup.sh restore` puts Life OS back as a backup has it. It replaces everything in Life OS: what was written after that backup is lost.

```sh
./setup.sh restore list                # the backups, newest first, in your timezone
./setup.sh restore                     # the newest backup
./setup.sh restore 2026-11-21          # the newest backup of that day
./setup.sh restore 20261121T021500Z    # one backup, by its name in backups/auto
```

It needs `jq` (`sudo apt install jq`), which `./setup.sh` warns about when it is missing. It lists the backups with their sizes, checks the one you chose, and asks before it changes anything, showing that backup's date and size. `--yes` answers for you, for scripts. Then it:

1. stops Life OS, except PostgreSQL and the backup service;
2. backs up what Life OS holds now, so you can go back;
3. restores every database of the backup: each is dropped, created again, filled from the backup, compared with it table by table, and brought up to this release;
4. copies back the photos the backup lists that the server lacks (it never deletes one);
5. checks that `LIFE_OS_AUTH_SECRET` in `.env` is the secret the restored accounts were saved with ([The accounts' secret](#the-accounts-secret)), and stops there if it is not;
6. starts Life OS again, waits until it answers, and says what it restored.

To undo a restore, restore the backup it took first: the last lines name it, such as `./setup.sh restore 20261122T130212Z`. The list marks it "taken before a restore", and `./setup.sh restore` without a name, or with a day, passes over such backups.

`--skip-backup` restores without the backup first, for when the backup service cannot run. What Life OS holds then is lost for good.

When the backup it chose is less than a quarter of the size of an older one, it warns before the question and names the bigger one: the newest backup may be an empty Life OS, such as a new server's ([On a new server](#on-a-new-server)). With `--yes` it then refuses, unless you named the backup by its day or its name.

If a database fails to restore, Life OS stays stopped, so that nothing uses it half restored. The command says why, and prints the commands to try again, to go back, or to start Life OS as it is.

A restore does not touch `.env` or the AI sign-in. Signed-in browsers, paired devices, and API tokens are as the backup has them: sign in again where Life OS asks.

### The accounts' secret

`LIFE_OS_AUTH_SECRET` in `.env` encrypts what the accounts database keeps secret, the two-factor secrets (the authenticator app's key and the recovery codes) and the key that signs connected apps' (MCP) tokens, and it signs every session. Restored into an install with another secret, such as a fresh `./setup.sh` on a new server, the accounts are there, but nobody with two-factor sign-in can sign in, and every session is void.

So the Dashboard keeps a fingerprint of the secret in the accounts database (an HMAC of a fixed text under it, which gives nothing of the secret away), and every backup since has it. It is checked twice:

- **`./setup.sh restore`**, once the accounts are restored and before Life OS starts again. With another secret in `.env`, it stops, leaves Life OS stopped (PostgreSQL runs), and prints what to do, as below. A backup from before the fingerprint gets one line instead, and the Dashboard checks it.
- **The Dashboard**, when it starts. With another secret, the Status page's **Sign-in** check is a problem (your phone is told too, if [notifications](notifications.md) reach it), and its log (`docker compose logs dashboard`) says `Life OS's sign-in: the accounts were saved with a different LIFE_OS_AUTH_SECRET than the one in .env …`. For accounts from before the fingerprint, it tries their two-factor secrets instead. It changes nothing in the accounts.

To fix it, put the old secret back:

1. Copy the line `LIFE_OS_AUTH_SECRET=…` from the old server's `.env` into `.env`, in place of the one there.
2. Start Life OS: `./setup.sh up`. (From the source code: `docker compose up -d --no-build --no-deps dashboard`, then `docker compose start` for the rest.)

Two-factor sign-in, the sessions in the backup, and connected apps work again. Don't turn two-factor sign-in off to get around it.

Only if the old `.env` is lost for good: `./setup.sh recover-owner --reset-2fa` turns off the owner's two-factor sign-in and prints a link to set a new password ([Locked out](accounts.md#locked-out)); sign in, and turn two-factor sign-in on again. A passkey still signs in at the same address. Once no two-factor secret needs the old secret, the Dashboard notes the new one and Status's Sign-in check is ok again. Connected apps (MCP) keep failing, as their signing key needs the old secret.

### On a new server

A backup holds the databases and the photos, not `.env` or the AI sign-in. Move to a new server with your copy of the old `.env`, or from a fresh `./setup.sh` and the keys below. Either way, download the release's files first, as in the [Quick start](README.md#quick-start), steps 1 and 2: the release you ran, or a newer one. A backup restores into its own release or a newer one, never an older one.

Stop Life OS on the old server before the new one goes live (`docker compose stop` there), so that only one of them serves the Cloudflare tunnel, syncs the bank, and sends reminders and pushes.

#### With the old `.env`

1. Put your copy of `.env` next to `setup.sh`, and `chmod 600 .env`. With the same directory and the same user as before, nothing in it changes. Otherwise change what names the old server: the paths `LIFE_OS_BACKUP_DIR` and `LIFE_OS_CODEX_HOME_HOST_PATH`, the user `LIFE_OS_BACKUP_RUNTIME_UID`, `LIFE_OS_CODEX_RUNTIME_UID`, and `LIFE_OS_BANKING_RUNTIME_UID` (your `id -u`), and `LIFE_OS_DOCKER_GID` (`stat -c %g /var/run/docker.sock`).
2. Copy the backups into the directory `LIFE_OS_BACKUP_DIR` names (`backups/` next to `setup.sh`), owned by you, and `chmod 700` it.
3. `./setup.sh up` starts an empty Life OS. Ignore the setup code it prints: the restore brings your account back.
4. `./setup.sh restore list`, then `./setup.sh restore <the backup>` by its name. Name it: a minute after it starts, the empty Life OS backs itself up too, and that backup is the newest. (`./setup.sh restore` alone warns about that small backup, and with `--yes` refuses it.)
5. The AI sign-in: copy `codex-home/` from the old server (it holds `auth.json`), or sign in again with `./setup.sh codex`; Claude's is in `.env` already.

#### From a fresh `./setup.sh`

A new `.env` gets new passwords and keys. Most may stay new, but some encrypt or sign what the backup holds, and those must come from the old `.env`:

1. Run `./setup.sh` and answer as on the old server: the timezone, the address, and the same [modules](modules.md). It writes a new `.env` (mode 600) and tells you to run `./setup.sh up`: don't yet.
2. Copy these lines from the old `.env` into the new one, in place of the ones there:

   | From the old `.env` | Why |
   | --- | --- |
   | `LIFE_OS_AUTH_SECRET` | Required. It encrypts the two-factor secrets and signs the sessions ([The accounts' secret](#the-accounts-secret)); with another one, `./setup.sh restore` stops. |
   | `LIFE_OS_PUBLIC_URL`, `LIFE_OS_PUBLIC_HOSTNAME` | The same address: passkeys work at that address only, and Google's and the bank's redirect addresses are made from it. |
   | `LIFE_OS_WEBPUSH_VAPID_PUBLIC_KEY`, `LIFE_OS_WEBPUSH_VAPID_PRIVATE_KEY`, `LIFE_OS_WEBPUSH_SUBJECT`, and `LIFE_OS_NOTIFICATIONS_CHANNELS` | The phone app's push subscriptions in the backup are tied to the key pair: with a new one, turn notifications on again in the app on each phone. The subject is only the address push services can reach you at. |
   | `LIFE_OS_GOOGLE_TOKEN_KEY`, `LIFE_OS_GOOGLE_CLIENT_ID`, `LIFE_OS_GOOGLE_CLIENT_SECRET` | The token key decrypts the stored Google connection, and its refresh token works only with the same OAuth client. Without them, connect Google again in Calendar. |
   | `LIFE_OS_BANKING_TOKEN_KEY`, `LIFE_OS_ENABLE_BANKING_APP_ID`, and the key file `LIFE_OS_ENABLE_BANKING_KEY_FILE` names (copy the file too, `chmod 600`) | The token key decrypts the stored bank session, which belongs to that Enable Banking application. Without them, connect the bank again. |
   | `LIFE_OS_CLOUDFLARE_TUNNEL_TOKEN`, `LIFE_OS_REQUIRE_CLOUDFLARE_ACCESS`, `LIFE_OS_CF_ACCESS_*` | With the same hostname through Cloudflare: the tunnel and its Access application stay as they are in Cloudflare. Or run `./setup.sh cloudflare` again with the token. |
   | `LIFE_OS_ZAW_ICS_URL` | If you set it: the feed is in the backup and stays as it is without it, but with it `.env` keeps managing the feed. Feeds added with `./setup.sh feed` are in the backup. |
   | `LIFE_OS_SMTP_*` | If [email](email.md) is set up: not in the backup. Or run `./setup.sh email` again. |
   | `LIFE_OS_CLAUDE_CODE_OAUTH_TOKEN` or `LIFE_OS_ANTHROPIC_API_KEY` | With Claude Code as the AI: its sign-in. Or run `./setup.sh claude` again. |

   These may stay new: the database passwords (`LIFE_OS_*_PASSWORD`: PostgreSQL makes its logins from the new `.env` at every start, and the backup holds no password), `LIFE_OS_IDENTITY_SIGNING_KEY` and `LIFE_OS_TRUSTED_KEYS` (they sign only identity tokens that last 5 minutes; the security log notes a rotated key), and ntfy's `LIFE_OS_NTFY_*` (ntfy keeps nothing in the backup: with new ones, run `./setup.sh ntfy` and set up the ntfy app on the phone again as it says; copy them to keep the app as it is). Settings you changed by hand, such as `LIFE_OS_FINANCE_CURRENCY` or `LIFE_OS_BACKUP_TIME`, copy as well. The paths, the user IDs, and `LIFE_OS_DOCKER_GID` are the new server's already.
3. Copy the backups into the directory `LIFE_OS_BACKUP_DIR` names (`backups/` next to `setup.sh`), owned by you, and `chmod 700` it.
4. `./setup.sh up` starts an empty Life OS. Ignore the setup code it prints: the restore brings your account back.
5. `./setup.sh restore list`, then `./setup.sh restore <the backup>` by its name (the empty Life OS's own backup is the newest). It checks `LIFE_OS_AUTH_SECRET` against the restored accounts: if it stops, it prints what to do ([The accounts' secret](#the-accounts-secret)).
6. The AI sign-in: `./setup.sh codex` signs Codex in again (or copy the old `codex-home/auth.json` into the new `codex-home/`), and `./setup.sh claude` Claude Code, then `./setup.sh up`.
7. Check the Status page: every check, Sign-in included, should be ok.

Rehearse this on another machine before you need it, and ask in the project's issues if you get stuck. A server that runs Life OS from the source code restores the same way; the [backups runbook](../operations/backups.md) has the details and the tools underneath.

More: [Backup service](../services/backup.md), and what it saves, how, and in which layout.
