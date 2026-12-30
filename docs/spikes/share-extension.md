# Spike: Face ID and delivery of files in a share extension

**Status: prepared, waiting for the measurement.** The prototype has been built, signed and installed on an iPhone, but not started, so nothing below about real behavior is confirmed yet. It is Task 0 of the [plan of the share extension](../superpowers/plans/2026-12-30-share-extension.md); the first two questions decide about the whole design.

1. Can a share extension read a Keychain item of its app protected by `.biometryCurrentSet`, with the Face ID prompt in the share sheet, from different apps and repeatedly?
2. How do Photos and Files hand over files: in place or as a copy, where, how fast, and does the copy disappear?
3. What is the memory limit, and what is the peak while encrypting chunks of 4 MiB and making thumbnails?
4. How long can the extension go on after the sheet is closed, and does `performExpiringActivity` warn in time?
5. Are capture of the screen and AirPlay visible to the extension?

**Left out: cloning.** Whether files are cloned or copied between the App Group and the container of the app needs a registered App Group, and the owner wanted no more manual setup for the spike. It will be measured later with the real App IDs. The plan handles both outcomes: if cloning fails, taking a file over needs room for a second sealed copy.

## What the prototype does

The app `com.sealedseal.share-spike` makes a made-up key, stored with the attributes of the real vault key, and made-up files. The extension `com.sealedseal.share-spike.share` starts by itself as soon as its sheet is open: it asks for Face ID, takes each file over with `loadInPlaceFileRepresentation`, encrypts it with the `ChunkCipher` of the core and makes a thumbnail.

- **Nothing is kept.** Each sealed chunk overwrites the previous one in the caches of the extension and the last one is deleted. If the system ends the extension, one sealed chunk stays until the next run or until the app is deleted.
- **The results contain no private data:** no names or paths, only the kind of place, the types, sizes, times and codes of errors. They do contain the model of the device, the version of the system and the time of day of each run.
- **Every line is written at once.** A run that says it was not finished was closed, or ended by the system during the step of its last line, most likely for its memory.
- **The results go to the app through the Keychain.** The extension uses the Keychain group of the app, so nothing has to be registered in the developer account. Items of the Keychain stay after the app is deleted, hence **Delete everything** first.

## Build and install

```sh
Spikes/ShareExtension/build.sh                    # unsigned
Spikes/ShareExtension/build.sh signed "<name of the iPhone>"
xcrun devicectl device install app --device "<name of the iPhone>" \
  Spikes/ShareExtension/.build/signed/Build/Products/Release-iphoneos/ShareSpike.app
```

Neither command starts the app. The signed build reads the team from the Apple Development certificate and **changes the developer account**: it creates the two App IDs, development profiles and, if needed, registers the iPhone. The first attempt, still with an App Group, also turned on that capability for both App IDs, without any group. Nothing has to be set by hand.

Tests of the logic: `scripts/safetest.sh swift test --package-path Spikes/ShareExtension/Kit`.

## Measure

The app shows the same steps in Czech or English.

1. Open Share Spike and tap **Prepare the test**. It needs 5 GB of free space.
2. **Files:** in On My iPhone > Share Spike, share `photo-12`, `photo-24`, `photo-48`, `document`, `text` and `large-2GB` one by one to Share Spike. Wait for **Finished**, then tap **Close**.
3. **Photos:** share a photo, a video of about 2 GB and a video that is only in iCloud. Close each with **Close and ask for time** and wait half a minute.
4. **Another app:** share a PDF or a photo, for example from Mail, and tap **Close**.
5. **Closing:** share `large-2GB` again, close the sheet by a swipe while it is encrypting and wait a minute.
6. **Screen:** share `text` during a screen recording, then again while mirroring with AirPlay.
7. In the app tap **Copy the results** and send them. Then tap **Delete everything** and delete the app.

## Results

Not measured yet.

| Source | Face ID | In place or copy, place | Delivered after | Copy gone | Original dates |
| --- | --- | --- | --- | --- | --- |
| Files: photo | | | | | |
| Files: PDF | | | | | |
| Files: text | | | | | |
| Files: 2 GB | | | | | |
| Photos: photo | | | | | |
| Photos: video, about 2 GB | | | | | |
| Photos: video only in iCloud | | | | | |
| Another app | | | | | |

| Memory | Available before | Peak |
| --- | --- | --- |
| Start of the extension | | |
| Encrypting 2 GB | | |
| Thumbnail, 12 Mpx | | |
| Thumbnail, 24 Mpx | | |
| Thumbnail, 48 Mpx | | |
| Thumbnail, PDF | | |
| Thumbnail, video | | |

| Closing | Ran after closing | Warned after |
| --- | --- | --- |
| Without a request for time | | |
| With `performExpiringActivity` | | |
| By a swipe while encrypting | | |

| Capture | `sceneCaptureState` | `isCaptured` | Sound to AirPlay |
| --- | --- | --- | --- |
| Nothing | | | |
| Screen recording | | | |
| AirPlay mirroring | | | |

## How the results decide

- **Face ID fails in the extension:** stop. The plan has a fallback without Face ID that needs a new approval by the owner.
- **Large files come as copies:** the exception approved by the owner covers them. A copy that stays after reading would need another decision.
- **Thumbnails go over the limit:** the extension skips them and the app makes them later (Task 6 of the plan).

## Limits

- The made-up video is only noise with the extension of a video, so its thumbnail fails. The thumbnail of a video is measured with the ones from Photos.
- After the warning the spike goes on for up to 10 s on purpose, to find the reserve. The real extension would stop at once.
- The time after closing is certain to about 0.2 s and at most 3 minutes are measured.
