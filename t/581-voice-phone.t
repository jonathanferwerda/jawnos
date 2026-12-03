# tests-for: lib/JawnOS/Domain/DailyVoice.pm lib/JawnOS/Domain/Loader.pm perl/help/topics_devices.pl
# covers:    The daily voice resolver's phone answer (audit row 107). A handset is
#           the host named by an own_phone setting plus any remote_machines row
#           whose device is mobile, and its place is the newest continent fix filed
#           under that machine's signatorial, named by the nearest measured place
#           and timed with the house's when helper. With no fix it answers
#           presence only from remote_machines.server_time or
#           paired_devices.last_seen and never invents a location. Several
#           handsets decline unless one is named; a battery/number question and an
#           unrelated turn are left to the Guide; a house with no phone returns
#           undef. Several natural phrasings reach the same answer.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::Collection;
use JawnOSTest;
use Time::Local qw(timelocal);

require 'JawnOS/Domain/DailyVoice.pm';

{ package FakeQuery;
	sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) }
	sub hash   { return $_[0]->{'rows'}->[0] }
}

# A fixed clock: Tuesday, December 2 2025 at 15:00 UTC. The suite pins TZ=UTC.
my $now        = timelocal(0, 0, 15, 2, 11, 125) * 1000;
my $fix_ms     = timelocal(0, 0, 9,  2, 11, 125) * 1000;
my $presence_ms = timelocal(0, 0, 14, 2, 11, 125) * 1000;

local *subs::rightNow = sub { $now };

# The house helpers the resolver leans on, stubbed the way the other wave-2
# tests do so a row read is a real resolver read over fake rows.
local *subs::machine_hostname     = sub { 'house' };
local *subs::signatorial_designer = sub { 'aaaaaaaaaaaaaaaa' };
local *subs::format_name = sub {
	my ($name) = @_;
	$name = '' unless defined $name;
	$name =~ s/_/ /g;
	return join(' ', map { ucfirst } split / /, $name);
};
local *subs::_voice_funnel_when = sub {
	my ($ts) = @_;
	return '(no time)' unless defined $ts && $ts =~ /^\d{10,}$/;
	return 'Tuesday December 02, 2025 at 9:00 AM';
};

# The nearest measured place the fix resolves to. A test sets it before a turn.
my $near;
local *Manager::help_nearest_place = sub {
	my ($lat, $lon) = @_;
	return $near;
};

# ------------------------------------------------------------ fake rows
my (@machines, @settings, @fixes, @paired);
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	my @rows;
	if ($sql =~ /from\s+remote_machines/) {
		@rows = @machines;
	}
	elsif ($sql =~ /from\s+settings/) {
		@rows = @settings;
	}
	elsif ($sql =~ /from\s+continent/) {
		my $sig = defined $args[0] ? $args[0] : '';
		@rows = grep { ($_->{'signatorial'} // '') eq $sig } @fixes;
		@rows = sort { ($b->{'timestamp'} // 0) <=> ($a->{'timestamp'} // 0) } @rows;
		@rows = ($rows[0]) if @rows;
	}
	elsif ($sql =~ /from\s+paired_devices/) {
		# The resolver looks the presence up by the handset's host.
		my $name = defined $args[0] ? $args[0] : '';
		@rows = grep { !length($name) || ($_->{'name'} // '') eq $name } @paired;
		@rows = sort { ($b->{'last_seen'} // 0) <=> ($a->{'last_seen'} // 0) } @rows;
		@rows = ($rows[0]) if @rows;
	}
	return bless { rows => \@rows }, 'FakeQuery';
};

sub reset_rows {
	@machines = ();
	@settings = ();
	@fixes    = ();
	@paired   = ();
	$near     = undef;
}

sub one_phone {
	my ($sig, $host, $server_time) = @_;
	$sig  = '1111111111111111' unless defined $sig;
	$host = 'phone.jawnos.ca' unless defined $host;
	@machines = ({
		signatorial => $sig, hostname => $host, device => 'mobile',
		status => 'connected', connected => 'yes', server_time => ($server_time // ''),
	});
	@settings = ({ app => 'sim', value => '5551234567', device => $host });
}

# ============================================================ a place fix
reset_rows();
one_phone('1111111111111111', 'phone.jawnos.ca', '');
@fixes = ({
	signatorial => '1111111111111111',
	latitude => '49.2827', longitude => '-123.1207', timestamp => $fix_ms,
});
$near = { app => 'home', km => 0.05 };

foreach my $text ( "where's my phone", 'where is my phone', 'find my phone',
	'have you seen my phone', 'locate my phone' ) {
	my $r = &subs::voice_daily_answer($text, { chip_id => 'watch-a' });
	ok($r && $r->{'handled'}, '"' . $text . '" is answered');
	is($r->{'kind'}, 'phone', '"' . $text . '" names the phone kind');
	like($r->{'speech'}, qr/I last saw your phone at Home on /, '"' . $text . '" names the measured place');
	like($r->{'speech'}, qr/Tuesday December 02, 2025 at 9:00 AM/, '"' . $text . '" says when the fix was');
}

# A fix that is near no measured place is still honest: it is a place, but the
# house cannot name it.
reset_rows();
one_phone('1111111111111111', 'phone.jawnos.ca', '');
@fixes = ({ signatorial => '1111111111111111', latitude => '10.0', longitude => '20.0', timestamp => $fix_ms });
$near = undef;
{
	my $r = &subs::voice_daily_answer('where is my phone', { chip_id => 'watch-a' });
	ok($r && $r->{'handled'}, 'an unnamed place fix is still answered');
	like($r->{'speech'}, qr/report a place .* not one I can name/, 'the unnamed place is stated, not invented');
	unlike($r->{'speech'}, qr/has not reported a place/, 'an existing fix does not read as no place');
}

# ============================================================ presence only
reset_rows();
one_phone('1111111111111111', 'phone.jawnos.ca', $presence_ms);
{
	my $r = &subs::voice_daily_answer('where is my phone', { chip_id => 'watch-a' });
	ok($r && $r->{'handled'}, 'a phone with no fix is still answered');
	is($r->{'kind'}, 'phone', 'the presence answer names the phone kind');
	like($r->{'speech'}, qr/I last heard from your phone /, 'presence names when it was heard');
	like($r->{'speech'}, qr/it has not reported a place\./, 'presence says no place was reported');
	like($r->{'speech'}, qr/Tuesday December 02, 2025 at 9:00 AM/, 'the presence time is the house formatter');
}

# The paired device's last_seen is the fallback when the machine row has no
# server_time.
reset_rows();
one_phone('1111111111111111', 'phone.jawnos.ca', '');
@paired = ({ name => 'phone.jawnos.ca', kind => 'phone', last_seen => $presence_ms });
{
	my $r = &subs::voice_daily_answer('find my phone', { chip_id => 'watch-a' });
	ok($r && $r->{'handled'}, 'paired_devices.last_seen answers when the machine has no time');
	like($r->{'speech'}, qr/I last heard from your phone /, 'the paired presence is spoken');
}

# ============================================================ several phones
reset_rows();
@machines = (
	{ signatorial => '1111111111111111', hostname => 'pixel.jawnos.ca', device => 'mobile', status => 'connected', connected => 'yes', server_time => $presence_ms },
	{ signatorial => '2222222222222222', hostname => 'phone.jawnos.ca', device => 'mobile', status => 'connected', connected => 'yes', server_time => $presence_ms },
);
@settings = (
	{ app => 'sim',  value => '5551234567', device => 'pixel.jawnos.ca' },
	{ app => 'sim2', value => '5551234568', device => 'phone.jawnos.ca' },
);
{
	my $r = &subs::voice_daily_answer('where is my phone', { chip_id => 'watch-a' });
	ok(!defined $r, 'several handsets with no name are left to the Guide');
}

# Naming one handset by a distinctive part of its host answers for that one.
reset_rows();
@machines = (
	{ signatorial => '1111111111111111', hostname => 'pixel.jawnos.ca', device => 'mobile', status => 'connected', connected => 'yes', server_time => '' },
	{ signatorial => '2222222222222222', hostname => 'phone.jawnos.ca', device => 'mobile', status => 'connected', connected => 'yes', server_time => '' },
);
@settings = (
	{ app => 'sim',  value => '5551234567', device => 'pixel.jawnos.ca' },
	{ app => 'sim2', value => '5551234568', device => 'phone.jawnos.ca' },
);
@fixes = ({ signatorial => '1111111111111111', latitude => '49.2', longitude => '-123.1', timestamp => $fix_ms });
$near = { app => 'home', km => 0.05 };
{
	my $r = &subs::voice_daily_answer('where is my pixel phone', { chip_id => 'watch-a' });
	ok($r && $r->{'handled'}, 'naming one of several handsets answers');
	is($r->{'kind'}, 'phone', 'the named handset still names the phone kind');
	like($r->{'speech'}, qr/I last saw your phone at Home on /, 'the named handset uses its own fix');
}

# A phone and a tablet are not several phones when the person says "phone",
# and an own_phone row carrying a bare device class ('computer') is a line, not
# a phantom handset.
reset_rows();
@machines = (
	{ signatorial => '1111111111111111', hostname => 'Phone',  device => 'mobile', status => 'connected', connected => 'yes', server_time => $presence_ms },
	{ signatorial => '2222222222222222', hostname => 'Tablet', device => 'mobile', status => 'connected', connected => 'yes', server_time => $presence_ms },
);
@settings = (
	{ app => 'sim',  value => '5551234567', device => 'computer' },
	{ app => 'sim2', value => '5551234568', device => 'computer' },
);
@fixes = ({ signatorial => '1111111111111111', latitude => '49.2827', longitude => '-123.1207', timestamp => $fix_ms });
$near = { app => 'home', km => 0.05 };
{
	my $r = &subs::voice_daily_answer('where is my phone', { chip_id => 'watch-a' });
	ok($r && $r->{'handled'}, 'the phone is answered when a tablet is also on the mesh');
	like($r->{'speech'}, qr/I last saw your phone at Home on /, 'the phone uses its own fix, not the tablet');
	my $t = &subs::voice_daily_answer('where is my tablet', { chip_id => 'watch-a' });
	ok($t && $t->{'handled'}, 'the tablet is answered when named');
	like($t->{'speech'}, qr/I last heard from your phone /, 'the tablet answers from its own presence');
}

# ============================================================ unknown phone
reset_rows();
{
	ok(!defined &subs::voice_daily_answer('where is my phone', { chip_id => 'watch-a' }),
		'a house with no phone is left to the Guide');
}

# ============================================================ declines
reset_rows();
one_phone('1111111111111111', 'phone.jawnos.ca', $presence_ms);
@fixes = ({ signatorial => '1111111111111111', latitude => '49.2827', longitude => '-123.1207', timestamp => $fix_ms });
$near = { app => 'home', km => 0.05 };
foreach my $text ( "where's my phone battery", 'where is my phone number',
	'what time is it', 'where are my keys', 'find my phone charger' ) {
	ok(!defined &subs::voice_daily_answer($text, { chip_id => 'watch-a' }),
		'"' . $text . '" is not a phone-location question');
}

# ============================================================ the wiring
{
	require JawnOS::Domain::Loader;
	ok(&subs::provides('_daily_phone'), 'the phone resolver is registered in the domain loader');
	ok(&subs::provides('voice_daily_answer'), 'the daily answer is registered in the domain loader');
}

done_testing();
