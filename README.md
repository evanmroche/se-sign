<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/brand/header-dark.png">
  <img alt="Agent Sign" src="docs/brand/header-light.png" width="800">
</picture>

# Agent Sign

Approve SSH logins and git signatures for AI coding agents from your iPhone, with keys that
never leave the Secure Enclave.

An agent on a server runs `ssh` or `git commit -S` as usual. Agent Sign's relay answers as the
agent's `ssh-agent`. Your phone gets a notification, checks the bytes that it will sign, and shows the
host and user, or the commit. You approve with Face ID, and the Secure Enclave signs.

- **Keys stay in hardware.** P-256 keys in the iPhone's Secure Enclave, never backed up or exported.
  Every signature needs Face ID.
- **The phone checks, the server only asks.** Text the server could fake is labeled as its claim. The
  phone refuses a request whose bytes do not match what it shows.
- **Time-limited SSH.** Pick 15 minutes to 8 hours on the card. The phone signs an OpenSSH certificate
  that ends then. The session cap in `contrib/` also ends open sessions.
- **More than one signer.** A Mac can sign too, with a YubiKey or its own Secure Enclave. It can also
  route its own SSH logins and git signatures through Agent Sign.
- **One update for every part.** The Mac app keeps the relays, itself, and the iPhone app on the same
  signed release.

```
agent on a server  --ssh-agent protocol-->  agent-sign relay  --push-->  iPhone
                                                 ^                       |
                                                 +--- HTTPS (signed) ----+
```

The relay never holds a signing key. The phone signs each call, the relay signs each answer, and Apple's
push service sees only a sealed blob.

## Read more

| Path | What |
|------|------|
| [docs/operations.md](docs/operations.md) | Install, update, TestFlight, backup, lost devices, troubleshooting, uninstall |
| [docs/design.md](docs/design.md) | The design and the wire contract |
| [relay/README.md](relay/README.md) | The relay (Go) for Linux and macOS: commands, config, push, files |
| [app/README.md](app/README.md) | The iPhone app and Agent Sign Desk for the Mac (Swift) |
| [contrib/README.md](contrib/README.md) | Time-limited SSH: the unlock helper and the session cap |
| [SECURITY.md](SECURITY.md) | What Agent Sign protects, what it does not, and how to report a problem |
| [CONTRIBUTING.md](CONTRIBUTING.md), [CHANGELOG.md](CHANGELOG.md) | Checks and releases, and the changes |

## Quick start

Every part builds from source on your Mac. There are no binary releases. You need:

- An iPhone with Face ID on iOS 17 or later, and an Apple Developer account.
- Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and Go 1.26.12 (an older Go, from 1.21,
  downloads it).
- A server that the phone reaches over https, for example with Tailscale and a reverse proxy in front of
  port 7443.

1. **Your settings.** On the Mac, copy `app/build.env.example` to `~/.config/agent-sign/build.env`. Set
   your Apple team ID, bundle ID, and iPhone UDID.
2. **The apps.** Run `./install.sh --phone`, and `./install.sh --mac` for the Mac app. It checks the tools
   that it needs. Add `--dry-run` to see each step first.
3. **The relay on a server.** Build the bundle, copy it, and install it. For an ARM server, set
   `GOARCH=arm64`.

   ```sh
   relay/deploy/build.sh
   scp -r relay/dist/agent-sign-*-linux-amd64 build-vm:
   # on the server, in that folder: <name> <https URL> <proxy IP> <user>
   sudo ./install.sh build-vm https://signer.example.com 10.0.0.2 agent
   ```

   `./install.sh --relay` in the repo root installs a relay on the Mac instead.
4. **Push.** Do the steps in [relay/README.md](relay/README.md#push). Without them the phone gets no
   notification, and a request waits only in the app.
5. **Pair.** `sudo agent-sign pair` on the server prints a link. Open it on the phone.
6. **Use it.** Log in again as the agent user, so that the new group `agent-sign` counts. Then:

   ```sh
   export SSH_AUTH_SOCK=/run/agent-sign/agent.sock
   agent-sign-git-setup
   git commit -S
   ```

7. **Prepare for a loss.** Keep a second way in to your servers, and make a backup of the relay. See
   [docs/operations.md](docs/operations.md).

## Status

Agent Sign is a personal project, shared as is. It runs daily for one person, on one iPhone and one
Mac. Read the code before you trust it with real access. Issues and pull requests are welcome, but
answers may be slow. License: MIT, see [LICENSE](LICENSE).
