#!/usr/bin/perl
# The app module's clean-room state: original Java sources and resources, and
# the BSD-2 licence files. Run: perl scripts/t/clean-room.t
#
# The upstream-derived files were rewritten from the app's own APIs and
# behaviour. When the upstream v0.118.3 tag is present, this pins that the six
# resource files differ byte-for-byte and the three Java files stay well below
# the old similarity (line-set overlap under 30%).

use strict;
use warnings;

use FindBin ();
use Cwd qw(abs_path);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $repo = abs_path("$FindBin::Bin/../..");

sub slurp {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "$path: $!\n";
	binmode $fh;
	local $/;
	my $data = <$fh>;
	close $fh;
	return defined $data ? $data : '';
}

sub git_show {
	my ($spec) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, 'git', '-C', $repo, 'show', $spec);
	close $in;
	local $/;
	my $data = <$out> // '';
	my $error = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return (($? >> 8) == 0, $data, $error);
}

sub line_set {
	my ($text) = @_;
	my %lines;
	for my $line (split /\n/, $text) {
		$line =~ s/^\s+|\s+$//g;
		$lines{$line} = 1 if length $line;
	}
	return \%lines;
}

sub jaccard {
	my ($a, $b) = @_;
	my %union = (%$a, %$b);
	my $common = grep { $a->{$_} && $b->{$_} } keys %union;
	return keys(%union) ? $common / scalar(keys %union) : 0;
}

my $license = slurp("$repo/LICENSE.md");
like($license, qr/^BSD 2-Clause License\b/m, 'LICENSE.md is BSD 2-Clause');
unlike($license, qr/GPLv3 only/, 'LICENSE.md no longer claims GPLv3 only');

my $bsd_text = "$repo/app/src/main/assets/licenses/BSD-2-Clause.txt";
ok(-f $bsd_text, 'the APK carries BSD-2-Clause.txt');
like(slurp($bsd_text), qr/^BSD 2-Clause License\b/m, 'BSD-2-Clause.txt has the BSD 2-Clause text');

my $notice = slurp("$repo/app/src/main/assets/licenses/NOTICE.md");
like($notice, qr/BSD 2-Clause\s+License/, 'NOTICE.md names the app licence');
like($notice, qr/GPL-3\.0/, 'NOTICE.md keeps the GPL-3.0 notice for bundled runtime binaries');
unlike($notice, qr/derivative of Termux/, 'NOTICE.md no longer calls the APK a Termux derivative');
ok(-f "$repo/app/src/main/assets/licenses/GPL-3.0.txt", 'GPL-3.0.txt stays for piper/espeak');
ok(-f "$repo/app/src/main/assets/licenses/Apache-2.0.txt", 'Apache-2.0.txt stays for the AndroidX/Apache components');

my $about = slurp("$repo/app/src/main/java/com/jawnos/app/activities/SettingsActivity.java");
like($about, qr/BSD 2-Clause License/, 'the About text names the BSD 2-Clause licence');
unlike($about, qr/GNU GPL v3/, 'the About text no longer says GNU GPL v3');

my $upstream_tag = qx{git -C "$repo" rev-parse -q --verify refs/tags/v0.118.3 2>/dev/null};
my $has_upstream = length($upstream_tag // '') ? 1 : 0;

my @filesystem_sources = sort glob("$repo/jawnos-shared/src/main/java/com/jawnos/shared/file/filesystem/*.java");
is(scalar(@filesystem_sources), 2, 'the shared filesystem package holds only FileType and FileTypes');
for my $path (@filesystem_sources) {
	my $name = $path;
	$name =~ s{.*/}{};
	unlike(slurp($path), qr/Oracle|GNU General Public License|Classpath/,
		"$name is first-party, with no Oracle GPLv2-with-Classpath header");
}
my $shared_licence = slurp("$repo/jawnos-shared/LICENSE.md");
unlike($shared_licence, qr/GPLv2 only|ojluni/,
	'jawnos-shared/LICENSE.md has no GPLv2-with-Classpath exception');
SKIP: {
	skip 'upstream v0.118.3 tag not present', 15 unless $has_upstream;

	my @resources = (
		'app/src/main/res/drawable/ic_new_session.xml',
		'app/src/main/res/drawable/ic_service_notification.xml',
		'app/src/main/res/drawable/ic_foreground.xml',
		'app/src/main/res/drawable/banner.png',
		'app/src/main/res/layout/activity_settings.xml',
		'app/src/main/res/layout/preference_markdown_text.xml',
	);
	for my $path (@resources) {
		my ($ok, $old) = git_show("v0.118.3:$path");
		ok($ok, "upstream has $path");
		my $new = slurp("$repo/$path");
		isnt($new, $old, "$path is no longer byte-identical to upstream");
	}

	my @java = (
		['app/src/main/java/com/jawnos/app/JawnInstaller.java', 'app/src/main/java/com/termux/app/TermuxInstaller.java'],
		['app/src/main/java/com/jawnos/app/models/UserAction.java', 'app/src/main/java/com/termux/app/models/UserAction.java'],
		['app/src/main/java/com/jawnos/app/utils/CrashUtils.java', 'app/src/main/java/com/termux/app/utils/CrashUtils.java'],
	);
	for my $pair (@java) {
		my ($new_path, $old_path) = @$pair;
		my ($ok, $old) = git_show("v0.118.3:$old_path");
		next unless $ok;
		my $j = jaccard(line_set(slurp("$repo/$new_path")), line_set($old));
		cmp_ok($j, '<', 0.30, "$new_path line overlap with upstream is $j");
	}
}

done_testing();
