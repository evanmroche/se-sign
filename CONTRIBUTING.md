# Contribute to Agent Sign

Issues and pull requests are welcome. This is a personal project, so an answer can take some time.
Report a security problem in private: see [SECURITY.md](SECURITY.md).

## Before you write code

- For a larger change, open an issue first.
- Read [docs/design.md](docs/design.md). It is the contract between the relay and the devices. When
  you change what goes over the wire, change that file in the same pull request.
- Keep the release before in mind. An update must not need a new pairing, and a new relay must accept
  the apps of that release. New fields are optional, and stored files without them must load.
- Do not put personal data in the repo: no real host names, addresses, team IDs, device IDs, or
  keys. Use `example.com`, `10.0.0.x`, and the names that the docs use.

## Layout

| Path | What | Language |
|------|------|----------|
| `relay/` | The relay, its command line, and the git wrapper | Go |
| `relay/deploy/` | Build, install, and update scripts | POSIX sh |
| `app/AgentSignCore/` | The checks, the relay client, and the desk | Swift |
| `app/AgentSignCore/Sources/AgentSignDeskUI/` | The window, the menu, and the settings of the Mac app | Swift |
| `app/App/`, `app/Service/`, `app/Content/` | The iPhone app and its extensions | Swift |
| `app/UITests/`, `app/ui/`, `app/tools/` | The checks of the screens | Swift, bash |
| `contrib/` | The unlock helper and the session cap | sh, bash |
| `e2e/` | The end-to-end test on Linux | Go, bash |

## Checks

CI runs all of these for each push and pull request. The job `check` passes only when every other
job passes. A pull request from a fork can wait until the owner allows the run.

| What | Command | Needs |
|------|---------|-------|
| Relay, and the same in `e2e/phone/` | `cd relay && gofmt -l . && go vet ./... && go test -race ./...` | Go 1.26.12 |
| Static checks | `staticcheck ./...` and `govulncheck ./...` in `relay/` | The versions in `ci.yml` |
| Fuzz tests | `.github/scripts/fuzz.sh 20s` | Go |
| Shell scripts | `.github/scripts/shellcheck.sh` | shellcheck, the version in `ci.yml` |
| Workflow files | `go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.12` | Go |
| Shell tests | `.github/scripts/shell-tests.sh` | bash |
| The keys that sign updates | `.github/scripts/allowed-signers.sh` | git, ssh-keygen |
| Login, certificate, and git signature, end to end | `e2e/run.sh test` | Docker and Go |
| Swift tests | `cd app/AgentSignCore && swift test` | A Mac |
| Swift tests, Mac pictures, and the simulator build in one run | `app/desk/check.sh` | A Mac with Xcode and XcodeGen |
| The screens of the Mac | `app/ui/check.sh quick` | A Mac with a person signed in |
| The screens of the iPhone | `app/build.sh ui` | A Mac with Xcode, XcodeGen, and the simulator |
| The iPhone app as for the App Store, unsigned | `app/build.sh archive-check` | A Mac with Xcode and XcodeGen |
| APIs that need a reason in the privacy manifest | `app/check-app.sh --source` | python3 |

CI does not run `app/ui/check.sh quick`, because its Mac has no signed-in person. Run it yourself when you
change a screen, and open the pictures. When the UI tests of the iPhone fail in CI, the run keeps their
pictures for 7 days.

Tests need no signing key of yours and no running relay. Unset `SSH_AUTH_SOCK` when it points at a
real relay.

These tests need Docker. CI runs them, and the shell tests above skip them:

```sh
contrib/tests/containers.sh                                        # the cap and the unlock helper on two distributions
AGENT_SIGN_TEST_DOCKER=docker relay/deploy/tests/update_systemd_test.sh    # the updater under systemd, about 6 minutes
```

## Rules for a change

- Add a test that fails without your change. CI finds shell tests by the name `*_test.sh`, which
  must be executable, and Go fuzz tests by the name `Fuzz*`. A shell test that cannot run prints a
  line that starts with `SKIP:` and exits 0.
- Scripts in `relay/deploy/` are POSIX sh. Scripts for the Mac must work with bash 3.2 and the BSD
  tools.
- A check refuses data that it does not fully understand. Text that the relay's machine chose stands
  under **Reported details** on the card, never between the checked rows.
- A new screen or a new state needs a sample.
  [app/README.md](app/README.md#pictures-of-the-screens) says how to add one.
- The guides have every command that the app shows. A test compares the two, so change both.
- Do not write request data, payloads, PINs, or tokens to a log.
- A new API from Apple's list of APIs that need a reason also needs that reason in the
  `PrivacyInfo.xcprivacy` of `app/App/`, `app/Service/`, and `app/Content/`.
- Add a line to "Next release" in [CHANGELOG.md](CHANGELOG.md) when a user or an operator can notice
  the change. Do not describe how to attack an earlier release.
- Write docs, messages, and commit messages in short, plain sentences: active voice, one idea in
  each sentence, at most 25 words.
- One topic for each commit. The subject says what the commit does:
  `Keep a silent relay out of the card queue`.

You do not have to sign your commits. The owner signs what lands on `main`.

## For the owner

### Land a pull request

Do not use the merge buttons on GitHub. They make a commit that no key in `allowed_signers` signed,
and the updaters then refuse the newest commit of `main`. Merge on your own machine and make sure
that the newest commit has your signature:

```sh
git fetch origin pull/<number>/head:pr-<number>
git switch main && git pull --ff-only
git merge --no-ff -S pr-<number>
.github/scripts/allowed-signers.sh --tip
git push origin HEAD:refs/heads/land-pr-<number>      # wait until "check" is green
git push origin main
```

This is not a release, so nothing installs it.

### Make a release

A release is a signed, newest commit of `main` with the subject `Agent Sign release: <version>`. The
version is 1 to 3 numbers with periods, higher than the last one, for example `1.4.0`. A text can follow
it. Every part reports this version. [docs/operations.md](docs/operations.md#what-gets-installed) says
what the updaters check.

1. In `CHANGELOG.md`, put the version and the date in the heading: `## 1.4.0, 2026-01-31`. Add a new,
   empty `## Next release` above it.
2. Push the commits to a branch, not to `main`:

   ```sh
   git push origin HEAD:refs/heads/release-next
   ```

3. Wait until the job `check` is green.
4. Make the signed release commit on top. It can be empty. Read the subject on the approval card
   before you approve:

   ```sh
   git commit --allow-empty -S -m "Agent Sign release: 1.4.0"
   .github/scripts/allowed-signers.sh --tip      # checks the signature and the version
   git push origin HEAD:refs/heads/release-next
   ```

5. Wait until `check` is green for that commit too.
6. Move `main` forward to the same commit. This push fails when it is not a fast-forward. Then look
   at `main`, do not force the push:

   ```sh
   git fetch origin
   git merge-base --is-ancestor origin/main HEAD && git push origin HEAD:main
   ```

7. On one relay, run `sudo agent-sign-update now`, then `sudo agent-sign health`. When it is good, run
   `agent-sign-desk update now` on the Mac for the other parts.
8. Push no other commit to `main` until every part has the release. A newer commit that is not a release
   hides it.

A key that this release removes from `allowed_signers` cannot sign it. See "Replace a key" in
[docs/operations.md](docs/operations.md#replace-a-key).

### Settings on GitHub

- A ruleset for `main`: no force pushes, no deletion, and the required check `check`.
- Do not require signed commits for all commits, because commits from other people can have no
  signature.
- Dependabot alerts and security updates: on. Land its pull requests as above.
- Actions: require a full commit SHA.
- GitHub stops the weekly run after 60 days with no activity. Turn it on again then.
