# VectorSearch and private Labki implementation plan

2026-12-01 · Technical discovery complete. The standalone storage spike passed its first checks. Integration and deployment gates are pending.

## Baseline and decisions

- The existing Labki deployment baseline is platform image `0.4` built at `fef0eca`, MediaWiki 1.46.2, PHP 8.3.36, SMW 7.3.1, Page Forms 6.0.11, SemanticSchemas 0.1.0, and MariaDB 10.11. The platform sources list tracks SemanticSchemas' `feature/dispatcher-bakes-display-schema` branch. Capture the resolved extension commit for each image tested in staging.
- Keep the new extension in the existing `labki-org/VectorSearch` repository. Use `labki` for the reusable deployment overlay, memory design, and this cross-repository plan. Use `labki-platform` only if a shared image or platform defect needs a fix, with a separate baseline-compatible PR. Use SemanticSchemas for generic generation changes only if its existing services cannot support the narrow workflow safely. The VPS inventory and deployment identifiers belong in private operator records.
- Deploy the new private wiki on the existing VPS using a fresh MariaDB 11.8 volume and an owner-managed subdomain routed through shared Caddy. Use this wiki as the first rollout target for Labki changes. Existing public and internal wikis can then adopt portable platform and deployment improvements on MariaDB 10.11. Treat enabling VectorSearch at any existing site as a separate opt-in migration using a restored copy on 11.8, a compatibility test, an approved cutover, and a retained pre-migration snapshot.

See [VectorSearch design](https://github.com/labki-org/VectorSearch/blob/main/docs/01-labki-vector-search-design.md) and [Shared Labki memory design](02-labki-shared-llm-memory-design.md).

## Milestones and exit gates

| Milestone | Work | Exit gate |
| --- | --- | --- |
| 0. Prove feasibility | In disposable staging, pin the deployment baseline and MariaDB 11.8.10. Exercise native vectors through MediaWiki's schema updater and database layer. Measure exact and ANN search with selective filters and realistic resource limits. Verify that a representative SemanticSchemas entity contributes useful prose and fields. In parallel, test intended client transport with a synthetic page and identify the precise SemanticSchemas validation/generation entry points. | Record image digests, hook signatures, query plans, restore result, resource envelope, extraction results, and a per-client direct/MCP decision. Keyword-based setup can continue while vector storage or connector issues are resolved. |
| 1. Install and index | Create the standalone extension manifest, MariaDB migrations, small provider/storage interfaces, fake provider, then source extraction and chunking, lifecycle jobs, state reconciliation, and bounded remote embeddings. | Fresh install, rerun/update, disabled and unsupported DB behavior, changes during jobs, move/delete/restore/import/suppression, outage/retry, and missed-enqueue tests pass on stock MediaWiki. DDL and model changes require explicit operator action. |
| 2. Retrieve and operate | Implement `action=vectorsearch`, validation and permissions, bounded ranking, status/backfill/reconcile/purge/rebuild maintenance, worker and index observability, and installation docs. Start with exact cosine retrieval if it meets the pilot envelope. Enable ANN only after a measured improvement with adequate recall. | Permission and revision-visibility suite and restore/rebuild pass. Target 95% of edits searchable within 60 s, p95 search under 3 s, ≥80% relevance recall@10 on 50 labeled questions and zero unauthorized disclosure. Run equivalent negative tests with the provider down and an index backlog. |
| 3. Deploy the first instance | Build an opt-in Compose overlay using the existing extension mount and job runner. Deploy the new private wiki through shared Caddy on the VPS. Pin the wiki, worker, and database versions. Smoke-test public and private staging copies on 10.11 with VectorSearch disabled, and the new private instance on 11.8 with it enabled. | Public access and private permissions, login, edits, files according to site policy, forms, SMW queries, and workers pass on the appropriate stacks. The new instance passes anonymous-access tests, backup and restore, a bounded indexing load test, and ingress rollback. |
| 4. Demonstrate shared memory | Start with keyword/SMW retrieval and the five seed pages. Connect two named client identities using verified transports. Add vector retrieval and a small authenticated semantic-search Special page after milestone 2 passes. Test owner-assisted schema generation before allowing bounded autonomous additive changes. | Demonstrate cross-account handoff and revision attribution, conflict and revocation, browser navigation and correction, and one permission-checked additive schema change with a recovery rehearsal. Run the 2–4 week evaluation from the memory design. |
| 5. Package and promote | Publish the compatibility matrix, standalone install and operations docs, and a reusable optional seed pack. Promote proven Labki changes from the new instance to existing wikis under the rollout sequence below. | A second stock MediaWiki instance installs VectorSearch without Labki dependencies. A clean Labki install can adopt the starter pack. Record the deployed version and validation result per site. |

## Feasibility results

The standalone MariaDB 11.8.10 spike passed schema installation with a wiki table prefix, a second schema update, known-vector ranking, namespace filtering, and a vector table dump/restore. The stock MediaWiki image used PHP 8.3.37. Benchmark exact and approximate retrieval on larger corpora, repeat the checks on the Labki image with PHP 8.3.36, and rehearse a full wiki restore before closing milestone 0.

## Test coverage by layer

Require regression coverage with each behavior change. Run pure logic tests for extraction, chunking, provider validation, and conflict decisions without external services. Use MediaWiki and MariaDB integration tests for migration, committed job state, and indexing lifecycle. Exercise a few end-to-end cases for authenticated search, revision visibility, cross-account writes, and private-site access. Use synthetic content and a fake embedding provider in repeatable CI. Keep provider connectivity, resource benchmarks, and full restore rehearsals as separate milestone checks.

## Same-host acceptance and rollback

Collect a normal-hours CPU, memory, swap-in/out, and wiki latency baseline. Start the pilot on the VPS with one job worker, bounded batches, and explicit container limits. Run a small backfill before opening the pilot to regular use. Watch for sustained additional swap activity, OOM kills, or a material increase in existing wiki p95 latency. If any appears, pause the pilot backfill, lower the batch size or rate, and retest. Validate the shared Caddy configuration, reload it with the pilot route, and smoke-test the existing routes. The platform image health probe requests the HTTP Main Page, but worker containers launch the job runner in place of Apache. Give the pilot worker a worker-specific health check and verify queue progress with a known job. Measure lag and surface failures separately from process liveness.

Rollback for the isolated pilot is disabling semantic search and remote embedding calls first, then taking the pilot route and project offline if needed while preserving the wiki volumes.

## Rollout to existing Labki instances

1. Run the new instance through the milestone 3 checks and one week of normal use with stable job progress, backups, and wiki access before promoting portable Labki changes. Keep the memory evaluation running on its own schedule.
2. Rehearse the same pinned release on a restored copy of each existing site. Verify its access policy, login, edits, files, Page Forms, semantic queries, and job progress on MariaDB 10.11. Record the previous image, configuration, database backup, and uploads needed for rollback.
3. Upgrade the internal lab wiki first, verify normal use and the next scheduled backup, then upgrade the public lab wiki in a separate window. Pause promotion on a failed check. Restore the previous environment and snapshot if needed, accounting for writes accepted after cutover.
4. Enable VectorSearch on an existing site only through a separately rehearsed MariaDB 11.8 migration. Benchmark that site's corpus and confirm what content may be sent to the embedding provider before enabling background indexing.

Update this plan and the affected design file in each milestone PR. Record measured results, failed assumptions, and changed acceptance criteria with supporting links. Treat the attached design drafts as design input and preserve site-specific operational details in private records.
