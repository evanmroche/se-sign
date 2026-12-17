# SE Sign: the iOS app

The app holds the Secure Enclave keys, pairs with relays, and shows each request in the
long-press view of its notification. The contract with the relay is `../docs/design.md`.

## Layout

| Path | What |
|------|------|
| `SESignCore/` | Swift package: wire parsing, the checks, keys, the relay client, the card. Used by all three targets. |
| `SESignCore/Sources/SESignCore/Methods/` | One `RequestCheck` per method (`login`, `git`). See "Adding a method" in the design. |
| `App/` | The app: waiting requests, relays, keys, trusted hosts, history. |
| `Service/` | Notification service extension: fetches and checks the request, writes the banner. |
| `Content/` | Notification content extension: the card, Approve with Face ID, Deny. |

## Build and install (on the Mac)

Each developer's settings live in one file, `~/.config/se-sign/build.env` (or the file in
`$SESIGN_BUILD_ENV`). It holds plain `KEY=value` lines:

| Key | Required | Default | What |
|-----|----------|---------|------|
| `SESIGN_TEAM_ID` | yes | | Your Apple Developer team ID |
| `SESIGN_BUNDLE_ID` | yes | | The app's bundle ID. The extensions add `.service` and `.content`. The relay's APNs topic is this ID. |
| `SESIGN_APP_GROUP` | no | `group.<SESIGN_BUNDLE_ID>` | The App Group of the app and its extensions |
| `SESIGN_KEY_PREFIX` | no | `<SESIGN_BUNDLE_ID>` | The first part of the Secure Enclave key tags (`<prefix>.login`, `.git`, `.ssh-ca`, `.transport`). Do not change it after you make keys on a phone. |
| `SESIGN_URL_SCHEME` | no | `sesign` | The scheme that opens pairing links. The relay writes `sesign://` links. |
| `SESIGN_DEVICE` | no | | Your iPhone's UDID, for `install` (`xcrun devicectl list devices`) |

```bash
mkdir -p ~/.config/se-sign
cp app/build.env.example ~/.config/se-sign/build.env   # then put in your own values
./install.sh --phone    # from the repo root: checks the tools, builds, and installs on SESIGN_DEVICE
```

`./install.sh --phone` runs `app/build.sh install`. For other builds, call `build.sh` directly:

```bash
app/build.sh            # signed build for a generic iOS device
app/build.sh sim        # unsigned simulator build (CI; uses build.env.example with no dotfile)
```

`build.sh` needs XcodeGen (`brew install xcodegen`). It exports the values, runs
`xcodegen generate`, and builds with `-allowProvisioningUpdates`. Extra arguments go to
`xcodebuild`, for example `app/build.sh build -configuration Release`. The first signed build
registers the App Group and the bundle IDs with your team. Debug builds use the development
APNs server. Release builds (TestFlight) use production.

## Tests

```bash
cd app/SESignCore
swift test
```

The end-to-end test runs against the real relay when both binaries are built:

```bash
(cd ../../relay && go build -o /tmp/se-sign ./cmd/se-sign && go build -o /tmp/se-sign-git ./cmd/se-sign-git)
SESIGN_RELAY_BIN=/tmp/se-sign SESIGN_GIT_BIN=/tmp/se-sign-git swift test --filter RelayIntegrationTests
```

It pairs with software keys, signs a commit with `ssh-keygen -Y sign` through `se-sign-git`,
approves it, and verifies the result with `ssh-keygen -Y verify`.

## SE Sign Desk (macOS, the YubiKey as a second signer)

`se-sign-desk` makes the Mac a second signer device (design: "Several signer devices"). It
pairs with a relay like the phone does, fetches requests for its own keys, runs the same checks
(`SESignCore`), shows a window like the iPhone card with what is to be signed, and on **Approve** signs with the
YubiKey through the owner's ssh-agent, or with the Mac's own Secure Enclave keys. A YubiKey
signature needs a touch.

| Key | Where it lives | Approve with | Checked like |
|-----|----------------|--------------|--------------|
| `yk-git` | YubiKey PIV 9c ("Digital Signature"), through the ssh-agent | a touch | `git` |
| `yk-login` | YubiKey PIV 9a ("PIV Authentication"), through the ssh-agent | a touch | `login` |
| `yk-ca` | YubiKey PIV 9d ("Key Management"), through the ssh-agent | a touch | `ssh-ca` |
| `mac-git` | The Mac's Secure Enclave | Touch ID | `git` |
| `mac-login` | The Mac's Secure Enclave | Touch ID | `login` |

- `pair` registers the YubiKey keys in the agent (if it is plugged in) and the Mac's own keys
  (made once). `--no-yubikey` and `--no-enclave` leave either out.
- No private key can leave either device. The desk's transport key is a Secure Enclave key too.
- A YubiKey request while the YubiKey is out is refused at once, with the reason.
- Mac Secure Enclave keys work only while the Mac is unlocked.
- It polls every paired relay every 2 seconds (the Mac has no push).
- A `yk-ca` request shows a time picker: **One time** (selected first), 15 min, 1 h, 4 h, 8 h.
  The desk builds the same certificate as the phone, and the YubiKey signs it.
- A refused request shows the reason, and the desk answers Deny. A window that times out is a
  Deny, and so are Esc and the close button.

### Add and delete keys

The window's **Keys** section adds and deletes single keys. Every change goes to every paired
relay at once (`POST /v1/keys`), so you do not pair again.

- **New Mac key…**: choose SSH login or Git signing, and type an optional label. The name is
  `mac-login`, `mac-git`, or with a label, for example `mac-git-oss`. A name that exists is
  refused.
- **Delete…** (a Mac key): the Secure Enclave key is destroyed. This cannot be undone.
- **Remove from SE Sign…** (a YubiKey key): SE Sign stops using the key. The key stays on the
  YubiKey, and **Add** brings it back.
- **Add** (a YubiKey slot): registers a key that the ssh-agent shows for 9a, 9c, or 9d, when
  SE Sign does not have it.
- **Create on YubiKey…** (a YubiKey slot): makes a P-256 key (PIN once, touch always) and a
  self-signed certificate in the slot. It works only on an empty slot. When the slot has a key
  or a certificate, or the check fails, the desk refuses. Touch the YubiKey when it blinks.
- **Delete from YubiKey…**: shows only when the setting **Allow deleting keys from the
  YubiKey** is on. The setting is off by default. It turns itself off after each delete, also
  after a failed or canceled one, when the window closes, and when the desk starts. A YubiKey
  before firmware 5.7 cannot delete a key: the desk deletes the certificate, and the key stays
  in the slot, hidden from the ssh-agent.
- Before a delete from the YubiKey, the desk checks which key it deletes:
  - Exactly one YubiKey must be plugged in, and ykman must read its serial number. With two
    YubiKeys, or none with a serial, the desk refuses.
  - The slot must hold the key that SE Sign holds under that name (the same public key as in
    `keys.json`). For another key, for example on a backup YubiKey, the desk refuses. It never
    deletes a slot that SE Sign does not hold.
  - The dialog (and the command line) shows the serial and the key fingerprint
    (`SHA256:...`). Every ykman call goes to that YubiKey only (`ykman --device SERIAL`).
- A delete from or create on the YubiKey uses one PIN try at most. The desk checks the PIN
  once, before any ykman write: it loads the YubiKey into the ssh-agent with the PIN. After a
  wrong PIN it stops and does not use the PIN again.
- The PIN check unloads the YubiKey from the ssh-agent first. After a failed check, the agent
  shows no YubiKey keys. To load them again, run `yk-load`, or
  `ssh-add -s /usr/local/lib/libykcs11.dylib`.
- A YubiKey with no keys at all cannot load into the agent, so the desk cannot check the PIN
  and refuses to create. Make its first key by hand with ykman, then make the others in the
  window. For example, for `yk-git` (slot 9c; use 9a for `yk-login`, 9d for `yk-ca`):

  ```bash
  ykman piv keys generate --algorithm ECCP256 --pin-policy ONCE --touch-policy ALWAYS 9c yk.pem
  ykman piv certificates generate --subject "CN=SE Sign yk-git" 9c yk.pem
  yk-load
  ```

  Then use **Add** for the slot.

Each delete or remove has two steps. First a dialog says what happens. Then you type the key
name. The button stays off until the name matches exactly. Create on and delete from the
YubiKey then ask for the YubiKey PIN. The YubiKey locks after 3 wrong PINs.

- The desk refuses to delete the last key while a relay is paired. Unpair instead.
- A new Mac key never writes over a key file (`enclave-<name>.key`) that is already there.
- The window and the command line lock `store.lock` in the desk folder around each change
  to `keys.json`, `relays.json`, and `pins.json`, so neither loses the other's change. When
  one of these files exists but cannot be read, the desk refuses to write it.
- When a relay does not take a change, the desk marks it in `relays.json` and sends the keys
  again every 30 seconds. `se-sign-desk list` shows "key changes not sent yet" for it.
- The YubiKey actions need `ykman` (`brew install ykman`). The desk looks for
  `$SESIGN_YKMAN`, then `/opt/homebrew/bin/ykman`, then `/usr/local/bin/ykman`. It runs only
  `list --serials`, and `--device SERIAL` with `piv keys info|generate|delete`,
  `piv keys export SLOT -`, and `piv certificates export|generate|delete`, only on 9a, 9c,
  and 9d. Each command must have its exact arguments: the fixed flags and values, the slot,
  and the fixed file or `-`. Any other argument is refused, for example another slot, `-P`,
  or `-m`. It never runs `piv reset`.
- The PIN goes to ykman on stdin, never in the arguments. The management key must be the
  default one or PIN-protected. For a custom management key, the desk refuses: use `ykman`
  yourself.
- `pair` keeps the keys you added, and sends the same key set to the other relays. It reads
  `keys.json` again when it saves, so a key that the window deletes during a pairing stays
  deleted. When a pairing fails, `pair` deletes the Mac key files it made in that run, so a
  retry makes them again. It never deletes a key file that was there before.
- The desk never sends a `keys.json` that cannot be read or holds no keys. The relay then
  stays marked, and gets the keys after you fix the file.

The same from the command line (the PIN comes from the terminal or stdin, never an argument):

```bash
se-sign-desk key new git oss                         # mac-git-oss
se-sign-desk key delete mac-git-oss --confirm mac-git-oss
se-sign-desk key add yk-ca                           # the agent shows 9d, SE Sign does not
se-sign-desk key remove yk-git --confirm yk-git      # stays on the YubiKey
se-sign-desk key create yk-ca                        # empty slot 9d only, asks for the PIN
se-sign-desk key delete yk-ca --confirm yk-ca --from-yubikey --allow-yubikey-delete   # shows the serial and fingerprint, then asks for the PIN
se-sign-desk key sync                                # send the key set to every relay again
```

### The menu bar app

`./install.sh --mac` installs the desk as `~/Applications/SE Sign Desk.app`, and the LaunchAgent runs
it at login. It never shows in the Dock. It lives in the menu bar, like Tailscale's app.

- **Menu**: the status ("SE Sign: Watching 2 relays", with a green dot), this device, the
  **Relays** (each with a dot and its URL), the **Keys** (click one to copy its fingerprint; **Manage keys…** opens the window),
  the YubiKey (plugged in or not), the **Recent requests**, then **Open SE Sign Desk…**,
  **Settings…**, the toggles, **Check for updates…**, and **Quit SE Sign Desk**.
- **Window**: the device and its status, then the relays, the keys, the recent requests, and
  the settings. Closing it does not quit the desk.
- **Show details**: off, the window and the approval card show names and status only. On,
  they also show URLs, fingerprints, key sources, the full log lines, every row of a request,
  and the commit message. The approval card has the same toggle. A row that warns always shows.
- **Show in menu bar**: off removes the icon. The desk keeps running. To see the window, open
  SE Sign Desk again (Finder, Spotlight, or `open -a "SE Sign Desk"`).
- **Quit** stops the desk until the next login. Opening the app starts it again. After a crash,
  launchd starts it again.
- One desk runs at a time. A second copy shows the running desk's window and ends. If the
  LaunchAgent's copy finds another desk, it waits, and launchd tries again every 10 seconds.
- `app/desk/install.sh --remove` stops the desk and removes the LaunchAgent, the app, and the
  command. The pairing files stay. Add `--dry-run` to print the steps only.

### Updates

The desk updates from its source. There are no release downloads.

- **Install updates automatically** is off by default. Turn it on in Settings or in the menu.
- When it is on, the desk checks 60 seconds after it starts, then every 6 hours.
  **Check for updates** works with the setting on or off. It offers **Install and restart**
  when a newer commit passes the checks.
- Updates need an install with `./install.sh`. The install writes
  `~/.config/se-sign/desk/source.json` with the clone, the branch, and the installed commit. It
  also copies `allowed_signers` of that commit (HEAD, not the working tree) to
  `~/.config/se-sign/desk/allowed_signers`. This copy is the pinned file. Then it restarts the
  desk, so the desk reads both files.
- When a pinned file already exists, the install replaces it only when the pinned file verifies
  the signature of HEAD. Else the pinned file stays, and the install shows a warning. To pin the
  `allowed_signers` of a HEAD that you trust, run `./install.sh --mac --repin`.
- A check runs `git fetch` in the clone. The desk installs the newest commit of the branch only
  when all of these checks pass:
  - The newest commit follows the installed commit (a fast-forward). When someone rewrote the
    branch, the desk refuses the update.
  - A key in the pinned `allowed_signers` signed the newest commit with SSH. The desk never uses
    the `allowed_signers` file in the clone for this check.
- The desk builds the commit from a clean extract (`git archive`), not from your working tree.
  Then it checks the bundle ID `se-sign.desk` and the commit in the new Info.plist, swaps the
  app, writes the new commit to `source.json`, and restarts the LaunchAgent. When it cannot
  write `source.json`, it swaps the old app back.
- After the swap, the pinned file becomes the `allowed_signers` of the new commit, but only when
  the new file also verifies that commit. Else the old pinned file stays.
- The desk waits until no approval card is open before the swap. It keeps a finished build for
  the next try. When a step fails, the
  installed app stays as it was, and Settings shows the error. The desk keeps the replaced app
  at `.se-sign-desk-previous.app` until the new app reaches a relay.
- Automatic rollback: the new app can crash 3 times in a row before it reaches a relay, with
  less than 5 minutes between launches. Then the next launch rolls back. The desk swaps the
  previous app back, restores its commit in `source.json`, and restarts.
- The desk keeps the commit that rolled back in `failed-commit`. A check skips that commit, and
  Settings shows "Skipped <commit>: it crashed at launch". The desk deletes the file when a
  different commit installs and reaches a relay. `./install.sh --mac` deletes it too.
- When the commit of the installed app and the commit in `source.json` differ, Settings shows
  "Installed app and source.json disagree". The desk then checks updates against the commit of
  the installed app.
- Settings shows the installed commit. When the iPhone app files changed after the last phone
  build, Settings shows "iPhone app: rebuild with ./install.sh --phone".
- The log `~/Library/Logs/se-sign-desk.log` has one `update:` line for each step.

To add a signing key, add its line to `allowed_signers` at the repo root. Commit the change,
and sign the commit with a key that is already in the file. After the next update, the desk
trusts the new key.

To revoke a key, delete its line. Do not use `valid-before`: the signer chooses the commit date.

The signature does not bind a commit to `main`. Whoever controls the remote can offer any newer
commit that the owner signed, for example one from another branch. They can also hold updates
back. Keep `main` protected. If that matters to you, keep the setting off.

The desk checks only the newest commit of `main`. That commit must carry your signature when it
reaches `main`:

- Sign each commit when you make it. A machine without `se-sign-git-setup` makes unsigned
  commits. Check with `git log -1 --format=%G?`: `N` means no signature.
- Do not use the merge buttons in the GitHub web page. **Rebase and merge** makes new commits
  without your signature. **Merge** and **Squash and merge** make a commit that GitHub signs.
  The desk does not trust the GitHub key, so it refuses the update.
- Land a pull request from your Mac. Run `git merge --ff-only <branch>` or `git merge -S <branch>`
  on `main`, then `git push origin main`. GitHub then marks the pull request as merged.

To use the YubiKey as an SSH certificate authority (`yk-ca`), use **Create on YubiKey…** for
`yk-ca` in the window, or `se-sign-desk key create yk-ca`. Or make the key by hand. This
replaces any key that is already in 9d, so check `ykman piv info` first:

```bash
ykman piv keys generate --algorithm ECCP256 --pin-policy ONCE --touch-policy ALWAYS 9d yk-ca.pem
ykman piv certificates generate --subject "CN=SE Sign CA" 9d yk-ca.pem   # PKCS#11 lists only slots with a certificate
yk-load                                                                    # load the YubiKey into the agent again
ssh-keygen -i -m PKCS8 -f yk-ca.pem                                        # the line for the server's cert-authority entry
```

Then pair again, and on the server add a second `cert-authority` line with that key, and its
fingerprint as a second line of `/etc/se-sign/ca.fp`. On the relay host,
`SE_SIGN_CA_KEY=yk-ca se-sign-unlock` (or `CA_KEY=yk-ca` in the unlock config) asks the Mac.

Install, pair, and use:

```bash
./install.sh --mac                          # from the repo root: build, install the app and ~/.local/bin/se-sign-desk, start the LaunchAgent se-sign.desk
# on the relay host: sudo se-sign pair   (copy the link)
~/.local/bin/se-sign-desk pair '<link>'     # registers yk-git, yk-login, and yk-ca as device mac-desk
~/.local/bin/se-sign-desk list
~/.local/bin/se-sign-desk try          # opens the approval window with a sample, signs nothing
~/.local/bin/se-sign-desk show         # shows the window of the running desk
# on the relay host, to sign a commit with the YubiKey instead of the phone:
git config user.signingkey "key::$(SSH_AUTH_SOCK=/run/se-sign/agent.sock ssh-add -L | grep ' yubikey-yk-git$')"
```

The desk keeps its state (paired relays, keys, host pins, the transport key, the device name,
the icons) in
`~/.config/se-sign/desk`, mode `0700`. On its first run it moves the state of an older install
from `~/Library/Application Support/SE Sign Desk` there. `$SESIGN_DESK_HOME` sets another folder (tests use it).

The YubiKey must be loaded in the agent (`ssh-add -s <PKCS#11 library>`, for example the one
from `yubico-piv-tool`). Tests: `DeskTests` runs against a real
`ssh-agent` with a software key, and against the real relay with `SESIGN_RELAY_BIN` and
`SESIGN_GIT_BIN` set.
