# contrib: time-limited SSH access with Agent Sign certificates

These scripts give an agent SSH access to a server for a time that you pick on the phone. No
long-lived private key is on the agent's machine. They are examples: read them, then change them for
your setup.

| Path | Where | What |
|------|-------|------|
| `vm/agent-sign-unlock` | relay machine, `/usr/local/bin/` | Gets a certificate from the phone and opens an SSH master connection with it |
| `vm/agent-sign-lock` | relay machine, `/usr/local/bin/` | Closes the master connection sooner |
| `vm/unlock.conf.example` | relay machine, `/etc/agent-sign/unlock.conf` | Settings for both, all optional |
| `vm/50-agent-sign.conf` | relay machine, `/etc/ssh/ssh_config.d/` | The `server` host stanza |
| `host/agent-sign-session-cap` | server, `/usr/local/sbin/` | Ends connections at the certificate's end time |
| `host/agent-sign-session-cap.service`, `.timer` | server, `/etc/systemd/system/` | Runs the cap every minute |
| `host/session-cap.conf.example` | server, `/etc/agent-sign/session-cap.conf` | Settings for the cap |
| `host/60-agent-sign.conf` | server, `/etc/ssh/sshd_config.d/` | sshd settings for a normal target user, which is safer than `root` |

The examples use these names. Replace them with yours:

| Name | Example |
|------|---------|
| Relay name (`name` in the relay's `config.json`) | `build-vm` |
| Relay machine IP, as the server sees it | `10.0.0.30` |
| Server (the SSH target), host alias | `10.0.0.1`, `server` |
| Agent user on the relay machine | `agent` |
| Target user on the server | `root` |

The example logs in as `root`. A session with root rights can stop the session cap or give itself
lasting access, so no time limit is certain for it. Use a target user with fewer rights where you
can: `host/60-agent-sign.conf` has the five steps. It also moves the user's `authorized_keys` to a file of
root. With the normal file, a session could add a key of its own and log in later without an approval.

## How the pieces fit

1. The agent (or you) runs `agent-sign-unlock` on the relay machine.
2. It makes an ephemeral Ed25519 key in `$XDG_RUNTIME_DIR` and runs `agent-sign cert`. The phone shows
   the request. You pick a time (15 minutes to 8 hours) and approve with Face ID. With `yk-ca`, Agent
   Sign Desk shows the request, and you can also pick **One time**.
3. The phone signs an OpenSSH user certificate for the key with its `ssh-ca` key. The principal
   is `agent-sign-<relay name>`. The key ID is `agent-sign <relay name> req=<id> until=<unix>`, with
   ` once` after it for **One time**.
   The relay checks the certificate before it hands it over.
4. `agent-sign-unlock` opens a master connection with that key only (`IdentityAgent=none`), then
   deletes the key. `ControlPersist` is set to the window. Where a systemd user manager runs,
   a user timer runs `agent-sign-lock` at the end time, because `ControlPersist` counts idle time
   only.
5. Every later `ssh server` by the agent reuses the master. With no master, `ssh server` fails.
6. On the server, sshd accepts the certificate through one `authorized_keys` line, and refuses
   it after its end time. sshd checks the time only at login, so `agent-sign-session-cap` runs
   every minute and ends each connection from the relay machine at its certificate's end time.
   Nothing on the relay machine can stop it. A session with root rights on the server can.

The cap reads the end time from sshd's own `Accepted publickey` line for the connection's client
port. It matches the whole line and takes the first match after the connection started. It trusts
the time only when the line ends with a pinned CA fingerprint. A client can put text into sshd's
log, such as a certificate key ID on a failed login. These rules keep such text from a longer
window.

| Connection from the relay machine | Ends |
|-----------------------------------|------|
| With a certificate for a chosen time | At the certificate's end time |
| The first one with a **One time** certificate | `ONCE_MAX` after it started (15 minutes by default) |
| A later one with the same **One time** certificate | At the next run of the cap, within a minute |
| With the per-login key, when `LOGIN_FP_FILE` is set | After `LOGIN_MAX` (15 minutes by default) |
| Any other | After `MAX_AGE` (4h05m by default) |
| Every one | After `HARD_MAX`, 8h05m at most |

The cap ends the SSH connection. A command that runs without a terminal can go on after that.

### One time

A **One time** certificate allows new logins for 2 minutes, because sshd has no single-use rule. The
cap makes it one connection. `agent-sign-unlock` opens that connection as a master, so many
`ssh server` commands can use it. The master closes 60 seconds after its last session ends, and at
`ONCE_MAX` at the latest.

`ONCE_MAX` is in `session-cap.conf` on the server and in `unlock.conf` on the relay machine. Keep
both values the same. The shorter one ends the session. For longer work, pick a time window on the
card.

## On the server

1. Add one line to the target user's `authorized_keys` (one line, here wrapped):

   ```
   cert-authority,principals="agent-sign-build-vm",from="10.0.0.30",no-agent-forwarding,no-port-forwarding,no-X11-forwarding ecdsa-sha2-nistp256 AAAA... iphone-agent-sign-ca
   ```

   The key is the phone's `ssh-ca` public key. On the relay machine, after pairing:
   `SSH_AUTH_SOCK=/run/agent-sign/agent.sock ssh-add -L | grep ' iphone-agent-sign-ca$'`.
   Compare its fingerprint with the one of the `ssh-ca` key on the phone before the server trusts it.

2. Pin the CA fingerprint for the cap:

   ```sh
   install -d -m 0755 /etc/agent-sign
   ssh-keygen -lf ssh-ca.pub | awk '{print $2}' > /etc/agent-sign/ca.fp
   ```

3. Install the cap and its settings. Set `SRC` and `RELAY_NAME`:

   ```sh
   install -m 0755 host/agent-sign-session-cap /usr/local/sbin/
   install -m 0644 host/session-cap.conf.example /etc/agent-sign/session-cap.conf
   install -m 0644 host/agent-sign-session-cap.service host/agent-sign-session-cap.timer /etc/systemd/system/
   systemctl daemon-reload && systemctl enable --now agent-sign-session-cap.timer
   ```

4. Check it: `agent-sign-session-cap --dry-run`. It needs bash, `ss`, `journalctl`, and GNU `date`.
   If your sshd unit is `sshd.service`, set `SSHD_UNIT`.

The cap exits 1, and its unit shows as failed, when `ss` or `journalctl` fails, or when `RELAY_NAME`
is set and `ca.fp` has no fingerprint. It still applies `MAX_AGE` and `HARD_MAX`, and the timer runs
it again after a minute. `no Accepted line found` in its output means that only `MAX_AGE` applies to
that connection. Then check `SSHD_UNIT`, sshd's `LogLevel` (`INFO` or higher), and the journal.

With `NTFY_URL` set, the cap sends one message for each run that ends connections, and one for each
connection with no login line.

Optional: the phone's per-login key (`login`) skips the time picker. To give its sessions a short
cap, put its fingerprint in a file and set `LOGIN_FP_FILE` (and `LOGIN_MAX`, 15 minutes by default).
Its `authorized_keys` line is
`from="10.0.0.30",no-agent-forwarding,no-port-forwarding,no-X11-forwarding <login key> iphone-agent-sign-login`.

## On the relay machine

1. Install the relay first (`../relay/README.md`), and add the agent user to the `agent-sign`
   group.
2. Install the scripts and the host stanza. Set `HostName` in the stanza to the server:

   ```sh
   install -m 0755 vm/agent-sign-unlock vm/agent-sign-lock /usr/local/bin/
   install -m 0644 vm/50-agent-sign.conf /etc/ssh/ssh_config.d/
   ssh-keyscan -t ed25519 10.0.0.1 > /etc/ssh/agent-sign_known_hosts
   ssh-keygen -lf /etc/ssh/agent-sign_known_hosts   # compare it with the same command on the server's own key file
   ```

3. Optional: `install -m 0644 vm/unlock.conf.example /etc/agent-sign/unlock.conf` and change it.
   Keep every config file root-owned, so the agent cannot change where `ssh` connects.
4. Let the agent user have its folder in `/run/user` with no open login:
   `loginctl enable-linger agent`.
5. As the agent user: `agent-sign-unlock`, approve on the phone, then `ssh server`. `agent-sign-lock` ends
   the window sooner.

- `agent-sign-unlock` needs `flock` (package `util-linux`), and the folder of the control socket. When
  the folder does not exist, it stops before the phone is asked.
- Two unlocks at the same time: the second one waits, then prints `Already unlocked`.
- With no systemd user manager (no `systemd-run --user`), `agent-sign-unlock` says so and opens the
  master all the same. The master then stays open while it is busy, and the server's cap ends it.
- The `server` stanza allows only the certificate: no key file, no password, no other agent, no
  prompt.

## Update these scripts

The updaters of Agent Sign do not touch these scripts. Install them again by hand after a release that
changes them. See "The session cap and the unlock helper" in
[../docs/operations.md](../docs/operations.md#the-session-cap-and-the-unlock-helper).

## Tests

`tests/*_test.sh` run with no root and no network, and skip what the machine cannot do.
`tests/containers.sh` runs them as root in containers with Debian 13 and Ubuntu 24.04. It needs
Docker.
