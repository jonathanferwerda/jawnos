# tests-for: scripts/theme_texture_audit.pl perl/subroutines.pl
# covers:    the preset themes wear a material whose tint suits the scheme
#            beneath it. Warm paper and wood over a saturated cool scheme
#            (teal, green, blue, indigo) muddy it - Mint wore paper over
#            Green and yellowed - and a blue-grey cast over a saturated warm
#            scheme fights it. The audit groups each material by its tint
#            family (warm, coolcast, clear) and flags a fighting pairing;
#            this test runs it and pins the pairings it settled.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(decode_json);
use RepoSource;

my $root = repo_root();

my $json = `$^X "$root/scripts/theme_texture_audit.pl" --json 2>&1`;
is($?, 0, 'the theme texture audit passes on the preset themes')
	or diag($json);
my $report = eval { decode_json($json) } || {};
is($report->{clashes}, 0, 'no preset texture clashes with its colours')
	or diag($json);
ok(ref $report->{themes} eq 'ARRAY' && scalar @{ $report->{themes} } >= 15,
	'the audit reports every preset theme')
	or diag($json);

my %by_slug = map { $_->{slug} => $_ } @{ $report->{themes} // [] };

# the pairings the audit settled, and why they belong together
is($by_slug{mint}{texture}, 'fabric',
	'Mint wears woven linen, not the warm paper that yellowed its greens');
is($by_slug{mocha}{texture}, 'wood',
	'Mocha wears timber, whose warm grain belongs to its coffee colours');
is($by_slug{jawnfish}{texture}, 'soft',
	'Jawnfish wears the calm soft pane over its teal water');
is($by_slug{geek}{texture}, 'glass',
	'Geek wears CRT glass over its phosphor green');
is($by_slug{jawndows}{texture}, 'glass',
	'Jawndows wears clear glass, in the Aero spirit');

# and the rules themselves, applied to whatever the audit reports, so a
# future preset cannot dress warm over cool or cool-cast over warm
foreach my $row (@{ $report->{themes} // [] }) {
	my $hue = $row->{accent_hue} // 0;
	my $sat = $row->{accent_saturation} // 0;
	next unless $sat >= 0.35;
	if (($row->{family} // '') eq 'warm') {
		ok(!($hue >= 140 && $hue <= 265),
			"$row->{slug}: no warm $row->{texture} over its cool saturated accent (hue $hue)")
			or diag("$row->{slug} accent $row->{accent} sat $sat");
	}
	if (($row->{family} // '') eq 'coolcast') {
		ok(!($hue < 55 || $hue > 330),
			"$row->{slug}: no cool-cast $row->{texture} over its warm saturated accent (hue $hue)")
			or diag("$row->{slug} accent $row->{accent} sat $sat");
	}
}

done_testing();
