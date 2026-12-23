# se-sign relay

The relay serves the ssh-agent protocol on `/run/se-sign/agent.sock` and sends each signing
request to the paired device that holds the key. A relay pairs up to 4 signer devices: the
iPhone, and the desk signer on the Mac (`se-sign-desk`, YubiKey keys). The phone signs with a
Secure Enclave key after Face ID. The relay never signs anything itself. The contract with the
app is `../docs/design.md`.

- `se-sign serve`: the daemon (systemd unit in `deploy/se-sign.service`, LaunchAgent in
  `deploy/macos/`).
- `se-sign pair`: prints a one-time `sesign://pair` link, and a QR code if `qrencode` is
  installed. The link works once, for 10 minutes.
- `se-sign unpair [device]`: with no argument, removes every device. With a device name, removes
  only that device. Pending requests of a removed device fail.
- `se-sign devices`: lists the paired devices with their key names, push state, pairing time,
  and transport key fingerprint.
- `se-sign status`: prints `pending N`, the number of requests that wait for a device.
- `se-sign cert -key <name> -in <key.pub> -out <key-cert.pub> [-sock <path>]`: asks the
  phone for an OpenSSH user certificate for `key.pub`, signed by the paired key `<name>`
  (`ssh-ca`). You pick the validity time on the phone. The command uses
  `$SSH_AUTH_SOCK` unless `-sock` is given, waits at most 75 seconds, and writes the
  certificate with mode `0600`. It needs no root and reads no config. On a denial or a
  timeout it prints `se-sign: certificate refused or timed out` and exits 1.
  `-key` also takes a comma list, such as `yk-ca,ssh-ca`. The command then sends
  `cert-any`: every device that holds one of the keys gets the request, and the first
  approval wins. It prints `se-sign: signed by <name>`. A relay without `cert-any` gets a
  pick and a request to the picked key (see "Picking the signer by presence").
- `se-sign-git`: git's `gpg.ssh.program`. It sends the commit to the relay, then runs
  `/usr/bin/ssh-keygen`.

## Build

```sh
cd relay
go vet ./... && go test -race ./...
deploy/build.sh        # dist/se-sign-<version>-linux-amd64/, with SHA256SUMS and VERSION
```

`deploy/build.sh` builds with Go `1.26.12` (`SE_SIGN_GO`), stamps the version from
`git describe`, and refuses a tree with changes. The bundle holds everything
`deploy/install.sh` needs. Copy the folder to the server and run `install.sh` from it. It checks
`SHA256SUMS` first. `se-sign version` prints the stamp. When you build from the public repo's
history, the stamp is the public commit, so state which repo it names.

## Install (as root, on the Linux server)

`deploy/install.sh` does steps 1 to 5. By hand:

1. Make the user and group:
   `useradd --system --home-dir /var/lib/se-sign --shell /usr/sbin/nologin se-sign`
2. Let the agent's users reach the socket:
   `usermod -aG se-sign agent` (the user the agent runs as).
3. Install the binaries:
   `install -o root -g root -m 0755 se-sign se-sign-git /usr/local/bin/`
4. Install the config and the APNs key:
   `install -d -o root -g root -m 0755 /etc/se-sign`
   `install -o root -g root -m 0644 config.json /etc/se-sign/config.json`
   `install -o root -g root -m 0600 apns.p8 /etc/se-sign/apns.p8`
5. Install and start the unit. With an APNs key, also install the drop-in that hands the key to
   the relay as a systemd credential, and set `apns.key_file` to
   `/run/credentials/se-sign.service/apns.p8`:
   `install -m 0644 se-sign.service /etc/systemd/system/`
   `install -D -m 0644 se-sign-apns.conf /etc/systemd/system/se-sign.service.d/apns.conf`
   `systemctl daemon-reload && systemctl enable --now se-sign`
6. Pair: `se-sign pair` (as root), then scan the QR code with the iPhone.
7. Point clients at it: `SSH_AUTH_SOCK=/run/se-sign/agent.sock`. For git:
   `git config --global gpg.format ssh`, `gpg.ssh.program /usr/local/bin/se-sign-git`, and
   `user.signingkey` set to the git key line with a `key::` prefix.

Without the APNs key the relay still works. Requests then wait in the app's list. With it,
set `apns.key_id`, `apns.team_id`, and `apns.topic` (the app's bundle ID) in the config.

## Automatic updates (Linux)

The relay can update itself from signed commits of `main`, like SE Sign Desk. It is off by
default. `deploy/install.sh` installs the updater, but does not turn it on.

1. Install Go 1.26.12 or later and git on the server. Go must be in `PATH` or in
   `/usr/local/go/bin`.
2. On your Mac, get the commit you trust: `git rev-parse origin/main`.
3. On the server, as root: `se-sign-update enable <commit>`. It prints the keys that may sign
   updates. Make sure that they are yours.

The timer then checks 15 minutes after boot, and then every 6 hours. Other commands:
`se-sign-update now` (check now and show the log), `se-sign-update status`, and
`se-sign-update disable`. For another clone or branch, add `--repo <url>` or `--branch <name>`
to `enable`.

Each check does these steps:

1. As a dynamic user with no privileges, it fetches the branch into
   `/var/lib/se-sign-update/src.git`.
2. It stops when the newest commit is the installed commit, or a commit that failed before.
3. The newest commit must follow the installed commit. A key in the pinned
   `/etc/se-sign/update/allowed_signers` must sign it with SSH. The updater never uses the
   `allowed_signers` file of the clone for this check.
4. It builds `relay/` of that commit from a clean extract (`git archive`).
5. As root, it waits until no request is pending (`se-sign status`), at most 30 minutes. A
   restart fails pending requests.
6. It keeps the installed files in `/usr/local/lib/se-sign/previous`, swaps in the new binaries
   and unit files, and restarts the relay.
7. The new relay must answer on its control socket within 30 seconds and then keep running for
   10 seconds. If it does not, the updater puts back the old files, restarts the relay, and
   skips that commit until a newer one comes.
8. After a good update, the `allowed_signers` of the new commit becomes the pinned file.

The journal of `se-sign-update.service` has one `update:` line for each step. To add or revoke
a key, change `allowed_signers` at the repo root in a commit that a key in the old file signs.
The updater never changes `/etc/se-sign/config.json` or the relay's state.

| Path | Mode | What |
|------|------|------|
| `/usr/local/sbin/se-sign-update` | `0755` root | The updater |
| `/etc/systemd/system/se-sign-update.{service,timer}` | `0644` root | Its units |
| `/etc/se-sign/update/` | `0644` root | `source`, `commit`, the pinned `allowed_signers`, `failed-commit` |
| `/var/lib/se-sign-update/` | dynamic user | The clone, the Go cache, and the build |
| `/usr/local/lib/se-sign/previous/` | root | The files of the last good install |

For time-limited SSH access with certificates, see `../contrib/`: an unlock helper for this
machine and a session cap for the SSH server.

## macOS

On the Mac the relay runs as you, in a LaunchAgent (`se-sign.relay`). Agents run as
you too, so no extra user or group is needed. The relay reads the caller's uid and pid from the
kernel (`LOCAL_PEERCRED`, `LOCAL_PEERPID`). It reads exe, cmdline, cwd, and the parent chain
with `sysctl` and `proc_info`. For a process of another user those fields stay empty.

| Path | Mode | What |
|------|------|------|
| `~/.local/bin/se-sign`, `se-sign-git`, `se-sign-git-setup` | `0755` | The binaries |
| `~/.config/se-sign/config.json` | `0600` | Config. See `deploy/macos/config.example.json`. |
| `~/.config/se-sign/apns.p8` | `0600` | The APNs key, optional |
| `~/.config/se-sign/agent.env` | `0644` | What an agent sources to use the relay |
| `~/.local/state/se-sign/` | `0700` | `relay.key` and `pairing.json` |
| `~/.local/state/se-sign/run/agent.sock` | `0600` | The agent socket |
| `~/Library/Logs/se-sign.log` | | The log |

The relay listens on `127.0.0.1:7443` only. Tailscale Serve gives the phone an HTTPS name:
`tailscale serve --bg --https=8443 http://127.0.0.1:7443`. The relay URL is then
`https://<mac>.<tailnet>.ts.net:8443`. Do not serve it under a path on port 443. The phone signs
the full path, so a path prefix breaks the relay's check of each call.

`local_url` (`http://127.0.0.1:7443`, the address in `listen`) lets the desk app on the same Mac sign when the ts.net
URL fails, for example with no internet. New pairing links carry it. For a desk that paired
before you set it, run `se-sign-desk local <relay name> http://127.0.0.1:7443`. See
"Offline fallback" in `docs/design.md`.

Install (no sudo): `deploy/macos/install.sh https://my-mac.example-tailnet.ts.net:8443`.
Add `--dry-run` to see each step first. Add `--from DIR` to copy built binaries that match
`DIR/SHA256SUMS`. The script prints the next steps.

There are two ways to use the relay on a Mac:

- **Agents only.** Your own ssh and git keep the YubiKey.
  `se-sign-git-setup --env > ~/.config/se-sign/agent.env`, then `. ~/.config/se-sign/agent.env`
  before you start the agent.
- **Everything.** `se-sign-mac on` routes every ssh login and git signature on the Mac, yours
  included, through the relay. Each one then needs an Approve on the desk card or the phone,
  so you see what an agent signs. `se-sign-mac off` puts back what it changed, and
  `se-sign-mac status` shows what is in effect. It sets `launchctl setenv SSH_AUTH_SOCK` to the
  relay (again at each login, with the `se-sign.route` LaunchAgent), and git's
  `gpg.ssh.program` and `se-sign.prefer`. Shells and apps pick it up when they start, so open
  a new shell and restart apps that run agents. Your shell must not set `SSH_AUTH_SOCK` to a
  fixed path. To load a YubiKey into the macOS ssh-agent while the route is on, use
  [yk-load](https://github.com/evanmroche/yk-load), which always picks the macOS agent, or
  `SSH_AUTH_SOCK=$(se-sign-mac real-sock) ssh-add -s <PKCS#11 library>`. The desk signer
  always uses the macOS ssh-agent, never the relay. This shows you each request and lets you
  refuse it. It does not stop a program that runs as you from using the macOS ssh-agent
  directly.

Limits on the Mac:

- Any process that runs as you can use the socket, read `relay.key`, and change the binaries.
  It still cannot sign without Face ID. For more, install the binaries root-owned in
  `/usr/local/bin` (`SE_SIGN_BIN=/usr/local/bin`, with sudo for that step).
- An outbound firewall (Little Snitch, LuLu) must let `se-sign` reach
  `api.push.apple.com` and `api.sandbox.push.apple.com` on port 443. If it does not, the push
  times out, the phone gets no notification, and the request fails after 60 seconds unless
  the app is open.
- When the Mac sleeps or its tailnet link drops, the phone cannot fetch a request. The request
  fails after 60 seconds. Run it again.

## Files

| Path | Mode | What |
|------|------|------|
| `/usr/local/bin/se-sign`, `/usr/local/bin/se-sign-git` | `0755` root | The binaries |
| `/etc/se-sign/config.json` | `0644` root | Config, no secrets |
| `/etc/se-sign/apns.p8` | `0600` root | The APNs key, passed to the relay as a systemd credential |
| `/var/lib/se-sign/relay.key` | `0600` se-sign | The relay's Ed25519 seed, made on first start |
| `/var/lib/se-sign/pairing.json` | `0600` se-sign | The paired devices |
| `/run/se-sign/agent.sock` | `0660` se-sign:se-sign | The agent socket |
| `/run/se-sign/control.sock` | `0600` se-sign | `pair`, `unpair`, and `devices` |

## Notes

- The agent extension `cert@se-sign.evanmroche.com` carries `string key name`,
  `string public key blob`. The relay makes a normal request (`key` = the name, `data` = the
  key blob). On approval the agent answers `SUCCESS` followed by `string certificate blob`.
  Otherwise it answers `FAILURE`.
- Before the relay accepts a certificate from the phone, all of these must be true:
  - It is a user certificate for the requested key, signed by the named paired key, and the
    signature verifies.
  - It names one principal: `se-sign-<relay name>`.
  - Its key ID is `se-sign <relay name> req=<request id> until=<valid before>`.
  - It ends in the future, and at most 8h05m from now.
  - It starts at most 5 minutes before now and at most 1 minute after now. The whole window
    is at most 8h10m.
  - Its extensions are `permit-pty` only, and it has no critical options.

  A bad certificate gets `400`, and the request stays pending.
- Request limits: at most `rate.max` requests in `rate.window_seconds` in total, and at most
  half of `rate.max` (at least 1) for one uid. So one local user cannot use every slot.
  Refused requests do not count. Only the total limit sends the ntfy message.
- Agent socket limits: at most 32 connections at once, and at most 8 for one uid. The relay
  closes an extra connection at once. A connection that sends no message for 10 minutes is
  closed. The wait for the phone does not count as idle time.

- The caller's `exe` and `cwd` need ptrace access to the caller's process. The unit gives the
  relay no capabilities, so for a caller that runs as another user these two fields are empty.
  `cmdline` and the `chain` of process names are still filled in.
- The journal gets one line per request: id, key name, caller, result, and time to answer.
  It never gets the data or the payload.
- The control socket takes one line: `pair`, `unpair`, `unpair <device>`, or `devices`. It
  answers with one JSON line: `{"ok":true,"link":"..."}`, `{"ok":true}`,
  `{"ok":true,"devices":[...]}`, or `{"ok":false,"error":"..."}`. Each device entry has
  `device`, `transport_fp`, `keys`, `push`, and `paired`.

## Several devices

- Each pairing adds a device. A new pairing replaces every device with the same device name,
  the same transport key, or a key in common. So a device that pairs again replaces its old
  entry.
- Key names and keys must be unique across devices. A pairing that takes a key name from a
  device it does not replace gets `409`. So does a fifth device. The pairing code stays usable
  after a `409`.
- A request goes to the device that holds its key. Only that device gets the push, sees the
  request in its list, and can read or answer it. Another device gets `404`. The Request object
  names the device in `device`.
- The relay finds the device by the transport key that verifies the call. The headers do not
  name it.
- `pairing.json` holds `{"devices":[...]}`. A file in the old one-device format loads as one
  device, with no new pairing. The relay writes the new format at the next change.

## Picking the signer by presence

- The desk signer sends `POST /v1/presence` with `{"active": true|false, "keys": [...]}`,
  signed like every other call. Each name must be one of that device's own keys, at most 16. A
  bad body or another device's key name gets `400`. The relay keeps the last report per device,
  with its own receive time. A report older than 20 seconds counts as inactive. A re-pair or
  an unpair drops the report. A push token update keeps it.
- The agent extension `pick@se-sign.evanmroche.com` takes `string "a,b,c"` (at most 8 names). The
  answer is `SUCCESS`, `string name`, `string public key blob`: the first candidate whose
  device has a fresh active report that lists it, else the last candidate that is a paired
  key. Unknown names are skipped. No paired candidate, or a bad list: `FAILURE`. A pick makes
  no request and needs no phone. The journal gets one `pick` line with the caller, the
  candidates, the chosen key, and the reason (`active` or `fallback`).
- `se-sign-git` asks for a pick for `-Y sign` only, when `$SE_SIGN_PREFER` or
  `git config se-sign.prefer` is set. It writes the picked key to a `0600` temp file, passes
  that file to `ssh-keygen` as `-f`, and removes it afterwards. The payload still goes first.
  If the pick fails, it signs with the `-f` key from git (`user.signingkey`).
- The agent extension `cert-any@se-sign.evanmroche.com` takes `string "a,b,c"` and
  `string public key blob`. It works like `sign-any`: one request per device that holds a
  candidate, no request to a device whose fresh presence report leaves the key out, and the
  first approval wins. While the desk reports active, the phone's push waits, as for
  `sign-any`. The answer is `SUCCESS`, `string name`, `string certificate blob`. A denial,
  an expiry, or a failure after the request was made answers `EXTENSION_FAILURE`. A request
  that was never made answers `FAILURE`.
- `se-sign-git-setup` sets `se-sign.prefer` to `yk-git,git` when the relay lists both
  `yubikey-yk-git` and `iphone-se-sign-git`. `--undo` removes it, and `--env` prints it as a
  fourth `GIT_CONFIG_*` entry.
