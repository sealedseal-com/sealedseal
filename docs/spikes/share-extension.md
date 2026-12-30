# Spike: Face ID and delivery of files in a share extension

**Status: measured in part, see [Results](#results).** Face ID works in the extension and Files and Photos hand files over in place, so the design of the [plan](../superpowers/plans/2026-12-30-share-extension.md) holds. Capture of the screen, `performExpiringActivity`, a swipe during the work, other apps, PDF and text [have not been measured](#not-measured).

This was Task 0 of the plan. The questions:

1. Can a share extension read a Keychain item of its app protected by `.biometryCurrentSet`, with the Face ID prompt in the share sheet, from different apps and repeatedly?
2. How do Photos and Files hand over files: in place or as a copy, where, how fast, and does the copy disappear?
3. What is the memory limit, and what is the peak while encrypting chunks of 4 MiB and making thumbnails?
4. How long can the extension go on after the sheet is closed, and does `performExpiringActivity` warn in time?
5. Are capture of the screen and AirPlay visible to the extension?

**Left out: cloning.** Whether files are cloned or copied between the App Group and the container of the app needs a registered App Group, and the owner wanted no more manual setup for the spike. It will be measured later with the real App IDs, for which the group is registered now. The plan handles both outcomes: if cloning fails, taking a file over needs room for a second sealed copy.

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

Measured by the owner on 30 December 2026 on an iPhone16,2 with iOS 27.2, in seven runs with one file each. Every sheet was closed with **Close** after the work had finished.

**The same in all seven runs:**

- The key was read with Face ID in the share sheet, from Files and from Photos.
- The file was delivered in place. There was no copy, and nothing was left in the `tmp` of the extension.
- The original dates of creation and change were there.
- The state of biometrics (`domainState`) was **different from the one the app sees**, although the key could be read.

| Source | Size | Face ID, with the reaction of the user | Place | Delivered after |
| --- | --- | --- | --- | --- |
| Files: made-up photo, 12 Mpx | under 1 MB | 2.02 s | container of another app | 0.00 s |
| Files: made-up photo, 24 Mpx | 1 MB | 1.45 s | container of another app | 0.00 s |
| Files: made-up photo, 49 Mpx | 1 MB | 0.49 s | container of another app | 0.00 s |
| Files: 2 GB of noise | 2048 MB | 1.32 s | container of another app | 0.01 s |
| Photos: photo, 12 Mpx | 4 MB | 0.49 s | photo library | 0.00 s |
| Photos: video | 48 MB | 1.30 s | photo library | 0.00 s |
| Photos: video | 221 MB | 0.56 s | photo library | 0.00 s |

**Memory.** At the start 11 to 24 MB were used and 196 to 209 MB available, so the limit was about 220 MB:

| File | Encrypted in | Peak | Thumbnail in | Peak |
| --- | --- | --- | --- | --- |
| Made-up photo, 12 Mpx | 0.00 s | 12 MB | 0.08 s | 15 MB |
| Made-up photo, 24 Mpx | 0.00 s | 12 MB | 0.10 s | 17 MB |
| Made-up photo, 49 Mpx | 0.00 s | 17 MB | 0.11 s | 27 MB |
| Photo from Photos, 12 Mpx | 0.01 s | 19 MB | 0.03 s | 19 MB |
| Video, 48 MB | 0.10 s | 26 MB | 0.04 s | 17 MB |
| Video, 221 MB | 0.76 s | 28 MB | 0.02 s | 18 MB |
| 2 GB of noise | 11.45 s | **44 MB** | failed as expected | 25 MB |

**Time after closing,** without a request for time: 4, 6, 20, 63, 80 and 123 s, and once it was still running when the measurement ended after 180 s.

| Capture | `sceneCaptureState` | `isCaptured` | Sound to AirPlay |
| --- | --- | --- | --- |
| Nothing (all runs) | `inactive` | `false` | no |
| Screen recording | not measured | not measured | not measured |
| AirPlay mirroring | not measured | not measured | not measured |

### Consequences

- **The existing Keychain item is enough.** The fallback without Face ID is not needed.
- **The extension must not compare the state of biometrics,** and must never change or delete the key or its stored state because of it.
- **Nothing may rely on the time after closing.** The sheet stays open until a file is finished, and an unfinished one is never marked as ready.
- **Memory is enough** for encryption and for the thumbnails that were measured. This says nothing about other formats or a large PDF.

### Not measured

No conclusion can be drawn about these:

- a delivery as a copy, and whether such a copy disappears: it never happened;
- a video only in iCloud: the 221 MB one was meant to be, but it was delivered at once, so it probably was not; and a video of about 2 GB from Photos;
- closing with `performExpiringActivity`, so neither the time it gives nor its warning;
- closing by a swipe during the encryption;
- a screen recording and AirPlay;
- another app such as Mail, a PDF and a text file.

## Limits

- The made-up video is only noise with the extension of a video, so its thumbnail fails. The thumbnail of a video is measured with the ones from Photos.
- After the warning the spike goes on for up to 10 s on purpose, to find the reserve. The real extension would stop at once.
- The time after closing is certain to about 0.2 s and at most 3 minutes are measured.
