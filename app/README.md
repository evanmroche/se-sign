# Agent Sign: the iOS app and Agent Sign Desk

The app holds the Secure Enclave keys, pairs with relays, and shows each request in the long-press
view of its notification. Agent Sign Desk does the same on a Mac, with a YubiKey or the Mac's Secure
Enclave. The contract with the relay is [../docs/design.md](../docs/design.md). Updates, TestFlight, lost
devices, and troubleshooting are in [../docs/operations.md](../docs/operations.md).

## Layout

| Path | What |
|------|------|
| `AgentSignCore/` | Swift package: wire parsing, the checks, keys, the relay client, the card, the desk's logic. Used by every target. |
| `AgentSignCore/Sources/AgentSignCore/Methods/` | One `RequestCheck` per method (`login`, `git`, `ssh-ca`). See "Adding a method" in the design. |
| `AgentSignCore/Sources/agent-sign-desk/` | Agent Sign Desk: the menu bar app, its command line, and its updater. |
| `AgentSignCore/Sources/AgentSignDeskUI/` | The window and the menu of Agent Sign Desk. They show plain values and know nothing of the updater. |
| `App/` | The app: waiting requests, relays, keys, trusted hosts, history. |
| `Service/` | Notification service extension: opens the sealed push, fetches and checks the request, writes the banner. |
| `Content/` | Notification content extension: the card, Approve with Face ID, Deny. |
| `desk/` | The scripts and files that bundle and install Agent Sign Desk. |
| `ui/`, `tools/`, `UITests/` | The checks of the screens. See [Pictures of the screens](#pictures-of-the-screens). |
| `build.sh`, `check-app.sh` | Build, install, check, and upload the iPhone app. |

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
| `AGENT_SIGN_DEVICE` | no | | Your iPhone's UDID, for an install from Xcode (`xcrun devicectl list devices`) |
| `AGENT_SIGN_PROFILE_APP`, `AGENT_SIGN_PROFILE_SERVICE`, `AGENT_SIGN_PROFILE_CONTENT` | for TestFlight | | The name or UUID of the App Store profile of the app and of each extension |
| `AGENT_SIGN_APPLE_ID` | for TestFlight | | The number of the app in App Store Connect (App Information, Apple ID) |

None of these is a secret. Never put a key, an issuer ID, or a password in this file.

```bash
mkdir -p ~/.config/agent-sign
cp app/build.env.example ~/.config/agent-sign/build.env   # then put in your own values
./install.sh --phone    # from the repo root: checks the tools, builds, and installs on AGENT_SIGN_DEVICE
```

`./install.sh --phone` runs `app/build.sh install`. All commands of `build.sh`:

| Command | What it does |
|---------|--------------|
| `app/build.sh` | Signed build for a generic iOS device |
| `app/build.sh install` | Signed build, then the install on `AGENT_SIGN_DEVICE` |
| `app/build.sh sim` | Unsigned simulator build. With no settings file, it uses `build.env.example`. |
| `app/build.sh ui` | The UI tests in the simulator `AGENT_SIGN_SIMULATOR` (default `iPhone 17`) |
| `app/build.sh ui-build` | Only builds the UI tests |
| `app/build.sh package <dir>` | Signed build at low priority. Writes `<dir>/AgentSign.app`. The desk uses it. |
| `app/build.sh deploy <app>` | Installs a built app on `AGENT_SIGN_DEVICE` |
| `app/build.sh archive <dir>` | Build for the App Store. Writes `<dir>/AgentSign.ipa` and `<dir>/build.json`. It sends nothing. |
| `app/build.sh archive-check` | The same build, unsigned, with `build.env.example` |
| `app/build.sh check <app or ipa> [--unsigned]` | Runs `check-app.sh` with your settings |
| `app/build.sh upload <ipa>` | Checks the package, then sends it to App Store Connect. It always stops in CI. |

`app/build.sh --help` lists the exit codes. The last line on stderr after a failure is the reason.

- The script needs XcodeGen (`brew install xcodegen`). Extra arguments of `build`, `install`, `sim`, and
  `package` go to `xcodebuild`, for example `app/build.sh build -configuration Release`.
- The first signed build registers the App Group and the bundle IDs with your team.
- Debug and Release use Apple's sandbox for push. Only the configuration `Store`, which `archive` uses,
  has production push.
- The app is for the iPhone only, not for the iPad or the Mac.
- An app from Xcode stops when its provisioning profile ends, one year with a paid account. Install it
  again before that. The keys stay on the phone.

### For TestFlight

Agent Sign Desk does these steps for you
([../docs/operations.md](../docs/operations.md#the-iphone-app-through-testflight)). By hand:

- `archive` needs Xcode 26, an Apple Distribution identity, and three App Store profiles that work for
  more than 7 days. It also needs a commit with a release version and a clean checkout with its whole
  history.
- The build number is `<commits>.<rebuild>`. `AGENT_SIGN_REBUILD` sets the part after the period. For a
  tree with no history, `AGENT_SIGN_BUILD` sets the whole number.
- `upload` needs `AGENT_SIGN_ASC_KEY_ID`, `AGENT_SIGN_ASC_ISSUER`, and `API_PRIVATE_KEYS_DIR`, the absolute
  path of the folder with `AuthKey_<key ID>.p8`. At a terminal, you type the build number to agree.
  `AGENT_SIGN_UPLOAD_SHA256` with the hash of the file does the same for a program.
- After exit code 44, try again with the same file. After 43 with `altool gave no answer`, the result is
  not known: look in App Store Connect first.
- Exit code 0 with an empty `delivery_id` means that the upload worked, but Apple's tool gave no ID.

## On the iPhone

- **First start:** three steps make the keys, pair a relay, and choose banners. You can skip each step.
- **Pair:** scan the relay's code in the app or with the Camera, or paste the link. Compare the name and the
  address.
  The app refuses a relay whose name another paired relay has. Forget the old one first.
- **New key…** makes one more key of a kind, with a label. **Delete key…** asks for Face ID or the
  passcode, and for the key's name.
- **Replace all keys** makes new keys with the same names and destroys the old ones. Do this after a
  change of the Face ID enrolment, because the old keys then no longer sign. Then install the new
  public keys on your servers and on GitHub.
- **Send keys again** (hold a relay) sends the key set to all relays.
- **Forget** (swipe a relay) removes the relay from the phone only. Run `agent-sign unpair` on the
  relay too.
- After an install of a new version, open the app once. Each relay then gets the version, the push
  address, and the notification key.

## Tests

```bash
cd app/AgentSignCore
swift test
```

This runs `AgentSignCoreTests` and `AgentSignDeskTests` (the updates). `app/desk/check.sh` runs them,
makes and checks the pictures of the Mac samples, and builds the app for the simulator.

### Pictures of the screens

A sample is one state of a screen with invented data. Only debug builds have the samples, and on the
iPhone only the simulator build. `SampleState.swift` lists every state, and says if the state may show
Approve. To add a sample, make a subclass of `SampleSet` in a file of its own: no list must change.

```bash
app/ui/check.sh quick desk.              # the Mac states that start with "desk.", as PNG files, with checks
agent-sign-desk gallery desk.ready          # one sample on the screen (debug build)
app/build.sh ui                          # the iPhone samples: pictures, buttons, accessibility audit
```

The checks fail for a wrong Approve or Deny button, for an empty picture, and for a long text whose end is
not on the picture. They do not say that a screen looks good: open the pictures.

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
  notice a minute for each relay. **History** and the log have them all.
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
  refused. When Touch ID cannot be used, the sheet says why, and you can choose a key that the login
  password guards.
- **Replace…** (a Mac key that stopped working after Touch ID was set up again): makes a new key with
  the same name. Install its public key where you used the old one.
- **Copy public key** is in the open row of each key.
- **Delete…** (a Mac key): the Secure Enclave key is destroyed. This cannot be undone.
- **Remove from Agent Sign…** (a YubiKey key): Agent Sign stops using the key. The key stays on the
  YubiKey, and **Add** brings it back.
- **Add** (a YubiKey slot): registers a key that the ssh-agent shows for 9a, 9c, or 9d, when
  Agent Sign does not have it.
- **Load…** (a YubiKey that the ssh-agent does not hold): asks for the PIN, and loads the YubiKey.
- **Make key…** (a YubiKey slot): makes a P-256 key (PIN once, touch always) and a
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
  - The sheet (and the command line) shows the serial and the key fingerprint
    (`SHA256:...`). Every ykman call goes to that YubiKey only (`ykman --device SERIAL`).
- A delete from or create on the YubiKey uses one PIN try at most. The desk checks the PIN
  once, before any ykman write: it loads the YubiKey into the ssh-agent with the PIN. After a
  wrong PIN it stops and does not use the PIN again.
- The PIN check unloads the YubiKey from the ssh-agent first. After a failed check, the agent
  shows no YubiKey keys. To load them again, run `yk-load`, or
  `ssh-add -s /usr/local/lib/libykcs11.dylib`.
- A YubiKey with no keys at all cannot load into the agent, so the desk cannot check the PIN
  and refuses to create. It finds this out before it uses the PIN, and shows the command for the first
  key. Make that key by hand with ykman, then make the others in the window. For example, for `yk-git`
  in slot 9c (9a is `yk-login`, and 9d is `yk-ca`):

  ```bash
  ykman piv keys generate --algorithm ECCP256 --pin-policy ONCE --touch-policy ALWAYS 9c yk.pem
  ykman piv certificates generate --subject "CN=Agent Sign yk-git" 9c yk.pem
  yk-load
  ```

  Then use **Add** for the slot.

The sheet of each delete or remove says what happens, and you type the key name in it. The button stays
off until the name matches exactly. A delete from the YubiKey then asks for the PIN.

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

- **Icon**: a dot shows that a request waits. A "!" shows that a relay or a key needs help. The icon is
  faint before the first pairing. Its tooltip says the same in words.
- **Menu**: the status and the name of this Mac, then the requests that wait, open SSH access, the
  relays, and the YubiKey. **Show request** gives the card the keyboard. **Keys** copies a public key.
  **Latest requests** shows the last 10.
- **First start**: with no key and no relay, the window opens once with the setup. It makes a key only
  when you click **Make Mac keys**, and it adds the keys of a YubiKey only when you click. You can skip the
  steps. **Set up…** in the menu opens them again until a relay is paired.
- **Window**: a sidebar with **Overview**, **History**, **Relays**, **Keys**, **Trusted hosts**, and
  **Updates** (Command-1 to Command-6). **Overview** shows the status, the requests that wait, open SSH
  access, and the latest requests. **History** keeps the last 500 entries, and **Export…** saves them as
  text. **Relays** pairs and removes a relay with the same rules as `pair` and `forget`, but it makes no
  key by itself. **Trusted hosts** renames and removes a host. A row opens and shows its facts. Closing
  the window does not quit the desk.
- **Settings** (Command-comma) is a window of its own, with the pages **General** and **YubiKey**.
- **Always show details**: off, the approval card shows names and status only. On, it also shows
  fingerprints, every row of a request, and the commit message. The approval card has the same switch. A
  row that warns always shows.
- **Shortcut for "Show request"**: Control-Option-Command-S works in every app. It is off by default, and
  it answers nothing.
- **Show in menu bar**: off removes the icon. The desk keeps running. To see the window, open
  Agent Sign Desk again (Finder, Spotlight, or `open -a "Agent Sign Desk"`).
- **Quit** stops the desk until the next login. Opening the app starts it again. After a crash,
  launchd starts it again.
- One desk runs at a time. A second copy shows the running desk's window and ends. If the
  LaunchAgent's copy finds another desk, it waits, and launchd tries again every 10 seconds.
- `app/desk/install.sh --remove` stops the desk and removes the LaunchAgent, the app, and the
  command. The pairing files stay. Add `--dry-run` to print the steps only.

### Updates

[../docs/operations.md](../docs/operations.md#update) says how to update every part with the desk, and
which commits count as a release. This section says how the desk works. It builds everything from
source. There are no release downloads.

- The desk checks 60 seconds after it starts, then every 6 hours. After a failed check it tries again
  after 5 minutes, then twice as long each time, up to 6 hours.
- **Check for updates automatically** is on by default. When it is off, only a click contacts the source.
- **Install updates automatically** is off by default. Both switches are in the settings, under **General**.
- The desk builds its own next version in advance, at a low priority. It does this on power, or with more
  than 30% battery, and it does not start while a request waits. The click then only replaces the app. "The prepared
  version of the desk" in [../docs/design.md](../docs/design.md) has the rules.
- **Check now** works with the setting on or off. **Update everything** shows when a part is behind. It
  updates every part, the relays first.
- When the desk restarts itself, an open window comes back on the page **Updates**.
- After its start, the desk installs nothing on this Mac before one good check.
- Updates need an install with `./install.sh --mac`. It writes the clone, the branch, and the
  installed commit to `source.json`, and copies `allowed_signers` of HEAD next to it. This copy is
  the pinned file.
- The clone needs a remote that git can read with no Agent Sign approval. The updater never uses a
  relay's agent socket. With `agent-sign-mac on`, use an https remote.

These files are in `~/.config/agent-sign/desk/`:

| File | What |
|------|------|
| `source.json`, `allowed_signers` | The source, and the pinned keys |
| `rollout.json` | The state of each part. An update goes on after a restart. |
| `update-requests` | What the command line asked. The desk takes it and removes it. |
| `update-script` | It exists only while a script of an update runs |
| `iphone/` | A built iPhone app that waits |
| `staged.json` | The prepared version of the desk: its folder, its commit, and its hash |
| `phone-delivery.json` | How the iPhone gets a new version |
| `upload-key.sealed`, `upload-key.wrap` | The sealed upload key. Only this Mac can open it. |

#### How it installs itself

1. It builds the commit from a clean extract (`git archive`), not from your working tree.
2. It checks the bundle ID, the commit in the app, and the code signature. It starts the new app
   once with `list` in an empty folder. Directly before the swap, it checks that the bundle did not
   change after its build.
3. It waits until no request is at work, no card is open, and no key change runs. It keeps a
   finished build for the next try.
4. It swaps the app, writes the new commit to `source.json`, and restarts the LaunchAgent. When it
   cannot write `source.json`, it swaps the old app back.
5. It pins the `allowed_signers` of the new commit, but only when that file also verifies the
   commit. When a file error stops this, the next start tries again.

When a step fails, the installed app stays as it was, and the page **Updates** shows it.

#### Automatic rollback

The desk keeps the replaced app at `.agent-sign-desk-previous.app` until the new app reaches a relay.
The new app can crash 3 times in a row before that, with less than 5 minutes between the starts.
Then the next start puts the previous app back. A start after **Quit** or a logout does not count.

Automatic checks then skip that commit. The row **This Mac** says that the old version is back, and offers
**Try <version> again**. `agent-sign-desk update retry desk` does the same. A newer release or
`./install.sh --mac` clears the mark.

#### Messages on the page Updates

| Message | What to do |
|---------|------------|
| `The app and its update record do not agree` | Run `./install.sh --mac` in the clone. Updates still work. |
| `This version has a new start file` | Run `./install.sh --mac` in the clone |
| `The trusted signers differ` | Sign the next release with a key that is in both files. **Details** has the reason. |
| the same, and the details say `they do not verify this version` | Run `./install.sh --mac --repin`, but only if you trust that version |

`~/Library/Logs/agent-sign-desk.log` has one `update:` line for each step.

When `./install.sh --mac` finds a pinned file that does not verify HEAD, that file stays, and the script
shows a warning. `--repin` pins the `allowed_signers` of a HEAD that you trust. "Replace a key" in
[../docs/operations.md](../docs/operations.md#replace-a-key) says how to add or revoke a key.

### The YubiKey as a certificate authority

Use **Create on YubiKey…** for `yk-ca` under **Keys** in the window, or `agent-sign-desk key create yk-ca`. Or make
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
~/.local/bin/agent-sign-desk pair '<link>'     # registers the keys as device mac-desk, and makes the Mac keys that are missing
~/.local/bin/agent-sign-desk list
~/.local/bin/agent-sign-desk try               # opens the approval window with a sample, signs nothing
~/.local/bin/agent-sign-desk show              # shows the window of the running desk
~/.local/bin/agent-sign-desk trust SHA256:<fp> <name>    # names a host key
~/.local/bin/agent-sign-desk update            # the version and the state of every part
~/.local/bin/agent-sign-desk phone             # how the iPhone gets a new version
# on the relay's machine, to sign every commit with the YubiKey and never the phone:
git config user.signingkey "key::$(SSH_AUTH_SOCK=/run/agent-sign/agent.sock ssh-add -L | grep ' yubikey-yk-git$')"
git config --unset agent-sign.prefer
```

`agent-sign-git-setup` on the relay's machine sets `agent-sign.prefer`, so the Mac and the phone both get
each git request.

The desk keeps its state (paired relays, keys, host pins, the transport key, the device name, the
icons) in `~/.config/agent-sign/desk`, mode `0700`. `$AGENT_SIGN_DESK_HOME` sets another folder for tests.
The keys in it work only on this Mac.

`DeskTests` runs against a real `ssh-agent` with a software key, and against the real relay with
`AGENT_SIGN_RELAY_BIN` and `AGENT_SIGN_GIT_BIN` set.
