# Pen room roadmap

Pen as a multi-agent chat room: the person gives a topic, calls characters by
name, and the cast talks with each other — and with the person — in one thread.
Characters are mainstays drawn from the Guide cast
(`lib/JawnOS/Domain/GuideCharacters.pm`); each keeps its own voice, model
choice, and media allowance across every room it joins.

Status key: **done** (shipped), **next** (planned, designed below), **later**
(idea, needs a decision). Update this file in the same change that ships a
phase — a roadmap that still says "planned" after the work landed is a defect.

## Phase 1 — rooms, addressing, faces

- [x] Room data rides the existing Pen conversation entry
      (`chatbot_conversations` JSON): `chatbot_topic`, `participants[]`
      (character id, optional model, optional system notes, media kinds),
      `pen_max_turns`, `pen_media_max`. A conversation with no participants is
      solo Pen, unchanged.
- [x] Speaker attribution per `pen_messages` row in the `person` column: a
      cast row carries its speaker key, the person's own row carries their
      person uuid plus the explicit `app = 'person'` marker, and the binary
      user/assistant role mapping becomes own/pinned-other/labelled-others. A
      row written before the marker still reads as the person by its uuid
      shape, so an old room transcript does not change voice.
- [x] `@Name` addressing (leading mentions, longest-name match so
      `@Mr. President` works), `@all`/`@everyone`, and a plain message in a
      room inviting every participant once. **Turn cap** (`pen_max_turns`,
      default 6) bounds model calls per message; a newer message from the
      person stops the remaining turns.
- [x] `@` autocomplete in the Pen composer: typing `@` lists `All` plus the
      room's roster, filtered as you type, chosen with click/↑/↓/Enter/Tab.
- [x] Per-character system prompt generated from the cast file via
      `the_jawn_block('pen', {character => …})` — same voice overlay the Guide
      speaks with — plus room topic, roster line, and the participant's own
      system notes. The House charter never moves.
- [x] Per-room identity (`pen_identity`): the cast knows the person only as
      "You" unless the room chooses `principal` — `anonymous` is the default
      relation line, so no name, contact details, or private records are
      asked for, guessed, or used. The roster line is identity-aware, and the
      room's `pen` surface register keeps each speaker to a brief, in-character
      voice; a solo chat uses the one-to-one `pen_solo` register instead, so no
      room wording reaches a private conversation. The sidebar control saves
      through the same field-op path as the other room settings.
- [x] Per-character model in the Pen sidebar roster (empty = room model =
      today's conversation model); room topic, turn cap and media cap sit
      beside the existing name/model/system controls.
- [x] Faces in the message pills: the character's animated rig scaled down
      (built by `mail_sender_picture` — same drawing as the full rig under
      per-pill unique ids, with a CSS bob and blink; Jawn reuses his static
      `persona/face` partial) beside their bubble, and a linked crest photo
      beside a real person's bubble in Chat, the Chat rail/recent
      list/header, and the Phone app's Known/Recent/All rows
      (`crest_contact_picture_src`, `mail_sender_picture`). Unlinked people
      keep the initial-letter avatar.
- [x] Media limits: a character may generate only its allowed kinds
      (intersection with the configured image/audio/video agents), at most one
      generation in its turn, and at most `pen_media_max` generations per
      person message (default 2, 0 = off) across the whole room round. The
      cap is per conversation and is re-read between turns with the Free run
      cap, so a sidebar edit applies to the turns still to come. The
      speaker's prose survives as its bubble; the media rides the same bubble.
      Solo Pen keeps today's one-generation behaviour.
- [x] `PASS` convention: a character with nothing new replies `PASS` and its
      placeholder bubble is removed, spending its turn but no screen.
- [x] Stop button by the Pen composer (`POST /manager/pen/stop`): stamps the
      conversation, and the round loop reads it between speakers and buys no
      further turns — a room talking among itself cannot burn tokens past
      the click. A newer message from the person stops the round the same way.
- [x] Running state in the Pen list: a conversation still taking its turns
      wears a spinner on its row. The server stamps `pen_active_<uuid>` for
      the round's length (read at render), and the client keeps the spinner
      (and the Stop button) lit from send until a few seconds' quiet after
      the last reply arrives.
- [x] Theme: the Pen (and Mailbox) shell was hardcoded pink and its bubbles
      pastel; both now use the theme's `--window`/`--panel`/`--ink` and the
      `--chat-bubble-me`/`--chat-bubble-them` tokens in either theme, and
      the room controls/table carry theme colours throughout.
- [x] Help topic for Pen updated in the same change (`perl/help/topics_mail.pl`).

## Phase 2 — conversation quality

- [x] Multiple rounds per message with a chairperson (`pen_rounds`,
      `pen_chair`; Mr. President is the default when he is in the room):
      after a round the chair's turn ends with “Invite: @Name” (the next
      round rotates from that speaker) or “Close.”. Chair turns count inside
      the same hard `pen_max_turns` budget.
- [x] Room memory that survives the recent window in multi-speaker rooms:
      Pen's recall pairing now accumulates consecutive assistant lines into
      the one answer a room line earns, a room turn's system carries the
      shared memory's earlier summary + recalled turns (RECENT stays the
      verbatim labelled window), and `pen_room_run` folds one memory note
      per message (the transcript rows remain what recall reads back).
- [x] Reactions to pictures: a participant ticked **See** is sent the room's
      latest generated images on its turn (the `images` path `pen_message`
      already had), following the house visual assistant when it has no
      model of its own; everyone else still gets the
      `[generated image: …]` text placeholder.

## Phase 3 — mainstays

- [x] Per-character long-term familiarity across rooms: a sealed
      `pen_char_memory_<character>` note (topic + first line of each turn,
      bounded) read into that character's prompt as “What you remember
      from other rooms”, and written by the room runner after its turns.
- [x] Custom Pen participants beside the cast: a participant with no
      character id — own name, model, system notes, media kinds and See —
      rendered as extra rows of the same cast table, addressed by @name,
      wearing its name (no face) on its pills.
- [x] Autonomous rooms: a room with a Schedule (12 hours / daily / weekly)
      is kicked by the `pen rooms` job tick when due and not already
      running — the topic is filed as the opening line and a round runs
      under the same turn/media/stop caps, spinner and stamps as a written
      one. A scheduled room has no session, so a principal room inherits the
      house owner's person row for that round (identity line, persona,
      mirror, person memory and the opening row's attribution); an anonymous
      scheduled room inherits nobody and stays anonymous. The round loop
      itself (`pen_room_run`) is shared by the websocket path and the tick.
      It only runs while a Pen window is on this machine's screen: the tick
      and the loop both read the live window snapshot (`pen_room_visible`),
      so hiding or minimizing Pen stops a run before its next turn, and a due
      room waits for a later tick instead of spending its cadence in the dark.

- [x] Free run (`pen_free`): with the room switch on, the loop keeps asking
      the chair after each rotation instead of stopping at the room's own
      Speaker/Rounds caps. It ends when the chair says Close., a whole
      rotation of speakers replies PASS (nothing new), the room's Free run
      cap is reached (`pen_free_turns`: 3, 6, 12, 24, 48, 96 or 128 model
      calls, with a wall-clock bound of about five minutes per twelve; the
      runner re-reads it between turns, so an edit extends or shortens the
      run in flight), or the person stops it; the Stop button and a newer
      message are read between every speaker, as in a normal round. A
      scheduled room starts a free run at its cadence rather than one bounded
      round, and every turn is still ledgered.

- [x] Fluid flow (`pen_flow`): a room may order speakers one line at a
      time instead of a block rotation (Round-robin is the default). In Fluid,
      a plain message opens with the chair's own visible turn and invite;
      after every following line the chair directs the next speaker, its
      control line is deleted, so the room reads as characters answering each
      other, and that director call counts toward the Free run cap.
      Round-robin keeps the old rotation. An explicit @Name/@all still keeps
      the speakers the person asked for. A one-off message (Free run off) uses
      the same order, bounded by Speakers per message rather than the Free run
      cap.

      A character passes when the latest line is for someone else or another
      speaker already made its point; the director is told who passed and
      slides past them (or closes when the line concerns nobody).

      The bar's Flow button toggles the two during a run; the runner re-reads
      `pen_flow` with the caps between turns, so the switch lands on the next
      speaker. A pending sense stays queued through the switch.

- [x] Room owner (`pen_owner`): a principal room may name the principal it
      speaks as, so a scheduled room need not always run as the fixed house
      owner. The picker sits beside You are (a person app or people-row uuid
      — the key `people_index` and the Health person picker share across a
      person's devices), its blank choice is the house owner, and it shows
      only while the room is principal. A save accepts a key only when it
      resolves to an active person the relation calls the principal; an
      unknown or guest key is ignored (the stored owner stays), and an
      emptied control drops the key. `pen_room_person` resolves the live
      session first, then a principal room's own owner, then the house owner;
      an anonymous room ignores the key entirely. A key stored before its
      person was revoked or removed falls back to the house owner rather than
      breaking the kick. The room bar names the person the room is addressing
      beside Principal: the live session's principal when one is present
      (`pen_room_live_person`, because the replies address that person; pen.js
      rebuilds the same label after a room/identity edit from the value the
      controller handed the page), else the resolved scheduled principal ("as
      Mara", "as Gou" for the house owner), following the same fallback — an
      inactive or unknown key shows the house owner the room actually runs as
      — and an anonymous room's bar names nobody (`pen_room_owner_label`, so
      the name is never printed where the cast knows the person only as You).
      A guest session is never named; the scheduled principal stays the bar's
      fallback.

- [x] Person continuity, the same layer the Guide has. A Pen turn carries the
      person behind it — the session's person, else the person its paired
      device belongs to — and new `pen_messages` rows store `person`, so the
      archive is attributable. The person's own row also carries the explicit
      `app = 'person'` marker, so the room transcript reads it as You by the
      marker rather than by the uuid's shape; a cast row keeps its speaker key
      and is never marked. Solo Pen with a known principal names them,
      carries the house persona block and the delivery mirror, and adds a
      bounded “what you know about <name>” block from that person's own turns
      in other conversations; cross-conversation recall reads the synced
      archive only on an explicit recall phrase or a named entity, pairs rows
      per conversation (never one thread's question with another's answer),
      and skips the current thread. A room gets the name and the person layer
      only with `pen_identity=principal`; an anonymous room gets nothing new
      and the cast's own cross-room note stays person-free. A scheduled room
      has no session, so a principal room takes its own Room owner when one is
      chosen, else the house owner's person row, for its round (the live
      session's person always wins when there is one);
      an anonymous scheduled room stays anonymous. Bounds: 40 rows
      for the always-on block, 200 for recall, six subjects and 700 characters
      for the block; no model call for memory, and no full-archive read on a
      neutral turn. Because `pen_messages` syncs, a phone and a laptop share
      one person — the archive is the source of truth, not a per-machine copy.

## The cast table

- [x] Even-spaced table (`pen_cast_table`): fixed columns In / Character /
      Model / Image / Audio / Video / See, one notes row under each, and
      header select-alls — everyone in, a room-model picker applied to
      every character, and a whole Image/Audio/Video/See column on or off.
      Every row's settings also save as a **preset** (`participant_presets`)
      whether ticked In or not — unticked rows dim — so preparing a
      character's model/media before inviting them sticks instead of
      reverting on the reload; ticking In applies the preset live.
      Saves are field ops merged server-side into the current settings
      (`pen_room_apply_ops`), never a window's whole snapshot uploaded:
      a second Pen/Mailbox window holding an older render cannot revert
      a change made in the first, saves from one window queue in order,
      and unticking every media kind stores an empty list — none at all,
      where no list means every kind. The merge holds a per-machine lock
      across its read and write, so two windows saving at the same moment
      cannot drop each other's field. Only the conversation being edited
      draws its full roster; the rest are compact picker rows, and the
      selected room's model pickers share one hidden catalogue, so a Pen
      window renders the model list once instead of once per picker. The
      window itself carries only a small shell (the roster the composer's
      @ autocomplete reads and the active stamps the spinner reads); the
      editor body is fetched from /manager/pen/sidebar when the Menu opens.
      A sidebar edit that changes only what a later reply may do (a model,
      a media kind, a character's notes, a round cap) posts to
      /manager/pen/field without re-rendering the window. An edit to what
      the room bar shows (the room name/topic/identity, a cast tick or
      custom name, the senses) rebuilds the bar and the @ roster in place
      from the sidebar, so the editor keeps its focus. Selecting or deleting
      a conversation swaps only the thread and the editor (a delete picks
      the next real conversation first), so no sidebar action replaces the
      window; a failed thread read is the one fallback to a full render.
      Pen is its own app now: its routes (window, sidebar, thread, field,
      select, delete, ask, stop) live in `Controller/manager_pen.pm`, its
      templates under `templates/pen/`, its conversation store under app
      `pen` (seeded once from the old `mail` rows, room memory included) and
      its message rows in `pen_messages` (created on an existing house's next
      start, with the old mailbox Pen rows copied and then cleared). The
      shared assistant role - model, fallback and solo notes - stays in
      `mail`, where Configure -> Plat writes it, and the message pill remains
      the shared `mail/message` partial.

## Phase 4 — read-only senses

- [x] `@Coding`, `@Semantic` and `@Code` are implicit read-only participants
      in every room. `@Coding` runs `coding_consult` (it reads the repo and
      answers; it never writes), `@Semantic` ranks the help-topic index, and
      `@Code` ranks source symbols when `coding_semantic` is on. A character
      may ask one by writing its @Name; the runner enqueues one sense read per
      reply, inside the same turn budget. The room bar names the enabled
      senses, the sidebar has a Senses block, and an unavailable sense is
      greyed out with the reason. Availability is checked per machine (a
      Coding/Help model, the help index file, the code index gate).
- [x] An unavailable sense still answers with its reason instead of falling
      back to the cast.
- [x] A sense answer carries **Send to Coding agent**, which creates a new
      IDE thread, copies the source IDE thread's model, thinking, level,
      folder and host into it, and hands the answer and room topic to the
      Coding agent's own run queue (`POST /manager/coding/heal`); the room
      never writes itself. A **Watch this run** link opens that thread in the
      IDE's agent surface (the rail shows it on every device).
      When the run finishes, its answer is filed back into the room it was
      asked from as a bubble from the Coding agent (one deterministic row per
      run, so a retried finish updates it rather than doubling), and pushed
      over the mail socket; a failed or orphaned run says why. A live frame
      for another room is not appended to the thread in front.
      The room's Coding thread source picker (`pen_coding_source`) names the
      IDE thread to copy from; Automatic follows the IDE thread last selected,
      else the newest.
- [x] Per-room `pen_consult`: when on, a character may ask an enabled,
      available sense by replying with one JSON action (`coding`/`semantic`/
      `code`); the runner appends the observation and re-asks, at most twice a
      turn, and the final answer is the speaker's bubble.

## Later — needs a decision

- Guide *write* tools stay with the Guide; a room character asking for one
  should stage through the Guide, not act itself. The read-only senses are
  Phase 4 above.
- Export/share a room transcript (mail it, file it in the Handbook).

## Constraints held throughout

- Serial turns only: each character sees the previous character's latest line.
- Every model call is ledgered (`app => pen`, as solo Pen today), so a room
  round's cost is visible in Configure → Plat.
- Solo Pen behaviour is the fallback everywhere: no participants, no change
  (a known principal adds only the identity line, the house persona and the
  person layer; an unknown or anonymous speaker is unchanged).
