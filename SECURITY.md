# Security

## Reporting a problem

Use GitHub's private vulnerability reporting on this repository ("Security", "Report a
vulnerability"). Please do not open a public issue for a security problem.

## What SE Sign protects

- **The private keys.** They are made in the iPhone's Secure Enclave (or the Mac's, or a
  YubiKey) and cannot be exported, backed up, or synced. The phone's signing keys need Face ID
  for every signature, are bound to the current Face ID enrolment, and are deleted if the device
  passcode is removed.
- **What you approve.** The phone shows only what it checked itself. For an SSH login it
  verifies the server's `session-bind` signature and the login request. For a git signature it
  hashes the payload and compares the hash with the one it is asked to sign. Text the server
  could make up (the calling program, the folder) is labeled as the server's claim.
- **The link between phone and relay.** The phone pins the relay's Ed25519 key at pairing and
  drops any response the relay did not sign. Every phone call carries a signature by a Secure
  Enclave transport key, a time, a nonce, and a hash of the body.
- **Time limits.** SSH access by certificate ends at the time picked on the phone. The server
  checks it at login, and the example session cap in `contrib/` ends open sessions then.

## What it does not protect

- **One approval is a real grant.** An approved SSH login runs whatever the client asks for. An
  approved certificate allows new logins until it ends. Approve only what you started or expected.
- **A git card shows the commit, not the diff.** Before approving a commit that changes something
  sensitive (an access policy, for example), read the diff on a trusted screen.
- **The server is trusted to ask, not to decide.** Root on the relay's machine can ask for
  signatures, read the relay's state, and deny service. It cannot sign without your approval.
- **Your Apple developer team.** Any app signed by the same team can claim the app's keychain
  group. Do not let untrusted code be signed with the team that builds SE Sign.
- **A local process on your Mac.** With `se-sign-mac on`, every ssh and git signature asks
  first. A program that runs as you can still talk to the macOS ssh-agent directly. The route
  gives you sight and a veto over normal use, not a wall against malware.
- **Post-quantum.** SSH and git signatures use P-256, the only type both OpenSSH and the Secure
  Enclave support today. SSH sessions themselves use OpenSSH's post-quantum key exchange.

## Reviews

The design had two independent security reviews before its first release (phone side and
server side). Their fixes are in the code: content that changes after a card shows is refused,
certificates must match exactly what the phone builds, the session cap matches whole log lines,
and the APNs key is readable only by root.
