# tests-for: lib/JawnOS/Domain/GuideHealth.pm lib/JawnOS/Domain/HealthSymptom.pm lib/JawnOS/Domain/HealthLogic.pm lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/HealthVocabulary.pm lib/JawnOS/Domain/PrivacyFilter.pm lib/JawnOS/Domain/VoiceFunnel.pm
# covers:    package subs must not receive JSON::PP's prototype-($) encode_json
#            beside Mojo::JSON's prototype-less encode_json: loading a Domain
#            module after Mojo::JSON warned
#            "Prototype mismatch: sub subs::encode_json: ($) vs none"
#            (Feel.pm:12 and VoiceFunnel.pm:27 in the job 00000740 QA-box log).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my @json_pp_files = qw(
	GuideHealth HealthSymptom HealthLogic Feel HealthVocabulary PrivacyFilter
);
my @load = (@json_pp_files, 'VoiceFunnel');

for my $name (@json_pp_files) {
	my $src = read_file("$root/lib/JawnOS/Domain/$name.pm");
	like($src, qr/^use Mojo::JSON qw\(/m, "$name.pm imports its JSON helpers from Mojo::JSON");
	unlike($src, qr/^use JSON::PP qw\(/m, "$name.pm never exports JSON::PP helpers into package subs");
}

# Load Mojo::JSON's prototype-less encode_json first (the state every Manager
# process reaches through 320 Domain files), then load every module that used
# to export JSON::PP's version; the old order emitted a Prototype mismatch.
my $script = 'package subs; use Mojo::JSON qw(decode_json encode_json); '
	. join(' ', map { 'do "./lib/JawnOS/Domain/' . $_ . '.pm" or die $@;' } @load)
	. ' print "loaded\n";';
my $out = `cd '$root' && '$^X' -Ilib -e '$script' 2>&1`;
is($? >> 8, 0, 'the Domain modules load beside Mojo::JSON encode_json') or diag($out);
like($out, qr/loaded/, 'the probe ran');
unlike($out, qr/Prototype mismatch/, 'with no encode_json prototype mismatch');

done_testing();
