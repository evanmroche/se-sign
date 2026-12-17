# Releasing SE Sign Desk

The workflow `.github/workflows/desk-release.yml` builds SE Sign Desk for the Mac and publishes it.
A tag `desk-vX.Y.Z` starts it. The workflow does these steps:

1. It waits for a reviewer to approve the environment `desk-release`.
2. It checks that the tagged commit is on `main`. A tag on another branch fails.
3. It checks that X.Y.Z is higher than the last `desk-v*` release.
4. It runs `swift test` in `app/SESignCore`.
5. It builds a universal binary (arm64 and x86_64).
6. It runs `app/desk/bundle.sh`. The bundle gets version X.Y.Z, the run number as its build
   number, your team ID in `SESignTeamID`, and the repo of the workflow in `SESignUpdateRepo`.
7. It signs the app with your Developer ID certificate and the hardened runtime.
8. It notarizes the app with Apple and staples the ticket to it.
9. It publishes `SE-Sign-Desk.zip` and `SE-Sign-Desk.zip.sha256` on a release named after the tag.

The desk app reads these releases to update itself. Do not rename the assets.
A release gets signing power on each Mac that installs it. So only the owner can start one.

## Protect the release

Do these steps once, in the GitHub repo:

1. Open Settings, then Environments. Create the environment `desk-release`.
2. In that environment, turn on "Required reviewers". Add yourself, the owner of the repo.
3. Put the six secrets below in that environment, as environment secrets. Do not add them as
   repository secrets. Delete any repository secrets with the same names.
4. Open Settings, then Rules, then Rulesets. Create a tag ruleset for the pattern `desk-v*`.
   Restrict creation, update, and deletion of these tags. Add only yourself to the bypass list.

Each step of the workflow gets only the secrets that it uses. A job without the environment
gets no secret.

## Set the secrets

Add these secrets to the environment `desk-release`, under Settings, Environments.
If one secret is missing, the workflow stops. It never publishes an unsigned app.

| Secret | Value |
|--------|-------|
| `DESK_CERT_P12_BASE64` | Your "Developer ID Application" certificate and its private key, exported as a `.p12` file, in base64. |
| `DESK_CERT_PASSWORD` | The password of that `.p12` file. |
| `DESK_TEAM_ID` | Your Apple Developer team ID (10 characters). |
| `NOTARY_KEY_ID` | The key ID of an App Store Connect API key. |
| `NOTARY_ISSUER_ID` | The issuer ID of that API key. |
| `NOTARY_KEY_P8_BASE64` | The `.p8` file of that API key, in base64. |

To make the certificate secrets:

1. Open Keychain Access on your Mac.
2. Find "Developer ID Application: <your name> (<team ID>)". If you do not have it, create it at
   developer.apple.com, under Certificates.
3. Export the certificate and its key as a `.p12` file. Set a strong password.
4. Run `base64 -i cert.p12 | pbcopy`, and paste the result into `DESK_CERT_P12_BASE64`.
5. Delete the `.p12` file.

To make the notary secrets:

1. In App Store Connect, open Users and Access, then Integrations, then App Store Connect API.
2. Create a team key with the Developer role.
3. Copy the key ID and the issuer ID into `NOTARY_KEY_ID` and `NOTARY_ISSUER_ID`.
4. Download the `.p8` file. You can download it only once.
5. Run `base64 -i AuthKey_<key ID>.p8 | pbcopy`, and paste the result into `NOTARY_KEY_P8_BASE64`.

You can also set a secret with the GitHub CLI, for example
`gh secret set DESK_TEAM_ID --env desk-release --body <team ID>`.

## Cut a release

1. Merge the changes into `main`.
2. Tag a commit of `main` and push the tag:

   ```sh
   git switch main
   git pull
   git tag desk-v1.0.0
   git push origin desk-v1.0.0
   ```

3. Open the run in the Actions tab. Approve the deployment to `desk-release`.
4. Watch the run. Notarization takes from 2 to 15 minutes.
5. Check the release `desk-v1.0.0`. It has `SE-Sign-Desk.zip` and `SE-Sign-Desk.zip.sha256`.

The tagged commit must be on `main`. Otherwise the run fails before it signs.
Each new version needs a higher X.Y.Z than the last release. The updater compares versions.
Each part of X.Y.Z is a number with no leading zero and at most 9 digits.

To test the build without a release, run the workflow by hand in the Actions tab, and give a
version. The run also needs the approval for `desk-release`. It keeps the zip as an artifact
of the run and publishes nothing.

## Install a release

1. Download `SE-Sign-Desk.zip` from the release.
2. Run `app/desk/install.sh --from-zip ~/Downloads/SE-Sign-Desk.zip --team <TEAMID>`.
   TEAMID is the team ID in `DESK_TEAM_ID`. You can set `SESIGN_DESK_TEAM` instead of `--team`.

The script refuses the zip unless all of these are true:

- The zip holds exactly one top-level `SE Sign Desk.app`.
- `codesign --verify --deep --strict` accepts the app.
- The signature carries the team ID that you gave.
- Gatekeeper reports `source=Notarized Developer ID`.
- The bundle ID is `se-sign.desk`, and `SESignTeamID` in its Info.plist is your team ID.

Then it installs the app in
`~/Applications` and starts it. A release install updates itself. A source install
(`app/desk/install.sh` with no option) has no team ID, so it does not update itself.
