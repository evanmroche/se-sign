# contrib: time-limited SSH access with SE Sign certificates

These scripts give an agent SSH access to a server for a time you pick on the phone, with no
long-lived private key on the agent's machine. They are examples: read them, then change them
for your setup.

| Path | Where | What |
|------|-------|------|
| `vm/se-sign-unlock` | relay machine, `/usr/local/bin/` | Gets a certificate from the phone and opens an SSH master connection with it |
| `vm/se-sign-lock` | relay machine, `/usr/local/bin/` | Closes the master connection sooner |
| `vm/unlock.conf.example` | relay machine, `/etc/se-sign/unlock.conf` | Settings for both, all optional |
| `vm/50-se-sign.conf` | relay machine, `/etc/ssh/ssh_config.d/` | The `server` host stanza |
| `host/se-sign-session-cap` | server, `/usr/local/sbin/` | Ends connections at the certificate's end time |
| `host/se-sign-session-cap.service`, `.timer` | server, `/etc/systemd/system/` | Runs the cap every minute |
| `host/session-cap.conf.example` | server, `/etc/se-sign/session-cap.conf` | Settings for the cap |

The examples use these names. Replace them with yours:

| Name | Example |
|------|---------|
| Relay name (`name` in the relay's `config.json`) | `build-vm` |
| Relay machine IP, as the server sees it | `10.0.0.30` |
| Server (the SSH target), host alias | `10.0.0.1`, `server` |
| Agent user on the relay machine | `agent` |
| Target user on the server | `root` |

## How the pieces fit

1. The agent (or you) runs `se-sign-unlock` on the relay machine.
2. It makes an ephemeral Ed25519 key in `$XDG_RUNTIME_DIR` and runs `se-sign cert`. The phone
   shows the request. You pick a time (15 minutes to 8 hours) and approve with Face ID.
3. The phone signs an OpenSSH user certificate for the key with its `ssh-ca` key. The principal
   is `se-sign-<relay name>`, and the key ID is `se-sign <relay name> req=<id> until=<unix>`.
   The relay checks the certificate before it hands it over.
4. `se-sign-unlock` opens a master connection with that key only (`IdentityAgent=none`), then
   deletes the key. `ControlPersist` is set to the window. Where a systemd user manager runs,
   a user timer runs `se-sign-lock` at the end time, because `ControlPersist` counts idle time
   only.
5. Every later `ssh server` by the agent reuses the master. With no master, `ssh server` fails.
6. On the server, sshd accepts the certificate through one `authorized_keys` line, and refuses
   it after its end time. sshd checks the time only at login, so `se-sign-session-cap` runs
   every minute and ends each connection from the relay machine at its certificate's end time.
   The agent cannot stop it: it runs as root on the server.

The cap reads the end time from sshd's own `Accepted publickey` line for the connection's
client port. It matches the whole line, takes the first match after the connection started,
and trusts the time only when the line ends with the pinned CA fingerprint. A client can put
text into sshd's log (a certificate key ID on a failed login), and these rules keep such text
from extending a window. No connection from the relay machine outlives 8h05m. A connection
without a certificate gets `MAX_AGE` (4h05m by default).

## On the server

1. Add one line to the target user's `authorized_keys` (one line, here wrapped):

   ```
   cert-authority,principals="se-sign-build-vm",from="10.0.0.30",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ecdsa-sha2-nistp256 AAAA... iphone-se-sign-ca
   ```

   The key is the phone's `ssh-ca` public key. On the relay machine, after pairing:
   `SSH_AUTH_SOCK=/run/se-sign/agent.sock ssh-add -L | grep ' iphone-se-sign-ca$'`.

2. Pin the CA fingerprint for the cap:

   ```sh
   install -d -m 0755 /etc/se-sign
   ssh-keygen -lf ssh-ca.pub | awk '{print $2}' > /etc/se-sign/ca.fp
   ```

3. Install the cap and its settings. Set `SRC` and `RELAY_NAME`:

   ```sh
   install -m 0755 host/se-sign-session-cap /usr/local/sbin/
   install -m 0644 host/session-cap.conf.example /etc/se-sign/session-cap.conf
   install -m 0644 host/se-sign-session-cap.service host/se-sign-session-cap.timer /etc/systemd/system/
   systemctl daemon-reload && systemctl enable --now se-sign-session-cap.timer
   ```

4. Check it: `se-sign-session-cap --dry-run`. It needs bash, `ss`, `journalctl`, and GNU `date`.
   If your sshd unit is `sshd.service`, set `SSHD_UNIT`.

Optional: the phone's per-login key (`login`) skips the time picker. To give its sessions a
short cap, put its fingerprint in a file and set `LOGIN_FP_FILE` (and `LOGIN_MAX`, 15 minutes by
default). Its `authorized_keys` line is `from="10.0.0.30",no-agent-forwarding,no-port-forwarding,no-X11-forwarding <login key> iphone-se-sign-login`.

## On the relay machine

1. Install the relay first (`../relay/README.md`), and add the agent user to the `se-sign`
   group.
2. Install the scripts and the host stanza. Set `HostName` in the stanza to the server:

   ```sh
   install -m 0755 vm/se-sign-unlock vm/se-sign-lock /usr/local/bin/
   install -m 0644 vm/50-se-sign.conf /etc/ssh/ssh_config.d/
   ssh-keyscan -t ed25519 10.0.0.1 > /etc/ssh/se-sign_known_hosts   # then check the key
   ```

3. Optional: `install -m 0644 vm/unlock.conf.example /etc/se-sign/unlock.conf` and change it.
   Keep every config file root-owned, so the agent cannot change where `ssh` connects.
4. As the agent user: `se-sign-unlock`, approve on the phone, then `ssh server`.

Without a systemd user manager (no `systemd-run --user`), `se-sign-unlock` says so and opens
the master anyway. The master then stays open while it is busy, and the server's cap ends it at
the certificate's end time.
