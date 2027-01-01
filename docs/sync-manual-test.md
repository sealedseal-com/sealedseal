# Manual test of the sync

For the owner: one Mac and one iPhone with real iCloud. It takes about two hours of work, plus waiting for transfers. The automatic tests use an imitation of iCloud, so only this test shows that the real one behaves in the same way. Phase 3 is finished when all steps pass.

**Use only made-up files.** Nothing you would miss may be in the vault, and the originals stay outside it during the whole test.

The texts of the app are given in English, with the Czech ones in brackets.

## Before the start

1. The schema is deployed to production of the container `iCloud.com.sealedseal.app` (issue #154). Without it nothing can be saved.
2. Both apps are the same version, built with `SYNC_ENABLED = YES`, signed with a profile that allows iCloud and push notifications.
3. Both devices are signed in to the same Apple Account, best a test one, with at least 3 GB free in iCloud. iCloud must not contain a vault that matters to you.
4. On the Mac prepare a folder with: 5 photos, a PDF, a text file, a video of about 100 MB and one of about 1 GB. Put one more made-up photo into the Files app of the iPhone. For a comparison note the output of `shasum -a 256` for the two videos and the PDF.
5. Write down for each step the time, the result and the exact text and number of any error. **If a file is missing or does not open, stop**, change nothing on either device and report it.

## Steps

| # | Do | Expect |
| --- | --- | --- |
| 1 | **Mac:** create a vault (Vytvořit trezor), save the recovery key. In the settings choose **Turn On Sync** (Zapnout synchronizaci) | After a while **Synchronized** (Synchronizováno) |
| 2 | **Mac:** make the folder `Test`, in it `Inner`. Import everything except the 1 GB video, a part into each folder | Files go from **Waiting for upload** (Čeká na nahrání) through a percentage to **On device** (V zařízení) |
| 3 | **iPhone:** start the app | **Your vault was found in iCloud** (V iCloudu je váš trezor), not an offer to create a new one |
| 4 | **iPhone:** enter a wrong password, then the right one | The wrong one is refused. After the right one the same folders and names appear, then the thumbnails; files are **In iCloud only** (Jen v iCloudu) |
| 5 | **iPhone:** play the 100 MB video and at once move to its end | It starts within a few seconds, also at the end |
| 6 | **iPhone:** choose **Always Offline** (Vždy offline) for the PDF, wait, turn on airplane mode and open it. Then try a photo you have not opened yet | The PDF opens, the photo says that it is not available offline |
| 7 | **iPhone:** still offline, rename the PDF and move it into `Inner`. **Mac:** rename the folder `Test`. Turn airplane mode off | Within a minute both devices show all three changes |
| 8 | **iPhone:** choose **Automatic** (Automaticky) for the PDF, then use **Remove from This Device** (Odebrat z tohoto zařízení) and open it again | First it stays **On device**, then **In iCloud only**, then it opens |
| 9 | **Both, at the same time:** rename the same photo, each differently | Both end with the same name, the later one |
| 10 | **iPhone:** airplane mode on. **Mac:** move the text file to the trash and delete it permanently (Smazat natrvalo). **iPhone:** rename the same file, then airplane mode off | The file disappears from the iPhone and does not come back on the Mac |
| 11 | **Mac:** import the 1 GB video. At about 30 % turn Wi-Fi off for 2 minutes | **Waiting for a connection** or **Offline** (Čeká se na připojení, Zařízení je offline), then it continues by itself |
| 12 | **Mac:** at about 60 % force quit the app (⌥⌘Esc), start it and unlock | The upload continues from about the same percentage, not from zero |
| 13 | **iPhone:** when the video is complete, choose **Always Offline** for it, go to the home screen and lock the iPhone for 10 minutes | The download went on, or it goes on after the return; no error stays |
| 14 | **iPhone:** import the photo from the Files app. **Mac:** the app is running, do not touch it | The photo appears on the Mac without any action. Note the time |
| 15 | **Mac:** change the password. **iPhone:** lock the vault after a minute and unlock it with the new one, then try the old one | The new password works, the old one does not |
| 16 | **iPhone:** in the system settings sign out of iCloud, start the app and unlock | The files on the device still open, the app says that **iCloud is not available** (iCloud není dostupný). Nothing disappeared |
| 17 | **iPhone:** sign in to the same account again | **Synchronized** again. Files that iCloud has not been checked for may refuse to be removed from the device for a while |
| 18 | **Mac:** turn off **Keep everything on this Mac** (Ponechat vše v tomto Macu) and use **Remove from This Device** (Odebrat z tohoto zařízení) for both videos. Then export both videos and the PDF and compare `shasum -a 256` with step 4 of the preparation | All three are the same |

## Interrupted upload on iPhone

| # | Do | Expect |
| --- | --- | --- |
| 18a | **iPhone:** import a video of about 1 GB, leave the app when a few percent are sent and lock the iPhone for an hour, once also in Low Power Mode. Then open the app | The percentage moves within a minute without closing the app. If it does not, note the exact text of the status |
| 18b | **iPhone and Mac:** while a video of about 1 GB is being uploaded and then downloaded on the other device, look at its icon in the list, in the grid, in the open file, at its folder and at the status bar. Scroll a long list meanwhile. Then turn on airplane mode, and later Reduce Motion | The arrow moves gently up for the upload and down for the download, the text does not move and the list scrolls smoothly. In airplane mode the icon stops and the status bar says why. With Reduce Motion it is always still |

## The structure during a large upload

Folders, items, names and places must be the same on both devices within seconds, also while content is being uploaded. This measures it, and also answers what the documentation does not: whether iOS lets small requests wait behind the chunks the app has handed over to it.

Prepare two different made-up videos of about 2 GB and a folder with about 100 small files in several subfolders. Put both devices on the same Wi-Fi and a charger, set the automatic lock so that neither locks, and keep both apps open, unlocked and on the screen the whole time. Use a clock with seconds. **One measurement** is: make a folder on the first device, and note the seconds until it appears on the second one without touching it. Always make five, about 30 seconds apart.

| # | Do | Expect |
| --- | --- | --- |
| C1 | Nothing is being uploaded. Measure **iPhone → Mac**, then **Mac → iPhone** | Usually up to 10 seconds, never more than 30 |
| C2 | **iPhone:** import the first video and wait for the message **The upload goes on without the app** (Nahrávání pokračuje i bez aplikace); all its chunks are then handed over. Confirm it, stay in the app and measure **iPhone → Mac** while the percentage grows | The same as C1. Note all five numbers and the percentage at the first and the last one |
| C3 | The same upload still runs. Measure **Mac → iPhone** | The same as C1 |
| C4 | Wait for the end of the upload. **Mac:** import the second video and measure **Mac → iPhone** while the percentage grows | The same as C1. This is the comparison for C2: a Mac hands nothing over |
| C5 | During an upload, **iPhone:** import the folder with small files. At once, **Mac:** rename a folder, move a file into another folder, put one into the trash, restore it and delete another one permanently | Within 30 seconds after the last change both devices show the same folders, names, places, trash and numbers of items. Files not uploaded yet are in their right places too |
| C6 | **Mac:** lock the vault. **iPhone:** make two folders and rename a third one. **Mac:** unlock | All three changes within a few seconds, before any content |

**What the status says.** With both apps open:

| # | Do | Expect |
| --- | --- | --- |
| C7 | **Mac:** lock the vault for 2 minutes, make a folder on the iPhone meanwhile, unlock and watch the status bar | **Checking for changes…** (Kontrolují se změny…) until the folder is there, then **Synchronized** (Synchronizováno). It may take less than a second |
| C8 | **iPhone:** turn on airplane mode, rename a folder, then turn it off | **Waiting for a connection** (Čeká se na připojení), then **Checking for changes…** or the number of changes waiting to be sent, then **Synchronized**. Never **Synchronized** while the Mac still shows the old name for more than 30 seconds |
| C9 | Open the settings of both apps | No note that iCloud does not announce changes to this device. If it is there, send it together with the version of the system |

**What the numbers mean.** Send all of them, also when they are good.

- C2 about as fast as C1: the system does not hold the catalog back. Nothing more is needed.
- C2 much slower than C1, and C4 fast: the system probably keeps small requests behind the chunks. The app should then hand over fewer operations at once.
- C2 and C4 both slow: the upload fills the line, whoever sends it. Fewer operations would not help.

## Upload of another device

| # | Do | Expect |
| --- | --- | --- |
| 18j | **iPhone:** import a video of about 1 GB into a folder. **Mac:** open that folder at once, with **Keep everything on this Mac** on | First **Will download once the other device uploads it** (Stáhne se, až ho druhé zařízení nahraje), within a minute **Uploading from another device** (Nahrává se z jiného zařízení) with a percentage near that of the iPhone. The folder shows a percentage too, the status bar does not count the file |
| 18k | **iPhone:** turn on airplane mode for 5 minutes, then off | On the Mac the number stays and after about 3 minutes the arrow stands still. Then both go on |
| 18l | Wait for the end of the upload with the folder open on the Mac | At most a minute or two after the iPhone is done, the Mac goes from 99 % to downloading by itself. Note the time |

## Upload without the app on iPhone

Prepare a made-up video of about 2 GB and turn on Background App Refresh for SealedSeal in the system settings. Do steps 18b to 18d on a charger and on Wi-Fi, then repeat them with another copy of the video without the charger.

| # | Do | Expect |
| --- | --- | --- |
| 18b | **iPhone:** import the video and wait for the message **The upload goes on without the app** (Nahrávání pokračuje i bez aplikace). Note how long it took. Confirm it and lock the iPhone at once | The message comes only once, so not with the second video |
| 18c | Leave the iPhone locked for two hours. **Mac:** look now and then whether the video is complete, but do not touch the iPhone | Note when it was complete on the Mac. If it is not, that is allowed when the system has closed the app |
| 18d | **iPhone:** open SealedSeal, unlock it and note the percentage | Most of the video or all of it is sent, and nothing starts from zero. Within a few minutes after the end the video is complete on the Mac and plays |
| 18e | **iPhone:** import another copy, wait until some percent are sent, close the app in the app switcher and open it after 30 minutes | Note whether the percentage has grown meanwhile. Nothing starts from zero and no error stays |

## Large files and cellular data

Needs an iPhone with cellular data; it uses about 300 MB of them. Note for each step what really happens, because the documentation of Apple does not say how the system treats these uploads.

| # | Do | Expect |
| --- | --- | --- |
| 18f | **iPhone:** turn Wi-Fi off and import two made-up videos of about 200 MB and a photo | The photo is uploaded at once. Both videos say **Waiting for Wi-Fi** (Čeká na Wi-Fi), and so does the status bar when nothing else is left |
| 18g | In the menu of the first video choose **Upload Over Cellular** (Nahrát přes mobilní data) | Only this video is uploaded |
| 18h | Lock the iPhone and turn Wi-Fi on without opening SealedSeal, for example in the Control Center. **Mac:** look after 30 minutes. Then open SealedSeal | Note whether the second video moved before the app was opened. After that it goes on by itself |
| 18i | Import another video of about 200 MB on Wi-Fi and turn Wi-Fi off in the middle. Look at the cellular data of SealedSeal in the system settings before and after | The video waits and the cellular data hardly grow. With Wi-Fi it goes on from where it was |

## Finished files and the Dynamic Island

On Wi-Fi, with two made-up videos of about 1 GB and ten small photos.

| # | Do | Expect |
| --- | --- | --- |
| F1 | **iPhone:** import both videos and then the photos, stay in the app. Write down when each file goes to **On device** (V zařízení) and the percentage of the others at that moment | Each file is done within about 10 seconds after **Finishing** (Dokončuje se) appears, while others are still being uploaded. The first video should be done well before the second one; if both grow together, note it: the system then ignores the order |
| F2 | **Mac**, at the same time, with **Keep everything on this Mac** on | A finished file starts downloading within about 15 seconds, while the iPhone uploads the others |
| F3 | **iPhone:** import another large video, go to the home screen and open the Dynamic Island now and then. Note the texts and any symbol with the time | The size grows. The end is either everything uploaded, or **The rest is uploaded in the background** (Zbytek se nahrává na pozadí), without an exclamation mark |
| F4 | After that last text appears, lock the iPhone. Open the app after exactly 10 minutes and note the percentage; do the same with the app on the screen for 10 minutes | Note both numbers. They tell whether the system sends more slowly after the end of the task |

## Full iCloud

Only with a test account, because it fills its storage.

| # | Do | Expect |
| --- | --- | --- |
| 19 | Fill iCloud Drive with a large file until about 300 MB is free. **Mac:** import a copy of the 1 GB video under another name | **iCloud storage is full** (Úložiště na iCloudu je plné). The video stays on the Mac and cannot be removed from there |
| 20 | While it is full: rename a photo on the Mac. Then delete permanently another photo | Note whether each of the two reaches the iPhone. The answer decides how the app treats a full storage |
| 21 | Delete the large file from iCloud Drive, also from its Recently Deleted, and choose **Try Again** (Zkusit znovu) | The upload continues. Note how long after freeing the space it began |

## Vault removed from iCloud and another account

Only with a test account. Step 22 deletes the vault from iCloud, so start only after all the other steps, when both videos and the PDF are whole on the Mac.

| # | Do | Expect |
| --- | --- | --- |
| 22 | In the system settings of the Mac delete the data of SealedSeal from iCloud. Wait a minute with both apps open | Both say **Removed from iCloud** (Odstraněno z iCloudu). No file disappeared and nothing is uploaded |
| 23 | **Mac:** in the settings of the sync choose **Upload Again** (Nahrát znovu) and confirm. Wait until it is **Synchronized**, then unlock the iPhone | The iPhone does not ask and synchronizes too. Files that were whole on neither device are listed as missing |
| 24 | **iPhone:** open the PDF. **Mac:** remove one of the videos from the device and open it again | Both open |
| 25 | With a second test account: sign the Mac in to it and start the app | **Another Apple Account** (Jiný účet Apple). Nothing is uploaded and no video can be removed from the device |
| 26 | Choose **Use This Account Instead** (Použít tento účet), read the text and cancel. Sign in to the original account again | **Synchronized** again, without a new upload of the videos |

## At the end

- Delete the made-up files permanently on one device and check that they are gone from the other one.
- Send the notes and the version of the app. Before you share a screenshot, check that it shows no e-mail address and no recovery key.

**Not tested here:** a real move of the vault to another account and the trash that empties itself after 30 days.
