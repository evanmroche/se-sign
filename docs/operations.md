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
- [Upgrade from the version before](#upgrade-from-the-version-before)
- [Going back to an earlier version](#going-back-to-an-earlier-version)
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

Do the parts in this order. Each part links to its full steps.

1. **Tools.** On the Mac, install Xcode, XcodeGen, and Go 1.26.12 or later. Clone the repo.
2. **Settings.** Copy `app/build.env.example` to `~/.config/agent-sign/build.env` and put in your
   values.
3. **iPhone app.** Run `./install.sh --phone`. Open the app, allow notifications, and create the
   keys.
4. **HTTPS.** Make a name for the relay that the phone can reach over https. Use a private network
   such as Tailscale, with a reverse proxy in front of port 7443.
5. **Relay.** Build the bundle, copy it to the server, and run `install.sh`
   ([relay/README.md](../relay/README.md#install-on-a-linux-server)):

   ```sh
   relay/deploy/build.sh
   scp -r relay/dist/agent-sign-*-linux-amd64 build-vm:
   # on the server, in that folder:
   sudo ./install.sh build-vm https://signer.example.com 10.0.0.2 agent
   ```

6. **Check the path to the relay.** From another machine on the private network:

   ```sh
   curl -s https://signer.example.com/v1/requests
   ```

   `{"error":"unauthorized"}` is the right answer. "Troubleshooting" explains the others.
7. **Push.** Do the steps in [relay/README.md](../relay/README.md#push).
8. **Pair the phone.** Run `sudo agent-sign pair` on the server and open the link in Agent Sign. Compare
   the relay's name, URL, and `rk` before you tap **Pair**. The journal has the `rk` in the line
   that the relay writes at its start.
9. **Mac, optional.** Run `./install.sh --mac`, then pair it with a new link:
   `~/.local/bin/agent-sign-desk pair '<link>'`.
10. **Install the public keys.** Tap a key in the app to copy its line. "Where each key is trusted"
    lists the places.
11. **SSH for a chosen time, optional.** Install the unlock helper and the session cap
    ([contrib/README.md](../contrib/README.md)).
12. **Test.** As the agent user, in a new login:

    ```sh
    export SSH_AUTH_SOCK=/run/agent-sign/agent.sock
    ssh-add -l                                  # lists the paired keys
    agent-sign-git-setup
    git commit --allow-empty -S -m "Test"       # in a scratch repo
    ```

13. **Second way in.** Make sure that you can reach every server without Agent Sign. See
    "A second way in".
14. **Backup and monitoring.** Set up both. See the sections below.

## Upgrade from the version before

This is the upgrade from a version with no `agent-sign health` command (public commit `eb6cf25` or
older). You do not have to pair again. All stored files load as they are.

The order is: **relays first, then the desk, then the phone.** A new relay accepts the old apps. The
session cap and the unlock helper are separate scripts, and you install them after the relays.

### Before you start

1. Make a backup of each relay. See "Backup and restore". An older relay has the same files.
2. Look at `timeout_seconds` in each relay's config. It must be from 10 to 70, or absent. With
   another value, the new relay does not start:

   ```sh
   grep timeout_seconds /etc/agent-sign/config.json
   ```

3. Look at `name` and `url`. The name must be 1 to 32 of `a-z`, `0-9`, and `-`. The URL must be
   `https` with no path. Other values load, but you cannot pair a device with them. Do not change
   the name now, because then each device must pair again.
4. If you run `agent-sign serve` with a unit of your own, run it as the user that owns the state
   folder. As root on a folder of another user, it now stops.
5. Make sure that you have a second way in to your servers.

**With automatic updates on, do these steps before you push the release to `main`.** The relays and
the desk take it at their next check. The steps to make a release are in
[CONTRIBUTING.md](../CONTRIBUTING.md#make-a-release).

### 1. The relays

**A Linux relay with a new bundle.** On your Mac or build machine, build the bundle from the release
commit. Copy it to the server, then:

```sh
sudo ./install.sh build-vm https://signer.example.com 10.0.0.2 agent
```

It keeps the config, the relay's key, and the pairing. When the new relay does not answer, it puts
the old files back.

**A Linux relay with automatic updates on.** It installs the release by itself. Check these things
first, because the earlier updater gives a failed build no second try:

1. The server needs Go 1.26.12, or a Go from 1.21 that can download it. Test it:

   ```sh
   PATH=/usr/local/go/bin:$PATH go version
   go env GOTOOLCHAIN      # "local" cannot download a newer Go
   ```

2. Update: `sudo agent-sign-update now`.
3. If the build failed, fix Go. Then clear the mark and try again:

   ```sh
   sudo rm -f /var/lib/private/agent-sign-update/build-failed
   sudo agent-sign-update now
   ```

**A relay on a Mac.** In the clone, on a clean `main`:

```sh
git pull --ff-only
./install.sh --relay
```

It needs Go 1.26.12 or later (`brew upgrade go`).

**Check each relay** (with no `sudo` on a Mac):

```sh
agent-sign version            # the new commit
sudo agent-sign health        # ok
sudo agent-sign devices       # the same devices and keys as before
sudo agent-sign-update status # Linux with automatic updates: "Last check: ..., ok"
```

Then make one login or one signed commit, and approve it with the old app.

### 2. The session cap and the unlock helper

Skip this part when you do not use certificates. A **One time** approval now gives a session of 15
minutes at most, not 4 hours. Set the same `ONCE_MAX` in both files.

1. On each SSH server, from the `contrib` folder of the release:

   ```sh
   sudo install -m 0755 host/agent-sign-session-cap /usr/local/sbin/
   sudo install -m 0644 host/agent-sign-session-cap.service host/agent-sign-session-cap.timer /etc/systemd/system/
   echo ONCE_MAX=900 | sudo tee -a /etc/agent-sign/session-cap.conf
   sudo systemctl daemon-reload
   sudo agent-sign-session-cap --dry-run
   ```

   The last command must exit with 0 and print no warning.
2. On the relay machine, install `vm/agent-sign-unlock` and `vm/50-agent-sign.conf` again. Keep your own
   `HostName`, `User`, and `Port` in the stanza.
3. When `/etc/agent-sign/unlock.conf` has `ONCE_MAX=14700`, change it to `900`. Else the helper prints
   an end time that the server does not give.
4. Test: `agent-sign-unlock`, then `ssh server true`, then `agent-sign-lock`.

### 3. The desk

1. In the clone on the Mac: `git pull --ff-only`, then `./install.sh --mac`. Or use **Check for
   updates** in the desk's settings.
2. Check that the menu says **Watching** with all your relays.
3. Run `~/.local/bin/agent-sign-desk list`. It must show the same relays and keys as before.
4. Make a signed commit and approve it on the desk.

From this version on, the desk installs only a commit with the subject `Agent Sign release: ...`.

### 4. The phone

1. Run `./install.sh --phone` on the Mac.
2. Open the app. Each relay must show no error.
3. Lock the phone and make a request. The notification must come, and Approve must work.

### 5. An hour later

Open the app once more, and make one request. The devices then mark the relay as one that uses the
new request signatures. Read the next section before you go back to an earlier version.

## Going back to an earlier version

| Part | How |
|------|-----|
| Linux relay, after `install.sh` | `sudo ./install.sh --rollback` in the bundle folder |
| Linux relay, after an automatic update | `sudo agent-sign-update rollback`. It skips that release and waits for a newer one. |
| Mac relay | Check out the earlier commit and run `./install.sh --relay` |
| Desk | Check out the earlier commit and run `./install.sh --mac`. After an update that the desk installed itself, it goes back alone when the new app crashes 3 times at its start. |
| Phone | Check out the earlier commit and run `./install.sh --phone` |

- With automatic updates on, the next check can install the newest release again after a manual
  rollback. Run `sudo agent-sign-update disable` first.
- `agent-sign-update rollback` can go back only when the last update was an automatic one. After
  `install.sh`, use `install.sh --rollback`.
- **A relay from before request signatures version 2:** it works with a new device in the first hour
  after the update. Later, the device gets `unauthorized`. Update the relay again, or pair the
  device again.
- **An app or a desk from before version 2:** the new relay answers `unauthorized` as soon as the
  newer app has made one call. Update the app again, or pair the device again.

## Backup and restore

### What to back up

| What | Linux | macOS |
|------|-------|-------|
| The relay's identity and devices | `/var/lib/agent-sign/relay.key` and `pairing.json`, always together | the same files in `~/.local/state/agent-sign/` |
| The config | `/etc/agent-sign/` | `~/.config/agent-sign/config.json` |
| The APNs key | `/etc/agent-sign/apns.p8` | `~/.config/agent-sign/apns.p8` |

**The backup is a secret.** Whoever has `relay.key` can act as your relay. Whoever has `apns.p8` can
send notifications to your app. Neither can sign a login or a commit.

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
   iPhone: hold the relay, then **Send keys again**. On the desk: `agent-sign-desk key sync`.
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

On each device, forget the old relay first. On the iPhone, swipe the relay to the left and tap
**Forget**. On the desk, run `agent-sign-desk forget <relay>`. Then run `sudo agent-sign pair` and open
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
2. Make sure that you unpaired the old phone. iOS calls both `iPhone`, so the relay else answers
   `device name iPhone is taken by another device`.
3. Pair each relay, and install the new public keys.

**Mac.** Unpair `mac-desk` and remove the `mac-` keys. When a relay ran on that Mac, its `relay.key`
is lost too. Forget that relay on every device. Copies of `~/.config/agent-sign/desk` do not work on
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
restore `relay.key`, forget the relay on each device, and pair again. Make a new APNs key too.

## Replace a key

Replace a key when it is lost, after a change of your Face ID enrolment, or when you change devices.

### With both keys valid for a time

This is the safe way, and it needs no gap. A label makes a second key of the same kind.

1. Make the new key. On the iPhone: **New key…**, then the kind and a label, for example `2027`. The
   key is `git-2027`. On the desk: `agent-sign-desk key new git 2027`.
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

A new Face ID enrolment makes the signing keys unusable. **Replace all keys** makes new keys with
the same names and destroys the old ones. The relays get the new public keys at once. Servers and
GitHub do not.

1. Tap **Replace all keys**.
2. Install the new public keys in every place. Until then, the phone cannot log in anywhere.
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
and restart the relay. When push works, revoke the old key.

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

An unpair on the relay does not remove the relay from the device. On the iPhone, use **Forget**. The
iPhone's **Forget** does not tell the relay, so run `agent-sign unpair` too.
`agent-sign-desk forget <relay>` does both, and says what to do when the relay does not answer.

**After a window with root rights,** a session can have given itself lasting access. No time limit
takes that away. Check `authorized_keys`, cron, and systemd units on the server. Use a target user
with no root rights where you can.

## Monitoring and logs

### Health

`agent-sign health` prints `ok` and exits 0, or prints one line for each problem and exits 1. It finds
these problems:

- The relay does not run.
- The APNs key does not load.
- The last push to a device failed, or Apple refused its token.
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
3. The iPhone app: it stops when its signing ends. An app from Xcode lasts as long as its
   provisioning profile, one year with a paid account. A TestFlight build lasts 90 days. Run
   `./install.sh --phone` before that.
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
| iPhone | The history in the app |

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

On a Mac, the install scripts cut a log over 5 MB to its last 1 MB. Nothing cuts it between
installs.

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
| `{"error":"unauthorized"}` | All is well |
| `{"error":"source address not allowed"}` | `allow_from` does not have the proxy's address. The journal shows the address in `from=`. |
| `{"error":"not found"}` | The proxy changes the path |
| A redirect, a web page, or `502` | The proxy does not reach the relay, or it adds its own page |
| A TLS error or no answer | The https name, the certificate, or the private network |

### Pairing

| Symptom | Cause and fix |
|---------|---------------|
| `bad pairing code` | The link is over 10 minutes old, already used, or replaced by a newer one. Run `agent-sign pair` again. |
| `device name ... is taken by another device` | An older device has that name. Run `sudo agent-sign unpair <name>`, then use the same link. On a Mac, you can also give another name: `--device mac-2`. |
| `key name ... is held by another device` | Two devices have a key with one name. Delete it on one of them, or use a label. |
| `the relay holds 4 devices already` | Unpair one |
| `A different relay named ... is already paired` | Forget the old relay on the device first |
| `answered without a valid relay signature` | Something between the device and the relay changed the answer, for example a login page or a redirect |

### No notification, or no card

| Symptom | Cause and fix |
|---------|---------------|
| `apns: off, no apns block in the config` | Do the "Push" steps in `relay/README.md` |
| `BadDeviceToken` in health or the journal | The app and the APNs key do not match: a Debug build needs the sandbox, a Release build needs production, and `topic` must be the bundle ID. Fix it, then pair the device again. |
| `push to device ... is off since ...` | Open the app. When the line stays, check the `apns` block, then pair the device again. |
| Push times out | A firewall blocks the APNs hosts on port 443 |
| `health` is `ok`, but the phone is quiet | Check notifications and Focus on the phone. When you are at the Mac, the phone waits 15 seconds on purpose. |
| The request is in the app, but no banner came | Push is off or late. Approve it in the app. |
| No card on the Mac | Look at the desk's menu. The relay must be **Connected**. A card shows only for a key that the desk holds. |

### Requests

| Symptom | Cause and fix |
|---------|---------------|
| `unauthorized: the clocks ... differ by more than 2 minutes` | Set the clock of the device and of the relay to automatic |
| `unauthorized` | The relay does not know this device: it was unpaired, or one side went back to an earlier version. Pair again. |
| `result=refused(rate limit for uid)` | One user made more than half of `rate.max` requests in the window. Look for an agent in a loop. Wait, or raise `rate.max`. |
| `result=refused(no candidate key can sign now)` | No paired device can sign now: the YubiKey is out, or the Mac is locked |
| `Approve` fails on the iPhone with a system error | Your Face ID enrolment changed. See "Replace a key". |
| `Host key` shows in red | The app does not know this server. Compare the fingerprint with those on the server: `for k in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf $k; done`. |
| `<name> is already trusted with another key` | The server has a new or a second host key, or another server uses the name. Compare before you trust it. |
| `The relay was renamed to ...` | Pair the device again, or put the old name back |
| `the clock of this device is ahead of the relay's clock` | As for the clocks above |

### Git

| Symptom | Cause and fix |
|---------|---------------|
| `No access to the relay socket` | The user is not in the group `agent-sign`, or did not log in again. Restart the service that runs the agent. |
| `No relay socket at ...` | The relay does not run on this machine |
| `lists no iphone-agent-sign-git key` | Pair the phone first |
| `not approved (denied, expired, or failed)` | Nobody approved it in time, or somebody denied it. Run the command again. |
| Commits are signed, but not through Agent Sign | `gpg.format` is not `ssh`, or `SSH_AUTH_SOCK` points at another agent. On a Mac: `agent-sign-mac status`. |
| `Commit text has hidden control characters` | The message has characters that do not show, or joined emoji. Remove them. |

### Unlock and the session cap

| Symptom | Cause and fix |
|---------|---------------|
| `cannot make the control socket in /run/user/...` | Run `sudo loginctl enable-linger agent` once |
| `no flock` | Install the package `util-linux` |
| `ssh server` fails at once | There is no open window. Run `agent-sign-unlock`. |
| `Permission denied (publickey)` after an approval | The `cert-authority` line is wrong: the key, `principals=`, or `from=`. Or the server's clock is wrong. |
| A session ends early | A **One time** session ends at `ONCE_MAX`. Pick a time window for longer work, or raise the value in both files. |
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
| Desk: `Skipped ...: it crashed at launch` | The desk went back by itself. **Check for updates** offers the commit again. |
| Desk: `Update failed: git fetch failed` with `Permission denied` | Use an https remote for the clone. The updater does not ask Agent Sign for a login. |

### The YubiKey on the desk

| Symptom | Cause and fix |
|---------|---------------|
| `2 PIN tries failed` | Load the YubiKey yourself with the right PIN: `yk-load`, or `ssh-add -s /usr/local/lib/libykcs11.dylib`. The desk then takes PINs again. |
| `The YubiKey is not loaded` | Enter the PIN on the card, or load it yourself |
| `is not in the ssh-agent` | Plug the YubiKey in |
| `Touch ID cannot be used now` | Open the lid, or add `--allow-password` for a key that the login password can use |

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
them. The line `userdel: group agent-sign not removed because it has other members` is harmless. The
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

**Desk.** Forget each relay, then remove the app:

```sh
agent-sign-desk forget <relay>
app/desk/install.sh --remove
```

The desk's keys stay in `~/.config/agent-sign/desk`. Delete that folder to destroy the Mac's keys.

**iPhone.** Forget each relay and delete the app. iOS can keep the keys of a deleted app in the
keychain, so delete the keys in the app first. The app does not delete its last signing key while a
relay is paired.
