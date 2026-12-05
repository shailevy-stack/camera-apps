# ERROR — project brief (handoff from the ShaiCam chat, 5 Dec 2026)

## The idea
A sibling of ShaiCam. Where ShaiCam hides and polishes the naked sensor, ERROR amplifies it:
"digital-age lomography". Raw sensor, forced to absurd ISO with a digital ND, slow shutters —
pixel confetti and smears. Colour or black & white, and later: more ways to add error.

## Design direction (Shai's words, condensed)
- An honest experimental lab. Looks like work in progress / developer mode — because it is.
- No pretentious or flattering design. Minimal but precise expression.
- Monospaced type, e.g. Courier.

## First version — controls
- DEPTH (dial): the amount of digital ND. More depth = the sensor runs at max real ISO with the
  fastest shutter (starved of light), then the image is pushed back up by the ND amount → the
  effective ISO climbs to ridiculous heights, with all the read noise and quantisation that brings.
- SHUTTER (dedicated control): real exposure up to the device maximum (~1 s); longer = stacked from
  many short high-ISO frames (that is also the digital ND for slow shutter in daylight → smears made
  of confetti).
- EXPOSURE COMPENSATION (dedicated control).
- Colour or B&W. Looks for now: one basic colour LUT + B&W. Suggested from Shai's own LUT set:
  Kodak E100G (colour) and Ilford Delta 800 (B&W). Colour interpretation comes later.

## Ideas for "more error" (later)
- Own crude development straight from the RAW Bayer mosaic (AVCapturePhoto.pixelBuffer for Bayer RAW):
  visible CFA grid, maze / zipper demosaic artefacts.
- Amplify sensor faults instead of hiding them: hot pixels, the vertical column pattern seen in
  ShaiCam's high-ISO sensor-RAW tests.
- Temporal colour split: R, G, B from different moments of a stack → rainbow trails on motion.
- Bit-depth crush (hard steps in gradients), random "chaos" mixing.

## What carries over from ShaiCam (foundation to copy, not share)
- Project in: /Users/shailevy/Documents/Claude/Projects/ShaiCam/ShaiCam (XcodeGen project.yml).
- Capture (AVFoundation, Bayer RAW / ProRAW, rotation handling incl. the selfie-sensor fix),
  saving to Photos (album), in-app gallery, Metal live preview, LUT engine (.cube), Core Image develop.
- Build & install: "Install on iPhone.command" (xcodegen → xcodebuild → devicectl install + launch,
  log in install.log). Phone device id 00008150-000C10303640401C. Claude runs it by opening the
  script from Finder (computer use) and reads install.log.
- Team: free "Personal Team" 6WF3NGGX23 so far. Shai enrolled in the paid Apple Developer Program on
  5 Dec (confirmation pending) → switch to the new team id, set up TestFlight upload.
- ERROR needs its own bundle id (e.g. ws.shai.error), name, icon, and its own Photos album.

## Decisions still open
- Plain "disposable" feel vs. precise controls (Shai: lab/dev-mode look; three controls above).
- Shoot-and-done, or also a Process editor like ShaiCam's.
