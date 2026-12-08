#!/bin/bash
#
# set-local-build-number.sh
#
# Numbers archives made in Xcode the way GitHub builds are numbered: the highest
# build already in App Store Connect for this app, plus 1.
#
# Runs as a pre-action of the Trio scheme's Archive action. It writes
# ConfigBuildNumber.xcconfig (ignored by git), which Config.xcconfig includes last.
#
# Needs an App Store Connect API key on this Mac (the same kind GitHub builds use),
# described in ~/.appstoreconnect/trio.env:
#
#   KEY_ID=ABC123DEFG
#   ISSUER_ID=00000000-0000-0000-0000-000000000000
#   KEY_PATH=/Users/you/.appstoreconnect/AuthKey_ABC123DEFG.p8
#
# If App Store Connect can't be reached, it falls back to the last number this Mac
# used plus 1. If there is no such number either, it writes nothing, and the archive
# keeps APP_BUILD_NUMBER from Config.xcconfig (1), as before.
#
# Output goes to $TMPDIR/trio-set-local-build-number.log. GitHub builds skip this
# script and number themselves.

if [ "$CI" = "true" ]; then
    echo "CI detected - GitHub builds set their own build number."
    exit 0
fi

root="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
out="$root/ConfigBuildNumber.xcconfig"
config_dir="$HOME/.appstoreconnect"
env_file="$config_dir/trio.env"
last_file="$config_dir/trio-last-build-number"

# Never reuse a number written by an earlier archive
rm -f "$out"

write_number() {
    printf '// Written by scripts/set-local-build-number.sh when archiving in Xcode. Do not commit.\nAPP_BUILD_NUMBER = %s\n' "$1" > "$out"
    mkdir -p "$config_dir" && echo "$1" > "$last_file"
    echo "Archive build number: $1 ($2)"
}

latest=""
if [ -f "$env_file" ]; then
    # shellcheck disable=SC1090
    . "$env_file"
    bundle_id="${PRODUCT_BUNDLE_IDENTIFIER:-org.nightscout.${DEVELOPMENT_TEAM}.trio}"
    latest=$(KEY_ID="$KEY_ID" ISSUER_ID="$ISSUER_ID" KEY_PATH="$KEY_PATH" BUNDLE_ID="$bundle_id" \
        /usr/bin/python3 -I - <<'PY'
import base64, json, os, subprocess, sys, time, urllib.parse, urllib.request

def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()

def der_to_raw(sig):
    # ECDSA signature: SEQUENCE { INTEGER r, INTEGER s } -> r || s, 32 bytes each
    def read_int(buf, i):
        assert buf[i] == 0x02
        n = buf[i + 1]
        return int.from_bytes(buf[i + 2:i + 2 + n], "big"), i + 2 + n
    i = 2 if sig[1] < 0x80 else 2 + (sig[1] & 0x7F)
    r, i = read_int(sig, i)
    s, _ = read_int(sig, i)
    return r.to_bytes(32, "big") + s.to_bytes(32, "big")

def token():
    now = int(time.time())
    header = b64url(json.dumps({"alg": "ES256", "kid": os.environ["KEY_ID"], "typ": "JWT"}).encode())
    claims = b64url(json.dumps({"iss": os.environ["ISSUER_ID"], "iat": now, "exp": now + 600,
                                "aud": "appstoreconnect-v1"}).encode())
    signing_input = f"{header}.{claims}".encode()
    der = subprocess.run(["/usr/bin/openssl", "dgst", "-sha256", "-sign", os.environ["KEY_PATH"]],
                         input=signing_input, capture_output=True, check=True).stdout
    return f"{header}.{claims}.{b64url(der_to_raw(der))}"

def get(path, params, jwt):
    url = "https://api.appstoreconnect.apple.com" + path + "?" + urllib.parse.urlencode(params)
    request = urllib.request.Request(url, headers={"Authorization": "Bearer " + jwt})
    with urllib.request.urlopen(request, timeout=20) as response:
        return json.load(response)

try:
    jwt = token()
    apps = get("/v1/apps", {"filter[bundleId]": os.environ["BUNDLE_ID"]}, jwt)["data"]
    if not apps:
        sys.exit("no app with bundle ID " + os.environ["BUNDLE_ID"])
    builds = get("/v1/builds", {"filter[app]": apps[0]["id"], "sort": "-uploadedDate",
                                "limit": "200", "fields[builds]": "version"}, jwt)["data"]
    numbers = [int(b["attributes"]["version"]) for b in builds if b["attributes"]["version"].isdigit()]
    print(max(numbers) if numbers else 0)
except Exception as error:
    sys.exit(f"App Store Connect lookup failed: {error}")
PY
    )
    [ -n "$latest" ] || echo "Could not read the latest build from App Store Connect."
else
    echo "No $env_file - cannot ask App Store Connect for the latest build."
fi

if [ -n "$latest" ]; then
    write_number $((latest + 1)) "App Store Connect latest is $latest"
elif [ -s "$last_file" ]; then
    write_number $(($(cat "$last_file") + 1)) "fallback: last number used on this Mac + 1"
else
    echo "No build number written; the archive uses APP_BUILD_NUMBER from Config.xcconfig."
fi
