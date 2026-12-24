<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/brand/header-dark.png">
  <img alt="Agent Sign" src="docs/brand/header-light.png" width="800">
</picture>

# Agent Sign

Approve SSH logins and git signatures for AI coding agents from your iPhone, with keys that
never leave the Secure Enclave.

An agent on a server runs `ssh` or `git commit -S` as usual. Agent Sign's relay answers as the
agent's `ssh-agent`. Your phone gets a notification, checks the bytes that it will sign, and
shows them: the host and user for a login (verified from the server's `session-bind` signature),
or the commit for a git signature (verified by hashing the payload). You approve with Face ID,
and the Secure Enclave signs.

- **Keys stay in hardware.** P-256 keys in the iPhone's Secure Enclave, passcode-bound, this
  device only, never backed up or exported. Every signature needs Face ID.
- **The phone checks, the server only asks.** Text the server could fake is labeled as its
  claim. A request whose bytes do not match what is shown is refused.
- **Time-limited access.** For SSH, pick 15 minutes to 8 hours on the card. The phone signs an
  OpenSSH certificate, and the SSH server refuses new logins after the end time. The session cap in
  `contrib/` also ends open sessions then. On the Mac, **One time** gives one session of 15 minutes
  at most, on a server with the session cap.
- **More than one signer.** A Mac can pair as a second device and sign with a YubiKey (touch) or
  its own Secure Enclave (Touch ID). A login goes to the device that holds its key. A git
  signature goes to every device at once, and the first answer wins: the phone stays quiet for
  15 seconds while you are at the Mac.
- **Your own Mac too.** `agent-sign-mac on` routes every SSH login and git signature on a Mac
  through Agent Sign, so an agent there cannot use your YubiKey without a prompt. If the YubiKey
  is not loaded, the card asks for its PIN and loads it with the same steps as
  [yk-load](https://github.com/evanmroche/yk-load).

## How it works

```
agent on a server  --ssh-agent protocol-->  agent-sign relay  --push-->  iPhone
                                                 ^                       |
                                                 +--- HTTPS (signed) ----+
```

The relay never holds a signing key. A Secure Enclave transport key signs every API call from the
phone, for that one relay. The relay's Ed25519 key, which the phone pins at pairing, signs every
response. The full contract is [docs/design.md](docs/design.md).

## Parts

| Path | What |
|------|------|
| `relay/` | The relay (Go): the agent socket, the phone's API, push, `agent-sign cert`, and the git wrapper `agent-sign-git`. Linux and macOS. |
| `app/` | The iOS app (Swift), its notification extensions, the shared `AgentSignCore` package, and `agent-sign-desk` for the Mac. |
| `contrib/` | Example host-side scripts: an unlock helper that uses certificates, and a session cap that ends sessions at the certificate's end time. |
| `e2e/` | A Linux test: containers with OpenSSH 9.6 and 10.0 run the relay, a login, an unlock, and git signing. |
| `docs/design.md` | The design and the wire contract. |
| `docs/operations.md` | How to install, update, back up, recover, monitor, and remove Agent Sign. |

## Requirements

- An iPhone with Face ID on iOS 17 or later, and an Apple Developer account (push needs one).
- A server reachable from the phone over HTTPS. A private network such as Tailscale plus a
  reverse proxy works well. The relay itself speaks plain HTTP behind the proxy.
- Go 1.26.12 or later for the relay (an older Go, from 1.21, can download it). Xcode and
  [XcodeGen](https://github.com/yonaskolb/XcodeGen) for the app.

## Quick start

Every part builds from source on your Mac. There are no binary releases.

1. **Your settings.** Copy `app/build.env.example` to `~/.config/agent-sign/build.env` and set your
   Apple team ID, bundle ID, and iPhone UDID. The build reads it. Nothing personal goes in the repo.
2. **Install.** Run `./install.sh` from the repo root. It asks which parts to install, or takes
   `--mac`, `--phone`, `--relay`, or `--all`. Add `--dry-run` to see each step first. It checks
   the tools it needs and tells you how to fix what is missing.
3. **The relay on a server.** Build the bundle with `relay/deploy/build.sh`. For an ARM server, set
   `GOARCH=arm64`. The script refuses a tree with changes that are not committed. Copy the folder
   `relay/dist/agent-sign-<version>-linux-<arch>` to the server. In that folder, run
   `sudo ./install.sh <name> <https URL> <proxy IP> <user>`. `./install.sh --relay` in the repo root
   installs a relay on the Mac instead.
4. **Push.** Do the steps in [relay/README.md](relay/README.md#push). Without them the phone gets no
   notification, and a request waits only in the app.
5. **Pair.** `sudo agent-sign pair` on the server prints a link. Open it on the phone.
6. **Use it.** Log in again as the agent user, so that the new group `agent-sign` counts. Point the
   agent at the relay: `SSH_AUTH_SOCK=/run/agent-sign/agent.sock`. For git, run `agent-sign-git-setup`
   and sign with `git commit -S`.
7. **Prepare for a loss.** Keep a second way in to your servers, and make a backup of the relay. See
   [docs/operations.md](docs/operations.md).

Details: [docs/operations.md](docs/operations.md), [relay/README.md](relay/README.md),
[app/README.md](app/README.md), [contrib/README.md](contrib/README.md).

## Status

Agent Sign is a personal project, shared as is. It runs daily for one person, on one iPhone and one
Mac. Read the code before you trust it with real access. Only the newest release gets fixes.
[CHANGELOG.md](CHANGELOG.md) lists the changes. Issues and pull requests are welcome, but answers
may be slow. Read [CONTRIBUTING.md](CONTRIBUTING.md) first.

## Security

Read [SECURITY.md](SECURITY.md) for the threat model, what Agent Sign does and does not protect,
and how to report a problem.

## License

MIT. See [LICENSE](LICENSE).
