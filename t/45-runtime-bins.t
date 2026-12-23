# tests-for: scripts/app_build.pl scripts/app_release.pl
# covers:    M5 (docs/roadmap-handoff.md): targetSdk 36 stops the app exec'ing a file it wrote into its own data dir, so th...

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Copy qw(copy);
use Cwd qw(abs_path);
use IO::Socket::INET;

# A loopback embedder that answers /api/version, so the release's daemon probe
# is hermetic: the tests never need (or touch) the machine's real ollama.
my $embed_listen = IO::Socket::INET->new(
	LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp',
	Listen => 8, ReuseAddr => 1) or die "cannot listen for the embed probe: $!";
my $embed_url = 'http://127.0.0.1:' . $embed_listen->sockport . '/api/embed';
my $embed_pid = fork();
die "cannot fork the embed stub: $!" unless defined $embed_pid;
if (!$embed_pid) {
	while (my $c = $embed_listen->accept) {
		my $line = <$c>;
		$line = <$c> while defined $line && $line !~ /^\r?\n$/;
		print $c "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
			. "Connection: close\r\n\r\n{\"version\":\"test\"}";
		close $c;
	}
	exit 0;
}
END { kill 'TERM', $embed_pid if $embed_pid && $embed_pid > 0 }

# M5 (docs/roadmap-handoff.md): targetSdk 36 stops the app exec'ing a file it
# wrote into its own data dir, so the runtime's executables ship as native
# libraries and the APK carries assets/runtime-bins.txt: one line per entry,
# three tab-separated fields,
#
#     <prefix-relative path>\tfile\t<slug>
#     <prefix-relative path>\tlink\t<target>
#
# scripts/app_build.pl must copy the manifest produced under
# releases/native-bins/ into the APK's assets and pass -PjawnNativeBins=<dir>
# to gradle. The Java reader (JawnRuntimeBins) runs on the device, so this pins
# the build half and the format the reader is handed.
#
# It also starts the app's semantic index refresh after staging. Landing the app
# is a plain `git push fork jawnos` and no house coordinator follows it, so
# without this the index sits on the previous tip (`--if-due` then rebuilds on
# the next manual run). Best effort: the APK is already staged, so a missing
# script, a down embed daemon or a failed embed must not fail the release.

my $real_build = abs_path("$FindBin::Bin/../scripts/app_build.pl");

sub slurp {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "$path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

sub spew {
	my ($path, $text) = @_;
	make_path($1) if $path =~ m{^(.*)/[^/]+$};
	open(my $fh, '>', $path) or die "$path: $!";
	print $fh $text;
	close $fh;
}

sub shq {
	my ($text) = @_;
	$text =~ s/'/'\\''/g;
	return "'$text'";
}

sub slurp_or_empty {
	my ($path) = @_;
	return '' unless -f $path;
	return slurp($path);
}

# The refresh is detached, so its line lands after app_build has returned.
sub wait_for_steps {
	my ($path, $re, $seconds) = @_;
	my $deadline = time + $seconds;
	while (time <= $deadline) {
		my $text = slurp_or_empty($path);
		return $text if $text =~ $re;
		select(undef, undef, undef, 0.05);
	}
	return slurp_or_empty($path);
}

# A throwaway tree that looks enough like the repo for app_build.pl: the copied
# script resolves $root from its own location, so releases/ and the fake
# app_release.pl stay inside the temp dir (the real releases/ is never touched).
sub fake_tree {
	my ($manifest, $with_bins, $opt) = @_;
	$opt ||= {};
	my $tmp  = tempdir(CLEANUP => 1);
	my $tree = "$tmp/tree";
	my $app  = "$tmp/app";
	make_path("$tree/scripts", "$app/app/src/main/assets");

	copy($real_build, "$tree/scripts/app_build.pl")
		or die "copy app_build.pl: $!";
	# A stand-in Android engine builder: logs its arguments and stages the two
	# libjawn_*.so files into the --out-dir it is given.
	if ($opt->{'engine'}) {
		make_path("$tree/engine");
		spew("$tree/engine/Cargo.toml", "[package]\nname = \"fixture\"\n");
		my $engine_log = shq("$tmp/engine");
		spew("$tree/scripts/build_engine.pl", <<"ENG");
#!/usr/bin/perl
use File::Path qw(make_path);
open(my \$fh, '>>', $engine_log) or exit 1;
print {\$fh} join(' ', \@ARGV), "\\n";
my \$out_dir;
for (my \$i = 0; \$i < \@ARGV; \$i++) {
	\$out_dir = \$ARGV[\$i + 1] if \$ARGV[\$i] eq '--out-dir';
}
exit 3 unless defined \$out_dir;
make_path("\$out_dir/arm64-v8a");
for my \$name (qw(libjawn_audio.so libjawn_ui.so)) {
	open(my \$out, '>', "\$out_dir/arm64-v8a/\$name") or exit 1;
	print {\$out} "fixture";
}
exit 0;
ENG
		chmod 0755, "$tree/scripts/build_engine.pl";
	}
	if ($opt->{'part'}) {
		my $part_log = shq("$tmp/part");
		spew("$tree/scripts/runtime_engine_part.pl",
			"#!/usr/bin/perl\n"
				. "open(my \$fh, '>>', $part_log) or exit 1;\n"
				. "print \$fh join(' ', \@ARGV), \"\\n\";\n"
				. "exit 0;\n");
	}
	# Both steps append their name here, so the test can pin the order: the APK
	# is staged before the index is touched.
	my $steps = shq("$tmp/steps");
	spew("$tree/scripts/app_release.pl",
		"#!/usr/bin/perl\n"
			. "print \"staged\\n\";\n"
			. "open(my \$fh, '>>', $steps) or exit 1;\n"
			. "print \$fh \"staged\\n\";\n"
			. "exit 0;\n");
	# The app's own index lives in the app repo, beside app/build.gradle.
	if ($opt->{'index'}) {
		my $exit = $opt->{'index'} eq 'fail' ? 3 : 0;
		make_path("$app/scripts");
		spew("$app/scripts/code_index.pl",
			"#!/usr/bin/perl\n"
				. "open(my \$fh, '>>', $steps) or exit 1;\n"
				. "print \$fh 'index ' . join(' ', \@ARGV) . \"\\n\";\n"
				. ($opt->{'index'} eq 'skip' ? "print '{\"ok\":1,\"skipped\":1}' . \"\\n\";\n" : '')
				. "exit $exit;\n");
	}
	spew("$app/app/build.gradle",
		"android {\n    defaultConfig {\n        versionCode 7\n        versionName \"9.9.9\"\n    }\n}\n");
	spew("$app/app/src/main/assets/runtime-bins.txt", "placeholder\n");

	# The tree has the key when the test says so. A release build without it is
	# refused, so --release writes one too. With the key present, release is the
	# default; --debug is the deliberate way back to the dev variant.
	my $keystore = $opt->{'keystore'} || $opt->{'release'};
	my $release  = $opt->{'debug'} ? 0 : ($keystore ? 1 : 0);

	my $args_file = "$tmp/gradle-args";
	my $flavour   = $release ? 'release' : 'debug';
	my $apk_dir   = "$app/app/build/outputs/apk/$flavour";
	if ($keystore) {
		spew("$app/keystore.properties",
			"storeFile=$tmp/release.jks\n"
			. "storePassword=testpass\n"
			. "keyAlias=jawnos\n"
			. "keyPassword=testpass\n");
		spew("$tmp/release.jks", "not a real keystore\n");
	}
	# runtime => 1 makes a real zip carrying the entries the release check
	# reads; otherwise the artefact is a placeholder text file.
	my $artefact = $opt->{'runtime'}
		? "cd " . shq($apk_dir) . " && mkdir -p lib/arm64-v8a assets"
			. " && printf x > lib/arm64-v8a/libbin_perl.so"
			. " && printf 'bin/perl\\tfile\\tbin_perl\\n' > assets/runtime-bins.txt"
			. " && zip -q -r universal.apk lib assets"
		: "printf 'apk' > " . shq("$apk_dir/universal.apk");
	spew("$app/gradlew",
		"#!/bin/sh\n"
		. "printf '%s\\n' \"\$@\" > " . shq($args_file) . "\n"
		. "mkdir -p " . shq($apk_dir) . "\n"
		. "$artefact\n");
	chmod 0755, "$app/gradlew";

	my $sdk = "$tmp/sdk";
	my $jdk = "$tmp/jdk";
	make_path($sdk, "$jdk/bin", "$sdk/build-tools/99.0.0");
	spew("$jdk/bin/java", "#!/bin/sh\nexit 0\n");
	chmod 0755, "$jdk/bin/java";

	# The release key's certificate and the certificate the fake build's APK
	# carries. They differ so a debug-signed artifact is recognisably not the
	# app's identity.
	my $release_hex = '3ec2a6577005414aa579164f9697dfc89c37c4a9cbcac1af25ff9bd397a3f86f';
	my $debug_hex   = 'b6da01480eefd5fbf2cd3771b8d1021ec791304bdd6c4bf41d3faabad48ee5e1';
	my $signer      = $opt->{'signer'} || 'match';
	my $apk_hex     = $signer eq 'mismatch' ? $debug_hex : $release_hex;
	spew("$jdk/bin/keytool",
		"#!/bin/sh\ncat <<'EOT'\nCertificate fingerprints:\n\t SHA256: "
			. join(':', map { uc } ($release_hex =~ /../g))
			. "\nEOT\nexit 0\n");
	chmod 0755, "$jdk/bin/keytool";
	spew("$sdk/build-tools/99.0.0/apksigner",
		$signer eq 'unsigned'
			? "#!/bin/sh\necho 'DOES NOT VERIFY' >&2\nexit 1\n"
			: "#!/bin/sh\ncat <<'EOT'\nSigner #1 certificate DN: CN=JawnOS\n"
				. "Signer #1 certificate SHA-256 digest: $apk_hex\nEOT\nexit 0\n");
	chmod 0755, "$sdk/build-tools/99.0.0/apksigner";

	if ($with_bins) {
		make_path("$tree/releases/native-bins");
		spew("$tree/releases/native-bins/runtime-bins.txt", $manifest);
	}

	my $out;
	{
		local $ENV{'JAVA_HOME'}        = $jdk;
		local $ENV{'ANDROID_SDK_ROOT'} = $sdk;
		# The index probe and the daemon start are pinned here: a live loopback
		# stub by default, and a PATH whose sudo is the test's own.
		local $ENV{'JAWNOS_OLLAMA_URL'} = $opt->{'embed_url'} // $embed_url;
		local $ENV{'JAWNOS_EMBED_START_WAIT'} = $opt->{'embed_wait'}
			if defined $opt->{'embed_wait'};
		local $ENV{'PATH'} = $opt->{'path_prepend'} . ':' . $ENV{'PATH'}
			if defined $opt->{'path_prepend'};
		my @args = ('--repo', $app);
		push @args, '--release' if $opt->{'release'};
		push @args, '--debug'   if $opt->{'debug'};
		push @args, @{ $opt->{'args'} } if ref $opt->{'args'} eq 'ARRAY';
		my $argv = join ' ', map { shq($_) } @args;
		$out = qx{$^X '$tree/scripts/app_build.pl' $argv 2>&1};
	}
	my $code = $? >> 8;

	return {
		tmp    => $tmp,
		tree   => $tree,
		app    => $app,
		asset  => "$app/app/src/main/assets/runtime-bins.txt",
		args   => (-f $args_file ? slurp($args_file) : ''),
		code   => $code,
		output => $out,
	};
}

my $manifest = "bin/perl\tfile\tbin_perl\n"
	. "bin/applets\tfile\tbin_applets\n"
	. "libexec/git-core\tlink\tbin/git\n";

my $r = fake_tree($manifest, 1);
my $bins_dir = abs_path("$r->{tree}/releases/native-bins");
is($r->{code}, 0, 'a build with releases/native-bins/ succeeds') or diag($r->{output});
is(slurp($r->{asset}), $manifest,
	'the manifest is copied verbatim over the checked-in placeholder');
like($r->{args}, qr/^-PjawnNativeBins=\Q$bins_dir\E$/m,
	"gradle is told where the native binaries live");

# The APK ships this tree's Android engines: app_build runs the Android engine
# builder into the app's jniLibs before gradle. --no-engine skips it.
my $eng = fake_tree($manifest, 1, { engine => 1 });
is($eng->{code}, 0, 'a build with the engine source succeeds') or diag($eng->{output});
like($eng->{output}, qr/building Android engine libs/, 'it runs the Android engine builder');
like(slurp_or_empty("$eng->{tmp}/engine"), qr/^--android --out-dir .*app\/src\/main\/jniLibs/m,
	'with --android into the app jniLibs');
ok(-f "$eng->{app}/app/src/main/jniLibs/arm64-v8a/libjawn_audio.so",
	'staging libjawn_audio.so');
ok(-f "$eng->{app}/app/src/main/jniLibs/arm64-v8a/libjawn_ui.so",
	'and libjawn_ui.so');

my $withpart = fake_tree($manifest, 1, { engine => 1, part => 1 });
is($withpart->{code}, 0, 'a build with the engine part script succeeds') or diag($withpart->{output});
like(slurp_or_empty("$withpart->{tmp}/part"), qr/--so-dir .*jniLibs.*--app-repo/,
	'and builds the engine runtime part for the app');

my $noeng = fake_tree($manifest, 1, { engine => 1, args => ['--no-engine'] });
is($noeng->{code}, 0, '--no-engine skips the engine rebuild') or diag($noeng->{output});
ok(!-e "$noeng->{tmp}/engine", 'and never runs the engine builder');

# The daemon check runs before the refresh starts: a loopback endpoint that is
# down is started through ollama.service, a remote hub is the caller's, and the
# release ends cleanly either way.
my $stub = tempdir(CLEANUP => 1);
my $sudo_log = "$stub/sudo.log";
spew("$stub/bin/sudo", "#!/bin/sh\nprintf '%s\\n' \"\$*\" >> " . shq($sudo_log) . "\nexit 0\n");
chmod 0755, "$stub/bin/sudo";

my $dead = fake_tree($manifest, 1, {
	index => 1, embed_url => 'http://127.0.0.1:9/api/embed', embed_wait => 0,
	path_prepend => "$stub/bin" });
is($dead->{code}, 0, 'a down embed daemon does not fail the release') or diag($dead->{output});
like(slurp_or_empty($sudo_log), qr/systemctl start ollama/,
	'and app_build starts the local daemon');
like($dead->{output}, qr/did not answer/, 'a daemon that never answers is reported');
like($dead->{output}, qr/code index was not refreshed/, 'and the refresh is skipped');
is(slurp_or_empty("$dead->{tmp}/steps"), "staged\n", 'no index child was started');

my $started = () = split /\n/, slurp_or_empty($sudo_log);
my $remote = fake_tree($manifest, 1, {
	index => 1, embed_url => 'http://192.0.2.1:11434/api/embed', embed_wait => 0,
	path_prepend => "$stub/bin" });
is($remote->{code}, 0, 'a down remote endpoint does not fail the release') or diag($remote->{output});
like($remote->{output}, qr/is not one this machine starts/,
	'and app_build does not start a daemon for a remote hub');
my $after_remote = () = split /\n/, slurp_or_empty($sudo_log);
is($after_remote, $started, 'no start attempt for the remote endpoint');

# --index-only is the person asking for the index: no embedder is a failure.
my $only_down = fake_tree($manifest, 1, {
	index => 1, args => ['--index-only'], embed_url => 'http://127.0.0.1:9/api/embed',
	embed_wait => 0, path_prepend => "$stub/bin" });
isnt($only_down->{code}, 0, '--index-only fails when the embedder is down');
like($only_down->{output}, qr/code index was not refreshed/, 'and says the index was left alone');
is(slurp_or_empty("$only_down->{tmp}/steps"), '', 'and runs no index step');

# The app index follows the build, but it must not hold the release: app_build
# starts the refresh and returns, so the APK is staged while the index catches up.
my $idx = fake_tree($manifest, 1, { index => 1 });
is($idx->{code}, 0, 'a build with the app index script succeeds') or diag($idx->{output});
my $steps = wait_for_steps("$idx->{tmp}/steps", qr/index --build --if-due/, 10);
is($steps, "staged\nindex --build --if-due\n",
	'the index is refreshed after the APK is staged, in the background');
like($idx->{output}, qr/code index refresh started in the background/,
	'says the refresh is detached');
like($idx->{output}, qr{log: \Q$idx->{app}\E/run/code_index\.log},
	'and names the log the refresh writes');

# --no-index leaves the index alone (a release that is only a rebuild).
my $skip = fake_tree($manifest, 1, { index => 1, args => ['--no-index'] });
is($skip->{code}, 0, '--no-index still builds') or diag($skip->{output});
is(slurp_or_empty("$skip->{tmp}/steps"), "staged\n", '--no-index starts no index refresh');
like($skip->{output}, qr/--no-index: the code index was not refreshed/,
	'and says the index was left alone');

# --index-only refreshes without bumping or building: the one-liner for a
# by-hand gradlew build, which app_build never sees.
my $only = fake_tree($manifest, 1, { index => 1, args => ['--index-only'] });
is($only->{code}, 0, '--index-only runs the index on its own') or diag($only->{output});
is(slurp("$only->{tmp}/steps"), "index --build --if-due\n", 'only the index step ran');
like(slurp("$only->{app}/app/build.gradle"), qr/versionCode 7\b/, '--index-only does not bump');
like($only->{output}, qr/refreshing the code index/, 'and says it is refreshing');

# An app checkout without the locator scripts is a valid build too: say so, do
# not fail.
is($r->{code}, 0, 'a tree without the index script still builds');
like($r->{output}, qr/code index was not refreshed/, 'and says the index was left alone');

# A dead embedding endpoint or a broken index must not sink a staged release:
# the failure belongs to the background child, never to the APK.
my $badidx = fake_tree($manifest, 1, { index => 'fail' });
is($badidx->{code}, 0, 'a failed index refresh does not fail the build')
	or diag($badidx->{output});
like($badidx->{output}, qr/code index refresh started in the background/,
	'it is the background child that fails, not the release');
like($badidx->{output}, qr/^next: commit/m, 'the release instructions still print');

# A no-op refresh is the child's own --if-due skip; the release does not wait
# for the answer, so it lands in the log the output names.
my $skipidx = fake_tree($manifest, 1, { index => 'skip' });
is($skipidx->{code}, 0, 'a skipped index refresh does not fail the build');
my $skip_log = wait_for_steps("$skipidx->{app}/run/code_index.log", qr/"skipped":1/, 10);
like($skip_log, qr/"skipped":1/, 'and the log says the index was already current');

# Pin the format the Java reader depends on.
my @lines = grep { length } split /\n/, $manifest;
is(scalar @lines, 3, 'the fixture describes three entries');
for my $line (@lines) {
	my @fields = split /\t/, $line, -1;
	is(scalar @fields, 3, "a manifest line has three tab-separated fields: $line");
	ok($fields[1] eq 'file' || $fields[1] eq 'link',
		"the middle field is file or link: $line");
	ok(length $fields[0] && $fields[0] !~ m{^/},
		"the first field is a prefix-relative path: $line");
}

# The writer may legitimately produce an empty file; the reader must accept it.
my $empty = fake_tree('', 1);
is($empty->{code}, 0, 'an empty manifest still builds') or diag($empty->{output});
is(slurp($empty->{asset}), '', 'an empty manifest copies as an empty asset');

# A machine that has not produced native bins must not fail, and must not
# invent the property.
my $absent = fake_tree('', 0);
is($absent->{code}, 0, 'a build without releases/native-bins/ still succeeds')
	or diag($absent->{output});
unlike($absent->{args}, qr/-PjawnNativeBins=/,
	'no -PjawnNativeBins property when the directory is absent');
is(slurp($absent->{asset}), "placeholder\n",
	'the checked-in placeholder is left alone when there is nothing to copy');

# A release APK without the runtime is a phone that cannot start: 0.118.294
# was staged with no libbin_* at all, so every files/usr/bin symlink on every
# install pointed into nothing and the tree never started. Both shapes are
# refused now - the missing input directory, and an artifact that came back
# without the runtime.
my $nobins = fake_tree($manifest, 0, { release => 1 });
isnt($nobins->{code}, 0, 'a release build with no releases/native-bins is refused');
like($nobins->{output}, qr/native-bins/, 'and the refusal names the missing directory');

my $limbless = fake_tree($manifest, 1, { release => 1 });
isnt($limbless->{code}, 0, 'a release APK with no runtime in it is refused');
like($limbless->{output}, qr/libbin_perl\.so/, 'and the refusal names the missing library');
unlike($limbless->{output}, qr/^staged$/m, 'the staging step never ran');

# The app key is the identity, not just "a signature". 0.118.296 was built with
# the dev keystore, staged and published, and every phone that already ran a
# release build refused it with SIGNATURE_MISMATCH - so a tree holding the key
# builds the release by default, and the artifact's certificate is compared
# against the keystore's before anything is staged.
my $signed = fake_tree($manifest, 1, { keystore => 1, runtime => 1 });
is($signed->{code}, 0, 'a tree with the key builds and stages without being told')
	or diag($signed->{output});
like($signed->{args}, qr/^:app:assembleRelease$/m, 'the default build is the release variant');
like($signed->{output}, qr/signed with the release key/, 'the artifact is checked against the keystore');

my $dev = fake_tree($manifest, 1, { keystore => 1, runtime => 1, debug => 1 });
is($dev->{code}, 0, '--debug still builds the dev variant') or diag($dev->{output});
like($dev->{args}, qr/^:app:assembleDebug$/m, 'and it asks gradle for the debug variant');
like($dev->{output}, qr/cannot install over a release-signed app/,
	'saying out loud what such an APK cannot do');

my $wrong = fake_tree($manifest, 1, { keystore => 1, runtime => 1, signer => 'mismatch' });
isnt($wrong->{code}, 0, 'an APK signed by another key is refused');
like($wrong->{output}, qr/SIGNATURE_MISMATCH/, 'and the refusal says what a device would');
unlike($wrong->{output}, qr/^staged$/m, 'nothing is staged');

my $unsigned = fake_tree($manifest, 1, { keystore => 1, runtime => 1, signer => 'unsigned' });
isnt($unsigned->{code}, 0, 'an APK apksigner cannot verify is refused');
unlike($unsigned->{output}, qr/^staged$/m, 'and nothing is staged');

done_testing();
