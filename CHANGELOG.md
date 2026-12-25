# Changelog

The newest changes are at the top. A release is a signed commit on `main` with the subject
`Agent Sign release: <version>`. `agent-sign version` prints the version and the commit. Only the newest
release gets fixes.

## Next release

**The first release with a version number.** Install every part new, and pair each device. This release
does not work with parts from the commit `eb6cf25` or earlier. The steps are in
[docs/operations.md](docs/operations.md#first-install). This list compares it with that commit.

### Know this first

- After the install, open the iPhone app once. Banners work only after that.
- The Mac app now offers 15 minutes, 1 hour, 4 hours, and 8 hours for SSH access, as the iPhone does. The choice
  of 2 minutes is gone. Remove `ONCE_MAX` from `session-cap.conf` and `unlock.conf`. It has no effect now.
- A build of the relay needs Go 1.26.12. An older Go, from 1.21, can download it.
- `timeout_seconds` in the config of the relay must be from 10 to 70.

### The approval card

- **One card on both devices.** The iPhone and the Mac show the same card, with the same words.
- **Checked or reported.** The card keeps apart what your device checked and what the server only reports. The
  row **From** shows the account and the relay that ask.
- **Changed files.** For a commit, the card lists the files that change. Your device checks that list against the
  data that it signs.
- **Commit ID.** After you approve a commit, the card and the history show its ID.
- **The command.** For an SSH login, the card shows the command that will run on the server.
- **The agent.** The card names the coding agent that asks, for example Claude Code.
- **Switches for a danger.** An unknown host, a changed host key, a forwarded agent, a release commit, and SSH
  access for 4 or 8 hours each have a switch. **Approve** works only after you turned it on.
- **More warnings.** The card warns about hidden characters, a long subject, extra fields in a commit, an unusual
  user name, and a login that does not name its host. It also says when you denied a request like this one before.
- **Clear endings.** The card says how a request ended, also when another device answered it or when the relay did
  not confirm it.
- **Show details** adds fingerprints and full hashes to a card. A setting does it for every card.

### The iPhone app

- **A setup in four steps:** make the keys, connect your server, choose banners, and connect your agent. You can
  skip each step and open the setup again.
- **Install the keys** shows how to put each key on your servers and on GitHub.
- **Banners are your choice,** for each relay. Apple sees only a fixed text, not the name of the relay.
- **A demo** shows sample requests with no server. It signs nothing.
- **The first screen** says if all is well, and gives the one next step when it is not.
- **Remove** takes a relay off the iPhone, and also removes the iPhone from the relay.
- **Trusted hosts** has a page to rename and remove them.
- **Did not expect this?** shows what to do after a request that you do not know.
- The app is for the iPhone only.

### The Mac app

- **A new window** with the pages Overview, History, Relays, Keys, Trusted hosts, and Updates. The settings have
  a window of their own.
- **A setup in four steps.** It makes or adds a key only when you click.
- **A shorter menu.** It shows only what needs you. The icon shows a waiting request, a problem, or an update that
  is ready.
- **You decide each time.** A card with no answer no longer denies the request. When the YubiKey is out, the card
  asks you to plug it in, and then goes on.
- A Mac key needs Touch ID, unless you choose the login password for it.
- The desk stops after 2 failed PIN tries in a row, so the YubiKey does not lock.
- The desk refuses a host key that your `known_hosts` marks as revoked.
- One slow relay no longer holds up the others.

### Updates

- **One update for every part.** The Mac app updates the relays, itself, and the iPhone app, in that order. The page
  Updates shows the version of each part.
- **Ready in advance.** The Mac app builds its next version before you ask. One click then installs it.
- **Two switches** in the settings: check for updates by itself (on), and install updates by itself (off).
- **TestFlight.** The Mac can send the iPhone app to TestFlight, so you need no cable. Each upload asks for Touch
  ID. You can turn that off.
- An update waits for open requests and never fails one.
- When a new version does not start, the old one comes back.
- An update must be a release that you signed with a trusted key.

### SSH access for a chosen time

- The session cap finds more kinds of connections, and it reports a problem in place of a silent fallback.
- `agent-sign-unlock` checks its folder before it asks you, and runs one at a time for each host.
- `contrib/host/60-agent-sign.conf` has sshd settings for a normal user in place of `root`.

### The relay

- `agent-sign health` finds problems. `agent-sign status` and `agent-sign devices` show versions, the last push error,
  and the state of the updates.
- `install.sh --rollback` goes back to the files from before the last install. `--uninstall` removes the relay, and
  `--purge` also deletes its data. `agent-sign-update rollback` goes back after an automatic update.
- The install scripts check that the new relay answers. When it does not, they put the old files back.
- `agent-sign-git-setup --undo` puts back the old git settings.
- The relay tries a failed push again. `apns.sandbox` in the config takes a second APNs key for builds from Xcode.
- A request ends when the program that asked goes away.
- The relay sends an ntfy message when push fails 3 times in a row, or when one user makes too many requests.
- Host certificates work for SSH logins.
- The relay does not start when `relay.key` is missing but devices are paired, or when a second relay uses the same
  folder.

### Security

- Each call of a device counts for one relay only.
- A device finds out when something changes the keys during a pairing.
- The apps accept only answers that the paired relay signed, and follow no redirect.
- The relay refuses an answer that comes after the end of the request, also after the machine slept.
- A connection that sent a wrong proof of its server gets no signature.
- The updater of the relay fetches, builds, and installs with separate users.
- The git helper sends no address of a repo in which it cannot find and remove the credentials.

### Fixed

- `agent-sign-mac off` puts back the `SSH_AUTH_SOCK` from before `on`.
- The iPhone keeps the old key when it cannot make the new one.
- The apps and the relay say so when their clocks differ too much.
