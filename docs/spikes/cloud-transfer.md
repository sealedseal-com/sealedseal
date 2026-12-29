# Spike: moving gigabytes and first sync through CloudKit

**Status: prepared, waiting for the measurement.** The app has only been built and its logic tested with a fake store. It has never been run and never touched iCloud, so nothing below about the real behavior of CloudKit is confirmed.

The spike answers two questions from [build-plan.md](../build-plan.md), phase 0:

1. **Moving gigabytes:** do 5 GB in chunks get through CloudKit, and does the transfer resume after every interruption without losing anything?
2. **First sync:** is a catalog of 10,000 items with thumbnails browsable on a new device within 1 minute?

## Build and test

The prototype is in `Spikes/CloudTransfer/` and needs XcodeGen. Run from the root of the repository:

```sh
Spikes/CloudTransfer/build.sh                          # generates the project, builds both targets unsigned, starts nothing
make test TEST_PACKAGES=Spikes/CloudTransfer/Kit       # tests of the logic with a fake store
```

## What the owner has to set up

1. **Two devices with the same Apple Account**, iCloud turned on. One uploads, the other downloads. For T7 use a test account with the free 5 GB rather than your own.
2. **Local settings.** Copy `Spikes/CloudTransfer/Config/Signing.example.xcconfig` to `Signing.local.xcconfig` in the same folder and fill in:
   - `DEVELOPMENT_TEAM`: your Team ID,
   - `SPIKE_BUNDLE_ID`: a bundle ID for the spike only,
   - `CLOUD_CONTAINER`: a container for the spike only, starting with `iCloud.`. Containers cannot be deleted, so do not use the name meant for the real app.

   Git ignores the file. Never commit it; the repository is public.
3. **Project.** Run `Spikes/CloudTransfer/build.sh` and open the generated `CloudTransfer.xcodeproj`. In Signing & Capabilities of **both** targets check that the team is filled in and the container under iCloud is ticked. If it does not exist yet, create it there with **+**.
4. **Run** the scheme `CloudTransfer-macOS` or `CloudTransfer-iOS` on a real device. The schemes run the Release configuration, so that preparing the data does not slow the measurement down.
5. Press **Check iCloud account**. The log must say `account: available`.

Nothing has to be prepared in CloudKit Console. A development build creates the record types with the first save and the app needs no indexes.

## What the app does

- **Upload** creates made-up data that looks encrypted (random, cannot be compressed) and saves each chunk as one record with an asset. The manifest is saved last, so the other device sees only complete uploads. A new upload deletes the previous one from iCloud.
- **Download the last upload** loads each chunk and compares its SHA-256 with the hash of what should have been uploaded. The data is then dropped, so the test needs no 5 GB on the device; CloudKit may still keep its own temporary copies.
- **Pause** and **Resume.** Every finished chunk is written to a journal on disk. After a restart the app offers **Resume**; it does not resume by itself, so that you control when the measurement continues.
- **First sync** creates 10,000 entries of 600 B and 10,000 thumbnails of 20 KiB (about 200 MB; both sizes are estimates) as bytes in records, in two zones. Loading reads the changes of a zone from the beginning, entries first, and checks every record. Loaded data stays only in memory, so the time does not include writing to a database.
- **Delete everything in iCloud** deletes the three zones of the spike, and with them all its records.
- **Log** survives a restart. **Share the log** exports all of it; read it before publishing, error messages from the system may contain the name of the container.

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

## Before the measurement

| | Device 1 (uploads) | Device 2 (downloads) |
| --- | --- | --- |
| Model | | |
| System | | |
| Network (type, measured upload and download speed) | | |

Turn the VPN off. Do not download on the device that uploaded: CloudKit could serve the chunks from its local copies.

## Scenario 1: moving gigabytes

Use chunks of 4 MiB and 3 at once unless the step says otherwise. After every upload, download it on device 2; **the download is what proves that nothing was lost**. Write down the times, the speed and the errors from the log.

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

For T7 also write down how long after freeing the space CloudKit accepts data again. The free account has 5 GB in total, so T8 and T9 need an account with more space.

Chunk size, 500 MB each, without interruption:

| Chunk | At once | Upload speed | Download speed | Errors |
| --- | --- | --- | --- | --- |
| 1 MiB | 3 | | | |
| 4 MiB | 1 | | | |
| 4 MiB | 3 | | | |
| 4 MiB | 6 | | | |
| 16 MiB | 3 | | | |
| 32 MiB | 3 | | | |

## Scenario 2: first sync

On device 1 press **Create a catalog of 10,000 items** and wait for `done`. On device 2 load it three times for each row and write down the median. The first page and the complete time are in the log.

| # | Device, network | Thumbnails | Entries: first page | Entries: all | Thumbnails: all | Complete? Errors |
| --- | --- | --- | --- | --- | --- | --- |
| S1 | iPhone, Wi-Fi | no | | | – | |
| S2 | iPhone, Wi-Fi | yes | | | | |
| S3 | iPhone, mobile data | no | | | – | |
| S4 | iPhone, mobile data | yes | | | | |
| S5 | Mac, Wi-Fi | yes | | | | |

Success in the build plan is a browsable catalog within 1 minute. Both readings are useful: all entries without thumbnails, and everything with thumbnails.

## After the measurement

1. Press **Delete everything in iCloud** and wait for `finished: delete everything`.
2. Replace anything personal in the logs before committing them, including the name of the container.

## Conclusion

**Waiting for the measurement.** To be filled in from the tables above:

- 5 GB transferred without loss, in what time:
- Behavior after a network interruption and a restart:
- Behavior in the background:
- Behavior with full storage:
- Throttling:
- Chunk size and number of parallel chunks for phase 3:
- First sync with and without thumbnails:
- Main or fallback approach (smaller chunks, uploading only in the foreground; catalog in batches, thumbnails on demand):
- Changes to the specification:
