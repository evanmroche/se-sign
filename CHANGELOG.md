# Changelog

The newest changes are at the top. A release is a signed commit on `main` with the subject
`Agent Sign release: <version>`. `agent-sign version` prints the version and the commit. Only the newest
release gets fixes.

## Next release

**The first release with a version number.** Install every part new, and pair each device. This release
does not work with parts from the commit `eb6cf25` or earlier. The steps are in
[docs/operations.md](docs/operations.md#first-install). This list compares it with that commit.

### Know this first

- `timeout_seconds` in the relay's config must be from 10 to 70.
- A build needs Go 1.26.12. An older Go, from 1.21, can download it.
- The Mac offers the same times for SSH access as the iPhone: 15 minutes, 1 hour, 4 hours, and 8 hours.
  `ONCE_MAX` has no effect now. Remove it from `session-cap.conf` and `unlock.conf`.

### Security

- **Device calls:** the signature of each call names the relay and the version of the app.
- **Pairing:** the relay's answer names the exact call that it took, so the device finds a proxy that
  changes the keys. A device replaces an old one only with the same transport key or a shared key. The
  desk refuses a relay name that another paired relay has.
- **Push:** Apple sees a fixed text and a sealed blob, not the relay's name or the request ID.
- **Key comments:** the relay refuses a comment with shell characters, and a comment that names another
  key of the phone.
- **Relay answers:** the relay signs only answers for paths that it knows. The apps check the form
  of an answer, not only its status, and follow no redirect.
- **Expiry:** the relay refuses an answer after the request's end time, also after the machine slept.
- **Agent socket:** after a refused host binding, a connection gets no signature. The relay has
  limits on the size of host keys and bindings.
- **SSH card:** it warns about a login that does not name the host, and about a user name with extra
  text. It also warns about a host name that is already trusted with another key.
- **Git card:** stricter rules for commits and tags. The card warns about extra headers, long
  subjects, and hidden characters, and shows the full object ID of a tag.
- **Session cap:** it finds logins on dual-stack listeners and after a slow login. It gives 15 minutes to
  a certificate with a key ID that it cannot read. It reports a problem instead of a silent fallback.
- **Desk:** a Mac key needs Touch ID, unless you add `--allow-password`. The desk stops after 2
  failed PIN tries in a row, over all requests. It respects `@revoked` in `known_hosts`.
- **Updaters:** a release needs the release subject and a key that no later commit revoked. The
  relay's updater fetches, builds, and installs with separate users, and refuses a source URL that holds
  a secret. The desk checks and starts a new app before it installs it.
- **git wrapper:** it sends only the one file to sign. It sends no remote address in which it cannot
  find the credentials.

### Added

- **One update for every part:** `agent-sign-desk update [now | retry <part>]`. The desk tracks the
  versions of the relays, itself, and the iPhone app, and updates them in order.
- **TestFlight:** `agent-sign-desk phone [channel | key | upload]`, and `app/build.sh archive`,
  `archive-check`, `check`, and `upload`.
- `GET /v1/status` and `POST /v1/update`: a paired device can see the versions, and ask a relay to check
  for an update.
- `agent-sign health` finds problems and exits 1. `agent-sign status` and `agent-sign devices` show
  versions, and `devices` shows the last push error.
- `apns.sandbox` in the relay's config: a second APNs key for builds from Xcode.
- `DELETE /v1/device`: `agent-sign-desk forget` also removes the Mac from the relay.
- Host certificates work for SSH logins.
- `install.sh --rollback` and `--uninstall [--purge]` for the Linux relay, and
  `agent-sign-update rollback`.
- `contrib/host/60-agent-sign.conf`: sshd settings for a normal target user.
- An ntfy message when push to a device fails 3 times, and when one user makes too many requests.
- Certificate cards show the **Certified key** and the **Principal** in the details.
- [docs/operations.md](docs/operations.md), [CONTRIBUTING.md](CONTRIBUTING.md), and this file.

### Changed

- **iPhone app:** it is for the iPhone only. Builds from Xcode, Debug and Release, use Apple's sandbox for
  push. Only TestFlight and App Store builds use production.
- **Push:** the relay tries a failed push again, renews a JWT that Apple refuses, and drops a dead
  push token. The app then sends its address again.
- **Requests:** a request ends when the program that asked goes away. A relay that stops ends its
  requests with a clear reason.
- **Updates and requests:** an update waits for open requests and never fails one.
- **Relay start:** the relay does not start when `relay.key` is missing but devices are paired. A
  second relay on the same folder does not start. `serve` does not run as root on a folder of
  another user.
- **Names and URLs:** `agent-sign pair` refuses a name or URL that the app would refuse.
- **Desk cards:** a card with no answer no longer denies the request. A slow relay does not hold up
  the others. A failed signature brings the card back.
- **Clocks:** the relay says so when the clocks of a device and the relay differ too much.
- **Install scripts:** they wait for pending requests, check that the new relay answers, and put the
  old files back when it does not.
- **`agent-sign-git-setup --undo`** puts back the old git settings. The script tells apart no access, no
  relay, and no key.
- **`agent-sign-unlock`** checks its folder before it asks the phone, and runs one at a time for each
  host.

### Fixed

- `agent-sign-mac off` puts back the `SSH_AUTH_SOCK` from before `on`.
- The iPhone keeps the old key when it cannot make the new one.
