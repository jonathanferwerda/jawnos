# tests-for: public/js/manager/manager/11_lock_session.js perl/help/topics_features.pl
# covers:    A phone's Workspaces row opens the peer's Manager in the app's one
#            WebView, instead of telling the person to use the app they are
#            already in. The desktop still opens a real window through its
#            bridge, and a plain browser still gets the app-required message.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $js = read_file(repo_root() . '/public/js/manager/manager/11_lock_session.js');

like($js, qr/function jawnosAppSurface\(/, 'the app surface is named');
like($js, qr/window\.JawnAdmin \|\| window\.JawnAppStorage \|\| window\.JawnBiometricKey/,
	'the Android app is detected by the interfaces its activity injects');
like($js, qr/window\.JawnRemote\.open\(url\)/,
	'the phone opens the peer Manager in the app full-screen view');
like($js, qr/window\.location\.assign\(url\)/,
	'an older app falls back to loading it in place');
like($js, qr/mobile: \(typeof jawnosAppSurface == 'function' && jawnosAppSurface\(\) == 'mobile'\) \? 1 : 0/,
	'the app tells the peer route it is the installed app');
like($js, qr/if \(window\.JawnDesktop\) \{ return 'desktop'; \}/,
	'the desktop keeps its own window bridge');
like($js, qr/Open this in the JawnOS app/, 'a plain browser still gets the app explanation');

my $help = read_file(repo_root() . '/perl/help/topics_features.pl');
like($help, qr/On a phone, a machine/, 'the help names the phone path');
like($help, qr/Back returns to this house/, 'and the way back');

done_testing();
