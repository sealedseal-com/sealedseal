# Spike: moving gigabytes and first sync through CloudKit

**Status: prepared, waiting for the measurement.** The app has only been built unsigned and its logic tested with a fake store. It has never been run or signed and never touched iCloud, so nothing below about the real behavior of CloudKit is confirmed.

Two decisions wait for the measurement:

1. **Chunk size** of the frozen format, now 4 MiB: how much speed do smaller chunks cost, and how long does one chunk take when a video seeks?
2. **First sync:** is a catalog of 10,000 items with thumbnails browsable on a new device within 1 minute?

The interruptions, the background and 5 GB from phase 0 of [build-plan.md](../build-plan.md) are [optional measurements](#optional-measurements) and can follow later.

The app uses made-up data only and has its own App ID `com.sealedseal.cloudkit-test` and container `iCloud.com.sealedseal.cloudkit-test`, never those of the real app.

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

For T7 also write down how long after freeing the space CloudKit accepts data again. The free account has 5 GB in total, so T8 and T9 need an account with more space. iCloud holds one upload at a time, at most 5 GB. Clean up as above.

## Conclusion

**Waiting for the measurement.** To be filled in from the results:

- 5 GB transferred without loss, in what time:
- Behavior after a network interruption and a restart:
- Behavior in the background:
- Behavior with full storage:
- Throttling:
- Chunk size and number of parallel chunks for phase 3:
- First sync with and without thumbnails:
- Main or fallback approach (smaller chunks, uploading only in the foreground; catalog in batches, thumbnails on demand):
- Changes to the specification:
