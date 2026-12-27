# tests-for: perl/junderground.pl perl/Music.pl lib/JawnOS/Controller/manager_help.pm scripts/engine_clock_bridge.pl
# covers:    the Manager startup behind scripts/engine_clock_bridge.pl is
#            warning-free in package Manager: junderground.pl keeps JSON::PP
#            from exporting encode_json (no Exporter prototype mismatch with
#            Mojo::JSON), Music.pl reads stat fields with scalar $st[...]
#            instead of the @st slice sigil, and manager_help.pm interpolates
#            ${owner} before the possessive apostrophe.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $jg = read_file("$root/perl/junderground.pl");
my $music = read_file("$root/perl/Music.pl");
my $help = read_file("$root/lib/JawnOS/Controller/manager_help.pm");

# --- source pins ------------------------------------------------------------
like($jg, qr/^use JSON::PP \(\);/m,
	'junderground.pl imports JSON::PP without exporting into Manager');
unlike($jg, qr/^use JSON::PP;/m,
	'and never exports JSON::PP encode_json into package Manager');
like($jg, qr/JSON::PP::decode_json\(/, 'it calls JSON::PP::decode_json explicitly');

like($music, qr/\$st\[0\], \$st\[1\], \$st\[7\], \$st\[9\]/,
	'Music.pl reads the stat fields as scalars');
unlike($music, qr/\@st\[/, 'and uses no @st slice sigil');

like($help, qr/\$\{owner\}'s voice answers here\./,
	'manager_help.pm interpolates ${owner} before the possessive apostrophe');
unlike($help, qr/\$owner's voice answers here\./,
	'and has no old package separator in the owner gate sentence');

# --- behavioral: loading junderground into a Manager that already has
# Mojo::JSON's prototype-less encode_json must not warn ----------------------
my $probe = q{
package Manager;
use Mojo::JSON qw(encode_json);
do "./perl/junderground.pl" or die $@;
print "loaded\n";
};
my $out = `cd '$root' && '$^X' -e '$probe' 2>&1`;
is($? >> 8, 0, 'junderground.pl loads beside Mojo::JSON encode_json') or diag($out);
like($out, qr/loaded/, 'the probe ran');
unlike($out, qr/Prototype mismatch/, 'with no Exporter prototype mismatch');

# --- behavioral: Music.pl compiles without the @st slice warning ------------
my $compiled = `cd '$root' && '$^X' -c perl/Music.pl 2>&1`;
is($? >> 8, 0, 'perl/Music.pl compiles') or diag($compiled);
unlike($compiled, qr/Scalar value \@st\[/, 'with no @st scalar-value warning');
unlike($compiled, qr/Prototype mismatch/, 'and no encode_json prototype warning');

done_testing();
