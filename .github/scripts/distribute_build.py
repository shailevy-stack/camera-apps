"""Hands a freshly uploaded build to the external TestFlight group "Testers" (public link).
Waits for Apple to finish processing the build, sets "What to Test" from the commit message,
adds the build to the group and submits it to Beta App Review when it needs one.
Later builds of an already approved version are usually approved by Apple within minutes.
Env: ASC_KEY_ID, ASC_ISSUER_ID, KEY_PATH, BUNDLE_ID, BUILD_NUMBER, WHATS_NEW (optional)."""
import json, os, sys, time, urllib.error, urllib.request
import jwt

API = "https://api.appstoreconnect.apple.com/v1"
KEY_ID, ISSUER = os.environ["ASC_KEY_ID"].strip(), os.environ["ASC_ISSUER_ID"].strip()
KEY = open(os.environ["KEY_PATH"]).read()
BUNDLE, BUILD = os.environ["BUNDLE_ID"], os.environ["BUILD_NUMBER"]
def plain(text):
    """App Store Connect rejects some symbols in "What to Test" (it refused ✓): keep letters, digits and
    ordinary punctuation, spell out a few common symbols, drop the rest."""
    for a, b in {"→": "->", "←": "<-", "✓": "", "✕": "x", "●": "", "•": "-", "×": "x", "±": "+/-", "≥": ">=", "≤": "<="}.items():
        text = text.replace(a, b)
    keep = set("—–‘’“”…·°")
    return "".join(c for c in text if ord(c) < 0x2000 or c in keep)

WHATS_NEW = plain((os.environ.get("WHATS_NEW") or "").strip())[:3900] or "New build. Shoot anything and tell me what works and what doesn't."
GROUP = "Testers"
WAIT_MINUTES = 40

def token():
    now = int(time.time())
    return jwt.encode({"iss": ISSUER, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"},
                      KEY, algorithm="ES256", headers={"kid": KEY_ID})

def call(method, path, body=None):
    req = urllib.request.Request(API + path, method=method,
                                 data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req) as r:
            txt = r.read()
            return json.loads(txt) if txt else {}
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"{method} {path} -> {e.code}: {e.read().decode()[:800]}")

app = call("GET", f"/apps?filter[bundleId]={BUNDLE}")["data"][0]
aid = app["id"]
print("app", app["attributes"]["name"], "build", BUILD)

# wait until Apple has processed the upload
deadline = time.time() + WAIT_MINUTES * 60
build = None
while time.time() < deadline:
    found = call("GET", f"/builds?filter[app]={aid}&filter[version]={BUILD}&limit=1")["data"]
    state = found[0]["attributes"]["processingState"] if found else "NOT YET VISIBLE"
    print(time.strftime("%H:%M:%S"), "processing:", state)
    if found and state == "VALID":
        build = found[0]
        break
    if found and state in ("FAILED", "INVALID"):
        sys.exit(f"Apple rejected build {BUILD} during processing ({state})")
    time.sleep(60)
if not build:
    sys.exit(f"build {BUILD} still not processed after {WAIT_MINUTES} min — re-run 'TestFlight external testing' later")
bid = build["id"]

# "What to Test" = the commit message
bl = call("GET", f"/builds/{bid}/betaBuildLocalizations")["data"]
if bl:
    call("PATCH", f"/betaBuildLocalizations/{bl[0]['id']}",
         {"data": {"type": "betaBuildLocalizations", "id": bl[0]["id"], "attributes": {"whatsNew": WHATS_NEW}}})
else:
    call("POST", "/betaBuildLocalizations", {"data": {"type": "betaBuildLocalizations",
         "attributes": {"whatsNew": WHATS_NEW, "locale": "en-US"},
         "relationships": {"build": {"data": {"type": "builds", "id": bid}}}}})
print("what to test: set")

# add to the external group
groups = call("GET", f"/apps/{aid}/betaGroups")["data"]
g = next((x for x in groups if x["attributes"]["name"] == GROUP and not x["attributes"]["isInternalGroup"]), None)
if not g:
    sys.exit(f"no external group '{GROUP}' — run the 'TestFlight external testing' workflow once first")
# Apple sometimes answers 404 "no resource of type 'builds'" for a build it has just reported VALID;
# it clears up after a few minutes, so retry before giving up.
for attempt in range(8):
    try:
        call("POST", f"/betaGroups/{g['id']}/relationships/builds", {"data": [{"type": "builds", "id": bid}]})
        break
    except RuntimeError as e:
        if "404" not in str(e) or attempt == 7:
            raise
        print("group: build not linkable yet, retrying in 60 s")
        time.sleep(60)
print("added to group", GROUP)

# beta app review (needed before external testers see it; quick for later builds of an approved version)
sub = call("GET", f"/builds/{bid}/betaAppReviewSubmission").get("data")
if sub:
    print("review:", sub["attributes"].get("betaReviewState"))
else:
    try:
        r = call("POST", "/betaAppReviewSubmissions", {"data": {"type": "betaAppReviewSubmissions",
                 "relationships": {"build": {"data": {"type": "builds", "id": bid}}}}})
        print("review: submitted,", r["data"]["attributes"].get("betaReviewState"))
    except RuntimeError as e:
        # e.g. an earlier build of this version is still waiting for its first review
        print("review: not submitted now:", e)
        print("-> once the pending review is done, re-run 'TestFlight external testing' to submit the newest build")
