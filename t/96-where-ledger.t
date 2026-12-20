# tests-for: scripts/where.pl lib/JawnOS/Routes/ perl/help/
# covers:    the lookup ledger: hits and misses, a flag lookup, a raw byte, the
#            miss leads, and the expensive modes priced in the same ledger

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root   = "$FindBin::Bin/..";
my $script = "$root/scripts/where.pl";

# The locator records every lookup in the live database. A test that runs it must
# not write into the house ledger; the one test that checks the row turns this off
# for itself and points JAWNOS_WHERE_DB at a fixture.
local $ENV{'JAWNOS_WHERE_LOG_OFF'} = 1;

sub where {
	my @args = @_;
	my $err  = gensym;
	my $pid  = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# --- every lookup is recorded, hit and miss --------------------------------
{
	my $dir = tempdir(CLEANUP => 1);
	my $db  = "$dir/where.db";
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table where_calls (uuid text, machine text, minute text, name text, hit int, hits int, context text, ost text, server_time text)');
	$dbh->do('create table where_feedback (uuid text, call_uuid text, machine text, minute text, name text, verdict text, selected text, found text, note text, ost text, server_time text)');
	$dbh->disconnect;

	local $ENV{'JAWNOS_WHERE_LOG_OFF'};
	delete $ENV{'JAWNOS_WHERE_LOG_OFF'};
	local $ENV{'JAWNOS_WHERE_DB'} = $db;

	where('jawnosAgentsPanel');
	where('no_such_helper_at_all');
	my ($right_code) = where('--report', 'jawnosAgentsPanel', 'right', '--at', 'public/js/manager/agents.js:10');
	is($right_code, 0, 'a right report is accepted');
	my ($wrong_code) = where('--report', 'no_such_helper_at_all', 'wrong', '--found', 'lib/JawnOS/Domain/Format.pm:140');
	is($wrong_code, 0, 'a wrong report is accepted');
	my ($miss_refused) = where('--report', 'miss_probe', 'miss');
	is($miss_refused, 2, 'a miss report without the place that worked is refused');
	my ($miss_code) = where('--report', 'miss_probe', 'miss', '--found', 'lib/JawnOS/Domain/Format.pm:140');
	is($miss_code, 0, 'a miss report with --found is accepted');

	my $check = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my $rows  = $check->selectall_arrayref('select name, hit, context from where_calls');
	my %by = map { $_->[0] => $_->[1] } @{$rows};
	my %context = map { $_->[0] => $_->[2] } @{$rows};
	like($context{'jawnosAgentsPanel'}, qr/"cwd"/, 'the lookup records the call context');
	is(scalar @{$rows}, 2, 'one row for the hit and one for the miss');
	is($by{'jawnosAgentsPanel'}, 1, 'the declaration is a hit');
	is($by{'no_such_helper_at_all'}, 0, 'the unknown name is a miss');

	my $feedback = $check->selectall_arrayref('select name, verdict, found, selected, call_uuid from where_feedback');
	$check->disconnect;
	my %fb = map { $_->[0] => $_ } @{$feedback};
	is($fb{'jawnosAgentsPanel'}[1], 'right', 'the right verdict is stored');
	is($fb{'no_such_helper_at_all'}[1], 'wrong', 'the wrong verdict is stored');
	like($fb{'no_such_helper_at_all'}[2], qr/Format\.pm:140/, 'with the place the agent actually found it');
	is($fb{'miss_probe'}[1], 'miss', 'the miss verdict is stored');
	is($fb{'jawnosAgentsPanel'}[3], 'public/js/manager/agents.js:10', 'the selected hit is stored');
	ok($fb{'jawnosAgentsPanel'}[4], 'and the call it refers to');
}

# --- a flag lookup is recorded by its pattern, not as a bare name -----------
{
	my $dir = tempdir(CLEANUP => 1);
	my $db  = "$dir/where.db";
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table where_calls (uuid text, machine text, minute text, name text, hit int, hits int, context text, ost text, server_time text)');
	$dbh->disconnect;

	local $ENV{'JAWNOS_WHERE_LOG_OFF'};
	delete $ENV{'JAWNOS_WHERE_LOG_OFF'};
	local $ENV{'JAWNOS_WHERE_DB'} = $db;

	where('--topics', 'no_such_topic_anywhere');

	my $check = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my ($row) = $check->selectrow_array('select name from where_calls');
	$check->disconnect;
	is($row, '--topics no_such_topic_anywhere',
		'a flag row carries the pattern, so the audit can tell it from a code name');
}

# --- a raw byte in the caller's command never reaches the ledger -----------
{
	my $dir = tempdir(CLEANUP => 1);
	my $db  = "$dir/where.db";
	require DBI;
	require Encode;
	require JSON::PP;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table where_calls (uuid text, machine text, minute text, name text, hit int, hits int, context text, ost text, server_time text)');
	$dbh->disconnect;

	local $ENV{'JAWNOS_WHERE_LOG_OFF'};
	delete $ENV{'JAWNOS_WHERE_LOG_OFF'};
	local $ENV{'JAWNOS_WHERE_DB'} = $db;

	# pack, not chr: a byte string with no UTF-8 flag, the way /proc hands a
	# command line back. One such byte in a ledger context is what made the
	# audit's JSON malformed and every Butler run fail.
	where('probe_' . pack('C', 0xC2) . '_name');

	my $check = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my ($name, $ctx) = $check->selectrow_array('select name, context from where_calls');
	$check->disconnect;
	ok(eval { JSON::PP->new->utf8->decode($ctx); 1 },
		'the context is valid UTF-8, so the audit can encode it as JSON');
	unlike($ctx, qr/\xC2(?![\x80-\xBF])/, 'and no lone 0xC2 byte survives');
	ok(eval { Encode::decode('UTF-8', $name, Encode::FB_CROAK()); 1 },
		'and so is the name column');
}

# --- a miss records the leads it printed -----------------------------------
{
	my $dir = tempdir(CLEANUP => 1);
	my $db  = "$dir/where.db";
	require DBI;
	require JSON::PP;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table where_calls (uuid text, machine text, minute text, name text, hit int, hits int, context text, ost text, server_time text)');
	$dbh->disconnect;

	local $ENV{'JAWNOS_WHERE_LOG_OFF'};
	delete $ENV{'JAWNOS_WHERE_LOG_OFF'};
	local $ENV{'JAWNOS_WHERE_DB'} = $db;

	where('advert_crew');
	where('xyzzy_plugh');

	my $check = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my $rows  = $check->selectall_arrayref('select name, context from where_calls', { Slice => {} });
	$check->disconnect;
	my %context = map { $_->{'name'} => JSON::PP->new->decode($_->{'context'}) } @{$rows};
	ok(ref $context{'advert_crew'}{'near'} eq 'ARRAY',
		'a miss records the leads it printed, so the audit can follow them');
	ok((grep { $_ eq 'advert_get' } @{ $context{'advert_crew'}{'near'} }),
		'including the name that was most likely meant');
	ok(!exists $context{'xyzzy_plugh'}{'near'},
		'and a miss with no lead records no near key at all');
}

# --- the expensive modes are priced in the same ledger ---------------------
{
	my $dir = tempdir(CLEANUP => 1);
	my $db  = "$dir/where.db";
	require DBI;
	require JSON::PP;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table where_calls (uuid text, machine text, minute text, name text, hit int, hits int, context text, ost text, server_time text)');
	$dbh->do('create table where_feedback (uuid text, call_uuid text, machine text, minute text, name text, verdict text, selected text, found text, note text, ost text, server_time text)');
	$dbh->disconnect;

	local $ENV{'JAWNOS_WHERE_LOG_OFF'};
	delete $ENV{'JAWNOS_WHERE_LOG_OFF'};
	local $ENV{'JAWNOS_WHERE_DB'} = $db;

	my ($code, $out) = where('--topics', 'gallery');
	is($code, 0, 'a topics filter runs with the ledger on');
	my ($outline_code) = where('--outline', 'templates/apps/gallery.html.ep');
	is($outline_code, 0, 'an outline runs with the ledger on');

	my $check = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my $rows = $check->selectall_arrayref('select name, context from where_calls order by name');
	$check->disconnect;
	is(scalar @{$rows}, 2, 'one row per invocation, not one per line');

	my %context = map { $_->[0] => JSON::PP->new->decode($_->[1]) } @{$rows};
	is($context{'--topics gallery'}{'mode'}, 'topics', 'the topics mode is recorded');
	is($context{'--topics gallery'}{'out_bytes'}, length($out), 'with the bytes it printed');
	cmp_ok($context{'--topics gallery'}{'out_bytes'}, '>', 0, 'and the count is positive');
	is($context{'--outline templates/apps/gallery.html.ep'}{'mode'}, 'outline',
		'the outline mode is recorded, named by the file it read');
	cmp_ok($context{'--outline templates/apps/gallery.html.ep'}{'out_bytes'}, '>', 0,
		'with its bytes too');
}

# --- agent vs human attribution ------------------------------------------
{
	my $dir = tempdir(CLEANUP => 1);
	my $db  = "$dir/where.db";
	require DBI;
	require JSON::PP;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table where_calls (uuid text, machine text, minute text, name text, hit int, hits int, context text, ost text, server_time text)');
	$dbh->disconnect;

	local $ENV{'JAWNOS_WHERE_LOG_OFF'};
	delete $ENV{'JAWNOS_WHERE_LOG_OFF'};
	local $ENV{'JAWNOS_WHERE_DB'} = $db;
	local $ENV{'JAWNOS_AGENT'};
	delete $ENV{'JAWNOS_AGENT'};
	local $ENV{'JAWNOS_ORIGIN'} = 'human';
	local $ENV{'TERM_PROGRAM'};
	delete $ENV{'TERM_PROGRAM'};
	local $ENV{'TERM'} = 'xterm-256color';

	where('jawnosAgentsPanel');

	local $ENV{'JAWNOS_ORIGIN'};
	delete $ENV{'JAWNOS_ORIGIN'};
	$ENV{'JAWNOS_AGENT'} = 'mcp:zed';
	where('jawnosAgentsPanel');

	my $check = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my $rows  = $check->selectall_arrayref('select context from where_calls order by rowid');
	$check->disconnect;
	my $human = JSON::PP->new->decode($rows->[0][0]);
	my $agent = JSON::PP->new->decode($rows->[1][0]);
	is($human->{'origin'}, 'human', 'a terminal call with no agent env is recorded as human');
	is($human->{'agent'}, '', 'with no agent name');
	is($agent->{'origin'}, 'agent', 'JAWNOS_AGENT marks the call as an agent');
	is($agent->{'agent'}, 'mcp:zed', 'and names which agent made it');
	is($agent->{'mode'}, 'name', 'while keeping the lookup context');
}

# --- the editor's remote shell wrapper is credited to the agent -------------
# Zed over SSH runs commands through `/bin/sh -i -c exec </dev/null ...` under
# sshd-session; the editor process is on the client, so the shell's own command
# line is what identifies it.
{
	my $dir = tempdir(CLEANUP => 1);
	my $db  = "$dir/where.db";
	require DBI;
	require JSON::PP;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table where_calls (uuid text, machine text, minute text, name text, hit int, hits int, context text, ost text, server_time text)');
	$dbh->disconnect;

	local $ENV{'JAWNOS_WHERE_LOG_OFF'};
	delete $ENV{'JAWNOS_WHERE_LOG_OFF'};
	local $ENV{'JAWNOS_WHERE_DB'} = $db;
	local $ENV{'JAWNOS_AGENT'};
	delete $ENV{'JAWNOS_AGENT'};
	local $ENV{'JAWNOS_ORIGIN'};
	delete $ENV{'JAWNOS_ORIGIN'};
	local $ENV{'TERM_PROGRAM'};
	delete $ENV{'TERM_PROGRAM'};
	local $ENV{'TERM'} = 'zed';

	my $pid = open3(my $in, my $out, my $err, '/bin/sh', '-i', '-c',
		'exec </dev/null; ' . $^X . ' ' . $script . ' jawnosAgentsPanel');
	close $in;
	local $/;
	<$out>;
	<$err>;
	waitpid($pid, 0);

	my $check = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	my ($ctx) = $check->selectrow_array('select context from where_calls');
	$check->disconnect;
	my $c = JSON::PP->new->decode($ctx // '{}');
	is($c->{'origin'}, 'agent', 'the remote terminal wrapper is recorded as an agent');
	is($c->{'agent'}, 'zed', 'and named zed');
}

done_testing();
