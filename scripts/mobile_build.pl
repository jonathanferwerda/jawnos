#!/usr/bin/perl
# Automatically build and publish JawnOS mobile artefacts after a landing.
#
#   perl scripts/mobile_build.pl [--root DIR] [--quiet] [--dry-run]
#                                [--force-engine] [--force-app]
#
# Runs from a timer on the builder box. It fetches origin/working, then:
#
#   1. Engine part: when engine/ or the Android engine builder changed, builds
#      libjawn_audio.so + libjawn_ui.so for arm64-v8a from that working commit,
#      packs the `engine` runtime part and publishes it with jawnrt.json
#      (`app_publish.pl --runtime-only`). Phones pick it up on their next start
#      through the runtime part path, with no APK reinstall.
#   2. APK: when the app repo's jawnos branch moved, builds the signed release
#      APK from the same working commit (`app_build.pl --no-index`), commits and
#      pushes the app repo's version bump, and publishes the APK, manifests,
#      runtime archives and engine part.
#
# State lives in ~/.local/state/jawnos/mobile-build/state.json; a lock keeps a
# run from overlapping the timer.
use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use Fcntl qw(:flock);
use File::Path qw(make_path);
use File::Spec;
use FindBin;
use JSON::PP ();

my %opt = ( quiet => 0, dry_run => 0, force_engine => 0, force_app => 0 );
my $root;
my $app_repo;
while ( defined(my $arg = shift @ARGV) ) {
	if    ($arg eq '--root')         { $root = shift @ARGV; next; }
	elsif ($arg eq '--app-repo')     { $app_repo = shift @ARGV; next; }
	elsif ($arg eq '--quiet')        { $opt{quiet} = 1; next; }
	elsif ($arg eq '--dry-run')      { $opt{dry_run} = 1; next; }
	elsif ($arg eq '--force-engine') { $opt{force_engine} = 1; next; }
	elsif ($arg eq '--force-app')    { $opt{force_app} = 1; next; }
	elsif ($arg eq '--help' || $arg eq '-h') {
		print "usage: mobile_build.pl [--root DIR] [--app-repo DIR] [--quiet]\n"
			. "       [--dry-run] [--force-engine] [--force-app]\n";
		exit 0;
	}
	else { die "mobile_build.pl: unknown option $arg\n"; }
}
$root = abs_path( defined $root && length $root ? $root : "$FindBin::Bin/.." );
die "mobile_build.pl: no such tree: $root\n" unless -d "$root/.git" || -f "$root/.git";
$app_repo //= "$root/android";

my $state_base = ( defined $ENV{'XDG_STATE_HOME'} && length $ENV{'XDG_STATE_HOME'} )
	? $ENV{'XDG_STATE_HOME'} : "$ENV{'HOME'}/.local/state";
my $state_dir = "$state_base/jawnos/mobile-build";
make_path($state_dir) unless -d $state_dir;
my $log_path = "$state_dir/mobile-build.log";
my $state_path = "$state_dir/state.json";

sub log_line {
	my ($text) = @_;
	my $line = localtime() . " mobile-build: $text";
	print "$line\n" unless $opt{quiet};
	if ( open( my $fh, '>>', $log_path ) ) { print {$fh} "$line\n"; close $fh; }
}

my $lock_path = "$state_dir/lock";
open( my $lock, '>>', $lock_path ) or do { log_line("cannot open lock $lock_path: $!"); exit 1 };
unless ( flock( $lock, LOCK_EX | LOCK_NB ) ) { exit 0; }

# The toolchain/systemd environment may not include ~/.cargo/bin or ~/.local/bin.
my @extra_path = grep { -d $_ && length $_ } (
	"$ENV{'HOME'}/.local/bin", "$ENV{'HOME'}/.cargo/bin" );
if ( defined $ENV{'JAVA_HOME'} && length $ENV{'JAVA_HOME'} && -d "$ENV{'JAVA_HOME'}/bin" ) {
	push @extra_path, "$ENV{'JAVA_HOME'}/bin";
} elsif ( -d '/usr/lib/jvm/java-21-openjdk-amd64/bin' ) {
	$ENV{'JAVA_HOME'} = '/usr/lib/jvm/java-21-openjdk-amd64';
	push @extra_path, '/usr/lib/jvm/java-21-openjdk-amd64/bin';
}
$ENV{'PATH'} = join( ':', @extra_path, $ENV{'PATH'} // '/usr/local/bin:/usr/bin:/bin' );
$ENV{'ANDROID_SDK_ROOT'} = "$ENV{'HOME'}/android-sdk"
	if ( !defined $ENV{'ANDROID_SDK_ROOT'} || !length $ENV{'ANDROID_SDK_ROOT'} )
	&& -d "$ENV{'HOME'}/android-sdk";
$ENV{'CARGO_TARGET_DIR'} = "$state_dir/cargo-target"
	unless defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'};

sub capture {
	my (@cmd) = @_;
	open( my $fh, '-|', @cmd ) or return ( 1, '' );
	local $/;
	my $out = <$fh> // '';
	close $fh;
	return ( $? >> 8, $out );
}

sub git_out {
	my ($dir, @args) = @_;
	my ( $rc, $out ) = capture( 'git', '-C', $dir, @args );
	chomp $out;
	return ( $rc == 0 ? $out : undef );
}

sub read_state {
	my $path = shift;
	return {} unless -f $path;
	open( my $fh, '<', $path ) or return {};
	local $/;
	my $text = <$fh> // '';
	close $fh;
	my $state = eval { JSON::PP->new->decode($text) };
	return ref $state eq 'HASH' ? $state : {};
}

sub write_state {
	my ($state) = @_;
	my $tmp = "$state_path.tmp.$$";
	open( my $fh, '>', $tmp ) or return;
	print {$fh} JSON::PP->new->canonical->pretty->encode($state);
	close $fh;
	rename( $tmp, $state_path ) or unlink $tmp;
}

sub run_in {
	my ( $dir, @cmd ) = @_;
	log_line("run: cd $dir && @cmd");
	return 0 if $opt{dry_run};
	my $pid = fork();
	unless ( defined $pid ) { log_line("fork failed: $!"); return 1 }
	if ( !$pid ) {
		chdir $dir or exit 127;
		exec @cmd or exit 127;
	}
	waitpid( $pid, 0 );
	return $? == 0 ? 0 : 1;
}

my $state = read_state($state_path);

# --- origin/working ----------------------------------------------------------
my ( $rc, $fetch_out ) = capture( 'git', '-C', $root, 'fetch', '-q', 'origin', 'working' );
unless ( $rc == 0 ) {
	log_line("git fetch origin working failed: $fetch_out");
	exit 1;
}
my $work_head = git_out( $root, 'rev-parse', 'origin/working' );
unless ( defined $work_head && length $work_head ) { log_line('no origin/working'); exit 1 }

my $tree = "$state_dir/tree";
sub ensure_worktree {
	my ($commit) = @_;
	return 0 if $opt{dry_run};
	if ( -d $tree && -f "$tree/.git" ) {
		my $rc = system( 'git', '-C', $tree, 'checkout', '--detach', '--force', '-q', $commit );
		if ( $rc == 0 ) { sync_release_links(); return 0; }
		log_line("checkout of $tree failed");
		return 1;
	}
	if ( -d $tree ) {
		system( 'git', '-C', $root, 'worktree', 'remove', '--force', $tree );
	}
	my $rc = system( 'git', '-C', $root, 'worktree', 'add', '--detach', $tree, $commit );
	unless ( $rc == 0 ) { log_line("could not create $tree"); return 1 }
	sync_release_links();
	return 0;
}

sub sync_release_links {
	my $primary = "$root/releases";
	my $dest = "$tree/releases";
	make_path($dest) unless -d $dest;
	opendir( my $dh, $primary ) or return;
	for my $name ( readdir $dh ) {
		next unless $name =~ /^(?:jawnrt-.*\.zip|native-bins)$/;
		my $to = "$dest/$name";
		next if -e $to || -l $to;
		symlink( "$primary/$name", $to );
	}
	closedir $dh;
}

# Engine inputs: the Android engine source, its builder and the packer.
my @engine_paths = (
	'engine', 'scripts/build_engine.pl', 'scripts/runtime_zip.pl',
	'scripts/runtime_engine_part.pl', 'docs/licenses/runtime',
);
my ( $lrc, $listing ) = capture( 'git', '-C', $root, 'ls-tree', '-r', '--full-tree',
	$work_head, '--', @engine_paths );
my $engine_hash = sha256_hex( $lrc == 0 ? $listing : '' );

if ( $opt{force_engine} || !defined $state->{'engine_hash'} || $state->{'engine_hash'} ne $engine_hash ) {
	log_line("engine inputs changed; building the engine part from $work_head");
	if ( ensure_worktree($work_head) ) { write_state($state); exit 1 }
	my $jni = "$state_dir/jni";
	make_path($jni) unless -d $jni;
	my $built = run_in( $tree, $^X, "$tree/scripts/runtime_engine_part.pl",
		'--build', '--so-dir', $jni, '--app-repo', $app_repo, '--no-app-asset' );
	if ($built) { log_line('engine part build failed'); write_state($state); exit 1 }
	my $pub = run_in( $tree, $^X, "$tree/scripts/app_publish.pl", '--runtime-only' )
		unless $opt{dry_run};
	if ( !$opt{dry_run} && $pub ) {
		log_line('runtime-only publish failed');
		write_state($state);
		exit 1;
	}
	unless ($opt{dry_run}) {
		$state->{'engine_hash'} = $engine_hash;
		$state->{'engine_commit'} = $work_head;
		write_state($state);
	}
	log_line("engine part published for $work_head");
}

# --- APK: the app under android/ --------------------------------------------
# Legacy separate-repo checkout (kept for a hand-run --app-repo): the app is
# normally part of this tree under android/, handled after this block.
if ( -d "$app_repo/.git" ) {
	my $branch = git_out( $app_repo, 'rev-parse', '--abbrev-ref', 'HEAD' ) // '';
	my $dirty = git_out( $app_repo, 'status', '--porcelain' ) // '';
	if ( $branch ne 'jawnos' ) {
		log_line("app repo is on $branch, not jawnos; skipping APK");
	} elsif ( length $dirty ) {
		log_line('app repo has uncommitted changes; skipping APK');
	} else {
		system( 'git', '-C', $app_repo, 'fetch', '-q', 'fork', 'jawnos' );
		my $local = git_out( $app_repo, 'rev-parse', 'HEAD' ) // '';
		my $upstream = git_out( $app_repo, 'rev-parse', 'fork/jawnos' ) // '';
		if ( length $upstream && $upstream ne $local ) {
			my $anc = system( 'git', '-C', $app_repo, 'merge-base', '--is-ancestor', $local, $upstream );
			if ( $anc == 0 ) {
				system( 'git', '-C', $app_repo, 'merge', '--ff-only', '-q', 'fork/jawnos' );
				$local = git_out( $app_repo, 'rev-parse', 'HEAD' ) // $local;
			} else {
				log_line("app repo and fork/jawnos diverged; skipping APK");
				$local = '';
			}
		}
		my $want = $local || '';
		if ( length $want && ( $opt{force_app} || !defined $state->{'app_built_commit'}
				|| $state->{'app_built_commit'} ne $want ) ) {
			log_line("app repo changed ($want); building an APK");
			if ( ensure_worktree($work_head) ) { write_state($state); exit 1 }
			my $built = run_in( $tree, $^X, "$tree/scripts/app_build.pl", '--no-index' );
			if ($built) { log_line('APK build failed'); write_state($state); exit 1 }
			unless ($opt{dry_run}) {
				my ( $grc, $gradle ) = capture( 'git', '-C', $app_repo, 'show', 'HEAD:app/build.gradle' );
				my $new_gradle = '';
				if ( open( my $gf, '<', "$app_repo/app/build.gradle" ) ) {
					local $/; $new_gradle = <$gf> // ''; close $gf;
				}
				my ($vn) = $new_gradle =~ /versionName\s+"([^"]+)"/;
				$vn //= 'next';
				system( 'git', '-C', $app_repo, 'add', '-A' );
				my $commit = system( 'git', '-C', $app_repo, 'commit', '-q',
					'-m', "v$vn - automatic build from " . substr( $want, 0, 10 ) );
				if ( $commit != 0 ) { log_line('app repo commit failed'); write_state($state); exit 1 }
				system( 'git', '-C', $app_repo, 'push', '-q', 'fork', 'jawnos' );
				my $pub = run_in( $tree, $^X, "$tree/scripts/app_publish.pl" );
				if ($pub) { log_line('APK publish failed'); write_state($state); exit 1 }
				$state->{'app_built_commit'} = git_out( $app_repo, 'rev-parse', 'HEAD' ) // $want;
				$state->{'app_source_commit'} = $want;
				write_state($state);
				log_line("APK published v$vn for $want");
			}
		}
	}
}
elsif ( -d "$root/android/app" && ( -d "$root/.git" || -f "$root/.git" ) ) {
	my $app_hash = app_source_hash($work_head);
	if ( length $app_hash && ( $opt{force_app} || !defined $state->{'app_hash'}
			|| $state->{'app_hash'} ne $app_hash ) ) {
		log_line("app source changed ($app_hash); building an APK from $work_head");
		if ( ensure_worktree($work_head) ) { write_state($state); exit 1 }
		my $built = run_in( $tree, $^X, "$tree/scripts/app_build.pl", '--no-index' );
		if ($built) { log_line('APK build failed'); write_state($state); exit 1 }
		if ( $opt{dry_run} ) {
			log_line('dry-run: skipping app version commit/land/publish');
		}
		else {
			my $gradle = '';
			if ( open( my $gf, '<', "$tree/android/app/build.gradle" ) ) {
				local $/; $gradle = <$gf> // ''; close $gf;
			}
			my ($vn) = $gradle =~ /versionName\s+"([^"]+)"/;
			$vn //= 'next';
			my $want = substr($work_head, 0, 10);
			my $branch = "agent/mobile-build-$want";
			if ( system('git', '-C', $tree, 'checkout', '-q', '-B', $branch) != 0 ) {
				log_line("could not create $branch"); write_state($state); exit 1;
			}
			system('git', '-C', $tree, 'add', 'android');
			if ( system('git', '-C', $tree, 'commit', '-q',
					'-m', "v$vn - automatic build from $want") != 0 ) {
				log_line('app version bump commit failed'); write_state($state); exit 1;
			}
			if ( run_in($tree, $^X, "$tree/scripts/land_enqueue.pl", '--trunk', 'working', '--wait') ) {
				log_line('app version bump landing failed'); write_state($state); exit 1;
			}
			system('git', '-C', $root, 'fetch', '-q', 'origin', 'working');
			my $landed = git_out($root, 'rev-parse', 'origin/working');
			if ( defined $landed && length $landed ) {
				system('git', '-C', $tree, 'checkout', '-q', '--detach', '--force', $landed);
			}
			my $pub = run_in($tree, $^X, "$tree/scripts/app_publish.pl");
			if ($pub) { log_line('APK publish failed'); write_state($state); exit 1 }
			$state->{'app_hash'} = $app_hash;
			$state->{'app_built_commit'} = $landed // $work_head;
			$state->{'app_source_commit'} = $work_head;
			$state->{'app_version'} = $vn;
			write_state($state);
			log_line("APK published v$vn for $want");
		}
	}
}

# The app source hash ignores what the automatic version bump rewrites
# (build.gradle's version lines and the generated assets/jawnrt.json engine
# pin), plus docs and app scripts, so landing the bump does not retrigger
# another build forever.
sub app_source_hash {
	my ($commit) = @_;
	return '' unless defined $commit && length $commit;
	my ($rc, $listing) = capture('git', '-C', $root, 'ls-tree', '-r', '--full-tree',
		$commit, '--', 'android');
	return '' if $rc != 0;
	$listing = join "\n", grep {
		my ($p) = /\t(.+)$/ ? ($1) : ('');
		$p !~ m{^android/(?:app/build\.gradle|app/src/main/assets/jawnrt\.json|scripts(?:/|\z)|AGENTS\.md|JAWNOS\.md|README\.md)\z};
	} split /\n/, $listing;
	my ($grc, $gradle) = capture('git', '-C', $root, 'show', "$commit:android/app/build.gradle");
	$gradle = '' if $grc != 0;
	$gradle =~ s/^\s*versionCode\s+\d+.*$//mg;
	$gradle =~ s/^\s*versionName\s+"[^"]*".*$//mg;
	return sha256_hex($listing . "\0" . $gradle);
}

exit 0;
