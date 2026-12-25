# Security

## Reporting a problem

Use GitHub's private vulnerability reporting on this repository ("Security", "Report a
vulnerability"). Do not open a public issue for a security problem.

## Supported versions

Only the newest release gets fixes. Update the relays, the desk, and the phone when a new one comes out.
[CHANGELOG.md](CHANGELOG.md) lists the changes, and [docs/operations.md](docs/operations.md#update) has
the steps.

## What Agent Sign protects

- **The private keys.** They are made in the iPhone's Secure Enclave (or the Mac's, or a
  YubiKey) and cannot be exported, backed up, or synced. The phone's signing keys need Face ID
  for every signature and work only with the Face ID enrolment they were made with. iOS deletes them
  when the owner removes the device passcode.
- **What you approve.** The phone shows only what it checked itself. For an SSH login it verifies
  the server's `session-bind` signature and the login request. For a git signature it hashes the
  payload and compares the hash with the one it is asked to sign. Text the server could make up (the
  agent, the command, the folder, the repo's remote) stands apart, under **Reported details**.
- **Who asks.** The row **From** has the account and the relay. The relay reads the account from the kernel, and
  the device checks the relay's signature. So the program that asks cannot change it.
- **The link between phone and relay.** The phone pins the relay's Ed25519 key at pairing and drops
  any response the relay did not sign. A Secure Enclave transport key signs every phone call: the
  relay's ID, the method, the path, a time, a nonce, the app's version, and a hash of the body. So a
  call works once, at one relay, for about 2 minutes.
- **The pairing.** The relay's signed answer names the exact call that it took. So a proxy that swaps
  the keys on the way does not get past the device. The relay can still hold the wrong keys then, until
  you run `agent-sign unpair`.
- **Your notifications.** Apple sees a fixed text, the time, the push address, and the app's bundle ID.
  It does not see the relay's name or the request ID, once the app has given the relay a notification
  key. The app does that when you turn on banners for the relay. Before that, the relay has no push address.
- **Time limits.** The SSH server refuses new logins with a certificate after the time that you
  picked. With the session cap from `contrib/`, it also ends open sessions then. This holds for a
  target user with no root rights. See below for root.
- **Updates.** The relay and the desk install only a release that a key in their own pinned list
  signed. The list changes only through such a release, or by your hand. A paired device, or a relay
  that somebody took over, can only ask the updater for a check. It cannot name a release, turn updates
  on, or clear the tries of a failed release. The versions that parts report are for display and
  planning only.

## What it does not protect

- **One approval is a real grant.** An approved SSH login runs whatever the client asks for. An
  approved certificate allows new logins until it ends. Approve only what you started or expected.
- **The command of a login is only reported.** The signature covers the login and the host, not the command. The
  card reads the ssh command line and warns about tunnels and shared connections in it. A hostile program can
  show another command line than the one it uses.
- **Root on the server ends the time limit.** A session with root rights, or full sudo, can stop the
  session cap or give itself lasting access. Use a target user with fewer rights where you can.
  After a root window, check `authorized_keys`, cron, and systemd units.
- **The session cap has limits.** sshd checks a certificate only at login, so an open session can outlive
  it. The cap runs every minute, so a connection can live until its next run. The cap ends the SSH
  connection. A command that runs without a terminal can go on.
- **A git card shows which files change, not what changes in them.** The device checks the list of files
  against the hash that it signs. For a merge, the list compares with the first parent only. Before you approve a
  commit that changes something sensitive (an access policy, for example), read the diff on a trusted screen.
- **The file list is as strong as the commit ID.** Most repos use SHA-1. Somebody who pays for a collision can
  make two trees with one ID. [docs/design.md](docs/design.md#the-files-that-a-commit-changes) has the details.
- **A release subject is special.** Approve a commit that starts with `Agent Sign release: ` only when
  you mean to release Agent Sign. The card has a switch for it, because your updaters install it. The
  remote is not trusted: whoever controls it can hold updates back, or offer any newer release that you
  signed.
- **The name of a trusted host is yours.** To trust a host key, you type its name in the app or on the
  Mac. The name in the ssh command is only a claim of the relay's machine. The Mac fills in a name only
  from its own `known_hosts`. Compare the fingerprint first.
- **A host certificate counts as its key only.** Agent Sign checks the key in it. It does not check who
  signed the certificate, its names, or its dates.
- **Some logins do not name the host in the signature.** This is so for servers without
  `publickey-hostbound` (OpenSSH before 8.9, GitLab.com, Bitbucket). The details of the card have a
  **Host check** row. The card warns when earlier logins to the same host key did name it.
- **The YubiKey keys sign both kinds.** `yk-git` and `yk-login` can each sign a login or a commit.
  The card shows which one it is. Authorize each key only where you want it. The keys of the iPhone
  and the Mac's Secure Enclave sign one kind only.
- **The server is trusted to ask, not to decide.** Root on the relay's machine can ask for
  signatures, read the relay's state and each request, and deny service. It cannot sign without your
  approval.
- **The build on a Linux server.** With automatic updates, a user with no rights builds the relay
  there. Root later runs that program, for example with `sudo agent-sign pair`. So the Go toolchain on
  the server is trusted.
- **A user in the relay's group can hold back updates.** An update never fails a pending request. So
  requests without a break stop it. `agent-sign-update status` says so after a day.
- **Your Apple account is a second trust root.** Any app signed by the same team can claim the app's
  keychain group. Whoever can sign and upload as your team can replace the app on your phone, and that
  app decides what a card shows. The phone does not check the signature of the release. Do not let
  untrusted code be signed with the team that builds Agent Sign.
- **The upload key for TestFlight.** The Mac's Secure Enclave seals it, and each upload needs Touch ID.
  During an upload the open key is in a private folder for Apple's tool, and a program that runs as you
  can copy it. The checks of `app/build.sh upload` stop an accident, not such a program.
- **A local process on your Mac.** With `agent-sign-mac on`, every ssh login asks first, and so does
  every git signature when `gpg.format` is `ssh`. A program that runs as you can still talk to the
  macOS ssh-agent directly. The route gives you sight and a veto over normal use, not a wall against
  malware.
- **A Mac key that the login password can use.** You make one with **Use the login password** in the window,
  or with `--allow-password`. Anyone who knows the password can use it, for its whole life. The other Mac
  keys need Touch ID.
- **Post-quantum.** SSH and git signatures use P-256, the only type both OpenSSH and the Secure
  Enclave support today. SSH sessions themselves use OpenSSH's post-quantum key exchange.

## What the owner must do

- Keep a second way in to each server.
- Treat a backup of `relay.key` and `pairing.json` as a secret. Whoever has `pairing.json` can read and
  make the sealed notifications, but cannot approve or sign.
- After a loss, unpair the device and remove its keys from every place that trusts them.
- On GitHub, block force pushes to `main`, and require the CI job `check`.

[docs/operations.md](docs/operations.md) has the steps for each.

## Reviews

The design had two independent security reviews before its first release (phone side and server
side). A later review of the whole repo, by AI agents, covered the relay, the apps, the updaters,
and the scripts. The fixes are in the code, and [CHANGELOG.md](CHANGELOG.md) lists the new
behaviour.
