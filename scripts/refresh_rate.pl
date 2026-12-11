#!/usr/bin/perl
# refresh_rate.pl - replay landings against the client file map.
#
#   perl scripts/refresh_rate.pl [--count N] [--all] [--json] [--repo DIR] [--help]
#
# Answers one question for docs/refresh-roadmap.md: over the last N non-merge
# commits, how many product landings forced a page refresh that no restart
# already required? It reads the same file -> bucket map the manager uses
# (@manager_bundle_files, %manager_app_scripts, @manager_layout_files in
# lib/JawnOS/Manager/Core1_tables_hooks.pm), classifies every changed path in
# each commit, and counts the "marginal" landings: product commits with no
# server change that touch a shell file. Strictly read-only; it runs `git log`
# and reads one module, and writes nothing.
#
# --count is the replay window in non-merge commits (the rolling baseline in
# the roadmap scans the last 1,000 commits and finds 841 product landings among
# them). --all replays the branch's whole history.
use strict;
use warnings;
use JSON::PP ();

# The shell boundary, from docs/refresh-roadmap.md. A change to one of these
# files is a refresh even when it is asset-only; the folders marked below stay
# shell, while every other split folder under a shell index is app code.
my @SHELL_FILES = qw(
	/js/universal.js
	/js/manager/lazy.js
	/js/manager/stored.js
	/js/manager/screen_sources.js
	/js/manager/game_session.js
	/js/manager/keyboard.js
	/js/manager/remote_input.js
	/js/manager/text_editor_variables.js
	/js/manager/texture.js
	/js/manager/dialog.js
	/js/manager/manager.js
	/js/manager/windows.js
	/js/manager/printer_common.js
	/js/manager/backgroundprinter.js
	/js/manager/notifications_toast.js
	/js/manager/shell_layout.js
	/js/manager/shell_workspaces.js
	/js/manager/window_share_host.js
	/js/pm.js
	/js/manager/desk.js
	/js/manager/websocket.js
	/js/manager/clothesline.js
	/js/manager/soft_keyboard.js
);

# Folders whose split parts remain shell. Any other part of a shell index is
# app code (manager/ and most of keyboard/ are the two known cases).
my @SHELL_DIRS = qw(
	public/js/universal/
	public/js/manager/windows/
	public/js/manager/websocket/
	public/js/manager/soft_keyboard/
);

# The one keyboard part the roadmap keeps on the floor.
my $SHELL_KEYBOARD_DOCK = 'public/js/manager/keyboard/01_side_dock.js';

# Buckets that make a commit a product landing (runtime code).
my %RUNTIME_BUCKET = map { $_ => 1 } qw(
	server css views shell_tpl
	shell_core_js app_core_js lazy_js layout_js widget_js chunk_js other_js
);

# Buckets that force a refresh on their own. chunk_js is absent on purpose:
# public/js/chunks/ is the swappable classic-chunk path.
my %FLOOR_BUCKET = map { $_ => 1 } qw(shell_core_js shell_tpl other_js);

# Product landings that touch any JS or the shell layout would reload today.
# A swappable chunk does not, so chunk_js stays out of this count too.
my %JS_SHELL_BUCKET = map { $_ => 1 } qw(
	shell_core_js app_core_js lazy_js layout_js widget_js other_js shell_tpl
);

# /js/foo.js -> public/js/foo.js
sub _public_path {
	my ($entry) = @_;
	$entry =~ s{^/}{};
	return "public/$entry";
}

sub _dir_of {
	my ($file) = @_;
	$file =~ s{\.js$}{};
	return "$file/";
}

# The file->bucket map, parsed out of the manager module. Loading the module is
# not an option (it pulls in the whole app), so this reads the three lists and
# keeps the same shape: core is bundle minus lazy minus layout.
sub refresh_rate_maps {
	my ($repo) = @_;
	my $path = "$repo/lib/JawnOS/Manager/Core1_tables_hooks.pm";
	open my $fh, '<', $path or die "cannot read the file map at $path: $!\n";
	local $/;
	my $src = <$fh>;
	close $fh;

	my @bundle = $src =~ /our\s+\@manager_bundle_files\s*=\s*qw\(([^)]*)\)/s
		? split ' ', $1 : ();
	my @layout = $src =~ /our\s+\@manager_layout_files\s*=\s*qw\(([^)]*)\)/s
		? split ' ', $1 : ();
	my %lazy;
	if ($src =~ /our\s+\%manager_app_scripts\s*=\s*\((.*?)\n\);/s) {
		my $block = $1;
		while ($block =~ /(\w+)\s*=>\s*\[qw\(([^)]*)\)\]/g) {
			$lazy{$_} = 1 for split ' ', $2;
		}
	}
	die "no \@manager_bundle_files in $path\n" unless @bundle;
	return {
		bundle => \@bundle,
		lazy   => \%lazy,
		layout => { map { $_ => 1 } @layout },
	};
}

# One owner entry per bundle file: the exact file and its split folder. The
# longest matching prefix wins, so /js/manager/studio/08_effects.js (lazy) beats
# the folder of /js/manager/studio.js when both could claim a part.
sub refresh_rate_owners {
	my ($maps) = @_;
	my $lazy = $maps->{'lazy'};
	my $layout = $maps->{'layout'};
	my %shell_file = map { _public_path($_) => 1 } @SHELL_FILES;
	my %shell_dir = map { $_ => 1 } @SHELL_DIRS;

	my @owners;
	for my $entry ( @{ $maps->{'bundle'} } ) {
		my $file = _public_path($entry);
		my $dir = _dir_of($file);
		my ($file_bucket, $dir_bucket);
		if ($lazy->{$entry}) {
			$file_bucket = $dir_bucket = 'lazy_js';
		}
		elsif ($layout->{$entry}) {
			$file_bucket = $dir_bucket = 'layout_js';
		}
		elsif ($shell_file{$file}) {
			$file_bucket = 'shell_core_js';
			if ($shell_dir{$dir}) {
				$dir_bucket = 'shell_core_js';
			}
			else {
				$dir_bucket = 'app_core_js';
			}
		}
		elsif ($file =~ m{/taskbar[^/]*\.js$}) {
			# taskbar*.js is shell; its split folder is app.
			$file_bucket = 'shell_core_js';
			$dir_bucket = 'app_core_js';
		}
		else {
			$file_bucket = $dir_bucket = 'app_core_js';
		}
		push @owners, { kind => 'file', prefix => $file, bucket => $file_bucket };
		push @owners, { kind => 'dir', prefix => $dir, bucket => $dir_bucket };
	}
	# keyboard/01_side_dock.js is the one shell part inside an app folder.
	push @owners, {
		kind => 'file', prefix => $SHELL_KEYBOARD_DOCK, bucket => 'shell_core_js',
	};
	return \@owners;
}

# Classify one changed path. test is checked before .js so a fixture under t/
# or qa/ never reads as product code.
sub refresh_rate_bucket {
	my ($path, $owners) = @_;
	return 'test' if $path =~ m{^(?:t|qa)/};
	return 'shell_tpl'
		if $path eq 'templates/layouts/manager.html.ep' || $path eq 'templates/manager.html.ep';
	return 'server' if $path =~ /\.(?:pl|pm)$/ || $path =~ m{(?:^|/)jawn$};
	return 'css' if $path =~ /\.css$/;
	return 'views' if $path =~ /\.ep$/;
	if ($path =~ /\.js$/) {
		return 'widget_js' if $path =~ m{^public/js/widgets/};
		return 'chunk_js' if $path =~ m{^public/js/chunks/};
		# A .js under public/ but outside public/js/ is an asset/build tool, not
		# runtime: an unowned public/js/ script (screensaver.js) still falls
		# through to the owner map and stays other_js because pages load it.
		return 'asset_other' if $path =~ m{^public/} && $path !~ m{^public/js/};
		my ($best, $best_len);
		for my $owner ( @$owners ) {
			my $prefix = $owner->{'prefix'};
			my $len = length $prefix;
			next if defined $best_len && $len <= $best_len;
			my $hit = $owner->{'kind'} eq 'file'
				? $path eq $prefix
				: index($path, $prefix) == 0;
			next unless $hit;
			$best = $owner;
			$best_len = $len;
		}
		return $best ? $best->{'bucket'} : 'other_js';
	}
	return 'prose' if $path =~ /\.md$/ || $path =~ m{(?:^|/)LICENSE$} || $path =~ m{^docs/};
	return 'other';
}

# Every commit, newest first: hash, subject, changed paths.
sub refresh_rate_commits {
	my ($repo, $limit) = @_;
	my @cmd = ('git', '-C', $repo, 'log', '--no-merges', '--name-only',
		'--format=%x00%H%x1f%s');
	push @cmd, '-n', $limit if defined $limit;
	open my $fh, '-|', @cmd or die "cannot run git log in $repo: $!\n";
	local $/;
	my $out = <$fh>;
	close $fh;
	my @commits;
	for my $chunk ( split /\x00/, (defined $out ? $out : '') ) {
		next unless length $chunk;
		$chunk =~ s/\n+\z//;
		my @lines = split /\n/, $chunk;
		my ($hash, $subject) = split /\x1f/, shift(@lines), 2;
		next unless defined $hash && length $hash;
		my @files = grep { length } @lines;
		push @commits, { commit => $hash, subject => defined $subject ? $subject : '', files => \@files };
	}
	return \@commits;
}

# The replay report from commits already in memory. No git, no writes, which is
# what lets a test hand fixture commits straight in.
sub refresh_rate_report {
	my ($commits, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$commits = [] unless ref $commits eq 'ARRAY';
	my $owners = $opts->{'owners'} || [];

	my ($product, $no_server, $marginal, $js_shell) = (0, 0, 0, 0);
	my (@floor_order, %floor, @landings);
	for my $c ( @$commits ) {
		my (%buckets, %floor_seen, @floor_files);
		for my $path ( @{ $c->{'files'} } ) {
			my $bucket = refresh_rate_bucket($path, $owners);
			$buckets{$bucket}++;
			if ($FLOOR_BUCKET{$bucket} && !$floor_seen{$path}++) {
				push @floor_files, $path;
			}
		}
		my $is_product = grep { $RUNTIME_BUCKET{$_} } keys %buckets;
		next unless $is_product;
		$product++;
		$js_shell++ if grep { $JS_SHELL_BUCKET{$_} } keys %buckets;
		next if $buckets{'server'};
		$no_server++;
		next unless @floor_files;
		$marginal++;
		for my $path ( @floor_files ) {
			unless ($floor{$path}) {
				$floor{$path} = { file => $path, landings => 0,
					last_commit => $c->{'commit'}, last_subject => $c->{'subject'} };
				push @floor_order, $path;
			}
			$floor{$path}->{'landings'}++;
		}
		push @landings, {
			commit => $c->{'commit'},
			subject => $c->{'subject'},
			files => [ sort @floor_files ],
		};
	}

	my @floor_files = map { $floor{$_} } @floor_order;
	return {
		window => {
			count => (defined $opts->{'count'} ? $opts->{'count'} : undef),
			all => $opts->{'all'} ? JSON::PP::true : JSON::PP::false,
			commits_scanned => scalar @$commits,
		},
		product => $product,
		no_server => $no_server,
		marginal => $marginal,
		js_shell => $js_shell,
		rate_product => _rate($marginal, $product),
		rate_no_server => _rate($marginal, $no_server),
		floor_files => \@floor_files,
		marginal_landings => \@landings,
	};
}

# A percentage rounded to two decimals, or 0 with no denominator.
sub _rate {
	my ($part, $whole) = @_;
	return 0 unless $whole;
	return 0 + sprintf('%.2f', $part / $whole * 100);
}

sub _refresh_rate_human {
	my ($report, $repo) = @_;
	my $w = $report->{'window'};
	my $label = $w->{'all'} ? 'all history' : 'last ' . ($w->{'count'} // 0);
	print "refresh replay - $label non-merge commits ($repo)\n";
	printf "  %-20s %d\n", 'product landings', $report->{'product'};
	printf "  %-20s %d\n", 'js/shell landings', $report->{'js_shell'};
	printf "  %-20s %d\n", 'no-server landings', $report->{'no_server'};
	printf "  %-20s %d\n", 'marginal refreshes', $report->{'marginal'};
	printf "  %-20s %.2f%%\n", 'rate (product)', $report->{'rate_product'};
	printf "  %-20s %.2f%%\n", 'rate (no-server)', $report->{'rate_no_server'};
	my @floor = @{ $report->{'floor_files'} };
	if (@floor) {
		print "\nfloor files (newest first)\n";
		for my $f ( @floor ) {
			printf "  %3d  %-12s %s\n", $f->{'landings'}, $f->{'last_commit'}, $f->{'file'};
		}
	}
	return;
}

sub main {
	my @argv = @_;
	my ($help, $json, $all, $repo);
	$repo = '.';
	my $count = 1000;
	for (my $i = 0; $i < @argv; $i++) {
		my $a = $argv[$i];
		if ($a eq '--help' || $a eq '-h') { $help = 1; }
		elsif ($a eq '--json') { $json = 1; }
		elsif ($a eq '--all') { $all = 1; }
		elsif ($a =~ /^--count=(\d+)$/) { $count = $1; }
		elsif ($a eq '--count' && defined $argv[$i + 1] && $argv[$i + 1] =~ /^\d+$/) {
			$count = $argv[++$i];
		}
		elsif ($a =~ /^--repo=(.+)$/) { $repo = $1; }
		elsif ($a eq '--repo' && defined $argv[$i + 1]) { $repo = $argv[++$i]; }
		elsif ($a eq '--') { last; }
		else { print STDERR "refresh_rate: unknown option $a (try --help)\n"; return 2; }
	}
	if ($help) {
		print <<'USAGE';
refresh_rate.pl - replay landings against the client file map, read-only

  perl scripts/refresh_rate.pl [--count N] [--all] [--json] [--repo DIR]

  --count N    how many non-merge commits to replay (default 1000)
  --all        replay the branch's whole history instead
  --json       print the same report as one stable JSON object
  --repo DIR   the git work tree to read (default the current directory)
  --help       this text

Classifies every changed path in each non-merge commit through the manager's
file->bucket map (@manager_bundle_files, %manager_app_scripts,
@manager_layout_files) and prints product landings, no-server landings,
marginal refreshes (a product landing with no server change that touches a
shell file), the rate of each, and the floor files that contributed. Writes
nothing.
USAGE
		return 0;
	}

	my $maps = refresh_rate_maps($repo);
	my $owners = refresh_rate_owners($maps);
	my $commits = refresh_rate_commits($repo, $all ? undef : $count);
	my $report = refresh_rate_report($commits, {
		owners => $owners,
		count => $count,
		all => $all ? 1 : 0,
	});

	if ($json) {
		print JSON::PP->new->canonical->encode($report), "\n";
		return 0;
	}
	_refresh_rate_human($report, $repo);
	return 0;
}

exit(main(@ARGV)) unless caller;

1;
