# HomeChat

Start with [setup](README.md) and [design](docs/design.md).

## Workflow
- Make each change in its own worktree, branched from freshly fetched `origin/main`.
- Keep the primary checkout on `main`.
- Remove the worktree and branch after the PR merges.
- Ask first if either has uncommitted or unpushed work.

## Code
- Never hard-wrap new Markdown prose. Use one line per paragraph or list item.
- Keep the existing wrapping of `docs/design.md` until it is reflowed on its own.
- Keep one implementation per feature. Scope native edits by platform.
- Update `docs/design.md` when documented behavior or settings change.
- See `lib/state/chat_controller.dart` for turns and `lib/core/` for VAD.
- Test `lib/services/` API edits in `test/services/backend_pipeline_test.dart`.
- Use `isZh` for English and Chinese in `lib/l10n/app_localizations.dart`.
- Keep `lib/ui/` strings in that class. Do not generate ARB files.
- Audio spans `lib/audio/` and `ios/Runner/AppDelegate.swift`.
- Check Android manifest permissions against `MainActivity.kt`.
- See `HandsFreeService.kt` and `VoicePcmPlayer.kt` for Android audio.

## Checks
- Match the Flutter and Java versions in `.github/workflows/check.yml`.
- Run `make deps` in new worktrees and on pubspec or lockfile changes.
- Run `make format` for Dart edits and `make check` for code changes.
- Run `make build-apk` for `android/` and `make build-ios-sim` for `ios/`.
- Run both builds for dependency bumps. Explain skipped checks.
- Keep Make builds private; they can embed `.env.local` and exported tokens.
- Never copy `.env.local` into a worktree. Set `ENV_FILE` to the primary checkout's copy.
- Add regression tests. Mock native channels where practical.
- For hardware issues record steps, device results and gaps.
- For docs alone check links, commands and `git diff --check`.

## PRs and releases
- Use imperative commit subjects under 72 characters. No AI attribution.
- First push with `git push -u origin HEAD`.
- Get approval before pushing to main or rewriting shared history.
- Keep PRs short. Explain the problem and fix. Put test details in comments.
- Only dedicated [release PRs](docs/release.md) bump versions.
- For release PRs, build an RC, test on devices and publish after merge and approval.
- Publish release notes only on GitHub Releases. Do not create or update changelog or release notes files in this repository.
