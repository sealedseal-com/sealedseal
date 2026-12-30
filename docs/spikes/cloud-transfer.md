# Spike: moving gigabytes and first sync through CloudKit

**Status: the two main measurements are done, see [Results](#results).** The owner decided on 30 December 2026 to freeze format version 1 with chunks of 4 MiB. Recommended: 6 uploads and 3 downloads at once, and thumbnails after the catalog. Interruptions, the background, full storage and 5 GB have not been measured.

The measurement was to answer two questions:

1. **Chunk size** of the format to be frozen, 4 MiB before the measurement: how much speed do smaller chunks cost, and how long does one chunk take when a video seeks?
2. **First sync:** is a catalog of 10,000 items with thumbnails browsable on a new device within 1 minute?

The interruptions, the background and 5 GB from phase 0 of [build-plan.md](../build-plan.md) are [optional measurements](#optional-measurements) and can follow later.

The app uses made-up data only and has its own App ID `com.sealedseal.cloudkit-test` and container `iCloud.com.sealedseal.cloudkit-test`, never those of the real app.

## Results

Measured by the owner on 30 December 2026: a Mac uploaded, an iPhone downloaded, both on the same Wi-Fi at home. Both series finished without an interruption, a retry or throttling, every downloaded chunk matched its hash and every load of the catalog was complete.

### Chunk size

Average speed of both rounds (256 MiB divided by the sum of both times), with the two rounds in brackets, in MiB/s:

| Chunk | At once | Upload | Download | Download: seconds per chunk |
| --- | --- | --- | --- | --- |
| 1 MiB | 1 | 0.64 (0.65, 0.62) | 1.06 (1.61, 0.79) | 0.62, 1.26 |
| 1 MiB | 3 | 1.54 (1.56, 1.53) | 4.13 (3.92, 4.37) | 0.77, 0.69 |
| 1 MiB | 6 | 1.45 (1.39, 1.51) | 8.28 (7.98, 8.56) | 0.75, 0.70 |
| 4 MiB | 1 | 1.25 (1.11, 1.42) | 3.72 (3.88, 3.57) | 1.03, 1.12 |
| 4 MiB | 3 | 1.78 (1.57, 2.07) | 9.34 (8.87, 9.82) | 1.35, 1.22 |
| 4 MiB | 6 | 2.17 (2.22, 2.13) | 10.20 (10.66, 9.79) | 2.25, 2.45 |
| 16 MiB | 3 | 1.85 (1.67, 2.09) | 10.12 (9.72, 10.55) | 4.94, 4.55 |

**Decided by the owner on 30 December 2026: format version 1 is frozen with chunks of 4 MiB (#27).** The measurement supports it:

- **1 MiB is slower.** At the same number of chunks at once it was never faster, only equal in one case (upload, 3 at once, first round). With 6 at once it reached 67 % of the upload speed and 81 % of the download speed of 4 MiB. More than 6 at once was not measured and could narrow the difference.
- **1 MiB does not make a seek clearly faster.** One chunk at a time took 0.62 and 1.26 s, against 1.03 and 1.12 s for a chunk four times as large. A large part of the time therefore does not depend on the size.
- **16 MiB brings nothing.** At 3 at once it was about as fast as 4 MiB, and one chunk took almost four times as long, which a seek would have to wait for.
- 2 and 8 MiB were not measured. Nothing in the results suggests that they would change the decision, but they do not rule it out either.

**Chunks at once: 6 for uploads, 3 for downloads.** This is only a setting of the app and can change at any time.

- **Uploads:** 6 was faster than 3 in both rounds, but by 41 % in the first one and only 3 % in the second one, so the gain is uncertain.
- **Downloads:** 6 brought nothing certain, it was faster in the first round and equal in the second one. One chunk however took 2.3 s instead of 1.3 s, and a video waits for a particular chunk.

**Consequence for video in iCloud only:** one chunk of 4 MiB took about 1.1 s, more than the 0.77 s simulated in [chunked-video.md](chunked-video.md), where a seek already did not reliably fit in 3 seconds. The viewer needs its loading state. Seeking itself was not measured with CloudKit.

At the measured speeds 5 GB would take about 39 minutes up and 9 minutes down (calculated, not measured).

### First sync

| | First load | Second | Third | Goal |
| --- | --- | --- | --- | --- |
| First page | 1.0 s | 0.6 s | 0.6 s | |
| All 10,000 entries | 41.0 s | 36.8 s | 32.6 s | 60 s: **met** |
| With all thumbnails | 133.5 s | 115.6 s | 127.1 s | 60 s: **not met** |

**Recommendation: entries first, thumbnails afterwards in the background, those on the screen first.** The complete list is there within a minute, everything in a little over two. This is what the [plan of the sync](../superpowers/plans/2026-12-30-sync.md) already does.

- Only the first load is certainly without a local cache, so 41 s is the number to count with.
- **The remaining 19 s are the reserve for what was not measured:** decrypting the entries, merging them and writing them to the database. The goal is therefore met for the transfer, not yet for the app.
- The entries are only about 6 MB, so their time comes from the number of records rather than from the speed of the line. If it grows evenly, about 14,600 entries would take a minute (calculated).
- Creating the catalog took 239 s on the Mac.

### Limits of the measurement

- One network, one Mac that only uploaded and one iPhone that only downloaded.
- Two short rounds of 128 MiB for each setting. The same setting differed between the rounds by up to a factor of two (download, 1 MiB, 1 at once), so small differences mean nothing.
- **Not measured:** mobile data, interruptions of the network, a restart, the background, full storage, 5 GB, decryption and writing to the database. The [optional measurements](#optional-measurements) T1 to T9 remain open.
- The sizes of an entry (600 B) and of a thumbnail (20 KiB) are estimates.

### Raw data, upload: MacBookPro18,4, macOS 27.2, 16 of 16 steps

| Chunk | At once | MiB | Seconds | MiB/s | Seconds per chunk | Retries: net/throttled/other | Runs | Network |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 MiB | 1 | 128 | 197.7 | 0.65 | 1.54 | 0/0/0 | 1 | Wi-Fi |
| 1 MiB | 3 | 128 | 82.3 | 1.56 | 1.93 | 0/0/0 | 1 | Wi-Fi |
| 1 MiB | 6 | 128 | 92.3 | 1.39 | 4.33 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 1 | 128 | 115.0 | 1.11 | 3.59 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 3 | 128 | 81.8 | 1.57 | 7.67 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 6 | 128 | 57.7 | 2.22 | 10.81 | 0/0/0 | 1 | Wi-Fi |
| 16 MiB | 3 | 128 | 76.8 | 1.67 | 28.80 | 0/0/0 | 1 | Wi-Fi |
| 16 MiB | 3 | 128 | 61.4 | 2.09 | 23.02 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 6 | 128 | 60.2 | 2.13 | 11.29 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 3 | 128 | 61.8 | 2.07 | 5.79 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 1 | 128 | 90.2 | 1.42 | 2.82 | 0/0/0 | 1 | Wi-Fi |
| 1 MiB | 6 | 128 | 84.7 | 1.51 | 3.97 | 0/0/0 | 1 | Wi-Fi |
| 1 MiB | 3 | 128 | 83.9 | 1.53 | 1.97 | 0/0/0 | 1 | Wi-Fi |
| 1 MiB | 1 | 128 | 205.3 | 0.62 | 1.60 | 0/0/0 | 1 | Wi-Fi |
| catalog of 10000 | 3 | 201 | 239.0 | 0.84 | 2.77 | 0/0/0 | 1 | Wi-Fi |

### Raw data, download: iPhone16,2, iOS 27.2, 17 of 17 steps

| Chunk | At once | MiB | Seconds | MiB/s | Seconds per chunk | Retries: net/throttled/other | Runs | Network |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 MiB | 1 | 128 | 79.7 | 1.61 | 0.62 | 0/0/0 | 1 | Wi-Fi |
| 1 MiB | 3 | 128 | 32.7 | 3.92 | 0.77 | 0/0/0 | 1 | Wi-Fi |
| 1 MiB | 6 | 128 | 16.0 | 7.98 | 0.75 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 1 | 128 | 33.0 | 3.88 | 1.03 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 3 | 128 | 14.4 | 8.87 | 1.35 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 6 | 128 | 12.0 | 10.66 | 2.25 | 0/0/0 | 1 | Wi-Fi |
| 16 MiB | 3 | 128 | 13.2 | 9.72 | 4.94 | 0/0/0 | 1 | Wi-Fi |
| 16 MiB | 3 | 128 | 12.1 | 10.55 | 4.55 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 6 | 128 | 13.1 | 9.79 | 2.45 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 3 | 128 | 13.0 | 9.82 | 1.22 | 0/0/0 | 1 | Wi-Fi |
| 4 MiB | 1 | 128 | 35.8 | 3.57 | 1.12 | 0/0/0 | 1 | Wi-Fi |
| 1 MiB | 6 | 128 | 14.9 | 8.56 | 0.70 | 0/0/0 | 1 | Wi-Fi |
| 1 MiB | 3 | 128 | 29.3 | 4.37 | 0.69 | 0/0/0 | 1 | Wi-Fi |
| 1 MiB | 1 | 128 | 161.5 | 0.79 | 1.26 | 0/0/0 | 1 | Wi-Fi |

| First sync | First page | All entries | With thumbnails | Pages | Complete | Retries: net/throttled/other | Network |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 10000 items | 1.0 s | 41.0 s | 133.5 s | 100 | yes | 0/0/0 | Wi-Fi |
| 10000 items | 0.6 s | 36.8 s | 115.6 s | 100 | yes | 0/0/0 | Wi-Fi |
| 10000 items | 0.6 s | 32.6 s | 127.1 s | 100 | yes | 0/0/0 | Wi-Fi |

## Measurement for the two decisions

**Needed:** a Mac and an iPhone with the same Apple Account and iCloud turned on, 2.5 GB of free iCloud storage, Wi-Fi, VPN off, Low Power Mode off.

### 1. Sign and install

This is the only part that needs the developer account. **It changes the account, so the owner runs it or agrees with it first**; see [what it creates](#what-changes-in-the-developer-account). The account must be signed in to Xcode (Settings > Apple Accounts), the iPhone paired with the Mac, unlocked and with Developer Mode on (Settings > Privacy & Security). From the root of the repository:

```sh
Spikes/CloudTransfer/build.sh signed <team ID> "<name of the iPhone>"
xcrun devicectl device install app --device "<name of the iPhone>" \
  Spikes/CloudTransfer/.build/signed/Build/Products/Release-iphoneos/CloudTransfer.app
```

The first command builds and signs both apps, the second one installs the app on the iPhone; neither starts anything. The Team ID is in the [developer account](https://developer.apple.com/account) under Membership details. `xcrun devicectl list devices` prints the names of paired devices.

The same can be done in Xcode: run `Spikes/CloudTransfer/build.sh`, open the generated `CloudTransfer.xcodeproj`, choose the team in Signing & Capabilities of both targets and run each scheme. To keep the team when the project is generated again, put `DEVELOPMENT_TEAM = <team ID>` in `Config/Local.xcconfig` in the root of the repository, which Git ignores. Never commit it.

### 2. Measure

| # | Where | Button | What it does | Data | Shortest possible time |
| --- | --- | --- | --- | --- | --- |
| 1 | Mac, `Spikes/CloudTransfer/.build/signed/Build/Products/Release/CloudTransfer.app` | **1. Measure as the first device** | 14 uploads of 128 MiB with different chunks, then the catalog | 2.1 GB up | 14 min at 20 Mbit/s, 3 min at 100 Mbit/s |
| 2 | iPhone, Cloud Spike, after the Mac says **Finished** | **2. Measure as the second device** | The same 14 files down, each chunk compared with its hash, then the first sync three times | 2.5 GB down | 3.5 min at 100 Mbit/s, 1.5 min at 300 Mbit/s |
| 3 | Both | **Copy the results** or **Share the results** | The tables as Markdown text, to paste into a message | | |
| 4 | Mac, once the results are saved | **Delete everything in iCloud** | Deletes the three zones of the test with all records | | |

The times are only calculated from the speed of the line. The real ones will be longer; by how much is what we do not know. iCloud holds at most 2.1 GB, and pressing the first button again replaces the previous data.

- **Keep the app on the screen of the iPhone.** The display does not turn off by itself. When the app leaves the screen, the measurement pauses; press **Resume**. The same applies after a restart of the app. A run that was interrupted shows more than 1 in the column Runs.
- **A lost network** needs nothing, the app waits and continues. Every wait is counted in the column Retries.
- **Press the second button once.** Repeated downloads may come from a local cache of CloudKit, and the results then say so. For another round start again with the first button.
- **The results contain only** numbers, the model, the version of the system and the type of the network. The log is different: error messages from the system may contain the name of the container, so read it before publishing.

### 3. Clean up

After **Delete everything in iCloud** says **Finished**, delete the app from the iPhone and `Spikes/CloudTransfer/.build` from the Mac. The App ID can be deleted in the developer account; the container stays there empty.

### How the results decide

- **Chunk size:** compare MiB/s of the chunk sizes at 3 and 6 at once in both rounds. Rows with 1 at once show in *Seconds per chunk* how long a seek waits for its first chunk. The number of chunks at once is not part of the format and can change later.
- **First sync:** *All entries* is the time to a browsable list, *With thumbnails* to everything, both from the start. The goal is 60 seconds. Only the first of the three rows is certainly without a local cache; if the other two are much faster, use the first one.

The runs are 1, 4 and 16 MiB; the second round goes in the opposite order, so that a change of the line does not harm only one setting. The time of an upload includes one small request that closes it.

## What changes in the developer account

| Step | Needs the account of the owner | How |
| --- | --- | --- |
| Unsigned build, tests | No | Command line |
| App ID with iCloud (CloudKit) | Yes | Created by `build.sh signed` |
| Container | Yes, as Account Holder or Admin. It [can be neither deleted nor renamed](https://developer.apple.com/documentation/cloudkit/enabling-cloudkit-in-your-app) | Not certain. The manual of `xcodebuild` promises only profiles, App IDs and certificates. If the build fails because of the container, open the project in Xcode, choose the team in Signing & Capabilities, click **+** under the iCloud containers and enter the name |
| Registration of the iPhone and the Mac | Yes, unless they are registered already | Done by `build.sh signed` for the iPhone it was given and for this Mac |
| Development profiles and, if missing, a certificate | Yes | Created by `build.sh signed` |
| Installation on the iPhone | No, only a paired iPhone | `devicectl`, see above |
| Record types | No, the first save of a development build creates them; the app needs no indexes | Nothing to do in CloudKit Console |

The names are in `Spikes/CloudTransfer/Config/Base.xcconfig`. If they should be different, change them before the first signed build.

## Build and test without an account

The prototype is in `Spikes/CloudTransfer/` and needs XcodeGen. Run from the root of the repository:

```sh
Spikes/CloudTransfer/build.sh                          # generates the project, builds both targets unsigned, starts nothing
make test TEST_PACKAGES=Spikes/CloudTransfer/Kit       # tests of the logic with a fake store
```

An unsigned app refuses to touch CloudKit.

## What the app does

- **Upload** creates made-up data that looks encrypted (random, cannot be compressed) and saves each chunk as one record with an asset. The manifest is saved last, so the other device sees only complete uploads. A new upload deletes the previous one from iCloud, including the files of the main measurement.
- **Download** loads each chunk and compares its SHA-256 with the hash of what should have been uploaded. The data is then dropped, so the test needs no space for it on the device; CloudKit may still keep its own temporary copies.
- **Pause** and **Resume.** Every finished chunk is written to a journal on disk. After a restart the app offers **Resume**; it does not resume by itself, so that you control when the measurement continues.
- **First sync** uses 10,000 entries of 600 B and 10,000 thumbnails of 20 KiB (about 210 MB; both sizes are estimates) as bytes in records, in two zones. Loading reads the changes of a zone from the beginning, entries first, and checks every record. Loaded data stays only in memory, so the time does not include writing to a database.
- **Log** survives a restart. **Share the log** exports all of it.

How errors are handled:

| Error | What the app does |
| --- | --- |
| No network, lost response | Waits 1, 2, 4, 8 and then 15 seconds between attempts, without a limit |
| Throttling, busy zone, service unavailable | The same, but at least as long as the server asks |
| Unclear error, wrong hash | At most 5 attempts, then stops with an error |
| Full storage | Pauses, keeps everything, waits for **Resume** |
| Missing chunk or another permanent error | Stops with an error |

The running time and the average speed include waiting for the network and the server and the time the system had the app suspended, but not pauses and not the time the app was closed.

On iPhone and iPad, **Continue in the background** asks the system for a [continued processing task](https://developer.apple.com/documentation/backgroundtasks/bgcontinuedprocessingtask). The transfer then shows as a Live Activity. When the system or the user ends it, the transfer pauses. Without it, the system suspends the app soon after it leaves the screen. While the app is on the screen, a running transfer keeps the device awake.

## Limits of CloudKit

Checked on 2026-12-29 against the online documentation and the headers of the iOS and macOS 27.3 SDK.

| Limit | Value | Source |
| --- | --- | --- |
| Records per operation | 400, a guideline that the server can change | [limitExceeded](https://developer.apple.com/documentation/cloudkit/ckerror/limitexceeded) |
| Size of a request | 2 MB without assets, also a guideline | same |
| Size of a record | 1 MB without assets | [CKRecord](https://developer.apple.com/documentation/cloudkit/ckrecord) |
| Size of an asset | Not in the documentation read for this spike. 50 GB by a [forum answer](https://developer.apple.com/forums/thread/827897), 50 MB in the [archived web services reference](https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/PropertyMetrics.html) | see [design-decisions.md](../design-decisions.md), section 3 |
| Storage | The iCloud storage of the user; [quotaExceeded](https://developer.apple.com/documentation/cloudkit/ckerror/quotaexceeded) when it is full | |
| Throttling | No numbers published. The error carries [the number of seconds to wait](https://developer.apple.com/documentation/cloudkit/ckerrorretryafterkey) | [requestRateLimited](https://developer.apple.com/documentation/cloudkit/ckerror/requestratelimited) |

Also relevant:

- Apple recommends an asset when a value has [more than a few kilobytes](https://developer.apple.com/documentation/cloudkit/ckasset). Thumbnails here are bytes in the record, which allows 48 of them in a request. If loading them is slow, assets are the next thing to try.
- Operations have a [discretionary quality of service](https://developer.apple.com/documentation/cloudkit/ckoperation) by default and pause in Low Power Mode. The app asks for a higher one, `userInitiated`.
- [Long-lived operations](https://developer.apple.com/documentation/cloudkit/ckoperation) go on after the app is closed. The spike does not use them; they are a candidate if the background scenario T4 fails.

## Optional measurements

Not needed for the two decisions. They use the section **Optional** of the app and the log. Allow for the time and data of each row in both directions.

### First sync on mobile data

After step 2 and before the cleanup, turn Wi-Fi off on the iPhone and press **Measure only the first sync**: three loads, about 630 MB of mobile data. The result is added to the others and says that the catalog may come from a local cache. For a certain result delete the app from the iPhone after saving the earlier results, install it again and measure on mobile data first.

### Moving gigabytes

Use chunks of 4 MiB and 3 at once. **Upload** on one device, **Download the last upload** on the other; **the download is what proves that nothing was lost**. Write down the times, the speed and the errors from the log. The calculated minimum at 50 Mbit/s is 1.5 min for 500 MB, 3 min for 1 GB and 14.5 min for 5 GB, each way.

| # | Step | Expected | Upload: time, speed | Download: time, speed | Result, errors, notes |
| --- | --- | --- | --- | --- | --- |
| T1 | 100 MB without interruption | Both finish | | | |
| T2 | **Network interruption.** 500 MB; at about 30 % turn Wi-Fi (and mobile data) off for 2 minutes, then on. Do the same during the download | Continues by itself, at the latest about a minute after the network returns | | | |
| T3 | **Change of network** on iPhone: 500 MB, switch from Wi-Fi to mobile data and back | Continues by itself | | | |
| T4 | **Background, with the switch on.** iPhone, 1 GB; go to the home screen, lock the device, return after 10 minutes. Note the number of chunks before and after | Progress continues in the background | | | |
| T5 | **Background, with the switch off.** As T4 | Stops in the background, continues after the return without errors that end the transfer | | | |
| T6 | **Restart of the app.** 500 MB; at about 50 % force quit the app, open it, press **Resume**. Then once more with a restart of the device. Do the same during the download | Continues from the last finished chunk, the number of runs in the log grows | | | |
| T7 | **Full iCloud storage.** Test account; fill iCloud Drive until about 500 MB is free, upload 1 GB. After it pauses, press **Resume** while still full, then delete the filler and press **Resume** again | Says clearly that the storage is full, pauses, then finishes; the download is complete | | | |
| T8 | **5 GB** without intended interruptions, Mac to iPhone or iPad | Both finish; note throttling | | | |
| T9 | 5 GB in the other direction, with one interruption of your choice | Both finish | | | |

For T7 also write down how long after freeing the space CloudKit accepts data again, and before freeing it, while the storage is still full: whether **a small record can be saved** and whether **a record can be deleted**. The prototype has no buttons for these two; they are steps 19 to 21 of the [manual test of the sync](../sync-manual-test.md) with the app itself. The free account has 5 GB in total, so T8 and T9 need an account with more space. iCloud holds one upload at a time, at most 5 GB. Clean up as above.

## Conclusion

From the [results](#results) of 30 December 2026:

- **Chunk size:** 4 MiB. The owner decided on 30 December 2026 to freeze format version 1 with it (#27).
- **Chunks at once in phase 3:** 6 for uploads, 3 for downloads.
- **First sync:** all entries in 41 s, with thumbnails in 133.5 s. The catalog comes first, thumbnails follow in the background.
- **Throttling:** none in about 2 GB up and 2.5 GB down.
- **Changes to the specification:** none.

Still open, see T1 to T9: 5 GB without loss, the behavior after an interruption and a restart, in the background and with full storage, and so also whether uploading has to stay in the foreground.
