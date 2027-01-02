# Spike: playing encrypted video chunk by chunk

Issue #6, phase 0. Measured on 2026-12-29 with the prototype in `Spikes/ChunkedVideo/`.

## Result

**Use the main approach: the system player fed chunk by chunk. The fallback (download the whole video first) is not needed.**

| Working limit: 3 s to start, 3 s after a seek | Result |
| --- | --- |
| Chunks on the local disk | **Met** with a large reserve: start 0.5 s, worst of 72 random seeks 0.34 s |
| Simulated cloud, 100 ms and 50 Mbit/s, start | **At the limit**: first picture after 1.3 to 1.7 s, playback running after 2.9 to 3.3 s |
| Simulated cloud, 100 ms and 50 Mbit/s, seek | **Not met reliably**: median 2.8 to 3.2 s, but 36 of 72 random seeks took over 3 s, the worst 8.9 s |

The fallback would be much worse from the cloud: 2.1 GB at 50 Mbit/s takes at least 336 s (calculated) before the first picture. The viewer therefore needs a visible "loading" state after a seek in a video that is not on the device.

## Method

- Mac with M1 Max and 64 GB, macOS 27.2, Swift 6.4.4, release build. Muted `AVPlayer` in a command line tool, without a window, app or simulator. Headless playback works.
- Pictures are taken from `AVPlayerItemVideoOutput`. Every frame carries its number as a bar code; all of the 11,005 frames checked in the main run were the right ones.
- **First picture**: from creating the asset (or calling `seek`) to the first correct frame. **Running**: to a frame at least 0.1 s later in the video. The limit is compared with "running". Seeks are exact (zero tolerance), the slowest kind.
- Video: 680 s of made-up 4K HEVC noise at 30 fps with an AAC track, 24.7 Mbit/s on average, a key frame at least every 30 frames, 2,097,974,414 bytes, 501 chunks. An 85 s segment is encoded and repeated 8 times without encoding it again. The positions of `moov` (488 kB) and `mdat` were checked in the files.
- Encryption: AES-256-GCM, 4 MiB chunks, one file per chunk, the position and the file size authenticated. It is not the vault format. The last 4 decrypted chunks stay in memory. Local reads bypass the page cache (`F_NOCACHE`).
- Simulated cloud: each chunk waits 100 ms, then all transfers share 50 Mbit/s; one chunk alone takes 0.77 s. The connection is modelled with timers, there is no network and no CloudKit.
- Each case ran once in a fresh process, one after another: start, 20 s of playback, 24 random seeks (fixed seed, 0.5 s of playback between them), 8 skips by 10 s forward.

Run it again (about 6 GB of free disk; the test data is deleted at the end, except when the process is killed):

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
scripts/safetest.sh swift run -c release --package-path Spikes/ChunkedVideo chunked-video 2048 100 50
```

A full run takes about 18 minutes. The arguments are the size in MB, the latency in ms, the speed in Mbit/s and optionally the beginning of a case name. A size below 500 selects a quick functional check with fewer seeks and parallel cases (about a minute); its times are not comparable.

## Measured numbers

Times in seconds; seeks and skips as median / worst.

| Case | Start: first picture | Start: running | Seek: first picture | Seek: running | Skip 10 s: running | Peak memory |
| --- | --- | --- | --- | --- | --- | --- |
| MP4, index at the end, local | 0.21 | 0.45 | 0.07 / 0.10 | 0.29 / 0.34 | 0.31 / 0.33 | 111 MB |
| MP4, index at the beginning, local | 0.20 | 0.44 | 0.07 / 0.10 | 0.29 / 0.34 | 0.31 / 0.32 | 126 MB |
| MOV, index at the end, local | 0.26 | 0.50 | 0.08 / 0.10 | 0.30 / 0.34 | 0.32 / 0.33 | 113 MB |
| MP4, index at the end, cloud | 1.51 | 3.06 | 1.85 / 2.43 | 2.80 / 5.80 | 3.30 / 4.25 | 101 MB |
| MP4, index at the beginning, cloud | 1.29 | 2.94 | 2.13 / 4.04 | 3.18 / 5.65 | 3.81 / 9.42 | 107 MB |
| MOV, index at the end, cloud | 1.65 | 3.27 | 2.17 / 2.60 | 2.86 / 8.92 | 3.50 / 6.28 | 105 MB |

- The 20 s of uninterrupted playback after the start had no stall in any of these cases.
- The place of the index makes little difference: with the index at the end the start needs one more chunk.
- Memory is the peak footprint of the process itself; system processes that decode video are not included.
- The kernel reports 4,096 bytes written to disk by the process per session of these cases, so no video data. Writes of system processes were not examined.

Variants for the cloud, MP4 with the index at the end:

| Variant | Seek: running | Seeks over 3 s | Remark |
| --- | --- | --- | --- |
| Requests limited to 2 chunks, open ones ended at a seek (used above) | 2.80 / 5.80 | 12 of 24 | |
| Requests answered completely, nothing ended | 3.35 / 6.23 | 14 of 23 | One more seek did not resume within 15 s; start took 4.26 s; 142 MB |
| As the first, plus `playImmediately` at the first picture | 2.71 / 6.23 | 5 of 24 | Stutters: in the 3 s after a random seek playback advanced by only 0.7 to 3.0 s. Separate run, 2.29 GB file |

### What the player asks for

- Start: 2 bytes, then everything from 0 (cancelled after 2 to 5 MiB), then the index at the end of the file if it is there, then everything from about 1 MiB on. From the cloud that is chunks 0, 500 and 1 (or 0 and 1).
- Afterwards a mix of "from here to the end" requests, bounded ranges and many reads of 64 KiB, several at once and not in order.
- Per random seek until playback runs: locally 2 to 11 chunks (typically 8, about 33 MiB, because the player reads ahead as fast as it gets data), from the cloud 1 to 9 chunks (typically 2 or 3, about 8 MiB).

### Damaged and missing chunks

Measured locally, on the MP4 with the index at the end:

- Playback stops 0.2 to 1.2 s before the estimated position of the bad chunk. After a seek into the chunk the player stays in the state "waiting" for as long as it was watched (6 s, 15 s in an earlier trial) and **the item does not fail**. A damaged and a missing chunk behave the same.
- A seek elsewhere continues in 0.3 s, with the same player item or a new one.
- With a damaged chunk that contains the index the item fails after 0.03 s (`NSURLErrorDomain` -1016), if the loader reports that `NSError`. With a plain Swift error the player only waited: in one trial it failed after 18 s with a time-out, in another not within 15 s.

## For the video viewer of the Mac app (issue #24)

1. Use a URL with a custom scheme, set `contentType`, `contentLength` and `isByteRangeAccessSupported = true`. Keep a strong reference to the delegate; the resource loader does not hold it.
2. Expect several requests at once. Serve them outside the delegate queue, from a shared cache of a few decrypted chunks (4 were enough), and decrypt a chunk only once when more requests wait for it.
3. Answer from `requestedOffset`, in pieces (1 MiB here), and check for cancellation before each piece.
4. End each request after about 2 chunks with `finishLoading()`, even if it asked for more. The player asks again from the right place. Otherwise it may wait after a seek forward until an old request reaches the new position; in the seek that did not resume, the old request was streamed for 15 chunks and the player sent no new one.
5. Right after `seek`, end all open requests the same way. The player cancels them late or not at all. Not those that gave nothing yet: the player may have sent them for the new position already, and it takes an empty answer for the end of the seek, without the picture (#306). Let them go on until their first chunk, and stop them in `didCancel`.
6. For cancellation use `loadingRequest.isCancelled`. Do not keep identifiers of cancelled requests: a late `didCancel` leaves the address of a finished request behind, a new request at that address is ignored and playback hangs. The prototype had this bug.
7. Report a damaged or missing chunk to the user interface directly from the loader. `AVPlayerItem.status` and `error` do not show it. Pass an `NSError` from `NSURLErrorDomain` to `finishLoading(with:)`, not a Swift error.
8. Keep `automaticallyWaitsToMinimizeStalling` on. When it is off, the player pauses once it runs out of data and does not continue by itself.
9. After locking or closing, end all requests, empty the chunk cache and release the player item, which holds decrypted data of its own (the whole process stayed at about 110 MB).

## The player of the app (issue #48)

Measured on 2027-01-01 with the real path of the app (`VideoPlayerModel`, `StoredContentReader`, `SyncEngine`) and the simulated cloud `FakeCloud`, with the video and the connection of the spike: MP4, index at the end, 100 ms and 50 Mbit/s. To take about a minute, the video has only about 450 MB (133 s) and each run has 12 random seeks, a return to the first four of them and a slider dragged over four places within 0.6 s. Two runs before the change and two after it, each with a newly made video, on a Mac that others were using too. Seconds, median / worst:

| | Spike | Before, run 1 | Before, run 2 | After, run 1 | After, run 2 |
| --- | --- | --- | --- | --- | --- |
| Start: first picture | 1.51 | 2.42 | 2.41 | 2.46 | 2.40 |
| Start: running | 3.06 | 2.63 | 2.63 | 2.67 | 2.62 |
| Random seek: first picture | 1.85 / 2.43 | 2.06 / 3.68 | 2.06 / 3.01 | 1.47 / 5.31 | 1.74 / 2.77 |
| Random seek: running | 2.80 / 5.80 | 2.53 / 3.97 | 2.82 / 3.69 | 1.93 / 6.19 | 1.96 / 3.28 |
| Random seeks over 3 s | 12 of 24 | 4 of 12 | 4 of 12 | 4 of 12 | 2 of 12 |
| Return to a place: running | not measured | 0.30 / 0.33 | 0.29 / 0.73 | 0.29 / 0.31 | 0.28 / 1.18 |
| Dragged slider: running, from its first move | not measured | 6.39 | 7.78 | 3.99 | 3.49 |
| Chunks begun during the drag | not measured | 8 | 11 | 6 | 5 |

- **Clearly better is the dragged slider**: a seek that waits for its content no longer delays the next one.
- **A single seek is not clearly faster.** The medians are lower, but the runs differ too much to say so, and the worst one is still over the limit of 3 s. The player waits there for 3 or 4 chunks of the new place. That is why the viewer shows that it is loading; it did so in all 15 seeks whose first picture came after more than 0.5 s.
- No chunk was downloaded twice, before the change either: the app stores what it downloaded, sealed. So the later seeks find some chunks already here, which the spike never did.
- From the disk after the change: start 0.32, random seeks 0.32 / 0.35. Every picture came within 0.2 s, before the loading state would show.

Run it again:

```sh
scripts/safetest.sh swift run -c release -Xswiftc -enable-testing --package-path Spikes/ChunkedVideo player-measurement 400 100 50
```

With `local` at the end it measures content on the disk.

## Open points

To verify on a real iPhone and iPad:

- All times and the memory, with decryption and decoding on a slower device; also with videos from the camera (HDR, Dolby Vision, 4K at 60 fps), which were not tested.
- AirPlay, picture in picture, the lock screen and going to the background, where the player may run outside the app process.
- Whether system processes write anything to disk during playback.
- Real CloudKit: latency, speed, parallel downloads and cancelling a download. A video whose bit rate is higher than the connection speed cannot play smoothly chunk by chunk; the app should offer to download it first.

For the owner, before the file format is frozen: seeking from the cloud is limited by the chunk size, because a whole 4 MiB chunk has to arrive before any of it can be verified. At 50 Mbit/s a 1 MiB chunk would take 0.27 s instead of 0.77 s (calculated, not measured), but there would be four times as many records and slower sequential transfers unless chunks are downloaded in parallel. The [measurement with real CloudKit](cloud-transfer.md#chunk-size) recommends keeping 4 MiB: one chunk took about 1.1 s, and chunks of 1 MiB were not clearly faster to arrive.
