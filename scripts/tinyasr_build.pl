#!/usr/bin/perl
# tinyasr_build.pl - build tinyasr and stage its language packs for JawnOS.
#
#   perl scripts/tinyasr_build.pl --install [--languages en,fr] [--source DIR]
#   perl scripts/tinyasr_build.pl [--source DIR] [--out FILE] [--if-stale]
#   perl scripts/tinyasr_build.pl --android [--out-dir DIR] [--ndk PATH] [--if-stale]
#   perl scripts/tinyasr_build.pl --version
#
# tinyasr (github.com/dkaraush/tinyasr, Apache-2.0) is a Rust library with a C
# API and quantised INT4 language packs from
# huggingface.co/TelegramMessenger/TinyASR. This script builds libtinyasr.a and
# compiles scripts/tinyasr_run.c beside it, then downloads the helper models
# (silero-vad, tinypar, tinylid) and the packs covering the requested house
# languages. The installed tree is ~/.local/share/jawnos/tinyasr (or
# $JAWNOS_TINYASR_DIR):
#
#   tinyasr-run          the CLI the runtime calls (scripts/tinyasr_run.c)
#   models/*.tzf         the language packs (plus the helper files)
#   models.json          the project's pack list (cached; refreshed on install)
#   packs.json           the resolved code -> pack map the runtime reads
#   src/                 a sparse clone of tinyasr (Cargo.toml, src, include)
#
# --android cross-compiles the same crate for aarch64-linux-android with the
# Android NDK and links scripts/tinyasr_jni.c (the JNI bridge JawnTinyAsr.java
# calls) into <out-dir>/arm64-v8a/libjawn_tinyasr.so, the app's jniLibs folder.
# The packs are not in the APK: the app downloads and caches them in its own
# files/tinyasr directory.
#
# The pack version rule follows tinyasr's INTEGRATION.md: for each language code
# take the entry with the highest version <= tinyasr_version(); newer entries
# are ignored. House language codes map to the project's codes in %HOUSE_LANG.
# English (the en-ru-uk pack, 33 MB) is the default set; --languages or
# $JAWNOS_TINYASR_LANGS adds more (all 16 house languages need 12 packs, ~400 MB).
use strict;
use warnings;

# Decoded model names and pack paths are printed to the terminal: give the
# output layer UTF-8 explicitly (t/2289-utf8-output-audit).
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Cwd qw(getcwd abs_path);
use File::Basename qw(basename dirname);
use File::Find ();
use File::Path qw(make_path);
use FindBin;
use Getopt::Long qw(GetOptionsFromArray);
use IPC::Open3 ();
use JSON::PP ();
use Symbol qw(gensym);

my $PROG = 'tinyasr';
my $HF_MODELS_JSON = 'https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models.json';
my $GIT_URL = 'https://github.com/dkaraush/tinyasr.git';
my $MAX_JOBS = 4;

our @HOUSE_LANGUAGES = qw(en zh fr es de pt hi ar bn ru ja pa id ko it tr);
our %HOUSE_LANG = (
	en => 'en',    zh => 'zh-Hans', fr => 'fr', es => 'es',
	de => 'de',    pt => 'pt',      hi => 'hi-Deva', ar => 'ar',
	bn => 'bn',    ru => 'ru',      ja => 'ja', pa => 'pa',
	id => 'id',    ko => 'ko',      it => 'it', tr => 'tr',
);
our %HELPER_FILES = (
	'silero-vad' => 'silero_vad.onnx',
	'tinylid'    => 'tinylid.bin',
	'tinypar'    => 'tinypar.tpar',
);
our %HELPER_KEYS = (
	'silero-vad' => 'vad',
	'tinylid'    => 'lid',
	'tinypar'    => 'para',
);

sub usage_text {
	return <<"USAGE";
usage: perl scripts/tinyasr_build.pl --install [--languages en,fr] [--source DIR]
       perl scripts/tinyasr_build.pl [--source DIR] [--out FILE] [--if-stale]
       perl scripts/tinyasr_build.pl --android [--out-dir DIR] [--ndk PATH]
       perl scripts/tinyasr_build.pl --version
       perl scripts/tinyasr_build.pl [--help]

  --install       fetch tinyasr if missing, build tinyasr-run, download the
                  helper models and the packs for --languages (default: en)
  --languages a,b house language codes to install packs for (default en)
  --source DIR    a tinyasr source checkout; default \$JAWNOS_TINYASR_SRC or
                  <installed tree>/src
  --out FILE      where to write tinyasr-run; default <tree>/tinyasr-run
  --android       cross-compile libtinyasr.a for aarch64-linux-android and link
                  scripts/tinyasr_jni.c into <out-dir>/arm64-v8a/libjawn_tinyasr.so
  --out-dir DIR   the app's jniLibs folder for --android; default
                  android/app/src/main/jniLibs
  --ndk PATH      the Android NDK for --android; default \$ANDROID_NDK_HOME or
                  the newest NDK under \$ANDROID_SDK_ROOT / ~/android-sdk
  --if-stale      build only when the source or script is newer than <out>
  --version       print the installed tinyasr library version
  --jobs N        compile parallelism; capped at $MAX_JOBS
  --help          this text
USAGE
}

sub tinyasr_tree {
	my $dir = $ENV{'JAWNOS_TINYASR_DIR'};
	return $dir if defined $dir && length $dir;
	my $home = $ENV{'HOME'};
	if (!defined $home || !length $home) {
		$home = eval { (getpwuid($<))[7] } || '';
	}
	return "$home/.local/share/jawnos/tinyasr";
}

sub which_in_path {
	my ($name) = @_;
	return '' unless defined $name && length $name;
	return $name if $name =~ m{/} && -x $name;
	foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless length $dir;
		my $path = "$dir/$name";
		return $path if -x $path;
	}
	return '';
}

sub run_quiet {
	my (@cmd) = @_;
	require IPC::Open3;
	my ($in, $out, $err);
	$err = gensym();
	my $pid = eval { IPC::Open3::open3($in, $out, $err, @cmd) };
	return (127, '', 'cannot run ' . $cmd[0]) unless $pid;
	close($in);
	my $stdout = do { local $/; <$out> // '' };
	my $stderr = do { local $/; <$err> // '' };
	close($out);
	close($err);
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

sub lang_code {
	# A house language code (language.pl) to the code tinyasr's packs list.
	# A code that is already a project code (zh-Hant, hi-Deva, uk) passes.
	my ($value) = @_;
	$value = '' unless defined $value;
	$value =~ s/^\s+|\s+$//g;
	return '' unless length $value;
	my $lc = lc $value;
	$lc =~ s/_/-/g;
	return $HOUSE_LANG{$lc} if exists $HOUSE_LANG{$lc};
	return $value;
}

sub resolve_models {
	# tinyasr's version rule (INTEGRATION.md): for each code, the entry with
	# the highest version <= the library version; on a tie the first entry wins.
	my ($entries, $lib_version) = @_;
	$entries = [] unless ref $entries eq 'ARRAY';
	$lib_version = 0 + ($lib_version // 0);
	my %best;
	foreach my $entry (@$entries) {
		next unless ref $entry eq 'HASH';
		my $ver = $entry->{'version'};
		next unless defined $ver && $ver =~ /^\d+$/;
		$ver += 0;
		next if $ver > $lib_version;
		my $langs = $entry->{'languages'};
		next unless ref $langs eq 'ARRAY';
		foreach my $code (@$langs) {
			next unless defined $code && !ref $code && length $code;
			$best{$code} = $entry if !exists $best{$code} || $ver > $best{$code}->{'version'};
		}
	}
	return \%best;
}

sub pack_id_from_url {
	my ($url) = @_;
	$url = '' unless defined $url;
	my $name = basename($url);
	$name =~ s/\.gz$//;
	$name =~ s/\.tzf$//;
	$name =~ s/\.bin$//;
	$name =~ s/\.onnx$//;
	$name =~ s/\.tpar$//;
	return $name;
}

sub packs_for_languages {
	# The unique pack entries and helper entries needed to cover the house
	# languages, plus any house code the resolved map does not name.
	my ($resolved, $languages) = @_;
	$resolved = {} unless ref $resolved eq 'HASH';
	$languages = [ 'en' ] unless ref $languages eq 'ARRAY';
	my (%seen, @packs, @missing);
	foreach my $house (@$languages) {
		my $code = lang_code($house);
		my $entry = length $code ? $resolved->{$code} : undef;
		if (!defined $entry && length $code && $code =~ /-/) {
			my ($base) = split /-/, $code, 2;
			$entry = $resolved->{$base} if defined $resolved->{$base};
		}
		unless (defined $entry) {
			push @missing, (length $house ? $house : '?');
			next;
		}
		my $url = $entry->{'model'} // '';
		next unless length $url;
		next if $seen{$url}++;
		push @packs, $entry;
	}
	my @helpers;
	foreach my $code (sort keys %HELPER_FILES) {
		my $entry = $resolved->{$code};
		next unless defined $entry && length($entry->{'model'} // '');
		push @helpers, $entry;
	}
	return { packs => \@packs, helpers => \@helpers, missing => \@missing };
}

sub state_payload {
	# The packs.json the runtime reads: every resolved code -> pack id, the
	# pack files with their version and whether they are on disk, and the
	# helper file names. $installed keys are file names present in models/.
	my ($resolved, $lib_version, $installed) = @_;
	$resolved = {} unless ref $resolved eq 'HASH';
	$installed = {} unless ref $installed eq 'HASH';
	my (%languages, %packs, %helpers);
	foreach my $code (sort keys %$resolved) {
		next if exists $HELPER_FILES{$code};
		my $entry = $resolved->{$code};
		my $url = $entry->{'model'} // '';
		next unless length $url;
		my $id = pack_id_from_url($url);
		next unless length $id;
		$languages{$code} = $id;
		$packs{$id} = {
			file      => "$id.tzf",
			url       => $url,
			version   => 0 + ($entry->{'version'} // 0),
			installed => ($installed->{"$id.tzf"} ? 1 : 0),
		};
	}
	foreach my $code (sort keys %HELPER_FILES) {
		next unless defined $resolved->{$code};
		my $key = $HELPER_KEYS{$code} // next;
		$helpers{$key} = $HELPER_FILES{$code};
	}
	return {
		library_version => 0 + ($lib_version // 0),
		languages       => \%languages,
		packs           => \%packs,
		helpers         => \%helpers,
	};
}

sub source_files {
	my ($src) = @_;
	my @files;
	my $cargo = "$src/Cargo.toml";
	push @files, $cargo if -f $cargo;
	foreach my $dir (qw(src include)) {
		my $path = "$src/$dir";
		next unless -d $path;
		File::Find::find({
			no_chdir => 1,
			wanted => sub { push @files, $File::Find::name if -f $_ },
		}, $path);
	}
	return @files;
}

sub source_newest_mtime {
	my ($src) = @_;
	my $newest = 0;
	foreach my $file (source_files($src)) {
		my $mtime = (stat($file))[9];
		$newest = $mtime if defined $mtime && $mtime > $newest;
	}
	return $newest;
}

sub fetch_source {
	my ($src) = @_;
	return (1, '') if -f "$src/Cargo.toml" && -d "$src/src" && -d "$src/include";
	my $git = which_in_path('git');
	return (0, 'git is not installed, so tinyasr cannot be fetched') unless length $git;
	# The full repository carries every pack (~1.1 GB); a sparse clone takes
	# only Cargo.toml, src/ and include/ and the packs come from models.json.
	make_path(dirname($src)) unless -d dirname($src);
	my ($status) = run_quiet($git, 'clone', '--depth', '1',
		'--filter=blob:none', '--sparse', $GIT_URL, $src);
	return (0, 'could not fetch tinyasr from GitHub') if $status != 0;
	my ($s2) = run_quiet($git, '-C', $src, 'sparse-checkout', 'set', 'src', 'include');
	return (0, 'tinyasr source is incomplete (sparse checkout failed)') if $s2 != 0;
	return (1, '') if -f "$src/Cargo.toml" && -d "$src/src" && -d "$src/include";
	return (0, 'tinyasr source is missing Cargo.toml, src or include');
}

sub _tail_lines {
	my ($text, $count) = @_;
	$text = '' unless defined $text;
	$text =~ s/\s+$//;
	my @lines = split /\n/, $text;
	@lines = @lines > $count ? @lines[-$count .. -1] : @lines;
	return join(' | ', @lines);
}

sub build_binary {
	my ($src, $out, $jobs) = @_;
	my $cargo = which_in_path('cargo');
	return (0, 'cargo is not installed (install Rust to build tinyasr)') unless length $cargo;
	my $cc = $ENV{'CC'} && length $ENV{'CC'} && -x $ENV{'CC'} ? $ENV{'CC'}
		: which_in_path('cc') || which_in_path('gcc') || which_in_path('clang');
	return (0, 'no C compiler (cc, gcc or clang) to build tinyasr-run') unless length $cc;
	my $runner = "$FindBin::Bin/tinyasr_run.c";
	return (0, "the runner source is missing: $runner") unless -f $runner;
	$jobs = $MAX_JOBS if !defined $jobs || $jobs < 1 || $jobs > $MAX_JOBS;
	my $cwd = getcwd();
	my $changed = chdir($src);
	my ($status, $stdout, $stderr) = $changed
		? run_quiet($cargo, 'build', '--release', '--features', 'c-api', '-j', $jobs)
		: (127, '', "cannot enter $src");
	chdir($cwd) if $changed;
	if ($status != 0) {
		return (0, 'cargo build failed: ' . _tail_lines($stderr, 6));
	}
	my $lib = "$src/target/release/libtinyasr.a";
	return (0, 'cargo build wrote no libtinyasr.a') unless -s $lib;
	my $dir = dirname($out);
	make_path($dir) unless -d $dir;
	my $tmp = "$out.tmp.$$";
	my ($cs, $co, $ce) = run_quiet($cc, '-O2', '-std=c11', "-I$src/include",
		$runner, $lib, '-lpthread', '-ldl', '-lm', '-o', $tmp);
	if ($cs != 0) {
		unlink $tmp if -e $tmp;
		return (0, 'compiling tinyasr-run failed: ' . _tail_lines($ce, 6));
	}
	chmod 0755, $tmp;
	unless (rename($tmp, $out)) {
		unlink $tmp if -e $tmp;
		return (0, 'could not save tinyasr-run');
	}
	return (1, '');
}

sub library_version {
	my ($bin) = @_;
	return '' unless defined $bin && length $bin && -x $bin;
	my ($status, $out) = run_quiet($bin, '--version');
	return '' unless $status == 0;
	$out =~ s/^\s+|\s+$//g;
	return $out =~ /^(\d+)$/ ? $1 + 0 : '';
}

sub fetch_models_json {
	my ($root) = @_;
	my $cache = "$root/models.json";
	my $curl = which_in_path('curl');
	if (length $curl) {
		my $tmp = "$cache.tmp.$$";
		my ($status) = run_quiet($curl, '-fsSL', '--retry', '2', '--max-time', '120',
			'-o', $tmp, $HF_MODELS_JSON);
		if ($status == 0 && -s $tmp) {
			rename($tmp, $cache);
		}
		unlink $tmp if -e $tmp;
	}
	return (undef, 'the tinyasr model list could not be fetched (no curl and no cached models.json)')
		unless -s $cache;
	my $body = '';
	if (open(my $fh, '<', $cache)) { local $/; $body = <$fh> // ''; close $fh; }
	my $entries = eval { JSON::PP->new->utf8->decode($body) };
	return (undef, 'the cached tinyasr model list is not valid JSON')
		unless ref $entries eq 'ARRAY';
	return ($entries, '');
}

sub gunzip_file {
	my ($src, $dst) = @_;
	my $ok = eval {
		require IO::Uncompress::Gunzip;
		IO::Uncompress::Gunzip::gunzip($src => $dst)
			or die IO::Uncompress::Gunzip::gzipError() . "\n";
		1;
	};
	return 1 if $ok && -s $dst;
	my $gzip = which_in_path('gzip');
	return 0 unless length $gzip;
	my $fh;
	my $pid = eval { open($fh, '-|', $gzip, '-dc', $src) };
	return 0 unless $pid;
	my $data = do { local $/; <$fh> // '' };
	close($fh);
	waitpid($pid, 0);
	return 0 unless ($? >> 8) == 0 && length $data;
	open(my $out, '>', $dst) or return 0;
	binmode($out);
	print {$out} $data;
	close($out);
	return -s $dst ? 1 : 0;
}

sub download_file {
	# Download $url to $models_dir/$file (unpacking a .gz when the URL is one).
	my ($models_dir, $url, $file) = @_;
	my $dst = "$models_dir/$file";
	return 1 if -s $dst && (-s _) > 100_000;
	my $curl = which_in_path('curl');
	return 0 unless length $curl;
	my $tmp_gz = "$dst.download.$$";
	my $tmp_out = "$dst.part.$$";
	my ($status) = run_quiet($curl, '-fsSL', '--retry', '2', '--max-time', '1800',
		'-o', $tmp_gz, $url);
	if ($status != 0 || !-s $tmp_gz) {
		unlink $tmp_gz if -e $tmp_gz;
		return 0;
	}
	my $ok;
	if ($url =~ /\.gz$/) {
		$ok = gunzip_file($tmp_gz, $tmp_out);
	}
	else {
		$ok = rename($tmp_gz, $tmp_out);
	}
	unlink $tmp_gz if -e $tmp_gz;
	unless ($ok && -s $tmp_out && (-s _) > 100_000) {
		unlink $tmp_out if -e $tmp_out;
		return 0;
	}
	unless (rename($tmp_out, $dst)) {
		unlink $tmp_out if -e $tmp_out;
		return 0;
	}
	return 1;
}

sub state_json {
	# packs.json is read by the runtime's decode_json (Mojo::JSON, UTF-8
	# bytes). A resolved code with a non-ASCII character (no-Bokmål in the
	# nl-sv-no-da-is-af pack) needs a UTF-8 layer here, or the file carries
	# Latin-1 bytes and the whole state fails to decode on a multi-language
	# install.
	my ($state) = @_;
	return JSON::PP->new->canonical->pretty->utf8->encode($state);
}

sub install_models {
	my ($root, $bin, $languages) = @_;
	my $models = "$root/models";
	make_path($models) unless -d $models;
	my $lib_version = library_version($bin);
	return (0, 'the tinyasr-run binary does not report a library version')
		unless defined $lib_version && length $lib_version;
	my ($entries, $err) = fetch_models_json($root);
	return (0, $err) unless ref $entries eq 'ARRAY';
	my $resolved = resolve_models($entries, $lib_version);
	my $plan = packs_for_languages($resolved, $languages);
	my %need;
	foreach my $code (sort keys %HELPER_FILES) {
		my $entry = $resolved->{$code};
		next unless defined $entry && length($entry->{'model'} // '');
		$need{$HELPER_FILES{$code}} = $entry->{'model'};
	}
	foreach my $entry (@{ $plan->{'packs'} }) {
		my $url = $entry->{'model'} // '';
		next unless length $url;
		my $id = pack_id_from_url($url);
		$need{"$id.tzf"} = $url if length $id;
	}
	my $failed = 0;
	foreach my $file (sort keys %need) {
		next if download_file($models, $need{$file}, $file);
		print "  $PROG: $file download failed; the runtime falls back to whisper for its languages.\n";
		$failed++;
	}
	my %installed;
	foreach my $file (keys %need) {
		$installed{$file} = 1 if -s "$models/$file" && (-s _) > 100_000;
	}
	my $state = state_payload($resolved, $lib_version, \%installed);
	my $json = state_json($state);
	my $tmp = "$root/packs.json.tmp.$$";
	if (open(my $fh, '>', $tmp)) {
		print {$fh} $json;
		close($fh);
		rename($tmp, "$root/packs.json") or unlink $tmp;
	}
	my $installed_count = scalar grep { $installed{$_} } keys %installed;
	print "  $PROG: staged $installed_count pack file(s) and helpers for library $lib_version in $models\n";
	foreach my $missing (@{ $plan->{'missing'} }) {
		print "  $PROG: no pack in models.json names the language '$missing'\n";
	}
	return ($installed_count > 0 && !$failed ? 1 : 0, $failed ? 'some downloads failed' : '');
}

sub install_all {
	my ($opt) = @_;
	my $root = tinyasr_tree();
	my $src = $opt->{'source'} && length $opt->{'source'}
		? $opt->{'source'}
		: ($ENV{'JAWNOS_TINYASR_SRC'} && length $ENV{'JAWNOS_TINYASR_SRC'}
			? $ENV{'JAWNOS_TINYASR_SRC'} : "$root/src");
	my $out = $opt->{'out'} && length $opt->{'out'} ? $opt->{'out'} : "$root/tinyasr-run";
	my $languages = $opt->{'languages'};
	if (!defined $languages || !length $languages) {
		$languages = $ENV{'JAWNOS_TINYASR_LANGS'} || 'en';
	}
	my @codes = grep { length } map { s/^\s+|\s+$//gr } split /,/, $languages;
	@codes = ('en') unless @codes;
	my ($ok, $err) = fetch_source($src);
	unless ($ok) {
		print "  $PROG: $err\n";
		return 1;
	}
	($ok, $err) = build_binary($src, $out, $opt->{'jobs'});
	unless ($ok) {
		print "  $PROG: $err\n";
		return 1;
	}
	print "  $PROG: built $out\n";
	my ($installed, $ierr) = install_models($root, $out, \@codes);
	print "  $PROG: models incomplete: $ierr\n" if length $ierr;
	return $installed ? 0 : 1;
}

sub resolve_ndk {
	# The NDK an Android cross-build uses: --ndk, then the conventional
	# environment variables, then the newest NDK under a known SDK root. The
	# same lookup scripts/build_engine.pl --android makes.
	my ($given) = @_;
	return $given if defined $given && length $given;
	for my $var (qw(ANDROID_NDK_HOME NDK_HOME ANDROID_NDK_ROOT)) {
		my $value = $ENV{$var};
		return $value if defined $value && length $value;
	}
	my @roots;
	for my $base (qw(ANDROID_SDK_ROOT ANDROID_HOME)) {
		push @roots, "$ENV{$base}/ndk" if defined $ENV{$base} && length $ENV{$base};
	}
	push @roots, ($ENV{'HOME'} // '') . '/android-sdk/ndk'
		if defined $ENV{'HOME'} && length $ENV{'HOME'};
	for my $ndk_root (@roots) {
		next unless -d $ndk_root;
		opendir(my $dh, $ndk_root) or next;
		my @versions = sort grep { !/^\.\.?$/ && -d "$ndk_root/$_" } readdir $dh;
		closedir $dh;
		return "$ndk_root/$versions[-1]" if @versions;
	}
	return '';
}

sub ndk_host_bin {
	my ($ndk) = @_;
	return '' unless defined $ndk && length $ndk;
	foreach my $host (qw(linux-x86_64 darwin-x86_64 darwin-arm64 windows-x86_64)) {
		my $dir = "$ndk/toolchains/llvm/prebuilt/$host/bin";
		return $dir if -d $dir;
	}
	return '';
}

sub build_android {
	# Cross-compile tinyasr for arm64-v8a and link the JNI bridge into
	# libjawn_tinyasr.so. The packs stay out of the APK; JawnTinyAsr.java
	# downloads them into the app's own files/tinyasr directory.
	my ($opt) = @_;
	my $root = tinyasr_tree();
	my $src = $opt->{'source'} && length $opt->{'source'}
		? $opt->{'source'}
		: ($ENV{'JAWNOS_TINYASR_SRC'} && length $ENV{'JAWNOS_TINYASR_SRC'}
			? $ENV{'JAWNOS_TINYASR_SRC'} : "$root/src");
	my $repo = abs_path("$FindBin::Bin/..");
	my $out_dir = $opt->{'out_dir'} && length $opt->{'out_dir'}
		? $opt->{'out_dir'} : "$repo/android/app/src/main/jniLibs";
	my $staged = "$out_dir/arm64-v8a/libjawn_tinyasr.so";
	my $jni_src = "$FindBin::Bin/tinyasr_jni.c";
	return (1, "the JNI bridge source is missing: $jni_src") unless -f $jni_src;
	my $ndk = resolve_ndk($opt->{'ndk'});
	return (1, 'no Android NDK: pass --ndk PATH or set ANDROID_NDK_HOME') unless length $ndk && -d $ndk;
	my $host_bin = ndk_host_bin($ndk);
	return (1, "the NDK at $ndk has no llvm prebuilt tools") unless length $host_bin;
	my $api = $opt->{'api'} && $opt->{'api'} =~ /^\d+$/ ? $opt->{'api'} : 26;
	my $clang = "$host_bin/aarch64-linux-android$api-clang";
	my $ar = "$host_bin/llvm-ar";
	return (1, "the NDK at $ndk has no $clang") unless -x $clang;
	return (1, "the NDK at $ndk has no $ar") unless -x $ar;
	if ($opt->{'if_stale'} && -s $staged) {
		my $newest = source_newest_mtime($src);
		foreach my $file ($jni_src, __FILE__) {
			next unless -f $file;
			my $m = (stat($file))[9] || 0;
			$newest = $m if $m > $newest;
		}
		return (0, "fresh: $staged") if $newest > 0 && ((stat($staged))[9] || 0) >= $newest;
	}
	my ($ok, $err) = fetch_source($src);
	return (0, $err) unless $ok;
	my $cargo = which_in_path('cargo');
	return (0, 'cargo is not installed (install Rust to build tinyasr)') unless length $cargo;
	my $jobs = $opt->{'jobs'};
	$jobs = $MAX_JOBS if !defined $jobs || $jobs < 1 || $jobs > $MAX_JOBS;
	local $ENV{'CC_aarch64-linux-android'} = $clang;
	local $ENV{'AR_aarch64-linux-android'} = $ar;
	local $ENV{'CC_aarch64_linux_android'} = $clang;
	local $ENV{'AR_aarch64_linux_android'} = $ar;
	local $ENV{'CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER'} = $clang;
	my $cwd = getcwd();
	my $changed = chdir($src);
	my ($status, $stdout, $stderr) = $changed
		? run_quiet($cargo, 'build', '--release', '--features', 'c-api',
			'--target', 'aarch64-linux-android', '-j', $jobs)
		: (127, '', "cannot enter $src");
	chdir($cwd) if $changed;
	return (0, 'cargo build (Android) failed: ' . _tail_lines($stderr, 6)) if $status != 0;
	my $lib = "$src/target/aarch64-linux-android/release/libtinyasr.a";
	return (0, 'cargo build wrote no aarch64 libtinyasr.a') unless -s $lib;
	my $dir = dirname($staged);
	make_path($dir) unless -d $dir;
	my $tmp = "$staged.tmp.$$";
	my ($cs, $co, $ce) = run_quiet($clang, '-shared', '-fPIC', '-O2', '-std=c11',
		"-I$src/include", $jni_src, $lib, '-lm', '-ldl', '-llog', '-o', $tmp);
	if ($cs != 0) {
		unlink $tmp if -e $tmp;
		return (0, 'linking libjawn_tinyasr.so failed: ' . _tail_lines($ce, 6));
	}
	chmod 0644, $tmp;
	unless (rename($tmp, $staged)) {
		unlink $tmp if -e $tmp;
		return (0, "could not save $staged");
	}
	return (1, "built: $staged (" . (-s $staged) . ' bytes)');
}

sub main {
	my (@argv) = @_;
	my %opt;
	my $status = GetOptionsFromArray(\@argv,
		'install'     => \$opt{'install'},
		'languages=s' => \$opt{'languages'},
		'source=s'    => \$opt{'source'},
		'out=s'       => \$opt{'out'},
		'if-stale'    => \$opt{'if_stale'},
		'version'     => \$opt{'version'},
		'jobs=i'      => \$opt{'jobs'},
		'android'     => \$opt{'android'},
		'out-dir=s'   => \$opt{'out_dir'},
		'ndk=s'       => \$opt{'ndk'},
		'api=i'       => \$opt{'api'},
		'help'        => \$opt{'help'},
	);
	if (!$status || $opt{'help'}) {
		print usage_text();
		return $status ? 0 : 2;
	}
	if ($opt{'android'}) {
		my ($ok, $note) = build_android(\%opt);
		if ($ok) { print "$note\n"; return 0; }
		print STDERR "$PROG: $note\n";
		return 1;
	}
	my $root = tinyasr_tree();
	my $out = $opt{'out'} && length $opt{'out'} ? $opt{'out'} : "$root/tinyasr-run";
	if ($opt{'version'}) {
		my $version = library_version($out);
		if (!length $version) {
			print STDERR "$PROG: no installed tinyasr-run at $out (run --install)\n";
			return 1;
		}
		print "$version\n";
		return 0;
	}
	if ($opt{'install'}) {
		return install_all(\%opt);
	}
	my $src = $opt{'source'} && length $opt{'source'}
		? $opt{'source'}
		: ($ENV{'JAWNOS_TINYASR_SRC'} && length $ENV{'JAWNOS_TINYASR_SRC'}
			? $ENV{'JAWNOS_TINYASR_SRC'} : "$root/src");
	if ($opt{'if_stale'}) {
		my $runner = "$FindBin::Bin/tinyasr_run.c";
		my $newest = source_newest_mtime($src);
		foreach my $file ($runner, __FILE__) {
			next unless -f $file;
			my $m = (stat($file))[9] || 0;
			$newest = $m if $m > $newest;
		}
		if (-x $out && ((stat($out))[9] || 0) >= $newest) {
			print "fresh: $out\n";
			return 0;
		}
	}
	my ($ok, $err) = build_binary($src, $out, $opt{'jobs'});
	if (!$ok) {
		print STDERR "$PROG: $err\n";
		return 1;
	}
	print "built: $out\n";
	return 0;
}

# The test suite loads this file with JAWNOS_TINYASR_BUILD_LIB=1 to exercise
# the pure helpers without cargo, curl, or a network build.
return 1 if $ENV{'JAWNOS_TINYASR_BUILD_LIB'};

exit main(@ARGV);
