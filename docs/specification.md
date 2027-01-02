# SealedSeal – Specification

As of 29 December 2026 · Jiří Václavovič

## 1. Summary

A native app for iPhone, iPad and Mac that keeps sensitive and private files in an encrypted vault and syncs it across one user's devices through iCloud. Content is viewed inside the app and is never unpacked into an unencrypted form.

- **Audience:** one user with their own devices. The app may be published on the App Store. Sharing a vault with other people is not planned.
- **Core promise:** nobody but the owner can reach the content: not Apple, not anyone on the network, and not someone who obtains the disk or an unlocked phone without the vault password.
- **Size:** a vault of several gigabytes.
- **File types:** every file can be stored. Photos (JPG, PNG, HEIC, HEIF, WebP), videos (MP4, M4V, MOV), PDF and TXT have a viewer, all others are only stored, without a preview and a thumbnail. The stored file is always the original.
- **App name:** SealedSeal. The domain sealedseal.com was purchased on 29 December 2026.
- **Repository:** <https://github.com/sealedseal-com/sealedseal>

## 2. Platforms and technology

One native app for iPhone and iPad and one for Mac, both built only on Apple system technologies, with no server of our own.

| Area                    | Requirement                                                              |
|-------------------------|--------------------------------------------------------------------------|
| Minimum system          | iOS 26, iPadOS 26, macOS 26                                              |
| Sync                    | CloudKit, the user's private database. Not iCloud Drive.                 |
| Cloud storage           | The user's iCloud storage; the vault counts against their quota          |
| Data encryption         | AES-256-GCM in the app, before upload                                    |
| Password key derivation | Argon2id (bundled library)                                               |
| Key storage on device   | Device Keychain, not synced, bound to biometrics and the device passcode |
| Biometrics              | Face ID, Touch ID                                                        |
| Video playback          | The system player, fed chunk by chunk with data the app decrypts         |
| PDF                     | System PDF rendering from data in memory                                 |
| Interface languages     | English and Czech                                                        |
| Server                  | None of our own                                                          |

The programming language, the UI technology and how much code iOS and Mac share are left to the builder.

## 3. Security: keys and encryption

All data is encrypted with one random 256-bit vault key that never leaves a device in readable form. Security must not depend on whether the user has Advanced Data Protection turned on.

### Keys

1.  Vault key: 256 random bits, created when the vault is set up.
2.  Separate keys for the catalog, the thumbnails and each individual file are derived from it.
3.  The vault key is stored wrapped twice: with a key derived from the password and with the recovery key. Both wrapped forms live in CloudKit.
4.  Recovery key: 256 random bits, shown once at setup to be written down, printed or copied. In the settings it can be replaced by a new one after entering the password; the old one then stops working. The app offers this by itself when the stored recovery part is damaged. Until iCloud confirms a change of the password or of the recovery key, the settings and the screen with the new key say that the old one must be kept too; when another device made a change earlier, they say that the one made here is not valid.
5.  Each device can also keep a copy of the vault key in its Keychain, not synced, bound to the current biometric enrollment and the device passcode. It is stored only when the user turns on unlocking with biometrics, one for each vault.

### Unlocking

- Normally with biometrics (Face ID or Touch ID, depending on the device). It is off until the user turns it on in the settings of the device and confirms it with the password; turning it off deletes the copy of the key.
- The locked screen asks for biometrics once by itself, when the user starts the app or returns to it, but not after a manual lock. After a lock for inactivity it waits for the first touch, key or movement of the pointer. After a cancel only a button asks again. The password can always be used instead.
- When biometrics can be used, every lock starts with a button for them and a link to the password. The link shows the password field with the focus in it, "Forgot your password?" and a link back, which opens the prompt for biometrics at once; after a cancel the button stays.
- When biometrics cannot be used (turned off, a lost key, too many failed attempts, a device without them), the password field is shown at once, without the link back, and with the reason when there is one.
- When the copy of the key is lost, the app says why (a changed enrollment, a removed passcode, a missing key) and biometrics must be turned on again.
- A lock closes an open prompt and its answer is dropped. While the screen or audio is shared, biometrics are not offered.
- With the password on a new device, after the biometric enrollment changes, after the device passcode is removed, and on a Mac without a fingerprint reader.
- With the recovery key when the password is forgotten, followed by setting a new password.
- A password has at least 12 characters.
- The password can be changed in the settings after entering the current one. The files are not encrypted again.
- Losing both the password and the recovery key means the data is lost for good. The app says so plainly at setup.

### Encryption

- AES-256-GCM; a file is split into chunks, each encrypted and authenticated separately.
- Each chunk's authentication covers the file's identity and the chunk's position, so chunks cannot be swapped, reordered or cut off undetected.
- The catalog (names, folders, types, sizes, dates) and the thumbnails are encrypted too.
- Post-quantum resistance comes from 256-bit symmetric keys. The design has no key exchange, so ML-KEM is not used.
- Changing the password rewraps only the vault key; data is not re-encrypted.

### What must never happen

- Readable data or a key anywhere outside the running app's memory: temporary files, system previews, the clipboard, logs. The app itself has two exceptions: copying a new recovery key, described below, and a temporary copy of files the user shares to another app on iPhone and iPad, see *Sharing to another app* in section 5. The system may make a short-lived readable copy while it hands over a shared file to the share extension or an item chosen in the Photos picker, see section 5.
- Readable file names, folder names or thumbnails on the iCloud side.

**Copying a new recovery key:** a button next to a newly created recovery key, at setup and after a replacement, copies it to the clipboard, for example for a password manager. Contents, names and the password never get there.

- The copy stays on this device and is not passed on by Universal Clipboard.
- It is removed after 60 seconds: on iPhone and iPad by the system, on Mac by the app, also when it quits, and only when nothing else was copied meanwhile. Locking the vault or closing the window does not stop the removal.
- On Mac it is marked as a secret (`org.nspasteboard.ConcealedType`), so that clipboard managers that respect the mark do not store it.
- The shown key cannot be selected, because an ordinary copy would not have this protection.
- It does not protect against another app that reads the clipboard during that minute, against a clipboard manager that ignores the mark, or, on Mac, against a crash or a forced quit before the removal.

**What Apple can still see:** the number of records, their approximate size and the times they changed.

## 4. Sync and local storage

CloudKit serves only as storage for opaque blocks; all logic and encryption live in the app.

### What is stored in CloudKit

- Vault record: the wrapped keys and the password derivation parameters.
- Catalog records: one encrypted entry per file or folder, with a random identifier. The entry of a permanently deleted item stays, still encrypted, without its name and with the time of the deletion.
- Chunk records: an encrypted chunk of a file.
- Thumbnail records: an encrypted thumbnail of a file, or the encrypted picture the user chose for a folder.

### What a device keeps locally

| Layer                          | iPhone and iPad                                                       | Mac             |
|--------------------------------|-----------------------------------------------------------------------|-----------------|
| Catalog and thumbnails         | always complete                                                       | always complete |
| Always offline                 | permanently                                                           | permanently     |
| Automatic                      | a cache up to a configured limit, less when the device has little free space; the least recently opened files are released first | same, or everything with the option "Keep everything on this Mac" |
| Always online                  | only while the file is open or not yet safely in iCloud               | same            |

Local copies are stored in the same encrypted form as in CloudKit and are decrypted only into memory.

### Transfers

- Uploads and downloads run chunk by chunk and resume where they stopped after an interruption.
- A file appears as complete on other devices only after all its chunks have been uploaded.
- Progress is visible on each item, and while content really moves, the arrow in the icon moves gently in its direction. It is still while a transfer waits, repeats or stands, with Reduce Motion, and whenever the app is not in use. Large transfers continue in the background as far as the system allows.
- The sync runs by itself: after a change on this device, after a silent notification from iCloud, when the app starts or becomes active, when the connection returns, and at the latest after 15 minutes. While the vault is open and the app can be seen, it also asks every few seconds whether anything has changed. Folders, items, their names and places go first and never wait for content, so they are the same on all devices in use within seconds, also during a long import. Notifications come only for changes of items, so a change of the password or of the recovery key alone arrives for one of the other reasons. The sync runs also while the vault is locked; what needs the key waits for the unlock.
- iPhone and iPad: when more than 50 MB waits after an import, the system lets the upload go on after the app is left and shows its progress, only with sizes and never with names. The chunks themselves are handed over to the system, which goes on with them as far as it can also when this ends, the phone is locked or the app is closed. Other devices see the file as complete only after the app has run again, and if the system has closed it meanwhile, after the vault is unlocked. The app asks the system to wake it for this, which is not guaranteed. After the first large import it says once that it may be left, but only when the system has everything. On the Mac transfers run while the app runs.
- iPhone and iPad: content of more than 50 MB (50,000,000 bytes) is uploaded only over Wi-Fi, unless the user turns that off in the settings of the device; it is on by default, also after an update. Smaller files, thumbnails and the catalog go over any network and never wait for a large file. Everything but cellular data counts as Wi-Fi, also a personal hotspot joined over Wi-Fi. A file that waits says so, and its menu offers to upload it over cellular data; that holds only for this file and only until it is uploaded. The setting and the exceptions stay on the device. When Wi-Fi returns, the upload goes on by itself while the app runs; without the app only as far as the system does it. The Mac has no such setting. Downloads are not limited.
- A transfer that stands still is given up and repeated by itself, and a return to the app starts what stands. While transfers wait, the status says why: no connection, nothing is moving, iCloud asks to wait and until when, or an error with its number. The vault is called synchronized only when iCloud had nothing new less than a minute ago; otherwise the status says that changes are being checked or when that was last done. Changes of folders and items that were not sent yet are shown before the upload of content. An item whose folder has not arrived yet is not shown in the top level; the status says how many such items there are, and after a day they are shown there. After an upload was interrupted in the background, the settings say so until it is finished.
- When iCloud storage is full, the app says so clearly and pauses uploading; nothing is discarded.
- An interrupted sync must never lead to silent data loss.
- When the vault was removed from iCloud or another account is signed in, nothing is sent until the user decides in the settings: upload the vault again, keep it only on this device, or use the new account. Each choice is confirmed after an explanation of its consequences, and none deletes anything from the device. Files whose content is neither in iCloud nor complete on the device are listed there.

### On the device or only in iCloud

- Every file and folder has one of three modes: automatic, always offline or always online. It applies to one device. The mode of the item itself wins, then the one of the nearest folder with a mode; otherwise the item is automatic.
- A mode chosen for a folder applies to everything in it and replaces the modes of the items inside, also when the folder already has that mode. An item inside can get another mode afterwards, until a mode is chosen for a folder above it.
- A change of the mode to automatic deletes nothing. An automatic file, or the automatic files in a folder, can also be removed from the device once, without a change of the mode.
- The menu says which folder a mode comes from. For several items with different modes it shows a mixed state.
- The local copy can be removed while the file stays in iCloud, but only after the server has confirmed the whole file. Until then the app refuses to remove it and says why; a file that should be always online stays until then. In a folder with mixed content only the confirmed files are removed.
- It is visible on every file whether it is already in iCloud, with the progress of the transfer.

### Offline

- Browsing the catalog with thumbnails always works.
- Everything stored locally can be opened.
- Imported files are queued and uploaded once the device is back online.

**Concurrent changes:** for renames and moves, the newer change wins. Deleting on one device moves the item to the trash on all of them.

**Permanent deletion:** when an item is deleted permanently, its copies on all other devices are deleted by themselves the next time the vault is open there and connected. A device that was offline, for however long, must not bring the item back.

## 5. Features

The vault is a tree of folders holding files; photos, videos, PDF and TXT open in a built-in viewer.

### Folders and items

- Folders as in a file system, nested to any depth.
- A folder is shown as a list or as a grid of thumbnails. There is one choice for the whole app on each device, also for a new window and after a lock or a new start of the app. It is an ordinary setting and is not synchronized; the default is the list.
- **Picture of a folder:** a folder has the icon of a folder until the user chooses a picture for it; the app never picks one by itself. Choose Picture in the menu of the folder opens a sheet with the thumbnails of the photos and videos in the folder and in all its subfolders, the newest first, and a click or a tap chooses one; without any photo or video the action is disabled. Use as Folder Picture at an open photo or video makes it from the photo, or from the frame that is shown, for the folder the file lies in, and a short message confirms it; a video keeps its own thumbnail. It is not offered for a file at the top level, and not possible for one in the trash. Remove Picture in the menu of the folder brings the icon back. The picture is a copy of its own: it stays when the photo or video is moved or deleted and when the folder is moved, renamed or restored from the trash, and it goes away when the folder is deleted permanently. It is the same on all devices; when two devices choose at the same time, the one saved in iCloud last stays. Choosing downloads no content. The picture is in the list, the grid and the results of the search, with a small folder in its corner; the sidebar, the sheet Move to, the trash and the picture under the pointer while dragging keep the icon. VoiceOver reads the folder as without it.
- The list is compact and has no lines, neither between the rows nor under the headings of the columns on the Mac. On iPhone and iPad the size and the status are close under the name, and a row is at least 44 points high. The longer side of the icon of a folder or of a file without a thumbnail is that of the square as a thumbnail (36 points on iPhone and iPad, 28 on the Mac), so all names start at the same edge. In a narrow window the way back, the title, the pictures and the status bar start at one left edge, 16 points from the window, and the background of a selected row reaches a little beyond its content. The same holds in the trash and while selecting.
- **Order:** the items of a folder are sorted by name, date, size or type, ascending or descending. The date is the original date of the file, or the date it was added when there is none. Folders are always before files: with size and type they go by name, with date by the date they were created. Equal items go by name and then by their identifiers, in both directions; a file without a known size is last. Names compare as in the Finder, in the language of the app. The choice is in Sort By in the menu of the header on a wide iPad, in Sort in the bar at the bottom of a narrow window and in Sort in the row with the actions on the Mac, and choosing the same again turns the direction; a new choice of the date starts with the newest and of the size with the largest. In the list on the Mac a click on the heading of the name, type, date or size does the same; when the column of the order is hidden, the order stays and Sort shows it. There is one choice for the whole vault on each device. It is an ordinary setting without names or identifiers and is not synchronized; the default is the name, ascending. Selecting, dragging and paging in the viewer follow the order shown. When the content changes, for example by a sync, the selection and the place in the list stay. The trash has its own order, the last deleted first.
- **Columns of the list on the Mac:** the name, the size and the status are always there, and the name gets all the space the others do not need: at least 220 points for its text in the narrowest window, also while selecting. In a wider window the type is added and then the date, each only when the name keeps those 220 points. The columns are the same for all rows, do not depend on selecting and do not jump while the window is resized around a limit. The date is the one of the order by date, in a short form, with the full date and time in its help tag. The status is as wide as its texts need in the language of the app; the long ones about another device take two lines and are never cut. In the trash the column has the heading Deleted and the date of the deletion, by which the trash is ordered, in the same form and under the same rules; an item without a known date has nothing there, and the headings do not sort. VoiceOver reads only the columns that are shown, and the date in the trash as deleted on that date.
- **Date in the list on iPhone and iPad:** it is between the size and the status of a file, in the same style and in the short form of the Mac. It is the date of the order, in the trash the date of the deletion, which VoiceOver says. Folders have none. The date is there only when it fits whole beside the whole status: a long status or a narrow window leaves it out, and very large text, which has the details under each other, always does. It never adds a line to a row.
- Actions on an item: open, choose the mode of its content or remove it from the device, rename, move, export, delete.
- **Bar at the bottom:** a narrow window on iPhone and iPad has its actions in a bar under the status bar, each with an icon and a short text: Import, New Folder, Sort, Grid or List (the one it switches to) and More with the actions on a selected item, the Trash and the settings. In the trash there are only Empty Trash, Grid or List and More, because the trash has its own order. Import and New Folder are disabled while the results of a search are shown. The header has only the way back, Search, Select and Lock. When the texts do not fit, and with very large text, there are only icons; a text is never cut. The bar gives way to the keyboard while searching and is not over an open file. VoiceOver reads it after the list as a toolbar. A wide iPad has everything in the header.
- **Row with the actions on the Mac:** under the header and above the items, always there, so the list does not move when the selection changes. Each action has an icon, a short text and a help tag: Select, then Move, On Device (only with the sync), Trash and More with what else can be done with the selection, such as Rename and Export, and at the right end Sort. In the trash it has Select, Restore, Delete Permanently and Empty Trash. An action that cannot be done with the selection is disabled, and so is every action on items while nothing is selected. Search, New Folder, List or Grid and Import are in the header. When the texts do not fit, there are only icons, all at once; a text is never cut. VoiceOver reads the row as a toolbar between the header and the items. It is not over an open file.
- Mac: a click selects one item, with Command or Shift it adds more, and a double click opens. Select in the row starts selecting by plain clicks: every item has a mark, a click adds or removes it, Shift adds everything in between and a double click opens nothing. What was selected before stays. Done, which takes the place of Select, and Escape end it, as do another folder and a lock; an action does not. Escape ends the selecting first and the search after it. Command-A selects all items, in a text field its text. The status bar says how many items are selected. Both ways lead to the same selection: the context menu of a selected item, the row with the actions, dragging and the keyboard are for everything that is selected. The context menu of an item that is not selected is only for that item and starts with its name, and the selection stays.
- iPhone and iPad: Select in the header of a narrow window, in the menu of a wide one or of an item starts selecting several items, in the list and in the grid. Taps then select and deselect. The header shows the number, Select All and Done. The actions for all selected items are in its menu, in a narrow window in the bar at the bottom: share, move, choose the mode or remove from the device, delete; in the trash restore and delete permanently. In the bar More has what is left: renaming when exactly one item is selected, and the upload over cellular data. An action that is not possible for all of them is disabled. Done, another folder and a lock end the selecting; an action does not.
- Status on every item: on device, on device in part with a percentage of the size, in iCloud only, waiting for upload, waiting for Wi-Fi, transfer in progress with a percentage, uploading from another device with the percentage iCloud already has. The percentage of a folder is over the size of all files in it, so a finished file does not take it back. Icons tell always offline and always online apart in every state.
- Vault trash: deleted items are removed permanently after 30 days. On a device that is loading the vault from iCloud for the first time, folders cannot be deleted permanently until everything has arrived.
- **Empty Trash** is a button in the header of the trash on a wide iPad, in a narrow window in the bar at the bottom, on the Mac in the row with the actions and in the context menu of the trash in the sidebar. It first asks, with Cancel as the default, and tells the number of the items listed in the trash and the size of everything in them. It deletes what was in the trash when the question was asked, with the content of folders, on all devices. What was restored since then or came to the trash later stays; what another device has added into a deleted folder since then moves to the top level. The status bar shows the progress. A lock or a closed app leaves the rest in the trash, and so does an error, which tells how many items were left. It works also without a connection.

### Search

- Finds files and folders in the whole vault by a part of the name, while the user types. Upper and lower case and accents do not matter. Several words must all be in the name, in any order. The Trash is not searched, and there is no search in it.
- A result looks as in the list or the grid and also says which folder it is in. All actions work as there. The results are in the order chosen for the folders, with folders before files, and it can be changed also there.
- Opening a file opens the viewer, and paging through photos goes through the results. Opening a folder goes there and ends the search. Show in Folder in the menu goes to the folder of the item and selects it. Nothing can be imported or created while the results are shown, because no folder is open.
- iPhone and iPad: a button in the header opens the field; with very large text it is in More in the bar at the bottom. Cancel returns to the same folder and place. Mac: a field in the header and Command-F; Escape ends the search. In an open document Command-F searches in the document.
- VoiceOver says the number of results after the user stops typing.
- The search runs only in memory over the unlocked catalog. The text and the results are never stored, logged or given to the system, and there is no history. The field has correction, prediction and spell checking turned off, and nothing can be copied from it. A lock wipes the text and the results at once.

### Viewers

| Type               | Behavior                                                                                                                                 |
|--------------------|------------------------------------------------------------------------------------------------------------------------------------------|
| Photos (JPG, PNG, HEIC, HEIF, WebP) | Zooming, paging through the photos in a folder; transparent parts show a gray checkerboard; an animated picture shows its first image |
| Video (MP4, M4V, MOV) | Playback with seeking; a video that is not whole on the device is downloaded and decrypted chunk by chunk according to the playback position; full-screen mode |
| PDF                | Paging, zooming, search within the document                                                                                              |
| TXT                | Reading the text                                                                                                                         |
| Any other file     | Name, type, size and dates, a note that there is no preview, and how to get the file out                                                 |

Everything is displayed from memory; no readable form is ever written to disk.

**Line about the file:** under an open file are its size, its type, its original date as Date, when the vault knows one, and the date it was added. It is always one line and no text in it is cut. When there is little space, the texts first get closer together; then the date it was added is left out, then the type and then the original date. A video on iPhone has no such line, because its controls take the space.

**Files without a viewer:** the list, the grid and the open file show an icon of the general sort of the file (picture, video, sound, archive, document, other), which is told only by the extension. The icon is described in `docs/design/README.md`. Opening such a file reads and downloads nothing. The app never uses QuickLook or another app to show it. Paging through photos skips these files. Everything else works as for other files: modes, sync, trash, search, selecting, sharing and exporting.

**Thumbnail of a video:** it is made at the import from the frame at 1 second. Use as Thumbnail in the controls of an open video, also in full screen, makes it from the frame that is shown, and a short message confirms it. It works also for a video that is not whole on the device, and not for one in the trash. The new thumbnail replaces the old one on all devices; when two devices choose at the same time, the one saved in iCloud last stays.

**Video that is only in iCloud:** it plays while its parts are being downloaded. Whenever the picture has to wait for them, at the start, after a seek and during playback, the viewer shows that it is loading. After a seek only what the new place needs is asked for; a part already on its way is finished. What was downloaded stays on the device, encrypted, so returning to a place downloads nothing again as long as the cache keeps it. At most four decrypted parts of 4 MiB are kept, only in memory, and they are wiped when the video is closed and when the vault locks.

**Damaged video:** the healthy part plays and a message says that a part of the file is damaged. The player skips the time that depends on the damaged data, up to the next key frame. A chunk that fails authentication is never used. When the index of the video is damaged, nothing can be played and only a message is shown.

**Video protected against copying:** a film bought in a shop (some M4V files) can be stored and shared like any other file. The viewer says that it plays only in the app of the shop it comes from, and never that it is damaged.

**Video that does not play now:** the app says that a file is damaged only when a chunk failed authentication or the content cannot be decoded. When the player gives up for another reason, for example because the device plays no sound at the moment, the video stays open at its place, and a message asks to check the sound output and offers to try again. While content is on its way from iCloud, the app waits for it, however long it takes, and shows no such message.

### Importing into the vault

- iPhone and iPad: pick from Photos, pick from Files, and a "Save to vault" item in other apps' share sheet.
- iPhone and iPad: Import is in the bar at the bottom, on a wide iPad in the header, and offers Photos…, Files… and Folder…, because the system picks each of them separately.
- Photos: the picker of the system takes any number of photos and videos and needs no permission for the library; the app learns only about what was chosen. Items are imported in the format they have in the library, never converted, under the name the system tells. Without one the name is the kind and the day, for example "Photo 2027-01-01.heic". A Live Photo is imported as its still photo. An item that is only in iCloud Photos is downloaded first.
- After an import from Photos the app offers "Delete from Photos" and "Keep in Photos". Only an original that the vault has whole is deleted: the library must have it, it must have no other part (the video of a Live Photo, a version from before or after an edit, the other file of a RAW and JPEG pair, the rest of a burst), and every byte of it must be the same as what the vault gives back. Each of the others is listed with the reason and stays. The app asks for the permission for the library only after "Delete from Photos"; when it is refused or limited, nothing is deleted and the app says why. The system asks once more by itself. The text says that the photos stay in Recently Deleted for a time and that with iCloud Photos they disappear from the other devices too. A lock or "Keep in Photos" during the check ends it and nothing is deleted. Identifiers of the library are only in memory.
- While the system hands over an item chosen in the Photos picker, it may make a readable copy for a short time. The app never makes, moves or keeps such a copy. It asks for the item in place, reads it where the system gives it and lets it go as soon as it is encrypted, also after an error, a cancellation or a lock. Nobody tells the size of an item before it arrives, so a video is refused when less than 500 MB is free, and a copy that would leave less than that is stopped. If the app ends by force meanwhile, it removes at the next start what the system is known to have left in the directory of the app for temporary files.
- A folder is stored with everything in it, with the same structure and names, also empty folders. It is read whole before anything is stored. What cannot be imported is listed with its path in the folder; the rest is imported. After a cancellation the files and folders imported so far stay. Links inside the folder are not followed, and apps and documents that are folders in fact are refused. Hidden files are imported like any other, except `.DS_Store`, in which Finder keeps the look of a folder: it is left out of every folder without a message. A `.DS_Store` chosen by itself is imported.
- Mac: drag and drop into the window or onto a folder of the vault in the list, the grid, the results of a search, the sidebar or the path, and one panel of the system. Both take files and folders together. The folder under the pointer is highlighted; items of the vault are moved into it.
- After an import the Mac asks whether to delete the original. A folder moves to the Trash only as a whole, never file by file, and is offered only when everything in it except `.DS_Store` was stored. If anything failed, was refused (also a link) or was cancelled, or if the folder has changed since it was read, it stays and the app says why. It is read again at the end of the import and once more right before the move. On iPhone and iPad an original from Files stays without a question.
- The vault remembers the original date: when a photo or video was taken or a PDF made, otherwise when the file was last changed.
- Every regular file can be imported, also with an unknown extension or none. Apps and documents that are folders in fact are refused with a clear message.
- iPhone and iPad: when the app goes to the background with a lock delay, a running import continues for as long as the system allows, usually well under a minute. If that is not enough, the import stops by itself, no unfinished file stays in the vault, and after the return the app lists the files that were not imported.
- When the vault locks during an import, for whatever reason, the import ends at once and no unfinished file stays in the vault.
- When the vault locks before the user has confirmed the result of an import, whether the lock ended the import or it had finished or stopped by itself before, the app says after the unlock how many files were not imported. Only this number is kept in memory while the vault is locked, without names; several imports give one number. A result that the user has confirmed and files that the user has cancelled are not reported.

#### From the share sheet on iPhone and iPad

- SealedSeal is offered when at least one file is shared, whatever its type is, and not for links and pieces of text alone. What is not a file is refused in the sheet, each with a message that says to choose Import in SealedSeal and pick the files or the folder there. That includes a folder: the files that wait for the app have no place for a structure, so nothing of it is saved. A text that another app registers with the same type as a TXT file cannot be told from one, so SealedSeal is offered for it.
- A caption or a link that comes with the files, or instead of a file, is not saved, and the sheet says so. A plain text that the other app gives without a file and without a name counts as such. When an item has both a text and the address of a file, the file is saved.
- A file that comes without a name is called by its kind and the day, for example "Photo 2027-01-01.jpeg". A temporary name made by the system is never used.
- Face ID or Touch ID is asked for at every use, also when the vault is open in the app. There is no password in the sheet; without biometrics, or without a vault, it says what to do in the app and saves nothing.
- The files are encrypted in the sheet, one after another, with the progress of each. The sheet stays open until the last one is finished or cancelled. A file that is not finished leaves nothing behind.
- The encrypted files wait outside of the vault, in a directory only the app and its extension can reach. The app adds them to the top level of the vault after the next unlock or return to the app, and at once when it is unlocked next to the other app on iPad. Only then are they synchronized.
- The original stays where it was. The sheet advises keeping it until the file is in the vault.
- Nothing is saved while the screen or audio is shared, as far as the system tells the extension; when the sharing starts later, the current file is cancelled.
- A file that cannot be added to the vault, because it is damaged, comes from a newer version or there is not enough space, is never deleted. The app says how many such files there are and what to do, once until something changes.
- While the system hands a file to the extension, it may make a readable copy for a short time. This and the copy of an item chosen in Photos, described above, are the only exceptions from the rule about readable data on the disk that the system decides about; on the way into the vault the app never makes, moves or keeps such a copy.

### Exporting from the vault

- Always a deliberate action with a warning that the file is leaving the vault.
- iPhone and iPad: to Files, to Photos or through the share sheet.
- Mac: a save dialog or dragging out of the window.
- Mac, dragging out: one or several files, not folders. After the drop the app shows the same warning, once for the whole drag, and writes nothing before the answer. The files are decrypted straight to the place the other app gives, without a temporary copy, and stay in the vault, whatever keys are held. An existing file is never overwritten and an unfinished one is removed. After a lock nothing that was dragged is written any more. The picture of the drag and the data that comes with it contain neither names nor thumbnails; the other app gets the name only when it asks for it.
- Mac: an exported file is marked as downloaded (the quarantine of the system), so that the Mac checks it before it is opened for the first time. An earlier mark of a replaced file stays.
- A file that leaves the vault in any of these ways gets its original date, as the vault remembers it, as the date of the last change and of the creation. A file without a known one gets what the system gives. When the place cannot keep the date, the export succeeds all the same.
- No "Open in another app" without an export, and no vault content on the clipboard.

#### Sharing to another app on iPhone and iPad

- Share… is in the menu of a file and in the header of an open file. It takes one or several files, not folders. The warning comes once for all of them.
- After the warning is confirmed the app checks the free space, downloads what is only in iCloud and decrypts the files, with progress and Cancel. Then the share sheet of the system opens with the original names. Saving to Photos and to Files, AirDrop and other apps work through it. Copying to the clipboard and SealedSeal itself are not offered in it.
- For this purpose only, readable copies of the chosen files are on the disk for a short time: in one folder of their own inside the container of the app, unreadable while the device is locked (`FileProtectionType.complete`, set before the first byte is written) and excluded from backups. They are never in the directory shared with the share extension or in logs.
- The copies are deleted at once when the user cancels, when anything fails and when the sheet closes without sharing; 10 seconds after the sheet reports success, because the other app may take a file over only then. Whoever has a file open at that moment can still read it to the end.
- A lock of the vault stops the decryption, closes the sheet and deletes the copies at once. Only when the user has already chosen a service in the sheet do they stay until the sheet reports the end, for 2 minutes at most, so that a running transfer is not cut off. In the background the sheet then stays open under the cover until the return to the app.
- In the background the copies stay only as long as the system lets the app run, usually well under a minute; before it is suspended they are deleted. If the app ends meanwhile, they are deleted at its next launch before anything else.
- Covering the window alone deletes nothing. While the screen or audio is shared the vault is locked, so nothing can be shared out. AirDrop started by the user here is a transfer of a file and does not count as sharing the screen or audio.

## 6. Locking and protection while sharing

The vault locks itself according to its settings and does not unlock while the device is sharing its screen or sending audio elsewhere.

### Auto-lock

- Configured separately on each device: after a chosen number of minutes of inactivity, and optionally right when the phone or Mac is locked.
- iPhone and iPad: by default the vault locks as soon as the app goes to the background; a delay of 1, 2 or 5 minutes can be set. The time in the background is measured by a clock that also runs during sleep and ignores changes of the system time, and it is checked before anything from the vault is shown again. While the system suspends the app, the vault can be locked only on return.
- iPhone and iPad: locking the device locks the vault at once, whatever the delay is, when the app can find out. The system announces it only on a device with a passcode, some seconds later.
- iPhone and iPad: the vault also locks after inactivity in the open app, by default after 5 minutes. Touches, scrolling, typing, a pointer, a hardware keyboard and moving through the screen with VoiceOver count as activity. In the background only the delay above counts, and returning to the app starts the time again.
- Mac: by default the vault locks after 5 minutes of inactivity, also in the background, and always when the screen locks or the Mac sleeps.
- Mac: by default the vault also locks as soon as the app goes to the background; a delay of 1, 2 or 5 minutes can be set, measured and checked as on iPhone and iPad. The app is in the background when another app becomes the active one, when it is hidden, and when its last window is minimized or closed. Its own windows, sheets, panels and menus are not the background, nor is the prompt for Touch ID it has opened; when the app does not become active within 3 seconds after the prompt, the vault locks.
- Mac: a running import and the writing of files that were dragged out or exported hold off the lock in the background while they make progress: a moved download, sealed or written bytes, or a finished file. The window is covered meanwhile. When the work ends, or nothing has moved for the time of the limit for inactivity, the vault locks at once, or when the chosen delay is over. Returning to the app before that cancels it. Locks for other reasons, including inactivity, do not wait for this; an export does not hold off the lock for inactivity.
- Mac: a file being dragged to another app, and the warning about an unprotected copy after the drop, hold off the lock in the background too, at most for the time of the limit for inactivity. After a drop the other app has 3 seconds to ask for the file, and after each written file the same time to ask for the next one.
- A video that is really playing counts as activity, so the vault does not lock for inactivity. A paused, stalled or finished video does not count. All other reasons to lock work also during playback.
- A running import holds off the lock for inactivity in the same way, on all devices and without a setting, but only while it makes progress: sealed bytes, or a download from a cloud folder that moves. When nothing has moved for the time of the limit, the vault locks. A download whose progress the system does not tell counts as standing still. After the last file the time starts again from the beginning. All other reasons to lock, including the delay in the background on iPhone and iPad but not the one on the Mac described above, work as without an import and end it.
- iPhone and iPad: preparing files for another app (section 5) holds off the lock for inactivity in the same way, but only while it makes progress: a downloaded part of the content, written bytes or a finished file. When nothing has moved for the time of the limit, the vault locks. When the preparation ends, fails or is cancelled, the time starts again from the beginning; the open share sheet does not hold it off. All other reasons to lock work as without it and end it.
- The check of the originals before they are deleted from Photos (section 5) holds off the lock for inactivity in the same way, but only while it makes progress: a compared part, or a download from iCloud Photos that moves. When it ends, the time starts again from the beginning. All other reasons to lock end it and nothing is deleted.
- iPhone and iPad: while an import, a preparation of files for another app or a check of originals in Photos makes progress, the app also keeps the screen on, because the system would otherwise turn it off and lock the device. The same progress counts as for the lock, and it starts with the first one. The usual behavior of the system returns when the last such work ends, fails, is cancelled or has not moved for the time of the limit, and always when the vault locks or the app is not active. Activity of the user does not make the time of a work that stands still longer.
- Manual locking with the Lock button.
- On locking, keys and decrypted content are wiped from memory.

### Keyboards

- iPhone and iPad: the app does not allow keyboards of other developers, because they could read the password and the names. The system keyboard is used instead.

### Window cover

- As soon as the app stops being active, an opaque cover hides the content of its window. This applies on iPhone, iPad and Mac, even when a lock delay is set.
- Covering the content pauses a video, picture and sound, also in full screen. After the return it stays paused at the same place until the user continues.
- On iPhone and iPad a video is heard also in silent mode. The app takes over the sound only when the user starts a video, and lets other apps continue once the video is closed or covered or the vault locks. After an interruption (a call, Siri) the video stays paused until the user continues.
- On Mac sheets, alerts, panels and menus are hidden while the app is not active, including those that appear only then; they show again when the app becomes active.
- On iPhone and iPad the content is therefore not visible in the app switcher, and on Mac not when switching to another app.

### Screen and audio sharing

- While the screen is being mirrored or recorded, or the device's audio is routed to AirPlay (HomePod, Apple TV), the app does not unlock.
- Instead of content it shows a warning, "Careful, you are sharing your screen" or "Careful, audio is going to another device", with the target's name when the system provides it.
- A video checks the target of the sound right before it starts, because it may change only then.
- If sharing starts while the vault is unlocked, the app locks immediately, stops playback and shows the same warning.
- The vault can be unlocked only after sharing ends. The app does not turn sharing off or reroute it by itself.
- The video player has external playback of the picture turned off, and the app has no AirPlay button.
- The device speaker and headphones (wired or Bluetooth) do not count as sharing.
- Mac: same behavior for mirroring and AirPlay, but see the accepted gaps; the fallback for audio is a fixed output device on the player.

**What the app does not protect against** (accepted gaps):

- On Mac the app cannot reliably detect that another app records the screen or shares it, for example in a video call. The vault then stays open and whoever sees the recording or the call sees its content. Lock the vault before sharing the screen.
- While files are being shared to another app on iPhone and iPad, a readable copy of them is on the disk, see section 5. Whoever controls the unlocked device or the system at that moment can read it, and if the app is ended by force, the copy stays until its next launch. Nothing protects the files once another app has them.
- The app cannot detect iPhone Mirroring to a Mac. This is left as is, because it involves the user's own Mac.

## 7. UX and visual design

A modern, minimalist interface with the emphasis on Mac, where there is room for it. Direction: a dark graphite look, a single teal accent color, the system typeface. Previews of the designed screens are in section 8.

### Layout by window width

- Narrow window (iPhone, iPad in Split View): a single column with drill-down navigation into folders.
- Wide window (iPad, Mac): folders on the left, content on the right. The left side has only the folders directly in the vault, and the one the open folder lies in is highlighted. The folders above the open one are in the path over its name; each opens on a click or a tap and takes dropped items, and those for which there is no room are in the menu … at the start of the path. On iPad the targets in the path are at least 44 points high, and so that the path has room, Import has only its icon in the header when iPad is held upright, and in even smaller windows New Folder is in the menu with the actions. The line between them has the whole height of the window, also in the area of the title bar or the status bar.
- Works in portrait and landscape, and on iPad in multiple windows next to other apps. An iPhone does not turn upside down. Turning the device keeps the open file and its state.
- On iPhone in landscape an open file has the controls of a wide window, because the content needs the height.

### Photos on iPhone and iPad

- A photo always has the whole display, and the header and the controls lie over it. A tap hides them together with the status bar and the home indicator, another tap shows them; the photo does not move. A double tap zooms in and back out.
- A swipe to the side shows the next or the previous photo of the folder and the picture follows the finger; at the first and the last one it springs back. A zoomed photo moves instead. Full screen stays while paging, also past a damaged photo.
- At most one photo on each side is decrypted ahead, only in memory, with about the pixels of a display, and only when it is whole on this device and has at most 64 MB. Nothing is downloaded ahead. Paging further, leaving and locking let go of them.
- With Reduce Motion the photo does not slide by itself. VoiceOver has actions for the controls and for the next and the previous photo.

### Full screen on Mac

- Photos and videos have a full screen with only the content. The key F, a double click on the picture and a button in the controls enter it, and the first two and a button over the picture leave it. Escape leaves full screen and nothing else; the next Escape goes back to the list. The keys belong to a text field while it has the focus. A photo is zoomed by a pinch, the buttons and Cmd with +, - and 0, not by a double click.
- The controls lie over the picture and never change its place or size. They appear when the pointer moves and hide after it rests for 3 seconds, with a video only during playback, and not while a slider is held or with VoiceOver or Switch Control on. The pointer hides with them, and comes back when it moves, when full screen ends and when the vault locks. The keys work also without the controls. A warning about a damaged or stuck video stays visible.
- The arrow keys show the previous and the next photo, also past a damaged one, and full screen stays.
- A click on a video starts and pauses it, after the time in which a double click could follow; a double click never does.
- The green button and Ctrl+Cmd+F enlarge only the window, and the header and the controls stay. In such a window full screen of a file only hides them, and leaving it shows them again. When the window leaves full screen, the file does too.
- With Reduce Motion the controls do not fade.

### Principles

- The full-screen player matters most on iPhone and iPad.
- Video in the player runs edge to edge and up to the toolbar, with no frame.
- Full screen on iPhone and iPad starts with the video alone. A tap shows the controls over the picture and another tap hides them; the size of the video never changes with them. During playback they hide by themselves after 3 seconds without a touch, but not while a slider is held or with VoiceOver on. The volume is the one of the system.
- Outside full screen the header and the controls of a video have one row each on an iPhone in landscape.
- An open file shows in the header where it is stored. It never covers the content, except for a photo on iPhone and iPad until a tap hides it. In full screen it is not shown.
- Unlocking must be fast (biometrics) so that strict locking is not a nuisance.
- Messages are clear and say what the user should do (storage full, a folder instead of a file, sharing active).

### Localization

- English and Czech from the first version.
- The language follows the system setting; English is used for all other languages.
- Texts are kept separate from code so that more languages can be added later.

### Locked screen

- The same on iPhone, iPad and Mac: the seal with the metal door (`assets/brand/lock-seal.svg`, 150 points wide), the title and the form described in section 3.
- On Mac the seal and the title are centered above the form, in the middle of the width of the window. On iPhone and iPad the seal is in the middle of the whole display, or of the window on iPad, with the title and the form under it, and the cover shows it at the same place. When the form does not fit there, the seal first moves up.
- In a low window, above the software keyboard or with large text the picture gets smaller, down to 48 points, so that the controls fit. VoiceOver skips it.

### About window on Mac

- The item About SealedSeal in the menu of the app opens a small window with the seal with the metal door, as on the locked screen, the name, the version and the copyright. The version is one number; the build number is not shown anywhere.
- The whole window has the dark blue color `#102235` behind the seal in the light and dark mode of the system. It is not a color of the app icon, which has only the head of the seal on a turquoise background.
- It has no buttons. It closes by Escape, Cmd+W, the escape gesture of VoiceOver and a click anywhere outside it, also into another app.
- It shows nothing from the vault, so it opens also while the vault is locked, has no cover and is not restored after a restart.

### About section on iPhone and iPad

- The last section of the settings shows the version, one number without the build number, and a link to https://sealedseal.com.
- The link opens in the browser. The address has no parameters and says nothing about the device, the version or the vault; the app itself makes no request. Opening it leaves the app, so the usual rules of locking apply.

The screens for iPhone (file list), the sharing warning, vault setup and settings have not been designed yet.

## 8. Screen previews

The previews show the Czech localization. File names and numbers in them are sample data.

<figure>
<img src="screens/mac-file-list.png" alt="Mac – file list" />
<figcaption><strong>Mac – file list.</strong> Folders on the left (now only those at the top level), a list with each item's status, the list/grid switch, the Import button, local storage use on this Mac and the Lock button.</figcaption>
</figure>

<figure>
<img src="screens/mac-video-player.png" alt="Mac – video player" />
<figcaption><strong>Mac – video player.</strong> Video edge to edge, a timeline showing the played and the already downloaded part, protection status labels, Pin to device and Export.</figcaption>
</figure>

<figure class="phone">
<img src="screens/iphone-fullscreen-player.png" alt="iPhone – full-screen player" />
<figcaption><strong>iPhone – full-screen player.</strong> Video across the whole display in landscape, controls over the picture that hide on a tap.</figcaption>
</figure>

## 9. Out of scope for the first version

- Sharing a vault or items with other people.
- Editing files inside the vault.
- Other formats (office documents, RAW, other video containers).
- Searching file contents across the vault.
- Adding a device with a QR code.
- Unlocking with Apple Watch.
- Rotating the vault key with re-encryption of all data.
- Versions for the web, Windows or Android.

## 10. Open items

### To try with a prototype before building

| Risk                                          | What to try                                                                                  | Fallback                                         |
|-----------------------------------------------|----------------------------------------------------------------------------------------------|--------------------------------------------------|
| Playing encrypted video chunk by chunk        | 2 GB MP4 and MOV files, seeking to random positions, video stored locally and in iCloud only | Download the whole video before playback         |
| Moving gigabytes through CloudKit             | Uploading and downloading 5 GB, network interruptions, going to the background, full storage | Smaller chunks, uploading only in the foreground |
| First sync of a new device                    | A catalog of 10,000 items with thumbnails                                                    | Catalog in batches, thumbnails on demand         |
| Detecting the audio target and screen sharing | iPhone, iPad and Mac with AirPlay, mirroring and screen recording                            | A fixed audio output on Mac                      |
| Window cover on Mac                           | Whether it also shows in Mission Control previews                                            | Lock as soon as the window loses focus           |

### Not verified

- That Argon2id is not part of CryptoKit and a library has to be bundled; the choice of library and of parameters for iPhone.
- App Store requirements for apps that use encryption (export compliance).
- The 50 GB limit per CloudKit asset rests on an Apple engineer's forum answer; it is not in the official documentation.

### To decide

- The form of the recovery key (words, or grouped characters).
- The remaining screens listed in section 7.
