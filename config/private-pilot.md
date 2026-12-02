# Private Labki pilot

Use a fresh Labki checkout and Compose project for this pilot. The overlay uses MariaDB 11.8 and dedicated database and uploads volumes. The base Compose configuration still runs MariaDB 10.11. Keep the base configuration for existing wikis.

1. Copy `config/secrets.env.example` to `config/secrets.env`. Set matching wiki and MariaDB database credentials, a unique administrator password, and `MW_SERVER` to the HTTPS origin. Add `MW_SECRET_KEY` with its own value from `openssl rand -hex 32`. Use shell quoting for values with spaces, such as `MW_SITE_NAME='Private Labki'`. Back up this file alongside the database and site settings.
2. Copy `config/LocalSettings.private-pilot.php.example` to `config/LocalSettings.user.php`. The example closes public read and account requests, disables uploads and SQL debug logging, and loads the version of SemanticSchemas bundled in the pinned platform image.
3. Use the same Compose file list for every pilot operation. The stock `update.sh` does not apply the private overlay. Start with `docker compose -f docker-compose.yml -f docker-compose.private-pilot.yml up -d --wait`. Update the pilot's image pins deliberately after validating and backing up the instance.

The pilot leaves VectorSearch disabled. Add it only after its storage, privacy, and provider checks pass. Use an administrator to provision users, for example through MediaWiki's `createAndPromote` maintenance script over the authorized deployment shell. Check the worker's actual job progress after startup.

## Existing HTTPS proxy

The pilot publishes no host ports. To use an existing reverse proxy, attach only `wiki` to the proxy's Docker network through a separate site-local Compose file applied after the pilot overlay. Keep the database and worker on the internal network.

```yaml
services:
  wiki:
    networks:
      default: {}
      ingress:
        aliases: [labki-private-pilot]
networks:
  ingress:
    external: true
    name: shared-proxy
```

Replace `shared-proxy` with the existing network name. Add a site block to the proxy, replacing the example hostname.

```caddyfile
pilot.example.org {
    @uploads path /images /images/*
    respond @uploads 404
    reverse_proxy labki-private-pilot:80
}
```

Keep the uploads volume empty. MediaWiki login controls wiki-page access, and Apache can serve files directly from its document root. Check anonymous content and file URLs through the actual proxy before adding private data. If the pilot later needs uploads, configure MediaWiki image authorization and test file delivery before allowing them. [MediaWiki access and upload guidance](https://www.mediawiki.org/wiki/Manual:Preventing_access#Restrict_access_to_uploaded_files)

Run `bash tests/private-pilot.sh` to check the Compose configuration. Add `--smoke` to exercise login, anonymous access controls, and the worker against a disposable deployment.

## Encrypted backups

Use a local GnuPG keyring containing the backup recipient’s public certificate. Verify the full primary fingerprint through a trusted channel. Keep a separate recoverable copy of the associated private key. Set `BACKUP_FINGERPRINT` to the verified fingerprint and `BACKUP_DIRECTORY` to an existing directory on a local filesystem supporting hard links.

Run the backup from the pilot checkout with the same Compose options as the running deployment, including any site-local ingress file.

```sh
bash scripts/backup-private-pilot.sh \
  --recipient "$BACKUP_FINGERPRINT" --destination "$BACKUP_DIRECTORY" -- \
  -f docker-compose.yml -f docker-compose.private-pilot.yml
```

The command prints the encrypted bundle’s path only after all four streams finish. A failure leaves no completed bundle. The outer tar contains four GPG-encrypted members. The SQL dump uses a transaction snapshot for InnoDB tables. The uploads member contains the uploads volume. The site-files member contains the configuration, user extensions and user skins mounted into the wiki. The Compose member contains the effective Compose configuration, including overrides and resolved environment values. No plaintext intermediate files are written. Allow room for the encrypted members and final bundle during staging. Avoid schema changes during the backup. To capture a common point in time across all tables and files, place the wiki in read-only mode, pause the worker, and stop uploads and configuration changes for the duration.

Copy the completed bundle to your chosen protected storage. The command neither schedules backups nor sends them to another system. Regularly test recovery using a separate Compose project and separate volumes. In a protected restore directory, inspect the Compose and site-files members first. Use the saved Compose model to reconstruct the restore deployment. Give it fresh volume and network names, and change any absolute bind paths to the restored layout. Check those paths and names before starting the restore project. Restore the saved settings and bind mounts, then stream the SQL and uploads into fresh pilot volumes using the matching MariaDB credentials and the original wiki versions. For example, with the recipient’s private key available, restore the database through the new project’s database client. Set `RESTORE_PROJECT` to the separate restore project and `RESTORE_COMPOSE` to its effective Compose file.

```bash
set -o pipefail
tar -xOf "$BACKUP_BUNDLE" database.sql.gpg | gpg --decrypt |
  docker compose -p "$RESTORE_PROJECT" -f "$RESTORE_COMPOSE" exec -T db sh -ec '
    export MYSQL_PWD="${MARIADB_PASSWORD:?}"
    exec mariadb --user="${MARIADB_USER:?}" -- "${MARIADB_DATABASE:?}"
  '
```

Use fresh restore volumes so you can discard a partial restore after any error. Treat restored settings files as secrets.
