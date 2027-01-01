# HomeChat releases

Ordinary PRs, including Dependabot updates, follow [the local checks](../AGENTS.md#checks) and record relevant device results or gaps. Leave the app version and build number unchanged. Merging these PRs does not trigger a release.

When a release is requested, open **one dedicated release PR at a time** from current `main`. It collects the changes already merged since the last release. Only this PR owns the version bump, candidate builds and build record below. Specify the target platforms up front.

Keep `main` open to ordinary merges. Fix bugs found during testing in separate ordinary PRs targeting `main`.

Before each candidate, merge the latest `origin/main` into the release branch with `git fetch origin && git merge origin/main`. Include the fixes, rerun the relevant checks and record the new candidate separately.

## Server container image

Go derives the server version from the [server module](../server/go.mod) and Git history. The [root module](../go.mod) identifies the repository so Go recognizes `server/vX.Y.Z` tags independently of mobile tags. No server version constant needs updating. The [server release workflow](../.github/workflows/server-release.yml) builds both the source and prebuilt Linux amd64 images and checks FFmpeg, health, metrics and the embedded web client on server PRs.

Before the first v2 or later major release, update the [module path and internal imports](https://go.dev/ref/mod#major-version-suffixes) for the new major version (for example, `github.com/hangxie/home-chat/server/v2`). Otherwise Go ignores the new major tag and the version check blocks publication.

After the release PR merges and publication is approved, tag the tested commit on `main` as `server/vX.Y.Z` and push that tag. The workflow publishes the tested image as `ghcr.io/hangxie/home-chat:X.Y.Z` only when the version returned by `/health` matches the tag. The image packages the tested amd64 executable using the Dockerfile’s `prebuilt` stage. The workflow builds static Linux amd64 and arm64 executables on PRs and tags. It checks the embedded web client and health response on both architectures, using QEMU for arm64, and compares both versions with the image. After the image is pushed, a tag-only job verifies the checksums and creates the GitHub Release with `home-chat-linux-amd64`, `home-chat-linux-arm64`, and `SHA256SUMS`. It leaves the repository’s Latest designation unchanged. Mobile tags do not publish server assets.

## Build a mobile candidate, test it, then release

Run each block in Bash, including the surrounding parentheses. They isolate failures and shell options from your terminal. Stop on any failed block. Supply required variables in the same invocation.

### Version and build record

Before each release candidate, commit the intended final version and candidate build number as `version: X.Y.Z+B` in [pubspec.yaml](../pubspec.yaml). Start at `rc1` for each version. Use a build number higher than the last committed, tested, installed or published number across both platforms. Check earlier PR build records, GitHub Releases and any store uploads.

On Android, check the installed version with `adb -s "$DEVICE" shell dumpsys package com.xiehang.home_chat | grep versionCode`. `install -r` rejects a lower `versionCode` and an APK signed with a different key. Debug keys differ per machine, so build every candidate for a device on the same machine. Ask before uninstalling because it deletes local settings.

Keep one build record in a comment on the release PR. For each candidate record `vX.Y.Z-rcN`, commit SHA, build number, artifact name, device, OS, routes tested, results and gaps. Update it after each test.

If posting is not authorized, prepare the comment for the maintainer. Reserve Git tags for final releases.

### Device builds

After local checks and before any signing changes, verify a clean tree and copy the printed SHA into the candidate’s build record. Stop on failure. Repeat this check for the final release commit before configuring distribution signing.

```bash
(
status=$(git status --porcelain) || exit 1
test -z "$status" || exit 1
git rev-parse HEAD
)
```

Run each platform block as one Bash command. Supply `RC` (the positive sequence number, such as `1`) and `DEVICE` in that same invocation. Each block reads the committed version independently, including after Xcode changes local signing settings. Each block prints HEAD first; confirm it matches the recorded SHA.

These blocks call `flutter` directly instead of Make so no `.env.local` values or exported tokens are embedded in the artifacts. Enter endpoints and tokens in the app's Settings for testing.

#### Android

Set `DEVICE` to the intended serial from `adb devices`. [Gradle](../android/app/build.gradle.kts) currently signs release builds with the debug key. Use these APKs for local device testing only.

**Android distribution is blocked until a separate reviewed change configures production signing.** Never improvise signing in a release worktree.

```bash
(
set -e
git rev-parse HEAD
version=$(git show HEAD:pubspec.yaml | awk '$1 == "version:" {print $2}')
[[ "$version" =~ ^([0-9]+[.][0-9]+[.][0-9]+)[+]([0-9]+)$ ]] || exit 1
name=${BASH_REMATCH[1]}
build=${BASH_REMATCH[2]}
: "${name:?}" "${build:?}" "${RC:?}" "${DEVICE:?}"
[[ "$RC" =~ ^[1-9][0-9]*$ ]] || exit 1
candidate="v$name-rc$RC"
flutter build apk --release --build-name="$name-rc$RC" --build-number="$build" &&
  cp build/app/outputs/flutter-apk/app-release.apk "build/home-chat-$candidate.apk" &&
  adb -s "$DEVICE" install -r "build/home-chat-$candidate.apk"
)
```

#### iPhone

`make build-ios` skips signing. On a Mac, pair the iPhone and enable Developer Mode.

Open `ios/Runner.xcworkspace` in Xcode, sign in under Settings → Accounts and open Runner → Signing & Capabilities.

The project has no team set. Select the app owner’s Apple Developer team for `com.xiehang.homeChat` and use [automatic signing](https://docs.flutter.dev/deployment/ios#review-xcode-project-settings) to obtain a development certificate and provisioning profile covering the bundle ID and phone. If the team or profile is unavailable, report the blocker.

Selecting a team changes the tracked `ios/Runner.xcodeproj/project.pbxproj`. Inspect `git status --short` and `git diff` before building. Allow only the temporary `DEVELOPMENT_TEAM` edits made for this build.

Record the source SHA **plus the local signing override** in the build record. Leave tracked xcconfig files untouched.

Use the identifier from `xcrun devicectl list devices` as `DEVICE`. Keep the iOS version numeric and record the RC label alongside `Runner.app` in the PR.

```bash
(
set -e
git rev-parse HEAD
version=$(git show HEAD:pubspec.yaml | awk '$1 == "version:" {print $2}')
[[ "$version" =~ ^([0-9]+[.][0-9]+[.][0-9]+)[+]([0-9]+)$ ]] || exit 1
name=${BASH_REMATCH[1]}
build=${BASH_REMATCH[2]}
: "${name:?}" "${build:?}" "${RC:?}" "${DEVICE:?}"
[[ "$RC" =~ ^[1-9][0-9]*$ ]] || exit 1
flutter build ios --release --build-name="$name" --build-number="$build" &&
  xcrun devicectl device install app --device "$DEVICE" build/ios/iphoneos/Runner.app
)
```

After success or failure, close Xcode and inspect the diff again.

Only if the project file still contains exclusively your temporary team edits, run `git restore --worktree -- ios/Runner.xcodeproj/project.pbxproj`.

If other edits appear, preserve them and ask. Verify `git status --porcelain` is empty before proceeding. Apply the same signing precautions to the final iOS archive.

### Acceptance and release

1. Test the installed candidate with typed chat, push-to-talk and several consecutive hands-free turns. Verify transcription, reply text, audible playback and microphone recovery. For audio changes cover cold starts, mode switches, barge-in off and on, app switching, navigation prompts, calls and return of audio focus.
2. On Android test the phone, Bluetooth and Android Auto separately. On iPhone test the phone, a Bluetooth headset using HFP for two-way audio and stereo A2DP output with an available microphone. Record the actual input and output before, during and after capture because iOS can switch profiles. CarPlay is outside the current test scope unless explicitly requested.
3. After device validation passes, commit the next build number for the final build, keeping `X.Y.Z` unchanged. Obtain review and passing CI. Immediately before merging, run the following from the release branch. Supply `RC_SHA` from the **passing candidate’s entry** in the release PR build record.

   ```bash
   (
   set -e
   : "${RC_SHA:?}"
   git fetch origin
   test "$(git rev-parse HEAD)" = "$(git rev-parse '@{u}')"
   git merge-base --is-ancestor origin/main HEAD
   git diff "$RC_SHA" HEAD
   )
   ```

   The block also confirms that local `HEAD` matches the pushed PR head. If `main` advanced, merge it into the release branch and repeat the checks. Only documentation and the final build number may differ from the passing candidate. For any other change, including fixes, dependencies or build settings, increment both RC and build numbers, rebuild and retest before merging. Documentation alone does not invalidate a passing candidate.
4. After merge, read `RC_SHA` again from the passing candidate’s record and `MERGED_SHA` from the release PR’s merge commit. In the same shell, fetch origin and run `(git diff "${RC_SHA:?}" "${MERGED_SHA:?}")`. Apply the same comparison rule. If an unexpected change slipped in, stop publication and prepare a new candidate in a follow-up release PR.
5. When release is authorized, create a detached worktree from the primary checkout. Set `MERGED_SHA` again and choose an unused `RELEASE_WT` path (for example, `../release-vX.Y.Z`).

   ```bash
   (
   set -e
   : "${MERGED_SHA:?}" "${RELEASE_WT:?}"
   git fetch origin
   git worktree add --detach "$RELEASE_WT" "$MERGED_SHA"
   )
   ```

   Switch to that worktree, run `make deps` and repeat the clean-tree check before signing. Confirm the printed SHA matches the release PR’s merge commit. Verify `pubspec.yaml` matches the intended `vX.Y.Z` tag and final build number. Use production signing and verify the embedded version and signature. Smoke-test the final Android APK on a device. An App Store IPA cannot be installed directly, so upload it to App Store Connect and smoke-test it through TestFlight. Never distribute debug-signed or unsigned builds.
6. After verification below passes for the approved platforms, tag that commit `vX.Y.Z`. Publish release notes, commit SHA, build number, tested platforms and known limitations in GitHub Releases. Attach only approved, distribution-signed Android APKs there. Release the TestFlight-tested build from App Store Connect for authorized iOS distribution and link it in the release notes. Keep unapproved platforms unpublished.
7. After publication, save any artifacts you need outside the detached worktree. Leave it with `ExitWorktree` if applicable and return to the primary checkout. Set `RELEASE_WT` to the path used in step 5 and run `(git worktree remove "${RELEASE_WT:?}")`. If Git refuses, inspect the worktree for signing edits or other changes. Never force removal.

### Verify the final artifacts

For Android, use the SDK Build Tools on `PATH` and set `APK` to the final APK. Match `versionName` and `versionCode` against the merged `pubspec.yaml` and the signer SHA-256 fingerprint against the approved release certificate. A valid debug signature still fails this check.

```bash
(
set -e
: "${APK:?}"
aapt2 dump badging "$APK" | grep "^package:"
apksigner verify --verbose --print-certs "$APK"
)
```

For iOS, configure the authorized distribution team and profile as described above. Run this entire block from the clean release worktree with only the reviewed signing override.

Start with an empty IPA output directory to avoid selecting a stale export. Flutter reads the final version and build number from `pubspec.yaml`.

Match both version fields against the merged version and build number. Confirm the expected bundle ID, distribution authority and team. Stop publication on any mismatch or failed verification.

```bash
(
set -e
shopt -s nullglob
ipas=(build/ios/ipa/*.ipa)
(( ${#ipas[@]} == 0 )) || exit 1
flutter build ipa --release --export-method=app-store
ipas=(build/ios/ipa/*.ipa)
(( ${#ipas[@]} == 1 )) || exit 1
tmp=$(mktemp -d)
unzip -q "${ipas[0]}" -d "$tmp"
APP="$tmp/Payload/Runner.app"
plutil -extract CFBundleShortVersionString raw "$APP/Info.plist"
plutil -extract CFBundleVersion raw "$APP/Info.plist"
codesign --verify --deep --strict "$APP"
codesign -dv --verbose=4 "$APP"
)
```
