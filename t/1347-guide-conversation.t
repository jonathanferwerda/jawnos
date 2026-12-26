# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Controller/manager_misc11.pm public/js/manager/thejawn_companion.js
# covers:    The ambient Guide conversation is keyed to the character and the
#           person, so Jawn and Strawbeery keep separate threads and two people
#           on one device do not share one; a named conversation keeps its name.
#           The thread itself is read back from the synced guide_turn archive,
#           so a phone and a laptop share it and the bubble no longer re-sends
#           its history: the browser sends only the turn in progress, the
#           controller folds the archive into the working memory, and the archive
#           stands in for a thread a fresh device has never saved. After the
#           upgrade the new ambient key reads the old thejawn_bubble turns and
#           copies its working memory once, while a named thread never does; the
#           carry-over expires after a year (or __president/guide_legacy_max_days),
#           leaving a stale legacy thread in place but unread. The Help window's
#           own null-conversation archive expires on the same rule (365 days, or
#           __president/guide_help_archive_max_days), so a recent acting turn is
#           recalled and an old one is left in the table but not read back. The
#           Help window's 'help' working memory ages with that archive: an old
#           row is not read but is left exactly where it is, and a named
#           conversation's memory is never judged by age.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	guide_active_character guide_conversation_key guide_legacy_conversation_key
	guide_legacy_max_days guide_help_archive_max_days
	guide_transcript_from_archive guide_memory_recall
	guide_memory_hydrate guide_memory_load guide_memory_save guide_memory_note
	guide_turn_open guide_rows_announce_now update_database db_query db_insert
	db_select setting_grabber setting_setter rightNow device_setter
	guide_character_normalize guide_character_shuffle_id
	memory_new memory_normalize memory_focus_update memory_storage_form
);

local $subs::device = 'guide-conversation-test';
my $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { $NOW };
# A landed turn announces its rows to the peers; do not fork from the sandbox.
local *subs::subprocessor = sub { return 1 };
subs::cache_set({ app => '__president', context => 'guide_rows_announce', subcontext => 'pending' }, $NOW);

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-conversation-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::db_query("delete from settings where app = ? and setting like ?", '__president', 'guide_memory_%');
subs::db_query('delete from settings where app = ?', 'health');

sub memory_key_rows {
	my ($key) = @_;
	return subs::db_query(
		'select uuid, question, answer from guide_turn where conversation = ? order by cast(timestamp as integer) asc, rowid asc',
		$key,
	)->hashes;
}

# --------------------------------------------------------------- the key
subtest 'the ambient thread belongs to the character and the person' => sub {
	my $jawn = subs::guide_conversation_key({ base => 'thejawn_bubble', character => 'jawn', person => 'p-1111' });
	is($jawn, 'character:jawn:person:p-1111', 'the ambient bubble is keyed to Jawn and the person');
	my $straw = subs::guide_conversation_key({ base => '', character => 'strawbeery', person => 'p-1111' });
	is($straw, 'character:strawbeery:person:p-1111', 'Strawbeery gets its own key for the same person');
	isnt($jawn, $straw, 'the two characters never share a thread');
	my $other = subs::guide_conversation_key({ base => 'help', character => 'jawn', person => 'p-2222' });
	is($other, 'character:jawn:person:p-2222', 'another person gets another thread');
	isnt($other, $jawn, 'so two people on one device do not share one');
};

subtest 'a named conversation keeps its own name' => sub {
	is(
		subs::guide_conversation_key({ base => 'assistant_9', character => 'jawn', person => 'p-1111' }),
		'assistant_9',
		'a thread the person opened by name is not renamed',
	);
};

subtest 'the base Guide panel shares the ambient bubble thread' => sub {
	is(
		subs::guide_conversation_key({ base => 'assistant', character => 'jawn', person => 'p-1111' }),
		'character:jawn:person:p-1111',
		'the old default panel name resolves to the same ambient key as the bubble',
	);
};

subtest 'no person falls back to the device, and the key is sanitized' => sub {
	is(
		subs::guide_conversation_key({ base => 'thejawn_bubble', character => 'jawn', device => 'phone-1' }),
		'character:jawn:device:phone-1',
		'a device keys the thread when no person is known',
	);
	is(
		subs::guide_conversation_key({ base => '', character => 'Bad/Char!', person => 'p:q' }),
		'character:badchar:person:pq',
		'the character and the person are cleaned before they become a key',
	);
};

subtest 'the active character is read from the house setting' => sub {
	subs::setting_setter({ app => 'health', setting => 'guide_character', device => 'all', value => 'strawbeery' });
	is(subs::guide_active_character(), 'strawbeery', 'the chosen avatar is the active character');
	subs::setting_setter({ app => 'health', setting => 'guide_character', device => 'all', value => 'nonsense' });
	is(subs::guide_active_character(), 'jawn', 'an unknown avatar falls back to Jawn');
	subs::setting_setter({ app => 'health', setting => 'guide_character', device => 'all', value => 'jawn' });
	is(
		subs::guide_conversation_key({ base => 'thejawn_bubble', character => 'Shuffle', person => 'p-1111' }),
		'character:jawn:person:p-1111',
		'a shuffle placeholder resolves to the active character the bubble wears',
	);
};

# ------------------------------------------------------- the synced archive
my $KEY = 'character:jawn:person:archive-person';
my @asked;
for my $i (1 .. 3) {
	my $uuid = subs::guide_turn_open({
		surface => 'ask', conversation => $KEY, device => 'guide-conversation-test',
		question => "question $i", answer => "answer $i",
		timestamp => $NOW - (4 - $i) * 60_000,
	});
	ok(defined $uuid && length $uuid, "turn $i lands");
	push @asked, $uuid;
}
my $rows = memory_key_rows($KEY);
is(scalar @$rows, 3, 'the archive keeps the three turns in order');
is($rows->[0]{'question'}, 'question 1', 'oldest first');

subtest 'a thread is rebuilt from the archive as role/content' => sub {
	my $transcript = subs::guide_transcript_from_archive($KEY, { limit => 10, device => 'guide-conversation-test' });
	is(scalar @{$transcript}, 6, 'three exchanges are six messages');
	is($transcript->[0]{'role'}, 'user', 'the first message is the person');
	is($transcript->[0]{'content'}, 'question 1', 'with the first question');
	is($transcript->[1]{'role'}, 'assistant', 'then the answer');
	is($transcript->[1]{'content'}, 'answer 1', 'as the assistant');
	is($transcript->[-2]{'content'}, 'question 3', 'the newest question is last');
	is($transcript->[-1]{'content'}, 'answer 3', 'and its answer');

	my $two = subs::guide_transcript_from_archive($KEY, { limit => 2, device => 'guide-conversation-test' });
	is(scalar @{$two}, 4, 'the limit bounds the archive read');
	is($two->[0]{'content'}, 'question 2', 'to the newest two exchanges');
};

subtest 'a fresh machine folds the archive into its working memory' => sub {
	# The turn writes note the memory as they land; a device that has never seen
	# this thread has none, which is what a second machine looks like.
	subs::db_query("delete from settings where app = ? and setting like ?", '__president', 'guide_memory_%');
	ok(!defined subs::guide_memory_load($KEY)->{'archive'}{'last_uuid'} || !length subs::guide_memory_load($KEY)->{'archive'}{'last_uuid'},
		'the working memory starts empty');

	ok(subs::guide_memory_hydrate($KEY, { device => 'guide-conversation-test' }), 'the archive hydrates it');
	my $memory = subs::guide_memory_load($KEY);
	is($memory->{'archive'}{'last_uuid'}, $rows->[-1]{'uuid'}, 'the memory knows the newest turn');
	is($memory->{'archive'}{'last_turn'}, 3, 'and how many turns the thread has');
	my %recent = map { $_ => 1 } @{ $memory->{'recent'} || [] };
	ok($recent{'question 1'} && $recent{'question 3'}, 'the questions are in the recent window');

	my $before = scalar @{ subs::guide_memory_load($KEY)->{'recent'} || [] };
	is(subs::guide_memory_hydrate($KEY, { device => 'guide-conversation-test' }), 0, 'a second hydrate has nothing new');
	is(scalar @{ subs::guide_memory_load($KEY)->{'recent'} || [] }, $before, 'and does not duplicate the window');
};

subtest 'the thread route falls back to the archive' => sub {
	my $misc = read_file(root() . '/lib/JawnOS/Controller/manager_misc11.pm');
	like($misc, qr/guide_transcript_from_archive/, 'GET /manager/agents/thread rebuilds an unsaved thread from the archive');
	like($misc, qr/action_37211.*?my \$character = \$c->param\('character'\)/s,
		'the agent thread route resolves the character on the glass');
	like($misc, qr/if \(\$key =~ \/\^character:\/\) \{\s+my \$archived = &subs::guide_transcript_from_archive/s,
		'an ambient thread reads the shared archive before this device\'s local turns');
	my $help = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
	like($help, qr/sub action_34687 \{.*?my \$conversation = &subs::guide_conversation_key/s,
		'the plain guide ask route keys its conversation like the acting turn');
};

# ------------------------------------- carrying the pre-character thread over
# Before v0.1.5624 the ambient bubble was the literal conversation
# 'thejawn_bubble'. Its guide_turn rows and its guide_memory_ setting are still
# there after the upgrade, so a new ambient key must read them once instead of
# starting blank - and a named conversation must never pick them up.
my $LEGACY = 'thejawn_bubble';
my $UPGRADE_KEY = 'character:jawn:person:p-upgrade';
my $LEGACY_UUID;

subtest 'an upgrade carries the old bubble turns into the new ambient thread' => sub {
	subs::db_query('delete from guide_turn where conversation = ?', $LEGACY);
	subs::db_query('delete from guide_turn where conversation = ?', $UPGRADE_KEY);
	$LEGACY_UUID = subs::guide_turn_open({
		surface => 'ask', conversation => $LEGACY, device => 'guide-conversation-test',
		question => 'old bubble question', answer => 'old bubble answer',
		timestamp => $NOW - 10_000,
	});
	ok(defined $LEGACY_UUID && length $LEGACY_UUID, 'a turn lands under the old bubble name');
	is(scalar @{ memory_key_rows($UPGRADE_KEY) }, 0, 'the new ambient key has no archive of its own');

	my $routed = subs::guide_conversation_key({ base => $LEGACY, character => 'jawn', person => 'p-upgrade' });
	is($routed, $UPGRADE_KEY, 'the bubble name resolves to the new ambient key');
	is(subs::guide_legacy_conversation_key($UPGRADE_KEY), $LEGACY, 'whose legacy key is the old bubble');
	is(subs::guide_legacy_conversation_key('assistant_9'), 'assistant_9', 'a named conversation has no other legacy thread');

	my $transcript = subs::guide_transcript_from_archive($UPGRADE_KEY, { limit => 10, device => 'guide-conversation-test' });
	is(scalar @{$transcript}, 2, 'the old exchange appears in the new ambient thread');
	is($transcript->[0]{'content'}, 'old bubble question', 'the person\'s old line');
	is($transcript->[1]{'content'}, 'old bubble answer', 'and the Guide\'s');

	# The fallback is for an empty key only: once the new thread has a turn, the
	# old turns are history behind it, not a second copy in front of it.
	subs::guide_turn_open({
		surface => 'ask', conversation => $UPGRADE_KEY, device => 'guide-conversation-test',
		question => 'new bubble question', answer => 'new bubble answer',
		timestamp => $NOW - 5_000,
	});
	my $own = subs::guide_transcript_from_archive($UPGRADE_KEY, { device => 'guide-conversation-test' });
	is(scalar @{$own}, 2, 'a thread that has begun shows only its own turns');
	is($own->[0]{'content'}, 'new bubble question', 'not the old thread');
	subs::db_query('delete from guide_turn where conversation = ?', $UPGRADE_KEY);
};

subtest 'a named conversation does not fall back' => sub {
	is(
		subs::guide_conversation_key({ base => 'assistant_upgrade_probe', person => 'p-upgrade' }),
		'assistant_upgrade_probe',
		'a named thread keeps its name',
	);
	my $t = subs::guide_transcript_from_archive('assistant_upgrade_probe', { device => 'guide-conversation-test' });
	is(scalar @{$t}, 0, 'the old ambient turns are not merged into a named thread');
	is(subs::guide_memory_hydrate('assistant_upgrade_probe', { device => 'guide-conversation-test' }), 0, 'and hydration reads nothing for it');

	# The named thread has none of its own, but the legacy archive is still
	# there: reading it would have shown the old bubble turns, so this proves
	# the name, not the absence of rows, is what suppressed the fallback.
	ok(scalar @{ memory_key_rows($LEGACY) }, 'the legacy archive still has turns while the named thread stays empty');
};

subtest 'hydration folds the old turns into the new ambient memory' => sub {
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_' . $UPGRADE_KEY);
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_' . $LEGACY);
	ok(subs::guide_memory_hydrate($UPGRADE_KEY, { device => 'guide-conversation-test' }), 'the old archive hydrates the new key');
	my $memory = subs::guide_memory_load($UPGRADE_KEY);
	is($memory->{'archive'}{'last_uuid'}, $LEGACY_UUID, 'the memory knows the old thread\'s newest turn');
	my %recent = map { $_ => 1 } @{ $memory->{'recent'} || [] };
	ok($recent{'old bubble question'}, 'and its question is in the recent window');
	is(subs::guide_memory_hydrate($UPGRADE_KEY, { device => 'guide-conversation-test' }), 0, 'a second hydrate has nothing new');
};

subtest 'the working memory is copied once and the old row is left alone' => sub {
	my $old = subs::memory_new('guide', $LEGACY, $NOW - 60_000);
	$old = subs::memory_focus_update($old, {
		uuid => $LEGACY_UUID, timestamp => $NOW - 10_000, question => 'old bubble question',
	});
	$old->{'summary'} = 'legacy summary marker';
	ok(subs::guide_memory_save($LEGACY, $old), 'the old bubble working memory is stored');
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_' . $UPGRADE_KEY);
	my $legacy_before = subs::setting_grabber({ app => '__president', setting => 'guide_memory_' . $LEGACY });

	my $memory = subs::guide_memory_load($UPGRADE_KEY);
	is($memory->{'conversation'}, $UPGRADE_KEY, 'the copy belongs to the new ambient key');
	is($memory->{'summary'}, 'legacy summary marker', 'and keeps what the old thread had remembered');
	is($memory->{'archive'}{'last_uuid'}, $LEGACY_UUID, 'including the turn it had reached');

	ok(defined subs::setting_grabber({ app => '__president', setting => 'guide_memory_' . $UPGRADE_KEY }), 'a row is stored under the new key');
	is(subs::setting_grabber({ app => '__president', setting => 'guide_memory_' . $LEGACY }), $legacy_before,
		'and the old row is left exactly as it was');

	# A later load must read the copy, never copy again: change the old row and
	# the new one must not follow it.
	my $changed = subs::guide_memory_load($LEGACY);
	$changed->{'summary'} = 'changed after the copy';
	ok(subs::guide_memory_save($LEGACY, $changed), 'the old row moves on independently');
	my $again = subs::guide_memory_load($UPGRADE_KEY);
	is($again->{'summary'}, 'legacy summary marker', 'a later load keeps the copy instead of copying again');
	is($changed->{'conversation'}, $LEGACY, 'and the old row still belongs to the old conversation');
};

subtest 'a fresh ambient key with no old turns stays empty' => sub {
	subs::db_query('delete from guide_turn where conversation = ?', $LEGACY);
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_' . $LEGACY);
	my $fresh = 'character:jawn:person:p-brand-new';
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_' . $fresh);
	is(scalar @{ subs::guide_transcript_from_archive($fresh, { device => 'guide-conversation-test' }) }, 0, 'nothing is replayed');
	is(subs::guide_memory_hydrate($fresh, { device => 'guide-conversation-test' }), 0, 'nothing is hydrated');
	ok(!defined subs::setting_grabber({ app => '__president', setting => 'guide_memory_' . $fresh }),
		'no working memory row is invented');
	my $memory = subs::guide_memory_load($fresh);
	is($memory->{'conversation'}, $fresh, 'a plain fresh memory names its own key');
	is_deeply($memory->{'recent'}, [], 'and carries nothing from the old thread');
	ok(!length($memory->{'archive'}{'last_uuid'} // ''), 'with no archive turn behind it');
};

subtest 'old base panel turns merge into the ambient thread' => sub {
	my $panel_key = 'character:jawn:person:p-panel-merge';
	subs::db_query('delete from guide_turn where conversation in (?, ?, ?)',
		'__merge_panel', $panel_key, 'assistant');
	subs::db_query('insert into guide_turn (uuid, timestamp, surface, conversation, question, answer, device) values (?,?,?,?,?,?,?)',
		'merge-a1', $NOW - 30_000, 'act', 'assistant', 'panel old question', 'panel old answer', 'guide-conversation-test');
	subs::db_query('insert into guide_turn (uuid, timestamp, surface, conversation, question, answer, device) values (?,?,?,?,?,?,?)',
		'merge-a2', $NOW - 20_000, 'act', 'assistant', 'panel newer question', 'panel newer answer', 'guide-conversation-test');
	subs::db_query('insert into guide_turn (uuid, timestamp, surface, conversation, question, answer, device) values (?,?,?,?,?,?,?)',
		'merge-a3', $NOW - 10_000, 'act', $panel_key, 'ambient question', 'ambient answer', 'guide-conversation-test');
	my $tr = subs::guide_transcript_from_archive($panel_key, { limit => 10, device => 'guide-conversation-test' });
	is(scalar @{$tr}, 6, 'the old panel turns and the ambient turn form one transcript');
	is($tr->[0]{'content'}, 'panel old question', 'the oldest panel turn comes first');
	is($tr->[-1]{'content'}, 'ambient answer', 'and the newest ambient answer comes last');
	subs::db_query('delete from guide_turn where uuid in (?,?,?)', 'merge-a1', 'merge-a2', 'merge-a3');
};

# ------------------------------------- the carry-over expires on its own
# The old bubble is an upgrade courtesy, not a permanent inheritance. A thread
# that went quiet longer than the limit is not replayed into every new key, and
# the legacy rows are left exactly where they are.
my $DAY_MS = 86_400_000;
my $STALE_KEY = 'character:jawn:person:p-legacy-age';

sub clear_target {
	my ($key) = @_;
	subs::db_query('delete from guide_turn where conversation = ?', $key);
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_' . $key);
}

# Land one legacy turn and one legacy working memory, both aged by the caller.
# A stale read may never touch either, so each case starts from the same clean
# pair and is free to inspect them afterwards.
sub legacy_thread {
	my (%o) = @_;
	my $turn_age = defined $o{'turn_age'} ? $o{'turn_age'} : 1_000;
	my $mem_age = defined $o{'mem_age'} ? $o{'mem_age'} : $turn_age;
	clear_target($STALE_KEY);
	subs::db_query('delete from guide_turn where conversation = ?', $LEGACY);
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_' . $LEGACY);
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_legacy_max_days');
	subs::setting_setter({ app => '__president', setting => 'guide_legacy_max_days', value => "$o{'max_days'}" })
		if defined $o{'max_days'};
	my $uuid = subs::guide_turn_open({
		surface => 'ask', conversation => $LEGACY, device => 'guide-conversation-test',
		question => 'old question', answer => 'old answer',
		timestamp => $NOW - $turn_age,
	});
	my $old = subs::memory_new('guide', $LEGACY, $NOW - $mem_age);
	$old->{'summary'} = 'legacy marker';
	ok(subs::guide_memory_save($LEGACY, $old), 'the legacy working memory is stored');
	return $uuid;
}

subtest 'the limit defaults to a year and the setting overrides it' => sub {
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_legacy_max_days');
	is(subs::guide_legacy_max_days(), 365, 'the carry-over defaults to 365 days');
	subs::setting_setter({ app => '__president', setting => 'guide_legacy_max_days', value => '30' });
	is(subs::guide_legacy_max_days(), 30, 'the setting narrows it');
	subs::setting_setter({ app => '__president', setting => 'guide_legacy_max_days', value => 'nonsense' });
	is(subs::guide_legacy_max_days(), 365, 'a value that is not a day count falls back to the default');
	subs::setting_setter({ app => '__president', setting => 'guide_legacy_max_days', value => '0' });
	is(subs::guide_legacy_max_days(), 365, 'and zero does not mean forever');
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_legacy_max_days');
};

subtest 'a legacy thread inside the limit still carries over' => sub {
	my $uuid = legacy_thread(turn_age => $DAY_MS);
	my $transcript = subs::guide_transcript_from_archive($STALE_KEY, { device => 'guide-conversation-test' });
	is(scalar @{$transcript}, 2, 'a month-old bubble is still the thread behind the new key');
	ok(subs::guide_memory_hydrate($STALE_KEY, { device => 'guide-conversation-test' }), 'and its turns hydrate the new key');
	my $copied = subs::guide_memory_load($STALE_KEY);
	is($copied->{'archive'}{'last_uuid'}, $uuid, 'the working memory knows the legacy turn');
};

subtest 'a stale legacy thread is not carried' => sub {
	my $uuid = legacy_thread(turn_age => 400 * $DAY_MS);
	my $legacy_rows_before = scalar @{ memory_key_rows($LEGACY) };
	my $legacy_mem_before = subs::setting_grabber({ app => '__president', setting => 'guide_memory_' . $LEGACY });

	is(scalar @{ subs::guide_transcript_from_archive($STALE_KEY, { device => 'guide-conversation-test' }) }, 0,
		'a year-old bubble is not replayed into the new key');
	is(subs::guide_memory_hydrate($STALE_KEY, { device => 'guide-conversation-test' }), 0, 'and nothing hydrates');
	my $memory = subs::guide_memory_load($STALE_KEY);
	is($memory->{'conversation'}, $STALE_KEY, 'the new key starts clean under its own name');
	ok(!length($memory->{'summary'} // ''), 'with none of the old thread\'s remembered focus');
	ok(!length($memory->{'archive'}{'last_uuid'} // ''), 'and no archive turn behind it');
	ok(!defined subs::setting_grabber({ app => '__president', setting => 'guide_memory_' . $STALE_KEY }),
		'no working memory row is invented under the new key');

	# House data is not destroyed by ignoring it.
	is(scalar @{ memory_key_rows($LEGACY) }, $legacy_rows_before, 'the stale legacy archive is left untouched');
	is(subs::setting_grabber({ app => '__president', setting => 'guide_memory_' . $LEGACY }), $legacy_mem_before,
		'and so is the stale legacy working memory');
	is(memory_key_rows($LEGACY)->[0]{'uuid'}, $uuid, 'the stale row is still the turn that was there');
};

subtest 'the setting moves the line for both sources' => sub {
	# Ten days old: over a five-day limit, under a thirty-day one.
	legacy_thread(turn_age => 10 * $DAY_MS, max_days => 5);
	is(scalar @{ subs::guide_transcript_from_archive($STALE_KEY, { device => 'guide-conversation-test' }) }, 0,
		'a ten-day bubble is stale under a five-day limit');
	is(subs::guide_memory_hydrate($STALE_KEY, { device => 'guide-conversation-test' }), 0, 'so it does not hydrate');
	is(subs::guide_memory_load($STALE_KEY)->{'summary'}, '',
		'and its working memory is not copied');

	legacy_thread(turn_age => 10 * $DAY_MS, max_days => 30);
	is(scalar @{ subs::guide_transcript_from_archive($STALE_KEY, { device => 'guide-conversation-test' }) }, 2,
		'the same bubble is fresh under a thirty-day limit');
	is(subs::guide_memory_load($STALE_KEY)->{'summary'}, 'legacy marker',
		'and its working memory is copied');
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_legacy_max_days');
};

subtest 'the memory is judged by its own updated field' => sub {
	# A fresh archive with an old working memory: the turns are read, but the
	# remembered focus is not carried, because the memory says it is old.
	legacy_thread(turn_age => 1_000, mem_age => 400 * $DAY_MS);
	is(scalar @{ subs::guide_transcript_from_archive($STALE_KEY, { device => 'guide-conversation-test' }) }, 2,
		'a recent turn still shows');
	is(subs::guide_memory_load($STALE_KEY)->{'summary'}, '',
		'while a year-old working memory is not copied');
};

subtest 'a named conversation is untouched by a stale legacy thread either way' => sub {
	legacy_thread(turn_age => 400 * $DAY_MS);
	my $named = 'assistant_expiry_probe';
	is(subs::guide_transcript_from_archive($named, { device => 'guide-conversation-test' })->[0], undef,
		'a named thread reads no legacy turns');
	is(subs::guide_memory_hydrate($named, { device => 'guide-conversation-test' }), 0,
		'and hydration reads nothing for it');
	is(subs::guide_memory_load($named)->{'summary'}, '',
		'and no legacy memory is copied into it');

	legacy_thread(turn_age => 1_000);
	is(scalar @{ subs::guide_transcript_from_archive($named, { device => 'guide-conversation-test' }) }, 0,
		'even a fresh legacy bubble stays out of a named thread');
	ok(scalar @{ memory_key_rows($LEGACY) }, 'while the legacy archive still has turns');
};

# --------------------------------- the Help window's archive expires too
# Before the per-character key the Help window wrote guide_turn rows with a null
# conversation, and a caller with no key still reads them. They are the window's
# own history, not a named thread, so the same year rule applies: a recent acting
# turn is recalled, an old one is left in the table but is not read back.
my $HELP_DEVICE = 'guide-conversation-test';

# Land a fresh set of unnamed acting turns on this device, aged by the caller.
# The previous set is cleared, and every case starts from the default limit
# unless it sets one.
sub help_archive {
	my (%o) = @_;
	subs::db_query('delete from guide_turn where conversation is null and device = ?', $HELP_DEVICE);
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_help_archive_max_days');
	subs::setting_setter({ app => '__president', setting => 'guide_help_archive_max_days', value => "$o{'max_days'}" })
		if defined $o{'max_days'};
	my @uuid;
	foreach my $turn ( @{ $o{'turns'} || [] } ) {
		push @uuid, subs::guide_turn_open({
			surface => 'act', conversation => undef, device => $HELP_DEVICE,
			question => $turn->{'question'}, answer => $turn->{'answer'},
			timestamp => $NOW - $turn->{'age'},
		});
	}
	return @uuid;
}

sub help_archive_count {
	return subs::db_query(
		'select count(*) as n from guide_turn where conversation is null and device = ?',
		$HELP_DEVICE,
	)->hashes->[0]->{'n'};
}

sub help_recall {
	return subs::guide_memory_recall(undef, 'what did I say earlier about the kettle',
		{ device => $HELP_DEVICE, exclude_recent => 0 });
}

subtest 'the Help archive limit defaults to a year and the setting overrides it' => sub {
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_help_archive_max_days');
	is(subs::guide_help_archive_max_days(), 365, 'the Help archive defaults to 365 days');
	subs::setting_setter({ app => '__president', setting => 'guide_help_archive_max_days', value => '30' });
	is(subs::guide_help_archive_max_days(), 30, 'the setting narrows it');
	subs::setting_setter({ app => '__president', setting => 'guide_help_archive_max_days', value => 'nonsense' });
	is(subs::guide_help_archive_max_days(), 365, 'a value that is not a day count falls back to the default');
	subs::setting_setter({ app => '__president', setting => 'guide_help_archive_max_days', value => '0' });
	is(subs::guide_help_archive_max_days(), 365, 'and zero does not mean forever');
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_help_archive_max_days');
};

subtest 'a recent Help turn is recalled and an old one is not' => sub {
	help_archive(turns => [
		{ question => 'the old help kettle', answer => 'an old answer', age => 400 * $DAY_MS },
	]);
	is(help_archive_count(), 1, 'the old Help row is in the table');
	is_deeply(help_recall(), [], 'a year-old Help turn is not recalled');
	is(scalar @{ subs::guide_transcript_from_archive('', { device => $HELP_DEVICE }) }, 0,
		'and it is not replayed as the thread');
	is(help_archive_count(), 1, 'but the row is left where it is');

	help_archive(turns => [
		{ question => 'the fresh help kettle', answer => 'a fresh answer', age => $DAY_MS },
	]);
	my $recalled = help_recall();
	is(scalar @{$recalled}, 1, 'a recent Help turn is recalled');
	is($recalled->[0]{'question'}, 'the fresh help kettle', 'and it is the recent turn');
	my $transcript = subs::guide_transcript_from_archive('', { device => $HELP_DEVICE });
	is(scalar @{$transcript}, 2, 'it is still the thread behind an unnamed read');
	is($transcript->[0]{'content'}, 'the fresh help kettle', 'with the person\'s line first');
};

subtest 'the setting moves the line for the Help archive' => sub {
	help_archive(
		max_days => 5,
		turns => [ { question => 'ten day help kettle', answer => 'answer', age => 10 * $DAY_MS } ],
	);
	is_deeply(help_recall(), [], 'ten days is stale under a five-day limit');
	help_archive(
		max_days => 30,
		turns => [ { question => 'ten day help kettle', answer => 'answer', age => 10 * $DAY_MS } ],
	);
	is(scalar @{ help_recall() }, 1, 'the same turn is fresh under a thirty-day limit');
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_help_archive_max_days');
};

subtest 'a named conversation is not age-bounded' => sub {
	my $named = 'assistant_help_age_probe';
	subs::db_query('delete from guide_turn where conversation = ?', $named);
	subs::guide_turn_open({
		surface => 'ask', conversation => $named, device => $HELP_DEVICE,
		question => 'named old question', answer => 'named old answer',
		timestamp => $NOW - 400 * $DAY_MS,
	});
	my $t = subs::guide_transcript_from_archive($named, { device => $HELP_DEVICE });
	is(scalar @{$t}, 2, 'a year-old named turn still reads');
	is($t->[0]{'content'}, 'named old question', 'under its own name');
	subs::db_query('delete from guide_turn where conversation = ?', $named);
};

# --------------------------- the Help window's working memory ages with it
# The Help window's null conversation stores its focus under the literal 'help'
# memory key. That row is the window's own memory, so it follows the archive's
# clock: an old one is not read back into a fresh Help turn, and the row itself
# is left where it is. A named conversation's memory is never judged by age.
sub help_memory_store {
	my (%o) = @_;
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_help');
	my $memory = subs::memory_new('guide', 'help', $NOW - $o{'age'});
	$memory->{'summary'} = $o{'summary'};
	ok(subs::guide_memory_save('help', $memory), 'the Help working memory is stored');
	return subs::setting_grabber({ app => '__president', setting => 'guide_memory_help' });
}

sub help_memory_row {
	return subs::setting_grabber({ app => '__president', setting => 'guide_memory_help' });
}

subtest 'an old Help working memory is not read and its row is left intact' => sub {
	my $stored = help_memory_store(age => 400 * $DAY_MS, summary => 'old help focus marker');
	my $memory = subs::guide_memory_load(undef);
	is($memory->{'conversation'}, 'help', 'the null conversation still names the help key');
	is($memory->{'summary'}, '', 'a year-old Help focus is not read back');
	is_deeply($memory->{'recent'}, [], 'and no recent line is carried');
	ok($memory->{'updated'} >= $NOW - 1_000, 'the caller gets a fresh memory instead');
	is(subs::guide_memory_load('help')->{'summary'}, '', 'naming the key explicitly reads the same fresh memory');
	is(help_memory_row(), $stored, 'the stale row is left exactly as it was');
};

subtest 'a recent Help working memory is used as before' => sub {
	help_memory_store(age => $DAY_MS, summary => 'fresh help focus marker');
	is(subs::guide_memory_load(undef)->{'summary'}, 'fresh help focus marker', 'a recent Help focus is read');
	is(subs::guide_memory_load('help')->{'summary'}, 'fresh help focus marker', 'for the named key too');
};

subtest 'the Help archive setting moves the line for the working memory' => sub {
	help_memory_store(age => 10 * $DAY_MS, summary => 'ten day help focus marker');
	subs::setting_setter({ app => '__president', setting => 'guide_help_archive_max_days', value => '5' });
	is(subs::guide_memory_load(undef)->{'summary'}, '', 'ten days is stale under a five-day limit');
	subs::setting_setter({ app => '__president', setting => 'guide_help_archive_max_days', value => '30' });
	is(subs::guide_memory_load(undef)->{'summary'}, 'ten day help focus marker',
		'the same memory is fresh under a thirty-day limit');
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_help_archive_max_days');
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_help');
};

subtest 'a named conversation memory is not judged by age' => sub {
	my $named = 'assistant_help_memory_age_probe';
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_' . $named);
	my $memory = subs::memory_new('guide', $named, $NOW - 400 * $DAY_MS);
	$memory->{'summary'} = 'named old focus marker';
	ok(subs::guide_memory_save($named, $memory), 'a year-old named memory is stored');
	is(subs::guide_memory_load($named)->{'summary'}, 'named old focus marker',
		'a named conversation still reads its old memory');
	subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'guide_memory_' . $named);
};

# --------------------------------------------------- the wiring this depends on
subtest 'the controller resolves the key and merges only when needed' => sub {
	my $help = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
	like($help, qr/guide_conversation_key\(\{/, 'the act route resolves the ambient conversation key');
	like($help, qr/guide_transcript_from_archive/, 'and reads the rest of the thread from the archive');
	like($help, qr/\$client_users <= 1/, 'only a client that sent its own history is left alone');
};

subtest 'the bubble sends only the turn in progress' => sub {
	my $js = js_source('public/js/manager/thejawn_companion.js');
	my ($fn) = $js =~ /function thejawnBubbleWindow\(\)\s*\{(.*?)\n\}/s;
	ok(defined $fn && length $fn, 'the bubble has its payload window');
	unlike($fn, qr/users > 12/, 'it no longer carries the last twelve user turns');
	like($fn, qr/role === 'user'/, 'it finds the newest user line');
	like($fn, qr/\.slice\(start\)/, 'and keeps only that turn and what follows');
};

done_testing();
