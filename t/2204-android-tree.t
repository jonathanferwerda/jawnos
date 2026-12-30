# tests-for: android/
# covers:    the Android app tree moved into the jawnos monorepo under android/

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

sub slurp {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "$path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

ok(-f "$root/android/settings.gradle", 'android/ is a Gradle project in the tree');
like(slurp("$root/android/settings.gradle"), qr/include ':app', ':jawnos-shared'/,
	'settings.gradle includes the app and shared modules');
ok(-f "$root/android/AGENTS.md", 'the app guide lives at android/AGENTS.md');
ok(-f "$root/android/JAWNOS.md", 'the app change record lives at android/JAWNOS.md');
like(slurp("$root/android/LICENSE.md"), qr/^BSD 2-Clause License\b/m,
	'the app module is BSD-2-Clause');
unlike(slurp("$root/android/LICENSE.md"), qr/GPLv3 only/,
	'the app module no longer claims GPLv3 only');
like(slurp("$root/android/app/src/main/assets/licenses/NOTICE.md"), qr/BSD 2-Clause\s+License/,
	'the APK notice names the app licence');
ok(-f "$root/android/app/src/main/java/com/jawnos/app/JawnInstaller.java",
	'the clean-room installer is in the app source');
ok(-f "$root/android/scripts/where.pl", 'the Android locator lives with the app tree');
ok(-f "$root/docs/THIRD-PARTY.md" && slurp("$root/docs/THIRD-PARTY.md") =~ /`android\/` in this repository/,
	'the third-party notice records the android/ move');

done_testing();
