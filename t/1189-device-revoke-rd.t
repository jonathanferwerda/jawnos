# tests-for: public/js/manager/security/01_house_key.js public/js/manager/security.js public/js/manager/configure/02_remote_devices.js
# covers:    a device revoke asks for the fingerprint and is replayed, the
#           refusal does not blank the Security panel, and RD says when a
#           disconnect did not happen.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $house = read_file("$root/public/js/manager/security/01_house_key.js");
my $security = read_file("$root/public/js/manager/security.js");
my $rd = read_file("$root/public/js/manager/configure/02_remote_devices.js");

# The fingerprint replay used to be an allowlist, and device_revoke was not on
# it: the server's refusal was shown as a message and the revoke never ran.
like($house, qr{var guarded = /\^\\/manager\\/security\\//},
	'every Security action is replayed after the fingerprint');
like($house, qr/max_retries = 5/,
	'the local reader asks for five more reads after a refusal');
like($house, qr/function retryOrFinish\(/,
	'and re-arms instead of locking the person out');
unlike($house, qr{var guarded = /[^\n]*lockdown_unlock},
	'the incomplete allowlist is gone');

# A refusal has no html. Replacing the panel with it removes Security; the
# replay's answer is the one that carries the redrawn view.
like($security, qr/if \(response && response\.need_biometric\) \{ return; \}/,
	'a fingerprint refusal leaves the Security panel alone');
like($security, qr/if \(!response \|\| !response\.html\) \{/,
	'and only an answer with html redraws it');

# RD is a two-press control. Two seconds was too short to see the change and
# press again, and a failed POST used to leave the row with no word.
like($rd, qr/\}, 10000\);/, 'the RD arm holds for ten seconds');
like($rd, qr/error: failed/, 'a failed disconnect is reported');
like($rd, qr/response\.replace\(\/\\s\+\/g, ''\) !== 'ok'/,
	'a non-ok 200 is a failure, not a disconnect');

done_testing();
