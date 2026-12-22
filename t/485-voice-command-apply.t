# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Loader.pm
# covers:    A spoken start/stop writes the toggle at the moment the person
#            asked (a watch RTC that lags the house used to make the settings
#            layer refuse the write as "older than the stored toggle"), reads
#            the row that write landed on rather than whichever peer row a
#            device-less read answers with, and never reports a refused write
#            as the requested state.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require(root() . '/lib/JawnOS/Domain/Ai.pm') unless defined &subs::voice_command_apply;
subs::preload($_) for qw(voice_command_app_find guide_name_sounds);

package FakeSettingsSelect;
sub new { my ($c, $rows) = @_; return bless { rows => $rows }, $c }
sub hashes { return $_[0]{'rows'} }
package main;

my $NOW = 1_700_000_500_000;
my $STALE = 1_700_000_330_000;   # the watch's clip stamp, ~3 minutes behind

sub run_apply {
	my ($write_result) = @_;
	my @sets;
	my @reads;
	my @appts;
	local *subs::rightNow = sub { return $NOW };
	# 'off' is the stale row another device synced in; a device-scoped read is
	# the only one that answers with what this write left behind.
	local *subs::settings_grabber = sub { return {} };
	local *subs::setting_grabber = sub {
		my $q = shift;
		push @reads, $q;
		return 'off' if ($q->{'setting'} || '') eq 'toggle' && !$q->{'device'} && !$q->{'app'};
		return 'on' if ($q->{'setting'} || '') eq 'toggle' && $q->{'device'};
		return undef;
	};
	local *subs::setting_setter = sub {
		my $q = shift;
		push @sets, $q;
		return $write_result ? $write_result->($q) : { %{$q}, device => 'laptop', refused => 0 };
	};
	local *subs::controller_builder = sub { return bless {}, 'FakeController' };
	local *subs::random_string_creator = sub { return 'uuid-0000000000000001' };
	local *subs::time_abbrev_translator = sub { return '30 minutes' };
	local *subs::ago_calc = sub { return 'created just now' };
	local *Manager::appointment_writer = sub { push @appts, $_[1] };
	local *Websocket::send = sub { return 1 };
	local *Websocket::console_command = sub { return '{}' };
	my $out = &subs::voice_command_apply('email test', 'on', { ts => $STALE, chip_id => 'watch-chip' });
	return ($out, \@sets, \@reads, \@appts);
}

# --- the write is NOW, not the clip's stale stamp --------------------------
{
	my ($out, $sets, $reads, $appts) = run_apply();
	is(scalar(@{$sets}), 1, 'a spoken command writes the app toggle once');
	is($sets->[0]{'value'}, 'on', 'with the asked-for value');
	is($sets->[0]{'timestamp'}, $NOW, 'stamped now, not with the clip\'s lagging RTC time');
	is($appts->[0]{'timestamp'}, $NOW, 'the appointment starts now too, so its outputs are not skipped as stale');
	is($out->{'state'}, 'on', 'the reply reports the state the write left behind');
	my ($toggle_read) = grep { ($_->{'setting'} || '') eq 'toggle' } @{$reads};
	ok($toggle_read && $toggle_read->{'device'}, 'and the read names the device the write landed on');
}

# --- a refused write is never reported as the asked-for state --------------
{
	my ($out) = run_apply(sub { return { app => 'email test', setting => 'toggle', value => 'on', device => 'laptop', refused => 1 } });
	is($out->{'state'}, 'off', 'a write the settings layer refused says the app is still off');
}

# --- a synced row with the other value cannot flip the reply ---------------
{
	my $reads;
	my @all;
	local *subs::rightNow = sub { return $NOW };
	local *subs::settings_grabber = sub { return {} };
	local *subs::setting_grabber = sub {
		my $q = shift;
		push @all, $q;
		# the device-less read answers with another machine's stale "off";
		# only the scoped read sees this write's "on".
		return 'on' if $q->{'device'};
		return 'off' if ($q->{'setting'} || '') eq 'toggle';
		return undef;
	};
	local *subs::setting_setter = sub { my $q = shift; return { %{$q}, device => 'laptop' } };
	local *subs::controller_builder = sub { return bless {}, 'FakeController' };
	local *subs::random_string_creator = sub { return 'uuid' };
	local *subs::time_abbrev_translator = sub { return '30 minutes' };
	local *subs::ago_calc = sub { return 'now' };
	local *Manager::appointment_writer = sub { };
	local *Websocket::send = sub { return 1 };
	local *Websocket::console_command = sub { return '{}' };
	my $out = &subs::voice_command_apply('email test', 'on', { ts => $STALE });
	is($out->{'state'}, 'on', 'the row this device just wrote decides the reply, not a peer\'s stale row');
	$reads = scalar(grep { ($_->{'setting'} || '') eq 'toggle' && $_->{'device'} } @all);
	is($reads, 1, 'and that is the only toggle read');
}

# --- the appointment write is reported, so a stop can tell whether anything ran
{
	my $writer_result;
	my $out;
	{
		local *subs::rightNow = sub { return $NOW };
		local *subs::settings_grabber = sub { return {} };
		local *subs::setting_grabber = sub { return 'off' };
		local *subs::setting_setter = sub { my $q = shift; return { %{$q}, device => 'laptop', refused => 0 } };
		local *subs::controller_builder = sub { return bless {}, 'FakeController' };
		local *subs::random_string_creator = sub { return 'uuid' };
		local *subs::time_abbrev_translator = sub { return '30 minutes' };
		local *subs::ago_calc = sub { return 'now' };
		local *Manager::appointment_writer = sub { my ($c, $row) = @_; return $writer_result->($row) };
		local *Websocket::send = sub { return 1 };
		local *Websocket::console_command = sub { return '{}' };
		$writer_result = sub { return {} };
		$out = &subs::voice_command_apply('email test', 'off', { ts => $STALE });
		is($out->{'appointment_written'}, 0, 'a stop that closed no open session says no appointment was written');
		$writer_result = sub { my ($row) = @_; return { %{$row} } };
		$out = &subs::voice_command_apply('email test', 'off', { ts => $STALE });
		is($out->{'appointment_written'}, 1, 'a stop that closed a session says the appointment was written');
	}
}

# --- a stop does not name a fresh uuid as the session to close -------------
# appointment_writer treats an incoming uuid as the id of the session to close;
# a freshly minted one matched no row, so every spoken stop was dropped and
# reported "nothing running". A start still mints its row id; a stop leaves the
# target empty so the writer resolves the app's oldest open session.
{
	my ($start_row, $stop_row, $random_calls, $stub);
	{
		local *subs::rightNow = sub { return $NOW };
		local *subs::settings_grabber = sub { return {} };
		local *subs::setting_grabber = sub { return 'off' };
		local *subs::setting_setter = sub { my $q = shift; return { %{$q}, device => 'laptop', refused => 0 } };
		local *subs::controller_builder = sub { return bless {}, 'FakeController' };
		local *subs::random_string_creator = sub { $random_calls++; return 'fresh-uuid' };
		local *subs::time_abbrev_translator = sub { return '30 minutes' };
		local *subs::ago_calc = sub { return 'now' };
		local *Manager::appointment_writer = sub { my ($c, $row) = @_; $stub->($row); return { %{$row} } };
		local *Websocket::send = sub { return 1 };
		local *Websocket::console_command = sub { return '{}' };
		$stub = sub { $start_row = { %{$_[0]} } };
		&subs::voice_command_apply('email test', 'on', {});
		is($start_row->{'uuid'}, 'fresh-uuid', 'a spoken start still mints its own row id');
		$stub = sub { $stop_row = { %{$_[0]} } };
		$random_calls = 0;
		my $out = &subs::voice_command_apply('email test', 'off', {});
		ok(!defined $stop_row->{'uuid'}, 'a spoken stop names no session uuid; the writer resolves the open session');
		is($random_calls, 0, 'and the stop mints no fresh uuid');
		is($out->{'appointment_written'}, 1, 'a stop that closed a session reports the appointment write');
	}
}

# --- the wake lane resolves a misheard app name by sound -------------------
{
	local *subs::db_select = sub {
		my ($table, $fields, $where) = @_;
		my $rows = [];
		if (ref $where eq 'HASH' && defined $where->{'app'}) {
			$rows = [ { app => 'email_test' } ] if $where->{'app'} eq 'email_test';
		}
		elsif (ref $where eq 'HASH' && ($where->{'setting'} // '') eq 'toggle') {
			$rows = [
				{ app => 'email_test', setting => 'toggle' },
				{ app => 'anzupgo', setting => 'toggle' },
				{ app => 'music', setting => 'toggle' },
			];
		}
		return FakeSettingsSelect->new($rows);
	};
	is(&subs::voice_command_app_find('email test'), 'email_test',
		'a plain target resolves the app key');
	is(&subs::voice_command_app_find('Anzuko'), 'anzupgo',
		'a sound-alike target resolves the app the ASR misspelled');
	is(&subs::voice_command_app_find('ends up go'), 'anzupgo',
		'a phrase mishearing resolves the same app');
	is(&subs::voice_command_app_find('zzz'), undef,
		'an unknown target is left to the Guide');

	local *subs::db_select = sub {
		my ($table, $fields, $where) = @_;
		return FakeSettingsSelect->new([
			{ app => 'anzupgo', setting => 'toggle' },
			{ app => 'anzupga', setting => 'toggle' },
		]) if ref $where eq 'HASH' && ($where->{'setting'} // '') eq 'toggle';
		return FakeSettingsSelect->new([]);
	};
	is(&subs::voice_command_app_find('Anzuko'), undef,
		'a tie between two sound-alikes is not guessed');
}

done_testing();

