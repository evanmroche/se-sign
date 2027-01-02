# Agent Sign: the iPhone app and Agent Sign Desk

The iPhone app holds keys in the Secure Enclave, pairs with relays, and shows each request as a card. Agent
Sign Desk does the same on a Mac, with a YubiKey or the Mac's Secure Enclave.

Install the iPhone app from the [App Store](https://apps.apple.com/app/id6853362989). Agent Sign Desk is a
[download](../docs/operations.md#agent-sign-desk). You can also build both: run `./install.sh --phone` and
`./install.sh --mac` in the root of the source.

- To use the apps: [The card](#the-card), [The iPhone app](#the-iphone-app), and
  [Agent Sign Desk](#agent-sign-desk).
- To build them: [Build and install](#build-and-install-on-the-mac), [Layout](#layout), and [Tests](#tests).
- Updates, TestFlight, lost devices, and troubleshooting: [../docs/operations.md](../docs/operations.md).
- The contract with the relay: [../docs/design.md](../docs/design.md).

## The card

The card is the same on both devices. Its title says what you approve, for example `Log in to web-01`. The line over
the title says who asks: the account and the relay.

| Part | What it shows |
|------|---------------|
| **Checked on this iPhone** (or **this Mac**), **What you sign**, **Set by this iPhone** | Facts that your device checked, or chose itself |
| **Reported details** | What the server says. A program there can change it, so do not decide by it alone. |

- **Git commit:** the message, the changed files, and the author. Your device finds the files itself, from the
  hash that you sign. It shows the first 5, and **Show all** opens the rest. It does not show what changed in a
  file. After you approve, the card shows the ID of the signed commit.
- **SSH login:** the host by the name that you gave to its key, and the user. The title has that name only when you
  trust the key. Under the reported details,
  **Command** is the command that will run on the server, and **Agent** is the coding agent that asks.
- **SSH access:** you pick **15 min**, **1 h**, **4 h**, or **8 h**. 15 minutes is picked first. New logins stop
  after that time. An open session can stay longer.
- **Warnings:** a red one has a switch. **Approve** works only after you turned the switch on. The times 4 h and
  8 h have a switch too.
- **Refused:** when a check fails, the card says why and has no **Approve**.
- **Show details** adds fingerprints, full hashes, and the steps from the agent to the request. The switch
  **Always show details** in the settings does it for every card.

A request waits for 60 seconds. Closing the card denies nothing on the iPhone. The card on the Mac has no close button
while it asks: only **Deny** and Esc deny.

## The iPhone app

<img alt="The setup of the iPhone app" src="../docs/images/setup-iphone.png" width="260">
<img alt="The home screen of the iPhone app" src="../docs/images/home-iphone.png" width="260">

**First start.** Four steps on one screen: **Make your keys**, **Connect your server**, **Choose banners**, and
**Connect your agent**. The last one ends by itself with the first request. You can skip each step. **Set up
again** in the settings opens them again. Then **Install the keys** shows how to put each public key on your
servers and on GitHub.

**Pair.** Scan the code that `sudo agent-sign pair` shows, in the app or with the Camera. You can also paste the
link. Compare the name and the address before you tap **Pair**. The app refuses a relay whose name another paired
relay has: remove the old one first.

**The first screen** starts with one status and its next step. Below it are the requests that wait, open SSH
access, your relays, your keys, the trusted hosts, and the history.

**A relay.** Its page shows the address, the version, the last answer, and the banners. A mark shows only when something
needs you.

- **Turn on…** and **Turn off…** set the banners of this relay. With banners off, you see its requests only while
  the app is open.
- **Send keys again** sends the key list once more.
- **Remove** takes the relay off this iPhone and asks the relay to remove the iPhone. When the relay does not
  answer, the page shows the command to run there.

**Keys.** The setup makes three keys: one for SSH logins, one for git, and one for SSH access.

- **New key…** makes one more key of a kind, with a label.
- **Copy public key** and **Share…** are on the page of the key.
- **Delete key…** asks for the name of the key, and for Face ID or the passcode.
- **Replace all keys…** in the settings makes new keys with the same names and destroys the old ones. Do this
  after a change of the Face ID enrolment, because the old keys then no longer sign. Then install the new public
  keys.

**Trusted hosts.** For a new server, the card has the link **Trust this key…**. Compare the fingerprint, and type
a name. Later cards show that name. The page **Trusted hosts** renames and removes a host.

**History** keeps the last 500 requests. For a request that you did not expect, **Did not expect this?** shows what
to do, step by step.

**Settings** has the notifications, **Always show details**, the name for relays, **Set up a server**, and
**Versions**. **Try the demo** shows sample requests. The demo has no keys, and it signs and sends nothing.

After an install of a new version, open the app once. Each relay then gets the version, the push address, and the
notification key.

## Agent Sign Desk

<img alt="The window of Agent Sign Desk" src="../docs/images/desk-overview.png" width="640">

Agent Sign Desk is a menu bar app that makes the Mac a second device for approvals. It runs the same checks as
the iPhone and shows the same card. On **Approve** it signs with the YubiKey through the macOS ssh-agent, or with
the Mac's own Secure Enclave keys. The design has the rules under "Several signer devices".

### Install and set up

`./install.sh --mac` installs `~/Applications/Agent Sign Desk.app`, and a LaunchAgent runs it at login. It never
shows in the Dock. On the first start, the window opens with four steps:

1. **Make or add keys.** **Make Mac keys** makes them in the Secure Enclave. **Add the keys on this YubiKey** uses
   keys that are there, and **Make keys on the YubiKey…** makes new ones. Nothing is made before you click.
2. **Connect your server.** It shows the command that installs the relay, and `sudo agent-sign pair` for a server
   that has the relay already. Each of them shows a link to paste.
3. **Try it.** A sample request shows what a card looks like. It signs nothing.
4. **Connect your agent.** The install command does this too. `agent-sign connect` does it later. The step ends
   by itself with the first request.

The app is also a [download](../docs/operations.md#agent-sign-desk). That way has no updates, no start at login, and
no command line.

You can skip each step. **Set up…** in the menu and on **Overview** opens them again while a key or a relay is
missing.

### The menu bar

| Icon | Meaning |
|------|---------|
| The plain mark | All is well |
| With a dot | A request waits |
| With a "!" | A relay or a key needs help |
| Faint | Not set up yet |
| With a small sign | An update is ready to install |

The tooltip says the same in words. The menu shows only what needs you: the requests that wait, a relay or a key
that needs help with its next step, and **Install update** with the version. When all is well, it says `Ready`.

- **Open Agent Sign Desk** shows the window. Closing the window does not quit the desk.
- **Quit Agent Sign Desk** stops the desk until the next login. Opening the app starts it again. After a crash,
  launchd starts it again.
- One desk runs at a time. A second copy shows the running desk's window and ends. If the LaunchAgent's copy
  finds another desk, it waits, and launchd tries again every 10 seconds.

### The window

The sidebar has six pages, Command-1 to Command-6:

| Page | What it has |
|------|-------------|
| **Overview** | The status, the requests that wait, open SSH access, and the latest requests |
| **History** | The last 500 requests. **Export…** saves them as text. |
| **Relays** | Each relay with its state. **Pair a relay…**, **Send keys again**, and **Remove…** |
| **Keys** | The Mac's keys and the slots of the YubiKey. See [Add and delete keys](#add-and-delete-keys). |
| **Trusted hosts** | The names that you gave to host keys. **Rename…** and **Remove…** |
| **Updates** | The version of each part, **Check now**, and **Update everything** |

A row opens and shows its facts. **Remove…** for a relay also asks the relay to remove this Mac. When the relay
does not answer, the window shows the command to run there.

### The settings

**Settings…** (Command-comma) opens a window of its own.

- **General:**
  - **Show in menu bar**. Off removes the icon, and the desk keeps running. To see the window, open Agent Sign
    Desk again.
  - **Play a sound for a request**.
  - **Shortcut for "Show request"**: Control-Option-Command-S gives the card the keyboard, in every app. It is
    off at first, and it answers nothing.
  - **Always show details** on every card.
  - **Check for updates automatically** (on at first) and **Install updates automatically** (off at first).
  - **Name for relays**, and the version.
- **YubiKey:** its state, and **Allow deleting keys from the YubiKey**.
- **iPhone app:** **TestFlight**, or **Xcode**. See
  [../docs/operations.md](../docs/operations.md#the-iphone-app-through-testflight).

### Requests on the Mac

| Key | Where it lives | Approve with | Checked like |
|-----|----------------|--------------|--------------|
| `yk-git` | YubiKey PIV 9c ("Digital Signature"), through the ssh-agent | a touch | `git` or `login` |
| `yk-login` | YubiKey PIV 9a ("PIV Authentication"), through the ssh-agent | a touch | `git` or `login` |
| `yk-ca` | YubiKey PIV 9d ("Key Management"), through the ssh-agent | a touch | `ssh-ca` |
| `mac-git` | The Mac's Secure Enclave | Touch ID | `git` |
| `mac-login` | The Mac's Secure Enclave | Touch ID | `login` |

`yk-git` and `yk-login` can each sign a commit or a login. The data decides which check runs, and the card says
which kind it is. So a YubiKey key can be asked to log in wherever you authorized it, for example at GitHub.
`mac-git` and `mac-login` sign their own kind only.

- The card opens without taking the keyboard. Click it, or use **Show request**. Then Return approves a card with
  no switch, and Esc denies.
- The desk asks every paired relay every 2 seconds, because the Mac has no push. A slow relay does not hold up the
  others. One card shows at a time. The relays take turns, and the request of a relay that expires first goes first.
- **Deny** and Esc send a denial. A card with no answer sends nothing, and the request expires.
- A request that fails a check shows a card with the reason and **Deny**. Each relay gets at most one such card a
  minute. The desk denies further ones in that minute, and **History** counts them.
- After a failed signature, the card says `Not signed yet` and needs a new **Approve**.
- When another device answers first, the card and the Touch ID prompt close.
- Mac Secure Enclave keys work only while the Mac is unlocked.
- A `yk-ca` request has the same times as the iPhone. The desk builds the same certificate, and the YubiKey signs
  it.

**The YubiKey and its PIN**

- YubiKey plugged in but not loaded: the card asks for the PIN. **Unlock and approve** loads the YubiKey and
  signs.
- YubiKey out: the card says `Plug in the YubiKey` and goes on when you do. When other devices got the same
  request, the desk shows no card and leaves it to them.
- The YubiKey locks after 3 wrong PINs. So the desk stops after 2 failed tries in a row, over all requests and the
  window. Then load the YubiKey yourself with `yk-load`, or `ssh-add -s /usr/local/lib/libykcs11.dylib`. After
  that, the desk takes PINs again. A restart of the desk also clears the count.
- Before each PIN, the desk asks the YubiKey how many tries are left. It never uses the last one. This needs `ykman`.
- A PIN has 6 to 8 characters. The desk does not try any other text.

**Unknown hosts**

- The card shows the fingerprint, and the names that this Mac's `known_hosts` has for the key.
  **Trust this key…** opens a sheet to compare the fingerprint and to type a name. The host in the ssh command is
  only reported, so the sheet never fills it in.
- The desk refuses a key that `known_hosts` marks as `@revoked`.

### Add and delete keys

The page **Keys** adds and deletes single keys. Every change goes to every paired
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
  YubiKey** is on. The setting is off by default. It turns itself off after a
  delete, when the window or the settings close, and when the desk starts. A failed or canceled try keeps
  it on. A YubiKey before firmware 5.7 cannot delete a key: the desk deletes the certificate, and the key stays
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

- The desk refuses to delete the last key while a relay is paired. Remove the relay first.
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

| Command | What it does |
|---|---|
| `agent-sign-desk key new git oss` | Makes `mac-git-oss`. With `--allow-password`, the login password works too |
| `agent-sign-desk key delete mac-git-oss --confirm mac-git-oss` | Deletes the key |
| `agent-sign-desk key add yk-ca` | Registers a key that the agent shows and Agent Sign does not |
| `agent-sign-desk key remove yk-git --confirm yk-git` | Removes the key from Agent Sign. It stays on the YubiKey |
| `agent-sign-desk key create yk-ca` | Makes a key in slot 9d, only when the slot is empty. Asks for the PIN |
| `agent-sign-desk key delete yk-ca --confirm yk-ca --from-yubikey --allow-yubikey-delete` | Shows the serial and the fingerprint, asks for the PIN, and deletes the key from the YubiKey |
| `agent-sign-desk key sync` | Sends the key set to every relay again |

### The YubiKey as a certificate authority

Use **Make key…** for the SSH access key on the page **Keys**, or `agent-sign-desk key create yk-ca`. Or make
the key by hand. This replaces any key that is already in 9d, so check `ykman piv info` first.
The certificate is necessary, because PKCS#11 lists only slots with one. `yk-load` loads the YubiKey into the agent
again. The last command prints the line for the `cert-authority` entry of the server:

```bash
ykman piv keys generate --algorithm ECCP256 --pin-policy ONCE --touch-policy ALWAYS 9d yk-ca.pem
ykman piv certificates generate --subject "CN=Agent Sign CA" 9d yk-ca.pem
yk-load
agent-sign-desk key add yk-ca
ssh-keygen -i -m PKCS8 -f yk-ca.pem
```

On the server, add a second `cert-authority` line with that key, and its fingerprint as a second
line of `/etc/agent-sign/ca.fp`. On the relay's machine, `AGENT_SIGN_CA_KEY=yk-ca agent-sign-unlock` (or
`CA_KEY=yk-ca` in `unlock.conf`) asks the Mac. `yk-ca,ssh-ca` asks the Mac and the phone.

### Updates

[../docs/operations.md](../docs/operations.md#update) says how to update every part with the desk, and
which commits count as a release. This section says how the desk works. It builds everything from
source. It never uses the files on GitHub Releases.

- The desk checks 60 seconds after it starts, then every 6 hours. After a failed check it tries again
  after 5 minutes, then twice as long each time, up to 6 hours.
- When **Check for updates automatically** is off, only a click contacts the source.
- The desk builds its own next version in advance, at a low priority. It does this on power, or with more
  than 30% battery, and it does not start while a request waits. The click then only replaces the app.
  So the build script of a signed release runs, and the new app starts once for a check, before you click.
  [../docs/design.md](../docs/design.md#the-prepared-version-of-the-desk) has the rules.
- **Check now** works with the setting on or off. **Update everything** shows when a part is behind. It
  updates every part, the relays first.
- When the desk restarts itself, an open window comes back on the page **Updates**.
- After its start, the desk installs nothing on this Mac before one good check.
- Updates need an install with `./install.sh --mac`. An app from a
  [download](../docs/operations.md#install-from-a-download) shows this on the page **Updates**. The script writes the clone, the branch, and the
  installed commit to `source.json`, and copies `allowed_signers` of HEAD next to it. This copy is
  the pinned file.
- The clone needs a remote that git can read with no Agent Sign approval. The updater never uses a
  relay's agent socket. With `agent-sign-mac on`, use an https remote.

These files are in `~/.config/agent-sign/desk/`:

| File | What |
|------|------|
| `source.json`, `allowed_signers` | The source, and the pinned keys |
| `allowed_signers.release`, `allowed_signers.commit`, `allowed_signers.installed` | The keys of the last release that was pinned, its commit, and the last commit that was installed. With them, the desk finds a key that you deleted by hand, and a way back brings no removed key back |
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
   commit. A key that you deleted from the pinned file does not come back. When a file error stops this, the next
   start tries again.

When a step fails, the installed app stays as it was, and the page **Updates** shows it.

#### Automatic rollback

The desk keeps the replaced app at `.agent-sign-desk-previous.app` until the new app reaches a relay.
The new app can crash 3 times in a row before that, with less than 5 minutes between the starts.
Then the next start puts the previous app back. A start after **Quit** or a logout does not count.

Automatic checks then skip that commit. The row **This Mac** says that the old version is back, and offers
**Try … again**. `agent-sign-desk update retry desk` does the same. A newer release or
`./install.sh --mac` clears the mark.

#### Messages on the page Updates

| Message | What to do |
|---------|------------|
| `The app and its update record do not agree` | Run `./install.sh --mac` in the clone. Updates still work. |
| `This version has a new start file` | Run `./install.sh --mac` in the clone |
| `The trusted signers differ` | Sign the next release with a key that is in both files. When no key is in both, run `./install.sh --mac --repin`, but only if you trust the installed version. **Details** has the reason. |
| the same, and the details say `they do not verify this version` | Run `./install.sh --mac --repin`, but only if you trust that version |

`~/Library/Logs/agent-sign-desk.log` has one `update:` line for each step.

When `./install.sh --mac` finds a pinned file that does not verify HEAD, that file stays, and the script
shows a warning. `--repin` pins the `allowed_signers` of a HEAD that you trust. "Replace a key" in
[../docs/operations.md](../docs/operations.md#replace-a-key) says how to add or revoke a key.

### The command line

From the root of the source, `./install.sh --mac` builds and installs the app, and starts the LaunchAgent
`agent-sign.desk`. The program is then `~/.local/bin/agent-sign-desk`. To get the link for `pair`, run
`sudo agent-sign pair` on the relay's machine.

| Command | What it does |
|---|---|
| `agent-sign-desk pair` | Asks for the link, registers the keys as device `mac-desk`, and makes the Mac keys that are missing |
| `agent-sign-desk list` | Lists the paired relays and the keys |
| `agent-sign-desk try` | Opens the approval window with a sample, and signs nothing |
| `agent-sign-desk show` | Shows the window of the running desk |
| `agent-sign-desk trust SHA256:<fp> <name>` | Names a host key |
| `agent-sign-desk update` | Shows the version and the state of every part |
| `agent-sign-desk phone` | Shows how the iPhone gets a new version |

To sign every commit with the YubiKey and never the phone, run this on the relay's machine:

```bash
SSH_AUTH_SOCK=/run/agent-sign/agent.sock ssh-add -L | grep ' yubikey-yk-git$' > ~/.local/state/agent-sign/yk-git.pub
git config user.signingkey ~/.local/state/agent-sign/yk-git.pub
git config --unset agent-sign.prefer
```

The command `pair` asks for the link and does not show it. A script can give the link on stdin. Do not put it in the
arguments: other programs can read them.

`agent-sign-git-setup` on the relay's machine sets `agent-sign.prefer` to those of `yk-git,mac-git,git` that the relay
lists, when it lists more than one. Then each of these devices gets each git request.

The desk keeps its state (paired relays, keys, host pins, the transport key, the device name, the
icons) in `~/.config/agent-sign/desk`, mode `0700`. `$AGENT_SIGN_DESK_HOME` sets another folder for tests.
The keys in it work only on this Mac.

`pair` registers the YubiKey keys in the agent (if it is plugged in) and the Mac's own keys (made once).
`--no-yubikey` and `--no-enclave` leave either out. `--device <name>` sets the name of this Mac, `mac-desk` by
default. A Mac key needs Touch ID for each signature. With `--allow-password`, the login password can use the key
when Touch ID cannot be used, for the whole life of the key. `list` shows which kind a key is.

`forget <relay>` does the same as **Remove…** in the window. `app/desk/install.sh --remove` stops the desk and
removes the LaunchAgent, the app, and the command. The pairing files stay. Add `--dry-run` to print the steps only.

`DeskTests` runs against a real `ssh-agent` with a software key, and against the real relay with
`AGENT_SIGN_RELAY_BIN` and `AGENT_SIGN_GIT_BIN` set.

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
| `AGENT_SIGN_PROFILE_APP`, `AGENT_SIGN_PROFILE_SERVICE`, `AGENT_SIGN_PROFILE_CONTENT` | no | Xcode makes them | The name or UUID of the App Store profile of the app and of each extension. Set all three or none. |
| `AGENT_SIGN_PRIVACY_URL`, `AGENT_SIGN_SUPPORT_URL` | for `archive` | | The `https` pages behind the privacy and support links in the app's settings |
| `AGENT_SIGN_PUSH_GATEWAY`, `AGENT_SIGN_PUSH_GATEWAY_KEY` | no | no push service | The host name of the publisher's push service, and its public key as `<key ID>:<b64 key>`. Set both or none. With both, the app declares in its privacy manifest that it collects a device ID. |
| `AGENT_SIGN_APPLE_ID` | for `upload` | | The number of the app in App Store Connect (App Information, Apple ID) |

None of these is a secret. Never put a key, an issuer ID, or a password in this file.
Make the file, and put your own values in it:

```bash
mkdir -p ~/.config/agent-sign
cp app/build.env.example ~/.config/agent-sign/build.env
```

Then run `./install.sh --phone` from the root of the source. It checks the tools, builds, and installs on
`AGENT_SIGN_DEVICE`.

`./install.sh --phone` runs `app/build.sh install`. All commands of `build.sh`:

| Command | What it does |
|---------|--------------|
| `app/build.sh` | Signed build for a generic iOS device |
| `app/build.sh install` | Signed build, then the install on `AGENT_SIGN_DEVICE` |
| `app/build.sh sim` | Unsigned simulator build. With no settings file, it uses `build.env.example`. |
| `app/build.sh ui` | The UI tests in the simulator `AGENT_SIGN_SIMULATOR` (default `iPhone 17`) |
| `app/build.sh ui-build` | Only builds the UI tests |
| `app/build.sh ui-test <dir>` | Runs the UI tests from the products folder of `ui-build`, without a build |
| `app/build.sh package <dir>` | Signed build at low priority. Writes `<dir>/AgentSign.app`. The desk uses it. |
| `app/build.sh deploy <app>` | Installs a built app on `AGENT_SIGN_DEVICE` |
| `app/build.sh archive <dir>` | Build for the App Store. Writes `<dir>/AgentSign.ipa` and `<dir>/build.json`. It sends nothing. |
| `app/build.sh archive-check` | The same build, unsigned, with `build.env.example` |
| `app/build.sh check <app or ipa> [--unsigned]` | Runs `check-app.sh` with your settings |
| `app/build.sh upload <ipa>` | Checks the package, then sends it to App Store Connect. In CI, only the workflow `app-store` can use it. |
| `app/build.sh upload-xcode <dir>` | Checks the package of `archive`, then sends its archive with the account in Xcode. It needs no key, and it always stops in CI. |

`app/build.sh --help` lists the exit codes. The last line on stderr after a failure is the reason.

- The script needs XcodeGen (`brew install xcodegen`). Extra arguments of `build`, `install`, `sim`, and
  `package` go to `xcodebuild`, for example `app/build.sh build -configuration Release`.
- The first signed build registers the App Group and the bundle IDs with your team.
- Debug and Release use Apple's sandbox for push. Only the configuration `Store`, which `archive` uses,
  has production push.
- The app is for the iPhone only, not for the iPad or the Mac.
- An app from Xcode stops when its provisioning profile ends, one year with a paid account. Install it
  again before that. The keys stay on the phone.

### For the App Store, with the account in Xcode

For Agent Sign itself, the workflow `app-store` does this on GitHub: see
[../CONTRIBUTING.md](../CONTRIBUTING.md#upload-to-the-app-store). The steps here are for your own copy.

You make no certificate, no profile, and no key. Use a second settings file, so your daily app stays as it is.

1. In Xcode, open Settings, Accounts, and sign in to your team.
2. Copy `app/build.env.example` to `~/.config/agent-sign/store.env`.
3. In that file, set the team, the bundle ID of the store app, and the two pages. Set no `AGENT_SIGN_PROFILE_*`.
4. Build the app: `AGENT_SIGN_BUILD_ENV=~/.config/agent-sign/store.env app/build.sh archive ~/agent-sign-store`.
   The first time, this also registers the bundle IDs.
5. In App Store Connect, make the app record for that bundle ID. The upload needs it.
6. Send it: `AGENT_SIGN_BUILD_ENV=~/.config/agent-sign/store.env app/build.sh upload-xcode ~/agent-sign-store`.
   The question names the bundle ID. Type the build number to agree.

Before the signed release commit, put `AGENT_SIGN_RELEASE=1.0.0` in front of `archive` to set the version by hand.
Apple wants a higher build number for each upload of a version. When the history got shorter, set `AGENT_SIGN_BUILD`.

A real upload to Apple with these two steps worked on 2026-12-28. The tests use stand-ins for Xcode.

With two copies of the app on one iPhone, scan the pairing code inside the app. A pairing link can open the other copy.

`archive` needs Xcode 26, a release version, and a clean checkout with its whole history. It can make bundle
IDs, the App Group, certificates, and profiles in your developer account. It writes three things:

- `AgentSign.ipa`: the package that passed `check-app.sh`, with its signature for the App Store.
- `AgentSign.xcarchive`: the archive that the package comes from. It has a development signature.
- `build.json`: the versions, and the hashes of the other two.

`upload-xcode` does not send `AgentSign.ipa`. Xcode exports the kept archive again, and sends the result:

- **The same:** the archive, the version, the build number, and the export options. Only the destination differs.
  The script stops when a hash is not the one in `build.json`.
- **Not the same:** the signature and the hash of the package. Xcode can also use a newer certificate or profile.
- **Not checked:** the package that Xcode sends. Xcode gives no copy of it before the upload.

To send the checked file itself, use `upload` with a key. After exit code 46, look in App Store Connect before
you try again.

### For TestFlight

Agent Sign Desk does these steps for you
([../docs/operations.md](../docs/operations.md#the-iphone-app-through-testflight)). By hand:

- With the three `AGENT_SIGN_PROFILE_*` settings, `archive` needs Xcode 26, an Apple Distribution identity, and
  profiles that work for more than 7 days.
- It also needs the two pages, a commit with a release version, and a clean checkout with its whole history.
- The build number is `<commits>.<rebuild>`. `AGENT_SIGN_REBUILD` sets the part after the period. For a
  tree with no history, `AGENT_SIGN_BUILD` sets the whole number.
- `upload` needs `AGENT_SIGN_ASC_KEY_ID`, `AGENT_SIGN_ASC_ISSUER`, and `API_PRIVATE_KEYS_DIR`, the absolute
  path of the folder with `AuthKey_<key ID>.p8`. At a terminal, you type the build number to agree.
  `AGENT_SIGN_UPLOAD_SHA256` with the hash of the file does the same for a program.
- After exit code 44, try again with the same file. After 43 with `altool gave no answer`, the result is
  not known: look in App Store Connect first.
- Exit code 0 with an empty `delivery_id` means that the upload worked, but Apple's tool gave no ID.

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
| `Gateway/` | The privacy manifest of the app in a build with a push service. `App/` has the one for a build without it. |
| `desk/` | The scripts and files that bundle and install Agent Sign Desk. |
| `ui/`, `tools/`, `UITests/` | The checks of the screens. See [Pictures of the screens](#pictures-of-the-screens). |
| `build.sh`, `check-app.sh` | Build, install, check, and upload the iPhone app. |

## Tests

```bash
app/AgentSignCore/Tests/run.sh
```

This runs `AgentSignCoreTests` and `AgentSignDeskTests` (the updates). `app/desk/check.sh` runs them,
makes and checks the pictures of the Mac samples, and builds the app for the simulator.

### Pictures of the screens

A sample is one state of a screen with invented data. Only debug builds have the samples, and on the
iPhone only the simulator build. `SampleState.swift` lists every state, and says if the state may show
Approve. To add a sample, make a subclass of `SampleSet` in a file of its own: no list must change.

| Command | What it does |
|---|---|
| `app/ui/check.sh quick desk.` | Checks the Mac states that start with `desk.`, and writes them as PNG files |
| `agent-sign-desk gallery desk.ready` | Shows one sample on the screen (debug build) |
| `app/build.sh ui` | Tests the iPhone samples in the simulator: pictures, buttons, and the accessibility audit |
| `app/ui/simulator.sh <name>` | Makes a new simulator that does not start many services of iOS. `parts.sh` uses it |
| `app/ui/parts.sh <products> <results> <part> [<part>]` | Runs one or two parts of the UI tests at the same time, each on a simulator of its own, as CI does |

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
