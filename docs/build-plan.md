# SealedSeal – Build Plan

The build proceeds in phases, each ending in something that can be tried on its own. The specification is in [specification.md](specification.md). Detailed implementation plans for individual phases live in [superpowers/plans/](superpowers/plans/); so far there are plans for phases 1, 2 and 3.

## Technical decisions for the build

The specification leaves the language and UI technology to the builder. This plan chooses them as follows:

| Area | Choice | Reason |
| --- | --- | --- |
| Language | Swift 6 | The native language of all three platforms, with direct access to CryptoKit, CloudKit, AVFoundation and PDFKit |
| UI | SwiftUI, one shared codebase for iPhone, iPad and Mac | Width-based layout is in the specification; system components where SwiftUI is not enough (player, PDF) |
| Structure | Swift packages for the core, thin app targets on top | Encryption and sync can be tested without launching the app |
| Argon2id | [Swift-Sodium](https://github.com/jedisct1/swift-sodium) 0.11.0 | CryptoKit does not offer Argon2id; the exact call signature must be checked when phase 1 starts |
| Tests | Swift Testing, `swift test` | Part of the toolchain |

## Phases

| Phase | What it produces | Done when |
| --- | --- | --- |
| 0. Up-front spikes | Throwaway prototypes of the five risks in the specification | Each risk has a written result and a decision on whether the main or the fallback approach applies |
| 1. Crypto core | The `SealedSealCore` package: keys, wrapping with the password and the recovery key, chunked file encryption, catalog encryption | Tests pass, including frozen format test vectors |
| 2. Local storage | The catalog in a local database, an encrypted chunk cache, pinning and releasing | A file can be imported, the app closed, and the file read again with no network |
| 3. Sync | Transfer of the catalog, chunks and thumbnails through the private CloudKit database, resuming interrupted transfers | Two devices agree on the content even after a network interruption and after storage was full |
| 4. Vault and lock | Vault setup, password, recovery key, Keychain with biometrics, auto-lock, window cover, blocking while screen or audio is shared | A manual scenario passes: set up, lock, unlock with biometrics, add a second device with the password, recover with the key |
| 5. Browsing and files | Folders, list and grid, import, export, trash, item statuses | Matches the screen designs for Mac and for a narrow window |
| 6. Viewers | Photos, PDF, TXT, video with seeking and full screen | Nothing is written to disk in readable form; video plays even when stored in iCloud only |
| 7. Finishing | Settings, EN and CS localization, the remaining screens, App Store preparation | The app passes a point-by-point check against the specification |

Phases 2 to 7 each get their own implementation plan just before they start, because they depend on the results of phase 0.

## Phase 0: up-front spikes

The prototypes are not carried over into the app. The result of each one is written to `docs/spikes/<name>.md`.

| Spike | What to try | Success | If it fails |
| --- | --- | --- | --- |
| Chunked video | 2 GB MP4 and MOV files, encrypted in chunks, played by the system player; seeking to random positions; video stored locally and in iCloud only | Playback starts within 3 seconds and a seek resumes within 3 seconds | Download the whole video before playback |
| Moving gigabytes | Uploading and downloading 5 GB in chunks through CloudKit; network interruptions, the app going to the background, full iCloud storage | The transfer resumes after every interruption and nothing is lost | Smaller chunks, uploading only in the foreground |
| First sync | A catalog of 10,000 items with thumbnails on a new device | The catalog is browsable within 1 minute | Catalog in batches, thumbnails on demand |
| Screen and audio sharing | iPhone, iPad and Mac with AirPlay, mirroring and screen recording; detecting the audio target | The app detects the state before unlocking and during playback | A fixed audio output on Mac |
| Blur on Mac | Whether the blur also shows in Mission Control previews | Content is not readable in the preview | Lock as soon as the window loses focus |

The time limits under Success are working estimates, not requirements from the specification.

## Order

Phases 0 and 1 do not depend on each other and can run in parallel. Phase 2 needs phase 1. Phase 3 needs phase 2 and the results of the transfer and first-sync spikes. Phase 6 needs the result of the video spike.
