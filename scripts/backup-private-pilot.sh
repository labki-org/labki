#!/usr/bin/env bash
set -euo pipefail
umask 077

usage() {
    printf 'Usage: %s --recipient FINGERPRINT --destination DIRECTORY -- COMPOSE_OPTIONS...\n' "$0"
}

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

recipient=''
destination=''
while (($#)); do
    case "$1" in
        --recipient|--destination)
            (($# >= 2)) || fail "Missing value for $1."
            if [[ $1 == --recipient ]]; then
                recipient=$2
            else
                destination=$2
            fi
            shift 2
            ;;
        --)
            shift
            break
            ;;
        --help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            fail "Unknown option: $1."
            ;;
    esac
done

[[ $recipient =~ ^([[:xdigit:]]{40}|[[:xdigit:]]{64})$ ]] ||
    fail 'Provide the full fingerprint of the recipient’s primary GPG key.'
[[ -d $destination ]] || fail 'The backup destination must be an existing directory.'
(($#)) || fail 'Provide the active pilot’s Docker Compose options after --.'
command -v gpg >/dev/null || fail 'GnuPG is required.'
command -v docker >/dev/null || fail 'Docker Compose is required.'

recipient="$(printf '%s' "$recipient" | LC_ALL=C tr '[:lower:]' '[:upper:]')"
destination="$(cd -- "$destination" && pwd -P)"
compose=(docker compose "$@")
gpg=(gpg --no-options --batch)

if ! "${gpg[@]}" --with-colons --list-keys "$recipient" 2>/dev/null | awk -F: -v expected="$recipient" '
    $1 == "pub" { primary = 1 }
    $1 == "fpr" && primary {
        if ($10 == expected) matched = 1
        primary = 0
    }
    END { exit !matched }
'; then
    fail 'The full primary fingerprint was not found in the local GPG keyring.'
fi

stage="$(mktemp -d "$destination/.labki-backup.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

encrypt() {
    # The operator verifies the certificate by its full primary fingerprint.
    # GnuPG may select an encryption-capable subkey of that certificate.
    "${gpg[@]}" --trust-model always --no-encrypt-to --recipient "$recipient" \
        --output "$stage/$1" --encrypt
}

# The bundled database sidecar and the wiki must be from the same project.
if ! "${compose[@]}" exec -T wiki sh -ec 'test "${MW_DB_HOST:-db}" = db' >/dev/null 2>&1; then
    fail 'Cannot confirm that the running wiki uses the bundled db service.'
fi

# Service diagnostics can contain private values. Report the failed stage
# without copying producer output or resolved configuration to the terminal.
if ! "${compose[@]}" exec -T db sh -ec '
    export MYSQL_PWD="${MARIADB_PASSWORD:?}"
    exec mariadb-dump --user="${MARIADB_USER:?}" --single-transaction --quick \
        --skip-lock-tables --hex-blob -- "${MARIADB_DATABASE:?}"
' 2>/dev/null | encrypt database.sql.gpg; then
    fail 'Database backup failed. Check the bundled database and encryption key.'
fi

if ! "${compose[@]}" exec -T wiki tar -C /var/www/html/images -cf - . \
    2>/dev/null | encrypt uploads.tar.gpg; then
    fail 'Uploads backup failed. Check the wiki service and its uploads volume.'
fi

if ! "${compose[@]}" exec -T wiki tar -C / -cf - mw-config mw-user-extensions mw-user-skins \
    2>/dev/null | encrypt site-files.tar.gpg; then
    fail 'Site files backup failed. Check the wiki service and its site mounts.'
fi

if ! "${compose[@]}" config 2>/dev/null | encrypt compose.yaml.gpg; then
    fail 'Effective Compose configuration backup failed.'
fi

# Every member of the outer transport archive is already encrypted. Linking
# into the same filesystem publishes a complete file without replacing a
# previous backup, even if the generated name happens to collide.
suffix=${stage##*.}
archive="labki-backup-$(date -u +%Y%m%dT%H%M%SZ)-$suffix.tar"
tar -C "$stage" -cf "$stage/$archive" \
    database.sql.gpg uploads.tar.gpg site-files.tar.gpg compose.yaml.gpg
ln "$stage/$archive" "$destination/" || fail 'Could not publish the encrypted backup bundle.'
printf '%s\n' "$destination/$archive"
