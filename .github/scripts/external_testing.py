"""Sets up TestFlight external testing for ShaiCam and errorcam through the App Store Connect API:
test information, review contact, an external group with a public link, the newest build in it,
and (once per version) the submission to Beta App Review. Safe to run again."""
import json, os, sys, time, urllib.error, urllib.request
import jwt

API = "https://api.appstoreconnect.apple.com/v1"
KEY_ID, ISSUER = os.environ["ASC_KEY_ID"].strip(), os.environ["ASC_ISSUER_ID"].strip()
KEY = open(os.environ["KEY_PATH"]).read()
CONTACT = dict(contactFirstName="Shai", contactLastName="Levy",
               contactEmail=os.environ["CONTACT_EMAIL"], contactPhone=os.environ["CONTACT_PHONE"])
SUBMIT = os.environ.get("SUBMIT", "true") == "true"
GROUP, LIMIT = "Testers", 50
APPS = {
    "ws.shai.cam": "A RAW camera with full manual control and custom film looks (LUTs), plus a built-in RAW editor. "
                   "Please test shooting in different light, the looks, the gallery and the editor. "
                   "Send feedback with a screenshot right from TestFlight.",
    "ws.shai.errorcam": "Digital-age lomography: a camera that pushes the iPhone sensor's raw grit instead of hiding it. "
                        "Please try DEPTH and long shutter times in different light and tell me what surprised you.",
}
NOTES = ("Personal camera app by a photographer. No login needed. Needs camera and photo library access; "
         "best on an iPhone Pro (ProRAW).")

def token():
    now = int(time.time())
    return jwt.encode({"iss": ISSUER, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"},
                      KEY, algorithm="ES256", headers={"kid": KEY_ID})

def call(method, path, body=None, ok_codes=(200, 201, 204)):
    req = urllib.request.Request(API + path if path.startswith("/") else path, method=method,
                                 data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req) as r:
            txt = r.read()
            return json.loads(txt) if txt else {}
    except urllib.error.HTTPError as e:
        detail = e.read().decode()[:800]
        raise RuntimeError(f"{method} {path} -> {e.code}: {detail}")

failed = False
for bundle, description in APPS.items():
    try:
        print(f"\n=== {bundle}")
        app = call("GET", f"/apps?filter[bundleId]={bundle}")["data"][0]
        aid = app["id"]; print("app", app["attributes"]["name"], aid)

        # test information (description + feedback email)
        locs = call("GET", f"/apps/{aid}/betaAppLocalizations")["data"]
        attrs = {"description": description, "feedbackEmail": CONTACT["contactEmail"]}
        en = next((l for l in locs if l["attributes"]["locale"].startswith("en")), None)
        if en:
            call("PATCH", f"/betaAppLocalizations/{en['id']}",
                 {"data": {"type": "betaAppLocalizations", "id": en["id"], "attributes": attrs}})
        else:
            call("POST", "/betaAppLocalizations", {"data": {"type": "betaAppLocalizations",
                 "attributes": {**attrs, "locale": "en-US"},
                 "relationships": {"app": {"data": {"type": "apps", "id": aid}}}}})
        print("test information: set")

        # beta app review contact
        rd = call("GET", f"/apps/{aid}/betaAppReviewDetail")["data"]
        call("PATCH", f"/betaAppReviewDetails/{rd['id']}", {"data": {"type": "betaAppReviewDetails", "id": rd["id"],
             "attributes": {**CONTACT, "demoAccountRequired": False, "notes": NOTES}}})
        print("review contact: set")

        # newest processed build
        builds = call("GET", f"/builds?filter[app]={aid}&sort=-uploadedDate&limit=1&include=preReleaseVersion")
        b = builds["data"][0]; bid = b["id"]
        ver = builds.get("included", [{}])[0].get("attributes", {}).get("version", "?")
        print("newest build", ver, b["attributes"]["version"], b["attributes"]["processingState"])

        # what to test for this build
        bl = call("GET", f"/builds/{bid}/betaBuildLocalizations")["data"]
        whats = {"whatsNew": "First beta. Shoot anything and tell me what works and what doesn't."}
        if bl:
            call("PATCH", f"/betaBuildLocalizations/{bl[0]['id']}",
                 {"data": {"type": "betaBuildLocalizations", "id": bl[0]["id"], "attributes": whats}})
        else:
            call("POST", "/betaBuildLocalizations", {"data": {"type": "betaBuildLocalizations",
                 "attributes": {**whats, "locale": "en-US"},
                 "relationships": {"build": {"data": {"type": "builds", "id": bid}}}}})

        # external group with public link
        groups = call("GET", f"/apps/{aid}/betaGroups")["data"]
        g = next((x for x in groups if x["attributes"]["name"] == GROUP and not x["attributes"]["isInternalGroup"]), None)
        if not g:
            g = call("POST", "/betaGroups", {"data": {"type": "betaGroups",
                     "attributes": {"name": GROUP, "publicLinkEnabled": True, "publicLinkLimitEnabled": True,
                                    "publicLinkLimit": LIMIT, "feedbackEnabled": True},
                     "relationships": {"app": {"data": {"type": "apps", "id": aid}}}}})["data"]
            print("group created")
        call("POST", f"/betaGroups/{g['id']}/relationships/builds", {"data": [{"type": "builds", "id": bid}]})
        print("build added to group", GROUP)

        # beta app review
        state = call("GET", f"/builds/{bid}/betaAppReviewSubmission", ok_codes=(200,)).get("data")
        if state:
            print("review:", state["attributes"].get("betaReviewState"))
        elif SUBMIT:
            try:
                r = call("POST", "/betaAppReviewSubmissions", {"data": {"type": "betaAppReviewSubmissions",
                         "relationships": {"build": {"data": {"type": "builds", "id": bid}}}}})
                print("review: submitted,", r["data"]["attributes"].get("betaReviewState"))
            except RuntimeError as e:
                print("review: not submitted:", e)

        g = call("GET", f"/betaGroups/{g['id']}")["data"]["attributes"]
        print("PUBLIC LINK:", g.get("publicLink") or "(appears once the build is approved)")
    except Exception as e:
        failed = True
        print("FAILED:", e)
sys.exit(1 if failed else 0)
