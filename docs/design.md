# SE Sign: system design and protocol

Status: version 1. This file is the contract between the relay (`relay/`, Go) and the app
(`app/`, Swift). Change it first, then the code on both sides.

## Overview

```
agent on a server (ssh, git, an unlock helper)
   |  SSH_AUTH_SOCK=/run/se-sign/agent.sock          (ssh-agent protocol)
   v
se-sign relay on the VM  ----- APNs push: request ID only ----->  iPhone
   ^                                                                |
   |  HTTPS through a reverse proxy (private network)                 |
   +---- GET /v1/requests/{id}, POST /v1/requests/{id}/answer <-----+
```

1. A client (`ssh`, `ssh-keygen -Y sign`) asks the relay's agent socket for a signature.
2. The relay stores a request and sends an APNs push that holds the request ID only.
3. The notification service extension fetches the request, checks the relay's signature on it,
   runs the checks, and writes the banner text.
4. The owner presses and holds the banner. The content extension fetches the request again,
   runs the checks again, and shows the card.
5. **Approve** signs with the Face ID key in the content extension and posts the signature.
   **Deny** posts a denial. The relay returns the signature (or a failure) to the client.

Findings from the prototype that fixed this shape:

- A Secure Enclave key with `.biometryCurrentSet` signs in the content extension, with Face ID,
  phone unlocked or locked. On the lock screen iOS asks for an unlock before the card shows.
- The same key fails from any background process (`-1004 User interaction required`). So the
  app never signs in the background, and the notification has **no actions**.
- Live Activity buttons run in the background. They are not used.

## Keys

All three keys are P-256 keys in the Secure Enclave, made by the app, never exported. They live
in the keychain group `<TEAM>.<bundle id>`, so the app and both extensions use them.

| Name (tag) | Access control | Accessible | Use |
|------------|----------------|------------|-----|
| `<bundle id>.login` | `.privateKeyUsage` + `.biometryCurrentSet` | passcode set, this device | SSH logins only |
| `<bundle id>.git` | `.privateKeyUsage` + `.biometryCurrentSet` | passcode set, this device | `sshsig` with namespace `git` only |
| `<bundle id>.transport` | `.privateKeyUsage` | after first unlock, this device | Signs the phone's API calls. No Face ID. |

The SSH public keys are `ecdsa-sha2-nistp256`. Their comments are `iphone-se-sign-login` and
`iphone-se-sign-git`.

A new Face ID enrolment kills the login and git keys. The app then makes new ones, and the
owner installs the new public keys again.

## Encodings

- `b64`: standard base64 with padding.
- `b64url`: base64url with no padding.
- SSH wire types (`string`, `uint32`, `mpint`, `bool`, `byte`) follow RFC 4251.
- A **public key blob** is the SSH wire form of a public key (the base64 part of an
  `authorized_keys` line, decoded).
- A **signature blob** is the SSH wire form of a signature: `string algorithm`,
  `string signature`. For `ecdsa-sha2-nistp256` the inner string is `mpint r`, `mpint s`.
- All JSON is UTF-8. Times are Unix seconds (integers).

## Relay identity and pairing

Each relay has an Ed25519 key, made on first start, in `/var/lib/se-sign/relay.key`. Its ID is
`rk` = the first 8 bytes of `SHA-256(public key)`, as lowercase hex (16 characters).

`se-sign pair` prints a pairing link, and a QR code of it if `qrencode` is installed:

```
sesign://pair?v=1&name=<relay name>&url=<base URL>&key=<b64url Ed25519 public key>&code=<b64url 16 random bytes>
```

- The code is valid for 10 minutes and for one use. A new `se-sign pair` replaces it.
- The iOS Camera app opens the link in SE Sign. The app also accepts a pasted link.
- The app shows the relay name and URL, and asks the owner to confirm.

`POST /v1/pair` carries no phone signature. The code authenticates it. Body:

```json
{
  "code": "<b64url>",
  "device": "iPhone",
  "apns_token": "<hex>",
  "apns_env": "development",
  "transport_key": "<b64 X9.63 uncompressed P-256 point, 65 bytes>",
  "keys": {
    "login": "ecdsa-sha2-nistp256 AAAA... iphone-se-sign-login",
    "git": "ecdsa-sha2-nistp256 AAAA... iphone-se-sign-git"
  }
}
```

- `keys` maps a key name to its `authorized_keys` line. Names are 1 to 32 characters of
  `a-z`, `0-9`, and `-`. The relay accepts any names and any number of keys (at most 16), and
  does not give them a meaning: the phone decides what each key may sign (see "Adding a
  method"). Version 1 of the app sends `login` and `git`.

- `apns_env` is `development` (Xcode builds) or `production` (TestFlight).
- A relay holds one phone. A new pairing replaces the old one.
- The response is `{"relay": "<name>", "rk": "<rk>"}`, signed like every relay response.
- `se-sign unpair` deletes the pairing. The agent then lists no keys.

## Relay responses

Every JSON response from the relay carries the header:

```
SE-Sign-Signature: <b64 Ed25519 signature>
```

over the bytes `se-sign-relay-v1\n` + request path + `\n` + response body. The path is the
URL path the phone asked for, with no query (for example `/v1/requests/AbC`). The app drops a
response whose signature does not verify with the pinned relay key.

Errors are JSON too: `{"error": "<text>"}` with a 4xx or 5xx status, and they are signed.

## Phone authentication

Every call except `POST /v1/pair` carries three headers:

```
SE-Sign-Time:  <Unix seconds>
SE-Sign-Nonce: <b64url 16 random bytes>
SE-Sign-Auth:  <b64 DER ECDSA P-256 SHA-256 signature by the transport key>
```

The signed bytes are:

```
se-sign-phone-v1\n<METHOD>\n<path>\n<time>\n<nonce>\n<hex SHA-256 of the body>
```

The body is empty for `GET`, so its hash is the SHA-256 of zero bytes. The relay accepts a
time within 120 seconds of its clock and refuses a nonce it saw in the last 10 minutes. On a
failure it answers `401`.

## API

All paths are under the relay's base URL (`https://signer.example.com`).

| Method and path | Body | Response |
|-----------------|------|----------|
| `POST /v1/pair` | pairing body above | `{"relay","rk"}` |
| `POST /v1/token` | `{"apns_token","apns_env"}` | `{"ok": true}` |
| `POST /v1/keys` | `{"keys": {"<name>": "<authorized_keys line>", ...}}` | `{"ok": true, "keys": ["<name>", ...]}`, sorted |
| `POST /v1/presence` | `{"active": true\|false, "keys": ["<name>", ...]}` | `{"ok": true}` |
| `GET /v1/requests` | none | `{"requests": [Request, ...]}`, pending ones only, oldest first |
| `GET /v1/requests/{id}` | none | `Request`, in any state, kept 10 minutes after it ends |
| `POST /v1/requests/{id}/answer` | `{"approve": true, "signature": "<b64 signature blob>"}` or `{"approve": false}` | `Request` with its new state |

`answer` on a request that is not `pending` answers `409` with the current `Request`. Before it
returns an approval to the client, the relay verifies the signature blob over `data` with
`public_key`. A bad signature answers `400` and leaves the request pending.

## The Request object

```json
{
  "id": "<b64url 16 bytes>",
  "relay": "build-vm",
  "rk": "<rk>",
  "state": "pending",
  "created": 1797465600,
  "expires": 1797465660,
  "key": "login",
  "public_key": "<b64 public key blob>",
  "data": "<b64 the exact bytes the client asked the agent to sign>",
  "flags": 0,
  "caller": {
    "uid": 1001,
    "user": "ops",
    "pid": 4123,
    "exe": "/usr/bin/ssh",
    "cmdline": "ssh -o BatchMode=yes root@server true",
    "cwd": "/home/ops/project",
    "chain": ["ssh", "unlock", "bash", "agent"]
  },
  "binds": [
    {
      "host_key": "<b64 public key blob>",
      "session_id": "<b64>",
      "signature": "<b64 signature blob>",
      "forwarding": false
    }
  ],
  "payload": null,
  "result": null,
  "remote": "https://github.com/acme/widgets.git"
}
```

- `state`: `pending`, `approved`, `denied`, `expired`, or `failed`.
- `key`: the name of the paired key that `public_key` matches (`login` or `git` in version 1).
- `caller` comes from `SO_PEERCRED` and `/proc` at the time of the request. `chain` is the
  `comm` names of the process and up to 4 parents. The phone shows it as the VM's claim.
- `binds`: every `session-bind@openssh.com` the client sent on this agent connection, in order.
  Empty for a git signature.
- `payload`: for an `sshsig` request (the data starts with `SSHSIG`), the b64 payload that the
  git wrapper sent and whose SHA-512 matches the hash inside `data`. Otherwise `null`. The relay
  does this for any key name.
- `result`: `null`, or a short text when the state is `denied`, `expired`, or `failed`.
- `remote`: the URL of the repo's remote that the git wrapper sent with the payload, without a
  user, password, query, or fragment. Left out when there is none. The phone shows it as the
  VM's claim.

## The checks (the app)

The app shows only what it checked itself. Text that only the relay vouches for (caller, cwd,
`chain`) is labeled **VM says**. The checks run in the service extension (banner text), the
content extension (card), and the app (its request list), with the same code (`SESignCore`).

Common checks, for every request:

1. The relay response signature verifies with the pinned key of the relay that `rk` names.
2. `public_key` equals the phone's own login key blob if `key` is `login`, or its git key blob if
   `key` is `git`. Anything else: **Refused: unknown key**.
3. `expires` is in the future and `state` is `pending`. Otherwise the card shows the state and
   offers no Approve.

**SSH login** (`key` is `login`):

1. `data` parses as a user-auth request: `string session_id`, `byte 50`, `string user`,
   `string service`, `string method`, `bool true`, `string algorithm`,
   `string public key blob`. The method is `publickey`, or
   `publickey-hostbound-v00@openssh.com` (OpenSSH 8.9 and later), which adds
   `string server host key`. That host key must equal the last bind's `host_key`. Anything
   else: **Refused: not a login request**.
2. The public key blob in `data` equals `public_key`, and the algorithm is
   `ecdsa-sha2-nistp256`.
3. `binds` is not empty. The last bind's `session_id` equals the `session_id` in `data`.
4. The last bind's signature verifies over its `session_id` with its `host_key`. The app
   supports `ssh-ed25519`, `ecdsa-sha2-nistp256`, `ecdsa-sha2-nistp384`,
   `ecdsa-sha2-nistp521`, `rsa-sha2-256`, and `rsa-sha2-512`.
5. Any bind with `forwarding: true`: the card warns **through a forwarded agent** in red.
6. The host is named from the app's pinned host keys (SHA-256 fingerprint to a name). An
   unknown host key shows its fingerprint in red, and the card offers **Trust this host** with
   a name the owner types. Approve still works for an unknown host.

The card shows: `user@host`, the host key fingerprint, the caller (VM says), and the relay.

**Git signature** (`key` is `git`):

1. `data` parses as an `sshsig` signed-data blob: the 6 bytes `SSHSIG`, `string namespace`,
   `string reserved`, `string hash_algorithm`, `string hash`. Anything else:
   **Refused: not a signature request**.
2. `namespace` is `git`, and `hash_algorithm` is `sha512`.
3. `payload` is present, and its SHA-512 equals `hash`. A mismatch:
   **Refused: payload does not match**, with no Approve.
4. The payload parses as a git commit (or tag) object: header lines, a blank line, then the
   message.

The card shows: the first line of the message, the author, the tree and parents (short), the
body (scrollable, at most 20 lines), and the repo (VM says). The Repo row shows `remote` as host
and path, for example `github.com/acme/widgets`. Without a usable `remote`, it shows the
caller's `cwd`. With a remote, the `cwd` is in a Folder row that only "Show details" shows.

**Signing**: the app signs `data` with `ecdsaSignatureMessageX962SHA256` (the Secure Enclave
hashes it with SHA-256), converts the DER signature to `mpint r`, `mpint s`, and posts the
signature blob.

## The agent protocol (the relay)

The relay serves the ssh-agent protocol on `/run/se-sign/agent.sock`, mode `0660`, group
`se-sign`. It keeps state per connection.

| Message | Answer |
|---------|--------|
| `REQUEST_IDENTITIES` | Every paired key, sorted by name, with the comment from its line. None if not paired. |
| `SIGN_REQUEST` for a paired key | Waits for the phone (60 seconds), then the signature or `FAILURE` |
| `SIGN_REQUEST` for another key | `FAILURE` |
| extension `session-bind@openssh.com` | The relay verifies the bind signature, stores the bind on the connection, `SUCCESS`. A bad signature: `FAILURE`. |
| extension `payload@se-sign.evanmroche.com` | Contents: `string payload`, at most 1 MiB, then an optional `string remote`. Stored for the caller's uid by its SHA-512, for 120 seconds. The relay drops a remote over 512 bytes, or with control or format characters, and keeps the payload. `SUCCESS`. |
| anything else (add, remove, lock, other extensions) | `FAILURE` |

- At most one pending request per agent connection, and per uid at most 3.
- At most 20 requests in 10 minutes in total, and half of that per uid, so one local user
  cannot use up the slots the owner needs. Refused requests do not count. The first refusal of
  the total limit in a window sends one ntfy message.
- At most 32 agent connections at once, and 8 per uid. A connection idle for 10 minutes is
  closed, but never while its request waits for the phone.
- The relay never signs anything. It only passes the phone's signature on.
- The journal gets one line per request: id, key, caller user, pid, `exe`, the result, and the
  time to answer. Never `data` or `payload`.

## The git wrapper

`/usr/local/bin/se-sign-git` is `gpg.ssh.program`. For `-Y sign`, it reads the payload file
(the last argument), sends it to `$SSH_AUTH_SOCK` with the `payload@se-sign.evanmroche.com`
extension, then runs `/usr/bin/ssh-keygen` with the same arguments. If the extension fails, it
exits 1 and signs nothing. Every other mode goes straight to `ssh-keygen`.

With the payload, the wrapper sends the repo's remote: `origin`, or the only remote. It reads
the URL with `git config`, which runs no hooks. It removes the user, password, query, and
fragment first, so an HTTPS token never leaves the VM. A relay that refuses the remote gets the
payload alone.

## Push

The relay sends to `api.push.apple.com` (production) or `api.sandbox.push.apple.com`
(development), as `apns_env` says, over HTTP/2 with a token from the `.p8` key (ES256 JWT,
renewed every 50 minutes).

```
apns-topic: <bundle id>
apns-push-type: alert
apns-priority: 10
apns-expiration: <request expires>
apns-collapse-id: <request id>
```

```json
{
  "aps": {
    "alert": {"title": "SE Sign", "body": "New request from build-vm"},
    "sound": "default",
    "mutable-content": 1,
    "interruption-level": "time-sensitive",
    "category": "SIGN_REQUEST",
    "thread-id": "se-sign"
  },
  "rid": "<request id>",
  "rk": "<rk>"
}
```

Without an APNs key, the relay still works: the request waits in the app's list.

## The relay's files

| Path | Mode | What |
|------|------|------|
| `/usr/local/bin/se-sign`, `/usr/local/bin/se-sign-git` | `0755` root | The binaries |
| `/etc/se-sign/config.json` | `0644` root | Config, no secrets |
| `/etc/se-sign/apns.p8` | `0600` root:root | The APNs key. systemd hands the relay a copy (`LoadCredential`, drop-in `se-sign.service.d/apns.conf`), so `apns.key_file` is `/run/credentials/se-sign.service/apns.p8`. |
| `/var/lib/se-sign/relay.key` | `0600` se-sign | The relay's Ed25519 seed |
| `/var/lib/se-sign/pairing.json` | `0600` se-sign | The paired phone: keys and push token |
| `/run/se-sign/agent.sock` | `0660` se-sign:se-sign | The agent socket |
| `/run/se-sign/control.sock` | `0600` se-sign | `se-sign pair` and `unpair` talk to the daemon here |

`config.json`:

```json
{
  "name": "build-vm",
  "url": "https://signer.example.com",
  "listen": "0.0.0.0:7443",
  "allow_from": ["10.0.0.2"],
  "apns": {"key_file": "/run/credentials/se-sign.service/apns.p8", "key_id": "ABC123DEFG", "team_id": "ABCDE12345", "topic": "com.example.sesign"},
  "ntfy_url": "",
  "timeout_seconds": 60,
  "rate": {"max": 20, "window_seconds": 600}
}
```

`allow_from` lists the source addresses the HTTP listener accepts. Empty means any.

`se-sign pair` and `se-sign unpair` run as root or as `se-sign`, and talk to the running daemon
on its control socket.

## Adding a method

A method is one kind of thing the phone signs: an SSH login, a git signature, and later
perhaps a file signature or a login with its own key. Each one is a key name plus a check.

- **The relay knows no methods.** It lists the paired keys, passes the key name, attaches an
  `sshsig` payload when there is one, and returns the signature. A new method needs no relay
  change, unless it needs new input the way git needs its payload.
- **The app holds one check per method** (`RequestCheck` in `SESignCore`). A check names the
  key it uses, refuses data it does not understand, and builds the card. The registry
  `Checks.all` lists them. A key with no check refuses everything.
- **To add a method:** add a key to `PhoneKey`, write its `RequestCheck`, add it to
  `Checks.all`, and add tests with good and tampered data. Then pair each relay again, so the
  relay learns the new key.
- **A new SSH server is not a new method.** Add the login key line to the server's
  `authorized_keys`. On the first login the card shows the host key in red, and the owner names
  the host with **Trust this host**.

## Method `ssh-ca`: SSH access for a chosen time

A `login` approval authorizes one SSH login. An
`ssh-ca` approval authorizes SSH logins for a time the owner picks on the card (15 minutes,
1 hour, 4 hours, or 8 hours). The phone signs an OpenSSH user certificate once, with Face ID,
and **the server enforces the end time**. The VM cannot extend it.

Why a certificate: iOS keeps a Face ID approval for at most 5 minutes, and only inside one
process, so the phone cannot pre-approve later signatures. sshd checks a certificate's
validity at each login (`PROTOCOL.certkeys`, `sshkey_cert_check_authority`).

### The key

A fourth Secure Enclave key, `<bundle id>.ssh-ca` (name `ssh-ca`, comment
`iphone-se-sign-ca`), with `.biometryCurrentSet`. It signs certificates only. The relay lists
it like every paired key.

### The request

The client sends the agent extension `cert@se-sign.evanmroche.com`. Contents:
`string key name` (`ssh-ca`), `string public key blob` (the key to certify). The relay checks
that the key name is paired and the blob parses, then makes a Request with `key` = the key name
and `data` = the public key blob (b64), and waits like a sign request. On approval the agent
answers `SUCCESS` followed by `string certificate blob`. On anything else it answers
`FAILURE`.

The relay verifies the certificate before it returns it: it parses as a user certificate, its
key equals `data`, its signature key equals the paired key with that name, its signature
verifies, and it is valid now. It also refuses any certificate that the phone would not build
(security review `2026-12-16`): the one principal must be `se-sign-<relay name>`, the key ID
must be `se-sign <relay name> req=<this request> until=<valid_before>`, optionally followed by
` once` for a one-time certificate that must end within 3 minutes, it must end within
8 hours 5 minutes, it must carry exactly the `permit-pty` extension, and no critical options. Otherwise `answer` gets `400` and the request stays pending.
The `answer` body carries the certificate blob in `signature`.

### What the phone builds

The relay sends only the public key. The phone fills every other field itself
(`PROTOCOL.certkeys`):

| Field | Value |
|-------|-------|
| type | `<key type>-cert-v01@openssh.com` for `ssh-ed25519` or `ecdsa-sha2-nistp256` keys. Others are refused. |
| nonce | 32 random bytes |
| serial | 8 random bytes |
| type | 1 (user) |
| key ID | `se-sign <relay name> req=<request id> until=<valid_before>` |
| principals | one: `se-sign-<relay name>`, from the phone's pinned pairing |
| valid after | now minus 60 seconds |
| valid before | now plus the chosen time |
| critical options | none (the host's `cert-authority` line carries `from=`) |
| extensions | `permit-pty` |
| signature key | the `ssh-ca` public key blob |

The phone signs the bytes up to and including the signature key with the `ssh-ca` key
(ECDSA P-256, SHA-256), and appends `string signature blob`.

The card shows the durations as buttons, the key fingerprint to certify, the principal, and
the caller (VM says). The shortest time is selected by default.

### The host

- One `authorized_keys` line for the target user on the server:
  `cert-authority,principals="se-sign-build-vm",from="<relay machine IP>",no-agent-forwarding,no-port-forwarding,no-X11-forwarding <ssh-ca key> iphone-se-sign-ca`.
- sshd checks the time only at login, so an open connection outlives `valid_before`. The
  server's session cap (`contrib/host/se-sign-session-cap`) ends each connection at its certificate's `until=` time. It
  reads that time from sshd's `Accepted publickey` log line for the connection's client port,
  and trusts it only when the line's CA fingerprint is the pinned `ssh-ca` key. Connections
  without such a line keep the 4h05m cap. No connection outlives 8h05m.

### The client

`se-sign cert -key <name> -in <key.pub> -out <cert.pub>` asks the relay over
`$SSH_AUTH_SOCK` and writes the certificate. With a comma list (`-key yk-ca,ssh-ca`) it
sends `cert-any@se-sign.evanmroche.com`: every device that holds a candidate gets the request,
and the first approval wins. An older relay without `cert-any` gets a pick and a request to the
picked key. The unlock helper (`contrib/vm/se-sign-unlock`) makes an ephemeral Ed25519 key in
the user's runtime directory, gets a certificate for it, opens the master with it, and deletes
the private key once the master is up. The master's timer ends at `valid_before`.

Git signing does not use certificates. `git` verifies with the commit's own timestamp, which
the signer controls, so a certificate window would not limit when a signature was made.

## Several signer devices (`2026-12-16`)

A relay can pair more than one signer device: the iPhone, and the owner's Mac with its
YubiKey (`se-sign-desk`). Each device holds its own named keys. A request goes only to the
device that holds the requested key.

### Pairing

- `POST /v1/pair` adds a device. The body is unchanged. A device that pairs again replaces its
  old entry: the relay removes every device with the same `device` name, the same transport key,
  or any key blob in common, then adds the new one.
- Key names must be unique across devices, and so must key blobs. A pairing that reuses a name
  or a blob held by another device (one that is not being replaced) is refused with `409`.
- At most 4 devices. A fifth is refused with `409`.
- `se-sign devices` lists the paired devices (name, transport key fingerprint, key names, push
  or not). `se-sign unpair` with no argument removes every device. `se-sign unpair <device>`
  removes that one.

### Requests

- `REQUEST_IDENTITIES` lists every key of every device, sorted by name.
- A sign or certificate request belongs to the device that holds its key. The push goes to that
  device only.
- The phone authentication headers name no device: the relay finds the device by the transport
  key that verifies the signature. `GET /v1/requests` returns only that device's pending
  requests. `GET /v1/requests/{id}` and `answer` on another device's request answer `404`.
- The Request object gains `"device": "<device name>"`.

### The desk signer (`se-sign-desk`, macOS)

- A Swift command-line program in `app/` (target `se-sign-desk`, built on `SESignCore`). It runs
  as a LaunchAgent in the owner's session.
- Its transport key is a CryptoKit `SecureEnclave.P256` key on the Mac, stored as its
  `dataRepresentation` in `~/Library/Application Support/SE Sign Desk/`. It needs no Face ID:
  like the phone's transport key, it only signs API calls.
- It signs with two kinds of keys, and pairs whichever are present:
  - **YubiKey**, through the owner's ssh-agent (`SSH_AUTH_SOCK`, the PKCS#11 agent): `yk-git`
    is PIV 9c, `yk-login` is PIV 9a, and `yk-ca` (an SSH certificate authority, like the
    phone's `ssh-ca`) is PIV 9d. Each signature needs a touch. A request for a YubiKey
    key that is not in the agent is refused at once, with the reason.
  - **The Mac's own Secure Enclave**: `mac-git` and `mac-login`, P-256 keys made by the desk
    with `.privateKeyUsage` and `.biometryCurrentSet` (Touch ID, current enrolment), or
    `.userPresence` on a Mac without Touch ID, and `WhenUnlockedThisDeviceOnly`. Each is kept as
    its encrypted `dataRepresentation`, which only this Mac's Secure Enclave can load. They
    cannot be made or used while the screen is locked.
- It polls each paired relay every 2 seconds (the Mac has no push). For each new request it runs
  the same checks as the phone (`Checks`, with `yk-git` checked like `git`, `yk-login` like
  `login`, and `yk-ca` like `ssh-ca`), then shows a dialog with the checked rows and **Approve** / **Deny**. A refused request
  shows the reason, and the dialog offers only **Deny**.
- Approve asks the ssh-agent to sign `data` with the key, then posts the signature. For `yk-ca`
  the desk builds the certificate exactly as the phone does (table above), for the time picked
  on the card, and the ssh-agent signs its bytes with the 9d key. The card offers **One time**
  first: a certificate that ends 2 minutes after it is made, with ` once` at the end of its
  key ID. It only lets the login start. The unlock helper closes that master 60 seconds after
  its last session ends, and at `ONCE_MAX` (4h05m) at most. The session cap gives its
  connection `MAX_AGE`, like a connection without a certificate. The relay
  verifies it as for the phone.

## Picking the signer by presence (`2026-12-16`)

A git signature can go to whichever device the owner is at: the YubiKey at the desk when the
owner is at the Mac, the phone otherwise. The Mac's own Secure Enclave keys stay available but are
never picked by default.

### Presence

- The desk reports presence to each paired relay with `POST /v1/presence`, body
  `{"active": true|false, "keys": ["yk-git", ...]}`, signed like every phone call. It sends it
  when the value changes, and at least every 10 seconds.
- `active` is true when the Mac's screen is unlocked and the keyboard or mouse was used in the
  last 120 seconds. `keys` lists the device's keys that can sign right now: the YubiKey keys
  only while the YubiKey is in the agent, and the Mac's keys only while the screen is unlocked.
- The relay keeps the last report per device. A report older than 20 seconds counts as inactive.
  The phone never reports, and counts as the fallback.

### The pick

- Agent extension `pick@se-sign.evanmroche.com`. Contents: `string` with candidate key names in
  order, comma-separated (for example `yk-git,git`). The relay answers `SUCCESS` followed by
  `string key name`, `string public key blob` for the first candidate whose device is active
  and lists that key. If none is, it answers with the **last** candidate (the fallback). Unknown
  names are skipped. No valid candidate: `FAILURE`.
- The git wrapper asks for a pick when `git config se-sign.prefer` (or `$SE_SIGN_PREFER`) is
  set, then signs with the picked key in place of `user.signingkey`. With no preference, or if
  the pick fails, it signs with `user.signingkey` as before.
- `se-sign-git-setup` sets `se-sign.prefer` to `yk-git,git` when the relay lists both keys.
- Every key a pick can return must be a GitHub signing key, and an `allowed_signers` line wherever
  signatures are verified. Register `yk-git` (the YubiKey's PIV 9c key) both ways too.

## Signing with whichever device answers first (`2026-12-16`)

The pick above guesses where the owner is. A git signature can go to every device at once
instead, and the first answer decides. Any of the keys may sign, because the sshsig blob does not
name the key, and every candidate is a GitHub signing key.

### The request

- Agent extension `sign-any@se-sign.evanmroche.com`. Contents: `string` candidate key names in order,
  comma-separated (`yk-git,git`), `string data`, `uint32 flags`. `data` must be an sshsig blob
  (it starts with `SSHSIG` and uses sha512). Login data is refused: a login must use the key the
  server trusts.
- The relay asks every device that holds a candidate, at most one key per device (the first
  candidate it holds). It skips a device whose fresh presence report does not list that key, so a
  desk whose YubiKey is out is not asked.
- Each device gets its own Request, with `others` naming the other devices asked. Each one shows
  the request and checks it as usual.
- The first approval wins. The other requests end as `failed` with the result
  `approved on <device>`. A denial on any device ends them all, as `denied on <device>`. With no
  answer in time, all expire.
- The reply is `SUCCESS`, `string key name`, `string public key blob`, `string signature blob`.
  A request that was made and not approved answers `SSH_AGENT_EXTENSION_FAILURE` (28). A request
  that could not be made (bad contents, no candidate, a limit) answers `FAILURE`.
- One sign-any counts once against the rate limit and the pending limit per uid.

### Push

- If a device the owner is at right now (a fresh active presence report that lists its key) is
  among those asked, the other devices get their push after 15 seconds, and only if the request is
  still open. So the phone stays quiet while the owner approves at the Mac, and buzzes if the owner
  walks away. With no active device, every push goes at once.

### The git wrapper

- With `se-sign.prefer` set, `se-sign-git` builds the sshsig blob from the file and `-n`
  namespace, sends `sign-any`, checks the signature against the returned key, and writes the
  armored `FILE.sig` itself, as `ssh-keygen -Y sign` does. It does not run `ssh-keygen`.
- `FAILURE` (an older relay) falls back to the pick and `ssh-keygen`. `EXTENSION_FAILURE` (denied
  or expired) exits 1, so the owner is not asked a second time.

### The desk

- While a card is up, the desk checks the request every 2 seconds. When it ends on another device,
  the card closes, and the desk answers nothing.
- A request with `others` whose YubiKey is not in the agent is left alone, not denied, so it does
  not end the request on the phone.
- The card names the other devices asked.

### Unknown hosts on the desk

- For a login to a host key with no pin, the desk looks the key up in the Mac's own
  `~/.ssh/known_hosts` and `/etc/ssh/ssh_known_hosts` (plain entries only, not hashed ones) and
  shows the names as "ssh knows". ssh checked the host key against those files before it asked to
  log in.
- The card has a name field and **Trust as "…"**. The suggestion is the host in the ssh command
  line, else the first known_hosts name. Trust saves the pin in `pins.json` and checks the request
  again, so the card turns green before the owner approves.
- Return approves and Esc denies. The key still needs a YubiKey touch or Touch ID afterwards.

## Clearing banners (`2026-12-16`)

- The alert push carries `exp`, when the request expires.
- When a request ends (answered on any device, denied, or expired), the relay sends each device
  that got an alert for it a background push (`apns-push-type: background`, priority 5,
  `{"aps":{"content-available":1},"clear":"<rid>","rk":"<rk>"}`). A device that got no alert
  gets no clear push.
- The app removes the delivered banner of that request. iOS may delay or drop background pushes,
  so the app (when it comes to the front) and the service extension (on each new push) also
  remove every banner whose `exp` has passed.

## Loading the YubiKey from the desk (`2026-12-16`)

- The desk counts the YubiKey keys as available while a Yubico USB device (vendor `0x1050`) is
  plugged in, even when they are not in the ssh-agent.
- A request for a YubiKey key that is not in the agent, or a YubiKey signature that fails, shows
  the card with a PIN field. **Unlock and approve** loads the YubiKey (`ssh-add -e`, then
  `ssh-add -s <PKCS#11 library>`, the steps of [yk-load](https://github.com/evanmroche/yk-load))
  and signs. The YubiKey then wants a touch.
- The PIN goes to `ssh-add`'s askpass helper through a pipe: the desk writes it to `ssh-add`'s
  stdin, and `ssh-add` starts `se-sign-desk` as `SSH_ASKPASS` (`SSH_ASKPASS_REQUIRE=force`), which
  inherits that stdin and prints the line. The PIN is never in arguments, the environment, a
  file, or the log.
- At most 2 PIN tries per request, because a YubiKey locks its PIN after 3 wrong ones. After a
  failed try the card says so in red.
- The library is `/usr/local/lib/libykcs11.dylib` (the macOS ssh-agent refuses one under
  `/opt/homebrew`), or `$SESIGN_PKCS11`.

## Adding and deleting keys (`2026-12-17`)

The owner can add and delete single keys on the iPhone and on the desk. The device does not pair
again.

### The relay

- `POST /v1/keys` replaces the whole key set of the device that signs the call. The body is
  `{"keys": {"<name>": "<authorized_keys line>", ...}}`. The device sends every key it has, not
  only the change.
- The rules of pairing apply: 1 to 16 keys, names that match `[a-z0-9-]{1,32}`, P-256 keys only,
  and no key twice. A bad body answers `400`.
- A key name or key blob that another device holds answers `409`. Nothing changes.
- On success the relay saves `pairing.json` and answers `{"ok": true, "keys": [...]}` with the
  sorted names. `REQUEST_IDENTITIES` shows the new set at once.
- A pending request of the device fails with `key removed` when its key is gone, or when its name
  now has another public key. Requests for kept keys stay pending.
- The device keeps its presence report. The relay drops the names that are gone from it. When the new set adds a key, the relay drops the whole report, and the device sends a new one.

### Key names

The name of a key tells its kind. The checks find the kind from the name.

- iPhone: `login`, `login-<label>`, `git`, `git-<label>`, `ssh-ca`, `ssh-ca-<label>`.
- Mac Secure Enclave on the desk: `mac-login`, `mac-login-<label>`, `mac-git`, `mac-git-<label>`.
- YubiKey on the desk: only `yk-login` (PIV 9a), `yk-git` (9c), and `yk-ca` (9d).
- `transport` is never a signing key.

### On the device

- Create: the owner picks the kind and an optional label. A name that exists already is refused.
- Delete is always two steps. First a dialog says what happens: a Secure Enclave key, or a key
  deleted from the YubiKey, is gone for good, and servers that trust it stop accepting it. Then
  the owner types the key name. **Delete** stays off until the typed name matches.
- The transport key cannot be deleted. The last signing key cannot be deleted while a relay is
  paired: unpair instead.
- After each change the device sends its keys to every paired relay. A relay that fails is marked
  stale, and the device tries it again on the next refresh.
- The desk can remove a YubiKey key from SE Sign and leave it on the YubiKey. It deletes the key
  from the YubiKey only when the setting **Allow deleting keys from the YubiKey** is on. The
  setting is off by default, and turns off again after each YubiKey delete. A YubiKey delete also
  asks for the PIN.

## Offline fallback (`2026-12-19`)

A desk that pairs with a relay on the same Mac must still sign when the Mac has no internet.
The ts.net URL can fail then: Tailscale loses its peer list when it restarts offline. Some
macOS builds of Tailscale also drop calls from the Mac to its own `tailscale serve` port.

### The relay

- `local_url` in the config is the relay's loopback address, such as `http://127.0.0.1:7443`.
  It is optional. The macOS install script writes it. A relay on a Linux VM does not set it.
- The relay accepts only `http://127.0.0.1:<port>` or `http://[::1]:<port>`, with no path.
  The host and port must be the address in `listen`. Another address could belong to another
  program, which would then get the desk's calls and its one-time pairing code.
- `se-sign pair` adds `&local=<local_url>` to the pairing link.

### The desk

- The desk keeps the address as `localURL` in `relays.json`. It keeps it only when a call
  through it gets an answer that the relay key signed.
- Pairing sends the one-time code over the ts.net URL. When that URL cannot be reached, the
  desk first calls the local URL without the code. It sends the code there only when the
  answer carries the relay key's signature.
- A new pairing link without `local=` keeps the address that the desk had for that relay.
- The iPhone ignores `local=`. An invalid `local=` does not stop the iPhone from pairing.
- `se-sign-desk local <relay> <url|off>` sets or clears the address for an existing pairing.
- Each call goes to the ts.net URL first, with an 8 second timeout. On a network error the desk
  sends the same call again to the local URL, with a new time and nonce.
- Only a network error starts the fallback. A signed answer, an error included, is the
  relay's real answer. An answer without a valid signature stays an error.
- After the ts.net URL fails, the desk tries the local URL first for 30 seconds. Each new
  failure doubles that time, up to 5 minutes. A ts.net answer resets it.
- An answer can reach the relay through ts.net and lose its reply. The retry then gets a 409.
  When the request is in the state that the answer asked for, the desk counts it as done.
- A relay that no route reaches is skipped for 5 seconds, doubled up to 15 seconds. So a
  remote relay that is down does not hold up the poll of the local one. Only a network error
  starts the skip.
- The window and the menu show "Connected (local)" when the last answer came through the
  local URL.

### Security

- The relay signs every response, and the desk signs every request. Neither signature covers
  the host name. So the local URL is as authenticated as the ts.net URL.
- Tailscale Serve already forwards to the same port over plain HTTP. Any process on the Mac
  can reach that port today.
- Another program that takes the port when the relay is down cannot forge an answer. It can
  only deny service. It also gets requests that the desk signed, which it can only send on
  to the relay unchanged.
- The iPhone never stores the local URL. `PairingLink.relay` leaves it out, and only the desk
  turns on the fallback.
