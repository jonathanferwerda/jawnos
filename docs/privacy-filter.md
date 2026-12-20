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
| `personal` | emails, phone numbers, street addresses, SSN/SIN, IBAN, Luhn-valid cards | `[[EMAIL_1]]`, `[[PHONE_1]]`, `[[ADDRESS_1]]` (restored in the reply); SSN/card `[redacted id]` |
| `anatomy` | reproductive/excretory body parts and the everyday words for them | `[[ANATOMY_1]]` (restored in the reply) |
| `profanity` | common English swearing, slurs and masked spellings | `[expletive]` |
| `custom` | terms in the house setting's `extra_terms` | `[[CUSTOM_1]]` (restored in the reply) |

Numbered placeholders are unique per value within one call. The provider sees
only the placeholder; the reply is mapped back locally in `ai_response_text`,
`ai_response_reasoning` and the live streaming sink, so Guide and Evaluation
still answer naturally. Underscores are boundaries too, so a code identifier
such as `vagina_left` is filtered (`[redacted body part]_left` in index mode,
`[[ANATOMY_1]]_left` with a restore map in the MCP server).

Not covered automatically: person names in free text (add them as
`extra_terms`), non-English word lists (add terms with `extra_terms`), and the
embedding endpoints (which index local text as before).

## Where it runs

- **Model wire:** `ai_chat_raw` in `lib/JawnOS/Domain/Ai2.pm` filters the system
  prompt and every message before the provider payload is built. Guide, Coding,
  Evaluation and Pen all call through it. Local and peer Ollama are left alone
  by default.
- **Coding `sql` tool:** `lib/JawnOS/Manager/Part29.pm` redacts secret/PII
  columns whole and filters every cell value; the result reports how many
  values were replaced.
- **Agent read tools:** `scripts/agent_write_mcp.pl` exposes `jawnos_read`,
  `jawnos_grep`, `jawnos_where`, `jawnos_semantic` and `jawnos_run`; all output
  is filtered. `jawnos_run` is the filtered shell for audits/tests.
  One filter state per MCP process lets `jawnos_write`/`jawnos_patch` restore
  placeholders before writing, so an agent can edit a filtered file without
  ever seeing the hidden term. The Zed profile disables native `read_file`,
  `grep` and `terminal` so the MCP path is the only source read.
- **Locator and indexes:** `scripts/where.pl` buffers all output and filters it
  on exit. `CodeIndex`, `MemoryIndex`, `EvaluationIndex` and the help
  `Semantic` index tokenise/embed fixed-label filtered text and queries; their
  versions/chunker were bumped so an existing index rebuilds once.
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

## Settings

The setting lives in app `__president`, key `privacy_filter`, as JSON. It is
optional; with no row the defaults below apply (all remote providers, all
categories, personal and anatomy restored, local Ollama untouched).

```json
{
  "enabled": 1,
  "mode": "remote",
  "categories": {
    "secret": 1, "personal": 1, "profanity": 1, "anatomy": 1, "custom": 1
  },
  "restore": {
    "secret": 0, "personal": 1, "profanity": 0, "anatomy": 1, "custom": 1
  },
  "extra_terms": ["Project X"],
  "providers": {
    "alibaba": { "categories": { "anatomy": 1 } }
  }
}
```

- `mode`: `remote` (default; every provider except local/peer Ollama), `all`
  (also local models), or `off`.
- `categories`: turn any category off. `restore` chooses whether a category
  uses numbered placeholders (restorable) or a fixed readable label.
- `extra_terms`: words or phrases to hide as `[[CUSTOM_n]]`; a good place for
  names you do not want sent to a provider.
- `providers`: per-provider overrides keyed by provider id (`alibaba`,
  `alibaba_subscription`, `openai`, `ollama_cloud`, custom endpoints as
  `custom_<name>`, ...). `*` is the fallback. Custom OpenAI-compatible
  endpoints added under Configure -> Plat -> AI are remote providers, so the
  default filter applies to them and each can carry its own override.
- A single call can pass `privacy_filter => 0` or a partial config hash in its
  `opt` to disable or override it for that call.

The setting is read through `subs::setting_grabber`, so no restart is needed;
the default applies everywhere without writing a row.

## Code map

- `subs::privacy_filter_policy` - provider/local decision and merged config.
- `subs::privacy_filter_start` / `apply` / `restore` / `report` - one filter
  state per call; `apply` returns filtered text, `restore` maps numbered tokens
  back, `report` carries counts only (never hidden values).
- `subs::privacy_filter_outbound` - filters a system prompt plus messages.
- `subs::privacy_filter_stream_push` / `finish` / `reset` - streaming restore.
- `subs::privacy_filter_column_secret` - whole-column secret/PII check.
- `scripts/privacy_filter.pl` - the CLI for the outside agent.

Tests: `t/1365-privacy-filter.t`.
