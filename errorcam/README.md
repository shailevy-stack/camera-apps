# errorcam

ShaiCam's sibling. ShaiCam polishes the sensor; errorcam amplifies its grit — digital-age lomography.
Bundle id `ws.shai.errorcam`, own Photos album "errorcam". Foundation copied (not shared) from ShaiCam.

## Controls (v0.1)

- **DEPTH** (0–12 stops) — digital ND. The sensor runs at its highest ISO and shortest shutter and gets
  2^DEPTH times less light than a correct exposure; the develop pushes it back up by the same amount in
  linear light. Effective ISO = sensor ISO × 2^push.
- **SHUTTER** — AUTO = one frame, as short as DEPTH asks. A set shutter up to the sensor's limit (~1 s)
  is one real exposure; longer, or too bright for one frame, is a **stack**: 4–24 short sensor-RAW frames
  spread over the shutter time. Each frame takes over a random 1/k of the pixels, so every pixel comes from
  one random moment: smears made of confetti, with each frame's full noise kept (not averaged away).
- **EXP.COMP** ±3 stops.
- **COL / B&W** — Kodak E100G or Ilford Delta 800 (Shai's LUTs).

Telemetry above the viewfinder shows what the sensor really does (SNS ISO, shutter, frames) and what errorcam
adds (PUSH, EFF ISO). FLOOR = the sensor couldn't be starved further (shortest shutter, lowest ISO).
UNDER = not enough light even at max ISO; pushed further than DEPTH. "LIVE ≈" = the viewfinder runs a
shallower, shorter version of the exposure (max 2 stops starved, max 1/20 s) and pushes the rest digitally.

Develop: sensor RAW (Bayer, 12 MP), developed linear (no tone curve, no noise reduction, no local tone mapping) → push as an exact linear gain → sRGB + gentle S curve → LUT → HEIC. Lens row 13·24·48·100·200 (48/200 are 2× centre crops), FRONT/BACK flip (selfies saved mirrored). Each press logs to Documents/Debug (Get Debug.command).
Saved as HEIC + DNG in one Photos asset (for a stack, the DNG is its first frame). The HEIC's EXIF
user comment records depth, push, effective ISO, frames and look.

Metering: the camera's auto exposure reads the scene once (and again after a tap); from then on errorcam drives
the sensor itself and tracks the light through the meter offset.

## Scripts (double-click in Finder)

- `Build errorcam.command` — compile only, no signing → build.log
- `Install on iPhone.command` — build, sign with the team in team.txt, install + launch → install.log
- `Upload to TestFlight.command` — Release archive, signed with the paid team, upload → testflight.log
- `Check Setup.command` — teams, identities, phone → setup.log
- `Get Crash Logs.command` → crash.log, crashlogs/
