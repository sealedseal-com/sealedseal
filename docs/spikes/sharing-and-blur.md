# Spike: screen and audio sharing, blur on Mac

**Status: prepared, waiting for the measurement.** The prototype has only been built. It has not been run yet, so nothing below about real behavior is confirmed.

The spike answers two questions from [build-plan.md](../build-plan.md), phase 0:

1. Can the app tell, before unlocking and during playback, that the screen or audio is shared? The rule is in [specification.md](../specification.md), section 6, the reasons in [design-decisions.md](../design-decisions.md), section 6.
2. Does the blur of the Mac window also cover the content in Mission Control previews?

## Build and run

The prototype is in `Spikes/SharingDetection/`. It needs XcodeGen. This command generates the project and builds both targets unsigned; it starts nothing:

```sh
Spikes/SharingDetection/build.sh
```

To run it, open the generated `SharingDetection.xcodeproj`:

- **Mac:** scheme `SharingDetection-macOS`, Run. It is signed to run locally.
- **iPhone and iPad:** scheme `SharingDetection-iOS`, choose your team in Signing & Capabilities, Run on a real device. The simulator has no AirPlay or recording to test.

The project is not committed, so the team stays on your Mac. Running `build.sh` again resets it.

## What the app shows

- The current state in large text. `SHARED` in red, `not shared` in green, `UNCLEAR` in orange when the system gives no answer or the specification does not cover the value.
- A log with times. The square brackets say what noticed the change: the name of a system notification, or `[poll]` for the check done once a second. A change that appears only as `[poll]` means the notification did not come or came late.
- **Mark step** writes a separator into the log. **Copy log** copies it.
- **Play tone** plays a quiet generated tone. On iPhone and iPad it first activates the audio session; **Activate audio session** does that without playing.
- On Mac, the **Blur** tab with made-up content.

The app is in English and Czech, by the language of the device. This document uses the English names. The log and the technical details of devices are always in English.

## API used

| What | iPhone, iPad | Mac |
| --- | --- | --- |
| Screen captured | [`isSceneCaptured`](https://developer.apple.com/documentation/swiftui/environmentvalues/isscenecaptured) (SwiftUI), [`sceneCaptureState`](https://developer.apple.com/documentation/uikit/uitraitcollection/scenecapturestate) (UIKit) and the older [`UIScreen.isCaptured`](https://developer.apple.com/documentation/uikit/uiscreen/iscaptured), shown side by side to compare them | No public API found |
| Screen mirrored | The same values | [`CGDisplayIsInMirrorSet`](https://developer.apple.com/documentation/coregraphics/cgdisplayisinmirrorset(_:)), changes from [`didChangeScreenParametersNotification`](https://developer.apple.com/documentation/appkit/nsapplication/didchangescreenparametersnotification) |
| Audio target | [`currentRoute`](https://developer.apple.com/documentation/avfaudio/avaudiosession/currentroute), changes from [`routeChangeNotification`](https://developer.apple.com/documentation/avfaudio/avaudiosession/routechangenotification) | [Default output device](https://developer.apple.com/documentation/coreaudio/kaudiohardwarepropertydefaultoutputdevice) and its transport type, for a multi-output device also its parts |
| App not active | – | [`willResignActiveNotification`](https://developer.apple.com/documentation/appkit/nsapplication/willresignactivenotification), `NSWindow.didResignKeyNotification` |

How the app turns the audio target into a verdict:

| Verdict | iPhone, iPad | Mac transport type |
| --- | --- | --- |
| Shared | AirPlay; from iOS 27 also a [media device extension](https://developer.apple.com/documentation/avfaudio/avaudiosession/port/mediadeviceextension) | AirPlay (`airp`), remote screen (`rscr`), remote streaming (`rstr`) |
| Not shared | Speaker, receiver, headphones, Bluetooth | Built-in (`bltn`), Bluetooth (`blue`, `blea`) |
| Unclear | Everything else: HDMI, DisplayPort, USB, line out, car | Everything else: HDMI, DisplayPort, USB, virtual devices |

### What the app uses before the measurement

The app (`Packages/SealedSealUI/Sources/SealedSealUI/Sharing/`) already locks and does not unlock on the signals the documentation describes clearly: `sceneCaptureState`, `CGDisplayIsInMirrorSet` and AirPlay as the audio target. It is stricter about what counts as known than the prototype: a media device extension, a remote screen, remote streaming and a multi-output device are unclear there, and unclear blocks nothing. None of it has been verified on a device; the scenarios below apply to the app as well.

## What the documentation says

Checked on 2026-12-29 against the online documentation and the headers of the iOS and macOS 27.3 SDK.

- **iPhone and iPad, screen.** `isSceneCaptured` says whether the scene is "actively being cloned to another destination (like during AirPlay)" or "is being mirrored or recorded". `UIScreen.isCaptured` is deprecated from iOS 27 in favor of `sceneCaptureState`.
- **The kind of capture is not known.** According to [Protecting sensitive content when screen sharing](https://developer.apple.com/documentation/swiftui/protecting-sensitive-content-when-screen-sharing), the signal "doesn't differentiate between capture types": "Screen recording, AirPlay mirroring, and remote control all produce the same signal." The warning therefore cannot name the kind or the target of screen sharing.
- **iPhone Mirroring.** The specification accepts that it cannot be detected, based on a [forum report](https://developer.apple.com/forums/thread/764466). The "remote control" in the quote above may mean that this has changed, so the scenario measures it.
- **Mac, screen capture.** `isSceneCaptured` is marked unavailable on macOS in the SDK, and neither the AppKit, Core Graphics and ScreenCaptureKit headers nor the documentation read for this spike offer an equivalent. A recording or a video call sharing the screen is thus expected to stay unnoticed; the app shows `no public API`. Developers ask for the same thing in the forum, for example in [thread 859592](https://developer.apple.com/forums/thread/859592) (seen only as a search excerpt).
- **Mac, hiding the window from capture.** `NSWindow.sharingType = .none` is not a way out. Apple describes [`none`](https://developer.apple.com/documentation/appkit/nswindow/sharingtype-swift.enum/none) as "a legacy constant that macOS no longer uses" and adds: "Don't use this value to hide or omit content from being captured."
- **Mac, displays.** Mirroring is reported the same way for a cable and for AirPlay. A display that extends the desktop over AirPlay is not mirroring, and no documented property found for this spike marks it as AirPlay.
- **Audio.** The documentation does not say whether `currentRoute` is right before the session is activated. The scenario therefore measures it before, after and during playback.
- **Headphones and speakers look the same.** Bluetooth headphones and a Bluetooth speaker have the same port type. The app cannot tell them apart by type.
- **Mission Control.** No documentation found on what its previews show for an inactive app, or whether opening it makes the app inactive.

## Before the measurement

Fill in the devices and system versions:

| Device | Model | System |
| --- | --- | --- |
| iPhone | | |
| iPad | | |
| Mac | | |
| AirPlay receiver (Apple TV, HomePod) | | |

The log contains names of audio devices and displays, which often include a person's name. The repository is public: replace them before committing any log.

## Scenario 1: sharing

For every step on every device:

1. Return to the starting state: no sharing, audio on the device's own speaker. Restart the app so that the audio session is not active, press **Clear log**.
2. Turn the sharing on **while the app runs** and wait 5 seconds. Write down what the app shows.
3. On iPhone and iPad press **Activate audio session**. Did the audio verdict change?
4. Press **Play tone**, wait 5 seconds, write down what the app shows.
5. Turn the sharing off during playback. Does the app return to `not shared`?
6. Turn the sharing on **before the app starts**, then start it. Is the first reading right?

Record what the app shows, the source in the square brackets and the delay. "Expected" is what the specification needs, not a prediction.

### iPhone and iPad

| # | Step | Expected | iPhone: screen | iPhone: audio | iPad: screen | iPad: audio | Source, delay, notes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| P0 | Starting state, no sharing | not shared | | | | | |
| P1 | AirPlay of the picture: Control Center, Screen Mirroring to Apple TV or a Mac | Screen SHARED | | | | | |
| P2 | AirPlay of sound only: Control Center, audio target HomePod or Apple TV | Audio SHARED, screen not shared | | | | | |
| P3 | Wired mirroring: USB-C or adapter to a display | Screen SHARED | | | | | |
| P4 | Screen recording from Control Center | Screen SHARED | | | | | |
| P5 | Bluetooth headphones | **not shared** | | | | | |
| P6 | Wired headphones or USB-C headphones | **not shared** | | | | | |
| P7 | Video call sharing the screen (FaceTime and one other app) | Screen SHARED | | | | | |
| P8 | Video call without sharing the screen | Screen not shared | | | | | |
| P9 | iPhone Mirroring to a Mac | Accepted gap, only note the result | | | – | – | |

In P7 the call can take over the audio, so the tone may not start. Write that down; the screen verdict is what matters.

### Mac

Capture by another app always shows `no public API`. In M5, M7 and M9, note whether **anything else** in the readings or the log changes.

| # | Step | Expected | Screen | Audio | Source, delay, notes |
| --- | --- | --- | --- | --- | --- |
| M0 | Starting state, no sharing | not shared | | | |
| M1 | AirPlay of the picture, mirrored: Control Center, Screen Mirroring | Screen SHARED | | | |
| M2 | AirPlay of the picture, extended or a single window | Sharing by the specification; note how the display is reported | | | |
| M3 | AirPlay of sound only: Control Center, Sound, HomePod or Apple TV | Audio SHARED | | | |
| M4 | Wired mirroring to an external display | Screen SHARED | | | |
| M5 | Screen recording: Shift-Command-5 | Screen SHARED, probably not possible | | | |
| M6 | Bluetooth headphones | **not shared** | | | |
| M7 | Video call sharing the screen (FaceTime and one other app) | Screen SHARED, probably not possible | | | |
| M8 | Multi-output device from Audio MIDI Setup with an AirPlay part, if it can be created | Audio SHARED | | | |
| M9 | Screen Sharing: another Mac connected to this one | Screen SHARED, probably not possible | | | |
| M10 | Wired external display extending the desktop, no mirroring | Screen not shared | | | |

## Scenario 2: blur on Mac

Open the **Blur** tab. The content is readable if you can make out "SECRET 4711" or the colored stripes. Write **yes** when it is readable anywhere during the step, even briefly during the animation.

Do all steps with the cover **Blur** and the trigger **App is not active**. If the content is readable in a step, repeat it with **Opaque cover** and with **Window is not key**. The log on the Sharing tab shows which event came and when.

| # | Step | Blur, app not active | Opaque, app not active | Blur, window not key | Notes |
| --- | --- | --- | --- | --- | --- |
| B1 | Click a window of another app, look at the window itself | | | | |
| B2 | From B1 open Mission Control (the app was **already inactive**) | | | | |
| B3 | Make the app active, then open Mission Control directly from it | | | | |
| B4 | As B3, with the app in full screen; look at the preview in the Spaces bar | | | | |
| B5 | App switcher (Command-Tab): hold it open, look at the window behind it | | | | |
| B6 | App switcher: switch to another app, watch the moment of switching | | | | |
| B7 | App Exposé (Control-Down Arrow) from the active app | | | | |
| B8 | Minimize the active window, look at the preview in the Dock | | | | |

B3 is the most important one: if Mission Control does not make the app inactive, the content stays readable in the preview.

## Conclusion

**Waiting for the measurement.** To be filled in from the tables above:

- Screen sharing on iPhone and iPad:
- Audio target on iPhone and iPad (also before the session is active):
- Screen sharing on Mac:
- Audio target on Mac:
- Blur in Mission Control:
- Fallbacks needed from the build plan (fixed audio output on Mac, locking when the window loses focus):
- Changes to the specification:

## Questions for the owner

These are open. The recommendations are proposals, not decisions.

1. **Mac cannot see a recording or a video call that shares the screen**, as far as public API goes. The specification promises "Mac: same behavior". Recommendation: after the measurement confirms it, list it among the accepted gaps in the specification and keep detecting mirroring and AirPlay audio.
2. **Audio over HDMI, DisplayPort, USB, line out, a car or a virtual device** is neither AirPlay nor a speaker or headphones, so the specification does not cover it. Recommendation: do not block it, because it is a cable or a device the user chose, and USB is also how USB-C headphones may report themselves. Decide on virtual devices after M7, because call apps may use them.
