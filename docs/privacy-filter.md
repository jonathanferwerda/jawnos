# Outbound privacy and censor filter

`lib/JawnOS/Domain/PrivacyFilter.pm` is the one place Guide, Coding, Evaluation,
Pen and the outside/Zed agent ask what to hide before text reaches a model
provider. It protects private data and keeps providers that moderate content
(Alibaba DashScope in particular) from refusing prompts over swearing or
anatomical words.

## What it hides

| Category | Examples | Default placeholder |
|---|---|---|
| `secret` | private key blocks, AWS/Alibaba/GitHub/OpenAI-style keys, `password=...`, `api_key=...`, bearer tokens, tickets | `[redacted credential]` (never restored) |
| `personal` | emails (including `name at example dot com` and spaced `name @ example . com`), phone numbers (including 7-digit, UK-style and extensions), street addresses (units, `221B`, PO boxes, non-English `Rue`/`Calle`/`Straße`), ZIP/postal codes, coordinates and DMS, IPv4/IPv6, private hostnames, MAC, home-directory usernames, SSN/SIN, EIN, IBAN (mod-97 checked), labelled DOB/VIN, Luhn-valid cards | `[[EMAIL_1]]`, `[[PHONE_1]]`, `[[ADDRESS_1]]` (restored in the reply); IDs/cards `[redacted id]` |
| `anatomy` | reproductive/excretory body parts and the everyday words for them | `[[ANATOMY_1]]` (restored in the reply) |
| `profanity` | common English swearing, slurs and masked spellings | `[expletive]` |
| `custom` | terms in the house setting's `extra_terms` and `known_places`, plus known person names loaded from `people` and contact tables (`known_names`, on by default; ambiguous short names match case-sensitively) | `[[CUSTOM_1]]` (restored in the reply) |
| `sensitive` | built-in health, financial, legal and relationship terms, plus the house setting's `sensitive_terms` | `[[SENSITIVE_1]]` (restored in the reply) |

Numbered placeholders are unique per value within one call. In a scoped agent
thread (see below) a value gets a stable HMAC token such as `[[EMAIL_3FA9C1D2]]`
that is the same across calls, processes and inherited subagents. The provider sees
only the placeholder; the reply is mapped back locally in `ai_response_text`,
`ai_response_reasoning` and the live streaming sink, so Guide and Evaluation
still answer naturally. Underscores are boundaries too, so a code identifier
such as `vagina_left` is filtered (`[redacted body part]_left` in index mode,
`[[ANATOMY_1]]_left` with a restore map in the MCP server). Known person names and
custom `extra_terms` do not match inside a path or a code identifier
(`jawn-web`, `/home/jawn`, `table_name`, `.worktrees/jawn-web-css-text`), so
tool output still names a path a tool can resolve, while a standalone mention
in prose (`ask Jawn.`) is still hidden. A home-directory path
(`/home/<user>`, `/Users/<user>`) is hidden whenever it follows a non-alphanumeric
boundary, so a `/home/` component inside a longer or temporary path is hidden too;
fake-home fixtures should use a directory name without a `home` component (for
example `$tmp/devhome`).

Envelope-style and JSON secret labels (`OPENAI_API_KEY=`, `"password": "..."`),
whole `Authorization: Bearer` / `Basic` headers and URI userinfo
(`postgres://user:pass@host`) are hidden too.

A token or fixed label produced by one category (or already present in the
input) is held as a control-character sentinel while the remaining categories
run and swapped back at the end, so a later term such as a custom name `phone`
cannot rewrite `3145344` or `[redacted email]`.

Not covered automatically: non-English word lists (add terms with `extra_terms`),
image/vision content (the text prompt is filtered and image metadata is stripped
for remote calls, but the pixels themselves are not redacted; `media.image: 0`
drops images), and raw speech audio. Audio, video, files and documents media are
dropped for remote calls unless the matching `media` flag is on; cloud and peer
transcription are refused while `media.audio` is off. Local whisper is unaffected.
The local semantic indexes keep raw text and vectors; the embedding wire
(`ai_embedding_texts`) filters document and query text only for a remote or peer
embedding endpoint, so a local Ollama embedding call is untouched.

## Where it runs

- **Model wire:** `ai_chat_raw` in `lib/JawnOS/Domain/Ai2.pm` filters the system
  prompt and every message (scalar or array text parts) before the provider
  payload is built. Guide, Coding, Evaluation and Pen all call through it. Local
  Ollama is left alone by default; a peer machine's Ollama is filtered like any
  other remote provider.
- **Direct media and speech endpoints:** `Evaluation.pm` filters the text prompt
  for image generation, image editing, video generation (including Veo), and
  text-to-speech, and `ai_image_edit` strips the uploaded picture's metadata
  before the remote request; `ai_embedding_texts` filters every embedding batch
  for a remote endpoint; `ai_transcribe_cloud_result` refuses raw cloud speech
  unless `media.audio` is explicitly allowed.
- **Coding `sql` tool:** `lib/JawnOS/Manager/Part29.pm` redacts secret/PII
  columns whole and filters every cell value and column header; the result
  reports how many values were replaced.
- **Coding web tools:** `web_search` and `web_fetch` refuse a query or URL that
  the privacy filter would hide, before any external request is made.
- **Agent read tools:** `scripts/agent_write_mcp.pl` exposes `jawnos_read`,
  `jawnos_media`, `jawnos_grep`, `jawnos_where`, `jawnos_semantic`, `jawnos_tests`, `jawnos_time` and
  `jawnos_run`; all output is filtered. `jawnos_media` inspects images, audio, video, documents,
  archives and other binary files: its metadata, OCR, Vision description, transcript and extracted
  document text all go through the privacy filter, and images come back as a downscaled WebP with
  metadata stripped (the house-side Vision and speech bridge output is filtered again on return). `jawnos_tests` lists or runs scoped tests and `jawnos_run` is the filtered
  shell for ad-hoc audits/commands. Claim-board and persistent job-board output (`jawnos_claim`, `jawnos_claims`, `jawnos_jobs`) and
  the unread claim message text appended to a tool result are filtered in the
  recipient's scope; the Coding agent appends the same note to its observation and the wire
  filter covers it with the rest of the prompt.
  One filter state per MCP process lets `jawnos_write`/`jawnos_patch`/`jawnos_cat` restore
  placeholders before writing, so an agent can edit a filtered file without
  ever seeing the hidden term. Restored write paths are canonicalized to a
  checkout-relative form before the subagent allowed-path and protected-root
  guard runs, so an absolute checkout path matches the same deny and allow
  rules as a relative one: protected roots such as `.git/`, `.secrets/`,
  `VERSION`, `database/` and `desktop/mkosi/` stay refused in any path form,
  including whole-checkout (`.`) write scope, while `.worktrees/<task>/`
  source paths remain editable. The Zed profile disables native `read_file`,
  `grep` and `terminal` so the MCP path is the only source read.
- **Locator and indexes:** `scripts/where.pl` buffers all output and filters it
  on exit. Locator row metadata — the tab row's kind/identifier columns, a path
  with its line number (`help::<topic>\tperl/help/topics_apps.pl:106`) and the
  indented `app:`, `category:`, `end:`, `bytes:` and `template:` rows — is
  shielded from the filter and restored verbatim, so a help topic id, app name
  or symbol that sits on a word list still resolves; bodies, context lines,
  mentions, outline symbol names and all prose stay filtered. The local semantic indexes (help `Semantic`, `MemoryIndex`,
  `EvaluationIndex` and `CodeIndex`) keep raw local text, tokens, hashes and
  vectors with no index-side filter; their versions were bumped once so an
  index built with the old filtered text rebuilds raw. Document and query text
  still pass through the wire filter in `ai_embedding_texts` when the endpoint
  is remote or a peer (local Ollama stays raw), and the MCP read tools filter
  rows on output.
- **Outside/Zed tool:** `scripts/privacy_filter.pl` filters text or runs one
  read-only SELECT and prints filtered rows. Pipe database output through it
  before handing it to a provider:

  ```sh
  perl scripts/privacy_filter.pl --file note.txt
  perl scripts/privacy_filter.pl --provider alibaba --report --file note.txt
  perl scripts/privacy_filter.pl --sql "select title, data from appointments limit 5"
  perl scripts/privacy_filter.pl --sql "..." --db /tmp/scratch.db --json
  perl scripts/privacy_filter.pl --file note.txt --restore   # local inspection only
  ```

  The CLI sets `--restore` off by default, so its output is safe to send
  upstream. `--sql` rejects anything but one `SELECT`/`WITH ... SELECT`, opens
  the database read-only, caps rows and redacts secret columns.

## Scoped vault (agent threads)

An agent thread can name its own **privacy scope** — a unique identifier used
only by that thread — so placeholders survive across calls, tool chains and
subagent handoffs without ever leaking a raw value to the provider.

- **Where the scope comes from.** The MCP server has `jawnos_privacy_scope`
  (pass the thread's unique id, or omit it and the server mints one); every MCP
  tool accepts an optional `scope` argument and defaults to the active scope.
  A Coding conversation derives a stable scope from its conversation name
  (`coding_privacy_scope`) and passes it to every model call, `sql`/tool call
  and subagent. A child inherits the parent's scope through the handoff; it
  must not start a fresh one when it needs to resolve the parent's tokens.
- **Stable tokens.** In a scoped state a restorable value becomes
  `[[PREFIX_XXXXXXXX]]` (uppercase hex, e.g. `[[EMAIL_3FA9C1D2]]`), derived by
  HMAC from the scope key and the value. The same value keeps the same token in
  any order or process; another scope gives it a different token, so a token
  from one thread can never restore to another thread's value. Unscoped calls
  keep the numbered tokens (`jane@example.com`).
- **Sealed at rest.** The token→value map is written to
  `$XDG_STATE_HOME/jawnos/privacy-vault/<hash>.sealed` (else
  `~/.local/state/jawnos/privacy-vault/`), mode 0600, as a `PV1:` blob: PBKDF2
  (10000, SHA-256) over the machine house key (`~/.house.key`) plus the scope
  id, AES-256-GCM with the scope bound into the AAD. Only the placeholder map is
  stored; secrets and fixed labels (categories with restore off, including
profanity by default) are never persisted. The MCP server turns restore on for
profanity so a code comment can be read and written back, so a scoped thread's
profanity tokens are stored like other restorable categories. It
  lives outside `~/.president`, which `./jawn` wipes at boot, and is never put
  in the database, sync or backups.
- **Temporary.** A sliding expiry (default TTL 4h, under 5h) refreshes at most
  every 30 min while the thread is active, so a conversation lasting past 12h
  stays alive while idle scopes are dropped. An expired or unreadable vault is
  dropped and replaced, old vault files past the TTL are swept, and
  `privacy_vault_purge` removes one; the status call reports entries and expiry
  without revealing values.
- **Threat model.** The scope id is a locator, not a secret — it may appear in
  the prompt and in a subagent brief. The seal key comes from the machine's
  `~/.house.key`, which never leaves the machine; a copied vault file or
  another scope cannot open it. The vault still holds plaintext in the agent
  process's memory, so it is not a boundary against code running as the same OS
  user.

## Settings

The setting lives in app `__president`, key `privacy_filter`, as JSON. It is
optional; with no row the defaults below apply (all remote providers, all
categories, personal and anatomy restored, local Ollama untouched).

```json
{
  "enabled": 1,
  "mode": "remote",
  "categories": {
    "secret": 1, "personal": 1, "profanity": 1, "anatomy": 1, "custom": 1, "sensitive": 1
  },
  "restore": {
    "secret": 0, "personal": 1, "profanity": 0, "anatomy": 1, "custom": 1, "sensitive": 1
  },
  "extra_terms": ["Project X"],
  "known_places": ["Springfield"],
  "sensitive_terms": ["private condition"],
  "known_names": 1,
  "media": { "image": 1, "audio": 0, "video": 1, "files": 1, "documents": 1 },
  "vault": { "enabled": 1, "ttl": 14400, "refresh": 1800 },
  "providers": {
    "alibaba": { "categories": { "anatomy": 1 } }
  }
}
```

- `mode`: `remote` (default; every provider except local Ollama — a peer
  machine's Ollama is filtered like a remote provider), `all` (also local
  models), or `off`. The default deliberately leaves local Ollama unfiltered so
  local models keep the raw prompt; be aware that its daemon log and any
  `OLLAMA_HOST` listener on `0.0.0.0`/LAN keep that raw prompt, and set
  `mode: all` (or Configure -> Misc -> Privacy filter -> All models, including
  local) when the machine is shared or the daemon is reachable beyond loopback.
- `categories`: turn any category off. `restore` chooses whether a category
  uses numbered placeholders (restorable) or a fixed readable label.
- `extra_terms`: words or phrases to hide as `[[CUSTOM_n]]`; a good place for
  names you do not want sent to a provider. Known person names from the house
  `people`, mailbox, pen, appointment, store and office-document contact columns
  are merged in automatically when `known_names` is on (default); set
  `known_names: 0` to turn that off. Short names that are also everyday words
  (`Will`, `May`, `Mark`) match case-sensitively. Fixture people rows (`test`,
  `testing`, `Email Tester`, `phase1-test`, ...), device/app labels
  (`desktop`, `phone`, `self`, ...) and email addresses are skipped, so test
  names and code words such as `test`/`Test::More` stay readable in tool and
  locator output.
- `known_places`: place names, house rooms and addresses to hide as `[[CUSTOM_n]]`.
- `sensitive_terms`: extra health, financial, legal or relationship terms for the
  `sensitive` category; the built-in list covers common diagnosis, medication,
  condition and related words.
- `media`: per-kind media policy for remote model calls. `image`, `video`, `files`
  and `documents` default to 1 (`media.image` also strips EXIF/text metadata from
  JPEG/PNG/WebP data, including a `data:` URL and the image parts of a content
  array, and drops the media key when 0; `files`/`documents` content parts obey
  the same flags); `audio` defaults to 0, which
  drops audio media and refuses cloud and peer speech transcription. Set
  `media.audio: 1` to allow raw audio while the filter is on.
- `vault`: the scoped agent-thread vault. `ttl` is the idle lifetime in seconds
  (clamped under 5h, default 4h); `refresh` is how often activity slides the
  expiry forward (default 1800s, at least 30s); `enabled => 0` keeps scoped
  tokens stable in memory only and never writes a file.
- `providers`: per-provider overrides keyed by provider id (`alibaba`,
  `alibaba_subscription`, `openai`, `ollama_cloud`, custom endpoints as
  `custom_<name>`, ...). `*` is the fallback. Custom OpenAI-compatible
  endpoints added under Configure -> Plat -> AI are remote providers, so the
  default filter applies to them and each can carry its own override.
- A single call can pass `privacy_filter => 0` or a partial config hash in its
  `opt` to disable or override it for that call.

The setting is read through `subs::setting_grabber`, so no restart is needed;
the default applies everywhere without writing a row. Configure -> Misc ->
Privacy filter edits the common switches and lists (`enabled`, `mode`,
`known_names`, `media.audio`, `extra_terms`, `known_places`, `sensitive_terms`)
in place and merges them into the stored JSON, keeping options that have no
control there. In pure CLI/index processes (no app boot, no `setting_grabber`)
the SQLite row read is cached for 5 seconds per database path so a policy built
for every tool/index call does not open the database each time;
`JAWNOS_PRIVACY_SETTINGS_TTL` overrides the seconds (`0` disables the cache).

## Code map

- `subs::privacy_filter_policy` - provider/local decision and merged config.
- `subs::privacy_filter_known_names` - cached person names from `people` and
  contact tables (or the `JAWNOS_PRIVACY_NAMES` test hook), merged into
  `extra_terms`; ambiguous short names are matched case-sensitively and fixture
  rows, device/app labels and email addresses are skipped by `_pf_fixture_name`
  and `_pf_name_candidate`. The house database is located from this module's
  checkout (`_pf_db_path`) when the caller's working directory is not the repo,
  so an MCP server started in `$HOME` and a subprocess started in the repo load
  the same names.
- `subs::privacy_filter_known_places` / `_pf_known_sensitive_terms` - configured
  place names and sensitive terms.
- `subs::_pf_settings_ttl` - the pure-process settings cache lifetime (5s by
  default, `JAWNOS_PRIVACY_SETTINGS_TTL`).
- `subs::_pf_iban_valid` / `_pf_iban_take` - mod-97 validated IBAN hiding.
- `subs::privacy_filter_start` / `apply` / `restore` / `report` - one filter
  state per call (or one scoped state per thread); `apply` returns filtered
  text, `restore` maps tokens back, `report` carries counts only (never hidden
  values).
- `subs::_pf_shield_token` / `_pf_shield_restore` - hold generated tokens and
  fixed labels, and tokens already in the input, as sentinels while the later
  category passes run so a later term cannot rewrite an earlier placeholder.
- `subs::privacy_filter_outbound` - filters a system prompt plus messages and
  takes the scope from `opt->{privacy_scope}`.
- `subs::privacy_filter_flush` - saves a dirty scoped vault and slides its
  expiry when the refresh interval has passed.
- `subs::privacy_vault_scope_new` / `privacy_vault_scope_valid` /
  `privacy_scope_for_thread` - scope ids; `privacy_vault_status` /
  `privacy_vault_purge` - read status without values / remove a scope's file.
- `subs::privacy_filter_stream_push` / `finish` / `reset` - streaming restore.
- `subs::privacy_filter_column_secret` - whole-column secret/PII check.
- `scripts/agent_write_mcp.pl` - the CLI for the outside agent; per-scope
  states, `jawnos_privacy_scope` and the `scope` argument on every tool. Paths,
  queries, test errors and semantic rows are filtered in `jawnos_focus`,
  `jawnos_semantic`, `jawnos_tests` and `jawnos_grep`, and the spawned
  subagent's task, working-folder path, allowed paths and observations are
  filtered before they reach the model bridge.
- `lib/JawnOS/Domain/Coding.pm` - `coding_privacy_scope`; the run, its tools
  and its subagents carry `privacy_scope`.

Tests: `t/1365-privacy-filter.t`, `t/2077-agent-write.t`,
`t/2078-privacy-index-filter.t`, `t/2083-privacy-cli.t`,
`t/2084-privacy-ai-surfaces.t`, `t/2085-privacy-sql-header.t`,
`t/2086-privacy-embed-transcribe.t` and `t/2087-privacy-settings-ui.t`.
