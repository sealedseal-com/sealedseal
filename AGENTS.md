# Instructions for developers (humans and agents)

SealedSeal is an encrypted vault for private files on iPhone, iPad and Mac. What it must do is in `docs/specification.md`, why in `docs/design-decisions.md`, the phases in `docs/build-plan.md` and the detailed plans in `docs/superpowers/plans/`.

## Language

- Code, identifiers, file names, comments, documentation, issues, PRs and commit messages: **English**.
- UI texts go through localization, never hardcoded. English is the source language, Czech is the second one.

## Repository structure

- `Packages/` – Swift packages with the core. Dependencies point only downwards.
- `Apps/` – thin app targets on top of the packages (from phase 2 on).
- `Spikes/` – throwaway prototypes of phase 0. Nothing in `Packages/` or `Apps/` may depend on them. Results are in `docs/spikes/`.
- `docs/` – specification, decisions, plans.

## Build and tests

Xcode comes from the environment (`xcode-select` may point elsewhere; do not switch it):

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

- `make test` – tests of all packages; one package: `make test TEST_PACKAGES=Packages/<Package>`.
- Run tests only through `make test` or `scripts/safetest.sh`: they give each run its own `TMPDIR` and remove it also after a crash or a kill; tests create files only in `FileManager.default.testDirectory`, which takes it from there, and keep settings only in `MemoryDefaults`.
- `make test` runs at most two tests of `SealedSealUI` at once (`UI_TEST_WIDTH`), because nearly all of them need the main actor. The time limit of a test starts only when it gets its turn, but the time in the line "passed after" also contains the waiting before it; for the real time of one test run it alone: `scripts/safetest.sh swift test --build-system swiftbuild --package-path Packages/SealedSealUI --filter <test>`.
- `make lint` – SwiftLint and swift-format; `make format` fixes the formatting.
- `make build-macos` – generates `SealedSeal.xcodeproj` from `project.yml` with XcodeGen and builds the Mac app, unsigned. To sign, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig`. `make generate` only generates the project; it is never committed.
- `make build-ios` – builds the iPhone and iPad app for the simulator SDK, unsigned. It does not start a simulator.
- `make package-macos` – builds the Release app, signs it with a Developer ID, packs it into `build/package/SealedSeal-<version>.dmg` and checks the result; it never starts the app. The identity is `DEVELOPER_ID_IDENTITY` (name or hash) from the environment or `Config/Local.xcconfig`. Notarization, the only step that uploads anything, runs only when `NOTARY_PROFILE` is set. Options: `PACKAGE_FLAGS="--ad-hoc"` for a build without an identity, `PACKAGE_FLAGS="--label alpha"` for a label in the file name. Touch ID needs a Developer ID provisioning profile: set `PROVISIONING_PROFILE` to its file (environment or `Config/Local.xcconfig`, never in the repository); the script checks it, embeds it and adds the application identifier and the Keychain access group with the team from it. Without a profile and in an ad hoc build the app does not offer Touch ID. A new entitlement must also be added to the check in `scripts/package-macos.sh`.
- Sync through iCloud is off in every build unless `SYNC_ENABLED = YES` is set in `Config/Local.xcconfig` (for `make package-macos` also in the environment). Only then does the app get the container and the entitlements for iCloud, push notifications and the network, and the profile must allow them. Unsigned and ad hoc builds never have them. The iPhone and iPad app then also uses `InfoSync.plist` with the work in the background; keep it the same as `Info.plist` otherwise. Every build with sync, also a development one, uses the production environment of CloudKit, so the schema must be deployed there first (`docs/cloudkit-schema.md`). A new record type or field must also be added to `Config/CloudKitSchema.ckdb`; in production it can never be removed. `CloudKitDatabase(bundle:)` returns `nil` without a container; never create a `CKContainer` in another way, CloudKit ends an app without the entitlement.
- The share extension of the iPhone and iPad app is the target `SealedSeal-iOS-Share`, a thin controller over `Packages/SealedSealShare`; the app embeds it, so `make build-ios` builds both. A signed build needs the App Group `group.com.sealedseal.app` assigned to both App IDs. The extension must not link `SealedSealUI` or the sync, and it only ever reads the key.
- Run every other build or test through `scripts/safetest.sh <command>`, which stops it above 8 GB of memory or after 30 minutes. If it kills something (exit code 137), stop and report it. After a failed `swift test` it also says whether macOS probably killed a process during a coordinated file access; that is not a failure of a test, see #96.

The repository is public. Never commit a Team ID, personal data, absolute home paths or a personal e-mail address; commit with a GitHub noreply address.

## Security rules

- Readable data and keys never go to disk, logs, error messages, the clipboard or a temporary file. In tests only made-up data may be written. The first exception, approved by the owner: the user can copy a newly created recovery key with a button, only through `RecoveryKeyClipboard` and with the protection described in `docs/specification.md`, section 3. The second exception, approved by the owner: temporary readable copies of files the user shares to another app on iPhone and iPad, only through `ReadableCopies` and with the protection and the deletion described in `docs/specification.md`, section 5.
- Cryptography only as described in the specification and the plans. Do not invent formats, parameters or shortcuts; if something does not fit, stop and ask.
- Format strings, byte layouts and frozen test vectors do not change without a new format version.
- No new dependency beyond those in `docs/build-plan.md` without the owner's approval.

## Rules for developers

- Do only what is in the issue and touch only the files it lists. Put extra ideas into the PR description ("Out of scope").
- Tests are part of every change of the core: first a failing test, then the code. No `TODO` without a link to an issue.
- A fix starts with a test that reproduces the problem. Verify with data of a realistic size, not only with tiny samples.
- When a change alters something described in `docs/`, update the document in the same PR.
- If you do not know (unclear task, conflict with the specification), stop and describe the question instead of guessing. Product decisions belong to the owner.
- Never start an app on the Mac somebody works on, neither directly nor through a script (`open`, `osascript`, the app binary, Simulator.app): it takes the focus. Tests must not show windows or play sound. If a check in a running app is really necessary, stop, say what would start, why and for how long, and wait for an explicit yes of the owner; it is valid for one run only.
- Do not overload the machine: one build or test run at a time per developer, only the affected package, no stress loops.

## Branches and PRs

- Never commit directly to `main`. Work in an isolated git worktree on a branch from the current `origin/main`.
- Branch name: `feat/<issue>-<description>`, `fix/…`, `infra/…`, `spike/…`.
- Small commits with an English message in the imperative mood.
- Before opening the PR and before every Codex round, merge `origin/main` (merge, not rebase; no force push) and verify tests and lint again. After Codex approval only on a conflict.
- PR description follows `.github/pull_request_template.md` and contains the results of the tests and `Closes #N`.

## Review and merge

- There is no separate first review: once tests and lint pass, open the PR. Codex (`chatgpt-codex-connector[bot]`) reviews it.
- Codex starts by itself when a PR is opened. After a push of a merge commit, or when it does not react, request it with the comment `@codex review`.
- Every Codex comment gets a fix or a reply with reasons. A PR with an unanswered comment is not merged.
- **The developer does not merge.** After Codex approval of the current commit and green CI, the coordinator squash-merges, deletes the branch and removes the worktree.

## Agentic dev

Development is driven by the plugin [`agentic-dev`](https://github.com/jvaclavovic/agentic-dev): the coordinator (main session in Orca) follows the skill `agentic-dev:coordinator`, developers are Orca workers following `agentic-dev:feature-worker`. These values take precedence over the defaults in the skills:

| Setting | Value |
| --- | --- |
| Developer model | Claude Opus 5.6 (`claude-opus-5-6`) |
| Concurrent developers | at most 5 |
| First review | skipped, Codex reviews directly |
| Tests | `make test TEST_PACKAGES=Packages/<Package>` for affected packages |
| Lint | `make lint` |
| Local time limit | tests of one package 15 min, lint 5 min |
| CI workflow | `CI` (`.github/workflows/ci.yml`), runs on every push to a PR |
| Concurrent CI runs with macOS | at most 4 |
| PR size cap | ~800 added lines, larger issues are split |
| Codex | acknowledgement within 5 min, result within 20 min, at most 3 rounds with findings |
| CI | queue 15 min, run 30 min |
