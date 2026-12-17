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
app/build.sh            # signed build for a generic iOS device
app/build.sh install    # signed build for SESIGN_DEVICE, then install it on the iPhone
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

### The menu bar app

`install.sh` installs the desk as `~/Applications/SE Sign Desk.app`, and the LaunchAgent runs
it at login. It never shows in the Dock. It lives in the menu bar, like Tailscale's app.

- **Menu**: the status ("SE Sign: Watching 2 relays", with a green dot), this device, the
  **Relays** (each with a dot and its URL), the **Keys** (click one to copy its fingerprint),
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

### Updates

- **Install updates automatically** is off by default. Turn it on in Settings or in the menu.
- When it is on, the desk checks the GitHub releases 60 seconds after it starts, then every
  6 hours. **Check for updates** works with the setting on or off. It offers
  **Install and restart** when a newer version exists.
- The desk installs a release only when all of these checks pass: the SHA-256 of the zip
  matches its `.sha256` file, `codesign --verify --deep --strict` accepts the app, a Developer ID
  of the same team signed it, the bundle ID is `se-sign.desk`, the version is newer, and
  Gatekeeper (`spctl`) accepts it as notarized.
- It never installs an older version. It never asks for a password.
- It waits until no approval card is open. Then it swaps the app and restarts the LaunchAgent.
  When a step fails, the installed app stays as it was, and Settings shows the error.
- Updates need a release build. A build from source has an empty team ID, so it never updates.
- The log `~/Library/Logs/se-sign-desk.log` has one `update:` line for each step.

To use the YubiKey as an SSH certificate authority (`yk-ca`), make a P-256 key in slot 9d
once. This replaces any key that is already in 9d, so check `ykman piv info` first:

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
app/desk/install.sh                         # build, install the app and ~/.local/bin/se-sign-desk, start the LaunchAgent se-sign.desk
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
from `~/Library/Application Support/SE Sign Desk` there, and `install.sh` replaces the older
LaunchAgent label. `$SESIGN_DESK_HOME` sets another folder (tests use it).

The YubiKey must be loaded in the agent (`ssh-add -s <PKCS#11 library>`, for example the one
from `yubico-piv-tool`). Tests: `DeskTests` runs against a real
`ssh-agent` with a software key, and against the real relay with `SESIGN_RELAY_BIN` and
`SESIGN_GIT_BIN` set.
