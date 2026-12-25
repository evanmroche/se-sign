<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/brand/header-dark.png">
  <img alt="Agent Sign" src="docs/brand/header-light.png" width="800">
</picture>

# Agent Sign

A coding agent on your server wants to log in with SSH, or to sign a git commit. Agent Sign asks you
first, on your iPhone or your Mac. You read a short card and approve it with Face ID, Touch ID, or a
YubiKey. The keys never leave your device.

<p>
  <img alt="The card of a git commit on the iPhone" src="docs/images/card-iphone.png" width="300">
  <img alt="The card of an SSH login on the Mac" src="docs/images/card-mac.png" width="420">
</p>

## How it works

1. The agent runs `ssh` or `git commit -S` as usual. A small program on the server, the relay, answers as
   its `ssh-agent`.
2. The relay holds no signing key. It sends the request to your iPhone, your Mac, or both.
3. Your device checks the data that it will sign. The card shows what it checked, and keeps apart what the
   server only reports.
4. You approve or deny. The key in the Secure Enclave or in the YubiKey signs.
5. For SSH access without a question for each login, you pick 15 minutes, 1 hour, 4 hours, or 8 hours.

## What you need

- **A server with Linux and systemd**, where your agent runs. A Mac can be the server too.
- **An https address for the relay** that your iPhone can reach. A private network such as Tailscale is
  best. A reverse proxy adds the https, and you must know the IP address from which it calls the relay. It
  is `127.0.0.1` when the proxy runs on the same server.
- **The source of Agent Sign.** Every part builds from source. There are no downloads. The relay needs Go,
  and any computer with Go can build it, also the server itself.
- **For the iPhone app:** an iPhone with Face ID and iOS 17 or later, a Mac with Xcode and
  [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an Apple Developer account.
- **For the Mac app:** macOS 14 or later.

No server yet? The iPhone app has a demo, and the Mac app shows a sample request.

## Install

1. **Get the source**, on your Mac and on the computer that builds the relay:

   ```sh
   git clone https://github.com/evanmroche/agent-sign.git
   cd agent-sign
   ```

2. **Install the apps** from your Mac. For the iPhone, first copy `app/build.env.example` to
   `~/.config/agent-sign/build.env`, and put in your Apple team ID, bundle ID, and iPhone ID.

   ```sh
   ./install.sh --phone
   ./install.sh --mac
   ```

3. **Build the relay and copy it to the server.** `build-vm` is the server here. For an ARM server, set
   `GOARCH=arm64`.

   ```sh
   relay/deploy/build.sh
   scp -r relay/dist/agent-sign-*-linux-amd64 build-vm:
   ```

4. **Install the relay on the server**, in the copied folder. The four values are a name for the relay, its
   https address, the IP address of the proxy, and the user that the agent runs as.

   ```sh
   sudo ./install.sh build-vm https://signer.example.com 10.0.0.2 agent
   sudo agent-sign health      # prints ok
   ```

5. **Pair.** `sudo agent-sign pair` prints a link. It also shows a code to scan when the package `qrencode` is
   installed. Follow the setup in the app.
6. **Connect your agent, and approve your first request.** On the server:

   ```sh
   sudo -iu agent             # the user of the agent, with a new login
   echo 'export SSH_AUTH_SOCK=/run/agent-sign/agent.sock' >> ~/.profile
   . ~/.profile
   agent-sign-git-setup
   cd "$(mktemp -d)" && git init -q && git -c user.name=Test -c user.email=test@example.com commit --allow-empty -S -m "Test"
   ```

   Without push, keep the iPhone app open to see the request. Then restart the agent.

[docs/operations.md](docs/operations.md#first-install) has the same way with every detail: the proxy, push,
where each public key goes, and a second way in to your servers.

## Read more

| Path | What |
|------|------|
| [docs/operations.md](docs/operations.md) | Install, update, TestFlight, backup, lost devices, troubleshooting, uninstall |
| [app/README.md](app/README.md) | The iPhone app and Agent Sign Desk for the Mac |
| [relay/README.md](relay/README.md) | The relay for Linux and macOS: commands, config, push, files |
| [contrib/README.md](contrib/README.md) | SSH access for a chosen time: the unlock helper and the session cap |
| [SECURITY.md](SECURITY.md) | What Agent Sign protects, what it does not, and how to report a problem |
| [docs/design.md](docs/design.md) | The design and the wire contract |
| [CONTRIBUTING.md](CONTRIBUTING.md), [CHANGELOG.md](CHANGELOG.md) | Checks and releases, and the changes |

## Status

Agent Sign is a personal project, shared as is. It runs daily for one person, on one iPhone and one
Mac. Read the code before you trust it with real access. Issues and pull requests are welcome, but
answers may be slow. License: MIT, see [LICENSE](LICENSE).
