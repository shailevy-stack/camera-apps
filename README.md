# camera-apps

Shai's iPhone camera apps, one folder each:

- `shaicam/` — **ShaiCam** (`ws.shai.cam`): RAW camera with manual control, own LUTs, RAW editor
- `errorcam/` — **errorcam** (`ws.shai.errorcam`): digital-age lomography, amplifies the sensor's grit

Each folder has a `project.yml`; XcodeGen turns it into the Xcode project (not committed).

## Working remotely

Push a change inside `shaicam/` or `errorcam/` to `main` → GitHub Actions builds that app on a cloud Mac,
signs it with the paid team (cloud-managed signing through an App Store Connect API key) and uploads it to
**TestFlight**. A few minutes after the run turns green (plus Apple's processing, usually 5–15 min) the update
appears in the TestFlight app on the iPhone. The Mac at home can be off.

- Manual run / compile check only: Actions tab → pick the app → **Run workflow** (untick *upload*).
- Build errors are shown in the run's summary; full logs are attached as `logs-<app>`.
- Build numbers are timestamps (`YYYYMMDDHHMM`), the same scheme as the local `Upload to TestFlight.command`.

### Repository secrets (Settings → Secrets and variables → Actions)

| Name | What |
|---|---|
| `ASC_KEY_ID` | Key ID of the App Store Connect API key (Admin role) |
| `ASC_ISSUER_ID` | Issuer ID shown above the keys list |
| `ASC_KEY_P8` | Full text of the downloaded `AuthKey_XXXX.p8` file, including the BEGIN/END lines |

Team ID `6WF3NGGX23` is set in the workflow and in both `project.yml` files (not a secret).

## At the Mac

The `.command` scripts in each folder still work for cable installs, crash logs and debug files.
