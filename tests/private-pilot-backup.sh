#!/usr/bin/env bash
set -euo pipefail
umask 077

repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
scratch="$(mktemp -d "/tmp/labki-backup-test.XXXXXXXX")"
export GNUPGHOME="$scratch/keyring"
cleanup() {
    gpgconf --kill gpg-agent >/dev/null 2>&1 || true
    rm -rf -- "$scratch"
}
trap cleanup EXIT
mkdir -m 700 "$GNUPGHOME"
mkdir "$scratch/bin" "$scratch/backups with spaces" "$scratch/failure"
export FIXTURE="$scratch/fixture"
mkdir -p "$FIXTURE"/{images,mw-config,mw-user-extensions,mw-user-skins}
printf 'test uploaded content\n' > "$FIXTURE/images/upload.txt"
printf 'MW_SECRET_KEY=test-local-secret\n' > "$FIXTURE/mw-config/secrets.env"
printf '<?php // fixture\n' > "$FIXTURE/mw-user-extensions/extension.php"

gpg=(gpg --no-options --batch)
"${gpg[@]}" --quiet --passphrase '' --quick-generate-key 'Pilot backup test' ed25519 sign 0
fingerprint="$("${gpg[@]}" --with-colons --list-keys 'Pilot backup test' | awk -F: '$1 == "fpr" { print $10; exit }')"
"${gpg[@]}" --quiet --passphrase '' --quick-add-key "$fingerprint" cv25519 encr 0

# A local default recipient must not be included in the encrypted payload.
"${gpg[@]}" --quiet --passphrase '' --quick-generate-key 'Unselected backup key' ed25519 sign 0
unselected="$("${gpg[@]}" --with-colons --list-keys 'Unselected backup key' | awk -F: '$1 == "fpr" { print $10; exit }')"
"${gpg[@]}" --quiet --passphrase '' --quick-add-key "$unselected" cv25519 encr 0
printf 'encrypt-to %s\n' "$unselected" > "$GNUPGHOME/gpg.conf"

cat > "$scratch/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
[[ $# -ge 6 && $1 == compose && $2 == -p && $3 == 'test project' && $4 == -f && $5 == 'compose path.yml' ]]
shift 5
if [[ $1 == config ]]; then
    [[ $# -eq 1 ]]
    printf 'services:\n  wiki:\n    environment:\n      MW_SECRET_KEY: test-private-compose-value\n'
    if [[ ${FAIL_LATE:-0} == 1 ]]; then
        printf 'test-private-compose-error' >&2
        exit 17
    fi
    exit 0
fi
[[ $1 == exec && $2 == -T ]]
shift 2
case "$1:$2" in
    wiki:sh)
        [[ $3 == -ec && $4 == *MW_DB_HOST* ]]
        ;;
    db:sh)
        [[ $3 == -ec && $4 == *mariadb-dump* && $4 == *--single-transaction* ]]
        printf 'INSERT INTO private_page VALUES (9, "private SQL payload");\n'
        ;;
    wiki:tar)
        case "$4" in
            /var/www/html/images) tar -C "$FIXTURE/images" -cf - . ;;
            /) tar -C "$FIXTURE" -cf - mw-config mw-user-extensions mw-user-skins ;;
            *) exit 19 ;;
        esac
        ;;
    *) exit 18 ;;
esac
DOCKER
chmod +x "$scratch/bin/docker"
export PATH="$scratch/bin:$PATH"
backup() {
    bash "$repo/scripts/backup-private-pilot.sh" --recipient "$1" --destination "$2" -- \
        -p 'test project' -f 'compose path.yml'
}

archive="$(backup "$(printf '%s' "$fingerprint" | tr '[:upper:]' '[:lower:]')" "$scratch/backups with spaces")"
[[ -f $archive ]]
[[ $(tar -tf "$archive") == $'database.sql.gpg\nuploads.tar.gpg\nsite-files.tar.gpg\ncompose.yaml.gpg' ]]
[[ $(find "$scratch/backups with spaces" -mindepth 1 -maxdepth 1 -print) == "$archive" ]]
python3 - "$archive" <<'PY'
from pathlib import Path
import sys
assert Path(sys.argv[1]).stat().st_mode & 0o777 == 0o600
PY

decrypt() {
    tar -xOf "$archive" "$1" | "${gpg[@]}" --quiet --status-fd 2 --decrypt 2> "$scratch/decrypt-status"
}
[[ $(decrypt database.sql.gpg) == 'INSERT INTO private_page VALUES (9, "private SQL payload");' ]]
[[ $(grep -c '^\[GNUPG:\] ENC_TO ' "$scratch/decrypt-status") == 1 ]]
[[ $(decrypt uploads.tar.gpg | tar -xOf - ./upload.txt) == 'test uploaded content' ]]
[[ $(decrypt site-files.tar.gpg | tar -xOf - mw-config/secrets.env) == 'MW_SECRET_KEY=test-local-secret' ]]
[[ $(decrypt site-files.tar.gpg | tar -xOf - mw-user-extensions/extension.php) == '<?php // fixture' ]]
[[ $(decrypt compose.yaml.gpg) == *'MW_SECRET_KEY: test-private-compose-value'* ]]

if backup "${fingerprint: -16}" "$scratch/failure" > /dev/null 2>&1; then
    echo 'Backup accepted a short key ID.' >&2
    exit 1
fi
if backup 0000000000000000000000000000000000000000 "$scratch/failure" > /dev/null 2>&1; then
    echo 'Backup accepted an absent primary fingerprint.' >&2
    exit 1
fi
if FAIL_LATE=1 backup "$fingerprint" "$scratch/failure" > "$scratch/failure.log" 2>&1; then
    echo 'Backup accepted a failed Compose configuration stream.' >&2
    exit 1
fi
grep -Fx 'Effective Compose configuration backup failed.' "$scratch/failure.log" > /dev/null
if grep -F 'test-private-compose' "$scratch/failure.log"; then
    echo 'Backup exposed private producer output on failure.' >&2
    exit 1
fi
[[ -z $(find "$scratch/failure" -mindepth 1 -print) ]]
echo 'PASS: encrypted backup payloads, exact recipient, permissions, and late failure cleanup'
