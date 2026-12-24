# Contribute to Agent Sign

Issues and pull requests are welcome. This is a personal project, so an answer can take some time.
Report a security problem in private: see [SECURITY.md](SECURITY.md).

## Before you write code

- For a larger change, open an issue first.
- Read [docs/design.md](docs/design.md). It is the contract between the relay and the devices. When
  you change what goes over the wire, change that file in the same pull request.
- Keep old versions in mind. An upgrade must not need a new pairing, and stored files must load from
  the old format. New fields are optional.
- Do not put personal data in the repo: no real host names, addresses, team IDs, device IDs, or
  keys. Use `example.com`, `10.0.0.x`, and the names that the docs use.

## Layout

| Path | What | Language |
|------|------|----------|
| `relay/` | The relay, its command line, and the git wrapper | Go |
| `relay/deploy/` | Build, install, and update scripts | POSIX sh |
| `app/AgentSignCore/` | The checks, the relay client, and the desk | Swift |
| `app/App/`, `app/Service/`, `app/Content/` | The iPhone app and its extensions | Swift |
| `contrib/` | The unlock helper and the session cap | sh, bash |
| `e2e/` | The end-to-end test on Linux | Go, bash |

## Checks

CI runs all of these for each push and pull request. The job `check` passes only when every other
job passes. A pull request from a fork can wait until the owner allows the run.

| What | Command | Needs |
|------|---------|-------|
| Relay | `cd relay && gofmt -l . && go vet ./... && go test -race ./...` | Go 1.26.12 |
| Static checks | `staticcheck ./...` and `govulncheck ./...` in `relay/` | The versions in `ci.yml` |
| Fuzz tests | `.github/scripts/fuzz.sh 20s` | Go |
| Shell scripts | `.github/scripts/shellcheck.sh` | shellcheck, the version in `ci.yml` |
| Shell tests | `.github/scripts/shell-tests.sh` | bash |
| The keys that sign updates | `.github/scripts/allowed-signers.sh` | git, ssh-keygen |
| Login, certificate, and git signature, end to end | `e2e/run.sh test` | Docker and Go |
| Swift tests | `cd app/AgentSignCore && swift test` | A Mac |
| Apps | `app/desk/check.sh` | A Mac with Xcode and XcodeGen |

Tests need no signing key of yours and no running relay. Unset `SSH_AUTH_SOCK` when it points at a
real relay.

These tests run only when you ask for them, because they need Docker:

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
- A check refuses data that it does not fully understand. Text that the relay's machine chose is
  labeled as its claim.
- Do not write request data, payloads, PINs, or tokens to a log.
- Add a line to "Next release" in [CHANGELOG.md](CHANGELOG.md) when a user or an operator can notice
  the change. Do not describe how to attack an older version.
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

The updaters install the newest commit of `main` only when its subject starts with
`Agent Sign release: ` and a trusted key signed it.

1. In `CHANGELOG.md`, put the date in the heading: `## Release of 2026-01-31`. Add a new, empty
   `## Next release` above it.
2. Push the commits to a branch, not to `main`:

   ```sh
   git push origin HEAD:refs/heads/release-next
   ```

3. Wait until the job `check` is green.
4. Make the signed release commit on top. It can be empty. Read the subject on the approval card
   before you approve:

   ```sh
   git commit --allow-empty -S -m "Agent Sign release: clearer cards and safer updates"
   .github/scripts/allowed-signers.sh --tip
   git push origin HEAD:refs/heads/release-next
   ```

5. Wait until `check` is green for that commit too.
6. Move `main` forward to the same commit. This push fails when it is not a fast-forward. Then look
   at `main`, do not force the push:

   ```sh
   git fetch origin
   git merge-base --is-ancestor origin/main HEAD && git push origin HEAD:main
   ```

7. On one relay, run `sudo agent-sign-update now`, then `sudo agent-sign health`. When it is good, let the
   others update.
8. Push no other commit to `main` until every relay and desk has the release. A newer commit that is
   not a release hides it.

A key that this release removes from `allowed_signers` cannot sign it. See "Replace a key" in
[docs/operations.md](docs/operations.md#replace-a-key).

### Settings on GitHub

- A ruleset for `main`: no force pushes, no deletion, and the required check `check`.
- Do not require signed commits for all commits, because commits from other people can have no
  signature.
- Dependabot alerts and security updates: on. Land its pull requests as above.
- Actions: require a full commit SHA.
- GitHub stops the weekly run after 60 days with no activity. Turn it on again then.
