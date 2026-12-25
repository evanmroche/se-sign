# Operate Agent Sign

This guide is for the person who runs Agent Sign. It says how to install it, update it, keep it
healthy, and recover after a loss. The examples use these names. Replace them with yours.

| Name | Example |
|------|---------|
| Relay name | `build-vm` |
| Relay URL | `https://signer.example.com` |
| Reverse proxy, as the relay sees it | `10.0.0.2` |
| Relay machine, as the SSH server sees it | `10.0.0.30` |
| User that the agent runs as | `agent` |
| Devices | `iPhone`, `mac-desk` |

Contents:

- [First install](#first-install)
- [Update](#update)
- [The iPhone app through TestFlight](#the-iphone-app-through-testflight)
- [Go back to an earlier release](#go-back-to-an-earlier-release)
- [Backup and restore](#backup-and-restore)
- [A second way in](#a-second-way-in)
- [Where each key is trusted](#where-each-key-is-trusted)
- [Lost phone, Mac, or YubiKey](#lost-phone-mac-or-yubikey)
- [Replace a key](#replace-a-key)
- [Remove access](#remove-access)
- [Monitoring and logs](#monitoring-and-logs)
- [Troubleshooting](#troubleshooting)
- [Uninstall](#uninstall)

## First install

You need these before you start:

- A Mac with a checkout of the source: `git clone https://github.com/evanmroche/agent-sign.git`. Every part
  builds from source.
- A Linux server with systemd, where the agent runs, and a user for the agent. For a relay on a Mac, see
  "macOS" in [relay/README.md](../relay/README.md#macos).
- An https name for the relay that your devices can reach. Use a private network such as Tailscale.
- The IP address from which the reverse proxy calls the relay. It is `127.0.0.1` when the proxy runs on the
  same server.

Do the parts in this order. Steps 1 to 7 bring you to the first approved request.

1. **Tools.** On the Mac, install Xcode and XcodeGen. On the server, install git, Go, the OpenSSH client, curl,
   and `qrencode`. With `qrencode`, the relay shows a code that the iPhone can scan. On Debian 13,
   Ubuntu 24.04, or newer: `sudo apt install git golang-go openssh-client curl qrencode`. On an older system,
   leave out `golang-go`, and install Go from [go.dev/dl](https://go.dev/dl/).
2. **iPhone app.** Copy `app/build.env.example` to `~/.config/agent-sign/build.env` and put in your values. Run
   `./install.sh --phone`. Open the app. Its setup has four steps: **Make your keys**,
   **Connect your server**, **Choose banners**, and **Connect your agent**. Make the keys now.
3. **Mac app, optional.** Run `./install.sh --mac`. The window opens with its setup: **Make or add keys**,
   **Connect your server**, **Try it**, and **Connect your agent**. Make the keys now.
4. **Relay.** On the server, build the relay, give it an https address, and run `install.sh`. With Tailscale on the
   server and on your devices, `tailscale serve` prints the address:

   ```sh
   git clone https://github.com/evanmroche/agent-sign.git
   cd agent-sign
   relay/deploy/build.sh
   sudo tailscale serve --bg --https=443 http://127.0.0.1:7443
   cd relay/dist/agent-sign-*
   sudo ./install.sh build-vm https://signer.example.com 127.0.0.1 agent
   sudo agent-sign health                                   # prints ok
   ```

   The four values are the name of the relay, its https address, the IP address of the proxy, and the user of
   the agent. To build on another computer, or to use Caddy, see
   [relay/README.md](../relay/README.md#install-on-a-linux-server).

5. **Check the path to the relay.** From another machine on the private network:

   ```sh
   curl -s https://signer.example.com/v1/requests
   ```

   `{"error":"unauthorized","protocol":1}` is the right answer. "Troubleshooting" explains the others.
6. **Pair.** Run `sudo agent-sign pair` on the server, once for each device. On the iPhone, scan the code or
   open the link. On the Mac, click **Pair a relay…** and paste the link. Compare the name and the address,
   then choose **Pair**. After that, the page of the relay shows its **Relay ID**. It must be the `rk` that
   `pair` printed.
7. **Connect the agent.** On the server, become the user of the agent with a new login. `install.sh` added this user
   to the group `agent-sign`, and a new group counts only after a new login. The app shows the same steps:

   ```sh
   sudo -iu agent
   echo 'export SSH_AUTH_SOCK=/run/agent-sign/agent.sock' >> ~/.profile
   . ~/.profile
   agent-sign-git-setup
   cd "$(mktemp -d)" && git init -q && git -c user.name=Test -c user.email=test@example.com commit --allow-empty -S -m "Test"
   ```

   The last line makes a signed commit in a new folder, so the first request comes to your devices. Without push,
   keep the app open. The request waits for 60 seconds. Then restart the agent.

   `bash` does not read `~/.profile` when `~/.bash_profile` or `~/.bash_login` exists, and `zsh` reads
   `~/.zprofile`. Put the `export` line there in that case. For an agent that runs as a service, put
   `Environment=SSH_AUTH_SOCK=/run/agent-sign/agent.sock` into its unit. `ssh-add -l` lists the paired keys when all
   is well.
8. **Push.** Do the steps in [relay/README.md](../relay/README.md#push). Then turn on banners for this relay:
   in the setup, or later with **Turn on…** on the page of the relay.
9. **Install the public keys.** Until then, servers and GitHub do not accept what you approve. On the iPhone,
   **Install the keys** has the steps for each key. On the Mac, open a key on the page **Keys** and click
   **Copy public key**. "Where each key is trusted" lists all places.
10. **SSH access for a chosen time, optional.** Install the unlock helper and the session cap
    ([contrib/README.md](../contrib/README.md)).
11. **Second way in.** Make sure that you can reach every server without Agent Sign. See
    "A second way in".
12. **Backup and monitoring.** Set up both. See the sections below.

## Update

The relays go first, then the desk, then the iPhone. A new relay works with the apps of the release
before it. Read [CHANGELOG.md](../CHANGELOG.md) before each update.

### Everything, from the desk

Agent Sign Desk keeps each relay, itself, and the iPhone app on the same release:

```sh
agent-sign-desk update                 # one line for the system, and one row for each part
agent-sign-desk update now             # look for a release, and update every part
agent-sign-desk update retry <part>    # try one part again: a relay's name, desk, or iphone
```

- The desk must run. When it does not, it takes the request at its next start.
- Two switches are in the settings of the desk, under **General**, **Updates**. With **Check for updates
  automatically**, the desk looks for a release each 6 hours. It is on by default. When it is off, only
  **Check now** and `update now` contact the source.
- With **Install updates automatically**, the desk updates every part by itself. It is off by default.
- When it is off, the desk builds its own next version in advance. The menu bar icon then shows a small sign,
  and the menu has **Install update** with the version. A click replaces the app at once and updates the other
  parts. The relays build on their own machine, so they take some minutes.
- The page **Updates** in the window shows the same state. **Update everything** there does the same as
  `update now`, and **Try again** in a row does the same as `update retry <part>`.
- An open request, an open card, or a key change goes first.

What each part needs once:

| Part | What it needs |
|------|---------------|
| Linux relay | Automatic updates on: `sudo agent-sign-update enable <commit>` on that server ([relay/README.md](../relay/README.md#automatic-updates-linux)). The desk shows the command. |
| Relay on this Mac | Go, the LaunchAgent, and a local URL: `agent-sign-desk local <relay> http://127.0.0.1:7443` |
| Desk | An install with `./install.sh --mac` |
| iPhone, from Xcode | Xcode, XcodeGen, an Apple Development identity, and `AGENT_SIGN_DEVICE` in `build.env`. The iPhone must be connected and unlocked. |
| iPhone, from TestFlight | See "The iPhone app through TestFlight" |

How it goes on after a problem:

| What you see | What happens next |
|--------------|-------------------|
| A part is away, or a step failed | The desk tries again after 5 minutes, then twice as long each time, up to 6 hours |
| A relay did not keep the release, or refused it | The desk does not ask again for that release. Read the reason, then run `enable` with the commit on that server. |
| The relay on this Mac went back | It stays on the old release until you use `update retry`, or until a newer release |
| `Asked to check for the update` after a retry | A relay starts its updater at most once in 10 minutes. The row can stay for up to 11 minutes. |
| `Checking for a newer release` | The relay runs a commit that the desk does not know yet |
| `has a development build` | The desk does not replace a build that you made by hand. `update retry` replaces it. |
| `cannot read the state of its updater` | Run `sudo agent-sign-update now` on that server. The check writes the state again. |
| `The battery is at N%` | The desk builds no iPhone app on battery below 30% |

The iPhone app from Xcode stops when its provisioning profile ends. The desk builds it again 14 days
before that. For a profile of a free account, it does so after half of its life. The built app waits in
`~/.config/agent-sign/desk/iphone` until the iPhone is there.

### By hand

| Part | How |
|------|-----|
| Linux relay | Build the bundle from the release commit, copy it, and run the same `install.sh` command as before. It keeps the config, the relay's key, and the pairing. |
| Linux relay with automatic updates on | `sudo agent-sign-update now` |
| Mac relay | `git pull --ff-only && ./install.sh --relay` in the clone |
| Desk | `git pull --ff-only && ./install.sh --mac` in the clone |
| iPhone app | `git pull --ff-only && ./install.sh --phone` in the clone |

Check each relay (with no `sudo` on a Mac):

```sh
agent-sign version            # the new release and commit
sudo agent-sign health        # ok
sudo agent-sign devices       # the same devices and keys as before
```

Then lock the phone and make a request. The notification must come, and **Approve** must work.

### What gets installed

The updaters look only at the newest commit of the branch. All of these must be true:

- Its subject starts with `Agent Sign release: ` and has text after it.
- It follows the installed commit. When the branch was rewritten, the check fails.
- A key in the pinned `allowed_signers` signed it with SSH. The updaters never use the file of the
  clone for this.
- No later commit removed that key. So a revoked key cannot sign a release.

A signed newest commit with another subject is `not a release`. That is no error. It hides an older
release below it, so keep the release as the newest commit until every part has it. An unsigned newest
commit is a failed check.

After an install, the `allowed_signers` of the release becomes the pinned file. So the keys change only
through a release that a trusted key signed, or by your hand (see "Replace a key").

Whoever controls the remote can hold updates back, and can offer any newer release that you signed.
Protect `main` against force pushes. [CONTRIBUTING.md](../CONTRIBUTING.md#make-a-release) has the steps
to make a release.

### The session cap and the unlock helper

No updater touches these scripts. Install them again after a release that changes `contrib/`.

1. On each SSH server, from the `contrib` folder of the release:

   ```sh
   sudo install -m 0755 host/agent-sign-session-cap /usr/local/sbin/
   sudo install -m 0644 host/agent-sign-session-cap.service host/agent-sign-session-cap.timer /etc/systemd/system/
   sudo systemctl daemon-reload
   sudo agent-sign-session-cap --dry-run
   ```

   The last command must exit with 0 and print no warning.
2. On the relay machine, install `vm/agent-sign-unlock`, `vm/agent-sign-lock`, and
   `vm/50-agent-sign.conf` again. Keep your own `HostName`, `User`, and `Port` in the stanza.
3. Test: `agent-sign-unlock`, then `ssh server true`, then `agent-sign-lock`.

## The iPhone app through TestFlight

The desk can send the app to TestFlight in place of an install with a cable. The upload is always yours:
it needs your key, and Touch ID for each upload. No command submits the app to the App Store.

### Set it up

1. On the Mac, install Xcode 26 or later. Make an Apple Distribution certificate, three App Store
   provisioning profiles (the app, `.service`, and `.content`), and an app record in App Store Connect.
2. Put the three profiles and the app's number in `~/.config/agent-sign/build.env`. The keys are in
   [app/README.md](../app/README.md#build-and-install-on-the-mac).
3. Make an API key in App Store Connect and download the `.p8` file. In the settings of the desk, open
   **iPhone app**, choose **TestFlight**, and click **Add upload key…**. Or run at a terminal:

   ```sh
   agent-sign-desk phone key AuthKey_ABC123DEFG.p8    # asks for the issuer ID
   agent-sign-desk phone channel testflight
   ```

   The desk seals the key with the Mac's Secure Enclave. Then delete the `.p8` file.
4. Check that the relay can use Apple's production push. See "Push" in
   [relay/README.md](../relay/README.md#push).

### Send a release

1. Run `agent-sign-desk update now`. The desk builds and checks the app, and keeps it. This sends
   nothing. The clone needs its whole history, because the number of commits is the build number.
2. When the iPhone row says that the build is ready, click **Send to TestFlight…** and confirm with
   Touch ID. `agent-sign-desk phone upload` does the same. The desk must run.
3. When the row says that the build is in TestFlight, open TestFlight on the iPhone and tap **Update**.
4. Open Agent Sign once. Each relay then gets the new push address and the notification key. The first
   time, no banner comes before that.

**The first time, install over the app from Xcode. Never delete that app.** Its pairings and trusted hosts
go with it, and its keys can go too.

`agent-sign-desk phone` shows the channel, the key, and the state. `phone channel xcode` goes back to the
install with a cable.

### Know this

- A TestFlight build works for 90 days. The desk builds the same release again with a new number 14 days
  before the end. You then send it as above.
- After an upload, iOS picks the time of the install, also while a request is open.
- **Send without asking** in the settings sends each release with no click. A program that runs as you on
  the Mac could then also use the key. Only the window can turn it on, after Touch ID. A new key turns it off.
- The desk can ask Apple about a build for 20 minutes after the upload. After that, the row says
  `Sent to Apple`. Open TestFlight to see the build.
- **A lost or old upload key:** run `agent-sign-desk phone key --remove`, and revoke the key in App Store
  Connect. Then add a new one.
- The setting is in `~/.config/agent-sign/desk/phone-delivery.json`. When the desk cannot read the file, no
  iPhone step starts. Correct it, or delete it to go back to Xcode.
- The desk warns 30 days before the certificate or a profile ends. Renew it, and install it on the Mac.
- After `Apple did not finish its check in 24 hours`, `update retry iphone` asks Apple once more. Then the
  desk builds the release again with the next number.

## Go back to an earlier release

| Part | How |
|------|-----|
| Linux relay, after `install.sh` | `sudo ./install.sh --rollback` in the bundle folder |
| Linux relay, after an automatic update | `sudo agent-sign-update rollback`. It skips that release and waits for a newer one. |
| Mac relay | Check out the earlier commit and run `./install.sh --relay` |
| Desk | Check out the earlier commit and run `./install.sh --mac`. After an update that the desk installed itself, it goes back alone when the new app crashes 3 times at its start. |
| iPhone app | Check out the earlier commit and run `./install.sh --phone`. In TestFlight, install the earlier build. Then open the app once. |

- With automatic updates on, the next check can install the newest release again after a manual
  rollback. Run `sudo agent-sign-update disable` first.
- `agent-sign-update rollback` can go back only when the last update was an automatic one. After
  `install.sh`, use `install.sh --rollback`.
- A relay stops with `unknown field` when its config has a field that is newer than the relay. So add a
  new field only after the new relay runs well, and take it out before you go back.
- When an update fails for that reason, the updater's own rollback fails too. `agent-sign-update status`
  then says `The roll back had a problem too.` Remove the field. Then run
  `sudo systemctl reset-failed agent-sign && sudo systemctl restart agent-sign`.

## Backup and restore

### What to back up

| What | Linux | macOS |
|------|-------|-------|
| The relay's identity and devices | `/var/lib/agent-sign/relay.key` and `pairing.json`, always together | the same files in `~/.local/state/agent-sign/` |
| The config | `/etc/agent-sign/` | `~/.config/agent-sign/config.json` |
| The APNs key | `/etc/agent-sign/apns.p8`, and `apns-sandbox.p8` if you have it | `~/.config/agent-sign/apns.p8` |

**The backup is a secret.** Whoever has `relay.key` can act as your relay. Whoever has `apns.p8` can
send notifications to your app. `pairing.json` holds the keys that seal the notifications. None of them
can sign a login or a commit.

You cannot back up the signing keys. They exist only in the iPhone, the Mac, or the YubiKey. That is
why you need a second device or a second way in.

Make the backup while the relay runs, on Linux:

```sh
sudo sh -c 'umask 077; tar -C / -czf /root/agent-sign-backup.tgz --exclude=etc/agent-sign/update etc/agent-sign var/lib/agent-sign'
```

On a Mac:

```sh
(umask 077; tar -C ~ -czf ~/agent-sign-backup.tgz .config/agent-sign/config.json .local/state/agent-sign/relay.key .local/state/agent-sign/pairing.json)
```

Add `.config/agent-sign/apns.p8` on a Mac with push. Move the file to an encrypted place and delete the
copy on the machine. Make a new backup after you pair or unpair a device, and after a key change.

### Restore on a Linux server

1. Stop the old relay, if it still runs. Two relays with one identity confuse the devices.
2. Unpack the backup on the new server, then install the relay. `install.sh` keeps the config, and
   systemd gives the files to the right user:

   ```sh
   sudo tar -C / -xzpf agent-sign-backup.tgz
   sudo ./install.sh build-vm https://signer.example.com 10.0.0.2 agent
   ```

3. Point the relay's https name at the new server.
4. Check it: `sudo agent-sign health`, then `sudo agent-sign devices`.
5. **Compare the list with the devices that you have now.** A device that you unpaired after the
   backup is back. Unpair it again.
6. On each device, send the keys again, because a key change after the backup is lost. On the
   iPhone: open the relay, then **Send keys again**. On the desk: `agent-sign-desk key sync`.
7. Turn automatic updates on again, if you use them.

### Restore on a Mac

Unpack the backup in your home folder, run `./install.sh --relay`, and do steps 3 to 6 above.

### relay.key is lost and there is no backup

The relay does not start, and the journal says that `relay.key` is missing. A new key is a new
identity, so each device must pair again:

```sh
sudo systemctl stop agent-sign
sudo rm /var/lib/agent-sign/pairing.json
sudo systemctl start agent-sign
```

On each device, remove the old relay first. On the iPhone, open the relay and tap **Remove** with its name.
On the Mac, open it on the page **Relays** and click **Remove…**. Then run `sudo agent-sign pair` and open
the link. The signing keys stay the same, so you change nothing on servers or GitHub.

## A second way in

Agent Sign can fail: a broken phone, a dead relay, no internet. Do not let it be the only way to your
servers.

- Keep one more login for each server that does not use Agent Sign. Examples are a second hardware key,
  or the console of your hosting provider.
- Do not store that key on a machine where agents run.
- Pair a second device (the iPhone and a Mac), and install the public keys of both.
- For git, keep at least two signing keys in `allowed_signers`. Then one lost key does not block
  your releases.
- Test the second way in after each change, and at least twice a year.

## Where each key is trusted

A pairing gives the relay a device's public keys. It gives no access by itself. Access comes from
the places in this table, so these are the places to change when a key is lost or new.

| Key | Places |
|-----|--------|
| `login`, `login-<label>`, `mac-login`, `yk-login` | `authorized_keys` on each server. GitHub, "Authentication keys". `LOGIN_FP_FILE` of the session cap. |
| `git`, `git-<label>`, `mac-git`, `yk-git` | GitHub, "Signing keys". The `allowed_signers` file of each repo that has one. `user.signingkey` in git configs (`agent-sign-git-setup` writes it). |
| `ssh-ca`, `ssh-ca-<label>`, `yk-ca` | The `cert-authority` line in `authorized_keys`. The fingerprint in `/etc/agent-sign/ca.fp`. |
| Any `yk-` key | Look in all of these places. One YubiKey key can sign both logins and commits. |

For this repo, the updaters hold a pinned copy of `allowed_signers`. It is in
`/etc/agent-sign/update/allowed_signers` on a Linux relay, and in
`~/.config/agent-sign/desk/allowed_signers` on the Mac.

## Lost phone, Mac, or YubiKey

Do the steps in this order. The first steps stop the most.

1. **Unpair the device on each relay.** Its requests fail at once, and the relay refuses its calls:

   ```sh
   sudo agent-sign devices
   sudo agent-sign unpair "iPhone"
   ```

   When the command says that it could not save, free disk space and run it again.
2. **Take away its trust.** Remove its keys from every place in the table above.
3. **End open sessions.** A certificate that was signed before stays valid until its end time, 8
   hours at most. Removing the `cert-authority` line stops new logins at once. It does not end an
   open connection. On the relay machine, run `agent-sign-lock` as the agent user. On the server, list
   what is left and end it:

   ```sh
   sudo ss -tnp state established '( sport = :22 and dst 10.0.0.30 )'
   sudo kill <pid>
   ```

4. **Look for signs of use.** Read the journal of the relay for requests that you did not make.

Then do the part for the device:

**iPhone.** Mark it as lost in Apple's Find My, and erase it. The signing keys need your face for
each use, and they do not leave the phone. A new iPhone has new keys, also after a restore from a
backup:

1. Install the app and create the keys.
2. Make sure that you unpaired the old phone. When both have the same name, the relay else answers
   `device name iPhone is taken by another device`.
3. Pair each relay, and install the new public keys.

**Mac.** Unpair `mac-desk` and remove the `mac-` keys. When a relay ran on that Mac, its `relay.key`
is lost too. Remove that relay on every device. Copies of `~/.config/agent-sign/desk` do not work on
another Mac, because its keys load only in the Secure Enclave of the old one. Pair the new Mac as a
new device.

**YubiKey.** Remove the `yk-` keys from every place. Then remove them from the desk:

```sh
agent-sign-desk key remove yk-git --confirm yk-git
```

Do the same for `yk-login` and `yk-ca`. The desk does not remove its last key while a relay is
paired. In that case, make a Mac key first (`agent-sign-desk key new git`).

**The relay machine, when somebody else had root on it.** That person had `relay.key` and could read
each request. They could not sign without your approval. Remove what your approvals gave: check
`authorized_keys`, cron, and units on the servers that agents used. Build a new machine, do not
restore `relay.key`, remove the relay on each device, and pair again. Make a new APNs key too.

## Replace a key

Replace a key when it is lost, after a change of your Face ID enrolment, or when you change devices.

### With both keys valid for a time

This is the safe way, and it needs no gap. A label makes a second key of the same kind.

1. Make the new key. On the iPhone: **New key…**, then the kind and a label, for example `2027`. The
   key is `git-2027`. On the desk: **New Mac key…**, or `agent-sign-desk key new git 2027`.
2. Add its public key to every place in "Where each key is trusted".
3. Use it. For git, set `user.signingkey`, because `agent-sign-git-setup` takes only the key `git`:

   ```sh
   git config --global user.signingkey "key::$(SSH_AUTH_SOCK=/run/agent-sign/agent.sock ssh-add -L | grep ' iphone-agent-sign-git-2027$')"
   ```

   When `git config agent-sign.prefer` prints a list, it wins over `user.signingkey`. Then set it too:
   `git config --global agent-sign.prefer yk-git,git-2027`.

   For certificates, set `CA_KEY=ssh-ca-2027` in `/etc/agent-sign/unlock.conf`.
4. Test it.
5. Remove the old key from every place, then delete it on the device.

### All keys of the iPhone at once

A new Face ID enrolment makes the signing keys unusable. **Replace all keys…** in the settings makes new keys with
the same names, and then destroys the old ones. The relays get the new public keys at once. Servers and
GitHub do not.

1. Open the settings, tap **Replace all keys…**, and type `replace`.
2. Install the new public keys in every place. Until then, the phone cannot log in anywhere. **Install the
   keys** on the first screen has the steps.
3. On each machine with git, run `agent-sign-git-setup` again. On a Mac, also make `agent.env` again,
   if you use it.

### A key that signs Agent Sign releases

The updaters trust a new key only after a release that an old key signed.

**Add a key:** add its line to `allowed_signers`, and make a release that an old key signs. After
the update, the new key counts. Keep the old key in the file until every relay and desk has that
release.

**Revoke a key:** delete its line, and make a release that a key that stays signs. Do not use
`valid-before`, because the signer chooses the commit date.

**Revoke at once on one relay:** delete the line from `/etc/agent-sign/update/allowed_signers`, or run
`sudo agent-sign-update disable`. On the Mac, turn off **Install updates automatically**.

**All old keys are gone:** pin again by hand, for a commit that you trust and that the new key
signed:

```sh
sudo agent-sign-update enable <commit>      # each Linux relay
./install.sh --mac --repin               # the Mac, with that commit checked out
```

### The APNs key

Make a new key in your Apple account, put it in place of `apns.p8`, change `key_id` in the config,
and restart the relay. When push works, revoke the old key. A new key can cover the sandbox or
production only: see "Push" in [relay/README.md](../relay/README.md#push).

### The relay's name

Avoid a rename. The name is in the certificate principal and in the key ID. After a rename, change
`principals=` in each `cert-authority` line and `RELAY_NAME` in `session-cap.conf`. Then pair each
device again. `agent-sign health` lists the devices that still have the old name.

## Remove access

| To stop | Do this |
|---------|---------|
| One window now | `agent-sign-lock` on the relay machine, as the agent user |
| All certificate logins to a server | Delete the `cert-authority` line there, then end the open sessions |
| One device | `sudo agent-sign unpair <device>`, then remove its keys |
| Every device on a relay | `sudo agent-sign unpair` |
| One user of the relay's machine | `sudo gpasswd -d <user> agent-sign`, then end that user's sessions. An open session keeps the group. |
| Everything from one relay | `sudo systemctl disable --now agent-sign` |
| Updates | `sudo agent-sign-update disable`, and the setting in the desk |

An unpair on the relay does not remove the relay from the device. **Remove** on the page of the relay does
both, on the iPhone and on the Mac. `agent-sign-desk forget <relay>` does the same. When the relay does not
answer, the device shows the command to run there.

**After a window with root rights,** a session can have given itself lasting access. No time limit
takes that away. Check `authorized_keys`, cron, and systemd units on the server. Use a target user
with no root rights where you can.

## Monitoring and logs

### Health

`agent-sign health` prints `ok` and exits 0, or prints one line for each problem and exits 1. It finds
these problems:

- The relay does not run.
- An APNs key does not load: `push is off`, `push is off for builds from Xcode`, or `push is off for
  builds from TestFlight and the App Store`.
- The last push to a device failed, or Apple refused its token.
- `no banners for "<device>": the app has not sent its address`. Open the app, and turn on banners for this relay.
- `"<device>" runs a build from Xcode, and this relay has no sandbox key`.
- `pairing.json` does not hold the last change.
- The relay was renamed after a device paired.
- A config value that the app refuses.

It does not see the proxy, the https certificate, or your private network. Test those with the
`curl` command in "First install". A restart clears the push results, except for a token that Apple
refused.

This example checks the relay each hour and sends an ntfy message. Put your own topic in the script:

```sh
sudo tee /usr/local/sbin/agent-sign-health-alert >/dev/null <<'SCRIPT'
#!/bin/sh
/usr/local/bin/agent-sign health && exit 0
curl -sf -m 10 -d "Agent Sign on $(hostname): run agent-sign health" https://ntfy.example.com/my-topic >/dev/null
exit 1
SCRIPT
sudo chmod 0755 /usr/local/sbin/agent-sign-health-alert
sudo tee /etc/systemd/system/agent-sign-health.service >/dev/null <<'UNIT'
[Unit]
Description=Check the Agent Sign relay

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/agent-sign-health-alert
UNIT
sudo tee /etc/systemd/system/agent-sign-health.timer >/dev/null <<'UNIT'
[Unit]
Description=Check the Agent Sign relay each hour

[Timer]
OnBootSec=5min
OnUnitActiveSec=1h

[Install]
WantedBy=timers.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable --now agent-sign-health.timer
```

Set `ntfy_url` in the relay's config too. The relay then sends a message at once for too many
requests and for push that fails. Set `NTFY_URL` in `session-cap.conf` for the server side.

### Look at these each month

1. `sudo agent-sign-update status` on each relay: a warning, a skipped commit, or an old last check.
2. `sudo agent-sign devices`: only devices that you know.
3. `agent-sign-desk update` on the Mac: every part is up to date, and the iPhone app does not stop soon.
   An app from Xcode lasts one year with a paid account. A TestFlight build lasts 90 days.
4. The clocks. The relay refuses a device whose clock differs by more than 2 minutes. Run
   `timedatectl` on the server.
5. The backup: it is newer than your last pairing.

### Logs

| Part | Where |
|------|-------|
| Relay, Linux | `sudo journalctl -u agent-sign` |
| Relay updates, Linux | `sudo journalctl -u agent-sign-update` |
| Relay, Mac | `~/Library/Logs/agent-sign.log` |
| Desk | `~/Library/Logs/agent-sign-desk.log`. Update lines start with `update:`. |
| Session cap | `sudo journalctl -u agent-sign-session-cap` |
| iPhone | **History** in the app |
| Mac | The page **History** in the window |

The relay writes one line for each request, and never the data:

```
request id=<id> key=login device="iPhone" user=agent uid=1001 pid=4123 exe="" result=approved ms=6120
```

Other lines to know:

| Line | Meaning |
|------|---------|
| `result=refused(<reason>)` | The relay made no request, and no device was asked |
| `result=failed(client went away)` | The program that asked stopped before the answer |
| `approved, but the client did not get the reply` | You approved, but the program had gone |
| `http refused: <reason> from=...` | A call was refused. At most one line a minute for each reason. |
| `answer refused: id=...` | A device sent a signature or certificate that the relay does not accept |
| `push id=...` | A push failed, with the reason |
| `agent: left out N more lines for uid=U` | One user caused too many lines |

On a Mac, the install scripts cut a log over 5 MB to its last 1 MB. The relay and the desk do the same at
each start. Nothing cuts a log while its program runs.

## Troubleshooting

Start with `sudo agent-sign health` and `sudo journalctl -u agent-sign -n 50`.

### The relay

| Symptom | Cause and fix |
|---------|---------------|
| `cannot reach the daemon: ... permission denied` | Run the command with `sudo` |
| `cannot reach the daemon: ... no such file or directory` | The relay does not run. The journal says why. After a fix: `sudo systemctl reset-failed agent-sign && sudo systemctl restart agent-sign`. |
| `timeout_seconds is N. It must be from 10 to 70` | Change it in the config, then restart |
| `unknown field` | A typo in `config.json` |
| `relay.key is missing, but ... has paired devices` | See "Backup and restore" |
| `another agent-sign is running: it holds ...` | A second relay uses the same folder. Stop one of them. |
| `belongs to the user with uid N. Run serve as that user` | You ran `serve` as root. Use the unit, or `sudo -u agent-sign agent-sign serve` with the unit stopped. |
| `status=243/CREDENTIALS` in the journal | `/etc/agent-sign/apns.p8` is missing, but the drop-in asks for it. Put the key back, or delete `/etc/systemd/system/agent-sign.service.d/apns.conf` and run `systemctl daemon-reload`. |
| `agent-sign pair` says `the app would refuse the link` | Fix the name or the URL in the config |

### The path to the relay

`curl -s https://signer.example.com/v1/requests` from the private network:

| Answer | Meaning |
|--------|---------|
| `{"error":"unauthorized","protocol":1}` | All is well |
| `{"error":"source address not allowed"}` | `allow_from` does not have the proxy's address. The journal shows the address in `from=`. |
| `{"error":"not found"}` | The proxy changes the path |
| A redirect, a web page, or `502` | The proxy does not reach the relay, or it adds its own page |
| A TLS error or no answer | The https name, the certificate, or the private network |

### Pairing

| The app says | Cause and fix |
|--------------|---------------|
| `This link was used already, or is older than 10 minutes` | A newer link also replaces the one before it. Run `sudo agent-sign pair` again. |
| `already has a device named ...` | An older device has that name. Run `sudo agent-sign unpair <name>`, then use the same link. You can also type another name for the new device. In a terminal on the Mac: `--device mac-2`. |
| `Another device on ... already has this key` | Two devices have a key with one name. Delete it on one of them, or use a label. |
| `has 4 devices already` | Unpair one |
| `The pairing was not confirmed` | Something between the device and the relay changed the keys. Run `sudo agent-sign unpair`, which removes every device. Find the cause, then pair each device again. |
| `runs a newer Agent Sign` | Update the app on this device |
| `You already paired another relay named ...` | Remove the old relay on the device first |
| `Another computer answered` | Something between the device and the relay changed the answer, for example a login page or a redirect |

### No notification, or no card

| Symptom | Cause and fix |
|---------|---------------|
| `apns: off, no apns block in the config` | Do the "Push" steps in `relay/README.md` |
| `BadDeviceToken` in health or the journal | The token is not for that environment, or `topic` is not the app's bundle ID. Check `topic`, then open the app. |
| `BadEnvironmentKeyIdInToken`, `BadEnvironmentKeyInToken`, `has no sandbox key` | The APNs key covers the other environment. A build from Xcode needs the sandbox. TestFlight and the App Store need production. See "Push" in `relay/README.md`. |
| `push to device ... is off since ...` | Open the app. When the line stays, check the `apns` block, then pair the device again. |
| `Cannot reach <relay>`, and the relay is on your Wi-Fi | On the iPhone: Settings, Agent Sign, Local Network |
| The banner says only `A request is waiting. Open Agent Sign.` | The iPhone was not unlocked since its restart. Unlock it once. |
| Push times out | A firewall blocks the APNs hosts on port 443 |
| `health` is `ok`, but the phone is quiet | Check that banners are on for this relay, then **Notifications** and **Time Sensitive** in the settings of the app, and Focus on the iPhone. When you are at the Mac, the phone waits 15 seconds on purpose. |
| The request is in the app, but no banner came | Push is off or late. Approve it in the app. |
| No card on the Mac | Look at the page **Relays** in the desk window. The relay must be **Connected**. A card shows only for a key that the desk holds. |

### Requests

| Symptom | Cause and fix |
|---------|---------------|
| `The clock of this device or of ... is wrong` | They differ by more than 2 minutes. Set the clock of the device and of the relay to automatic |
| `no longer knows this device` | It was unpaired, or the relay has another pairing now. Pair again. |
| `result=refused(rate limit for uid)` | One user made more than half of `rate.max` requests in the window. Look for an agent in a loop. Wait, or raise `rate.max`. |
| `result=refused(no candidate key can sign now)` | No paired device can sign now: the YubiKey is out, or the Mac is locked |
| `This key no longer works` | Your Face ID enrolment changed. See "Replace a key". |
| `Unknown host key` | The app does not know this server. Compare the fingerprint with those on the server: `for k in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf $k; done`. |
| `Not the key you trust for <name>` | The server has a new or a second host key, or another server uses the name. Compare before you trust it. |
| `has a new name` | Remove the relay on the device and pair it again, or put the old name back |
| `The clocks differ` | As for the clocks above |
| **Approve** stays gray | Read the warning to its end, and turn on its switch. For a long subject, open **Show all** first. |
| `Changes` says `Not shown` | The commit has too many changes, or the relay's machine runs an older `agent-sign-git`. The signature is still checked. |

### Git

| Symptom | Cause and fix |
|---------|---------------|
| `No access to the relay socket` | The user is not in the group `agent-sign`, or did not log in again. Restart the service that runs the agent. |
| `No relay socket at ...` | The relay does not run on this machine |
| `lists no iphone-agent-sign-git key` | Pair the phone first |
| `not approved (denied, expired, or failed)` | Nobody approved it in time, or somebody denied it. Run the command again. |
| Commits are signed, but not through Agent Sign | `gpg.format` is not `ssh`, or `SSH_AUTH_SOCK` points at another agent. On a Mac: `agent-sign-mac status`. |
| `Refused: the message has hidden control characters` | The message has characters that do not show, or joined emoji. Remove them. |

### Unlock and the session cap

| Symptom | Cause and fix |
|---------|---------------|
| `cannot make the control socket in /run/user/...` | Run `sudo loginctl enable-linger agent` once |
| `no flock` | Install the package `util-linux` |
| `ssh server` fails at once | There is no open window. Run `agent-sign-unlock`. |
| `Permission denied (publickey)` after an approval | The `cert-authority` line is wrong: the key, `principals=`, or `from=`. Or the server's clock is wrong. |
| A session ends after 15 minutes, but you picked a longer time | The cap cannot read the end time in the certificate. Set `RELAY_NAME` in `session-cap.conf` to the relay's name. |
| `no Accepted line found` in the cap's output | Check `SSHD_UNIT`, sshd's `LogLevel` (`INFO` or higher), and the journal. Only `MAX_AGE` applies until then. |
| `ca.fp has no CA fingerprint` | Pin the fingerprint again. See `contrib/README.md`. |

### Updates

| Symptom | Cause and fix |
|---------|---------------|
| `it is not a release` | The newest commit has no release subject. This is normal between releases. |
| `no key in the pinned allowed_signers signed it` | The newest commit has no signature that counts. Often somebody used a merge button on GitHub. Make a new release commit on top. |
| `revoked the key that signed it` | Sign the release with a key that is still in `allowed_signers` |
| `the installed commit ... is not in main` | The branch was rewritten. Repair it, or run `enable` with a commit of the branch. |
| `Build failed`, `could not get the Go toolchain` | Install Go 1.26.12 in `/usr/local/go`, or let the server reach the Go proxy. Then run `agent-sign-update now`. |
| `Skipped (failed)` | The new relay did not stay up. Read the journal, and wait for a newer release. |
| `the relay was busy ... at each check for more than a day` | Requests came at each check, and an update never fails a request. Find out who sends them: `sudo journalctl -u agent-sign`. |
| `cannot read the state of the updater` | Run `sudo agent-sign-update now` |
| Desk: `did not start, so ... is back` | The desk went back by itself. Wait for the next release, or click **Try … again** in the row. `agent-sign-desk update retry desk` does the same. |
| Desk: `Could not check for updates`, and the log has `git fetch failed` with `Permission denied` | Use an https remote for the clone. The updater does not ask Agent Sign for a login. |

### The YubiKey on the desk

| Symptom | Cause and fix |
|---------|---------------|
| `Two PIN tries failed` | Load the YubiKey yourself with the right PIN: `yk-load`, or `ssh-add -s /usr/local/lib/libykcs11.dylib`. The desk then takes PINs again. |
| `Unlock the YubiKey` | Enter the PIN on the card, or click **Load…** on the page **Keys** |
| `Plug in the YubiKey` | The key of this request is on the YubiKey |
| `Touch ID cannot be used now` | Open the lid. Or make a key that the login password can use: **Use the login password** in the window, or `--allow-password`. |

## Uninstall

**First, take away the trust.** Remove the keys from every place in "Where each key is trusted".
Make sure that your second way in works.

**Linux relay.** As each user that ran the git setup, run `agent-sign-git-setup --undo`. Do it first,
because the uninstall removes the script. Then, in the bundle folder:

```sh
sudo ./install.sh --uninstall            # keeps the config, relay.key, and the pairing
sudo ./install.sh --uninstall --purge    # deletes them too, and the user agent-sign
```

`--purge` cannot be undone. It keeps `unlock.conf`, `session-cap.conf`, and `ca.fp`, and it lists
them. It also removes the sandbox key and its drop-in. The line `userdel: group agent-sign not removed because it has other members` is harmless. The
script then removes the group. Also remove the units of the health example, if you made them.

**The unlock helper**, on the relay machine:

```sh
sudo rm -f /usr/local/bin/agent-sign-unlock /usr/local/bin/agent-sign-lock /etc/ssh/ssh_config.d/50-agent-sign.conf /etc/ssh/agent-sign_known_hosts /etc/agent-sign/unlock.conf
```

**The session cap**, on the SSH server. Remove the `cert-authority` line first:

```sh
sudo systemctl disable --now agent-sign-session-cap.timer
sudo rm -f /usr/local/sbin/agent-sign-session-cap /etc/systemd/system/agent-sign-session-cap.service /etc/systemd/system/agent-sign-session-cap.timer /etc/agent-sign/session-cap.conf /etc/agent-sign/ca.fp
sudo systemctl daemon-reload
```

When you made a normal user with `60-agent-sign.conf`, also remove
`/etc/ssh/sshd_config.d/60-agent-sign.conf` and `/etc/ssh/agent-sign_authorized_keys`. Run `sshd -t`, then
reload sshd.

**Mac relay.** Keep this order. Else `SSH_AUTH_SOCK` and git still point at a relay that is gone:

```sh
agent-sign-mac off
agent-sign-git-setup --undo
launchctl bootout gui/$(id -u)/agent-sign.relay && rm ~/Library/LaunchAgents/agent-sign.relay.plist
rm -f ~/.local/bin/agent-sign ~/.local/bin/agent-sign-git ~/.local/bin/agent-sign-git-setup ~/.local/bin/agent-sign-mac
```

The config stays in `~/.config/agent-sign`, and `relay.key` and `pairing.json` in
`~/.local/state/agent-sign`. Delete them when you do not need them. `~/.config/agent-sign` also holds the
state of the desk.

**Desk.** Remove each relay, then the app:

```sh
agent-sign-desk forget <relay>
app/desk/install.sh --remove
```

The desk's keys stay in `~/.config/agent-sign/desk`. Delete that folder to destroy the Mac's keys. With an
upload key, first run `agent-sign-desk phone key --remove`, and revoke the key in App Store Connect.

**iPhone.** In the settings, tap **Remove this iPhone from all relays…**. Then delete each key on its page, and
delete the app. Keep this order: iOS can keep the keys of a deleted app in the keychain, and the app does not
delete its last signing key while a relay is paired.
