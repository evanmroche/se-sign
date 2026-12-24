# Changelog

The newest changes are at the top. Agent Sign has no version numbers. A release is a commit on `main`
with a subject that starts with `Agent Sign release: `, and `agent-sign version` prints the commit. Only
the newest release gets fixes.

## Next release

**Update all parts.** This release has security fixes in the relay, the apps, the updaters, and the
scripts. Update the relays first, then the desk, then the phone. You do not have to pair again. The
steps are in [docs/operations.md](docs/operations.md#upgrade-from-the-version-before).

### Before you update

- `timeout_seconds` in the relay's config must be from 10 to 70. With another value the relay does
  not start.
- A build needs Go 1.26.12. An older Go, from 1.21, can download it. Before, the docs named Go 1.23.
- A **One time** approval gives a session of 15 minutes at most, not 4 hours. Set `ONCE_MAX=900` in
  `session-cap.conf` and `unlock.conf`, and install the new session cap.
- The updaters install only commits with the subject `Agent Sign release: ...`.

### Security

- **Device calls:** the signature of each call now names the relay (version 2). A device and a relay
  that both know version 2 stop using version 1.
- **Relay answers:** the relay signs only answers for paths that it knows. The apps check the form
  of an answer, not only its status, and follow no redirect.
- **Pairing:** a device replaces an old one only with the same transport key or a shared key. The
  same name alone gives an error. The desk refuses a relay name that another paired relay has.
- **Expiry:** the relay refuses an answer after the request's end time, also after the machine
  slept.
- **Agent socket:** after a refused host binding, a connection gets no signature. The relay has
  limits on the size of host keys and bindings.
- **SSH card:** it warns about a login that does not name the host, and about a user name with extra
  text. It also warns about a host name that is already trusted with another key. The **User**
  always shows.
- **Git card:** stricter rules for commits and tags. The card warns about extra headers, long
  subjects, and hidden characters, and shows the full object ID of a tag.
- **One time:** the session cap keeps only the first connection of a **One time** certificate, for
  `ONCE_MAX`.
- **Session cap:** it finds logins on dual-stack listeners and after a slow login. It reports a
  problem instead of a silent fallback.
- **Desk:** a Mac key needs Touch ID, unless you add `--allow-password`. The desk stops after 2
  failed PIN tries in a row, over all requests. It respects `@revoked` in `known_hosts`.
- **Updaters:** a release needs the release subject and a key that no later commit revoked. The
  relay's updater fetches, builds, and installs with separate users. The desk checks and starts a
  new app before it installs it.
- **git wrapper:** it sends only the one file to sign. It sends no remote address in which it cannot
  find the credentials.
- **Libraries:** newer Go and `golang.org/x/crypto`.

### Added

- `agent-sign health` finds problems and exits 1. `agent-sign devices` shows the last push error.
- `DELETE /v1/device`: `agent-sign-desk forget` also removes the Mac from the relay.
- Host certificates work for SSH logins.
- `install.sh --rollback` and `--uninstall [--purge]` for the Linux relay, and
  `agent-sign-update rollback`.
- The Linux bundle includes the updater. It is still off by default.
- An ntfy message when push to a device fails 3 times, and when one user makes too many requests.
- Certificate cards show the **Certified key** and the **Principal** in the details.
- [docs/operations.md](docs/operations.md), [CONTRIBUTING.md](CONTRIBUTING.md), and this file.

### Changed

- **Push:** the relay tries a failed push again, renews a token that Apple refuses, and drops a dead
  device token.
- **Requests:** a request ends when the program that asked goes away. A relay that stops ends its
  requests with a clear reason.
- **Relay start:** the relay does not start when `relay.key` is missing but devices are paired. A
  second relay on the same folder does not start. `serve` does not run as root on a folder of
  another user.
- **Names and URLs:** `agent-sign pair` refuses a name or URL that the app would refuse.
- **Presence:** the relay ignores key names that it does not know in a report.
- **Desk cards:** a card with no answer no longer denies the request. A slow relay does not hold up
  the others. A failed signature brings the card back.
- **Clocks:** the relay says so when the clocks of a device and the relay differ too much.
- **Install scripts:** they wait for pending requests, check that the new relay answers, and put the
  old files back when it does not.
- **`agent-sign-git-setup --undo`** puts back the old git settings. Before, it only removed the new
  ones. The script tells apart no access, no relay, and no key.
- **`agent-sign-unlock`** checks its folder before it asks the phone, and runs one at a time for each
  host.
- **CI:** one workflow, `ci.yml`, runs every check for each push and pull request.

### Fixed

- The quick start names `relay/deploy/build.sh`, and says how to turn on push.
- `agent-sign-mac off` puts back the `SSH_AUTH_SOCK` from before `on`.
- The iPhone keeps the old key when it cannot make the new one.

## Earlier versions

Versions up to the public commit `eb6cf25` have no entries here. See `git log`.
