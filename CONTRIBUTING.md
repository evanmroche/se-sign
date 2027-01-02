# Contribute to Agent Sign

Issues and pull requests are welcome. This is a personal project, so an answer can take some time.
Report a security problem in private: see [SECURITY.md](SECURITY.md).

## Before you write code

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

CI runs all of these for each pull request, each push to `main`, and the release branches `land-pr-<number>` and
`release-next`. The job `check` passes only when every other job passes. A pull request from a fork can wait until
the owner allows the run.

CI does not test the same files again, and it leaves out tests that a change cannot reach:

- When `main` moves to a commit that passed on a release branch, CI takes that result. It checks only the signature
  and the history.
- A landing on `land-pr-<number>` does the same when the run of its pull request tested exactly the same files. The
  owner must have started it, from a branch of this repo. GitHub keeps the proof of the tested files for 7 days. When `main` moved since
  that run, the files differ, and every job runs.
- A job of a pull request or a landing does not run when it passed before with the same files. That can be on `main`, or
  in a run of a pull request of this repo that the owner started in the last 7 days. It counts also when another job of
  that run failed, or when a new push stopped the run. `.github/scripts/jobs-to-run.sh` has the list of the files that
  each job does not read. Any other file, and each file in `.github/`, counts for every job. A landing takes the whole
  run of its pull request, so the result of one job can be almost 14 days old.
- The job `changes` always checks the guides (`.github/scripts/guides_test.sh`) and the keys that sign updates.

A draft does not run the macOS jobs: `macos`, `apps`, `ui-build`, and `ui`. GitHub runs only five of them at a time, and a
full run has eight. The job `check` of a draft is red when one of them still has to run, so a draft is never the proof for a
landing. Look at the other jobs. `gh pr ready <number>` starts the full run.

`.github/scripts/preflight.sh` runs the jobs that your change can break on your own machines, also before you commit. It takes
the commands from `ci.yml`. It needs Linux, Go, Docker, and Python with PyYAML. The macOS jobs also need a Mac that `ssh`
reaches: `git config agent-sign.mac <host>`. The UI tests run only on GitHub.

`release-next` and the weekly run always run every job. To run all of them on `main`, use
`gh workflow run ci.yml --ref main`.

| What | Command | Needs |
|------|---------|-------|
| Relay, and the same in `e2e/phone/` | `cd relay && gofmt -l . && go vet ./... && go test -race ./...` | Go 1.26.12 |
| Static checks | `staticcheck ./...` and `govulncheck ./...` in `relay/` | The versions in `ci.yml` |
| Fuzz tests | `.github/scripts/fuzz.sh 20s` | Go |
| Shell scripts | `.github/scripts/shellcheck.sh` | shellcheck, the version in `ci.yml` |
| Workflow files | `go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.12` | Go |
| Shell tests | `.github/scripts/shell-tests.sh` | bash, and jq for the release scripts |
| The keys that sign updates, and commits that an updater cannot read | `.github/scripts/allowed-signers.sh` | git, ssh-keygen |
| Login, certificate, and git signature, end to end | `e2e/run.sh test-all` | Docker and Go |
| The time of a signed commit, for the chart in the README | `e2e/run.sh measure` | Docker and Go |
| Swift tests | `app/AgentSignCore/Tests/run.sh` | A Mac |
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

These tests need Docker. CI runs them, and the shell tests above skip them. The first one tests the cap and the
unlock helper on three systems. The second one tests the updater under systemd, and takes about 3 minutes:

```sh
contrib/tests/containers.sh
AGENT_SIGN_TEST_DOCKER=docker relay/deploy/tests/update_systemd_test.sh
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
- The guides have every command that the app shows, and `app/AgentSignCore/Tests/GuideLines.txt` lists them. Two tests
  compare the three, so change all of them.
- A test that reads a file outside of its own folder needs a look at `reads()` in `.github/scripts/jobs-to-run.sh`.
- Do not write request data, payloads, PINs, or tokens to a log.
- A new API from Apple's list of APIs that need a reason also needs that reason in the
  `PrivacyInfo.xcprivacy` of `app/App/`, `app/Gateway/`, `app/Service/`, and `app/Content/`. `app/Gateway/` has the
  file of the app in a build with a push service. It must give the same reasons as the one in `app/App/`.
- Add a line to "Next release" in [CHANGELOG.md](CHANGELOG.md) when a user or an operator can notice
  the change. Do not describe how to attack an earlier release.
- Write docs, messages, and commit messages in short, plain sentences: active voice, one idea in
  each sentence, at most 25 words.
- One topic for each commit. The subject says what the commit does:
  `Keep a silent relay out of the card queue`.

You do not have to sign your commits. The owner signs what lands on `main`.

## For the owner

### With one command

`.github/scripts/release.sh` does all steps of the next two parts. It needs git 2.38. Run it in a clean clone, where git
can sign:

```sh
.github/scripts/release.sh --dry-run --land 12 1.4.0
.github/scripts/release.sh --land 12 1.4.0
```

- It lands each pull request that you name, and then makes the release. Leave out the version to only land.
- It shows what you must read, and waits until you type `yes`. Then it prints the subject that the card must show.
- One landing takes one signature, and a release takes one more. CI runs twice for a release, about 15 minutes each.
- It stops at each thing that it does not expect. Start the same command again to go on.
- It never forces a push. It makes the commit for `CHANGELOG.md` itself, with no signature.

The steps by hand follow.

### Land some pull requests together

`.github/scripts/batch.sh` puts two or three pull requests in one batch. The batch takes one full CI run and one signature:

```sh
.github/scripts/batch.sh 12@<full commit> 14@<full commit>
.github/scripts/release.sh --land <number of the batch>
```

1. The first command merges them into the branch `queue`, and opens a pull request for it. The pull requests stay drafts.
2. Wait until the job `check` of the batch is green. Then run the second command. CI takes the result of the batch.
3. GitHub shows each pull request as merged. One that is still open was left out, or got a newer commit.
   Put it in the next batch.

- The script takes a pull request only when `handover.sh` accepts it: see "Ready" in [AGENTS.md](AGENTS.md#ready).
- The script says which pull requests it left out, and why. Land a change of `.github/` or `allowed_signers`, and a pull
  request of another person, alone.
- There is one batch at a time, and none during a landing or a release. Do not start a release while a batch is open. When
  `main` moves, every job of the landing runs.
- When the batch is red, run its failed jobs again one time. Is it still red? Close it, and test each pull request alone with
  `gh pr ready <number>`:

```sh
gh pr close queue
git push origin --delete queue
```

### Land a pull request

Do not use the merge buttons on GitHub. They make a commit that no key in `allowed_signers` signed,
and the updaters then refuse the newest commit of `main`. Merge on your own machine and make sure
that the newest commit has your signature:

First read each change below `.github/`. The push of `land-pr-<number>` runs the workflow files of the pull
request with the rights of this repo. Compare `main` with the result of the merge:

```sh
git fetch origin pull/<number>/head:pr-<number>
git fetch origin main
git merge-base --all origin/main pr-<number>
result=$(git merge-tree --write-tree origin/main pr-<number>)
git diff --text --no-ext-diff --no-textconv origin/main "$result" -- .github
git diff --text --no-ext-diff --no-textconv origin/main "$result"
```

The last command shows the whole change. Do not use `git diff` with three dots in place of it. When
`git merge-base` prints more than one commit, three dots and the page of the pull request on GitHub can leave out a
change, also a new workflow file.

Then merge in the same shell. The line with `--exit-code` must print nothing. If it prints a change, the merge is not
what you read. Then do not push, and start again:

```sh
git switch main && git pull --ff-only
git merge --no-ff -S pr-<number>
git diff --exit-code "$result" HEAD && .github/scripts/allowed-signers.sh --tip &&
  git push origin HEAD:refs/heads/land-pr-<number>
```

Wait until the jobs `check` and `signed` are green. Then push `main`:

```sh
git fetch origin
.github/scripts/allowed-signers.sh --tip && git push origin main
```

Never fast-forward `main` to a branch that merged `main`, also not to your own. The release checks look for earlier
releases only on the line of first parents. `--tip` refuses such a branch and says what to do.

This is not a release, so nothing installs it now. The next release installs it on every part, as root on
each relay. So read the whole change before you merge it.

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
4. Look at what the release installs. Use the script of a commit that you trust, because a commit of another person
   can change the script. `sudo agent-sign-update status` on a relay shows such a commit as `Installed commit`:

   ```sh
   git show <installed commit>:.github/scripts/allowed-signers.sh | bash -s -- --since-release
   ```

   Read each change that you do not know, and each change of `allowed_signers`. The updaters check only the
   newest commit, so your signature on it stands for every commit below it.
5. Make the signed release commit on top. It can be empty. Read the subject on the approval card
   before you approve. `--tip` checks the signature, the version, and that `origin/main` is on the line of first
   parents:

   ```sh
   git fetch origin
   git commit --allow-empty -S -m "Agent Sign release: 1.4.0"
   .github/scripts/allowed-signers.sh --tip
   git push origin HEAD:refs/heads/release-next
   ```

6. Wait until the jobs `check` and `signed` are green for that commit.
7. Move `main` forward to the same commit. `--tip` looks at the new `origin/main` first. The push fails when it is
   not a fast-forward. Then look at `main`, do not force the push:

   ```sh
   git fetch origin
   .github/scripts/allowed-signers.sh --tip && git push origin HEAD:main
   ```

8. On one relay, run `sudo agent-sign-update now`, then `sudo agent-sign health`. When it is good, run
   `agent-sign-desk update now` on the Mac for the other parts.
9. Push no other commit to `main` until every part has the release, and until the workflow `release` is done. A
   newer commit that is not a release hides it from the updaters. A commit that changes a workflow file stops the
   workflow `release`.

The workflow `release` starts by itself when `ci` is green for the push to `main`. It checks the signature with the
keys of the release before, builds the files, starts each one, and publishes them with the text of `CHANGELOG.md`.
It makes the tag `v<version>`. The updaters do not wait for it, and do not use its files.

A key that this release adds to `allowed_signers`, or removes from it, cannot sign it. `--tip` does not find a key that
is too new, but `release.sh` does. See "Replace a key" in
[docs/operations.md](docs/operations.md#replace-a-key).

### Publish the files of a release again

A failed run leaves at most a draft. Run its failed jobs again on GitHub. The next run replaces the draft, and never
changes a published release.

The workflow needs a green job `check` in the `ci` run for the push of that commit to `main`. A green run for
`release-next` does not count. When that run is red, run its failed jobs again first:

```sh
gh run list --workflow ci.yml --branch main --event push --commit <commit>
gh run rerun <id> --failed
```

After 7 days, GitHub has deleted the build of the UI tests. Then leave out `--failed`.

For a release from before the workflow, start it by hand. GitHub does not let a workflow tag a commit with other
workflow files than `main` has, so push the tag yourself first:

```sh
git push origin <commit>:refs/tags/v<version>
gh workflow run release.yml --ref main -f commit=<commit>
```

After "All old keys are gone" in [docs/operations.md](docs/operations.md#a-key-that-signs-agent-sign-releases), the
workflow refuses the next release, because no key of the last one signed it. Then publish by hand, or change
`.github/scripts/release-verify.sh`.

### Upload to the App Store

The workflow `release` starts the workflow `app-store` for each release. Its job `upload` waits until you approve it on
GitHub. Then it builds and signs the iPhone app, checks it, and uploads it to App Store Connect. To skip a release,
reject the job.

The job `submit` waits for the same approval, so select both environments in the window of GitHub. After the upload, it
waits until Apple has processed the build. Then it makes the version, writes its texts, and submits it to App Review.
**After the approval of Apple, the version goes live by itself.** To upload only, start it by hand with
`-f submit=false`, or approve `app-store` and reject `app-store-submit`. Do not let it wait: it holds back the next try.

- The job `submit` runs only when the repo variable `STORE_SUBMIT` is `on`:
  `gh variable set STORE_SUBMIT --body on`. Delete the variable to go back to an upload only.
- Each version needs its texts in `store/<version>.json` on `main` before the release. Without the file, the workflow
  stops before it asks you. Then add the file when every part has the release, as in step 9 of
  [Make a release](#make-a-release). Start the workflow by hand after that:

  ```json
  {"whats_new": "The text below What is New.", "by_hand": ["Change the privacy label"]}
  ```

- Only `whats_new` is required. `description`, `keywords`, and `promotional_text` change these texts too. Apple keeps
  all other texts and the pictures of the last version.
- `by_hand` names what only a person can do in App Store Connect, for example the privacy label or new pictures. The
  workflow stops and names these steps. When they are done, start it by hand with `-f by_hand_done=true`.
- When `submit` fails, read its last lines. After a fault at Apple or in App Store Connect, correct it there, and run only
  the failed job again. It goes on where it stopped.
- That job reads the texts of the same commit again. To change `store/<version>.json`, land the change, remove a draft
  submission in App Store Connect, and start a new run with a higher `rebuild`.
- When App Review refuses a version, its submission stays open. Answer there, or remove the version from it. Until then,
  the job `submit` of each other version stops.

To start it by hand, for example after Apple refused a build:

```sh
gh workflow run app-store.yml --ref main -f version=1.4.0 -f rebuild=1
```

- Apple takes each build number only once, so use a higher `rebuild` for each new try. When the result of an upload is
  not known, look in App Store Connect first.
- `-f send=false` only builds, signs, and checks the app. It sends nothing to Apple. Use it to test new credentials.
- It also works for a release from before this workflow, for example 1.2.0.

#### The credentials from Apple

Do this once, and again each year before the certificate and the profiles end. You need the settings file of the store
app, `~/.config/agent-sign/store.env`, with `AGENT_SIGN_APPLE_ID`.

1. Run `.github/scripts/store-secrets.sh request`. It makes a private key and a request for a certificate.
2. Make an **Apple Distribution** certificate with that request, and download it:
   https://developer.apple.com/account/resources/certificates/add
3. Make three **App Store Connect** profiles with this certificate, and download them. They are for the bundle ID of the
   app, for `.service`, and for `.content`: https://developer.apple.com/account/resources/profiles/add
4. Make a team key with the role **Developer**, and download it. It can upload, but it cannot submit to App Review:
   https://appstoreconnect.apple.com/access/integrations/api
5. Put the five files in one folder. Then check them and send them to GitHub:

   ```sh
   .github/scripts/store-secrets.sh save <folder> <key ID> <issuer ID>
   ```

6. Delete the folder. Test the credentials with `-f send=false`.

The job `submit` needs a second team key, with the role **App Manager**. Make it only after a real upload worked:

```sh
.github/scripts/store-secrets.sh submit-key <AuthKey_....p8> <key ID> <issuer ID>
```

This key can submit and release each app of the team. So it has an environment of its own, `app-store-submit`, and
the job with this key runs no code of the app. Never use a key with the role Admin. When a secret can be known to another person, revoke the
certificate and the key at Apple first.

### Settings on GitHub

- The environments `app-store` and `app-store-submit`: you as the required reviewer, no bypass for administrators, and
  only the branch `main`. They hold the secrets of the upload and of the submission.
- A ruleset for `main`: no force pushes, no deletion, and the required checks `check` and `signed`. The workflow
  `signed` runs only for `land-pr-<number>` and `release-next`. So the newest commit of a pull request cannot go to `main` by
  mistake. This does not stop somebody who changes the workflows on purpose. `signed` wants a key that
  `main` already has. When all old keys are gone, take it out of the ruleset for one landing.
- A ruleset for the tags `v*`: no updates and no deletion. Do not block their creation, because the workflow
  `release` makes them.
- Releases: turn on release immutability.
- Do not require signed commits for all commits, because commits from other people can have no
  signature.
- Dependabot alerts and security updates: on. Land its pull requests as above.
- Actions: require a full commit SHA.
- GitHub stops the weekly run after 60 days with no activity. Turn it on again then.
