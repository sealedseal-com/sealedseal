# Uploads that do not need the app

Issue #228. The owner wants to import a large file on the iPhone, lock the phone at once and find the file uploaded later. The work has two parts:

- **Part A:** the chunks are handed over to the system, and the app attaches to them again.
- **Part B:** the app is woken up to finish the file, and tells the user what to expect.

## What is known

| Statement | Source |
| --- | --- |
| The daemon goes on with a long-lived operation after the app exits, and saves its calls. The app fetches it by its identifier, sets the blocks and runs it again; the operation is not repeated, only the saved calls come | Header `CKOperation.h`, Long-Lived Operations |
| An operation that finished more than 24 hours ago may be forgotten | The same |
| An operation is not in the list of all when the app exits before `longLivedOperationWasPersistedBlock` | The same |
| The list of all operations has no finished ones according to the page of `allLongLivedOperationIDs`; the header says that one finished in the last 24 hours is returned. We therefore ask for each operation by its identifier and never use the list | Apple's documentation, which does not agree with itself |
| One request has at most about 400 records and 2 MB without assets; the server may ask for less at any time | Header `CKError.h`, `limitExceeded` |
| Below `userInitiated` the requests are discretionary and pause in Low Power Mode | Header `CKOperation.h`, Energy Efficiency Guide |
| A processing task comes within two days if the user used the app in the past week; at most 1 refresh and 10 processing tasks wait at once | Headers `BGTaskRequest.h`, `BGTaskScheduler.h` |

**Only a device can tell:**

- how many operations the daemon runs at once, in what order and how finely it reports progress;
- whether it goes on after the user closes the app in the app switcher. The documentation says only "after the app exits";
- whether an operation survives a restart of the phone. If it does, it cannot read the chunks before the first unlock;
- whether the daemon opens the files at the start or only when their turn comes;
- how fast it is on battery with the phone locked.

The upload is correct in all these cases. They decide only how much is done without the app.

## Decisions

| Question | Decision | Why |
| --- | --- | --- |
| Which chunks | All that wait, on iPhone and iPad always, also while the app is open | An operation cannot become long-lived after its start, and there is no time to start it when the app is being left |
| How many in one operation | 16, at most 64 MiB, of several files together | A file of 2 GB makes 32 operations. The server confirms records only after the assets of the request, so a larger operation loses more when it fails. One operation for each photo would use up the limit with 64 photos |
| How many operations | 64 at once, that is 4 GiB | A guess, the documentation gives no limit. The rest is handed over as the first ones finish while the app runs |
| Quality of service | `userInitiated`, as everywhere since #225 | Otherwise the upload stands in Low Power Mode |
| Cellular data | Content over 50 MB (50,000,000 bytes) waits for Wi-Fi, except files the user allowed; everything else goes over any network. See **Wi-Fi** below | Decided by the owner on 31 December 2026 (#239) |
| Time limit | 7 days, the default of the system | An operation may wait for a network |
| Not atomic | A wrong chunk does not refuse the other 15 | Chunks do not depend on each other |
| The Mac | Unchanged | Out of scope; there the app keeps running |

## Rules

1. **The record comes first.** Before an operation starts, `SyncStore` keeps its identifier, its chunks and `suspensions`. The next start of the app therefore knows about everything it may have sent. The record is removed only when the end of the operation is known.
2. **A chunk in a record is not sent by anybody else.** The exception is an operation the system does not know any more; iCloud is then asked first which chunks it has, and only the missing ones are sent. If the app ended before the system took an operation over, it might still run unseen. The same sealed bytes are then stored twice under one name, which changes nothing.
3. **Only an answer confirms**, either of the operation or of iCloud asked for the chunk. The answer of an operation counts only when `suspensions` is the same as before it was sent. Otherwise the account or a zone may have been another one, and iCloud is asked again. After that the usual check of the whole file follows before `content = 1`.
4. **A stop of the sync cancels the operations** (signed out, another account, a zone lost).
5. **Deletion waits.** Chunks of a deleted file are removed from iCloud only after every operation that carries one has ended. An operation that carries nothing but deleted files is cancelled.
6. **Standing still.** An operation may wait hours for its turn, so it is cancelled only when no chunk at all has moved for 120 seconds while the app runs. After the system has ended the time in the background it is never cancelled until the return, because a short wake-up might not be enough to hand the chunks over again.

The files need no change. No protection class is set, so by the default of iOS they are readable from the first unlock after a restart, also with the phone locked. A release and the limit of the cache touch only files that are whole in iCloud, and the trash keeps the content until the permanent deletion.

**What Apple sees** is the same as without the app (the time of the last entry is in the [plan of the sync](2026-12-30-sync.md)): names of chunks, their sizes and times. The records on the device have only identifiers of operations and of chunks, which the database has anyway. Nothing of it is logged.

## Wi-Fi

The setting on iPhone and iPad is on by default. The Mac has neither the setting nor the rule.

| Statement | Source |
| --- | --- |
| `allowsCellularAccess` of `CKOperation.Configuration` says whether operations can send data over the cellular network. The default is `true` | Header `CKOperation.h` |
| "When this property is `false`, the operation fails if Wi-Fi isn't available." It is said of the older property of `CKOperation`, which now writes into the configuration, and not of long-lived operations | The same, deprecated properties |

**Only a device can tell** whether a long-lived operation fails without Wi-Fi or waits for it, what happens to one on its way when the phone leaves Wi-Fi, whether operations that wait hold back the others in the daemon, and which interfaces the system names under a VPN. The app therefore does the right thing in both cases:

- **It waits:** the operation stays with the system and goes on when there is Wi-Fi, also without the app.
- **It fails:** the app hands nothing more over for Wi-Fi until the network changes, so it does not try again and again. When Wi-Fi comes while the app runs, the upload goes on by itself. When the app does not run, it goes on at the next wake or opening, not at once.

Rules:

- **One operation has one rule.** Chunks that must wait for Wi-Fi never share an operation with others. The record of the operation keeps the rule; one from before has none and used any network.
- **A change of the rule** (the setting, or a file the user allowed) cancels the operations that have the wrong one. Only after the answer of the operation, and after iCloud was asked for the chunks without a confirmation, the rest goes into a new operation. The same happens at the first start after the update. Until then an operation from before may go on over cellular data.
- **Small files first.** Eight of the 64 operations are never used for files that wait for Wi-Fi. When only such files are left on cellular data, the entries of the finished files are sent at once.
- **Waiting is no standstill:** on cellular data the watch of rule 6 does not count for these operations, and the continued processing task does not run for them. The wakes of part B are still asked for, because they may come on Wi-Fi.
- **The message** that the app may be left is not shown while a file waits for Wi-Fi, because only a device can tell whether the system goes on with it. With the setting on it also says that large files go on only over Wi-Fi.
- **The exception** for one file is stored by the identifier of its content, until its upload is finished or it is deleted. It never leaves the device.
- **Cellular data** means that the system uses only that. A personal hotspot joined over Wi-Fi counts as Wi-Fi, as it does for `allowsCellularAccess`.

## The catalog next to handed-over chunks (#253)

The app hands over up to 64 operations at once. The documentation of CloudKit does not say whether the system sends other requests of the app before them, next to them or after them. If it kept them in one line, changes of the structure would wait for content, whatever the app does. A simulation with such a line gives a median of about 15 s and a maximum of about 40 s, without it about 8 and 17 s.

**Only a device can tell.** The measurement is in `docs/sync-manual-test.md`, "The structure during a large upload". It compares an iPhone, which hands chunks over, with a Mac, which sends them itself. The number of handed-over operations stays until it shows that the catalog waits for them, because fewer operations mean less sent without the app.

## The order (#255)

The chunks are handed over in the order of the import, those for any network before those that wait for Wi-Fi. What is documented about the order in the system:

| Statement | Source |
| --- | --- |
| "The operation executes at the priority and quality of service (QoS) that you specify using the `queuePriority` and `qualityOfService` properties." | [`CKDatabase.add`](https://developer.apple.com/documentation/cloudkit/ckdatabase/add(_:)) |
| The priority "is used to influence the order in which operations are dequeued and executed" and is not for dependencies | [`queuePriority`](https://developer.apple.com/documentation/foundation/operation/queuepriority-swift.property) |

Not documented: whether the daemon keeps to the priority for long-lived operations, how many it runs at once, whether dependencies work for them or survive the end of the app, and any influence of `CKOperationGroup` on the order.

So all chunks have the priority `low` and everything else the usual one. That is allowed, costs nothing and may let the catalog go first. Dependencies are not used: an operation that waits for one that failed could stand without the app. Everything stays handed over at once, because a suspended app cannot add anything.

## The task of the system

The continued processing task shows the upload outside the app, on an iPhone in the Dynamic Island. Its header `BGTask.h` says that tasks that appear stalled may be expired by force; neither the limit nor how that looks is documented. On 1 January 2027 the owner saw an exclamation mark there. Its cause is not proved.

- **Progress is only what really happened:** bytes, and since #255 also each finished file. The last step is missing until everything is finished.
- **When nothing has moved for 20 seconds outside the app** and every chunk is in an operation, the app ends the task itself, as successful. The last text is "The rest is uploaded in the background", so that it does not look finished.
- **When the system ends it** in the same situation, the end is the same. It is unsuccessful only when the rest cannot go on without the app or the user.
- **Not known:** whether the daemon sends more slowly after the end of the task. It is in the manual test.

## The last entry

About a second after the last chunk of a file the entry with `content = 1` is sent, otherwise other devices do not see the file as complete. Only the open vault knows which entry belongs to which file, and the storage never writes it down, so that the database does not reveal it. The sync remembers it in memory.

- **The process survived** in the background: the entry can be sent also while the vault is locked.
- **The system ended the process**, which is common overnight: the chunks are confirmed at the next start, but the entry waits for the next unlock.

The app therefore must not promise that other devices get the file before SealedSeal is opened again.

## Part B

- **Two requests wait with the system while content waits, or the entry of a complete file this process knows:** a refresh, at the earliest after 15 minutes, which has about 30 seconds, and a processing task with a network, which has minutes. A charger is not required, but the system usually waits for one. Each wake asks for the next one, and when nothing waits the requests are cancelled. Silent notifications help too. Nothing of it is guaranteed, and nothing comes when the user has turned off Background App Refresh.
- **A wake** runs one cycle, attaches to the operations and waits for them. When the time is over, the operations stay with the system. During a wake nothing is taken for standing still (rule 6).
- **The message** comes after an import when more than 50 MB waits, and only when no import runs and every waiting chunk is in an operation; until then the app must stay open. It is shown until the user confirms it, once on each device. It says that the other devices may get the files only after SealedSeal is opened and unlocked here again.
- **The manual test** with a video of 2 GB is in `docs/sync-manual-test.md`.

## Downloads (#174)

The same way fits them only partly. `CKFetchRecordsOperation` can be long-lived too, but the system may delete a downloaded asset at any time after the calls, so chunks that arrived without the app may be gone before it takes them over. That needs a test on a device first.

## Questions for the owner

1. **The last entry after the process ended.** Recommended: do not store which entry belongs to which content, and let the entry wait for the next unlock. Storing it would finish the file without the user, but whoever gets the files of the phone would learn which entry belongs to which content.
2. **How often the message comes.** Recommended: once on each device, because the advice does not change. The other possibility is after every large import.
