# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Controller/manager_misc11.pm public/js/manager/thejawn_companion.js
# covers:    The ambient Guide conversation is keyed to the character and the
#           person, so Jawn and Strawbeery keep separate threads and two people
#           on one device do not share one; a named conversation keeps its name.
#           The thread itself is read back from the synced guide_turn archive,
#           so a phone and a laptop share it and the bubble no longer re-sends
#           its history: the browser sends only the turn in progress, the
#           controller folds the archive into the working memory, and the archive
#           stands in for a thread a fresh device has never saved.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	guide_active_character guide_conversation_key guide_transcript_from_archive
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
};

# --------------------------------------------------- the wiring this depends on
subtest 'the controller resolves the key and merges only when needed' => sub {
	my $help = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
	like($help, qr/guide_conversation_key\(\{/, 'the act route resolves the ambient conversation key');
	like($help, qr/guide_transcript_from_archive/, 'and reads the rest of the thread from the archive');
	like($help, qr/\$client_users <= 1/, 'only a client that sent its own history is left alone');
};

subtest 'the bubble sends only the turn in progress' => sub {
	my $js = read_file(root() . '/public/js/manager/thejawn_companion.js');
	my ($fn) = $js =~ /function thejawnBubbleWindow\(\)\s*\{(.*?)\n\}/s;
	ok(defined $fn && length $fn, 'the bubble has its payload window');
	unlike($fn, qr/users > 12/, 'it no longer carries the last twelve user turns');
	like($fn, qr/role === 'user'/, 'it finds the newest user line');
	like($fn, qr/\.slice\(start\)/, 'and keeps only that turn and what follows');
};

done_testing();
