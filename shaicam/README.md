# ShaiCam

A personal RAW camera for iPhone 17 Pro: full auto/manual control, ProRAW or sensor RAW,
your own .cube LUTs (live in the viewfinder and baked into a HEIC next to the untouched DNG),
saved to Photos, with an in-app gallery and favorites.

## Build & install (one-time setup, ~15 min)

1. On your Mac, install **Xcode** from the App Store and open it once.
2. Install XcodeGen (it turns `project.yml` into an Xcode project):
   ```
   brew install xcodegen
   ```
3. Unzip this folder, then in Terminal:
   ```
   cd path/to/ShaiCam
   xcodegen
   open ShaiCam.xcodeproj
   ```
4. In Xcode, click the **ShaiCam** target, open **Signing & Capabilities**, set **Team** to your
   Apple ID (add it under Xcode › Settings › Accounts if needed). If Xcode complains about the bundle ID,
   change `ws.shai.cam` to something unique.
5. On the iPhone, turn on **Settings › Privacy & Security › Developer Mode** (restarts the phone).
6. Connect the iPhone by cable, pick it as the run destination at the top of Xcode, press **⌘R**.
7. The first time, trust yourself on the phone: **Settings › General › VPN & Device Management**.

With a free Apple ID the app expires after 7 days (just press ⌘R again). A paid Apple Developer
account ($99/yr) removes that limit.

## Using it

- **Top chips:** RAW format (ProRAW 48 MP or sensor RAW 12 MP), save mode (RAW + HEIC, HEIC only, RAW only),
  base look under the LUT (Apple's RAW rendering or Flat). The ±EV readout appears in manual exposure.
- **ISO / SHUTTER / WB / FOCUS / EV:** tap one for a slider, use −/+ for 1/3-stop steps, AUTO to give it back.
  Yellow means manual. Set only one of ISO or shutter and the other stays automatic (shutter or ISO priority).
- **Tap the viewfinder** to focus and meter on that spot.
- **Camera Control button or volume buttons** fire the shutter.
- **LUT button:** pick, import, set intensity, set each LUT's input space (sRGB / Display P3 / Linear).
- **Gallery:** your ShaiCam album or all photos, ♥ filter, swipe through, favorite, delete.
  Favorites are the same hearts as in the Photos app.

## How a shot is processed

DNG from the sensor → developed with Core Image (`CIRAWFilter`, base look) → your LUT →
Display P3 HEIC. Photos stores the HEIC and the original DNG as one asset (like RAW+JPEG),
so you can re-edit the DNG in Lightroom anytime.

The live preview runs your LUT on the video feed, which is close to but not identical to the RAW develop.
