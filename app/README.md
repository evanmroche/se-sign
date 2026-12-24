# Agent Sign: the iOS app and Agent Sign Desk

The app holds the Secure Enclave keys, pairs with relays, and shows each request in the long-press
view of its notification. Agent Sign Desk does the same on a Mac, with a YubiKey or the Mac's Secure
Enclave. The contract with the relay is [../docs/design.md](../docs/design.md). Upgrades, lost
devices, and troubleshooting are in [../docs/operations.md](../docs/operations.md).

## Layout

| Path | What |
|------|------|
| `AgentSignCore/` | Swift package: wire parsing, the checks, keys, the relay client, the card, the desk's logic. Used by every target. |
| `AgentSignCore/Sources/AgentSignCore/Methods/` | One `RequestCheck` per method (`login`, `git`, `ssh-ca`). See "Adding a method" in the design. |
| `AgentSignCore/Sources/agent-sign-desk/` | Agent Sign Desk: the menu bar app, its command line, and its updater. |
| `App/` | The app: waiting requests, relays, keys, trusted hosts, history. |
| `Service/` | Notification service extension: fetches and checks the request, writes the banner. |
| `Content/` | Notification content extension: the card, Approve with Face ID, Deny. |
| `desk/` | The scripts and files that bundle and install Agent Sign Desk. |

## Build and install (on the Mac)

Each developer's settings live in one file, `~/.config/agent-sign/build.env` (or the file in
`$AGENT_SIGN_BUILD_ENV`). It holds plain `KEY=value` lines:

| Key | Required | Default | What |
|-----|----------|---------|------|
| `AGENT_SIGN_TEAM_ID` | yes | | Your Apple Developer team ID |
| `AGENT_SIGN_BUNDLE_ID` | yes | | The app's bundle ID. The extensions add `.service` and `.content`. The relay's APNs topic is this ID. |
| `AGENT_SIGN_APP_GROUP` | no | `group.<AGENT_SIGN_BUNDLE_ID>` | The App Group of the app and its extensions |
| `AGENT_SIGN_KEY_PREFIX` | no | `<AGENT_SIGN_BUNDLE_ID>` | The first part of the Secure Enclave key tags (`<prefix>.login`, `.git`, `.ssh-ca`, `.transport`). Do not change it after you make keys on a phone. |
| `AGENT_SIGN_URL_SCHEME` | no | `agentsign` | Another scheme for pairing links. The app takes links with this scheme and with `agentsign`. The relay writes `agentsign://` links. |
| `AGENT_SIGN_DEVICE` | no | | Your iPhone's UDID, for `install` (`xcrun devicectl list devices`) |

```bash
mkdir -p ~/.config/agent-sign
cp app/build.env.example ~/.config/agent-sign/build.env   # then put in your own values
./install.sh --phone    # from the repo root: checks the tools, builds, and installs on AGENT_SIGN_DEVICE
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

An app from Xcode stops when its provisioning profile ends, one year with a paid account. Install it
again before that. The keys stay on the phone.

## On the iPhone

- **Pair:** open the relay's link with the Camera, or paste it. Compare the name, the URL, and `rk`.
  The app refuses a relay whose name another paired relay has. Forget the old one first.
- **New key…** makes one more key of a kind, with a label. **Delete key…** asks for Face ID or the
  passcode, and for the key's name.
- **Replace all keys** makes new keys with the same names and destroys the old ones. Do this after a
  change of the Face ID enrolment, because the old keys then no longer sign. Then install the new
  public keys on your servers and on GitHub.
- **Send keys again** (hold a relay) sends the key set to all relays.
- **Forget** (swipe a relay) removes the relay from the phone only. Run `agent-sign unpair` on the
  relay too.

## Tests

```bash
cd app/AgentSignCore
swift test
```

This runs `AgentSignCoreTests` and `AgentSignDeskTests` (the updater). `app/desk/check.sh` runs them,
renders the desk's cards to PNG files, and builds the app for the simulator.

The end-to-end test runs against the real relay when both binaries are built:

```bash
(cd ../../relay && go build -o /tmp/agent-sign ./cmd/agent-sign && go build -o /tmp/agent-sign-git ./cmd/agent-sign-git)
AGENT_SIGN_RELAY_BIN=/tmp/agent-sign AGENT_SIGN_GIT_BIN=/tmp/agent-sign-git swift test --filter RelayIntegrationTests
```

It pairs with software keys, signs a commit with `ssh-keygen -Y sign` through `agent-sign-git`,
approves it, and verifies the result with `ssh-keygen -Y verify`.

[../CONTRIBUTING.md](../CONTRIBUTING.md) lists the checks for the whole repo.

## Agent Sign Desk (macOS, the YubiKey as a second signer)

`agent-sign-desk` makes the Mac a second signer device (design: "Several signer devices"). It pairs
with a relay like the phone does and fetches requests for its own keys. It runs the same checks
(`AgentSignCore`) and shows a window like the iPhone card. On **Approve** it signs with the YubiKey
through the macOS ssh-agent, or with the Mac's own Secure Enclave keys. A YubiKey signature needs a
touch.

| Key | Where it lives | Approve with | Checked like |
|-----|----------------|--------------|--------------|
| `yk-git` | YubiKey PIV 9c ("Digital Signature"), through the ssh-agent | a touch | `git` or `login` |
| `yk-login` | YubiKey PIV 9a ("PIV Authentication"), through the ssh-agent | a touch | `git` or `login` |
| `yk-ca` | YubiKey PIV 9d ("Key Management"), through the ssh-agent | a touch | `ssh-ca` |
| `mac-git` | The Mac's Secure Enclave | Touch ID | `git` |
| `mac-login` | The Mac's Secure Enclave | Touch ID | `login` |

`yk-git` and `yk-login` can each sign a commit or a login. The data decides which check runs, and
the card says which kind it is. So a YubiKey key can be asked to log in wherever you authorized it,
for example at GitHub. `mac-git` and `mac-login` sign their own kind only.

**Pairing**

- `pair` registers the YubiKey keys in the agent (if it is plugged in) and the Mac's own keys (made
  once). `--no-yubikey` and `--no-enclave` leave either out. `--device <name>` sets the name of this
  Mac, `mac-desk` by default.
- No private key can leave either device. The desk's transport key is a Secure Enclave key too.
- A Mac key needs Touch ID for each signature. When Touch ID cannot be used, the desk makes no key
  and says why. `--allow-password` makes a key that the login password can use, for the whole life
  of the key. `agent-sign-desk list` shows which kind a key is.
- `pair` refuses a relay whose name another paired relay has. Forget the old one first.
- `forget <relay>` removes the relay here and asks the relay to remove this Mac. When the relay does
  not answer, `forget` prints what to run there.

**Requests**

- The desk starts a poll of every paired relay every 2 seconds (the Mac has no push). A slow relay
  does not hold up the others. One card shows at a time, the one that expires first.
- **Deny**, Esc, and the close button send a denial. A card with no answer sends nothing, and the
  request expires.
- The desk denies a request that fails a check, and shows the reason. It shows at most one such
  notice a minute for each relay. **Recent requests** and the log have them all.
- After a failed signature, the card comes back with a **Not signed** row and needs a new
  **Approve**.
- When another device answers first, the card and the Touch ID prompt close.
- Mac Secure Enclave keys work only while the Mac is unlocked.
- A `yk-ca` request shows a time picker: **One time** (selected first), 15 min, 1 h, 4 h, 8 h. The
  desk builds the same certificate as the phone, and the YubiKey signs it. **One time** allows new
  logins for 2 minutes. The server's session cap keeps one connection and ends it after 15 minutes
  by default. See [../contrib/README.md](../contrib/README.md#one-time).

**The YubiKey and its PIN**

- YubiKey plugged in but not loaded: the card asks for the PIN, loads the YubiKey, and signs.
- YubiKey out: the desk denies the request at once, with the reason. When other devices got the same
  request, the desk leaves it to them.
- The YubiKey locks after 3 wrong PINs. So the desk stops after 2 failed tries in a row, over all
  requests and the window. Then load the YubiKey yourself with `yk-load`, or
  `ssh-add -s /usr/local/lib/libykcs11.dylib`. After that, the desk takes PINs again. A restart of
  the desk also clears the count.
- A PIN has 6 to 8 characters. The desk does not try any other text.

**Unknown hosts**

- The card shows the fingerprint, and the names that this Mac's `known_hosts` has for the key.
  **Trust as "…"** saves a name for it. The suggested name can come from the relay's machine, so
  compare the fingerprint.
- A key that `known_hosts` marks as `@revoked` gets a red **Revoked** row and no **Trust as**.

### Add and delete keys

The window's **Keys** section adds and deletes single keys. Every change goes to every paired
relay at once (`POST /v1/keys`), so you do not pair again.

- **New Mac key…**: choose SSH login or Git signing, and type an optional label. The name is
  `mac-login`, `mac-git`, or with a label, for example `mac-git-oss`. A name that exists is
  refused.
- **Delete…** (a Mac key): the Secure Enclave key is destroyed. This cannot be undone.
- **Remove from Agent Sign…** (a YubiKey key): Agent Sign stops using the key. The key stays on the
  YubiKey, and **Add** brings it back.
- **Add** (a YubiKey slot): registers a key that the ssh-agent shows for 9a, 9c, or 9d, when
  Agent Sign does not have it.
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
  - The slot must hold the key that Agent Sign holds under that name (the same public key as in
    `keys.json`). For another key, for example on a backup YubiKey, the desk refuses. It never
    deletes a slot that Agent Sign does not hold.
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
  window. For example, for `yk-git` in slot 9c (9a is `yk-login`, and 9d is `yk-ca`):

  ```bash
  ykman piv keys generate --algorithm ECCP256 --pin-policy ONCE --touch-policy ALWAYS 9c yk.pem
  ykman piv certificates generate --subject "CN=Agent Sign yk-git" 9c yk.pem
  yk-load
  ```

  Then use **Add** for the slot.

Each delete or remove has two steps. First a dialog says what happens. Then you type the key
name. The button stays off until the name matches exactly. Create on and delete from the
YubiKey then ask for the YubiKey PIN.

- The desk refuses to delete the last key while a relay is paired. Unpair instead.
- A new Mac key never writes over a key file (`enclave-<name>.key`) that is already there.
- The window and the command line lock `store.lock` in the desk folder around each change to
  `keys.json`, `relays.json`, and `pins.json`. So neither loses the other's change. When one of
  these files exists but cannot be read, the desk refuses to write it.
- When a relay does not take a change, the desk marks it in `relays.json` and sends the keys
  again every 30 seconds. `agent-sign-desk list` shows "key changes not sent yet" for it.
- When another device holds one of the key names, the relay gets the other keys. The mark stays, and
  the desk tries again every 5 minutes. Rename or delete the key on one of the devices.
- The YubiKey actions need `ykman` (`brew install ykman`). The desk looks for
  `$AGENT_SIGN_YKMAN`, then `/opt/homebrew/bin/ykman`, then `/usr/local/bin/ykman`. It runs only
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
agent-sign-desk key new git oss                         # mac-git-oss (--allow-password: the login password works too)
agent-sign-desk key delete mac-git-oss --confirm mac-git-oss
agent-sign-desk key add yk-ca                           # the agent shows 9d, Agent Sign does not
agent-sign-desk key remove yk-git --confirm yk-git      # stays on the YubiKey
agent-sign-desk key create yk-ca                        # empty slot 9d only, asks for the PIN
agent-sign-desk key delete yk-ca --confirm yk-ca --from-yubikey --allow-yubikey-delete   # shows the serial and fingerprint, then asks for the PIN
agent-sign-desk key sync                                # send the key set to every relay again
```

### The menu bar app

`./install.sh --mac` installs the desk as `~/Applications/Agent Sign Desk.app`, and the LaunchAgent
runs it at login. It never shows in the Dock. It lives in the menu bar, like Tailscale's app.

- **Menu**: the status ("Agent Sign: Watching 2 relays", with a green dot), this device, the
  **Relays**, the **Keys**, the YubiKey, and the **Recent requests**. Click a key to copy its
  fingerprint. **Manage keys…** opens the window. Below are **Open Agent Sign Desk…**, **Settings…**,
  the toggles, **Check for updates…**, and **Quit Agent Sign Desk**.
- **Window**: the device and its status, then the relays, the keys, the recent requests, and
  the settings. Closing it does not quit the desk.
- **Show details**: off, the window and the approval card show names and status only. On,
  they also show URLs, fingerprints, key sources, the full log lines, every row of a request,
  and the commit message. The approval card has the same toggle. A row that warns always shows.
- **Show in menu bar**: off removes the icon. The desk keeps running. To see the window, open
  Agent Sign Desk again (Finder, Spotlight, or `open -a "Agent Sign Desk"`).
- **Quit** stops the desk until the next login. Opening the app starts it again. After a crash,
  launchd starts it again.
- One desk runs at a time. A second copy shows the running desk's window and ends. If the
  LaunchAgent's copy finds another desk, it waits, and launchd tries again every 10 seconds.
- `app/desk/install.sh --remove` stops the desk and removes the LaunchAgent, the app, and the
  command. The pairing files stay. Add `--dry-run` to print the steps only.

### Updates

The desk updates from its source. There are no release downloads.

- **Install updates automatically** is off by default. Turn it on in Settings or in the menu.
- When it is on, the desk checks 60 seconds after it starts, then every 6 hours. After a failed
  check it tries again after 5 minutes, then twice as long each time, up to 6 hours.
- **Check for updates** works with the setting on or off. It offers **Install and restart** when a
  newer release passes the checks.
- Updates need an install with `./install.sh --mac`. It writes the clone, the branch, and the
  installed commit to `source.json`, and copies `allowed_signers` of HEAD next to it. This copy is
  the pinned file. Both are in `~/.config/agent-sign/desk/`.
- The clone needs a remote that git can read with no Agent Sign approval. The updater never uses a
  relay's agent socket. With `agent-sign-mac on`, use an https remote.

#### What the desk installs

A check runs `git fetch` in the clone and looks at the newest commit of the branch only. The desk
installs it when all of these are true:

- Its subject starts with `Agent Sign release: ` and has text after it. Any other signed commit shows
  `The newest commit abc1234 is not a release`. That is no error.
- It follows the installed commit. When somebody rewrote the branch, the desk refuses the update.
- A key in the pinned `allowed_signers` signed it with SSH. The desk never uses the file in the
  clone for this check.
- The commit object is at most 1 MiB.

So a normal commit on top of a release hides that release until the next one.

#### How it installs

1. It builds the commit from a clean extract (`git archive`), not from your working tree.
2. It checks the bundle ID, the commit in the app, and the code signature. It starts the new app
   once with `list` in an empty folder.
3. It waits until no request is at work, no card is open, and no key change runs. It keeps a
   finished build for the next try.
4. It swaps the app, writes the new commit to `source.json`, and restarts the LaunchAgent. When it
   cannot write `source.json`, it swaps the old app back.
5. It pins the `allowed_signers` of the new commit, but only when that file also verifies the
   commit. When a file error stops this, the next start tries again.

When a step fails, the installed app stays as it was, and Settings shows the error.

#### Automatic rollback

The desk keeps the replaced app at `.agent-sign-desk-previous.app` until the new app reaches a relay.
The new app can crash 3 times in a row before that, with less than 5 minutes between the starts.
Then the next start puts the previous app back. A start after **Quit** or a logout does not count.

Automatic checks then skip that commit, and Settings shows `Skipped <commit>: it crashed at launch`.
**Check for updates** offers it again, with a warning. A newer release or `./install.sh --mac`
clears the mark.

#### Messages in Settings

| Message | What to do |
|---------|------------|
| `Installed app and source.json disagree` | Nothing. The desk checks against the commit of the installed app. |
| `iPhone app: rebuild with ./install.sh --phone` | The iPhone app's files changed after the last phone build. Build it again. |
| `This version has a new LaunchAgent` | Run `./install.sh --mac` in the clone |
| `The trusted signing keys are not the ones in this version's allowed_signers` | Sign the next release with a key that is in both files |
| the same, `and they do not verify this version` | Run `./install.sh --mac --repin`, but only if you trust that version |

`~/Library/Logs/agent-sign-desk.log` has one `update:` line for each step.

#### Signing keys and releases

- [../CONTRIBUTING.md](../CONTRIBUTING.md) has the steps to make a release.
- "Replace a key" in [../docs/operations.md](../docs/operations.md) says how to add or revoke a key
  in `allowed_signers`.
- When `./install.sh --mac` finds a pinned file that does not verify HEAD, that file stays, and the
  script shows a warning. `--repin` pins the `allowed_signers` of a HEAD that you trust.
- The signature does not bind a commit to `main`. Whoever controls the remote can offer any newer
  release that you signed, and can hold updates back. Protect `main`, or keep the setting off.

### The YubiKey as a certificate authority

Use **Create on YubiKey…** for `yk-ca` in the window, or `agent-sign-desk key create yk-ca`. Or make
the key by hand. This replaces any key that is already in 9d, so check `ykman piv info` first:

```bash
ykman piv keys generate --algorithm ECCP256 --pin-policy ONCE --touch-policy ALWAYS 9d yk-ca.pem
ykman piv certificates generate --subject "CN=Agent Sign CA" 9d yk-ca.pem   # PKCS#11 lists only slots with a certificate
yk-load                                                                    # load the YubiKey into the agent again
agent-sign-desk key add yk-ca                                                 # register it, and send it to every relay
ssh-keygen -i -m PKCS8 -f yk-ca.pem                                        # the line for the server's cert-authority entry
```

On the server, add a second `cert-authority` line with that key, and its fingerprint as a second
line of `/etc/agent-sign/ca.fp`. On the relay's machine, `AGENT_SIGN_CA_KEY=yk-ca agent-sign-unlock` (or
`CA_KEY=yk-ca` in `unlock.conf`) asks the Mac. `yk-ca,ssh-ca` asks the Mac and the phone.

### Install, pair, and use

```bash
./install.sh --mac                          # from the repo root: builds and installs the app, starts the LaunchAgent agent-sign.desk
# on the relay's machine: sudo agent-sign pair   (copy the link)
~/.local/bin/agent-sign-desk pair '<link>'     # registers the keys as device mac-desk
~/.local/bin/agent-sign-desk list
~/.local/bin/agent-sign-desk try               # opens the approval window with a sample, signs nothing
~/.local/bin/agent-sign-desk show              # shows the window of the running desk
# on the relay's machine, to sign every commit with the YubiKey and never the phone:
git config user.signingkey "key::$(SSH_AUTH_SOCK=/run/agent-sign/agent.sock ssh-add -L | grep ' yubikey-yk-git$')"
git config --unset agent-sign.prefer
```

`agent-sign-git-setup` on the relay's machine sets `agent-sign.prefer`, so the Mac and the phone both get
each git request.

The desk keeps its state (paired relays, keys, host pins, the transport key, the device name, the
icons) in `~/.config/agent-sign/desk`, mode `0700`. On its first run it moves the state of an older
install from `~/Library/Application Support/Agent Sign Desk` there. `$AGENT_SIGN_DESK_HOME` sets another
folder for tests. The keys in it work only on this Mac.

`DeskTests` runs against a real `ssh-agent` with a software key, and against the real relay with
`AGENT_SIGN_RELAY_BIN` and `AGENT_SIGN_GIT_BIN` set.
