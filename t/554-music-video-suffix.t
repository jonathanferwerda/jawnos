# tests-for: perl/Music.pl
# covers:    %playable_suffix in perl/Music.pl lists m4v beside the browser-
#            decodable containers, and keeps the engine-only mkv, avi, mpg and
#            mpeg out until the library gate and the engine's audio path exist
#            (docs/music-video-engine-source.md §6). playable_name's four/three-
#            character tail lookup finds the listed suffixes and rejects the
#            unlisted ones. A source pin: perl/Music.pl boots a Mojo app, so this
#            test reads the initializer and evaluates the real sub body instead
#            of starting the service (the library walk itself is not booted).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use File::Slurp qw(read_file);

my $music = read_file("$FindBin::Bin/../perl/Music.pl");

# --- the initializer -------------------------------------------------------
my ($init) = $music =~ /^my %playable_suffix = .*?qw\/([^\/]*)\/;/m
	or BAIL_OUT('perl/Music.pl no longer has a %playable_suffix qw/.../ initializer');
my @suffix = split ' ', $init;
my %listed = map { $_ => 1 } @suffix;

for my $want (qw/m4v mp4 mov webm wmv flac mp3/) {
	ok($listed{$want}, "the playable list keeps $want");
}
for my $refuse (qw/mkv avi mpg mpeg/) {
	ok(!$listed{$refuse},
		"the playable list leaves engine-only $refuse out until slice 2's audio path exists");
}

# --- the lookup ------------------------------------------------------------
# Run the real body, not a paraphrase of it: the sub closes over the file's
# lexical %playable_suffix, so give the copy the list read from that file.
my ($sub) = $music =~ /^(sub playable_name\(\$name\) \{.*?^\})/ms
	or BAIL_OUT('perl/Music.pl no longer defines playable_name');

package PlayableProbe;
our %playable_suffix;
sub install { %playable_suffix = map { $_ => 1 } @_ }
sub install_from { install(@{ $_[0] }) }

package main;
PlayableProbe::install_from(\@suffix);
my $ok = eval "package PlayableProbe; use feature 'signatures'; no warnings 'experimental::signatures';\n$sub\n1;";
is($ok, 1, 'the playable_name body still compiles on its own') or diag($@);

for my $name (qw/movie.m4v movie.M4V trail.m4v.m4v/) {
	ok(PlayableProbe::playable_name($name), "$name is playable through the three-character tail");
}
# The four-character tail is the other half of the lookup and still covers its
# longer suffixes.
for my $name (qw/movie.webm movie.flac/) {
	ok(PlayableProbe::playable_name($name), "$name is playable through the four-character tail");
}
for my $name (qw/movie.avi movie.mkv movie.mpg movie.mpeg movie.MPEG movie.MKV/) {
	ok(!PlayableProbe::playable_name($name), "$name stays out of the library");
}

done_testing();
