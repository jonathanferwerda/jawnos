# tests-for: lib/JawnOS/Sco/Client.pm
# covers:    The SCO gateway picks the nearby chirp IVR: a fresh direct `ivr`
#            neighbour is dialled when the Phone pane names nothing or another
#            machine, the pane's own spelling of the same origin is kept, and a
#            relayed or expired row never wins. The choice is logged once.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use File::Temp qw(tempdir);
use Time::HiRes ();

use RepoSource;
use JawnOSTest;
use lib repo_root() . '/lib';

use JawnOS::Sco::Client;

my $dir = tempdir(CLEANUP => 1);
my $neighbours = "$dir/chirp_neighbours.json";
local $ENV{'JAWNOS_CHIRP_NEIGHBOURS'} = $neighbours;

{ package NearbyRows;
  sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class; }
  sub hashes { return $_[0]->{'rows'}; }
}

my @roster = (
	{ signatorial => 'gw-sig',  ip => '10.0.0.5' },
	{ signatorial => 'far-sig', ip => '10.0.0.7' },
);

# The settings and roster the client reads, without the live house.
my %setting = (sco_port => '45701', sco_token => 'house-token');
my $stored = '';
local *subs::setting_grabber = sub {
	my ($request) = @_;
	return $setting{ $request->{'setting'} };
};
local *subs::misc_setting = sub { return undef };
local *subs::phone_ivr_grab = sub { return $stored };
local *subs::signatorial_designer = sub { return 'self-sig' };
local *subs::home = sub {
	my ($path) = @_;
	$path =~ s{^~}{$dir};
	return $path;
};
local *subs::db_select = sub {
	my ($table, $columns, $where) = @_;
	my @match = @roster;
	if (ref $where eq 'HASH' && %{$where}) {
		@match = grep {
			my $ok = 1;
			for my $key (keys %{$where}) {
				$ok = 0 if (($_->{$key} // '') ne ($where->{$key} // ''));
			}
			$ok;
		} @roster;
	}
	return NearbyRows->new(\@match);
};

my @log;
local *subs::log_writer = sub { push @log, @_ };
local %JawnOS::Sco::Client::NEARBY_LOGGED = ();

# A neighbour row, as the listener would write it. `now` is real time because
# the client asks chirp_neighbour_pick without a clock of its own.
sub neighbour {
	my ($signatorial, %opt) = @_;
	my $now = int(Time::HiRes::time() * 1000);
	my $origin = subs::chirp_short_id($signatorial);
	my $until = exists $opt{'until'} ? $opt{'until'} : $now + 15_000;
	my $direct = exists $opt{'direct_until'} ? $opt{'direct_until'} : $now + 15_000;
	subs::chirp_neighbour_write({
		$origin => {
			origin => $origin, name => $signatorial,
			roles => subs::chirp_role_mask('ivr'),
			state => 0, slot => 1, heard_at => $now,
			until => $until, direct_until => $direct,
			relayed => $opt{'relayed'} ? 1 : 0,
			quality => 7, near => $direct > $now ? 1 : 0,
		},
	}, $neighbours);
	return $origin;
}

sub fresh_log { @log = (); %JawnOS::Sco::Client::NEARBY_LOGGED = (); }

# --- nothing named: the nearby IVR is picked --------------------------------
fresh_log();
$stored = '';
neighbour('gw-sig');
my $first = JawnOS::Sco::Client->new();
ok($first->remote(), 'a nearby IVR is used when the pane names no machine');
is($first->where(), '10.0.0.5:45701', 'the nearby machine is dialled by its roster address');
is($first->machine(), 'gw-sig', 'and the roster signatorial is the machine');
is(scalar @log, 1, 'adopting the nearby IVR logs one line');
like($log[0], qr/^chirp: the IVR is nearby, using gw-sig$/, 'and the line names it');

my $again = JawnOS::Sco::Client->new();
is($again->machine(), 'gw-sig', 'the next request picks the same machine');
is(scalar @log, 1, 'without logging the same choice twice');

# --- the pane already names the nearby machine: keep it --------------------
fresh_log();
$stored = 'gw-sig';
my $kept = JawnOS::Sco::Client->new();
is($kept->machine(), 'gw-sig', 'a pane that already names the nearby IVR keeps it');
is($kept->where(), '10.0.0.5:45701', 'and dials the same address');
is(scalar @log, 0, 'with no change, so no log line');

# an older pane key is the ip of the same origin
fresh_log();
$stored = '10.0.0.5';
my $by_ip = JawnOS::Sco::Client->new();
is($by_ip->machine(), '10.0.0.5', 'a pane that names the nearby machine by ip keeps it');
is($by_ip->where(), '10.0.0.5:45701', 'and resolves to the same address');
is(scalar @log, 0, 'still no churn, still no log line');

# --- the pane names a different machine: the nearby IVR wins ---------------
fresh_log();
$stored = 'far-sig';
my $moved = JawnOS::Sco::Client->new();
is($moved->machine(), 'gw-sig', 'a different named machine yields to the nearby IVR');
is($moved->where(), '10.0.0.5:45701', 'and the nearby address is dialled');
is(scalar @log, 1, 'the change of choice logs one line');
like($log[0], qr/using gw-sig$/, 'naming the nearby machine');

# --- a relayed row is membership, not proximity -----------------------------
fresh_log();
$stored = '';
neighbour('gw-sig', relayed => 1, direct_until => 0);
my $relayed = JawnOS::Sco::Client->new();
ok(!$relayed->remote(), 'a relayed ivr member is not the nearby gateway');
is($relayed->machine(), '', 'and no machine is chosen from it');
is(scalar @log, 0, 'so nothing is logged');

# --- an expired direct row is gone ------------------------------------------
fresh_log();
$stored = '';
my $past = int(Time::HiRes::time() * 1000) - 5_000;
neighbour('gw-sig', until => $past, direct_until => $past);
my $expired = JawnOS::Sco::Client->new();
ok(!$expired->remote(), 'an expired ivr row is not the nearby gateway');
is($expired->machine(), '', 'and no machine is chosen from it');
is(scalar @log, 0, 'so nothing is logged');

# --- a direct neighbour with no roster row cannot be mapped ----------------
fresh_log();
$stored = '';
neighbour('stranger-sig');
my $stranger = JawnOS::Sco::Client->new();
ok(!$stranger->remote(), 'a direct ivr neighbour with no roster row is not dialled');
is($stranger->machine(), '', 'and no machine is invented for it');

done_testing();
