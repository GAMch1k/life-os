# Accounts and signing in

Life OS has accounts and a login. The first account is the server's **owner**; it owns everything that was in Life OS before. Second accounts (family members) come with a later version: until then the owner's account is the only one, and nobody can sign up.

How it works inside is in [Multi-user design](../architecture/multi-user.md); this page is what you do with it.

## The first account

The first account needs a one-time **setup code** from the server. Whoever can run commands on the server owns Life OS: that is the trust root, and also the way back in when you are locked out ([Locked out](#locked-out)).

1. On the server, in the directory with `setup.sh`:

   ```sh
   ./setup.sh setup-code
   ```

   It prints a code such as `K7QM-2XRP-9VDA-H4TC`. `./setup.sh up` and `./setup.sh update` print one by themselves while no account exists. A code works once, for 24 hours; a new one replaces the old one. A sign-up that is refused for its input (a password that is too short, say) leaves the code working; once an account is made with it, it is used up, and of two sign-ups at the same moment only one gets the account.

2. Open Life OS at its HTTPS address (or `http://localhost:3000` through an SSH tunnel), go to **/setup**, and enter the code, a username, and a password of at least 10 characters. A name and an email address are optional: the email is never used to sign in, and Life OS sends to it only once [email](email.md) is set up and you verified the address.

3. Life OS signs you in and opens **Settings → Security**. Turn on two-factor sign-in there next ([Two-factor sign-in](#two-factor-sign-in)): signed in, the owner needs it before Status shows its details and the admin pages open ([The server's admin](#the-servers-admin)).

In a clone of the repository (the reference server), the same command runs in the Dashboard's container: `docker compose exec -T dashboard node scripts/lifeos-auth.mjs setup-code`. With Portainer, Dockge, or Unraid, without `setup.sh`: `docker exec lifeos-dashboard-1 node scripts/lifeos-auth.mjs setup-code` ([Manual install](manual.md#5-the-first-account)).

## Signing in

**/login** asks for the username and the password, then, with two-factor on, for the 6-digit code of your authenticator app (or one of your recovery codes, or a [sign-in code by email](email.md#what-life-os-sends)). With a passkey you sign in with your phone's or computer's screen lock alone. A session lasts 30 days from its last use, in that browser.

Signing in works where the session stays private: at an `https://` address, and at `http://127.0.0.1` and `http://localhost` on the server itself, which is where an SSH tunnel ends (in every current browser, Safari too: there the session cookie has no `Secure` flag, which Safari refuses on plain HTTP; the traffic never leaves the server, or travels inside the tunnel). Two things follow at `127.0.0.1` and `localhost`. Cookies ignore ports, so other web apps you open at `127.0.0.1` or `localhost` in the same browser, on any port, receive Life OS's session cookie too: open only apps you trust there, or use Life OS at its HTTPS address. And the browser must send `Sec-Fetch-Site`, which Chromium, Firefox, and Safari 16.4 or newer do: older browsers cannot sign in or make changes there. At any other plain-HTTP address, such as a WireGuard or LAN address `http://10.8.0.1:3000`, signing in is off, because anyone on the way could read the password and the session; the login page says how to go on. To allow it anyway on such a host, run `./setup.sh gateway --allow-http-login` and then `./setup.sh up` (`./setup.sh` and `./setup.sh gateway --bind <address>` offer it for a LAN or VPN address): it lists the gateway's address, and the host of an `http://` address, in `LIFE_OS_INSECURE_LOGIN_HOSTS` in `.env` (comma-separated, such as `10.8.0.1`; by hand, recreate the Dashboard after a change). Passkeys never work there. HTTPS is better: `tailscale serve`, or a reverse proxy with a certificate ([Access it safely](access.md)).

Usernames are not case-sensitive.

### Failed sign-ins

Guessing a password is made slow in three ways, all of them kept in the Dashboard's memory (a restart of the Dashboard forgets them):

- **Per address:** after five wrong passwords for one username from one address, the next attempt from there waits 15 seconds, then twice as long after each further failure, up to 15 minutes. An address here is an IPv4 address, or a whole IPv6 `/64`, which one connection usually holds. The gateway and Better Auth also limit each address.
- **Per account, from everywhere:** after ten wrong passwords for one username within an hour, from any addresses together, each further password attempt for it waits a minute, then twice as long after each further failure, up to 15 minutes. The security log notes when this begins (**Sign-ins slowed down after failed ones**). It ends an hour after the last failure, with a right password, or with a new password set through a reset link.
- **But never for you:** a browser in which you signed in to the account with its password before is not held back by the per-account delay, so a stranger who keeps guessing cannot lock you out. Such a browser keeps a cookie that says so (`__Host-lifeos.known`, for 400 days); it proves nothing else, and the password, two-factor sign-in, and the per-address delay still apply. **Passkeys** never wait for it either.

Locked out anyway, in a new browser while someone keeps guessing? Sign in with a passkey, or in a browser you used before, or on the server: `./setup.sh recover-owner` ([Locked out](#locked-out)) prints a link that sets a new password and ends the delay; restarting the Dashboard ends it too. A failed sign-in you do not recognise in the security log means someone tried your password: change it, and turn on two-factor sign-in if it is off.

## Settings → Security

The person icon in the header opens **Settings → Security** (`/settings/security`):

| Section | What you can do |
| --- | --- |
| **Authenticator app** | Turn on two-factor sign-in with an authenticator app (scan the QR code, or type the key), get ten recovery codes, make new ones, or turn it off. Each needs your password. |
| **Sign-in code by email** | With [email](email.md) set up and your address verified: a 6-digit code by email as your second factor, instead of or next to the authenticator app. Turning it on or off needs your password. The authenticator app stays the better choice, and the admin pages need it (or a passkey). |
| **Passkeys** | Add a passkey (your phone's or computer's screen lock), or remove one. Passkeys work at the public address (`LIFE_OS_PUBLIC_URL`) only. |
| **Password** | Change it; every other session is signed out. "Also sign out my devices, API tokens, and connected apps" (ticked unless you untick it) signs out every paired phone and watch, every API token, and every connected app too, and this browser stays signed in. |
| **Where you are signed in** | Every session, with its browser and last use: sign one out, every one but this, or [everything at once](#sign-out-everywhere). |
| **Legacy access** | The owner only: turn [legacy access](#legacy-access) off. Turning it on is done on the server. |

Adding a passkey needs a sign-in from the last 12 hours; Life OS asks you to sign in again otherwise. Adding a second factor also proves it is still you: without one yet, a first passkey asks for your password (the authenticator app always does); with one already, a passkey or the authenticator app can be added only in a browser that signed in with it ("sign out and sign in again with it" otherwise). So someone who got hold of a signed-in browser cannot add a factor of their own.

**Proving it is still you.** Making an API token or a pairing code, and allowing an app to connect, needs a sign-in, or your password, from the last 12 hours. Otherwise the page asks for your password first, and then goes on. Wrong passwords there count as failed sign-ins in the security log; after 5 within 15 minutes, sign in again instead.

### Two-factor sign-in

An authenticator app (Google Authenticator, Aegis, 1Password, and others) shows a new 6-digit code every 30 seconds. Turn it on, scan the QR code, enter the code the app shows, and keep the ten **recovery codes** somewhere safe, such as a password manager: each signs you in once if your phone is not at hand. A passkey counts as two-factor too.

## Settings → Email

With [email](email.md) set up, **Settings → Email** (`/settings/email`) has your email address: add or change it (with a sign-in, or your password, from the last 12 hours), and verify it with the link Life OS sends (**not verified · Send link**). A verified address gets the "Forgot password?" link, sign-in codes by email, and security alerts. Below it, a switch for each kind of security alert: turn off the ones you don't want. They are yours: an admin cannot change them. Without email set up, the page is not there.

## Settings → Devices

**Settings → Devices** (`/settings/devices`) pairs the Life OS phone app with your account, and lists the phones and watches that are: each with its name, when it was paired, and its last use (to a minute).

- **Pair a phone**: **Show a pairing code** shows a QR code to scan in the app, and the code to type there if the camera does not work. It works once, for 5 minutes. A phone without a second screen pairs from the app instead: the app opens Life OS's sign-in in a browser tab, you sign in, confirm **Pair**, and the app gets its key.
- The phone gets a **device key** of its own: no password is stored on it, and signing the phone out ends only that phone. The phone makes one key for its watch, listed under it.
- **Sign out** next to a device revokes its key at once, and stops its push notifications. Signing a phone out signs its watch out too. Pair it again to use it.
- A paired device does what the app does (Today, captures, voice notes, notifications, updates) as you. It cannot manage your account, devices, or tokens, and it never opens the server's admin parts: on the phone those are the web app's, with its own sign-in.

The app's side is in [Phone and watch apps](phone-apps.md); the API it uses is in [Devices and tokens](../api/devices.md).

## API tokens

**Settings → API tokens** (`/settings/tokens`) makes tokens for your own scripts and development tools (`Authorization: Bearer lo_tok_…`).

- A token has a **name**, **access per module** (none, read, or read and write: Tasks, Calendar, Inbox, Food, Finance, Voice notes, Notifications, the Event Log), and an **expiry**: 90 days unless you pick another day, at most a year. It is shown once.
- **A development tool** (a switch): its changes show in the Event Log as the tool, `dev:<name>`, not as you. Development tools and agents use such a token rather than `X-Life-OS-Actor` once legacy access is off.
- A token reaches only the modules it names (`403 insufficient_scope` for another module, or for a write with read access; `403 credential_not_allowed` outside the modules, such as MCP or `/android/`), never the server's admin parts, and cannot manage your account, devices, or tokens. It can sign itself out (`POST /api/auth/devices/sign-out`). Expired tokens are listed as such for 30 days, then deleted.

## Connected apps

**Settings → Connected apps** (`/settings/connected-apps`) lists the AI assistants and tools you let use Life OS through MCP, with what they may do (read only, or read and change) and since when. **Disconnect** stops one at once. To connect one, add Life OS to it as a remote MCP server with the address shown there (`https://<your Life OS>/api/mcp/mcp`): the app opens Life OS, you sign in, and you choose whether it may only read, or also change things ([MCP → Signing in with OAuth](../services/mcp.md#signing-in-with-oauth)).

## Sign out everywhere

**Settings → Security → Sign out everywhere** ends, at once and together, every session of your account (this browser's too), every paired phone and watch, every API token, and every connected app. Use it when a device was lost or something looks wrong; then sign in again, pair your devices again, and make new tokens. An admin signing your account out, or disabling it, does the same, and so does setting a new password with a reset link; changing your password does it for the devices, tokens, and apps unless you untick the box. The security log shows each as "Devices, tokens, and apps signed out", with the reason.

## Settings → Security log

**Settings → Security log** (`/settings/security-log`) lists what concerns your account, newest first: every sign-in (with a password, an authenticator code, a recovery code, or a passkey), every failed one, sign-outs, password and two-factor and passkey changes, devices paired and signed out, API tokens made and revoked, apps connected and disconnected, signing out everywhere, and what an admin or the server did to the account. Each entry says when, what, who did it, and from which kind of device and address; an entry an admin did to your account does not say where the admin was. Failed sign-ins are one entry a day for each address, account, and reason, with how many times and the device of the first. It never holds anything you wrote: no titles, amounts, or messages, and not the username someone typed. Entries are kept for a year. A failed sign-in you do not recognise means someone tried your password: change it, and turn on two-factor sign-in if it is off.

The owner's log also has legacy access's use: one entry a day for each address and kind of device that used Life OS without signing in, with the number of requests.

## The server's admin

The owner, and later the admins the owner names, look after the server; they never see anyone's content. With an account signed in, the admin's parts need two-factor sign-in on it, and a sign-in with it in this browser: an authenticator code, a recovery code, or a passkey (or turning one of them on in this session). A browser that signed in with the password alone is asked to sign in again with the second factor. A paired phone's key and an API token never open them, the owner's included:

- **Status** shows every check and its details (the server's memory and disks, the containers, the backups, the AI plan's usage) and **Back up now**. Anyone else, and an admin without two-factor sign-in, sees one line for the modules they use: "Everything works." or "Calendar has a problem.".
- **All accounts' log** (`/admin/security-log`): the security log of every account, filtered by account, kind, and days. It also has the commands run on the server (`setup-code`, `recover-owner`, `legacy-access`, `sign-out-all`, a rotated key) and every admin action, refused ones too.
- **Diagnostics** (`/admin/diagnostics`): the services' server errors, counted by what went wrong and where (codes, never content), over the last day and week; kept 90 days.

Settings' pages link to them for the owner and admins. While [legacy access](#legacy-access) is on, a request without a sign-in still gets Status and Back up now as before; the admin pages always need a real sign-in.

## Legacy access

Before accounts, whoever reached Life OS was its owner. **Legacy access** keeps it that way while it is on: a request without a sign-in acts as the first account, exactly as before. A request that does carry a sign-in is always that account's.

- It is **on** after updating an install from before accounts (`./setup.sh update` writes `LIFE_OS_LEGACY_ACCESS=on` into `.env`), so that nothing changes for you, your browsers, and the phone and watch apps, which send no Life OS sign-in yet.
- It is **off** on a new install.
- The pages that are new with accounts (Settings, and the admin pages) need a real sign-in all the same. Status's details and Back up now, which are older, stay open to legacy access as the owner.
- The [security log](#settings--security-log) counts its use: one entry a day for each address and kind of device, with the number of requests. While it is on and an account exists, the Dashboard reminds you once a day.
- Turn it off in **Settings → Security** once the phone and watch apps are [paired with your account](#settings--devices) (from the app version that can pair). From then on, everything needs a sign-in: a browser's, a paired device's key, an API token, or a connected app's. On the server: `./setup.sh legacy-access off` (or no argument to see it).
- Turning it **on** is done on the server only: `./setup.sh legacy-access on`. It turns sign-in off for the whole server, so a browser cannot do it, not even the owner's (an old or stolen session must not be able to). It is refused while more than one account exists.

`LIFE_OS_LEGACY_ACCESS` in `.env` counts only once, the first time the Dashboard uses its database; afterwards the switch in Settings (off) and the command (on or off) decide.

## Locked out

- **Forgot the password, with email:** with [email](email.md) set up and your address verified, use **Forgot password?** on the sign-in page. It sends a one-time link, for 30 minutes, that works as the one below; two-factor sign-in stays on.
- **Forgot the password:** on the server, `./setup.sh recover-owner` prints a one-time link to set a new one (`https://…/reset/<code>`). It works once, for 24 hours, and signs out every session of the account, its paired phones and watches, its API tokens, and its connected apps: pair them again afterwards. Setting the new password also ends the account's delay after [failed sign-ins](#failed-sign-ins).
- **Lost the authenticator app and the recovery codes:** `./setup.sh recover-owner --reset-2fa` does the same and also turns two-factor off (the authenticator app, and sign-in codes by email); turn it on again afterwards.

## Sign everyone out

For an emergency (a stolen laptop, a leaked database copy, anything that looks like someone else got in): `./setup.sh sign-out-all` signs out every session, paired phone and watch, API token, and connected app of every account, yours too, at once, in one step; everyone signs in again with their password and two-factor, and pairs their devices again. It then says whether [legacy access](#legacy-access) is on: while it is, anyone who reaches Life OS still acts as the owner without signing in, so it offers to turn it off too (with `--yes` it only says so; `./setup.sh legacy-access off` turns it off). `--keep-devices` keeps the paired phones and watches signed in (everything else still goes). With Cloudflare Access in front, end its sessions too: [Cloudflare → Sign everyone out](../operations/cloudflare.md#sign-everyone-out). If the keys in `.env` may have leaked as well, rotate them ([Keys](#keys)).

## Keys

`setup.sh` writes three secrets into `.env` at the first setup, and `./setup.sh update` adds them to an older `.env`:

| Setting | What it is |
| --- | --- |
| `LIFE_OS_AUTH_SECRET` | Signs the session cookies and encrypts the two-factor secrets in the database. A backup of the accounts database is of little use without it: **keep `.env` with your backups**. The accounts keep a fingerprint of it (which gives nothing of it away): `./setup.sh restore` stops when the restored accounts were saved with another one, and the Status page's Sign-in check says so ([The accounts' secret](backups.md#the-accounts-secret)). |
| `LIFE_OS_IDENTITY_SIGNING_KEY` | The Ed25519 private key with which the Dashboard signs the short identity tokens the gateway hands the services. Only the Dashboard has it. |
| `LIFE_OS_TRUSTED_KEYS` | The public keys the services accept tokens from: the signing key's (and during a rotation the previous one too). |

The Dashboard refuses to start with `.env.example`'s `replace-with-…` placeholder in any of the three, which anyone can read, or with a `LIFE_OS_AUTH_SECRET` shorter than 32 bytes (`setup.sh` makes 64 characters, `openssl rand -hex 32`); its log says which. A new `LIFE_OS_AUTH_SECRET` signs everyone out and voids the two-factor secrets, so set a good one before the first account. The Dashboard notices: while a two-factor secret needs the old one, Status's **Sign-in** check is a problem and the log says to put the old secret back; it never re-encrypts or deletes the two-factor secrets itself. The Dashboard also checks the pair when it starts: it signs a test token and verifies it with `LIFE_OS_TRUSTED_KEYS`. If the trusted keys do not list the signing key, or list its `kid` with another public key, it logs `Life OS's sign-in settings are wrong: …` with the reason and answers every request with an error until `.env` is fixed and the Dashboard recreated.

`./setup.sh rotate-keys` makes a new signing key: the services trust the new and the current key first, then the Dashboard signs with the new one; the older key is dropped at the next rotation. Rotate after a suspected leak; there is no schedule. In a clone of the repository it prints the two `docker compose` commands to run instead.

In a clone of the repository, which `./setup.sh update` leaves alone, `./setup.sh account-keys` adds what an `.env` from before accounts lacks: the accounts database's password, the three keys, `LIFE_OS_LEGACY_ACCESS=on`, and the two optional settings, empty. It never prints a value and changes nothing else: a setting that has a value keeps it, whatever its format; only empty settings and the example's `replace-with-…` placeholders get new ones. If openssl cannot make the key, it stops and writes nothing. By hand: an Ed25519 key from `openssl genpkey -algorithm ed25519`, written as a JWK with a `kid` (as `setup.sh`'s `identity_key_pair` does), `LIFE_OS_TRUSTED_KEYS='{"keys":[<the same JWK without "d">]}'`, and `LIFE_OS_AUTH_SECRET` from `openssl rand -hex 32`.

## Cloudflare Access

With the Cloudflare Tunnel, the gateway still requires Cloudflare Access's token on every request through the tunnel, as before. Life OS's login comes on top. Once you trust the login alone, `LIFE_OS_REQUIRE_CLOUDFLARE_ACCESS=off` in `.env` (then recreate the gateway) makes it the only gate on the tunnel; the Access application must then let the hostname through ([Cloudflare](../operations/cloudflare.md)).
