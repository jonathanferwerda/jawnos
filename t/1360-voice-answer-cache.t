# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Controller/manager_help.pm
# covers:    The voice turn shares the Guide's short answer cache. A spoken read
#           checks the same 30s row under its own surface, person, device and
#           conversation; a first look is a recorded miss, a repeat inside the
#           window is a hit that answers without the model, another person or
#           conversation does not share it, and the expiry still applies. The
#           turn ledger carries cache_hit 0 on the checked miss and 1 on the hit;
#           a successful write drops the cached answers while a failed read drops
#           only its own entry.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';
require JawnOS::Domain::Loader;

# Load every real definition before any local stub, so a later lazy load cannot
# replace it.
subs::preload($_) for qw(
	voice_answer_cache_check voice_answer_cache_store voice_answer_cache_forget voice_answer_cache_drop
	voice_brain _voice_brain_turn voice_conversation_for voice_controls_for
	guide_turn_open guide_turn_prune guide_terminal_read guide_write_action
	cache_get cache_set cache_delete db_query db_insert db_select
	setting_setter setting_grabber rightNow device_setter person_for_device
	random_string_creator
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# One schema pass leaves the sandbox with guide_turn and cache, then clears both
# so a previous run cannot answer this one.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'voice-answer-cache-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::db_query('delete from cache where app = ? and context = ?', '__president', 'guide_answer');

my $CLOCK = 1_800_000_000_000;
local $subs::device = 'voice-cache-test';
local *subs::rightNow = sub { $CLOCK };
local *subs::device_setter = sub { 'voice-cache-test' };

sub clear_cache {
	subs::db_query('delete from cache where app = ? and context = ?', '__president', 'guide_answer');
}

sub check {
	my ($text, $meta, $app, $person) = @_;
	return subs::voice_answer_cache_check($text, $meta, $app // '', $person // 'person-a');
}

# ---- a checked miss, then a repeat that answers ---------------------------
{
	clear_cache();
	my %meta = (conversation => 'voice-conv-a', chip_id => 'watch-a');
	ok(!defined check('how much money do I have', \%meta),
		'a first spoken read misses the shared answer cache');
	ok($meta{'_answer_cache_checked'}, 'and the turn records that it checked');
	ok(!$meta{'_answer_cache_hit'}, 'with no hit yet');
	ok(length($meta{'_answer_cache_subcontext'} // ''), 'the key is kept for the store and a later drop');

	is(subs::voice_answer_cache_store(\%meta, 'You have $42.00 available.'), 1,
		'a terminal read keeps its answer');

	my $hit = check('how much money do I have', \%meta);
	is($hit, 'You have $42.00 available.', 'a repeat inside the window answers from the cache');
	ok($meta{'_answer_cache_hit'}, 'and the turn records its hit');

	my %other_person = (conversation => 'voice-conv-a', chip_id => 'watch-a');
	ok(!defined check('how much money do I have', \%other_person, '', 'person-b'),
		'another person does not share the answer');
	my %other_thread = (conversation => 'voice-conv-b', chip_id => 'watch-a');
	ok(!defined check('how much money do I have', \%other_thread),
		'and neither does another conversation');

	$CLOCK += 31_000;
	ok(!defined check('how much money do I have', \%meta),
		'past the 30s expiry the entry falls through');
	$CLOCK -= 31_000;
}

# ---- the ledger says hit or miss; a deterministic turn says neither --------
{
	clear_cache();
	my $hit_in = 0;
	local *subs::voice_conversation_for = sub { 'voice-conv-ledger' };
	local *subs::voice_controls_for = sub { { level => 'full', types => {} } };
	local *subs::guide_turn_prune = sub { 0 };
	local *subs::person_for_device = sub { undef };
	local *subs::_voice_brain_turn = sub {
		my ($text, $meta) = @_;
		$meta->{'_answer_cache_checked'} = 1;
		$meta->{'_answer_cache_hit'} = $hit_in;
		return { handled => 1, action => ($hit_in ? 'say' : 'money'), said => 'You have $42.00.' };
	};

	my $meta = { chip_id => 'watch-a' };
	subs::voice_brain('how much money do I have', $meta);
	my $miss = subs::db_query('select * from guide_turn where question = ?', 'how much money do I have')->hashes->[0];
	ok($miss, 'the voice turn is written to the ledger');
	is($miss->{'cache_hit'}, '0', 'a checked miss is an explicit zero on the voice row');

	$hit_in = 1;
	subs::voice_brain('how much money do I have', { chip_id => 'watch-a' });
	my $row = subs::db_query(
		'select * from guide_turn where question = ? order by cast(timestamp as integer) desc, rowid desc limit 1',
		'how much money do I have')->hashes->[0];
	is($row->{'cache_hit'}, '1', 'a hit is a one on the voice row');

	# A turn that never looked (a funnel answer, a greeting, a held write) has
	# no value at all, so it cannot pad or dilute the rate.
	{
		local *subs::_voice_brain_turn = sub { return { handled => 1, action => 'funnel', said => 'It is sunny.' } };
		subs::voice_brain('what is the weather', { chip_id => 'watch-a' });
		my $plain = subs::db_query(
			'select * from guide_turn where question = ? order by cast(timestamp as integer) desc, rowid desc limit 1',
			'what is the weather')->hashes->[0];
		ok(!defined $plain->{'cache_hit'}, 'a deterministic turn carries no cache_hit');
	}
}

# ---- a write drops every cached answer; a failed read drops its own --------
{
	clear_cache();
	local *subs::voice_conversation_for = sub { 'voice-conv-write' };
	local *subs::voice_controls_for = sub { { level => 'full', types => {} } };
	local *subs::guide_turn_prune = sub { 0 };
	local *subs::person_for_device = sub { undef };

	my %meta = (conversation => 'voice-conv-write', chip_id => 'watch-a');
	check('how much money do I have', \%meta);
	subs::voice_answer_cache_store(\%meta, 'You have $42.00 available.');
	ok(defined check('how much money do I have', { %meta }), 'the cached answer is live before the write');

	{
		local *subs::_voice_brain_turn = sub {
			my ($text, $m) = @_;
			$m->{'_answer_cache_checked'} = 1;
			return { handled => 1, action => 'app', said => 'Made a note.',
				app_action => { ok => 1, kind => 'write', app => 'notes' } };
		};
		subs::voice_brain('add a note about the roof', { %meta });
	}
	ok(!defined check('how much money do I have', { %meta }),
		'a successful write drops every cached read answer');

	check('how much money do I have', \%meta);
	subs::voice_answer_cache_store(\%meta, 'You have $42.00 available.');
	{
		local *subs::_voice_brain_turn = sub {
			my ($text, $m) = @_;
			$m->{'_answer_cache_checked'} = 1;
			return { handled => 1, action => 'money', said => 'I could not read the accounts.',
				error => 'I could not read the accounts.' };
		};
		subs::voice_brain('how much money do I have', { %meta });
	}
	ok(!defined check('how much money do I have', { %meta }),
		'a failed read removes only the answer it was checking');
}

done_testing();
