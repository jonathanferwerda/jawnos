# Facts that save a search (verified 2026-11-02)

Read this when a question is about the data model, the journal, maps or chat.

**Data model.** `appointments` is the big table; satellites: `warehouse`, `mailbox`, `notes`,
`model`/`option`/`subcategory`, `continent`, `magazine`, `credentials`, `devices`. Sync: `sync_log`,
`sync_cursors`, `sync_jobs`, `sync_snapshots`, `staged_appointments`. Guide turns: `guide_turn` (one row per answer, house-wide, with verdict and outcome). Evaluation reports: `evaluation_history` (one row per successful report or migrated headline; the body and the latest `evaluation_snapshot` setting are sealed with the house key). Every synced table carries `ost`
and `server_time` or the rail skips it. Schema: `database/schema.sql`; deep notes: `docs/AGENTS-notes.md`.

**Pooled virtual filesystem (VFS).** Files and media bytes move behind jawnql's encrypted
content-addressed chunk store (`engine/crates/jawnql-chunk`) and a house-wide namespace; the design
and settled decisions live in `docs/jawnql.md` decision 25. Metadata rows are `vfs_node(path_id,
parent, name, kind, mode, owner, mtime_ms, size, content_hash, revision HLC, tombstone, local_only,
pinned_until)` and `vfs_chunk_ref(node, seq, offset, length, chunk_id)`; `content_hash` is the
plaintext SHA-256, chunk ids are `jawnql-chunk::chunk_id`. The hub owns namespace/chunk placement
(`archive_dir` machines are capacity providers); leaves keep recent (30-day window) and pinned
nodes plus an outbox and fetch deeper chunks on demand, evicting cold unpinned chunks to keep a
phone recording floor (min 10% free, 20 GiB). Conflicts are content-hash CAS with explicit
`<name> (conflict <machine> <mtime>)` copies, never silent last-write-wins. Existing per-machine
trees import by content hash through the opt-in, checkpointed migration scanner (docs/jawnql.md decision 25, design 2026-12-31 job 00001142) into `/archive/<location>/...` with local mirrors kept as caches until phase 3; `Archive.pm` transfer jobs become hub chunk puts, `File.pm::archive_file_path` a VFS resolve and `Backup.pm` a namespace listing. FUSE/passthrough projection is phase 3. Phase 3 implementation (job 00001148): `VfsClient` seam in `jawnql-chunk` (`vfs_client.rs`) with the declared `vfs_root(path_id, owner_app, collection, visibility)` access rules, `SVC_SHUNNED` refusal, exclusive materialize leases and 1 MiB range prefetch (next 4 chunks); a feature-gated (default dependency-free) Linux FUSE 3 low-level dispatcher (`vfs_fuse.rs`) with a rootless `fusermount3`/`/dev/fuse` mount check and `/local` pass-through; the photo/video app path reads/writes through the seam under `/apps/photos` (collection `media`). Service opcode/socket wiring and the real session ring remain follow-ups. Phase 3 remainder (job 00001170): `jawnql-service/src/vfs.rs` frames the VFS seam on opcode tag 17 (`VFS_OPCODE_TAG`) with identity/shun (`SVC_SHUNNED`)/access/CAS/xattr ops and tests; `scripts/jawnos-vfsd.pl --check` reports FUSE readiness; daemon Opcode registration, the live session ring/measurement and synced xattr storage remain follow-ups. Phase 3 remainder part 2 (job 00001183): `Opcode::Vfs = 17` is registered in the service enum/from_tag/ServiceHandler/Core dispatch with `Client::vfs` on the local socket and VfsService implements ServiceHandler (Core dispatch + SVC_SHUNNED pinned, 4 service vfs tests); typed transport VfsClient wrapper, real FUSE session ring/live measurement, storage-synced xattrs and Backup/IDE paths remain follow-ups. Phase 3 remainder part 3 (job 00001193): typed transport `VfsTransportClient` over the local socket (`VfsResponse::decode`, typed ops, `VfsTransportError` refusals) and the storage-synced `XattrDocument` in `jawnql-storage` (`put_xattrs_document`/`read_xattrs_document`, `VfsService` `xattrs_document`/`restore_xattrs_document`/`attach_xattr_store` keeping it durable per mutation); the real FUSE session ring/live measurement and Backup/IDE paths remain follow-ups. Backup and IDE app paths (job 00001195): `VfsClient::read_file`/`write_file` whole-file seam helpers plus the IDE app path (`/apps/ide`, `ide_put`/`ide_get`), `Domain/Backup.pm` snapshot list + mirror through the feature-gated seam (`backup_vfs_list_snapshots`, `read_file`/`write_file`, `File::Copy` fallback), `Domain/File.pm` IDE text seam (`ide_file_vfs_read`/`ide_file_vfs_write`) wired into `Manager::ide_file_open` and `/manager/ide/save` ahead of the confined Perl fallback; the real FUSE session ring/live measurement remains a follow-up.
Phase 3 FUSE session ring (job 00001194): the real Linux FUSE 3 session ring loop is in `vfs_fuse.rs` behind the default-off `fuse` feature (`FuseSession::handle_request`/`run_loop`, `FuseInodes` nodeid↔path, `InProcessRing` where `/dev/fuse` is absent, rootless `mount_rootless_session` over setuid `fusermount3` with `_FUSE_COMMFD`/`SCM_RIGHTS` and commit-on-release, `put_repeated_file` for a 4 GiB logical measurement file); `scripts/jawnos-vfsd.pl` reports `session_ring => implemented` with the mount command and `/local` bind pass-through; live laptop measurement in `docs/jawnql-scorecard.md` (per-op stat 37.8 µs, 4 GiB sequential read 15.284 s = 268.0 MiB/s, write+commit 929.7 files/s). Phase 3 closeout (job 00001183): every remainder point is verified landed on v0.1.8533 (`Opcode::Vfs = 17` + `Client::vfs`/`VfsTransportClient`, the FUSE session ring with the live laptop measurement, the storage-synced `XattrDocument`, and the Backup/IDE app paths) with default `cargo test -p jawnql-chunk` 41 passed and `--features fuse` 45 passed; jobs 00001183/00001170 are completed. Phase 2 umbrella closeout (job 00001083): the phase-2 members 00000714 (cold columnar live: power_bucket, window_events), 00000716 (native retrieval), 00000723 (native jawncode) and 00001082 (pooled VFS phases 1-3) are verified done on origin/working; 00001004 Eastman Standard Time stays the sole deferred backlog member and the umbrella job 00001083 is completed.
Phase-3 prep (job 00001139): Linux FUSE 3 low-level mounter, Windows ProjFS/Cloud Files
placeholder provider and Android DocumentsProvider pipe streaming share one `VfsClient` seam over
jawnqld; materialize-on-read + commit-on-write is the fallback (POSIX-sensitive paths stay `/local`
or materialize with a lease). Only `user.jawnos.<key>` xattrs map to a synced optional `xattrs`
document on `vfs_node` (≤255-byte names / ≤64 KiB total; other namespaces ENOTSUP); hardlinks stay
refused EXDEV/ENOTSUP (a `vfs_hardlink` alias table is the reserved follow-up). Access
control (job 00001144): `vfs_node.owner`/`mode` plus a declared namespace root
`vfs_root(owner_app, collection, visibility)`; the existing private/sealed visibility rules apply
to listing/resolve/read/retrieval (hidden nodes return ENOENT to non-owners); chunk keys stay
per-device wrapped (`EnvelopeWrap`) and per-collection (keyed chunk ids); a shunned device is
refused chunk/envelope access and outbox commits (`SVC_SHUNNED`) until cleared, with the honest
local-copy limit; stable errors EACCES/ENOENT/ENOTSUP/EXDEV.

**Power log.** `power_sample` is each machine's raw 60-second reading (local-only, in `$gb::forbidden`; every row carries the `version` that recorded it), `power_bucket` is the additive synced rollup at tiers `15m`/`1h`/`6h` (also carrying the condensed WebUI latency fields), and `webui_presence` holds the local WebUI visibility intervals. `webui_latency` is the local browser-measured interaction latency log (appointment open, appointment record to the appointment header showing its new timestamp, other window open) posted by `public/js/manager/webui_latency.js` to `POST /manager/webui_latency`; its general average is shown in Process Monitor's health strip and History latency chart. Retention is raw 7 days, `15m` 30 days, `1h` 90 days, `6h` one year. `lib/JawnOS/Domain/PowerLog.pm` owns the tick (`perl/jobs.pl` slow loops), the rollup/prune pass (`scripts/power_log_retention.pl` and `scripts/db_maintenance.pl`), the history calculation behind `GET /manager/power/history`, the `webui_visibility` presence handler and the latency record/summary. Process Monitor's History view draws it and a System card press opens it; single home: `docs/power-log.md`. A phone sample's source and plan are read from the handset status, not the laptop's applied row. **Power idle saver.** `lib/JawnOS/Domain/Power.pm` keeps `cache` `power/idle` (or `JAWNOS_POWER_IDLE_FILE`) and waits `idle.minutes` (10 by default) after the screen goes off before applying Power saver; on a phone it also turns on Android Battery saver and writes the `~/.president/power_phone_saver` marker that stretches the utility scheduler and LAN loops. Waking restores the saved plan (or Android's prior battery-saver state) and clears the marker. The idle saver stays off while audio or video is playing (`media_playing` from the phone's `device.state` or an active idle inhibitor on X11) and restarts the screen-off clock when playback stops. The X11 probe is `scripts/jawnos_power.pl idle` backed by `scripts/jawnos_idle_x11.py`; on XFCE the screen timer is written to `xfce4-power-manager`'s xfconf DPMS keys.

**Rotation rows are per machine.** `__president/rotation_pending`, `rotation_progress` and
`rotation_last` are in `@house_local_settings` (`lib/JawnOS/Domain/Backup.pm`), so neither the
durable sync digest nor the merge moves them: every machine re-seals its own sealed files. Do not
put them back on a house row (`device = 'all'`). Sharing the marker let a peer hand a finished
rotation back, and each boot restarted a walk over every sealed file (2026-12-16, table: 3528
files decrypted and shredded to re-seal none). `rotation_marker_stale`, which compares an old
marker with `rotation_last`, is the second guard.

**Daily appointment rollup.** `appointments_daily` is one derived row per house-zone `day`
(YYYY-MM-DD in `clock_zone_house`, not the box's UTC day), `app` and `type`: `count` counts every
plausible appointment row that day, and `total_ms` sums `max(0, stop_timestamp - timestamp)` over
rows with both. An instant outside 2000-01-01..now+365days is ignored and reported as `skipped` (the
window includes next month's plan; the log carries a few audit rows years ahead and a couple of
negatives); an implausible stop adds 0 but keeps the row's count. It is not synced (each machine
rebuilds it). `lib/JawnOS/Domain/Rollup.pm` refreshes it: `rollup_refresh(days => 2)` after the first
full backfill (marker `__president/rollup_ready`), the jawncode tick calls that every tick, and
`scripts/rollup_refresh.pl --full|--days N|--check` is the ops entry (`--full` also clears a bogus
day an older build minted). Read it through `DataQuery` (`table => 'appointments_daily'`) for
week/day/app questions.

**Time-of-day rollup.** `appointments_timeofday` answers "what time do I usually start
dinner/lunch": one derived row per `app` and `kind` (`all`, `weekday`, `weekend`), unique on
`(app, kind)`. `avg_start_min` is the rounded local house-zone start minute (0..1439) over the
plausible **past** starts that contribute, `count` is how many, and `first_ts`/`last_ts` are the
earliest/latest raw timestamps. A future appointment is a plan, not a habit, so it never counts
here. `Rollup.pm` rebuilds it on every refresh (full or incremental), beside `appointments_daily`;
the same `__president/rollup_ready` marker gates the first pass, and `rollup_check` reports both
tables. Read it through `DataQuery` (`table => 'appointments_timeofday'`).

**Agent time context.** Almost all stored dates are Unix epoch milliseconds, an absolute UTC instant. The house wall-clock zone is `clock_zone_house()` from `misc/clock_timezone` (default `America/New_York`; the `local` choice resolves to the house default, not the server or LLM host). Prompt builders give agents the current line through `clock_agent_time_line()` in `lib/JawnOS/Domain/Clock.pm` (exported through `lib/JawnOS/Domain/Loader.pm`; Guide/Evaluation prompts use the same `clock_zone_text()` + zone sentence): current house time, IANA zone, epoch instant, and the rule to render stored stamps in that zone rather than the model host or browser. The shared line is wired into the spoken Guide voice (`lib/JawnOS/Domain/Ai.pm`), the typed Guide prompt (`lib/JawnOS/Controller/manager_help.pm`), the Coding volatile tail (`coding_time_line()` in `lib/JawnOS/Domain/Coding.pm`), error-watch coding proposals (`lib/JawnOS/Domain/Records2.pm`), and the clothesline evaluation (`lib/JawnOS/Domain/Hang.pm`); the stable Coding prefix rule is built in `lib/JawnOS/Manager/Part29.pm`. The Coding run keeps the changing current time in the volatile final user instruction, not the cacheable system prefix; `lib/JawnOS/Domain/Budget2.pm` and `lib/JawnOS/Domain/Hang.pm` adopt the zone for report gathers. MCP threads get the same line at thread start from `jawnos_privacy_scope` and on demand from `jawnos_time` (`scripts/agent_write_mcp.pl`).

**Model speed and task timing.** Every `ai_spend` row carries the provider call's wall `ms` (`ai_chat_raw` in `lib/JawnOS/Domain/Ai2.pm` times each call; `ai_spend_note` in `lib/JawnOS/Domain/Run.pm` writes it, added in `lib/JawnOS/Domain/Migrations.pm`) beside `tokens_in`/`tokens_out`, so output tokens per second is readable per provider and model. A landing ticket's `task` record keeps a task's timing background: the thread's first `jawnos_privacy_scope` call time (`original_at`), the scope's survey totals, the worktree claim snapshot (id, started, paths, pulse count) taken at enqueue, an optional `speed` block (model, provider, token counts, `model_ms`, `tokens_per_second`), and the landing times (`enqueued_at`, `land_started_at`, `landed_at`, `wait_s`, `land_s`, `wall_s` from `original_at` when known else the claim start, and `claim_wall_s`). `land_enqueue.pl --task-*` fills it, the Coding `land` verb supplies its run's model speed, and `mark_landed` in `scripts/land_coordinator.pl` finishes it before releasing the claim into the ticket, `.shots/LANDED.json` and the `landed` event of `land.jsonl`; the Zed main thread's own client model calls leave `speed` absent. See `docs/AGENTS-concurrency.md` (landing queue) and `docs/agent-write-mcp.md` (Survey budget). Read the baseline with the read-only `perl scripts/agent_timing_audit.pl [--days N] [--json]`, which joins landed ticket `task` records, `land.jsonl` events and `ai_spend.ms` into per-path-class, size and provider/model tokens-per-second distributions (default 30 days; `--days 0` for all; missing DB or code index still answers).

**Clothesline subwaves and stale starts.** The five named day parts remain the curation/forecast waves, while long same-part pauses split **subwaves** for the head reach: `clothesline_sequence_subwaves()` and `clothesline_sequence_anticipate()` in `lib/JawnOS/Domain/Appointment.pm` carry `current_subwave`; the ranker and head horizon in `lib/JawnOS/Domain/Hang.pm` preserve and apply it, and `lib/JawnOS/Domain/Loader.pm` maps the new domain sub. A start left open longer than the longest routine pause (six hours) is treated as forgotten, not running, so the tail does not hang a stale pill. Post-midnight steps before the learned day's first/wake hour stay in the Night wave instead of crossing the fixed 5am Morning boundary: `clothesline_sequence_waves()` infers the session wake hour and passes it to `clothesline_anticipatory_wave_name()`. The read-only audit forecast also reuses the in-memory 90-day predictor model passed from `scripts/clothesline_audit.pl`, so its future-day heads use the same ranker as the audited current head rather than a stale banked cache. A learned rhythm from a finished earlier routine is not absorbed into a later wave: `clothesline_anticipatory_habits()` in `lib/JawnOS/Domain/Hang.pm` leaves out a non-run-up habit more than two hours before the nearest later routine, so an evening dinner pill (the peameal bacon case) does not join the late-night head; the whole-day forecast and settings week still place it in its own routine, and an imminent run-up such as yogurt before lunch is unchanged. The user-facing rules live in the clothesline topic at `perl/help/topics_features.pl`. Wave numbering and the head read the house clock: the clothesline entry points (`clothesline_head_build`, the week and forecast walks, `clothesline_daily_hours`'s scan, the audit and `/manager/clothesline/next`) adopt `clock_zone_house()`, and `clothesline_sequence_canonical()` takes the learned wake hour (`wake_hour`, from the scan's opener or the profile's rest end) instead of the slice's first time, so a UTC host no longer flaps `current_wave`/`wave_count`. The rhythm bar is evidence-based: `clothesline_routine_scan()` collapses consecutive days into episodes (`rhythm_episodes`), takes the median episode gap as `rhythm_cadence`, scores `rhythm_regular` (gaps within 25% of a multiple of the median) and `rhythm_fresh` (last seen within twice its span), and `clothesline_anticipatory_habits()` in `lib/JawnOS/Domain/Hang.pm` admits a rhythm only at a cadence of 5-31 days with at least two episodes, regular gaps and a recent sighting; a rare burst like peameal bacon (paired dinner/leftovers days with wandering gaps) stays out of the head and the whole-day settings week.

**Clothesline occurrence head.** The live head and the settings week's learned day are read from the occurrence model (`clothesline_occurrence_model()` / `clothesline_occurrence_head()` in `lib/JawnOS/Domain/Appointment.pm`, mapped in `lib/JawnOS/Domain/Loader.pm`): one slot per (app, occurrence number in the day) over the scan's training days, each slot carrying its elapsed and house‑clock minutes, its gap‑wave, and its pooled gaps since its own last time. A candidate is the first slot not yet done today, scored by P(slot kept | previous slot kept) times a Gaussian kernel on its usual minute in whichever frame (elapsed since the day's first step, house clock, or last‑today plus pooled gap) is in reach, times a transition factor from the last step (the banked 90‑day predictor's counts when present, else the sessions'); overdue slots fade slower than future ones approach. Waves here are stretches split on the scan's learned pause, not the five named parts, which remain the curation/forecast shape above. `clothesline_head_build()` and `clothesline_anticipatory_week()` in `lib/JawnOS/Domain/Hang.pm` use it and fall back to the sequence walk when no slot was kept twice. `perl scripts/clothesline_audit.pl --replay` reports the occurrence model's next‑step top‑1/top‑3 beside the sequence head's on the same as‑of scans.

**Data catalog.** `lib/JawnOS/Domain/DataCatalog.pm` is the read-only metadata layer a data
question checks first, never rows or counts: `data_catalog_tables()`, `data_catalog_table($t)`
(columns/indexes/foreign keys from PRAGMA, cached per process), `data_catalog_search($text)`
(house words like person, money or calendar to ranked tables/columns) and
`data_catalog_column($t,$c)` (privacy `private`/`house`/`public` plus `time`/`unit` hints).

**Outbound privacy filter.** `lib/JawnOS/Domain/PrivacyFilter.pm` filters model prompts in `ai_chat_raw` (remote providers by default; local Ollama untouched, a peer Ollama filtered like remote), the direct image/video/speech prompts in `Evaluation.pm`, remote embedding batches in `Ai2.pm`, cloud and peer transcription (refused while raw audio is not allowed), the model-wire media policy (image/audio/video/files/documents dropped unless allowed; JPEG/PNG/WebP metadata stripped), the Coding `sql` tool and `scripts/privacy_filter.pl` for the outside/Zed agent. Categories: `secret`, `personal` (email/phone/address/postal/coordinates/IP/MAC/private hostname/home path/IDs/IBAN/DOB/VIN/cards), `anatomy`, `profanity`, `custom` (`extra_terms` and `known_places` plus known names from `people` and contact tables when `known_names` is on; known names and custom terms skip path and code identifiers), and `sensitive` (health/financial/legal/relationship terms plus `sensitive_terms`). Numbered placeholders (`[[EMAIL_1]]`, `[[ANATOMY_1]]`) restore locally in the reply; secrets and profanity use fixed labels. A scoped agent thread (MCP `jawnos_privacy_scope`/`scope`, Coding `coding_privacy_scope`, inherited by subagents) uses stable HMAC tokens (`[[EMAIL_3FA9C1D2]]`) backed by a sealed, temporary vault under `$XDG_STATE_HOME/jawnos/privacy-vault/` (outside `~/.president`), keyed to `~/.house.key`, with a sliding 4h idle TTL refreshed at most every 30 min. Setting: `__president/privacy_filter` JSON, edited in place from Configure -> Misc -> Privacy filter (terms, mode, known names, raw audio) without dropping its provider, media or vault options; pure CLI/index reads of that row are cached for 5s (`JAWNOS_PRIVACY_SETTINGS_TTL`). MCP paths/queries/errors, semantic rows, test paths and spawned subagent task, working folder, allowed paths and observations all pass through the filter. Full reference: `docs/privacy-filter.md`.

**Adult content (NSFW) models.** A model carries the `nsfw` cap when its name marks it uncensored (dolphin, abliterated, unfiltered, nsfw, venice), when a custom OpenAI-compatible endpoint sets `nsfw`/`adult`/`uncensored: true` in its model capabilities, or when the house's `mail/ai_model_nsfw` setting (Configure -> Plat -> AI -> NSFW models) names it (a provider:model id, bare name, or a prefix ending in *; read by `ai_model_nsfw`, marked by `ai_model_nsfw_mark`). Marker's NSFW content box in the AI fold filters the image and chat model pickers to models with that cap, and the AI route refuses a request with `nsfw=1` for a model not marked so. The names and caps come from Device2's capability guess (`ai_model_caps_by_name`) and Ai2's catalogue.

**Custom OpenAI-compatible endpoints.** Configure -> Plat -> AI -> Provider access carries a JSON list in `mail/ai_custom_endpoints` (`name`, `label`, `base_url`, `models` with `name`, `display_name`, `max_tokens`, `max_output_tokens`, `reasoning_effort`, `capabilities`), with each endpoint's key in the secret setting `custom_<name>_key`. Model capabilities include `prompt_cache_key` (sends `prompt_cache_key: jawnos:<role>:<model>`) and `caching` (sends `providerOptions.gateway.caching: auto` for gateways that add cache markers, such as Vercel AI Gateway). The payload is built in `lib/JawnOS/Domain/Ai2.pm`; the capability list also appears in `perl/help/topics_configure.pl` and `perl/help/topics_functions.pl`. `Device2` turns them into providers (`custom_<name>`, models `custom_<name>:<model>`) so the catalogue, Crew placement, privacy filter (remote by default) and every role picker see them; `ai_custom_model_spec` exposes the metadata to `Ai2` (context window, output cap, thinking, payload capabilities) and `Ai.pm`/`Evaluation.pm` (transcription and speech endpoints). The list and each endpoint key are house-wide (`ai_house_setting`): they live on the `all` device row and the peer-sync merge keeps that row on `all` instead of folding it onto the receiving machine's device class, so an endpoint added on one machine reaches every machine in the house. The `ai_custom_endpoints_house_repair` backfill in `lib/JawnOS/Domain/Accounting.pm` promotes a newer per-device value folded by an older build onto the `all` row. A balance read maps a Command Code host to its `/v1/billing/credits` API and a Vercel AI Gateway host to `/v1/credits` (AI Gateway credits plus any Token Pass remaining) in `Ai3.pm`; the Cost and Provider access help topics (`perl/help/topics_apps.pl`, `perl/help/topics_functions.pl`) name the Vercel row.

**Alibaba Token Plan subscription media models.** The `alibaba_subscription` provider (`Device2.pm`) carries the Personal plan's image, speech-synthesis and video models beside its chat models with explicit model specs: `qwen-image-3.0-pro` (image generation and editing), `qwen-image-2.0-pro`/`qwen-image-2.0` (Team Edition), `wan2.7-image`, `wan2.7-image-pro`, `qwen-audio-3.0-tts-plus`, `wan3.0-video`, `happyhorse-1.1-t2v`/`-i2v`/`-r2v` and `happywan`. Their capabilities keep them out of the chat catalogue and Pen's chat picker, so they appear only in the matching Plat → AI roles and Marker's image-editing list (the edit-capable `qwen-image-3.0-pro`). `Evaluation.pm` calls the subscription's native endpoints: `/api/v1/services/aigc/multimodal-generation/generation` for image generation/editing, `/api/v1/services/aigc/video-generation/video-synthesis` plus `/api/v1/tasks/{task_id}` for video, and `/api/v1/services/audio/tts/SpeechSynthesizer` for speech. Pen uses them through its image/audio/video generation roles, Marker through image editing, and generated audio/video files can be imported into Studio's Media sheet.

**Data plan registry.** `lib/JawnOS/Domain/DataPlanRegistry.pm` holds the phrase -> typed plan
rules that `perl/help.pl` (`data_plan_question`, `money_spend_plan`) consults before its hard-coded
phrases. A rule is closed JSON (`pattern` of `all`/`any`/`none` plus `slots`, a `data` plan or the
read-only `money` action, a `format` and 1..5 examples), validated against `DataCatalog` and
`DataQuery::data_query_sql`, stored as `agent_tools.kind = 'plan'` and merged into the synced
`__president/data_plan_rules` setting. `data_plan_rules_active()` is the live list; a disabled,
expired or hash-drifted rule is skipped. `data_plan_rules_review()` returns the rules due within a
TTL window (the Agent Tools card shows them, the audit reports `review_soon`/`expired`). The data
executor (`action_36856`) passes `visible_app => \&Manager::help_app_visible` (private app/lockdown
rows dropped) and resolves a model's symbolic bounds (`now`, `this year`, `{ period => ... }`) with
`data_plan_resolve_bounds` before the typed engine runs. A rule-driven turn records `rule:<name>` in
`guide_turn.model`, which `scripts/data_plan_audit.pl` counts as a hit. A thumbs-down on a
model-path turn files a proposed rule (`data_plan_propose_from_turn`) when the deterministic
planner can read the question, with a 30-day review date; a person still approves it. The Guide may propose one
(`request_tool kind=plan`), a person approves then merges it. Golden set:
`scripts/data_questions_eval.pl` (fixture and `--live`); read-only audit:
`scripts/data_plan_audit.pl --days 7` (rule/example/conflict/expiry, hits/misses and recent
`guide_turn` misses). V1 is read-only: no new primitive, table, column or raw SQL.

**DataQuery's valid-tables hint** (`lib/JawnOS/Domain/DataQuery.pm` `_data_query_valid_tables`) keeps the
unknown-table refusal's bounded line useful as the schema grows: it lists the catalogue's tables up to
`$DATA_QUERY_TABLE_LIST_MAX` and leaves out FTS5 shadow tables (`*_fts_data`, `_idx`, `_content`,
`_docsize`, `_config`) and `sqlite_*` internals, so a real table (for example `dq_appointments` in the
suite fixture) is not pushed past the clip by them (job 00001416).

**Peers have two TLS listeners.** The main port keeps the public wildcard (a browser by name
must not be asked to trust a private CA); the peer listener on **main port + 6** carries a leaf from
the house CA (`scripts/house_ca.pl`), with every IP and name that machine may be dialled by in its
SAN. The peer listener runs in its own one-process `Pro Peer Server` (`purpose => 'peer'`, `single => 1`)
so signed peer traffic stays off the page WebSocket worker and the tunnel hub keeps its listener map
in one process. Enrolled machines trust `server/house-ca.pem`; `subs::peer_secure_url` rewrites a peer URL to
that listener only when the peer answers there (a five-minute TCP probe) and otherwise leaves the
old `insecure` rail, which the signed requests still authenticate. A row's `port` is always the
manager base (never the listener port, so `peer_port_for` adds +6 once); `remote_relay_routes` offers
the listener on every advertised literal (container bridges such as docker0/br-* are skipped), and a
row-stream route that fails the house CA retries once on the signed rail like the manual relay. The
repo root is the certificate
root: `server/fullchain.pem` + `privkey.pem` (public), `server/peer-fullchain.pem` +
`peer-privkey.pem` (house CA), `server/house-ca.pem` (public CA cert; the `.key` stays on the house).
**Never copy `server/privkey.pem` to another machine**: a wildcard key on every box lets any one of them
impersonate the whole domain. Give each machine its own with `scripts/tls_issue.pl --host --domain <fqdn>`
(still DNS-01, its own certbot lineage); `scripts/house_ca.pl peer --all --out DIR` stages a peer leaf per
`remote_machines` row, with its IPs, tailnet address and fqdn in the SAN.

**Notification conversation column.** `notifications.conversation` (VARCHAR(255), `database/schema.sql`, `Domain/Migrations.pm`, and a one-time `alter` guard in `notification_sender`) holds the URL-safe conversation token a personal-message notice is about (`msg-<kind>-<id>`); the row template `templates/notification.html.ep` carries it as `conversation`, and the websocket `notification` frame carries the same token, so a press opens that chat.
**Journal is a use case, not a table** — `notes` plus the Handbook, no `journal` table or template.
**Notes free-text index.** `notes_fts` is an optional external-content FTS5 table over `notes`
(`text`, `app`; `content='notes', content_rowid='rowid'`), with three triggers (`notes_fts_ai/ad/au`)
that keep it in step with insert, update and delete. `database/schema.sql` carries it for a fresh house
and `Domain::Migrations` creates it (with a one-time `notes_fts_ready` rebuild marker) for an existing
one; an engine without FTS5 has no table. `Domain::Notes` exposes `notes_fts_available()` and
`notes_fts_search($terms, $opts)` (each term quoted and joined with AND, retried with OR when AND finds
nothing; returns note `uuid`s best first, `undef` for "no index", `[]` for "no match"). The Guide's
records reader (`Domain::Query` `_records_note`) and the Help notes search (`manager_help`
`action_35025`) try it first and fall back to the `text LIKE '%word%'` scan when it is absent or answers
nothing; both keep their own app/time/visibility/tombstone (`ost`) filters. Sealed mailbox and
appointments notes are ciphertext, so they are deliberately out of scope.

**Record memory index.** `Domain::MemoryIndex` (`lib/JawnOS/Domain/MemoryIndex.pm`) is the Guide's
machine-local embedding index over `notes.text` and appointment notes, at `run/memory_index.db`.
It stores a pointer and a short excerpt, never a full second copy; a query re-reads the live row
through the normal visibility rules, so a hidden or tombstoned record cannot be named by a stale
vector. Private apps are excluded at build time and sealed notes (`:::---:::`, no whitespace) are
skipped. The default embedder is `granite-embedding:278m` (768-d, the model the house embed hub already serves for code); `mail/memory_index_model` overrides it. `scripts/memory_index.pl --build|--if-due|--report|--query` is the ops entry, and
`qa/memory-index/bench.pl` compares lexical, `all-minilm` and `granite-embedding:278m` on a
synthetic fixture. `Manager::help_search` calls it only when the exact search found nothing, and
`help_search_summary` appends a `by meaning:` line. The slow loop calls `memory_index_tick`
(`perl/jobs.pl`) on a server or computer only; `mail/memory_index_enabled` overrides that.
Design: `docs/memory-index.md`.

**Guide contract.** `Domain::GuideContract` (`lib/JawnOS/Domain/GuideContract.pm`) is the typed
Guide's small surface: `answer, ask, search, read, act, plan`. `guide_contract_normalize` turns a
contract object into the legacy action the executor already runs, so a stored action, a program
step, a binding or a learned verb keeps working; the controller normalizes the model reply before
the choice guard and the ledger row. `guide_contract_candidates` ranks the lexical scope, the
help/app-action index, the learned perceptron and (for a record-shaped question) the memory index;
the prompt shows those candidates and the app-action block, not the whole catalogue.
`__president/guide_contract = off` is the rollback; the typed Guide, associate and voice default
on, the peer rail off. Replay: `qa/guide-replay/bench.pl` (fixture and read-only ledger modes) and
`qa/guide-replay/model_bench.pl --surface voice` (voice prompt shape).
The first retirement layer, `Domain::GuideLegacy`, observes the curated legacy verbs (`say`, `find`,
`app`, `program`, `records`, ...) before normalization: `__president/guide_legacy = warn|allow|refuse`
(warn is the Guide/associate default) counts them in the machine-local
`__president/guide_legacy_counts`; `refuse` is QA-only. A contract object, a binding, a gesture and a
learned verb are never retired. Design: `docs/guide-contract.md`.

**Maps are measured images** — `public/js/manager/mapengine.js` places a scan by a `home_plate` pixel +
scale bar; `travel.js` is the picker; coordinates live in `continent`, no `maps` table.
**Chat is a set of roads** — `templates/apps/chat.html.ep` sections `sms, dial, list, tickets, rooms,
lora`; SMS/MMS via the Android app, LoRa via the T-Watch/T-Deck. **WebRTC is not a transport yet** (the
only code is `public/js/manager/jp/01_watcher_webrtc.js`); the destination is per-thread (`chat.js`).
A conversation saved from a messaging app by Accessibility's Save transcript is filed into Chat as
mailbox rows keyed by the person's app (`contact` holds the app, no phone or ticket):
`accessibility_transcript_chat_messages` (`Domain/Accessibility.pm`) parses the captured lines and
`accessibility_transcript_to_chat` (`Manager/Part18.pm`) writes them; Chat's recent list, thread load
(`Manager/Part25.pm`), Guide chat (`Domain/GuideChat.pm`) and search (`Controller/manager_misc10.pm`)
all treat that contact as a person-keyed thread, and search also offers every `people_index`
`person_apps` entry as a person result (`Domain/People.pm` `mail_message_incoming` trusts the status
of a row tagged with an `app`).

**Crest record signing moved to the hybrid (2027-01-01, job 00001356).** Crest records now carry an `alg` field: records without one (or `ed25519`) verify with the old Ed25519 rule, a new Crest key is the `CK2:` blob (Ed25519 seed + ML-DSA-65 private and SPKI public) and its records sign `sig` (Ed25519) plus `sig_mldsa` (ML-DSA-65) over the same canonical JSON with both halves required (`lib/JawnOS/Domain/Crest.pm` `crest_code_build` packs the signed hybrid record; vo

