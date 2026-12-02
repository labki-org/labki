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

## Direct coding clients

Use a separate least-privilege wiki identity and bot password for each coding client. The credential profile is an owner-only JSON file with `origin` (canonical HTTPS wiki URL), `username` (including the bot app suffix), and `password`. Keep it outside the checkout and set `LABKI_MEMORY_CREDENTIAL_FILE` in that client's local environment. Grant read and only the intended write scope on the wiki, including any relevant bot grants.

```sh
python3 scripts/labki_memory.py read 'Memory Policy'
python3 scripts/labki_memory.py search 'recording guidance'
printf '%s\n' 'Example decision with provenance.' |
  python3 scripts/labki_memory.py write 'Pilot:Example decision' --create
printf '%s\n' 'Updated example decision and source.' |
  python3 scripts/labki_memory.py write 'Pilot:Example decision' --base-revid 42
```

Use the revision returned by the latest read. If the page has changed, read it again before submitting an update. The create command only creates new pages, and the update command requires an existing page and supplies its base revision to MediaWiki.

Keyword search is the default. On a wiki configured for VectorSearch 0.1.0, with the `vectorsearch` right and bot grant, request semantic search explicitly:

```sh
python3 scripts/labki_memory.py search 'synthetic recording guidance' --vector
```

The JSON includes `results` and `indexLag`. The lag count describes pending indexing across configured namespaces. When `isLowerBound` is true, more pages may be pending. Use `--namespace ID` to restrict hits to a configured namespace. The wiki sends semantic queries to its configured embedding provider. If VectorSearch is disabled or the provider is unreachable, the command reports the API error and exits unsuccessfully.
