# SealedSeal – Design Decisions

This document records why the specification says what it says: the alternatives that were considered, the facts the decisions rest on, and where those facts come from. The requirements themselves are in [specification.md](specification.md).

Facts were checked in December 2026. Where a fact could not be confirmed from an official source, this is stated.

## 1. Where the vault key lives

The main decision was how the key that encrypts the vault is stored and unlocked.

| Approach | How it works | Advantage | Drawback |
| --- | --- | --- | --- |
| A: key from the password only | The key is derived from the password, which is typed on every device | Independent of Apple | Password on every unlock; changing the password means re-encrypting everything |
| B: key in iCloud Keychain | A random key is distributed by iCloud Keychain and unlocked with biometrics | No password | Anyone who knows the device passcode gets in; security rests on the Apple account |
| **C: combination (chosen)** | A random vault key wrapped with the password; a copy in the device Keychain, not synced, bound to biometrics | As strong as A, nearly as convenient as B; a password change rewraps only the key | More work on key management |

Supporting facts:

- Keychain items of third-party apps do not sync unless the developer sets `kSecAttrSynchronizable`. Source: [Apple Platform Security, iCloud Keychain](https://support.apple.com/guide/security/sec0a319b35f/web).
- A Keychain item can be bound to the currently enrolled biometrics (`biometryCurrentSet`) and to a device with a passcode set (`kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly`). Sources: [SecAccessControlCreateFlags](https://developer.apple.com/documentation/security/secaccesscontrolcreateflags), [kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly](https://developer.apple.com/documentation/security/ksecattraccessiblewhenpasscodesetthisdeviceonly).
- The biometric constraint is available on macOS as well as iOS, so Touch ID on a Mac works the same way. A Mac without a fingerprint reader unlocks with the password.

## 2. Why the app encrypts by itself and does not rely on CloudKit encryption

CloudKit can encrypt assets and fields marked as encrypted, but that encryption is end-to-end only when the user has Advanced Data Protection turned on. Source: [Apple Platform Security, Advanced Data Protection](https://support.apple.com/guide/security/sec973254c5f). The page does not state explicitly who holds the keys without it; it describes them as "available-after-authentication", which is read here as accessible to Apple.

The core promise must hold for every user, so the app encrypts everything before upload and CloudKit sees only opaque blocks. Record modification times are not end-to-end encrypted even with Advanced Data Protection, which is why the specification lists them among what Apple can still see.

## 3. Why CloudKit and how large files fit

- An Apple engineer stated on the developer forums in May 2026 that one `CKAsset` supports up to 50 GB, provided the user has enough iCloud storage. Source: [Apple Developer Forums, thread 827897](https://developer.apple.com/forums/thread/827897). The official documentation does not say this; the archived web services reference gives 50 MB, which appears to apply to the web API. Source: [CloudKit Web Services, Data Size Limits](https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/PropertyMetrics.html).
- A CloudKit record without assets is limited to 1 MB (same reference).
- A community member in the same thread says no Apple-provided solution handles asynchronous upload and download of large files. This is not an Apple statement.

Consequences: files are split into chunks that are uploaded as separate records, transfers are resumable by design, and transferring gigabytes is one of the up-front spikes.

## 4. Post-quantum resistance

The design is entirely symmetric: password → key → data encryption. There is no key exchange, which is the part a quantum computer breaks. Symmetric ciphers are affected only by Grover's algorithm, which roughly halves the effective key length; AES-256 keeps about 128 bits of effective strength and is treated as quantum-resistant in practice. Source: [arXiv 2604.08180](https://arxiv.org/pdf/2604.08180), a review paper, not a standard.

CryptoKit on iOS 26 and macOS 26 includes ML-KEM 768/1024 and ML-DSA-65/87. Source: [Apple Platform Security, Quantum-secure cryptography](https://support.apple.com/guide/security/secc7c82e533/web). ML-KEM would protect a key exchange, and the design has none, so it is not used. It would become relevant only if an asymmetric step were added, such as adding a device by scanning a QR code.

The weakest point is the password, not the cipher. Hence a slow, memory-hard derivation (Argon2id) and parameters stored with the vault so they can be raised.

## 5. Viewing without writing readable data to disk

- PDF: PDFKit can create a document directly from data in memory. Source: [PDFDocument init(data:)](https://developer.apple.com/documentation/pdfkit/pdfdocument/init(data:)).
- Video: AVFoundation lets the app supply the player's data through a resource loader delegate, including the requested byte offset, so the app can decrypt only the chunks the player asks for. Sources: [AVAssetResourceLoader](https://developer.apple.com/documentation/avfoundation/avassetresourceloader), [requestedOffset](https://developer.apple.com/documentation/avfoundation/avassetresourceloadingdatarequest/requestedoffset). How this behaves with encrypted chunks and seeking is not verified; it is an up-front spike.
- Photos and text are decoded from memory.

### The exception for sharing to another app

Decision of the owner of 30 December 2026: when the user shares files out of the vault on iPhone and iPad, the app may make a temporary readable copy on the disk. The share sheet gives other apps, Photos and AirDrop files, and large videos do not fit into memory. The user has just confirmed that the files leave the vault, so the copy adds a risk only for the time it exists. The rules in section 5 of the specification keep that time short. The rest of the vault is not affected, and the Mac does not need the exception.

- **When to delete.** The system does not say when another app has finished reading. The sheet reports the end of a service, but an app may open the file a moment later, hence 10 seconds. A deleted file stays readable for whoever has it open.
- **Lock.** By default the vault locks as soon as the app is left, which people do during a long AirDrop. Deleting at once would break the transfer, waiting for its end could last forever. So the copy survives a lock only when a service has asked for the files, and 2 minutes at most. In the background the system usually gives less time, and that limit always wins, because a suspended app can delete nothing.
- **Protection.** `FileProtectionType.complete` makes the copy unreadable soon after the device is locked, which also ends a transfer that is still running.
- Not verified on a device: when the sheet reports the end for each service, and whether the system respects leaving out the share extension of SealedSeal.

### The exception for the Photos picker

Decision of the owner of 1 January 2027: while the system hands over an item chosen in the Photos picker, it may make a readable copy for a short time. The app never makes, moves or keeps such a copy.

- **Why the picker.** It needs no permission for the library. `PHAssetResourceManager` would give the data in parts without a file, but only with the permission, asked for before every first import. `Transferable` also gives a file of the system, or the whole item in memory.
- **In place or a copy.** `loadInPlaceFileRepresentation` opens the file in place [if possible](https://developer.apple.com/documentation/foundation/nsitemprovider/loadinplacefilerepresentation(fortypeidentifier:completionhandler:)), otherwise the system makes a copy and deletes it after the coordinated read. Photos gave everything in place to the [share extension](spikes/share-extension.md). What the picker does on a device is not verified; the app writes only "in place" or not into the log, so that it can be measured.
- **Large videos.** A copy can need as much space as the video, next to the encrypted one. The size is not known before the delivery, so the free space is watched meanwhile.
- **Leftovers.** Only files and folders that carry the name `NSItemProvider` gives to its copies are removed, in the directory for temporary files that belongs to the app alone. Anything the system may keep elsewhere is not touched.

## 6. Screen and audio sharing

The first idea was to keep playback local by redirecting audio back to the device. That is not possible on iPhone and iPad: an Apple engineer confirms there is no reliable way for an app to disconnect its audio from an AirPlay route; only the user can change it. Source: [Apple Developer Forums, thread 810035](https://developer.apple.com/forums/thread/810035). Turning off external playback on the player stops the picture but, per reports in the same thread, not the audio.

The chosen rule is therefore simpler: while the screen is mirrored or recorded, or audio is routed to AirPlay, the app does not unlock and only shows a warning. It never tries to turn sharing off.

- The system reports when the screen is being recorded, mirrored or streamed over AirPlay. Sources: [UIScreen isCaptured](https://developer.apple.com/documentation/uikit/uiscreen/iscaptured), [Protecting sensitive content when screen sharing](https://developer.apple.com/documentation/swiftui/protecting-sensitive-content-when-screen-sharing).
- On Mac a player can be assigned a specific audio output device, which is the fallback there.
- iPhone Mirroring to a Mac cannot be detected, according to a developer report. Source: [Apple Developer Forums, thread 764466](https://developer.apple.com/forums/thread/764466). Accepted as a gap, because it involves the user's own Mac.
- On Mac no public interface reliably says that another app records the screen or shares it in a call. The owner accepted this gap on 30 December 2026; the specification says so plainly.
- Not verified: how reliably the audio target can be detected on iPhone and iPad, and how reliably screen sharing and AirPlay output can be detected on Mac. Both are covered by a spike.

### Cover and playback

Decisions of the owner of 30 December 2026:

- The cover of an inactive window is opaque on all devices. The first version of the specification asked for a blur, but large text and pictures can be recognized through it.
- A playing video holds off the lock for inactivity, because nobody touches the device while watching. So that a video in the background never does that, covering the content pauses it, and only the user continues.
- A running import holds off the lock for inactivity too, because a large one takes longer than the limit and nobody touches the device meanwhile. Only real progress counts, so that an import that hangs cannot keep the vault open.
- Preparing files for another app on iPhone and iPad holds off the lock for inactivity in the same way as an import, because a large file is first downloaded from iCloud and a lock would throw the work away. The open share sheet does not, because then the app waits for the user and readable copies are on the disk.
- The same progress keeps the screen of iPhone and iPad on. Otherwise the system would turn it off after as little as 30 seconds and lock the device, which locks the vault whatever the inactivity lock does. A work that stands still lets the screen go after the limit of the inactivity lock, so nothing can keep it on for good.

Decision of the owner of 1 January 2027:

- The Mac locks when the app goes to the background, at once by default, as iPhone and iPad do. Before that it only covered the window, so the keys stayed in memory and anyone at the Mac could return to an open vault until the limit for inactivity. Unlocking with Touch ID makes a frequent lock bearable.
- Unlike on iPhone and iPad, running work holds it off. The Mac does not suspend an app in the background, and people switch to another app during a long import or export as a matter of course, so a lock would throw the work away each time. The same goes for a file dropped into another app, which may become active before the user has answered the warning. Everything is limited by the time for inactivity, so nothing that hangs keeps the vault open.

## 7. Organization of the vault

Folders as in a file system were chosen over a gallery with a timeline and separate documents. The vault holds mixed content (PDFs next to photos), and one model for everything is simpler than two apps in one.

## 8. Argon2id library

CryptoKit does not appear to offer Argon2id; the source found for this is not Apple's, so treat it as unconfirmed. The build plan uses [Swift-Sodium](https://github.com/jedisct1/swift-sodium) 0.11.0, which the Swift Package Index shows building for macOS and iOS in 2026. The exact call for raw key derivation still has to be checked against the library when phase 1 starts.

## 9. How the sources were checked

The forum thread 827897 and the Advanced Data Protection page were read in full. The other Apple documentation facts rest on excerpts of those pages returned by search, not on a full read of each page. Anything marked "not verified" above was not confirmed at all.
