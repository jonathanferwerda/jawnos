#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/TravelVoice.pm lib/JawnOS/Domain/MediaVoice.pm lib/JawnOS/Domain/DailyVoice.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Loader.pm
# covers:    the wave-2 fast-path hooks are installed and callable, and an
#           unanswered shape still falls through to the Guide.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}

require JawnOS::Domain::TravelVoice;
require JawnOS::Domain::MediaVoice;
require JawnOS::Domain::DailyVoice;

ok(defined &subs::voice_travel_answer, 'the travel resolver is callable');
ok(defined &subs::voice_media_answer, 'the media resolver is callable');
ok(defined &subs::voice_daily_answer, 'the daily resolver is callable');

ok(!&subs::voice_travel_answer('what is the weather tomorrow'), 'the travel resolver declines a weather question');
ok(!&subs::voice_media_answer('how far is home'), 'the media resolver declines a travel question');
ok(!&subs::voice_daily_answer('who did i see last week'), 'the daily resolver declines a recall question');

my $vf = module_source('lib/JawnOS/Domain/VoiceFunnel.pm');
like($vf, qr/&voice_travel_answer\(\$text, \$meta\)/, 'the fast path calls travel');
like($vf, qr/&voice_media_answer\(\$text, \$meta\)/, 'the fast path calls media');
like($vf, qr/&voice_daily_answer\(\$text, \$meta\)/, 'the fast path calls daily');

my $loader = do { local (@ARGV, $/) = ('lib/JawnOS/Domain/Loader.pm'); <> };
like($loader, qr/JawnOS::Domain::TravelVoice' for qw\(voice_travel_answer\)/, 'Loader indexes travel');
like($loader, qr/JawnOS::Domain::MediaVoice' for qw\(voice_media_answer\)/, 'Loader indexes media');
like($loader, qr/JawnOS::Domain::DailyVoice' for qw\([^)]*\bvoice_daily_answer\b/, 'Loader indexes daily');

done_testing;
