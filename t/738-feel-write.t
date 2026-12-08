# tests-for: lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_health_app.pm
# covers:    The shared feeling writer files a pos=feel appointment with clamped
#            intensity/polarity and the subject person; its vocabulary matches
#            the controller the window validates with; and the voice brain calls
#            it directly, before the media-padlocked app-action bridge.

use strict;
use warnings;
no warnings 'once';
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(decode_json);

require "$FindBin::Bin/../lib/JawnOS/Domain/Feel.pm";

my $root = "$FindBin::Bin/..";

# ---------------------------------------------------------------- the write
my @wrote;
{
	no warnings 'redefine';
	local *Manager::appointment_writer = sub { my ($c, $a) = @_; push @wrote, $a; return { uuid => 'feel-1' }; };
	local *subs::setting_setter = sub { return 1 };
	local *subs::setting_grabber = sub { return '' };
	local *subs::rightNow = sub { 1_764_000_000_000 };
	local *subs::random_string_creator = sub { 'r' x ($_[0] || 11) };
	local *subs::unformat_name = sub { my $s = lc($_[0] // ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_+|_+$//g; return $s; };
	local *subs::health_person_app = sub { return ($_[0] // '') eq 'jon_ferwerda' ? 'jon_ferwerda' : ''; };
	local *subs::health_subject = sub { return 'jon_ferwerda' };

	my $r = &subs::health_feel_write(undef, {
		feeling => 'Tired and sore!', subtype => 'physical',
		intensity => 120, polarity => -5, source => 'voice',
		notes => 'I feel wiped', person => 'jon_ferwerda',
	});
	ok($r->{'ok'}, 'the writer reports ok');
	is(scalar @wrote, 1, 'one appointment is written');
	my $a = $wrote[0] || {};
	is($a->{'app'}, 'tired_and_sore', 'the feeling is slugged into its app');
	is($a->{'pos'}, 'feel', 'the appointment is a feel');
	is($a->{'source'}, 'voice', 'the source is kept');
	my $m = eval { decode_json($a->{'measures'}) } || [];
	is($m->[0]{'intensity'}, '60', 'an out-of-range intensity falls back');
	is($m->[0]{'polarity'}, '50', 'an out-of-range polarity falls back');
	my $d = eval { decode_json($a->{'data'}) } || {};
	is($d->{'subtype'}, 'physical', 'the subtype is kept');
	is($d->{'person'}, 'jon_ferwerda', 'the subject person is kept');
	is($r->{'appointment'}->{'feeling'}, 'tired_and_sore', 'the writer returns the feeling');
}
{
	no warnings 'redefine';
	local *Manager::appointment_writer = sub { return { uuid => 'feel-2' } };
	local *subs::setting_setter = sub { return 1 };
	local *subs::health_subject = sub { return '' };
	my $r = &subs::health_feel_write(undef, { feeling => '', intensity => 10 });
	ok(!$r->{'ok'}, 'a feeling with no name is refused');
	like($r->{'error'}, qr/name/, 'and says why');
}

# ------------------------------------------- the vocabulary matches the window
my $controller = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
my ($zone_src) = $controller =~ /our %health_zone_names = map \{ \$_ => 1 \} qw\((.*?)\);/s;
my @ctrl_zones = sort grep { length } split /\s+/, ($zone_src // '');
is_deeply([ sort keys %{ &subs::health_zone_names() } ], \@ctrl_zones,
	'the domain and controller zone lists agree');
my ($kind_src) = $controller =~ /our %health_kind_names = map \{ \$_ => 1 \} qw\((.*?)\);/s;
my @ctrl_kinds = sort grep { length } split /\s+/, ($kind_src // '');
is_deeply([ sort keys %{ &subs::health_kind_names() } ], \@ctrl_kinds,
	'the domain and controller kind lists agree');
is(&subs::health_zone_alias()->{'left_arm'}, 'upper_arm_left', 'the old arm zone maps to its part');

# --------------------------------------------- the voice brain calls the writer
my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
my $feel_at = index($ai, 'health_feel_write');
my $bridge_at = index($ai, '# The app-action bridge');
ok($feel_at >= 0, 'the voice brain names the writer');
ok($bridge_at >= 0 && $feel_at < $bridge_at,
	'and calls it before the media-padlocked app-action bridge');

done_testing();
