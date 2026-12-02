#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 || ( $# -eq 1 && ${1-} != --smoke ) ]]; then
    echo "Usage: $0 [--smoke]" >&2
    exit 2
fi

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/labki-pilot-test.XXXXXX")"
project="labki-private-pilot-test-$(date +%s)-$$"
base=(docker compose -p "$project" -f "$scratch/docker-compose.yml")
pilot=("${base[@]}" -f "$scratch/docker-compose.private-pilot.yml")
started=false

cleanup() {
    local status=$?
    if "$started"; then
        if ((status != 0)); then
            "${pilot[@]}" logs --no-color --tail 40 || true
        fi
        "${pilot[@]}" down --volumes || status=1
    fi
    rm -rf -- "$scratch"
    return "$status"
}
trap cleanup EXIT

cp "$repo/docker-compose.yml" "$repo/docker-compose.private-pilot.yml" "$scratch/"
mkdir -p "$scratch/"{config,images,mw-user-extensions,mw-user-skins}
cp "$repo/config/LocalSettings.private-pilot.php.example" "$scratch/config/LocalSettings.user.php"
db_password="db-$(openssl rand -hex 16)"
root_password="root-$(openssl rand -hex 16)"
admin_password="admin-$(openssl rand -hex 16)"
secret_key="$(openssl rand -hex 32)"
cat > "$scratch/config/secrets.env" <<CONFIG
MW_SITE_NAME='Private Pilot Test'
MW_SERVER=http://wiki
MW_ADMIN_USER=PilotAdmin
MW_ADMIN_PASS=$admin_password
MW_SECRET_KEY=$secret_key
MW_DB_NAME=labki
MW_DB_USER=labki
MW_DB_PASSWORD=$db_password
MARIADB_DATABASE=labki
MARIADB_USER=labki
MARIADB_PASSWORD=$db_password
MARIADB_ROOT_PASSWORD=$root_password
CONFIG

"${base[@]}" config --format json > "$scratch/base.json"
"${pilot[@]}" config --format json > "$scratch/pilot.json"
python3 - "$scratch" <<'PY'
import json
from pathlib import Path
import sys

scratch = Path(sys.argv[1])
base = json.loads((scratch / "base.json").read_text())
pilot = json.loads((scratch / "pilot.json").read_text())

def mount(config, service, target):
    return next(m for m in config["services"][service]["volumes"] if m["target"] == target)

assert base["services"]["db"]["image"] == "mariadb:10.11"
assert mount(base, "db", "/var/lib/mysql")["source"] == "db-data"
assert mount(base, "wiki", "/var/www/html/images")["type"] == "bind"
assert pilot["services"]["db"]["image"].startswith("mariadb:11.8.10@sha256:")
assert mount(pilot, "db", "/var/lib/mysql")["source"] == "private-pilot-db"
for service in ("wiki", "wiki-jobrunner"):
    assert mount(pilot, service, "/var/www/html/images")["source"] == "private-pilot-uploads"
assert pilot["services"]["wiki-jobrunner"]["depends_on"]["wiki"]["condition"] == "service_healthy"
assert pilot["networks"]["default"]["internal"] is True
assert all(not service.get("ports") for service in pilot["services"].values())
print("PASS: base and isolated pilot Compose configurations")
PY

if [[ ${1-} != --smoke ]]; then
    exit 0
fi

started=true
"${pilot[@]}" up -d --wait --wait-timeout 240
wiki() {
    "${pilot[@]}" exec -T wiki "$@"
}

expect_status() {
    local expected=$1 url=$2 actual
    shift 2
    actual="$(wiki curl -sS --max-time 15 -o /dev/null -w '%{http_code}' "$@" "$url")"
    if [[ $actual != "$expected" ]]; then
        echo "Expected HTTP $expected for $url, got $actual" >&2
        exit 1
    fi
}
expect_status 200 'http://wiki/index.php?title=Special:UserLogin'

api() {
    wiki curl -fsS --max-time 15 -b /tmp/pilot-cookie -c /tmp/pilot-cookie "$@" http://wiki/api.php
}
value() {
    python3 -c 'import json, sys
data = json.load(sys.stdin)
for key in sys.argv[1:]:
    data = data[int(key)] if isinstance(data, list) else data[key]
print(data)' "$@"
}

[[ $(api --get -d action=query -d format=json -d prop=revisions -d titles=Main_Page | value error code) == readapidenied ]]
login_token="$(api --get -d action=query -d format=json -d meta=tokens -d type=login | value query tokens logintoken)"
[[ $(api -d action=login -d format=json -d lgname=PilotAdmin --data-urlencode "lgpassword=$admin_password" \
        --data-urlencode "lgtoken=$login_token" | value login result) == Success ]]
expect_status 404 'http://wiki/index.php?title=Special:RequestAccount' -b /tmp/pilot-cookie

edit_token="$(api --get -d action=query -d format=json -d meta=tokens | value query tokens csrftoken)"
marker="private-pilot-page-$(openssl rand -hex 16)"
[[ $(api -d action=edit -d format=json -d title=Main_Page --data-urlencode "text=$marker" \
        --data-urlencode "token=$edit_token" | value edit result) == Success ]]
[[ $(api --get -d action=query -d format=json -d formatversion=2 -d prop=revisions -d titles=Main_Page \
        -d rvprop=content -d rvslots=main | value query pages 0 revisions 0 slots main content) == "$marker" ]]
wiki curl -sS --max-time 15 'http://wiki/wiki/Main_Page' > "$scratch/anonymous.html"
if grep -F "$marker" "$scratch/anonymous.html" > /dev/null; then
    echo "Pilot exposed the main page to an anonymous visitor." >&2
    exit 1
fi
"${pilot[@]}" logs --no-color db wiki wiki-jobrunner > "$scratch/service.log"
if grep -F -e "$db_password" -e "$admin_password" -e "$root_password" -e "$secret_key" "$scratch/service.log" > /dev/null; then
    echo "Pilot configuration leaked a synthetic credential in the service log." >&2
    exit 1
fi
grep -F '[jobrunner] Starting job runner loop...' "$scratch/service.log" > /dev/null
echo "PASS: anonymous refusal, authenticated page read, worker startup and credential logging"
