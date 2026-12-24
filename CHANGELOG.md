[0.4.4]

- Upstream Laminar 0.3.5 to 0.3.6.
- **Database migrations run on the first start after updating, and some are not reversible.** Two in PostgreSQL
  (0140, 0141) and five in ClickHouse (90 to 94). Take a Cloudron backup before updating; to restore it, follow the note in the post-install instructions, because the
  restore does not finish by itself. 0141 clears the single
  sign-on access, refresh and ID tokens that earlier versions stored. ClickHouse 93 deletes the upper levels of the
  signal event clusters and flattens what is left; 94 adds indexes to the span tables and builds them over existing
  data, which takes time and disk space on a large install.
- Fixed in the package: four ClickHouse functions that upstream keeps outside its database were not part of the backup. An app that
  had been restored from a backup, or cloned, had lost them without a message, and with this version its SQL API would have failed.
  They are now put back at every start.
- Base image cloudron/base 6.0.3.
- Default change: new conversation content is stored in a new ClickHouse table (`trajectory_content`), which earlier
  versions do not read, so going back to an older package without restoring the backup would leave that content
  unreadable.
- **Security:** Node.js 26.15.1 fixes a critical memory corruption in JSON parsing (CVE-2026-143945).
- Security, as fixed upstream: bearer authentication now requires a signed session token, so a token copied from the
  database is no longer enough (#2868); requests to a configured data plane address may no longer reach private,
  loopback or metadata addresses (#2911); SQL API literals are escaped (#2843); spreadsheet formulas in CSV exports are
  neutralised (#2855); render templates run in an isolated frame (#2848, #2856).

[0.4.3]

- The web frontend's Node.js moves from 26.13.1 to 26.15.0 (the Node.js security release of 7 December 2026). It is taken from the official `node:26.15.0-alpine` image, together with its musl loader and C++ runtime, because upstream's frontend image still carries 26.13.1 and Node publishes no signed musl tarball. The build now also checks that the frontend's one native addon, `sharp`, loads under the new Node.
- Base image cloudron/base 6.0.2 (Ubuntu security updates).
- Laminar itself is unchanged at 0.3.5. No migrations; data is untouched.

[0.4.2]

- Upstream Laminar 0.3.4 to 0.3.5. Laminar's release notes list no security advisory for this range. Access-related fixes as written there: shared trace and shared evaluation reads are scoped to their project (PR #2725); the project environment's ingest key is dropped and all `lmnr-internal-` keys are hidden (PR #2711); an MCP fix for tool annotations and echoed `secrets.headers` (PR #2777).
- Package fix for the query views behind the signal, evaluation and dataset pages. Laminar 0.3.5 removes the three name dictionaries those views read when its optional "SQL access to Postgres entities" is not configured, as in this package, and every read of them then fails. The package now supplies empty dictionaries of its own, so the five views answer again. Signal, evaluation and dataset names inside those views are empty. In 0.4.1 a read that asked these views for such a name already failed once there were rows.
- **Database migrations run on the first start after updating, and some are not reversible.** Eleven in PostgreSQL (0129 to 0139) and six in ClickHouse (84 to 89). Take a Cloudron backup before updating. To restore a backup from before this version, follow the note in the post-install instructions: the restore does not finish by itself. In PostgreSQL the ingest keys that belonged to project environments are deleted and their columns removed (0129), live agent sandbox records are copied to new tables and the old two tables are dropped, so expired records are not kept (0133), and an unused setting is removed from signals (0132); the rest add tables and columns. In ClickHouse, an index is built on the existing signal events (84), two tables are added (85, 88), and several query views are recreated.
- Behaviour changes: expired API keys are no longer deleted automatically (PR #2714). New spans of the non-LLM kinds with an input or output above 100 KiB keep a preview in the spans table and the full value in a new table (PR #2799), which an older version does not read. The prompt and response that AI SDK v5 and v6 wrapper spans repeat from their model-call span are no longer stored a second time (PR #2804). MCP clients can sign in with OAuth when `MCP_RESOURCE_URL` is set; this package does not set it, so that stays off.

[0.4.1]

- Upstream Laminar 0.3.2 to 0.3.4 (includes 0.3.3). Laminar names no security advisory for this range (its GitHub release notes list none). Routine dependency updates only: "bump vulnerable deps; bump action versions" (PR #2693), the app-server's TLS crypto moves to aws-lc-rs (PR #2697), and the Next.js frontend moves to 16.4.3 (PR #2632). New features include several dashboards per project, Okta SSO with SCIM, an audit log, agent versioning rebuilt on agent prompts (off by default), a light theme, and hosted evals (needs an operator-supplied Daytona key, so inactive here).
- The Rust toolchain used to build the server is 1.98, as upstream's.
- **Database migrations run on the first start after updating, and some are not reversible.** Fourteen in PostgreSQL (0115 to 0128) and twelve in ClickHouse (72 to 83). Take a Cloudron backup before updating. In PostgreSQL the agent-versioning tables created by 0.3.x are dropped and rebuilt (0116, 0119; the feature was off by default), the legacy browser-agent and chat tables are dropped after their rows are copied (0123), and rows of signals, triggers and jobs whose project no longer exists are deleted (0117). In ClickHouse, `signal_events` moves to a new table type: the old one is renamed `old_signal_events`, its history is copied over in the background after the frontend starts, and the old table is then renamed `old_signal_events_copied` and kept until dropped by hand, so ClickHouse storage and backups carry a second copy of the signal events until then.
- On the first start Laminar copies signal-event history into its new table. Events whose signal no longer exists are
  not copied and stay in `old_signal_events_copied`, which upstream never removes, so it is carried in every backup. Once
  you have checked the new signal pages, you can drop it from the ClickHouse console (`DROP TABLE old_signal_events_copied`).
- Restoring a backup from before this update needs the restore recipe in the post-install notes: a plain restore leaves
  ClickHouse at the newer schema and the older version refuses to start.
- The optional "SQL access to Postgres entities" feature that upstream adds (the `CLICKHOUSE_POSTGRES_*` settings) is not configured by this package and stays off.
- Usage telemetry is unchanged for this package: still switched off (`LAMINAR_TELEMETRY_DISABLED=true`). Upstream's heartbeat now also reports licence status, trial dates and up to 20 user email domains, which is why this matters.

[0.4.0]

- Upstream Laminar 0.2.5 to 0.3.2. Dependency security bumps: the web frontend (Next.js 16.3.3 to 16.3.8, sharp 0.35.5, postcss, source-map-js, the ClickHouse client) and several server crates (rmcp, lapin, resend-rs, fancy-regex). Laminar names no security advisory for this range (its GitHub repository lists none), so these are routine dependency updates rather than a response to a published vulnerability.
- The search engine (Quickwit) moves from 0.8.2 to 0.9.1. **This is a one-way change.** The first start after updating migrates the search data directory in place, and it can never be opened by Quickwit 0.8 again. Take a Cloudron backup before updating. Existing indexed spans are kept. Traces are not affected: they live in ClickHouse.
- **Restoring a backup in place now moves the search index aside.** Because Quickwit cannot read a directory a different version has migrated, an in-place restore moves the live search directory to `/var/lib/quickwit/quarantine-<time>` (kept 30 days, never deleted) and Quickwit starts empty. **Spans indexed before the restore are no longer searchable.** Laminar cannot rebuild the search index from ClickHouse, so that history is lost for search; the traces themselves are intact in ClickHouse and visible in the app. Restoring into a new app (clone) is unchanged: the backup's search snapshot is loaded. Rolling an install back to package 0.3.0 over a migrated search directory is not supported: Quickwit 0.8 will not start on it.
- Quickwit's "commit on every ingest batch" mode (new in Laminar 0.3.0, on by default) is switched off, with a 30 second commit timeout: spans become searchable within about 30 seconds, and the search directory and the backup copy of it stay small in file count.
- The step that created the search index definitions in the image is no longer needed: Laminar's own image now ships them (a build check enforces it). The Rust toolchain used to build the server is 1.96, as upstream's.
- On first start the frontend also applies Laminar's new database migrations (six in ClickHouse, four in PostgreSQL), all additive.
- The backup timing log now also records the number of files in the search snapshot.
- Documentation: the post-install notes describe the migration and the restore behaviour, and the manual ClickHouse recipe now runs the restore script with `--clickhouse-only`.

[0.3.0]

- Base image cloudron/base 5.0.0 to 6.0.1 (Ubuntu 26.04): the operating system moves to Ubuntu 26.04, with current security updates including the removal of the compromised eMudhra emSign ECC Root CA - G3 from the trusted certificates. The Laminar server is rebuilt from source against the new system libraries (glibc 2.43, OpenSSL 3.5); Laminar itself is unchanged (still 0.2.5).
- Includes the 0.2.1 ClickHouse diagnostic-table tidy-up, which was never published separately.
- Fixes span search, which returned nothing in 0.2.0 and earlier: the search index (`spans_v2`) was never created, because the index definitions Laminar creates it from were missing from the image. The index is now created on the first start after updating (and is left alone on later starts); no ClickHouse data is touched. Spans received before this update are not in the search index and will not appear in search: Laminar offers no reindex or backfill for spans. They remain stored and visible in traces. Spans received after the update are searchable.
- Documentation: the post-install notes now give the exact steps for restoring a backup in place, including the manual ClickHouse step and the fact that search data (Quickwit) is not rolled back.

[0.2.1]

- ClickHouse now also switches off seven more of its internal diagnostic tables, so the package's list
  matches the configuration Laminar itself adopted upstream (following our report). These tables were
  already empty on this package, so this is tidying rather than a fix; nothing to do after updating.
- No change to Laminar (still 0.2.5), sign-in, ingest or backups.

[0.2.0]

- Upstream Laminar 0.2.3 to 0.2.5.
- Workspace LLM profiles for self-hosted signal runs: configure LLM provider credentials in the UI and assign them to signals.
- Signal versioning: new `version` column on signals and playgrounds, with a dedicated history table.
- Project API Signal CRUD operations added.
- CLI auth onboarding improvements (Approve as last step).
- Clusters visualisation feature in the Runs tab.
- Group-scoped content deduplication and signal events now appear on the traces table.
- Cache and reasoning token columns added to spans.
- Custom time ranges extended to 6 months.
- Various UI polish fixes.
- No packaging changes: auth topology, workspace layout and secrets handling unchanged.

[0.1.7]

- Update laminar 0.2.1 -> 0.2.3
- Security: per-project rate limiting on the SQL and ingestion endpoints prevents unbounded data access and pipeline flooding; a fix prevents cross-project data access via a spoofed projectId in the request body
- Breaking: traces_agg column types changed from bitmasks to enum arrays; new traces_static table introduced for static trace columns; all read paths migrated to the new tables; checkpoints pipeline now gated behind CHECKPOINTS_ENABLED env var (disabled by default); field renamed from p50_ms to avg_ms
- Routine features and fixes across the release
- No packaging changes: auth topology, workspace layout and secrets handling unchanged; base and built images digest-pinned

[0.1.6]

- Upstream Laminar 0.2.0 to 0.2.1. Sign-in and sign-up screens change upstream; Cloudron single
  sign-on wiring is unchanged (same OIDC callback path), but confirm a fresh sign-in after updating.
- Project API keys can now carry an expiry and an owning user. Existing keys are unaffected — the
  new columns are nullable and default to no expiry.
- Upstream drops the superseded Postgres `labeling_queue_items` table; the labelling queue has been
  served from ClickHouse since before this release, so queue data itself is not in that table.

[0.1.5]

- Much faster backups: ClickHouse's internal diagnostic tables are no longer kept forever, so a backup now
  costs what your trace data costs. On a one-month-old install those tables had grown to 13.4 GiB and were
  being re-read every night to produce a 376 KB dump.
- Backups no longer archive a quarter-gigabyte of empty space: Quickwit's pre-allocated write-ahead log is
  copied as the sparse file it is, instead of being written out in full on every backup and restore.
- Backups now leave a per-phase timing record in `/app/data/backup-timing.log`, so a slow backup can be
  diagnosed from the backup itself.
- Upgrading an existing install? See POSTINSTALL for the one-off command that reclaims the diagnostic-table
  space already on disk; new writes stop either way.

[0.1.4]

- Hardened backups: the bundled ClickHouse and Quickwit stores now live on dedicated volumes and are captured
  by a consistent logical dump/restore, so automatic backups can't race live writes or abort mid-run.
- Right-sized memory: 4 GiB default with an internal ClickHouse cap, measured for small/personal installs.
- Trace ingestion is OTLP/HTTP only (protobuf or JSON) — simpler and a smaller attack surface than gRPC.
- Ingestion is traces-only; the endpoint requires TLS (send OTLP/HTTP over `https`, not cleartext).
- Added a pre-publish secret-scan release gate.

[0.1.0]

- Initial release: Laminar 0.2.0 (open-source LITE profile) packaged for Cloudron.
- Next.js dashboard (Better Auth) + Rust app-server (OTLP/HTTP + REST ingestion) + bundled ClickHouse and Quickwit; PostgreSQL via the Cloudron addon.
- App-native OIDC single sign-on through the Cloudron oidc addon; passwordless local-email sign-in when SSO is off.
- Trace ingestion on a dedicated subdomain, secured by per-project API keys.
- Data-loss-critical encryption key generated once and preserved across updates and restores.
