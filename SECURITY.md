# Security

## Reporting a problem

Use GitHub's private vulnerability reporting on this repository ("Security", "Report a
vulnerability"). Do not open a public issue for a security problem.

## Supported versions

Only the newest release gets fixes. A release is a commit on `main` with a subject that starts with
`Agent Sign release: `. Update the relays, the desk, and the phone when a new one comes out.
[CHANGELOG.md](CHANGELOG.md) lists the changes, and
[docs/operations.md](docs/operations.md#upgrade-from-the-version-before) has the steps.

## What Agent Sign protects

- **The private keys.** They are made in the iPhone's Secure Enclave (or the Mac's, or a
  YubiKey) and cannot be exported, backed up, or synced. The phone's signing keys need Face ID
  for every signature and work only with the Face ID enrolment they were made with. iOS deletes them
  when the owner removes the device passcode.
- **What you approve.** The phone shows only what it checked itself. For an SSH login it verifies
  the server's `session-bind` signature and the login request. For a git signature it hashes the
  payload and compares the hash with the one it is asked to sign. Text the server could make up (the
  calling program, the folder, the repo's remote) is labeled as the server's claim.
- **The link between phone and relay.** The phone pins the relay's Ed25519 key at pairing and drops
  any response the relay did not sign. A Secure Enclave transport key signs every phone call: the
  relay's ID, the method, the path, a time, a nonce, and a hash of the body. So a call works once,
  at one relay, for about 2 minutes.
- **Time limits.** The SSH server refuses new logins with a certificate after the time that you
  picked. With the session cap from `contrib/`, it also ends open sessions then. This holds for a
  target user with no root rights. See below for root.
- **Updates.** The relay and the desk install only a release that a key in their own pinned list
  signed. The list changes only through such a release, or by your hand.

## What it does not protect

- **One approval is a real grant.** An approved SSH login runs whatever the client asks for. An
  approved certificate allows new logins until it ends. Approve only what you started or expected.
- **Root on the server ends the time limit.** A session with root rights, or full sudo, can stop the
  session cap or give itself lasting access. Use a target user with fewer rights where you can.
  After a root window, check `authorized_keys`, cron, and systemd units.
- **"One time" needs the session cap.** sshd has no single-use rule. The certificate itself allows
  new logins for 2 minutes. The session cap on the server keeps only the first connection, and ends
  it after 15 minutes by default. It runs every minute, so another connection can live until its
  next run. The cap ends the SSH connection. A command that runs without a terminal can go on.
- **A git card shows the commit, not the diff.** Before approving a commit that changes something
  sensitive (an access policy, for example), read the diff on a trusted screen.
- **A release subject is special.** Approve a commit that starts with `Agent Sign release: ` only when
  you mean to release Agent Sign. Your updaters install it. The remote is not trusted: whoever controls
  it can hold updates back, or offer any newer release that you signed.
- **A suggested host name is a claim.** For an unknown host, **Trust as "…"** can suggest the name
  in the ssh command that the relay's machine reports. Compare the fingerprint first.
- **A host certificate counts as its key only.** Agent Sign checks the key in it. It does not check who
  signed the certificate, its names, or its dates.
- **Some logins do not name the host in the signature.** This is so for servers without
  `publickey-hostbound` (OpenSSH before 8.9, GitLab.com, Bitbucket). The card shows a **Host check**
  warning.
- **The YubiKey keys sign both kinds.** `yk-git` and `yk-login` can each sign a login or a commit.
  The card shows which one it is. Authorize each key only where you want it. The keys of the iPhone
  and the Mac's Secure Enclave sign one kind only.
- **The server is trusted to ask, not to decide.** Root on the relay's machine can ask for
  signatures, read the relay's state and each request, and deny service. It cannot sign without your
  approval.
- **The build on a Linux server.** With automatic updates, a user with no rights builds the relay
  there. Root later runs that program, for example with `sudo agent-sign pair`. So the Go toolchain on
  the server is trusted.
- **Your Apple developer team.** Any app signed by the same team can claim the app's keychain
  group. Do not let untrusted code be signed with the team that builds Agent Sign.
- **A local process on your Mac.** With `agent-sign-mac on`, every ssh login asks first, and so does
  every git signature when `gpg.format` is `ssh`. A program that runs as you can still talk to the
  macOS ssh-agent directly. The route gives you sight and a veto over normal use, not a wall against
  malware.
- **A Mac key made with `--allow-password`.** The login password can use it, for its whole life.
  Without that option, the desk makes only keys that need Touch ID.
- **Post-quantum.** SSH and git signatures use P-256, the only type both OpenSSH and the Secure
  Enclave support today. SSH sessions themselves use OpenSSH's post-quantum key exchange.

## What the owner must do

- Keep a second way in to each server.
- Treat a backup of `relay.key` and `pairing.json` as a secret.
- After a loss, unpair the device and remove its keys from every place that trusts them.
- On GitHub, block force pushes to `main`, and require the CI job `check`.

[docs/operations.md](docs/operations.md) has the steps for each.

## Reviews

The design had two independent security reviews before its first release (phone side and server
side). A later review of the whole repo, by AI agents, covered the relay, the apps, the updaters,
and the scripts. The fixes are in the code, and [CHANGELOG.md](CHANGELOG.md) lists the new
behaviour.
