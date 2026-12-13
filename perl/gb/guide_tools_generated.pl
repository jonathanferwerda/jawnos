package gb;
use strict;
use warnings;
no warnings 'once';

# GENERATED FILE - do not edit by hand. Written by
# scripts/jawncode_emit_registry.pl by compiling perl/gb/guide_tools.jawncode.
# Data only: name, desc, args and the fallback-supplied example/planned/peer
# fields. The voice group stays derived from the name. Loaded by perl/gb/03 at
# boot. Regenerate and verify with:
#   perl scripts/jawncode_emit_registry.pl --tools-module-out perl/gb/guide_tools_generated.pl
#   perl scripts/jawncode_emit_registry.pl --tools-check
our @guide_tools_generated = (
	{
		name => 'find',
		desc => 'search their records by name; returns matching apps and files, the named things in the other tables, and first, last and next (the dates of the oldest, newest and next such matches - use these to answer "when did I last/first ...")',
		example => '{"action":"find","query":"a name"}',
		args => {
			'query' => 'a name',
		},
	},
	{
		name => 'lookup',
		desc => 'read the person\'s own value for a field you are about to fill: searches the appointments log, notes and mail for the words and returns the matching rows\' own phone, email, note, subject and body text. Use it to take a value from this house (never a password or a credential), then fill the page with it',
		example => '{"action":"lookup","query":"my address"}',
		args => {
			'query' => 'a name or word',
		},
	},
	{
		name => 'open_gallery',
		desc => 'open the photo browser to one or more named things, each resolved to the app that holds it ("app":"x" scopes to one; "search":"x" filters by text)',
		example => '{"action":"open_gallery","names":["a","b"]}',
		args => {
			'app' => 'x',
			'names' => [
				'a',
				'b',
			],
			'search' => 'x',
		},
	},
	{
		name => 'open_app',
		desc => 'open one app\'s window',
		example => '{"action":"open_app","app":"gallery"}',
		args => {
			'app' => 'gallery',
		},
		peer => 1,
	},
	{
		name => 'close_app',
		desc => 'close one app\'s window',
		example => '{"action":"close_app","app":"camera"}',
		args => {
			'app' => 'camera',
		},
		peer => 1,
	},
	{
		name => 'say',
		desc => 'answer in one or two sentences, the value first, then stop; never list what you can do',
		example => '{"action":"say","text":"..."}',
		args => {
			'text' => '...',
		},
		peer => 1,
	},
	{
		name => 'ask',
		desc => 'ask the person a question, then stop',
		example => '{"action":"ask","text":"..."}',
		args => {
			'text' => '...',
		},
		peer => 1,
	},
	{
		name => 'done',
		desc => 'you have finished; say in one short sentence what you did',
		example => '{"action":"done","text":"..."}',
		args => {
			'text' => '...',
		},
		peer => 1,
	},
	{
		name => 'handoff',
		desc => 'hand a decision to a human: use it when the stakes are high (health, money, safety, the law), when you are unsure, or when the person should hear it from a person. Say briefly that you have handed it over; never guess or sign for someone',
		example => '{"action":"handoff","to":"the principal","reason":"this needs a doctor"}',
		args => {
			'reason' => 'why, in their words',
			'to' => 'the person or role to hand to',
		},
	},
	{
		name => 'program',
		desc => 'run several actions from one request, in order. Set "steps" to the ordered list of action objects, each exactly as you would reply on its own (app, play_music, create, remind, say, ...). Use it when one sentence asks for more than one thing, in the person\'s order. A program with a write is proposed once for the whole list; after the person\'s yes every step runs in order and it stops at the first step that fails. Never nest a program inside a program.',
		example => '{"action":"program","steps":[{"action":"play_music","query":"star trek voyager"},{"action":"say","text":"Enjoy."}]}',
		args => {
			'steps' => [
				{
					'action' => 'play_music',
					'query' => '...',
				},
			],
		},
	},
	{
		name => 'play_music',
		desc => 'search the music and video library for the track, artist, album, show or episode the person named, and play every match as a list of episodes or songs. Use it only for a named thing: a bare "play music", "resume" or "unpause" means the Music app\'s transport play when a track is loaded, and a bare "pause" or "stop" means the transport, using {"action":"app","app":"music","do":"transport","params":{"action":"play"}} with play, pause or stop. If nothing is loaded and nothing is named, ask what to play. A track already in the queue is jumped to; otherwise its album is queued so the next track follows. Set "shuffle" to 1 when they ask for a shuffle. Set "add" to 1 only when they say to add that track to the playlist or queue, which keeps the list already playing. Set "machine" to a machine named in their words ("the laptop") to search and play on that machine\'s own library; leave it out to play here',
		example => '{"action":"play_music","query":"friends"}',
		args => {
			'add' => 0,
			'machine' => 'the laptop',
			'query' => 'artist, track, show or episode',
			'shuffle' => 0,
		},
		peer => 1,
	},
	{
		name => 'remote',
		desc => 'send a command to one of the person\'s other machines, named in their words ("the table", "the phone"); that machine\'s own guide reads it, so it runs there',
		example => '{"action":"remote","machine":"the table","text":"play ..."}',
		args => {
			'machine' => 'the table',
			'text' => 'play The Test Band Mess',
		},
	},
	{
		name => 'show_place',
		desc => 'open the travel map and centre it on a place, deduced from the home plates of the things named for it (offline; no geocoder)',
		example => '{"action":"show_place","place":"Demo City"}',
		args => {
			'place' => 'a place name',
		},
	},
	{
		name => 'where_when',
		desc => 'say where the person was at a time, read from the recorded place fixes; give when as an absolute date (YYYY-MM-DD) or a timestamp, never a relative phrase',
		example => '{"action":"where_when","when":"2025-09-18"}',
		args => {
			'when' => 'a date or time',
		},
		peer => 1,
	},
	{
		name => 'travel',
		desc => 'answer a travel question from the recorded fixes, the home plates and the person\'s own rows. Set "mode" to where for where they were at "when" (a named moment such as "last tuesday at 3pm" or "yesterday afternoon"), drive for how far they drove in "when" (today, yesterday, this week, last week, this month), leave for when they last left the house, nearest for the nearest measured place, or distance for how far "place" is from home. Never guess a place or a distance',
		example => '{"action":"travel","mode":"distance","place":"the River Trail"}',
		args => {
			'mode' => 'where, drive, leave, nearest or distance',
			'place' => 'the River Trail',
			'when' => 'last tuesday at 3pm',
		},
	},
	{
		name => 'measure',
		desc => 'answer a measured question. "weight": the latest weight (projecting the set budget) - add "when":"last" for the last weigh-in and its date, "when":"trend" for the recent pace, "when":"low" or "high" for the all-time lightest or heaviest reading, or "when":"change" with "period" set to a span such as "6 months" for how much was gained or lost across it. "steps": the period\'s total, or with "when":"goal" the step budget against the count, with "when":"average" the per-day average across "period", or with "when":"parts" the day by part of the day. "walk" sums the distance walked over "period"; "sleep" reads last night; "today" lists what was measured today; "reading" with "reading":"a measure name" reads that measure\'s latest value',
		example => '{"action":"measure","measure":"weight","when":"last"}',
		args => {
			'measure' => 'walk, weight, steps, sleep, today or reading',
			'period' => 'day, week, month, year, or a span such as 6 months',
			'reading' => 'a measure name',
			'target' => '180',
			'when' => 'last, trend, low, high, change, average, parts, goal or last night',
		},
		peer => 1,
	},
	{
		name => 'money',
		desc => 'answer a money question from the Accounting ledger and payables. Set "mode" to available for how much cash is available now, balance for each account\'s closing balance, net worth for assets less liabilities, spend for what was spent in "period": this_year is "this year" or the current calendar year named such as "in 2026" (1 January to now); last_year is the previous calendar year ("last year", 2025); trailing_year is "in the last year", "over the past year" or "last 12 months" (the last 365 days); day, week and month are the calendar periods, and year is the legacy rolling year. Narrow with "vendor" or the "app" that carries the category. paid for what was paid out in the same period (narrow with "vendor"), runway is how long the money lasts, bills is what is owed, biggest is the largest expense in "period", and crypto is the wallets\' holdings (add "coin" for its rate). With balance, set "account" to the one account to read ("the balance of libro chequing"); leave it out for every account. It reads the same ledger and payables the Accounting app shows, and says when it has no records rather than guessing. Never use find for a money question',
		example => '{"action":"money","mode":"available"}',
		args => {
			'account' => 'libro chequing',
			'app' => 'groceries',
			'coin' => 'Bitcoin',
			'mode' => 'available, balance, net worth, spend, paid, runway, bills, biggest or crypto',
			'period' => 'this_year, last_year, trailing_year, month or year',
			'vendor' => 'a shop',
		},
	},
	{
		name => 'translate',
		desc => 'translate words or a phrase into a language the translation engine offers; give "to" as the person named it (French, 日本語, pt-BR). Use for "translate this" and "how do you say ... in ..."',
		example => '{"action":"translate","text":"Good morning","to":"French"}',
		args => {
			'text' => '...',
			'to' => 'French',
		},
	},
	{
		name => 'translate_page',
		desc => 'translate the visible interface of the current window (labels, buttons, help text) into the named language on demand, without changing the saved interface language',
		example => '{"action":"translate_page","to":"French"}',
		args => {
			'to' => 'French',
		},
	},
	{
		name => 'translate_languages',
		desc => 'list every language the translation engine offers; use when the person asks what languages you can translate',
		example => '{"action":"translate_languages"}',
		args => {},
	},
	{
		name => 'page',
		desc => 'work with the window the person attached you to or scoped you to. do is read, describe, press, click, key, fill, type, select, focus, hover or scroll; target is the key or id from the block, and key/mods send a shortcut. Carry expect to check the state changed; prefer a control on screen to telling the person where to click',
		example => '{"action":"page","do":"fill","fields":[{"field":"f1","value":"..."}]}',
		args => {
			'attr' => 'theatre_mode',
			'do' => 'fill',
			'expect' => '{"attr":"theatre_mode","equals":"on"}',
			'fields' => [
				{
					'field' => 'f1',
					'value' => '...',
				},
			],
			'key' => 'f',
			'mods' => 'shift',
			'scope' => 'window',
			'target' => 'b1',
		},
	},
	{
		name => 'app',
		desc => 'run one action the app\'s help topic lists under APP ACTIONS. Use only a listed "do" and only its parameter names, with the values in "params". A read runs at once; a write is proposed first. After a write, name a read action and the field that proves it in "expect" (for example {"do":"now_playing","field":"playing","equals":0}); a verified result means stop and reply done',
		example => '{"action":"app","app":"market","do":"add_item","params":{"text":"milk"}}',
		args => {
			'app' => 'market',
			'do' => 'add_item',
			'expect' => {
				'do' => 'now_playing',
				'equals' => 0,
				'field' => 'playing',
			},
			'params' => {
				'text' => 'milk',
			},
		},
	},
	{
		name => 'weather',
		desc => 'read the weather for a time and place: set "when" to now, tomorrow, a weekday or date in the fourteen-day forecast, or a past day or period ("March 5", "3 months ago", "last summer", "last year"); set "what" to now, precip, highlow or wind. For a comparison put "compare to last year" (or last month/week) in "when" with the period. Past dates read Open-Meteo\'s gridded archive. Use it for "what is the weather", "will it rain", "the high tomorrow", "what was the weather in March", "was it warmer last year"',
		example => '{"action":"weather","when":"last year","where":"Demo City"}',
		args => {
			'what' => 'now',
			'when' => 'now',
			'where' => 'Demo City',
		},
	},
	{
		name => 'history',
		desc => 'answer when the person last, first or next saw or visited the named person or place, how many times, or how long the last visit lasted. Set "which" to last, first, next, count or duration, and "kind" to person or visit. The name is the person or place in their words',
		example => '{"action":"history","query":"Alex Morgan","which":"last","kind":"person"}',
		args => {
			'kind' => 'person',
			'query' => 'Alex Morgan',
			'which' => 'last',
		},
	},
	{
		name => 'person',
		desc => 'answer what the house knows about a named person: set "field" to who for their relationship and saved contact at a glance, phone or email for that saved line, relationship for how the person knows them, or birthday for the saved birthday. The name is the person in their words',
		example => '{"action":"person","query":"Alex Morgan","field":"phone"}',
		args => {
			'field' => 'who',
			'query' => 'Alex Morgan',
		},
	},
	{
		name => 'place',
		desc => 'answer a place question from the recorded place fixes and the measured places (home plates): set "mode" to where for "where am I" now - the nearest measured place and the distance, day for "where did I go" with "period" today, yesterday, this week or last week, or most for "which place do I visit most". Never guess a place',
		example => '{"action":"place","mode":"day","period":"yesterday"}',
		args => {
			'mode' => 'where',
			'period' => 'today',
		},
	},
	{
		name => 'media',
		desc => 'answer a media question from the house\'s own records: set "mode" to count for how many photos or videos it holds (with "query" naming an album), next for the episode after the one playing in Music (with "query" naming the show), or drawing for the newest Marker session. It reads the remembered queue and the stored player; when the current track is unknown or not in the queue it declines rather than guessing',
		example => '{"action":"media","mode":"next","query":"the test show"}',
		args => {
			'mode' => 'count, next or drawing',
			'query' => 'the show or album',
		},
	},
	{
		name => 'note',
		desc => 'answer what the person noted about a topic, or read their newest note. Set "query" to the topic in their words; for "read my last note" set "last" to 1; set "period" to today, yesterday or this week to narrow it. It reads the person\'s own Notes rows, newest first, and never a deleted note',
		example => '{"action":"note","query":"the roof"}',
		args => {
			'last' => 1,
			'period' => 'yesterday',
			'query' => 'the roof',
		},
	},
	{
		name => 'task',
		desc => 'answer the task checklists: set "mode" to open for the tasks its Open filter shows (an expired task is not open) or due for the tasks whose own renewal falls today. Set "app" to one app when the person names it, or leave it out to read every list they can see. Never guess a task',
		example => '{"action":"task","mode":"open"}',
		args => {
			'app' => 'email test',
			'mode' => 'open',
		},
	},
	{
		name => 'inventory_query',
		desc => 'answer a question about one app\'s inventory panel (/manager/inventory/details): its records read as occurences, duration, quantity, total or a custom measure over calendar periods. Set "app" (required, in their words). Set "mode" to summary (the panel cards: records, total and average time, first and last), statistic (one window\'s reading), compare (one period against the period before it, stating the difference in the reading\'s own units: set "scope" to anchor the pair - this (the default) for this period against last, 3last for three periods ago against four - so "how many more hours this week than last week" is mode compare, scope this, length week, display duration), series or trend (the last "count" periods, count up to 30), share (how this period splits into smaller ones), profile_hour or profile_weekday (when it usually happens), running, first, last, next, span, gap, extreme (the highest or lowest reading, with "calc" high or low), movements (event types and counts), measures (the readings the app holds), budget, streak, active (distinct periods with records) or empty (periods with nothing recorded). "display" is occurences, duration, quantity, total, amount or a measure name such as steps or weight; "calc" is sum, average, high, low or count, and a measure defaults to its remembered calc. The window is "length" (minute, hour, day, week, month or year) with "scope" (this, last, next, 2last, 3last for three periods ago, average or total), or "period" (today, yesterday, three weeks ago, this week, last month, all time); "movement" narrows to one event type; "timestamp" anchors the question at a moment in epoch milliseconds. It never guesses an app, a measure or a count',
		example => '{"action":"inventory_query","app":"programming","mode":"statistic","display":"duration","period":"this week"}',
		args => {
			'app' => 'programming',
			'calc' => 'sum',
			'count' => '7',
			'display' => 'duration',
			'length' => 'week',
			'mode' => 'statistic',
			'movement' => 'stop',
			'period' => 'this week',
			'scope' => 'this',
			'timestamp' => 'a moment in epoch milliseconds',
		},
	},
	{
		name => 'warehouse_query',
		desc => 'answer a warehouse question from the shelf and money ledger the Warehouse app shows: physical stock by item, unit and place, what is running low, recent movements, purchases at a vendor, anchored account balances, shelf lives and an item\'s history. Set "mode" to on_hand (how much of "item" is on hand, optionally at "place"), levels (the shelf grouped by place, item and unit; "search" narrows by item words, "place" to one place, "under" to entries below that quantity), low (items running low and how many days they have left), days (one item\'s on-hand, total in and out, last-thirty-days draw and days left), restock (how much to buy to reach "target"), moves (recent stock, usage and money movements, "count" of them), arrivals (what came in during "period"), purchases (what "vendor" was paid in "period" and which items), accounts (anchored account balances), places (where stock is kept and how many items each place holds), expiry (items past their packaging shelf life, or with "item" that item\'s shelf life), or history (one item\'s first and last movement and its total in and out). "period" is today, yesterday, this week, last month, three weeks ago and so on. It never guesses an item, a place, a vendor or a quantity',
		example => '{"action":"warehouse_query","mode":"low"}',
		args => {
			'count' => '5',
			'item' => 'testing',
			'mode' => 'on_hand',
			'period' => 'this month',
			'place' => 'pantry',
			'search' => 'testing',
			'target' => '2000',
			'timestamp' => 'a moment in epoch milliseconds',
			'under' => '2',
			'vendor' => 'corner shop',
		},
	},
	{
		name => 'budget_query',
		desc => 'answer how one app is doing against the budgets it has set: its floor or ceiling entries (per hour, day, week, month or year, or as a fixed level) read over calendar periods, with pace, remaining, typical amounts and goals. Set "app" (required). Set "mode" to status (the reading against its target, with its status word), pace (due by now against done, and the pace projection), remaining (how much is left, or how far over), budgets (the entries themselves), scopes (the reading at its own scope and the next two larger), compare (one period against the period before it, with each status), autocalc (the typical amount banked for its scope), goal (the goal entry, where it stands and when its trend reaches it), or target (a fixed level against its target or limit). "display" is occurences, duration, total, quantity or a measure name; it defaults to the first budget entry\'s reading. The window is "length" (minute, hour, day, week, month or year) with "scope" (this, last, next, 3last, average or total), or "period" (today, yesterday, three weeks ago, this week, last month, all time); it defaults to the entry\'s own scope. It never guesses an app, a reading or a count, and a live account balance is the money tool\'s question, not this one\'s',
		example => '{"action":"budget_query","app":"programming","mode":"status","display":"duration","period":"this week"}',
		args => {
			'app' => 'programming',
			'count' => '7',
			'display' => 'duration',
			'length' => 'week',
			'mode' => 'status',
			'movement' => 'stop',
			'period' => 'this week',
			'scope' => 'this',
			'timestamp' => 'a moment in epoch milliseconds',
		},
	},
	{
		name => 'accounting_query',
		desc => 'answer an accounting question from the ledger the Accounting panel shows: account balances and available cash, statement lines, spend and income breakdowns, refunds, transfers, averages, period compares, open bills and their schedules, payments made, receivables, net worth and the trial balance. Set "mode" to balance (one account or every account, at "timestamp"), available (balance less each account\'s minimum), accounts (the accounts and their balances), statement (dated lines in "period", narrowed by "account", "vendor", "app" or "project", "count" of them), breakdown (totals grouped by "group": account, vendor, app, project, movement or item, for "movement" in "period"), income, refunds, transfers, average (a movement\'s total, count and daily rate in "period"), compare (one period against the period before it), bills (open bills with ages and buckets), schedule (recurring bills and their next dates, optionally one "vendor"), payments (payments made in "period"), biggest (the largest expense in "period"), networth (assets less open bills), trial (the trial balance at "timestamp"), or receivables (open invoices). "period" is today, yesterday, this week, last month, this year, trailing_year and so on, defaulting to this month. "movement" is expense, income, payment, refund, transfer, payable or advance. A live balance, spend total or runway question with no breakdown is the money tool\'s; recording money stays with the budget app actions, staged for confirmation. It never guesses an account, a vendor or a total',
		example => '{"action":"accounting_query","mode":"breakdown","group":"vendor","period":"this month"}',
		args => {
			'account' => 'cash',
			'app' => 'food',
			'count' => '5',
			'group' => 'vendor',
			'mode' => 'statement',
			'movement' => 'expense',
			'period' => 'this month',
			'project' => 'house',
			'timestamp' => 'a moment in epoch milliseconds',
			'vendor' => 'corner shop',
		},
	},
	{
		name => 'market_query',
		desc => 'answer a market question from the shopping list the Market panel shows: what is on the list, what is needed or wanted, what is due to buy and why, one item\'s place and last purchase, counts, kept receipts, purchase history, cart and picked flags, vendors, named lists and barcode lookups. Set "mode" to list (the list, narrowed by "search", "vendor", "list" or "kind"), needs, wants, due (rows the shelf tests say are due), item (one named item: its kind, list, vendor, cart/picked flags, quantity and price when stamped, why it is due, and when it was last bought), counts, receipts (kept receipts, optionally by "vendor" or "category"), purchases (buying history for "item" or "vendor" in "period"), cart (in-cart and picked-off items), vendors, lists, or barcode (what "code" resolves to). "period" defaults to the trailing year for purchases. Adding, removing and moving items stays with the market app actions, staged for confirmation. It never guesses an item, a vendor or a list',
		example => '{"action":"market_query","mode":"needs"}',
		args => {
			'category' => 'food',
			'code' => '1234567890123',
			'count' => '10',
			'item' => 'milk',
			'kind' => 'need',
			'list' => 'house',
			'mode' => 'list',
			'period' => 'trailing_year',
			'search' => 'milk',
			'timestamp' => 'a moment in epoch milliseconds',
			'vendor' => 'corner shop',
		},
	},
	{
		name => 'email_query',
		desc => 'answer an email question from the mailbox the Email panel shows, decrypted under the session key as the panel reads it: unread and total counts by folder, the latest letter, lists, unread mail, stars, search over subject and body, mail from a sender, one letter read whole, folder counts, threads and letters with attachments. Set "mode" to count (unread and total in "folder"), latest, list, unread, search (the words in "q"), from (the sender words in "from"), read (one letter by "uuid", by "q", or the newest in the folder), folders, starred, thread (the letters sharing a thread, by "uuid" or "thread"), or attachments. "folder" is inbox, starred, drafts, sent, outbox, archive, trash, all or a custom folder. "period" narrows by date. A sealed letter is named sealed, never guessed at. Sending, filing and deleting stay with the email app actions, staged for confirmation. It never guesses a sender, a subject or a count',
		example => '{"action":"email_query","mode":"unread","folder":"inbox"}',
		args => {
			'count' => '5',
			'folder' => 'inbox',
			'from' => 'sender',
			'mode' => 'count',
			'period' => 'this month',
			'q' => 'roof quote',
			'search' => 'roof quote',
			'thread' => 'a thread key',
			'timestamp' => 'a moment in epoch milliseconds',
			'uuid' => 'a letter uuid',
		},
	},
	{
		name => 'gallery_query',
		desc => 'answer a gallery question from the photos, videos and recordings the Gallery shows: tiles newest first by album (the appointment app), kind, search words in album, path or stored OCR text, and calendar period; album counts with covers by count only, the latest tile, recordings with their total length, and the unclaimed camera pool. Set "mode" to list, latest (newest matching), albums, count (by kind, optionally one "album"), item (the newest matching tile in full), recordings, or unclaimed. "kind" is photo, video or audio (list and latest default to photos and videos). There is no caption in the house data. Opening the Gallery stays the open_gallery tool\'s and capture the camera actions\'. It never guesses an album name or a count',
		example => '{"action":"gallery_query","mode":"latest","kind":"photo"}',
		args => {
			'album' => 'testing',
			'count' => '10',
			'kind' => 'photo',
			'mode' => 'list',
			'period' => 'this month',
			'search' => 'sunset',
			'timestamp' => 'a moment in epoch milliseconds',
		},
	},
	{
		name => 'news_query',
		desc => 'answer a news question from the magazine: published articles in their window (publish status, in date and not expired, the homepage\'s own rule), by category, searched by their words over title, teaser and cleaned body text, expiring soon, and the drafts and reviews waiting in the Editor. Set "mode" to latest, list (optionally one "category"), search (the words in "q"), categories, article (one article by "uuid" or "q", with its cleaned text excerpt; an unpublished one is named by its status), counts (published, drafts, reviews, recanted and expiring within a week), expiring (published articles expiring by "period", default within a week), drafts, or review. Writing an article stays the Editor\'s own. It never guesses a headline, a category or a date',
		example => '{"action":"news_query","mode":"latest"}',
		args => {
			'category' => 'promo',
			'count' => '5',
			'mode' => 'latest',
			'period' => 'this month',
			'q' => 'roof',
			'search' => 'roof',
			'timestamp' => 'a moment in epoch milliseconds',
			'uuid' => 'an article uuid',
		},
	},
	{
		name => 'store_query',
		desc => 'answer a store question from the Store read the way the panels show it: the open register orders and their totals, catalogue items and prices, what the till sold in a period and its breakdowns by item, customer or payment, who is on shift and what the drawer should hold, customers and their documents, quotes, catalogue categories, the floor plan and its taken seats, and the store printers. Set ',
		example => '{"action":"store_query","mode":"sales","period":"today"}',
		args => {
			'category' => 'product',
			'count' => '10',
			'customer' => 'testing',
			'cx' => 'a customer uuid',
			'group' => 'item',
			'item' => 'testing',
			'mode' => 'open',
			'order' => 'the open order label, customer or seat',
			'period' => 'today',
			'q' => 'testing',
			'search' => 'testing',
			'timestamp' => 'a moment in epoch milliseconds',
			'type' => 'product',
			'uuid' => 'a quote uuid',
		},
	},
	{
		name => 'agenda',
		desc => 'answer what is on the person\'s calendar: set "period" to today, tomorrow or this week to list that period\'s appointments, or set "which" to next for their next appointment. It reads only the appointments they can see, grouped by day; never guess an appointment',
		example => '{"action":"agenda","period":"today"}',
		args => {
			'period' => 'today',
			'which' => 'next',
		},
	},
	{
		name => 'recall',
		desc => 'answer an analytics question from the person\'s own appointments and people: set "mode" to doing for what they were doing at "when" (a clock time on a day, like "3pm yesterday"), longest for the longest time spent on "app", time for the total time the app\'s sessions spent inside "period" (set "period" to today, yesterday, this week, last week, this month, last month or all time, and name two apps joined by "and" to sum both, as in "how much time at home and in Riverside in total"; examples: "how much programming have I done this week", "how much time have I spent drinking water this week", "how much time have I been programming this week", "how many hours have I spent vaping this week"), pace for the rate the app is heading for by the end of a period still running (set "app", and "period" to today, this week, this month or all time; examples: "how much programming am I on pace to do this week", "what is my drinking pace this month"), friends for who their relationship setting calls a friend, people for who they saw in "period", unseen for who they have not seen in a span (set "period" to "a month", "two weeks" or "a year"), last_talk for when they last called or texted "person", or most_time for who they spent the most time with in "period". It never guesses a person or a period',
		example => '{"action":"recall","mode":"time","app":"programming","period":"this week"}',
		args => {
			'app' => 'programming or home and riverside',
			'mode' => 'doing, longest, time, pace, friends, people, unseen, last_talk or most_time',
			'period' => 'this week, or all time',
			'person' => 'Casey',
			'when' => '3pm yesterday',
		},
	},
	{
		name => 'records',
		desc => 'read the house\'s own rows as a structured answer. Set "kind" to appointment for the appointment log, note for the Notes rows, person for a named person\'s records (resolve the name from "person"), place for the recorded place fixes, measure for the measurement readings, or evaluation for the Evaluation\'s own answer (always labelled a prediction, never a recorded fact). "app", "person" and "place" name what to read; "from" and "to" bound it, and are Unix epoch milliseconds (a thirteen-digit figure; a ten-digit Unix-second figure is read as such too); "text" matches a note or a measure name; "aggregate" is sum_duration (the time spent), count or list; "sort" and "limit" bound the list. For how much time one app — or two named together — took in a period, use recall with mode time instead of summing this log yourself. It never guesses an app, a person or a place',
		example => '{"action":"records","kind":"appointment","app":"programming","aggregate":"sum_duration","from":"1743465600000","to":"1744070400000"}',
		args => {
			'aggregate' => 'sum_duration, count or list',
			'app' => 'programming',
			'from' => 'a start time in milliseconds',
			'kind' => 'appointment, note, person, place, measure or evaluation',
			'limit' => '20',
			'person' => 'Casey',
			'place' => 'the park',
			'sort' => 'newest, oldest or longest',
			'text' => 'a word to match',
			'to' => 'an end time in milliseconds',
		},
	},
	{
		name => 'brief',
		desc => 'put together a short briefing of anything going on with the person: the current place, today\'s appointments and the next one, the open tasks, the newest notes, the latest measures and the Evaluation headline (labelled a prediction). Use it when they ask "anything going on with me" or open the Guide with no particular question; it is a bounded read, not a full history',
		example => '{"action":"brief"}',
		args => {},
	},
	{
		name => 'generate',
		desc => 'make an image, a sound or a video for the person through the matching agent (set "kind" to image, audio or video, and write "prompt" as a full, self-contained description). Set "app" to the appointment it belongs to when you know it; leave "app" out and the media waits in the Camera pool to be filed',
		example => '{"action":"generate","kind":"image","prompt":"a red barn at dawn","app":"kitchen renovation"}',
		args => {
			'app' => 'the appointment it is for',
			'kind' => 'image',
			'prompt' => 'a full description',
		},
	},
	{
		name => 'create',
		desc => 'propose a new appointment; it is staged for the person to promote, never written straight in. Set "type" to "start", "record" or "command" for something the alarm will fire at that time (a future start begins the activity; record starts a recording; command runs the app\'s configured command), or leave it "stop" for a plain one-off log entry. Set "duration" to how long it lasts ("20 minutes", "1h") only when they say - give a plain positive length; time is an accrual, so the tree stores it as a negative offset itself',
		example => '{"action":"create","app":"meditate","title":"evening sit","when":"in 3 hours","type":"start","duration":"20 minutes"}',
		args => {
			'app' => 'lunch',
			'duration' => '20 minutes',
			'title' => 'lunch with Mom',
			'type' => 'start',
			'when' => 'in 3 hours',
		},
	},
	{
		name => 'remind',
		desc => 'make a reminder: it sets a Clock notification at "when" (silent when "silent" is 1). When the person\'s words name an activity or app (dinner, garbage), set "app" to that app and it will start when the notification fires. Leave "machines" out for this machine; set it to "all" (or "every") for every machine, or name the machines in the person\'s words ("the phone", "the table"), and the notification will ring there. Use "kind": "appointment" to stage a start appointment and set a Clock alarm instead. Use it for "remind me in 20 minutes" or "remind me tomorrow at 9am"',
		example => '{"action":"remind","text":"take out the trash","when":"tomorrow at nine","app":"garbage"}',
		args => {
			'app' => 'garbage',
			'chime' => 1,
			'kind' => 'notification',
			'machines' => 'all',
			'silent' => 1,
			'speak' => 1,
			'text' => 'call Alex',
			'until' => 'for the next 2 months',
			'when' => 'tomorrow at nine',
		},
	},
	{
		name => 'schedule',
		desc => 'finish a schedule that could not be read yet: pass the token from the question and the person\'s clarified words. It writes the repeat appointments or bills and says how many. Use it after asking what was unclear; the token names the appointment or bill already waiting.',
		example => '{"action":"schedule","token":"abc123","text":"every third Saturday of the month for a year"}',
		args => {
			'text' => 'the clarified schedule',
			'token' => 'the token from the question',
		},
	},
	{
		name => 'promote',
		desc => 'save the appointment you just staged, after the person says yes',
		example => '{"action":"promote"}',
		args => {},
	},
	{
		name => 'discard',
		desc => 'throw away the appointment you just staged, if the person declines',
		example => '{"action":"discard"}',
		args => {},
	},
	{
		name => 'update',
		desc => 'change an appointment that already exists, named by "app" (add "title" when you know it). "delay" pushes it later by the length the person said ("5 minutes", "1 hour"); "when" moves it to a named moment instead; "duration" sets how long it lasts; "notes" replaces the note. Give only the fields that change. It is staged as a proposal for the person to confirm, never written straight in',
		example => '{"action":"update","app":"email test","delay":"5 minutes"}',
		args => {
			'app' => 'email test',
			'delay' => '5 minutes',
			'duration' => '10 minutes',
			'notes' => '',
			'title' => '',
			'when' => '',
		},
	},
	{
		name => 'undo',
		desc => 'undo the change you last made to an appointment, putting it back the way it was',
		example => '{"action":"undo"}',
		args => {},
	},
	{
		name => 'alias',
		desc => 'remember a word the person uses for a thing - "aka", "call it", "zzz means sleep". Give the alias as they said it and the target in their words; the target is resolved like any other name, and an ambiguous target is asked about, never guessed',
		example => '{"action":"alias","alias":"zzz","target":"sleep"}',
		args => {
			'alias' => 'zzz',
			'target' => 'sleep',
		},
	},
	{
		name => 'unalias',
		desc => 'forget a word the person taught you',
		example => '{"action":"unalias","alias":"zzz"}',
		args => {
			'alias' => 'zzz',
		},
	},
	{
		name => 'stop',
		desc => 'stop what the app has running. With no "when" it stops now; give "when" as a length from now ("in 10 minutes") or a clock time ("at 5pm") to stop it then. It stops at once, not staged - say briefly what you stopped',
		example => '{"action":"stop","app":"email test"}',
		args => {
			'app' => 'email test',
			'title' => '',
			'when' => 'in 10 minutes',
		},
	},
	{
		name => 'delete',
		desc => 'delete one of the app\'s appointments. Choose it with "which" - "upcoming" (the next one) or "last" (the most recent past one) - or give "when" as a named moment ("yesterday around 3:30pm", "a week from now") to pick the closest one. Add "title" to match the note. It is staged as a proposal for the person to confirm, never deleted straight away',
		example => '{"action":"delete","app":"email test","which":"upcoming"}',
		args => {
			'app' => 'email test',
			'title' => '',
			'when' => 'yesterday at 3:30pm',
			'which' => 'upcoming',
		},
	},
	{
		name => 'capabilities',
		desc => 'look up what this house can actually do before saying you cannot: search the declared app actions, the approved bindings and the learned verbs for the person\'s words or the app they named, and list each match as "app action (params) - description" or "binding - description". Read-only - it never runs or changes anything. When it lists an action, run it with app (that app and "do"); when it lists a binding, call that binding by name',
		example => '{"action":"capabilities","query":"turn down the volume"}',
		args => {
			'app' => 'sound',
			'query' => 'the words the person used',
		},
	},
	{
		name => 'consult_coding',
		desc => 'ask the Coding agent how the house does something; it reads the code and answers with the control/anchor or the file/route/function, and never writes',
		example => '{"action":"consult_coding","question":"how does the music seek control work?"}',
		args => {
			'app' => 'music',
			'context' => 'the page on screen',
			'question' => 'how does the music seek control work?',
		},
	},
	{
		name => 'request_tool',
		desc => 'ask for a missing ability. Use this ONLY after the person agrees: first say you cannot do it yet and offer to fix it. When an APP ACTIONS block lists an action that does what they asked, ask for a binding instead of a patch - give that app, its do, and the declared argument names in params; a person approves it and it runs as house data with no code and no build. If you can write the ability in the jawncode language, give the form in "source" instead of app/do: the compiler decides whether it is a definition or a patch, and a source is never reclassified as a binding. Leave kind patch only when no action or source can make the change, and then the Coding agent builds and tests it. For a control already on screen that changed the screen, set kind to gesture and give its app, a name, the words, and the same page action in gesture (plus surfaces and optional speech); a gesture is a write that presses on the screen and runs only when the person asks. Either way it creates a proposal that is shown before anything changes; it never grants the ability itself and nothing runs from it. Give "words" as the person said it, "effect" as what it should do, and "why" to explain the gap. When a data question was misread, or the person corrects the words you used, propose a plan rule with kind=plan and the rule in "plan": words are the phrases, pattern is a closed word list of all, any and none plus optional slots, kind is data or action, the plan is a typed read (table, metric, filters, range, group, order, limit) or the read-only money action, format is one of count, duration, date, time_of_day, money_speech or rows, and examples are 1 to 5 question and expected pairs. It is read-only, may only name known tables and columns, and a person approves and merges it before the planner uses it - never claim it works yet. A valid example: {"name":"spend_trailing_year","words":["in the last year","over the past twelve months"],"pattern":{"all":["spend"],"any":["in the last year","over the last year","in the past year","over the past year","in the last 12 months","last 12 months","the past year","past year","trailing year"],"none":["last calendar year"]},"kind":"action","action":{"action":"money","mode":"spend","period":"trailing_year"},"format":"money_speech","examples":[{"question":"how much did I spend in the last year","expect":{"action":"money","period":"trailing_year"}}],"priority":50,"confidence":0.9,"read_only":1}. Use full disambiguating phrases: a bare "last year" in any also occurs inside "in the last year" and would silently rewrite the calendar year. If the correction needs a new primitive, table, column, action or write, do not file a plan - keep the patch or definition path instead.',
		example => '{"action":"request_tool","words":"turn up the volume to 25%","app":"sound","do":"set_target","effect":"set the volume to 25 percent","params":{"volume":"25"},"kind":"binding","why":"they asked and I cannot"}',
		args => {
			'app' => 'sound',
			'do' => 'set_target',
			'effect' => 'set the volume lower',
			'gesture' => {
				'do' => 'press',
				'target' => 'b1',
			},
			'kind' => 'binding',
			'name' => 'press_confirm',
			'params' => {
				'delta' => '-10',
			},
			'plan' => 'a plan rule as one JSON object - {name, words, pattern, kind, data|action, format, examples, priority, confidence, read_only, notes}',
			'source' => '(define-capability (sound_nudge) ...)',
			'speech' => 'I pressed it',
			'surfaces' => [
				'guide',
				'associate',
			],
			'why' => 'they asked and I cannot',
			'words' => 'turn down the volume',
		},
	},
	{
		name => 'froggoli_quick',
		desc => 'read the next open task and the next appointment, so the person can do the quickest next thing',
		example => '{"action":"froggoli_quick"}',
		args => {},
	},
	{
		name => 'shrobbes_stores',
		desc => 'look up an item in the records and read the Market list: what is needed and wanted. The query is the item in the words the person used, optional',
		example => '{"action":"shrobbes_stores","query":"batteries"}',
		args => {
			'query' => 'batteries',
		},
	},
	{
		name => 'pillow_rest',
		desc => 'read the rest suggestion for the week and the last sleep reading from Health. Health must be unlocked',
		example => '{"action":"pillow_rest"}',
		args => {},
	},
	{
		name => 'president_record',
		desc => 'read the appointments for today, the next appointment and the tasks due today: the record for the day',
		example => '{"action":"president_record"}',
		args => {},
	},
	{
		name => 'sun_day',
		desc => 'read the weather now and the appointments for today: the morning picture',
		example => '{"action":"sun_day"}',
		args => {},
	},
	{
		name => 'strawbeery_kitchen',
		desc => 'read the Market list and the newest note about dinner (or the query): what is needed and what is for dinner',
		example => '{"action":"strawbeery_kitchen","query":"dinner"}',
		args => {
			'query' => 'dinner',
		},
	},
	{
		name => 'jawn_house',
		desc => 'read the house brief: where you are, today, the next appointment, open tasks, the last note and the latest measures',
		example => '{"action":"jawn_house"}',
		args => {},
	},
	{
		name => 'leonard_wander',
		desc => 'read the weather now and where the person went today: the sunny spots and the slow wander',
		example => '{"action":"leonard_wander"}',
		args => {},
	},
	{
		name => 'appetite_wants',
		desc => 'read the Market wish list and the newest note about snacks: a little of what you fancy',
		example => '{"action":"appetite_wants"}',
		args => {},
	},
	{
		name => 'alien_outside',
		desc => 'read the house brief from the outside: where the person is, today, the next appointment, open tasks, the last note and the latest measures',
		example => '{"action":"alien_outside"}',
		args => {},
	},
	{
		name => 'canary_alerts',
		desc => 'read what is due today and the tasks that have expired: what needs attention first',
		example => '{"action":"canary_alerts"}',
		args => {},
	},
	{
		name => 'squirrelly_lost',
		desc => 'look up a lost thing in the records and read the last note. The query is the thing in the words the person used, optional',
		example => '{"action":"squirrelly_lost","query":"my keys"}',
		args => {
			'query' => 'my keys',
		},
	},
	{
		name => 'madam_quiet',
		desc => 'read where the person is now and the next appointment: the quiet corner and when to leave',
		example => '{"action":"madam_quiet"}',
		args => {},
	},
	{
		name => 'doctor_check',
		desc => 'read what was measured today and the recurring health patterns this week from Health. Health must be unlocked',
		example => '{"action":"doctor_check"}',
		args => {},
	},
	{
		name => 'scarapy_route',
		desc => 'read where the person is now and where they went today: the winding route',
		example => '{"action":"scarapy_route"}',
		args => {},
	},
	{
		name => 'lilys_boyfriend_company',
		desc => 'read who the person saw today and the next appointment: company, and who is coming back',
		example => '{"action":"lilys_boyfriend_company"}',
		args => {},
	},
	{
		name => 'disoriented_cat_gentle',
		desc => 'read the rest suggestion for the week and the recurring health patterns from Health, gently. Health must be unlocked',
		example => '{"action":"disoriented_cat_gentle"}',
		args => {},
	},
	{
		name => 'feel_actions',
		desc => 'read the actions linked to a feeling in Relational, or the feelings linked to an action. Name a feeling ("discouraged") or an action ("walk"). Health must be unlocked',
		example => '{"action":"feel_actions","feeling":"discouraged"}',
		args => {
			'doing' => 'walk',
			'feeling' => 'discouraged',
		},
	},
);

1;
