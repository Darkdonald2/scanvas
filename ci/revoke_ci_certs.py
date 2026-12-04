"""Revokes the Apple Development certificates that earlier CI runs created.

Every signed archive on a fresh CI machine makes Xcode create a new development certificate through the App
Store Connect API key (named "... Created via API ..."). They pile up until the account's limit is reached and
signing fails with "Your account has reached the maximum number of certificates". This removes only those
API-created development certificates; certificates a person made (in Xcode or on the website) and all
distribution certificates are left alone. Names are not printed (the build log is public).
"""
import json, os, sys, time, urllib.request, urllib.error
import jwt  # pyjwt[crypto]

key_id, issuer, key = os.environ["ASC_KEY_ID"], os.environ["ASC_ISSUER_ID"], os.environ["ASC_KEY_P8"]
now = int(time.time())
token = jwt.encode({"iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"},
                   key, algorithm="ES256", headers={"kid": key_id, "typ": "JWT"})
base = "https://api.appstoreconnect.apple.com/v1/certificates"


def call(url, method="GET"):
    req = urllib.request.Request(url, method=method, headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=60) as r:
        body = r.read()
        return json.loads(body) if body else {}


certs, url = [], base + "?limit=200"
while url:
    page = call(url)
    certs += page.get("data", [])
    url = page.get("links", {}).get("next")

kinds = {}
removed = 0
for c in certs:
    a = c.get("attributes", {})
    kind = a.get("certificateType", "?")
    kinds[kind] = kinds.get(kind, 0) + 1
    text = f'{a.get("name", "")} {a.get("displayName", "")}'
    if kind in ("DEVELOPMENT", "IOS_DEVELOPMENT") and "Created via API" in text:
        try:
            call(f'{base}/{c["id"]}', "DELETE")
            removed += 1
        except urllib.error.HTTPError as e:
            print(f"could not revoke one certificate: HTTP {e.code}")
print("certificates by type:", kinds)
print(f"revoked {removed} development certificate(s) created by earlier CI runs")
