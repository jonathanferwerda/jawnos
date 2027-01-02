#!/usr/bin/perl

# Where does a name live? One line, instead of reading Index.pm (611 lines of
# names) or grepping nine part files to find one function.
#
#   perl scripts/where.pl app_release_sync
#   perl scripts/where.pl subs::path_name manager_misc10 action_7408
#   perl scripts/where.pl /js/manager/app.js
#   perl scripts/where.pl budget                     # a help topic
#   perl scripts/where.pl templates/apps/gallery.html.ep   # which topic covers it
#   perl scripts/where.pl cpuspy                     # a shareable probe, and what it answers
#   perl scripts/where.pl --tools                    # the scripts/tools shelf
#   perl scripts/where.pl --topics                   # the whole help registry
#   perl scripts/where.pl --context 6 guide_find_target
#   perl scripts/where.pl --terse path_name
#   perl scripts/where.pl --outline lib/JawnOS/Domain/Coding.pm   # its symbols
#
# The maps are read, never loaded: lib/JawnOS/Manager/Index.pm is %SUB (helper
# -> part) and lib/JawnOS/Domain/Loader.pm is %DOMAIN_MODULE (sub -> module).
# Routes are read from lib/JawnOS/Routes/*.pm, from the service scripts that
# register their own (perl/watch.pl), and help topics from
# perl/help/topics_*.pl, so nothing boots the app. A name neither map knows is
# searched for as a sub across the parts, the rest of lib/, perl/ and scripts/,
# then as a shareable tool in scripts/tools/ (the README catalog says what it
# answers and how to run it), then as a help topic, then as a declaration in a
# controller, a JavaScript file, a firmware sketch (jp/, jw/, jt/) or the
# Android app (android/: Java, Kotlin, C++), then as a
# mention that prints the matching line itself (capped by --limit). A name of
# several words is also matched where the source spells it apart with spaces or
# hyphens, so a guess written with underscores finds the phrase in prose. A miss
# prints up to three `near` lines - the nearest names, by edit distance for a
# typo and by shared word for a guessed name. A single
# JavaScript or firmware declaration
# arrives with its body (--body), because a location still costs a second read.
# When a map names a file that does not define the sub, the hit prints where it
# really is and says the map drifted - that is the audit, for free.
#
# Every lookup is recorded in the where_calls table (a hit or a miss, the minute
# and the machine), so Configure -> System can show the locator's hit rate beside
# the cost ledger. A miss also records the leads it printed, so
# scripts/where_audit.pl can say whether they were followed. --no-log skips the row.

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use Digest::SHA qw(sha1_hex);
use File::Find qw(find);
use File::Path qw(make_path);
use FindBin ();
use lib "$FindBin::Bin/../lib";
use Getopt::Long qw(GetOptionsFromArray);
use JSON::PP ();
use POSIX qw(strftime);
use Storable qw(nstore retrieve);
use Sys::Hostname qw(hostname);
use Time::HiRes ();

my @raw_argv   = @ARGV;
my $real_root  = abs_path("$FindBin::Bin/..");
my $root       = $real_root;
my $context    = 0;
# How many mention lines one answer prints. Named rows (`name =>`) print before
# prose, so a guessed phrase that is also a job name is not pushed off the list
# by the comments that spell it apart (t/96); the cap bounds the prose.
my $limit      = 12;
my $terse      = 0;
my $body_flag;
my $body_lines;
my $body_chars;
my $outline    = 0;
my $log_flag;
my $report_name;
my $report_at;
my $report_found;
my $report_note;
my $tech_name;
my $list_topics = 0;
my @near_offered;    # the leads the current miss printed, for the ledger
my $list_tools = 0;
my $help       = 0;
my $serve      = 0;
my $socket     = '';
my $log_enabled = 0;

# Static tree data, filled on each lookup run (once per CLI call, once per
# request in the serve worker so files created since the last call are seen).
my (@manager_files, @domain_files, @controller_files, @route_files, @service_files);
my (@tool_files, @js_files, @template_files, @embedded_files, @rust_files, @android_files);
my (@perl_extra_files, @perl_extra_mention, @mention_files);
my (%tool_path, %tool_catalog, %mapped, %basename, %FILE_EXT, %helper_part, %domain_file, %agent_entry, %grep_cand);
my $package_map;
my $package_at;
my $WHERE_CACHE_LOADED;   # cache file tried this pass (where_main resets it)
my $WHERE_CACHE_DATA;     # parsed cache hashref, or undef
my $WHERE_CACHE_VERSION_CACHE;
my $serve_worker = 0;
my %declared_cache;
my $in_agent = 0;
my $topics_cache;
my $where_pf_state;
my (%slurp_cache, %slurp_meta);
my $slurp_epoch = 1;

sub reset_options {
	$root = $real_root;
	$context = 0;
	$limit = 12;
	$terse = 0;
	$body_flag = undef;
	$body_lines = undef;
	$body_chars = undef;
	$outline = 0;
	$log_flag = undef;
	$report_name = undef;
	$report_at = undef;
	$report_found = undef;
	$report_note = undef;
	$tech_name = undef;
	$list_topics = 0;
	@near_offered = ();
	$list_tools = 0;
	$help = 0;
	$serve = 0;
	$socket = '';
	$in_agent = 0;
	return;
}

sub update_log_enabled {
	# Every lookup is evidence: a hit says the locator answered without a read, a
	# miss says the agent is about to grep. The row rides the same sync as the cost
	# ledger, so Configure -> System can show both. A fixture tree (--root) never
	# writes to the real database, and --no-log turns it off for a curious call.
	$log_enabled = (!defined $log_flag || $log_flag)
		&& $root eq $real_root
		&& !$ENV{'JAWNOS_WHERE_LOG_OFF'};
	return;
}

sub parse_options {
	my ($argv) = @_;
	reset_options();
	my @args = ref $argv eq 'ARRAY' ? @$argv : ();
	GetOptionsFromArray(\@args,
		'context=i'    => \$context,
		'limit=i'      => \$limit,
		'terse'        => \$terse,
		'body!'        => \$body_flag,
		'body-lines=i' => \$body_lines,
		'body-chars=i' => \$body_chars,
		'outline'      => \$outline,
		'log!'         => \$log_flag,
		'report=s'     => \$report_name,
		'at=s'         => \$report_at,
		'found=s'      => \$report_found,
		'note=s'       => \$report_note,
		'tech=s'       => \$tech_name,
		'topics'       => \$list_topics,
		'tools'        => \$list_tools,
		'root=s'       => \$root,
		'serve'        => \$serve,
		'socket=s'     => \$socket,
		'help'         => \$help,
	) or return 0;
	@ARGV = @args;
	$body_flag = 1 if defined $body_lines && !defined $body_flag;
	$body_lines = 16 unless defined $body_lines;
	$body_lines = 0 if $body_lines < 0;
	$body_chars = 2000 unless defined $body_chars;
	$body_chars = 0 if $body_chars < 0;
	update_log_enabled();
	return 1;
}

# Everything this locator prints is buffered by where_request and run through
# the privacy filter (including early returns): agents read source through
# where.pl, so bodies, context lines, mentions and help prose carry no private
# or censor-triggering terms. Fixed labels keep the output deterministic across
# processes. The script's own repo supplies the filter even when --root reads a
# fixture tree.
sub where_privacy_filter {
	my ($text) = @_;
	return $text unless defined $text && length $text;
	my $mod = (defined $ENV{'JAWNOS_PRIVACY_MODULE'} && length $ENV{'JAWNOS_PRIVACY_MODULE'})
		? $ENV{'JAWNOS_PRIVACY_MODULE'} : "$real_root/lib/JawnOS/Domain/PrivacyFilter.pm";
	unless (defined &subs::privacy_filter_apply) {
		return "[privacy filter unavailable: output withheld]\n" unless -f $mod;
		eval { require $mod; 1 } or return "[privacy filter unavailable: output withheld]\n";
	}
	unless ($where_pf_state) {
		$where_pf_state = eval { subs::privacy_filter_index_state() };
		return "[privacy filter unavailable: output withheld]\n" unless ref $where_pf_state eq 'HASH';
	}
	# Locator metadata is code, never prose: the kind/identifier columns, a path
	# with its line number (`help::<topic>\tperl/help/topics_apps.pl:106`) and the
	# indented rows such as `app:`, `end:` and `bytes:`. A help topic id, app
	# name or symbol that happens to sit on a filter word list must still resolve,
	# or the locator could not name the thing it found. Shield those fields, run
	# the filter over the remaining prose, bodies and snippets, then restore the
	# metadata verbatim. A body line arrives as two spaces plus code and can keep
	# a tab in its own indent, so only a row starting at column 0 (or the
	# indented `near' and `file' rows ending in a path) is a structured row; an
	# outline row carries a line number first and its symbol name stays filtered,
	# and a `key: value' row counts only with a single-token value.
	my @shielded;
	my $shield = sub {
		my ($s) = @_;
		push @shielded, $s;
		return "\x01P" . $#shielded . "\x02";
	};
	my %meta_key = map { $_ => 1 }
		qw(app end bytes start name topic id file path line page crate tool tools
		   tests verify source env help category template);
	my @lines = split /\n/, $text, -1;
	for my $i (0 .. $#lines) {
		my $line = $lines[$i];
		if ($line =~ /\t/ && $line !~ /\A\d+\t/ && (
			$line !~ /\A\s/
			|| $line =~ /\A  near\t\S+\t[\w.\/\-]+(?::\d+)?\z/
			|| $line =~ /\A  file\t[\w.\/\-]+(?::\d+)?\z/
		)) {
			my @f = split /\t/, $line, -1;
			for my $j (0 .. $#f) {
				next if !length $f[$j];
				my $keep = 0;
				$keep = 1 if $j <= 1;
				$keep = 1 if $j == 2 && $f[$j] =~ /\A[\w.\/\-]+(?::\d+)?\z/;
				$f[$j] = $shield->($f[$j]) if $keep;
			}
			$lines[$i] = join("\t", @f);
			next;
		}
		if ($line =~ /\A  ([a-z_]+):\s+(\S+)\z/ && $meta_key{$1}) {
			my ($key, $value) = ($1, $2);
			$lines[$i] = "  $key: " . $shield->($value);
		}
	}
	my $input = join("\n", @lines);
	my $out = eval { subs::privacy_filter_apply($where_pf_state, $input) };
	return "[privacy filter failed: output withheld]\n" unless defined $out;
	$out =~ s/\x01P(\d+)\x02/$shielded[$1]/g if @shielded;
	return $out;
}
# The lookup flow: every branch prints to the selected handle and returns an
# exit code, so the CLI wrapper and the serve worker share one implementation.
sub where_main {
$WHERE_CACHE_LOADED = undef;
$WHERE_CACHE_DATA = undef;
# An agent that acted on a hit can tell us whether it was the right one. This is
# a write, not a lookup: it records the verdict against the latest call for the
# same name and exits, so a report never grows the lookup counts.
if (defined $report_name) {
	return usage(2) unless length $report_name;
	my $verdict = shift @ARGV // '';
	$verdict = lc $verdict;
	return usage(2) unless $verdict eq 'right' || $verdict eq 'wrong' || $verdict eq 'miss';
	# A miss is only useful with the place that did work: it is the coverage gap
	# the audit exists to see, and without it the row says nothing new.
	if ($verdict eq 'miss' && !(defined $report_found && length $report_found)) {
		warn "where: a miss report needs --found, the place that did work\n";
		return 2;
	}
	return(report_feedback($report_name, $verdict, $report_at, $report_found, $report_note) ? 0 : 2);
}

# The second tier of help is a whole brief, not a location: hand it to the script
# that generates it rather than growing a second copy of that logic here. The
# child's stdout is captured so the ledger can price the bytes, then printed and
# its exit status passed on unchanged.
if (defined $tech_name) {
	return usage(2) unless length $tech_name;
	open my $tech_fh, '-|', $^X, "$root/scripts/agent_help.pl", $tech_name
		or die "where: cannot run scripts/agent_help.pl: $!\n";
	local $/;
	my $out = <$tech_fh> // '';
	close $tech_fh;
	my $status = $? >> 8;
	print $out;
	where_log("--tech $tech_name", ($status ? 0 : 1), 'tech', length $out);
	return $status;
}

return usage(2) unless $list_topics || $list_tools || @ARGV;

@manager_files = grep { -f $_ } map { glob "$root/lib/JawnOS/Manager/$_" }
	qw(Manager.pm Core1_tables_hooks.pm Core2_worker_boot.pm Part*.pm);
@domain_files     = grep { -f $_ } glob "$root/lib/JawnOS/Domain/*.pm";
@controller_files = grep { -f $_ } glob "$root/lib/JawnOS/Controller/*.pm";
@route_files      = grep { -f $_ } glob "$root/lib/JawnOS/Routes/*.pm";
%grep_cand = ();

# A service registers its own routes: the watch server owns /watch/* in
# perl/watch.pl, the teletype socket in perl/teletype.pl, the alarm's catch-all
# in perl/Alarm.pl. A large service may split into a subdirectory - the music
# routes are in perl/Music/, not perl/Music.pl - so this walks perl/ instead of
# listing its top level. They are searched only when the route table has no
# exact match, so the common lookup still reads one table.
@service_files = source_files(dirs => ['perl'], ext => [qw(pl)]);

# --- the shareable tool shelf ------------------------------------------------
#
# scripts/tools/ holds the probes an agent may run instead of writing a throwaway:
# each takes arguments and carries no ticket, token, cookie, phone number, MAC,
# signatorial or person's path. The catalog is the README's table, so a bare name
# answers with its purpose and example, and --tools lists the shelf. A file with
# no row still resolves and says so - the catalog is checked, not trusted.
@tool_files = sort grep { m{/scripts/tools/[^/]+\.(?:sh|py|pl)\z} }
	grep { -f $_ } glob "$root/scripts/tools/*";
%tool_path = ();    # basename or stem (lower-case) -> path
%tool_catalog = (); # the same keys -> { name, file, answers, example, mode }
{
	for my $path (@tool_files) {
		my ($base) = $path =~ m{([^/]+)\z} or next;
		my ($stem) = $base =~ /^(.+?)\.[^.]+$/ or next;
		$tool_path{ lc $base } = $path;
		$tool_path{ lc $stem } = $path;
	}

	my $text = slurp("$root/scripts/tools/README.md") // '';
	for my $line (split /\n/, $text, -1) {
		next unless $line =~ /^\s*\|/;
		my @cell = split /\|/, $line, -1;
		shift @cell;
		pop @cell;
		next unless @cell == 4;
		my ($file) = $cell[0] =~ /`([^`]+\.(?:sh|py|pl))`/i or next;
		my ($stem) = $file =~ /^(.+?)\.[^.]+$/;
		my $row = {
			'name'    => $stem,
			'file'    => $file,
			'answers' => catalog_cell($cell[1]),
			'example' => catalog_cell($cell[2]),
			'mode'    => catalog_cell($cell[3]),
		};
		$tool_catalog{ lc $file } = $row;
		$tool_catalog{ lc $stem } = $row;
	}
}

sub catalog_cell {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/^\s+|\s+$//g;
	$text =~ s/^`|`$//g;
	return $text;
}

# --- source groups the locator can search -----------------------------------
#
# The name maps cover lib/ only. The app's JavaScript, the templates and the
# three firmware trees (jp alarm clock, jw watch, jt panel) are scanned here so
# a name that lives outside lib/ is still one command away. Generated trees are
# pruned, never read: .pio/build and __pycache__ are build output, and the
# firmware's generated model/font headers are bigger than any hand-written
# source, so a size cap keeps them out without a name blacklist to maintain.
@js_files = source_files(
	dirs       => ['public/js', 'js', 'src', 'app'],
	ext        => [qw(js)],
	skip_names => qr/^(?:jquery|jquery-ui|moment)\.js$/,
);
@template_files = source_files(
	dirs => ['templates'],
	ext  => [qw(ep)],
);
@embedded_files = source_files(
	dirs      => [qw(jp jw jt firmware)],
	ext       => [qw(ino cpp cc c h hpp py)],
	max_bytes => 131072,
);
# Rust is the engine (engine/src, engine/crates/*/src) and any src/app crate;
# walking it makes a Rust function as findable as a Perl sub or JS function.
@rust_files = source_files(
	dirs => [qw(engine src app)],
	ext  => [qw(rs)],
);
# The Android app (android/ in this tree: Java, Kotlin and C++). Build output
# (.gradle, build, .cxx, externalNativeBuild) is pruned in source_files; the
# size cap keeps a generated blob out of a lookup without a name blacklist.
@android_files = source_files(
	dirs      => ['android'],
	ext       => [qw(java kt kts c cc cpp h hpp)],
	max_bytes => 524288,
);

# lib/, perl/ and scripts/ all sit outside the name maps, so a name defined in a
# domain part, a service script or help.pl used to fall through to "no X in the
# tree". lib/ is walked whole instead of by a list of remembered subdirectories:
# Sco, Ble, PDF and Database hold subs too, and a hand-kept list of globs is how
# a module went missing (music_root in lib/JawnOS/Sco/Hold.pm). Tests belong here
# as well: a helper that only exists in t/ is still a real location.
%mapped = map { $_ => 1 } (@manager_files, @domain_files, @controller_files, @route_files);
@perl_extra_files = sort grep { !$mapped{$_} }
	source_files(dirs => [qw(lib perl scripts t src app)], ext => [qw(pl pm t)]);
# A test file is a place a sub can be declared, but its fixture strings are not
# evidence a name exists: mention-search would find the test's own 'no such name'
# probe and call it a hit. Definitions in t/ stay in scope.
@perl_extra_mention = grep { $_ !~ m{/t/[^/]+\.t\z} } @perl_extra_files;

# The files a name may be mentioned in, in one place: the literal pass and the
# phrase pass below must read the same tree, or a guessed name and its spelling
# disagree about where to look.
@mention_files = (
	@manager_files, @domain_files, @controller_files, @route_files,
	@perl_extra_mention, @js_files, @template_files, @embedded_files,
	@rust_files, @android_files,
);

# A bare filename is a real query: `watch.pl` should answer with the file, not
# the comments that mention it. Every source group above is already in memory,
# so this map costs one pass and no extra walk.
%basename = ();
{
	my %seen;
	for my $file (@manager_files, @domain_files, @controller_files, @route_files,
		@perl_extra_files, @service_files, @js_files, @template_files, @embedded_files,
		@rust_files, @android_files)
	{
		next if $seen{$file}++;
		my ($base) = $file =~ m{([^/]+)\z} or next;
		$basename{ lc $base } //= [];
		push @{ $basename{ lc $base } }, $file;
	}
}
# The extensions a bare filename may carry. A version string or a number is
# not a file, so an unknown extension falls through to the symbol lookup.
%FILE_EXT = map { $_ => 1 } qw(pm pl t js ep ino c h cc cpp hpp py rs java kt kts);

# A Perl package name (`JawnOS::Audio::SystemMix`, or `Audio::Engine` for a
# suffix) names a file, not a sub. Build the map lazily: most lookups never ask
# for a package, and the walk reads only the Perl sources the locator lists.
# Tests are left out, so a fixture's `package Thing;` cannot answer a query.
$package_map = undef unless $serve_worker;
sub package_files {
	if (defined $package_map && $serve_worker && time() - ($package_at // 0) > 30) {
		$package_map = undef;
	}
	return $package_map if defined $package_map;
	my %map;
	for my $file (@manager_files, @domain_files, @controller_files, @route_files,
		@perl_extra_mention, @service_files)
	{
		my $text = slurp($file) // next;
		next unless index($text, 'package') >= 0;
		my %declared;
		# An index scan for the literal first: a /m regex over every Perl file
		# spent over a second per lookup, while index plus a line-start check
		# reads the same declarations in a twentieth of the time.
		my $pos = 0;
		while (($pos = index($text, 'package', $pos)) >= 0) {
			my $ls = rindex($text, "\n", $pos) + 1;
			$ls = 0 if $ls < 0;
			my $prefix = substr($text, $ls, $pos - $ls);
			my $rest = substr($text, $pos, 500);
			$pos += 7;
			next unless $prefix =~ /^[ \t\r]*\z/;
			next unless $rest =~ /^package\s+([A-Za-z_]\w*(?:::\w+)*)\s*;/;
			push @{ $map{$1} }, $file unless $declared{$1}++;
		}
	}
	$package_map = \%map;
	$package_at = time();
	return $package_map;
}

# Packages that share a bare word as their last segment (the ambiguous-package
# count package_lookup uses for its near leads).
sub package_last_segment_count {
	my ($name) = @_;
	my $map = package_files();
	my $count = 0;
	for my $pkg (keys %$map) {
		$count++ if (split /::/, $pkg)[-1] eq $name;
	}
	return $count;
}

# Answer a package query with the file that declares it. A full name looks for
# an exact match, then for a package that ends with it on a `::` boundary
# (`Audio::Engine` -> `JawnOS::Audio::Engine`). A bare word is answered when
# exactly one file declares that last segment; a small ambiguity (two to five
# packages) prints its candidates as `near package` leads, while a broad one
# (`Manager`, `subs`) still falls through to a mention search.
sub package_lookup {
	my ($name) = @_;
	my $map = package_files();
	my @found;    # [ package, file ]
	my $near = 0;

	if ($name =~ /::/) {
		my @pkgs;
		if ($map->{$name}) { @pkgs = ($name) }
		else { @pkgs = grep { /\Q::$name\E\z/ } sort keys %$map }
		for my $pkg (@pkgs) {
			push @found, map { [ $pkg, $_ ] } @{ $map->{$pkg} };
		}
	}
	else {
		my @pkgs = grep { (split /::/, $_)[-1] eq $name } sort keys %$map;
		return 0 unless @pkgs;
		if (@pkgs == 1) {
			my @files = @{ $map->{ $pkgs[0] } };
			return 0 unless @files == 1;
			push @found, [ $pkgs[0], $files[0] ];
		}
		elsif (@pkgs <= 5) {
			# A small ambiguity is a lead, not silence: Engine is audio and video.
			$near = 1;
			for my $pkg (@pkgs) {
				push @found, map { [ $pkg, $_ ] } @{ $map->{$pkg} };
			}
		}
		else {
			return 0;
		}
	}

	return 0 unless @found;
	my $kind = $near ? 'near package' : 'package';
	my %seen;
	my $hits = 0;
	for my $pair (@found) {
		next if $seen{ $pair->[0] . "\0" . $pair->[1] }++;
		print $kind, "\t$pair->[0]\t", rel($pair->[1]), "\n";
		file_lookup(rel($pair->[1]));
		last if ++$hits >= $limit;
	}
	return $hits;
}

# The file lists below are a File::Find walk of every scanned directory, and
# the help-topic registry parses every perl/help/topics_*.pl: together most of
# a lookup's CPU. Both are kept in a Storable cache under the git common dir,
# keyed per checkout root and by a SHA-1 of this script's source. A list is
# valid while every directory it was built from still has its recorded mtime:
# adding, removing or renaming a file changes its directory's mtime, so a new
# file is always seen - including in the serve worker, which runs a fresh pass
# per request. A tree without git (a fixture --root) simply walks as before.
sub file_sig {
	my ($path) = @_;
	my @st = Time::HiRes::stat($path);
	return @st ? sprintf('%.6f:%d', $st[9], $st[7]) : '';
}

# A cache file lives in a shared writable .git: accept only plain data after
# retrieve (hashes, arrays, scalars, JSON::PP booleans, depth-capped), so a
# tampered Storable file cannot revive objects or fire thaw hooks.
sub cache_plain_data {
	my ($v, $depth) = @_;
	$depth = 0 unless defined $depth;
	return 0 if $depth > 32;
	return 1 if !defined $v || !ref $v;
	my $r = ref $v;
	return 1 if $r eq 'JSON::PP::Boolean';
	return 0 unless $r eq 'HASH' || $r eq 'ARRAY';
	if ($r eq 'HASH') {
		for my $k (keys %$v) {
			return 0 if ref $k;
			return 0 unless cache_plain_data($v->{$k}, $depth + 1);
		}
		return 1;
	}
	for my $e (@$v) { return 0 unless cache_plain_data($e, $depth + 1); }
	return 1;
}

sub where_cache_version {
	return $WHERE_CACHE_VERSION_CACHE if defined $WHERE_CACHE_VERSION_CACHE;
	my $sha = eval {
		open(my $fh, '<', __FILE__) or die;
		binmode $fh;
		local $/;
		my $src = <$fh>;
		close $fh;
		sha1_hex(defined $src ? $src : '');
	};
	$WHERE_CACHE_VERSION_CACHE = defined $sha && length $sha ? $sha : 'v1';
	return $WHERE_CACHE_VERSION_CACHE;
}

sub where_cache_file {
	my $dot = "$root/.git";
	my $common = '';
	if (-d $dot) { $common = $dot; }
	elsif (-f $dot) {
		open(my $fh, '<', $dot) or return '';
		my $line = <$fh>;
		close $fh;
		my ($gd) = ($line // '') =~ /^gitdir:\s*(.+?)\s*$/;
		return '' unless defined $gd && length $gd;
		$gd = "$root/$gd" unless $gd =~ m{^/};
		if ($gd =~ s{/worktrees/[^/]+$}{}) { $common = -d $gd ? $gd : ''; }
		else { $common = -d $gd ? $gd : ''; }
	}
	return '' unless length $common && -d $common;
	return "$common/jawnos-cache/where-" . sha1_hex($root) . '.sto';
}

sub where_cache {
	unless (defined $WHERE_CACHE_LOADED) {
		$WHERE_CACHE_LOADED = 1;
		my $path = where_cache_file();
		if (length $path && -f $path) {
			my $d = eval { retrieve($path) };
			if (ref $d eq 'HASH'
				&& ($d->{'version'} // '') eq where_cache_version()
				&& ($d->{'root'} // '') eq $root
				&& ref $d->{'specs'} eq 'HASH'
				&& cache_plain_data($d)) {
				$WHERE_CACHE_DATA = $d;
			}
		}
	}
	$WHERE_CACHE_DATA ||= { 'version' => where_cache_version(), 'root' => $root, 'specs' => {} };
	return $WHERE_CACHE_DATA;
}

sub where_cache_save {
	my $d = $WHERE_CACHE_DATA or return;
	my $path = where_cache_file();
	return unless length $path;
	my ($cdir) = $path =~ m{^(.*)/[^/]+$};
	unless (-d $cdir) { eval { make_path($cdir) }; }
	return unless -d $cdir;
	my $tmp = "$path.$$.tmp";
	if (eval { nstore($d, $tmp); 1 }) {
		rename($tmp, $path) or unlink $tmp;
	}
	else {
		unlink $tmp;
	}
	return;
}

sub source_files {
	my (%spec) = @_;
	my %ext    = map { $_ => 1 } @{ $spec{'ext'} };
	my $skip   = $spec{'skip_names'};
	my $max    = $spec{'max_bytes'};
	my @dirs   = @{ $spec{'dirs'} };
	my $cd = where_cache();
	my $key = join("\x1f", @dirs) . "\x1e" . join(',', sort keys %ext)
		. "\x1e" . (defined $skip ? "$skip" : '');
	my $ent = $cd->{'specs'}{$key};
	if (ref $ent eq 'HASH' && ref $ent->{'files'} eq 'ARRAY' && ref $ent->{'dirs'} eq 'HASH') {
		my $ok = 1;
		for my $d (keys %{ $ent->{'dirs'} }) {
			my $sig = file_sig("$root/$d");
			if (!length $sig || $sig ne ($ent->{'dirs'}{$d} // '')) { $ok = 0; last }
		}
		if ($ok) {
			my @out;
			for my $rel (@{ $ent->{'files'} }) {
				my $path = "$root/$rel";
				next if $max && -s $path > $max;
				push @out, $path;
			}
			return sort @out;
		}
	}

	my (@out, %dirsig);
	for my $dir (@dirs) {
		my $base = "$root/$dir";
		next unless -d $base;
		$dirsig{$dir} = file_sig($base);
		find({
			no_chdir => 1,
			wanted   => sub {
				my $path = $File::Find::name;
				if (-d $path) {
					if ($path =~ m{/(?:\.pio|\.gradle|\.cxx|build|externalNativeBuild|__pycache__|node_modules|target)(?:/|\z)}) {
						$File::Find::prune = 1;
						return;
					}
					$dirsig{ rel($path) } = file_sig($path);
					return;
				}
				return unless -f $path;
				my ($name) = $path =~ m{([^/]+)\z};
				return if $skip && $name =~ $skip;
				my ($ext) = $name =~ /\.([^.]+)\z/ or return;
				return unless $ext{ lc $ext };
				push @out, $path;
			},
		}, $base);
	}
	my @files = sort @out;
	$cd->{'specs'}{$key} = {
		'dirs' => \%dirsig,
		'files' => [ map { my $r = $_; $r =~ s{^\Q$root\E/+}{}; $r } @files ],
	};
	where_cache_save();
	return $max ? grep { -s $_ <= $max } @files : @files;
}

$topics_cache = undef;

if ($list_topics) {
	# --topics is a flag, so a pattern to filter by arrives in @ARGV. No pattern
	# keeps the whole registry in the one-line form agents already parse.
	my @wanted = grep { length } map { topic_token($_) } @ARGV;
	# The ledger row for a flag names the pattern too: a bare `--topics` row cannot
	# say what was asked, and a reader cannot tell it from a code name.
	my $label = '--topics' . (@ARGV ? ' ' . join(' ', @ARGV) : '');
	my $out = '';
	my $matched = 0;
	for my $t (@{ topics() }) {
		next if @wanted && !grep { topic_matches($t, $_) } @wanted;
		$out .= 'help::' . $t->{'id'} . "\t" . rel($t->{'file'}) . ':' . $t->{'line'} . "\n";
		$matched++;
	}
	# An empty answer is not an answer: a pattern that matches nothing is the
	# miss this script exists to make visible, not a quiet exit 0.
	if (@wanted && !$matched) {
		warn 'where: no help topic matches ', join(' ', @ARGV), "\n";
		where_log($label, 0, 'topics', 0);
		return 1;
	}
	print $out;
	where_log($label, ($matched ? 1 : 0), 'topics', length $out);
	return 0;
}

if ($list_tools) {
	# Like --topics: an optional pattern arrives in @ARGV and matches the tool's
	# name or the symptom it answers. The line is the catalog row, so listing the
	# shelf and looking one tool up print the same words.
	my @wanted = grep { length } map { lc($_) } @ARGV;
	my $label = '--tools' . (@ARGV ? ' ' . join(' ', @ARGV) : '');
	my $out = '';
	my $matched = 0;
	for my $path (@tool_files) {
		my ($base) = $path =~ m{([^/]+)\z} or next;
		my ($stem) = $base =~ /^(.+?)\.[^.]+$/ or next;
		my $row = $tool_catalog{ lc $base } // $tool_catalog{ lc $stem };
		my $answers = $row ? $row->{'answers'} : '(no row in scripts/tools/README.md)';
		next if @wanted && !grep {
			index(lc($stem), $_) >= 0 || index(lc($answers), $_) >= 0
		} @wanted;
		$out .= 'tool::' . $stem . "\t" . rel($path) . ":1\t" . $answers . "\n";
		$matched++;
	}
	if (@wanted && !$matched) {
		warn 'where: no tool matches ', join(' ', @ARGV), "\n";
		where_log($label, 0, 'tools', 0);
		return 1;
	}
	print $out;
	where_log($label, ($matched ? 1 : 0), 'tools', length $out);
	return 0;
}

# --- the two name maps ------------------------------------------------------

%helper_part = ();
{
	my $text = slurp("$root/lib/JawnOS/Manager/Index.pm") // '';
	while ($text =~ /'([A-Za-z_][A-Za-z0-9_]*)'\s*=>\s*'(JawnOS\/Manager\/[^']+)'/g) {
		$helper_part{$1} = "$root/lib/$2";
	}
}

%domain_file = ();
{
	my $text = slurp("$root/lib/JawnOS/Domain/Loader.pm") // '';
	while ($text =~ /'(JawnOS::Domain::[A-Za-z0-9_]+)'\s*for\s+qw\(([^)]*)\)/g) {
		my ($module, $names) = ($1, $2);
		my $file = join('/', "$root/lib", split /::/, $module) . '.pm';
		next unless -f $file;
		$domain_file{$_} = $file for split ' ', $names;
	}
}

# --- the local agents -------------------------------------------------------
#
# The four local agents are words people and agents use - "where is the Guide?"
# - but no symbol carries the name, and two of them have no help topic either.
# A bare `guide` used to answer with the comments that mention it, which is what
# sent an agent looking for the Guide to grep. Only the entry-point names are
# written here; the locations are resolved by the ordinary lookup, so a moved
# sub still prints its real line. `pen` and `evaluation` are help topics, so
# topic_lookup answers those before this table is reached.
%agent_entry = (
	guide => {
		app   => 'help',
		route => '/manager/help/ask',
		names => [ 'subs::evaluation_model_call', 'actions_prompt' ],
		note  => 'the Guide: help.pl rules, POST /manager/help/ask, the shared model wire',
	},
	coding => {
		app   => 'coding',
		names => [ 'coding_execute', 'coding_system_prompt', 'codingChatSend' ],
		file  => 'templates/apps/coding_chat.html.ep',
		note  => 'the Coding agent: coding.js, coding_chat.html.ep, coding_execute',
	},
);
$in_agent = 0;

# --- the lookup -------------------------------------------------------------

if ($outline) {
	my $ok  = 0;
	my $out = '';
	for my $raw (@ARGV) {
		my $abs = $raw =~ m{^/} ? $raw : "$root/$raw";
		unless (-f $abs) {
			warn "where: no file $raw (--outline reads a file; '$raw' alone looks up a name)\n";
			next;
		}
		$out .= "$raw\n" if @ARGV > 1;
		for my $symbol ( outline_symbols($abs) ) {
			$out .= $symbol->[0] . "\t" . $symbol->[1] . ' ' . $symbol->[2] . "\n";
		}
		$ok = 1;
	}
	print $out;
	where_log('--outline' . (@ARGV ? ' ' . join(' ', @ARGV) : ''), $ok, 'outline', length $out);
	return($ok ? 0 : 1);
}

my $found = 0;
for my $raw (@ARGV) {
	my ($name, $hint) = normalize($raw);
	unless (defined $name && length $name) {
		warn "where: '$raw' is not a name\n";
		next;
	}
	# Capture the hit so the ledger can record what this name cost to print.
	@near_offered = ();
	my ($text, $hits) = capture_stdout(sub { lookup($raw, $name, $hint) });
	print $text;
	where_log($name, $hits, 'name', length $text);
	$found += $hits;
}
return($found ? 0 : 1);
}

# --- subs -------------------------------------------------------------------

# Files that contain a literal name, from git grep (native, parallel, tracked
# plus every untracked non-ignored file). Ignored build output, worktrees and
# backups are intentionally left out: scanning them made one missed lookup cost
# tens of seconds and a gigabyte of memory on a grown tree. The lookup passes
# still apply their own regex; this only skips files the literal cannot occur in.
# undef means git could not answer (not a checkout, or a git error), so the
# caller scans its whole list instead of trusting a partial candidate set.
sub candidate_set {
	my ($literal, $icase) = @_;
	$literal = '' unless defined $literal;
	return undef unless length $literal;
	my $key = ($icase ? 'i' : 's') . "\0" . $literal;
	return $grep_cand{$key} if exists $grep_cand{$key};
	# Only the trees the locator scans: docs, database, qa and releases hold no
	# mention candidate and were most of git grep's work.
	my @grep_dirs = grep { -d "$root/$_" }
		qw(lib perl scripts t public/js js templates jp jw jt firmware engine src app android);
	my @cmd = ('git', '-C', $root, 'grep', '--untracked', '--exclude-standard',
		'-l', '-z', '-F');
	push @cmd, '-i' if $icase;
	push @cmd, '-e', $literal, '--', (@grep_dirs ? @grep_dirs : '.');
	my $pid = open(my $fh, '-|', @cmd);
	return $grep_cand{$key} = undef unless $pid;
	my %set;
	{
		local $/ = "\0";
		while (my $p = <$fh>) {
			$p =~ s/\0\z//;
			next unless length $p;
			$set{"$root/$p"} = 1;
		}
	}
	close $fh;
	my $st = $? >> 8;
	# 0 = matches, 1 = no matches; anything else is a git error: do not trust it.
	return $grep_cand{$key} = undef unless $st == 0 || $st == 1;
	return $grep_cand{$key} = \%set;
}

sub lookup {
	my ($raw, $name, $hint) = @_;

	# A file is looked up before a route path, so an absolute path to a template
	# is not mistaken for the route that serves it. A route path that is also a
	# real file under the root would win, which the route table does not do.
	my $candidate = $raw =~ m{^/} ? $raw : "$root/$raw";
	if ($raw =~ m{/} && -f $candidate) {
		my $hits = file_lookup($raw);
		return $hits if $hits;
		# A real file with no topic is a coverage gap, not a miss: say so.
		my $rel = $raw;
		my $prefix = $root;
		$prefix =~ s{/+$}{};
		$rel =~ s{^\Q$prefix\E/+}{};
		print "$rel\t(no help topic names this file)\n";
		return 1;
	}

	return route_path($raw) if $raw =~ m{^/};
	return route_action($name) if $name =~ /^action_\d+$/;

	# A bare filename (`watch.pl`, `SystemMix.pm`) is a file query, not a
	# symbol: answer with the file, and the topic that names it when one does.
	if ($name !~ m{/} && $name =~ /\.([A-Za-z0-9]+)\z/ && $FILE_EXT{ lc $1 }) {
		my @files = grep { -f $_ } @{ $basename{ lc $name } || [] };
		if (@files) {
			my $hits = 0;
			for my $file (sort @files) {
				my $rel = rel($file);
				print "file\t$rel\n";
				file_lookup($rel);
				last if ++$hits >= $limit;
			}
			return $hits;
		}
	}

	# A package is a file query too: `JawnOS::Audio::SystemMix`, or the suffix
	# `Audio::Engine`. The bare last segment is a fallback after declarations.
	if ($name =~ /::/) {
		my $pkg = package_lookup($name);
		return $pkg if $pkg;
	}

	my @order = $hint && $hint eq 'domain' ? qw(domain manager) : qw(manager domain);
	for my $which (@order) {
		if ($which eq 'manager' && exists $helper_part{$name}) {
			return emit($name, 'Manager', $helper_part{$name});
		}
		if ($which eq 'domain' && exists $domain_file{$name}) {
			return emit($name, 'subs', $domain_file{$name});
		}
	}

	# Neither map knows it: look for the declaration itself, then for a help
	# topic that answers to the name, then for a mention.
	#
	# A shareable probe is a name worth spending a lookup on before the generic
	# declaration search: scripts/tools/ is the curated shelf, and the catalog
	# row is the answer an agent actually wanted.
	my $tool = tool_lookup($name);
	return $tool if $tool;

	# Perl first, because the two maps only cover lib/ and a part is still the
	# most likely home. A help topic keeps its priority over a same-named JS
	# function, the way help() resolves it. Then the declaration in a controller,
	# the app's JavaScript or a firmware sketch.
	my $cand = candidate_set($name);
	for my $file (@manager_files, @domain_files) {
		next if $cand && !$cand->{$file};
		my $line = find_sub($file, $name);
		return emit($name, undef, $file, $line) if $line;
	}

	my $topic = topic_lookup($name);
	return $topic if $topic;

	# A local agent's name is not a symbol and may not be a topic: answer with the
	# entry points before the mention pass, whose hits for these words are only
	# comments about the agent.
	my $agent = agent_lookup($name);
	return $agent if $agent;

	my @decl;
	for my $file (@controller_files, @perl_extra_files, @js_files, @embedded_files, @android_files) {
		next if $cand && !$cand->{$file};
		my $line = find_definition($file, $name) or next;
		push @decl, [ $file, $line ];
		last if @decl >= $limit;
	}

	# A plain `const NAME = value` is a declaration, but a local variable of a
	# name that a real function also has is not the answer, so weak hits wait
	# until nothing stronger matched.
	if (!@decl) {
		for my $file (@js_files) {
			next if $cand && !$cand->{$file};
			my $line = find_definition($file, $name, 'weak') or next;
			push @decl, [ $file, $line ];
			last if @decl >= $limit;
		}
	}

	if (@decl) {
		# One declaration in a language with no package is the common case, and
		# its body is the answer: print it without a second read. Several hits
		# are a choice, so locations alone keep the output small.
		my $auto = @decl == 1 && !is_perl($decl[0][0]);
		print_declaration($name, $_->[0], $_->[1], $auto) for @decl;
		# A bare word that is also a small package ambiguity (2-5 packages, e.g.
		# Audio::Engine and Video::Engine for `Engine`) still prints the near
		# package leads beside a non-Perl declaration; a qualified name, a unique
		# package or a broad one answers with the declaration alone.
		if ($name !~ /::/ && $auto) {
			my $segments = package_last_segment_count($name);
			return scalar @decl unless $segments >= 2 && $segments <= 5;
		}
		else {
			return scalar @decl;
		}
	}

	# A bare word may be a package's last segment (`SystemMix`), but a sub of
	# that name already won above and an ambiguous package falls through.
	if ($name !~ /::/) {
		my $pkg = package_lookup($name);
		return $pkg if $pkg;
	}

	# Rust declarations are the engine's fallback: a name already declared in
	# Perl, JS or firmware keeps its first answer, and a Rust fn/struct is
	# found when nothing else declares it.
	my @rust_decl;
	for my $file (@rust_files) {
		next if $cand && !$cand->{$file};
		my $line = find_definition($file, $name) or next;
		push @rust_decl, [ $file, $line ];
		last if @rust_decl >= $limit;
	}
	if (@rust_decl) {
		my $auto = @rust_decl == 1;
		print_declaration($name, $_->[0], $_->[1], $auto) for @rust_decl;
		return scalar @rust_decl;
	}

	# Nothing declares it: show the lines that mention it, with their text. A
	# bare file:line cannot be judged without opening the file - the cost this
	# script exists to avoid - so a mention prints grep's matching line too.
	#
	# The pass also remembers every `sub` it reads. On a full miss nothing stops
	# it early, so that is the whole tree for free, and a miss is usually a guess
	# one or two edits off a name that does exist: the nearest few print as `near`
	# lines, so the agent's next call lands.
	my $hits = 0;
	for my $file (@mention_files) {
		next if $cand && !$cand->{$file};
		my $text = slurp($file) // next;
		# Most files do not contain the name; skip the line split for them.
		next if index($text, $name) < 0;
		my $n = 0;
		for my $line (split /\n/, $text, -1) {
			$n++;
			next unless $line =~ /(?<![\w:])\Q$name\E(?!\w)/;
			print '  ', rel($file), ":$n:", mention_text($line), "\n";
			last if ++$hits >= $limit;
		}
		last if $hits >= $limit;
	}
	# A guessed name is often a phrase the source spells apart: the underscore
	# becomes a space in prose. The pass above keys on the underscore, which the
	# prose does not carry, so a name made of words gets a second, looser pass
	# when the literal one found nothing.
	$hits = phrase_mentions($name, $limit) unless $hits;
	unless ($hits) {
		warn "where: no $name in the tree (maps, subs, declarations, references)\n";
		print_near($name, collect_declared());
	}
	return $hits;
}

# Candidate names for the `near` lines on a miss: every Perl sub the mention
# files declare, with the line it sits on. Collected only when the miss needs
# it, so the common lookup never pays for a declaration sweep.
sub collect_declared {
	my $now = time();
	my $hit = $declared_cache{$root};
	return $hit->{'declared'} if $hit && $now - $hit->{'at'} < 30;
	my %declared;
	for my $file (@mention_files) {
		my $text = slurp($file) // next;
		next unless $text =~ /^[ \t]*sub\s+\w+/m;
		my $line = 1;
		my $last = 0;
		while ($text =~ /^[ \t]*sub\s+(\w+)/mg) {
			my $pos = $-[0];
			$line += (substr($text, $last, $pos - $last) =~ tr/\n//);
			$last = $pos;
			$declared{$1} //= rel($file) . ":$line";
		}
	}
	$declared_cache{$root} = { at => $now, declared => \%declared };
	return \%declared;
}

# When a guessed name is a phrase the source spells with a space or a hyphen,
# match its words in order, joined by a short run of punctuation or space. The
# order and the short gap are the point: a long line that happens to hold both
# words far apart is not evidence, and a two-word name is not a wildcard. Only
# names with an underscore are eligible, so a plain typo still gets its near
# lines instead of prose.
sub phrase_mentions {
	my ($name, $limit) = @_;
	return 0 unless $name =~ /_/;
	my @word = grep { length } split /_+/, $name;
	return 0 unless @word >= 2;
	my $joined = join('[^A-Za-z0-9]{0,3}', map { quotemeta } @word);
	my $re = qr/(?<![A-Za-z0-9])$joined(?![A-Za-z0-9])/i;

	my $hits = 0;
	my @deferred;
	my $cand = ($word[0] =~ /^[A-Za-z0-9_]{2,}$/) ? candidate_set($word[0], 1) : undef;
	for my $file (@mention_files) {
		next if $cand && !$cand->{$file};
		my $text = slurp($file) // next;
		next unless $text =~ $re;
		my $n = 0;
		for my $line (split /\n/, $text, -1) {
			$n++;
			# A generated line - the `our (...)` block every part repeats, a
			# help prompt, a long JSON default - can hold the words by
			# accident and says nothing about the concept. Prose is short.
			next if length($line) > 500;
			next unless $line =~ $re;
			# A named row declares the phrase (the `%JOB` row in perl/jobs.pl
			# is `{ name => 'crew advert sync', ... }`); a comment only
			# mentions it. Print the declarations first so a run of prose
			# cannot fill the cap before the row that answers the guess.
			if ($line =~ /\bname\s*=>/ && $line !~ /^\s*#/) {
				print '  ', rel($file), ":$n:", mention_text($line), "\n";
				last if ++$hits >= $limit;
			}
			else {
				# Only the earliest prose can ever print: named rows that
				# follow still rank above it, and the cap bounds the rest.
				push @deferred, [ rel($file), $n, mention_text($line) ]
					if @deferred < $limit;
			}
		}
		last if $hits >= $limit;
	}
	for my $row (@deferred) {
		print '  ', $row->[0], ':', $row->[1], ':', $row->[2], "\n";
		last if ++$hits >= $limit;
	}
	return $hits;
}

# Rank the names the miss pass saw and print the closest few. Two misses look
# alike and want different answers: a typo is one or two edits from a name that
# exists, while a guess is a name that does not exist at all but whose words do.
#
# Edit distance settles only the first. A guessed name can land two edits from
# an unrelated helper, so those lines would mislead; the guess is answered by
# the words it is made of, longest shared word first. Typos print first because
# when one exists it is almost always the answer, and three lines is the cap.
sub print_near {
	my ($name, $declared) = @_;

	my %seen = %$declared;
	for my $map (\%helper_part, \%domain_file) {
		for my $key (keys %$map) {
			$seen{$key} //= rel($map->{$key});
		}
	}

	my @picked;
	my %taken;
	my $conclusive = 0;
	for my $typo (typo_near($name, \%seen)) {
		push @picked, $typo;
		$taken{ $typo->[0] } = 1;
		# One edit is the answer, not a ranking: do not pad it with guesses.
		$conclusive = 1 if $typo->[2] == 1;
		last if $conclusive || @picked >= 2;
	}
	unless ($conclusive) {
		for my $guess (word_near($name, \%seen)) {
			next if $taken{ $guess->[0] };
			push @picked, $guess;
			last if @picked >= 3;
		}
	}
	print "  near\t$_->[0]\t$_->[1]\n" for @picked;
	push @near_offered, $_->[0] for @picked;
	return;
}

# The one- or two-edit candidates, nearest first. Short names get one edit, not
# two: two edits from `loop` reaches `login`, which is not a typo of it.
sub typo_near {
	my ($name, $seen) = @_;

	my $max = length($name) < 6 ? 1 : 2;
	my @near;
	for my $candidate (keys %$seen) {
		next if $candidate eq $name;
		next if abs(length($candidate) - length($name)) > $max;
		my $distance = edit_distance($name, $candidate, $max);
		next unless defined $distance;
		push @near, [ $distance, length($candidate), $candidate ];
	}
	@near = sort {
		$a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] || $a->[2] cmp $b->[2]
	} @near;
	return map { [ $_->[2], $seen->{ $_->[2] }, $_->[0] ] } @near;
}

# Names that share a whole word with the query, ranked by how many words they
# share and then by how long those words are: `gate` in a name is better evidence
# than `app`, and a one-word answer that is short and common (`app`, `call`) is
# not evidence at all.
sub word_near {
	my ($name, $seen) = @_;

	my @words = grep { length >= 3 } split /_/, $name;
	return () unless @words;

	my %rank;
	for my $candidate (keys %$seen) {
		my %part = map { $_ => 1 } split /_/, $candidate;
		my @shared = grep { $part{$_} } @words;
		next unless @shared;
		my $weight = 0;
		$weight += length for @shared;
		next if @shared == 1 && $weight < 4;
		$rank{$candidate} = [ scalar @shared, $weight, length $candidate ];
	}
	return map { [ $_, $seen->{$_} ] }
		sort {
		$rank{$b}[0] <=> $rank{$a}[0]
			|| $rank{$b}[1] <=> $rank{$a}[1]
			|| $rank{$a}[2] <=> $rank{$b}[2]
			|| $a cmp $b
		} keys %rank;
}

# Levenshtein with a cap: a candidate past $max edits cannot be worth a line, so
# the row minimum - a lower bound on the finished distance - ends the walk early.
sub edit_distance {
	my ($a, $b, $max) = @_;
	return 0 if $a eq $b;
	return if abs(length($a) - length($b)) > $max;

	my @previous = (0 .. length $b);
	for my $i (1 .. length $a) {
		my @row   = ($i);
		my $least = $i;
		my $ca    = substr($a, $i - 1, 1);
		for my $j (1 .. length $b) {
			my $value     = $previous[ $j - 1 ] + ($ca eq substr($b, $j - 1, 1) ? 0 : 1);
			my $deletion  = $previous[$j] + 1;
			my $insertion = $row[ $j - 1 ] + 1;
			$value = $deletion  if $deletion < $value;
			$value = $insertion if $insertion < $value;
			$row[$j] = $value;
			$least = $value if $value < $least;
		}
		return if $least > $max;
		@previous = @row;
	}
	return $previous[ length $b ] <= $max ? $previous[ length $b ] : undef;
}

# Print a located sub. $map_file is what the name map claimed, when it claimed
# anything; a map file that does not define the sub is drift, and the real
# location is what gets printed.
sub emit {
	my ($name, $package, $map_file, $line) = @_;
	my $label = $package ? "$package\::$name" : $name;

	$line //= find_sub($map_file, $name);
	if ($line) {
		print $terse ? rel($map_file) . ":$line\n" : "$label\t" . rel($map_file) . ":$line\n";
		print_extra($map_file, $line);
		return 1;
	}

	for my $other (@manager_files, @domain_files) {
		next if $other eq $map_file;
		my $at = find_sub($other, $name) or next;
		print $terse ? rel($other) . ":$at\n" : "$label\t" . rel($other) . ":$at\n";
		print '  map drift: ', rel($map_file), " does not define $name\n" unless $terse;
		print_extra($other, $at);
		return 1;
	}

	print "$label\t", rel($map_file), " (no sub there)\n";
	return 0;
}

# --- the help registry ------------------------------------------------------
#
# perl/help/topics_*.pl holds one `$topic{'id'} = { ... }` per topic. The registry
# is not loaded here (that would boot the app's help code); the entries are read
# the same way Index.pm is, so a lookup costs one file read and no boot.

sub topics {
	return $topics_cache if $topics_cache;
	my @files = sort grep { -f $_ } glob "$root/perl/help/topics_*.pl";
	my %sigs = map { rel($_) => file_sig($_) } @files;
	my $cd = where_cache();
	my $cached = $cd->{'topics'};
	if (ref $cached eq 'HASH' && ref $cached->{'list'} eq 'ARRAY' && ref $cached->{'files'} eq 'HASH') {
		my $ok = join("\x1f", sort keys %sigs) eq join("\x1f", sort keys %{ $cached->{'files'} });
		if ($ok) {
			for my $f (keys %sigs) {
				if ($sigs{$f} ne ($cached->{'files'}{$f} // '')) { $ok = 0; last }
			}
		}
		if ($ok) { $topics_cache = $cached->{'list'}; return $topics_cache; }
	}
	my @out;
	for my $file (@files) {
		my $text = slurp($file) // next;
		my @lines = split /\n/, $text, -1;
		my @starts;
		for my $i (0 .. $#lines) {
			push @starts, $i if $lines[$i] =~ /^\$topic\{'([A-Za-z0-9_]+)'\}\s*=\s*\{/;
		}
		for my $s (0 .. $#starts) {
			my $from = $starts[$s];
			my $to   = $s < $#starts ? $starts[ $s + 1 ] - 1 : $#lines;
			my ($id) = $lines[$from] =~ /^\$topic\{'([A-Za-z0-9_]+)'\}/;

			# The chunk runs to the line before the next topic, so the section
			# comments, blank lines and the file's trailing 1; are not part of
			# it. end is the last line sed -n can use safely.
			my $end = $to;
			$end-- while $end > $from
				&& $lines[$end] =~ /^\s*(?:#.*|1;)?\s*$/;

			my $chunk = join "\n", @lines[ $from .. $end ];
			my ($app) = $chunk =~ /\bapp\s*=>\s*'([^']+)'/;
			my ($category) = $chunk =~ /\bcategory\s*=>\s*'([^']+)'/;
			my ($summary) = $chunk =~ /\bsummary\s*=>\s*'((?:[^'\\]|\\.)*)'/;
			$summary =~ s/\\(.)/$1/g if defined $summary;
			my ($list) = $chunk =~ /\btemplates\s*=>\s*\[(.*?)\]/s;
			my @templates = defined $list ? ($list =~ /'([^']+)'/g) : ();
			my $bytes = 0;
			$bytes += length($lines[$_]) + 1 for $from .. $end;

			push @out, {
				'id' => $id, 'file' => $file, 'line' => $from + 1,
				'app' => $app, 'templates' => \@templates,
				'category' => $category, 'summary' => $summary,
				'end' => $end + 1, 'bytes' => $bytes,
			};
		}
	}
	$topics_cache = \@out;
	$cd->{'topics'} = { 'files' => \%sigs, 'list' => \@out };
	where_cache_save();
	return $topics_cache;
}

# Fold a topic name or a --topics pattern the way help() does: lower case, with
# spaces and hyphens read as underscores.
sub topic_token {
	my ($text) = @_;
	$text = lc($text // '');
	$text =~ s/[-\s]+/_/g;
	return $text;
}

# --topics PATTERN matches an id, an app or a summary. The fields are folded the
# same way the pattern is, so "start menu" finds start_menu and "media" finds a
# summary that mentions it.
sub topic_matches {
	my ($topic, $want) = @_;
	return 1 if index(topic_token($topic->{'id'}), $want) >= 0;
	return 1 if defined $topic->{'app'}
		&& index(topic_token($topic->{'app'}), $want) >= 0;
	return 1 if defined $topic->{'summary'}
		&& index(topic_token($topic->{'summary'}), $want) >= 0;
	return 0;
}

# A topic answers to its id the way help() answers: case-insensitive, with
# spaces or hyphens where the id has underscores.
sub topic_lookup {
	my ($name) = @_;
	my $want = topic_token($name);

	my @hits = grep { lc($_->{'id'}) eq $want } @{ topics() };
	@hits = grep { lc($_->{'id'}) =~ /\Q$want\E/ } @{ topics() } unless @hits;
	return 0 unless @hits;

	for my $t (@hits) {
		print 'help::', $t->{'id'}, "\t", rel($t->{'file'}), ':', $t->{'line'}, "\n";
		next if $terse;
		print "  app: $t->{'app'}\n" if defined $t->{'app'};
		print "  category: $t->{'category'}\n" if defined $t->{'category'};
		print "  end: $t->{'end'}\n" if defined $t->{'end'};
		print "  bytes: $t->{'bytes'}\n" if defined $t->{'bytes'};
		for my $template (@{ $t->{'templates'} }) {
			print "  template: $template\n";
		}
	}
	return scalar @hits;
}

# A local agent by the word it is called by. The header names the app so an
# agent can follow with `--tech <app>`; each entry point then prints the same
# file:line a direct lookup would. A cycle cannot recurse: the entry-point names
# are never agent words, and the guard keeps a future edit from making one so.
sub agent_lookup {
	my ($name) = @_;
	my $entry = $agent_entry{ lc $name } or return 0;
	return 0 if $in_agent;

	print "agent::$name\t", $entry->{'app'}, " app\t", $entry->{'note'}, "\n" unless $terse;
	my $hits = 0;
	$in_agent = 1;
	$hits += route_path($entry->{'route'}) if $entry->{'route'};
	for my $raw (@{ $entry->{'names'} }) {
		my ($sub, $hint) = normalize($raw);
		$hits += lookup($raw, $sub, $hint);
	}
	$in_agent = 0;
	if ($entry->{'file'}) {
		my $file = "$root/" . $entry->{'file'};
		if (-f $file) {
			print $terse ? $entry->{'file'} . ":1\n" : "  file\t" . $entry->{'file'} . ":1\n";
			$hits++;
		}
	}
	# The header is an answer even if a symbol under it has moved, but say so:
	# a named entry point that no longer resolves is drift in this table.
	if (!$hits) {
		warn "where: nothing under $name resolves; the agent entry is stale\n";
		return 1;
	}
	return $hits;
}

# A shareable probe from scripts/tools/, by bare name or file name. The catalog
# row carries the purpose and an example, which is the whole answer; a probe with
# no row still resolves, so a missing catalog row is visible instead of silent.
sub tool_lookup {
	my ($name) = @_;
	my $key = lc($name // '');
	$key =~ s/^\s+|\s+$//g;
	my $path = $tool_path{$key} or return 0;

	my ($base) = $path =~ m{([^/]+)\z} or return 0;
	my ($stem) = $base =~ /^(.+?)\.[^.]+$/ or return 0;
	my $row = $tool_catalog{ lc $base } // $tool_catalog{ lc $stem };

	print $terse ? rel($path) . ":1\n" : "$stem\t" . rel($path) . ":1\n";
	return 1 if $terse;
	if ($row) {
		print "  answers: $row->{'answers'}\n" if length $row->{'answers'};
		print "  example: $row->{'example'}\n" if length $row->{'example'};
		print "  mode:    $row->{'mode'}\n"    if length $row->{'mode'};
	}
	else {
		print "  (no row in scripts/tools/README.md)\n";
	}
	return 1;
}

# A file's place in the tree: the help topics that name it, plus the topic that
# explains its app. The convention is help::inventory's - an app's page is
# templates/apps/<app>.html.ep, its script public/js/manager/<app>.js - so this
# answers for the 18 pages no topic lists by hand as well as the ones it does.
sub file_lookup {
	my ($raw) = @_;
	my $rel = $raw;
	my $prefix = $root;
	$prefix =~ s{/+$}{};
	$rel =~ s{^\Q$prefix\E/+}{};

	# A shareable probe is already catalogued; answer with that row rather than
	# the empty "no help topic" line a script would otherwise get.
	if ($rel =~ m{^scripts/tools/([^/]+)\z} && $tool_path{ lc $1 }) {
		return tool_lookup($1);
	}

	my @hits;
	for my $t (@{ topics() }) {
		next unless grep { $_ eq $rel } @{ $t->{'templates'} };
		push @hits, [ 'named by', $t ];
	}

	my ($app) = $rel =~ m{^templates/apps/([A-Za-z0-9_]+)\.html\.ep$};
	($app) = $rel =~ m{^public/js/manager/([A-Za-z0-9_]+)\.js$} unless defined $app;
	if (defined $app) {
		for my $t (@{ topics() }) {
			next unless defined $t->{'app'} && $t->{'app'} eq $app;
			push @hits, [ 'app', $t ];
		}
	}

	return 0 unless @hits;
	my %seen;
	for my $hit (@hits) {
		my ($kind, $t) = @$hit;
		next if $seen{ $t->{'id'} }++;
		print $kind eq 'named by' ? 'named by ' : 'app ',
			'help::', $t->{'id'}, "\t", rel($t->{'file'}), ':', $t->{'line'}, "\n";
	}
	return scalar @hits;
}

sub route_action {
	my ($action) = @_;
	my $hits = 0;

	for my $file (@controller_files) {
		my $line = find_sub($file, $action) or next;
		print $terse ? rel($file) . ":$line\n" : "Manager\::$action\t" . rel($file) . ":$line\n";
		$hits++;
		last;
	}

	for my $file (@route_files) {
		my $text = slurp($file) // next;
		next if index($text, $action) < 0;
		my $n = 0;
		for my $row (split /\n/, $text, -1) {
			$n++;
			next unless $row =~ /\b\Q$action\E\b/ && $row =~ /^\s*\[\s*\d+\s*,/;;
			print '  route	', rel($file), ":$n	", route_row($row), "\n";
			$hits++;
		}
	}

	warn "where: no route action $action\n" unless $hits;
	return $hits;
}

# A path that is not a route is often a sibling or a plural of one that is:
# /manager/appointments is not a route, but the appointment views and the
# writer beside it carry the word. Rank the table by the leaf segment the
# query shares with a route segment, so a guessed path still lands on the
# real ones. A leaf carried by more than half the routes (manager) is not
# evidence; matching an app namespace instead of the leaf is how /watch and
# /music guesses became false hits.
sub route_near {
	my ($path) = @_;

	my @rows;
	my %df;
	for my $file (@route_files) {
		my $text = slurp($file) // next;
		my $n    = 0;
		for my $row (split /\n/, $text, -1) {
			$n++;
			my ($method, $p, $action) =
				$row =~ /\[\s*\d+\s*,\s*'(\w+)'\s*,\s*'([^']*)'\s*,\s*'(\w+)'\s*\]/ or next;
			my @seg = grep { length } split m{/}, $p;
			push @rows, [ $file, $n, $method, $p, $action, [ map { lc } @seg ] ];
			$df{ lc $_ }++ for @seg;
		}
	}
	return () unless @rows;

	my @seg = grep { length } split m{/}, $path;
	my $leaf = lc(pop(@seg) // '');
	return () unless length($leaf) >= 5;
	return () if (($df{$leaf} // 0) * 2) > @rows;

	my @scored;
	for my $r (@rows) {
		my $score = 0;
		for my $s (@{ $r->[5] }) {
			next unless length $s >= 5;
			if ($s eq $leaf) { $score = 2; last }
			$score = 1 if index($s, $leaf) >= 0 || index($leaf, $s) >= 0;
		}
		push @scored, [ $score, $r ] if $score;
	}
	@scored = sort {
		$b->[0] <=> $a->[0]
			|| $a->[1][3] cmp $b->[1][3]
			|| $a->[1][0] cmp $b->[1][0]
			|| $a->[1][1] <=> $b->[1][1]
	} @scored;
	return map { $_->[1] } @scored;
}

sub route_path {
	my ($path) = @_;
	my $hits = 0;

	for my $file (@route_files) {
		my $text = slurp($file) // next;
		next if index($text, $path) < 0;
		my $n = 0;
		for my $row (split /\n/, $text, -1) {
			$n++;
			my ($method, $p, $action) =
				$row =~ /\[\s*\d+\s*,\s*'(\w+)'\s*,\s*'([^']*)'\s*,\s*'(\w+)'\s*\]/ or next;
			next unless $p eq $path;
			print 'route	', rel($file), ":$n	$method $p -> $action\n";
			$hits++;

			for my $controller (@controller_files) {
				my $line = find_sub($controller, $action) or next;
				print '  action	', rel($controller), ":$line\n";
				last;
			}
		}
	}

	# A service registers its own routes: the watch server answers /watch/*, not
	# the route table. An exact path here beats the prefix guess below, because a
	# sibling of a wildcard route is not what the agent asked for.
	if (!$hits) {
		for my $file (@service_files) {
			my $text = slurp($file) // next;
			next if index($text, $path) < 0;
			my $n = 0;
			for my $line (split /\n/, $text, -1) {
				$n++;
				# A service registers either bare (`get '/watch/volume'`) or on
				# the app's router (`Manager::app->routes->get('/manager/music'`),
				# which the music split uses. Both name the path the caller typed;
				# only a router method counts, so a client's `->get('http...')`
				# is not mistaken for a route.
				my ($method, $p) = $line
					=~ /(?:^|\->routes->)\s*(get|post|put|patch|del|delete|any|websocket)\s*\(?\s*'([^']+)'/
					or next;
				next unless $p eq $path;
				print "route\t", rel($file), ":$n\t$method $p\n";
				$hits++;
			}
		}
	}

	# A path that is not a route is often the parent of several that are:
	# /manager/transaction is not a route, but seven sit under it. Print those
	# as near matches and count them as an answer, so the agent does not have to
	# guess and the ledger records a hit.
	if (!$hits) {
		my $prefix = $path;
		$prefix =~ s{/+\z}{};
		for my $file (@route_files) {
			my $text = slurp($file) // next;
			next if index($text, $prefix) < 0;
			my $n = 0;
			for my $row (split /\n/, $text, -1) {
				$n++;
				my ($method, $p, $action) =
					$row =~ /\[\s*\d+\s*,\s*'(\w+)'\s*,\s*'([^']*)'\s*,\s*'(\w+)'\s*\]/ or next;
				next unless $p =~ m{^\Q$prefix\E/};
				print 'near route', "\t", rel($file), ":$n\t$method $p -> $action\n";
				last if ++$hits >= $limit;
			}
			last if $hits >= $limit;
		}
	}

	# Not a prefix either: a sibling or a plural still shares a word.
	if (!$hits) {
		for my $r (route_near($path)) {
			print 'near route', "\t", rel($r->[0]), ":$r->[1]\t$r->[2] $r->[3] -> $r->[4]\n";
			last if ++$hits >= $limit;
		}
	}
	warn "where: no route for $path\n" unless $hits;
	return $hits;
}

sub route_row {
	my ($row) = @_;
	return "$1 $2 -> $3"
		if $row =~ /\[\s*\d+\s*,\s*'(\w+)'\s*,\s*'([^']*)'\s*,\s*'(\w+)'\s*\]/;
	my $trimmed = $row;
	$trimmed =~ s/^\s+|\s+$//g;
	return $trimmed;
}

# 'subs::path_name', 'Manager::foo' and a bare name all reach the same lookup;
# the prefix only decides which map is asked first.
sub normalize {
	my ($raw) = @_;
	my $name = $raw;
	$name =~ s/^\s+|\s+$//g;
	$name =~ s/\(\s*\)$//;
	$name =~ s/^sub\s+//;
	$name =~ s/\s.*$//s;
	my $hint;
	if    ($name =~ /^subs::(.+)$/)            { $name = $1; $hint = 'domain' }
	elsif ($name =~ /^(?:Manager|main)::(.+)$/) { $name = $1; $hint = 'manager' }
	return ($name, $hint);
}

sub find_sub {
	my ($file, $name) = @_;
	my $text = slurp($file) or return;
	return unless index($text, $name) >= 0;
	my $n = 0;
	for my $line (split /\n/, $text, -1) {
		$n++;
		return $n if $line =~ /^\s*sub\s+\Q$name\E\b/;
	}
	return;
}

# A declaration, not a mention. Each language answers in its own syntax, so a
# JS function, an Arduino sketch function and a Perl sub are all findable. The
# extension decides how the line is read.
sub find_definition {
	my ($file, $name, $weak) = @_;
	my $text = slurp($file) or return;
	return unless index($text, $name) >= 0;
	my $n = 0;
	for my $line (split /\n/, $text, -1) {
		$n++;
		return $n if $weak
			? is_weak_definition($file, $line, $name)
			: is_definition($file, $line, $name);
	}
	return;
}

sub is_definition {
	my ($file, $line, $name) = @_;
	my ($ext) = $file =~ /\.([^.]+)\z/;
	$ext = lc($ext // '');
	my $n = quotemeta $name;

	if ($ext eq 'pm' || $ext eq 'pl' || $ext eq 't') {
		return $line =~ /^\s*sub\s+$n\b/;
	}
	if ($ext eq 'js') {
		return 1 if $line =~ /\bfunction\s+$n\s*\(/;
		return 1 if $line =~ /\bclass\s+$n\b/;
		# A value assigned a function is a definition; a plain value is weak.
		return 1 if $line =~ /\b(?:const|let|var)\s+$n\s*=\s*(?:async\s+)?(?:function\b|\()/;
		return $line =~ /^\s*$n\s*[:=]\s*(?:async\s+)?(?:function\b|\()/;
	}
	if ($ext eq 'py') {
		return $line =~ /^\s*(?:def|class)\s+$n\b/;
	}
	if ($ext eq 'rs') {
		return 1 if $line =~ /^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?fn\s+$n\b/;
		return 1 if $line =~ /^\s*(?:pub(?:\([^)]*\))?\s+)?(?:struct|enum|trait|mod|type|union)\s+$n\b/;
		return 1 if $line =~ /^\s*(?:pub(?:\([^)]*\))?\s+)?(?:const|static(?:\s+mut)?)\s+$n\b/;
		return 0;
	}
	if ($ext eq 'java') {
		return 1 if $line =~ /^\s*(?:(?:public|private|protected|static|final|abstract|strictfp|sealed|non-sealed)\s+)*(?:<[^>]+>\s+)?(?:class|interface|enum|record)\s+$n\b/;
		return 0 if $line =~ /^\s*(?:return|new|throw|if|for|while|switch|else|case|do|try|catch|assert|synchronized)\b/;
		return 1 if $line =~ /^\s*(?:(?:public|private|protected|static|final|synchronized|native|abstract|strictfp|default)\s+)*(?:<[^>]+>\s+)?[\w.\[\]<>, ?]+?\s+$n\s*\(/;
		return 1 if $line =~ /^\s*(?:public|private|protected)\s+$n\s*\(/;
		return 0;
	}
	if ($ext eq 'kt' || $ext eq 'kts') {
		return 1 if $line =~ /^\s*(?:(?:public|private|internal|protected|open|final|abstract|sealed|data|override|suspend|inline|enum|annotation)\s+)*(?:class|interface|object)\s+$n\b/;
		return $line =~ /^\s*(?:(?:public|private|internal|protected|open|override|suspend|inline|operator|tailrec|infix|external)\s+)*fun\s+(?:<[^>]+>\s+)?(?:[A-Za-z_][\w.]*\.)?$n\s*\(/ ? 1 : 0;
	}
	if ($ext eq 'ino' || $ext eq 'c' || $ext eq 'cpp' || $ext eq 'cc'
		|| $ext eq 'h' || $ext eq 'hpp')
	{
		return 1 if $line =~ /^\s*#\s*define\s+$n\b/;
		return 1 if $line =~ /^\s*(?:class|struct|enum|namespace)\s+$n\b/;
		# A firmware flag is a file-scope declaration: without this a plain
		# `static bool x = false;` was only ever a mention, and the mention
		# scan's 8-line cap could be spent on an earlier tree (jp, then jt, then
		# jw), hiding the watch's flag behind the deck's. Only bool - it is the
		# house's flag type, and matching every type turned locals into hits.
		return 1 if $line =~ /^\s*(?:static\s+)?bool\s+$n\s*(?:=|;)/;
		# A definition starts with a return type. The keywords are excluded
		# because "return foo(" and "if (foo(" fit the shape; a prototype ends
		# in ';' and is not a definition.
		return $line =~ /^\s*(?!if\b|for\b|while\b|switch\b|return\b|else\b|case\b|do\b)
			(?:[\w:<>*&\[\]]+\s+)+[*&]?\s*$n\s*\([^;]*\)\s*(?:const\s*)?(?:\{|\z)/x;
	}
	return 0;
}

# Print one located declaration. The package label is omitted for a language
# with no package; --context wins over --body, and --terse prints no code.
sub print_declaration {
	my ($name, $file, $line, $auto) = @_;
	print $terse ? rel($file) . ":$line\n" : "$name\t" . rel($file) . ":$line\n";
	return if $terse;
	if ($context) {
		print_context($file, $line);
		return;
	}
	my $want = defined $body_flag ? $body_flag : $auto;
	print_body($file, $line, $body_lines) if $want;
}

# A map hit is Perl: its body is opt-in, because reading a part is exactly what
# the map exists to avoid. --body still asks for it explicitly.
sub print_extra {
	my ($file, $line) = @_;
	return if $terse;
	if ($context) {
		print_context($file, $line);
		return;
	}
	print_body($file, $line, $body_lines) if $body_flag;
}

sub is_perl {
	my ($file) = @_;
	return $file =~ /\.(?:p[lm]|t)\z/;
}

# Print the declaration's body, stopping at its closing brace (or the dedent
# that ends a Python def) and capped at $max following lines. A short function
# arrives whole, so a second read is not needed.
sub print_body {
	my ($file, $line, $max) = @_;
	return unless $max && $max > 0;
	my $text = slurp($file) or return;
	my @lines = split /\n/, $text, -1;
	return unless $line >= 1 && $line <= @lines;

	my ($ext) = $file =~ /\.([^.]+)\z/;
	$ext = lc($ext // '');
	my ($after, $more) = $ext eq 'py'
		? python_body(\@lines, $line, $max)
		: brace_body(\@lines, $line, $max);

	# Blank lines and shared indentation are tokens that buy nothing, and a body
	# of long string literals can pass a line cap without passing a useful size.
	# Strip both, then stop at the character budget as well as the line cap.
	my @body = grep { defined && /\S/ } @lines[ $line .. $line + $after - 1 ];
	my $cut;
	for my $text (@body) {
		my $w = indent_width($text);
		$cut = $w if !defined $cut || $w < $cut;
	}
	$cut = 0 unless defined $cut;

	my $spent = 0;
	for my $text (@body) {
		my $shown = $cut ? substr($text, $cut) : $text;
		$shown =~ s/\s+\z//;
		if ($body_chars && $spent + length($shown) + 1 > $body_chars) {
			$more = 1;
			last;
		}
		print "  $shown\n";
		$spent += length($shown) + 1;
	}
	print "  ...\n" if $more;
}

# Braces, not a parser: depth returns to zero at the closing line, and the cap
# bounds a miscount. A declaration that never opens a brace (a #define, a
# one-line arrow) has no body to print.
sub brace_body {
	my ($lines, $line, $max) = @_;
	my $first = $lines->[ $line - 1 ] // '';
	return (0, 0) if $first =~ /^\s*#/;
	return (0, 0) if $first =~ /;\s*\z/ && $first !~ /\{/;

	my $depth  = 0;
	my $opened = 0;
	my $count  = 0;

	for my $i ($line - 1 .. $#{$lines}) {
		my $delta = brace_delta($lines->[$i]);
		$depth += $delta;
		$opened = 1 if $delta > 0;

		if ($i == $line - 1) {
			return (0, 0) if $opened && $depth <= 0;
			next;
		}

		$count++;
		return ($count, 0) if $opened && $depth <= 0;
		return ($count, 1) if $count >= $max;
		return ($count, 0) if !$opened && $count >= 5;
	}

	return ($count, 0);
}

sub python_body {
	my ($lines, $line, $max) = @_;
	my $indent = indent_width($lines->[ $line - 1 ] // '');
	my $count  = 0;

	for my $i ($line .. $#{$lines}) {
		my $text = $lines->[$i];
		next if $text =~ /^\s*\z/;
		last if indent_width($text) <= $indent;
		$count++;
		next if $count < $max;

		# Only say "more" when the body really continues past the cap.
		for my $j ($i + 1 .. $#{$lines}) {
			next if $lines->[$j] =~ /^\s*\z/;
			return ($count, indent_width($lines->[$j]) > $indent ? 1 : 0);
		}
		return ($count, 0);
	}

	return ($count, 0);
}

sub indent_width {
	my ($text) = @_;
	my ($ws) = $text =~ /^([ \t]*)/;
	return length $ws;
}

# The braces on one line, ignoring those inside a string, a line comment or a
# single-line block comment. Block comments that span lines are not tracked; a
# brace inside one is rare, and the cap stops a miscount from printing the
# whole file.
sub brace_delta {
	my ($line) = @_;
	return 0 if $line =~ /^\s*#/;
	$line =~ s{/\*.*?\*/}{}g;

	my $delta = 0;
	my $quote;
	for (my $i = 0; $i < length $line; $i++) {
		my $c = substr($line, $i, 1);
		if (defined $quote) {
			if ($c eq '\\') { $i++; next }
			$quote = undef if $c eq $quote;
			next;
		}
		last if $c eq '/' && substr($line, $i + 1, 1) eq '/';
		if ($c eq q{"} || $c eq q{'} || $c eq q{`}) { $quote = $c; next }
		$delta++ if $c eq '{';
		$delta-- if $c eq '}';
	}
	return $delta;
}

# Weak declarations: `const NAME = value`. Reported only when no function,
# class, sub or sketch symbol of that name exists.
sub is_weak_definition {
	my ($file, $line, $name) = @_;
	my ($ext) = $file =~ /\.([^.]+)\z/;
	return 0 unless lc($ext // '') eq 'js';
	my $n = quotemeta $name;
	return $line =~ /\b(?:const|let|var)\s+$n\s*=/;
}

# grep's matching line, trimmed. A mention line can be a 700-character qw(...)
# row; the point is enough text to judge the hit, not the whole row.
sub mention_text {
	my ($line) = @_;
	$line =~ s/\A\s+//;
	$line =~ s/\s+\z//;
	if (length($line) > 200) {
		$line = substr($line, 0, 200);
		$line =~ s/[\x80-\xBF]+\z//;
		$line =~ s/[\xC0-\xFD]\z//;
		$line .= '...';
	}
	return " $line";
}

# Run a block with the default output captured, so the ledger can record what
# it printed. select() is the supported way to move bare print here; reopening
# STDOUT itself is not (a real handle cannot become a scalar on this Perl).
# Returns the text and whatever the block returned. Warnings still go to STDERR.
sub capture_stdout {
	my ($code) = @_;
	my $text = '';
	open my $capture, '>', \$text or die "where: cannot capture output: $!\n";
	my $selected = select($capture);
	my @result = eval { $code->() };
	my $error  = $@;
	select($selected);
	close $capture;
	die $error if $error;
	return ($text, @result);
}

# One row per name the locator was asked about. A miss is the row that matters:
# it is the lookup that sends an agent back to grep, so the panel can show the
# rate rather than guess it. Guarded end to end - a database problem must never
# take a lookup down, and a pre-migration install records nothing.
sub where_log {
	my ($name, $hits, $mode, $out_bytes) = @_;
	return 0 unless $log_enabled && defined $name && length $name;
	my $db = $ENV{'JAWNOS_WHERE_DB'} || "$root/database/jawnos.db";
	return 0 unless -f $db;
	my $ok = eval {
		require JawnOS::DB;
		my $dbh = JawnOS::DB->new(dbfile => $db)->dbh or die "connect\n";
		$dbh->do('PRAGMA busy_timeout = 2000');
		my $now    = time() * 1000;
		my $minute = strftime('%Y-%m-%d %H:%M', localtime);
		my $uuid   = sprintf('%d-%d-%d', time, $$, int(rand(1_000_000)));
		my $safe   = text_utf8($name);
		$safe =~ s/[\x00-\x1f]+/ /g;
		$safe = substr($safe, 0, 200);
		$dbh->do(
			'insert into where_calls (uuid, machine, minute, name, hit, hits, context, ost, server_time) values (?,?,?,?,?,?,?,?,?)',
			undef, $uuid, hostname(), $minute, $safe, ($hits ? 1 : 0), ($hits || 0), where_context($mode, $out_bytes, \@near_offered), $now, $now,
		);
		$dbh->disconnect;
		1;
	};
	return $ok ? 1 : 0;
}

# Every declaration in a file, in line order, so an agent can read a range
# instead of the whole file. The same shapes the locator finds by name; here the
# name is read off the line rather than searched for.
# An agent's verdict on a lookup it acted on. The latest call for the same name
# on this machine is linked when it is recent; the verdict is still recorded
# without one, because a report is worth more than a missing join. A wrong one
# should carry --found, the place the agent actually found the name.
# What the call looked like from the caller's side: the args, the working
# directory, the terminal and (on Linux) the parent process's command. It is
# enough to tell a busy agent from a person at a shell, and it rides the same
# sync as the lookup row. Values are capped; no environment secrets are read.
# mode and out_bytes are how the expensive modes are priced in the same row: a
# named lookup, a --topics filter, an --outline or a --tech brief, and the bytes
# it printed. near is the leads a miss offered: without them the ledger can only
# count misses, and an audit cannot tell a wrong ranking from a name that simply
# is not in the tree. The context column stays well inside its 2000-character cap.
# The ledger rides the sync, and the audit turns it into JSON the app decodes as
# UTF-8. A raw byte in a caller's command line (a stray 0xC2 left by a shell
# prompt) used to reach the context verbatim; one such row made every audit run
# fail with "invalid JSON". Decode the bytes once, replacing whatever is not
# part of a UTF-8 sequence, and hand back UTF-8 bytes. A value already holding
# characters is left alone.
sub text_utf8 {
	my ($text) = @_;
	return '' unless defined $text;
	return $text if utf8::is_utf8($text);
	require Encode;
	my $copy = $text;
	return $text if eval { Encode::decode('UTF-8', $copy, Encode::FB_CROAK()) ; 1 };
	my $decoded = Encode::decode('UTF-8', $text, Encode::FB_DEFAULT());
	return Encode::encode('UTF-8', $decoded);
}

sub proc_cmdline {
	my ($pid) = @_;
	return '' unless $pid && $pid > 1 && open(my $fh, '<', "/proc/$pid/cmdline");
	local $/;
	my $cmd = <$fh> // '';
	close $fh;
	$cmd =~ s/\0/ /g;
	$cmd =~ s/\s+/ /g;
	$cmd =~ s/^\s+|\s+$//g;
	return $cmd;
}

sub proc_ppid {
	my ($pid) = @_;
	return 0 unless $pid && $pid > 1 && open(my $fh, '<', "/proc/$pid/stat");
	local $/;
	my $stat = <$fh> // '';
	close $fh;
	return ($stat =~ /^\d+\s+\(.*\)\s+\S+\s+(\d+)/) ? $1 : 0;
}

# The process chain is what tells an agent from a person at a shell when no
# wrapper set JAWNOS_AGENT. The immediate parent is the shell; the editor or
# agent above it is the useful name. Walk a few levels so a wrapper's shell,
# test runner or `exec` does not hide the agent.
sub proc_chain {
	my $pid = getppid();
	my @chain;
	for (1 .. 5) {
		last unless $pid && $pid > 1;
		my $cmd = proc_cmdline($pid);
		push @chain, $cmd if length $cmd;
		$pid = proc_ppid($pid);
	}
	return @chain;
}

# A sub, not a file-scope array: the main lookup runs above this point, so a
# `my` initialised here would still be empty when the ledger asks for it.
sub where_agent_patterns {
	return (
		[ qr/agent_write_mcp\.pl/i, 'mcp' ],
		[ qr/opencode(?:-pty)?/i, 'opencode' ],
		[ qr/command[-_ ]?code/i, 'command-code' ],
		# The editor's remote terminal tool (Zed over SSH) runs commands through a
		# shell shaped `/bin/sh -i -c exec </dev/null ...` under sshd-session. The
		# editor lives on the client, so no ancestor process names it; the shell
		# command line does, even though TERM may be set.
		[ qr{^(?:/bin/)?sh\s+-i\s+-c\s+exec\s+</dev/null\b}, 'zed' ],
		[ qr/(?:^|[\/\s])(claude|codex|aider|gemini|cursor-agent|goose)(?:\b|[\/\s])/i, '' ],
	);
}

# An explicit JAWNOS_AGENT (set by the MCP server, the Coding agent harness or
# an outside agent) wins. Otherwise a known agent process in the ancestry is
# named. A terminal or tty is a person; a Manager/President child with no
# terminal is the app itself rather than either.
sub where_call_origin {
	my (@chain) = @_;
	my $env_agent = $ENV{'JAWNOS_AGENT'} // '';
	$env_agent =~ s/^\s+|\s+$//g;
	my $forced = $ENV{'JAWNOS_ORIGIN'} // '';
	$forced =~ s/^\s+|\s+$//g;
	if ($forced =~ /^(?:agent|human|system|other)$/i) {
		return (lc $forced, substr($env_agent, 0, 80));
	}
	if (length $env_agent) {
		return ('agent', substr($env_agent, 0, 80));
	}
	for my $cmd (@chain) {
		for my $rule ( where_agent_patterns() ) {
			my ($re, $label) = @$rule;
			next unless $cmd =~ $re;
			if (length $label) { return ('agent', $label); }
			my $hit = lc $1;
			return ('agent', substr($hit, 0, 80));
		}
	}
	my $term = $ENV{'TERM_PROGRAM'} // $ENV{'TERM'} // '';
	return ('human', '') if -t STDIN || -t STDOUT || -t STDERR || length $term;
	return ('system', '') if grep { /President\.pl|Manager\.pl/ } @chain;
	return ('other', '');
}

sub where_context {
	my ($mode, $out_bytes, $near) = @_;
	my $cwd = eval { getcwd() } // ($ENV{'PWD'} // '');
	my @chain = proc_chain();
	my $parent_cmd = $chain[0] // '';
	my $grandparent_cmd = $chain[1] // '';
	my ($origin, $agent) = where_call_origin(@chain);
	my $context = {
		cwd         => substr(text_utf8($cwd), 0, 300),
		args        => substr(text_utf8(join(' ', @raw_argv)), 0, 300),
		parent      => substr(text_utf8($parent_cmd), 0, 300),
		grandparent => substr(text_utf8($grandparent_cmd), 0, 300),
		term        => substr(text_utf8($ENV{'TERM_PROGRAM'} // $ENV{'TERM'} // ''), 0, 80),
		origin      => $origin,
		agent       => $agent,
		mode        => $mode // 'name',
		out_bytes   => defined $out_bytes ? int($out_bytes) : 0,
	};
	if ($near && @$near) {
		$context->{'near'} = [ map { substr($_, 0, 60) } @$near ];
	}
	return JSON::PP->new->canonical->encode($context);
}

sub report_feedback {
	my ($name, $verdict, $at, $found, $note) = @_;
	my $db = $ENV{'JAWNOS_WHERE_DB'} || "$root/database/jawnos.db";
	unless (-f $db) {
		warn "where: no database at $db\n";
		return 0;
	}
	my $ok = eval {
		require JawnOS::DB;
		my $dbh = JawnOS::DB->new(dbfile => $db)->dbh or die "connect\n";
		$dbh->do('PRAGMA busy_timeout = 2000');
		my $now    = time() * 1000;
		my $minute = strftime('%Y-%m-%d %H:%M', localtime);
		my $since  = strftime('%Y-%m-%d %H:%M', localtime(time - 6 * 3600));
		my ($call) = $dbh->selectrow_array(
			'select uuid from where_calls where machine = ? and name = ? and minute >= ? order by server_time desc limit 1',
			undef, hostname(), $name, $since);
		my $uuid = sprintf('%d-%d-%d', time, $$, int(rand(1_000_000)));
		$at    = substr($at, 0, 500)    if defined $at;
		$found = substr($found, 0, 500) if defined $found;
		$note  = substr($note, 0, 500)  if defined $note;
		$dbh->do(
			'insert into where_feedback (uuid, call_uuid, machine, minute, name, verdict, selected, found, note, ost, server_time) values (?,?,?,?,?,?,?,?,?,?,?)',
			undef, $uuid, $call, hostname(), $minute, substr($name, 0, 200), $verdict, $at, $found, $note, $now, $now,
		);
		$dbh->disconnect;
		1;
	};
	unless ($ok) {
		warn "where: could not record the report (is the migration applied?)\n";
		return 0;
	}
	print 'reported ', $name, ' ', $verdict,
		(defined $at && length $at ? " at $at" : ''),
		(defined $found && length $found ? " -> $found" : ''), "\n";
	return 1;
}

sub outline_symbols {
	my ($file) = @_;
	my $text = slurp($file) or return;
	my ($ext) = $file =~ /\.([^.]+)\z/;
	$ext = lc($ext // '');
	my @out;
	my $n = 0;
	my $in_script = 0;
	for my $line (split /\n/, $text, -1) {
		$n++;
		# A .ep file embeds JavaScript; an id= or hint= inside a script block is
		# a string, not an anchor the page exposes. Skip the block whole.
		if ($ext eq 'ep') {
			if ($in_script) {
				$in_script = 0 if $line =~ m{</script>}i;
				next;
			}
			if ($line =~ m{<script\b}i) {
				$in_script = 1 if $line !~ m{</script>}i;
				next;
			}
		}
		for my $symbol ( outline_symbol($ext, $line) ) {
			push @out, [ $n, $symbol->[0], $symbol->[1] ];
		}
	}
	return @out;
}

sub outline_symbol {
	my ($ext, $line) = @_;
	if ($ext eq 'ep') {
		my @found;
		# An element id the page can address. \s keeps data-id out, and the
		# [A-Za-z] start skips a Mojo expression such as id="<%= $key %>".
		while ($line =~ /\sid="([A-Za-z][-A-Za-z0-9_.:]*)"?/g) {
			push @found, [ 'id', $1 ];
		}
		# A control's hint label; a templated hint is not a stable label.
		while ($line =~ /\shint="([^"]+)"/g) {
			my $label = $1;
			next if $label =~ /<%/;
			$label =~ s/^\s+|\s+$//g;
			push @found, [ 'hint', $label ] if length $label;
		}
		# A partial: <%= include 'path', ... %> and the line-start %= form.
		while ($line =~ /(?:<%[=%]?\s*|^\s*%=\s*)include\s+'([^']+)'/g) {
			push @found, [ 'partial', $1 ];
		}
		return @found;
	}
	if ($ext eq 'pm' || $ext eq 'pl' || $ext eq 't') {
		return ( [ 'sub', $1 ] ) if $line =~ /^\s*sub\s+([A-Za-z_]\w*)\b/;
		return ();
	}
	if ($ext eq 'js') {
		# \$ so the regex does not read $] as the Perl version
		return ( [ 'function', $1 ] ) if $line =~ /\bfunction\s+([A-Za-z_\$][\w\$]*)\s*\(/;
		return ( [ 'class', $1 ] ) if $line =~ /\bclass\s+([A-Za-z_\$][\w\$]*)\b/;
		return ( [ 'const', $1 ] ) if $line =~ /\b(?:const|let|var)\s+([A-Za-z_\$][\w\$]*)\s*=\s*(?:async\s+)?(?:function\b|\()/;
		return ( [ 'method', $1 ] ) if $line =~ /^\s*([A-Za-z_\$][\w\$]*)\s*[:=]\s*(?:async\s+)?(?:function\b|\()/;
		return ();
	}
	if ($ext eq 'py') {
		return ( [ 'def', $1 ] ) if $line =~ /^\s*(?:async\s+)?def\s+([A-Za-z_]\w*)\b/;
		return ( [ 'class', $1 ] ) if $line =~ /^\s*class\s+([A-Za-z_]\w*)\b/;
		return ();
	}
	if ($ext eq 'rs') {
		return ( [ 'fn', $1 ] ) if $line =~ /^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?fn\s+([A-Za-z_]\w*)\b/;
		if ($line =~ /^\s*(?:pub(?:\([^)]*\))?\s+)?(struct|enum|trait|mod|type|union)\s+([A-Za-z_]\w*)\b/) {
			return ( [ $1, $2 ] );
		}
		return ( [ 'const', $1 ] ) if $line =~ /^\s*(?:pub(?:\([^)]*\))?\s+)?(?:const|static)\s+(?:mut\s+)?([A-Za-z_]\w*)\b/;
		return ();
	}
	if ($ext eq 'java') {
		if ($line =~ /^\s*(?:(?:public|private|protected|static|final|abstract|strictfp|sealed|non-sealed)\s+)*(?:<[^>]+>\s+)?(class|interface|enum|record)\s+([A-Za-z_]\w*)\b/) {
			return ( [ $1 eq 'record' ? 'class' : $1, $2 ] );
		}
		return () if $line =~ /^\s*(?:return|new|throw|if|for|while|switch|else|case|do|try|catch|assert|synchronized)\b/;
		return ( [ 'method', $1 ] ) if $line =~ /^\s*(?:(?:public|private|protected|static|final|synchronized|native|abstract|strictfp|default)\s+)*(?:<[^>]+>\s+)?[\w.\[\]<>, ?]+?\s+([A-Za-z_]\w*)\s*\(/;
		return ( [ 'method', $1 ] ) if $line =~ /^\s*(?:public|private|protected)\s+([A-Za-z_]\w*)\s*\(/;
		return ();
	}
	if ($ext eq 'kt' || $ext eq 'kts') {
		if ($line =~ /^\s*(?:(?:public|private|internal|protected|open|final|abstract|sealed|data|override|suspend|inline|enum|annotation)\s+)*(class|interface|object)\s+([A-Za-z_]\w*)\b/) {
			return ( [ $1, $2 ] );
		}
		return ( [ 'fun', $1 ] ) if $line =~ /^\s*(?:(?:public|private|internal|protected|open|override|suspend|inline|operator|tailrec|infix|external)\s+)*fun\s+(?:<[^>]+>\s+)?(?:[A-Za-z_][\w.]*\.)?([A-Za-z_]\w*)\s*\(/;
		return ();
	}
	if ($ext eq 'ino' || $ext eq 'c' || $ext eq 'cpp' || $ext eq 'cc'
		|| $ext eq 'h' || $ext eq 'hpp')
	{
		return ( [ 'define', $1 ] ) if $line =~ /^\s*#\s*define\s+([A-Za-z_]\w*)\b/;
		if ($line =~ /^\s*(class|struct|enum|namespace)\s+([A-Za-z_]\w*)\b/) {
			return ( [ $1, $2 ] );
		}
		return ( [ 'function', $1 ] ) if $line =~ /^\s*(?!if\b|for\b|while\b|switch\b|return\b|else\b|case\b|do\b)
			(?:[\w:<>*&\[\]]+\s+)+[*&]?\s*([A-Za-z_]\w*)\s*\([^;]*\)\s*(?:const\s*)?(?:\{|\z)/x;
		return ();
	}
	return ();
}

sub print_context {
	my ($file, $line) = @_;
	my $text = slurp($file) or return;
	my @lines = split /\n/, $text, -1;
	for my $i ($line + 1 .. $line + $context) {
		last unless defined $lines[$i];
		print "  $lines[$i]\n";
	}
}

# A file's text, cached across lookups in this process. The serve worker bumps
# $slurp_epoch per request, so a file is stat'ed at most once per request and
# an edited file is re-read instead of a stale copy being scanned.
sub slurp {
	my ($path) = @_;
	my $meta = $slurp_meta{$path};
	if (exists $slurp_cache{$path}) {
		return $slurp_cache{$path} if $meta && $meta->{'epoch'} == $slurp_epoch;
		my @st = stat($path);
		if (@st && $meta && $meta->{'mtime'} == $st[9] && $meta->{'size'} == $st[7]) {
			$meta->{'epoch'} = $slurp_epoch;
			return $slurp_cache{$path};
		}
		delete $slurp_cache{$path};
		delete $slurp_meta{$path};
	}
	my @st = stat($path);
	return undef unless @st && -f _;
	open my $fh, '<', $path or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	$slurp_cache{$path} = $text;
	$slurp_meta{$path} = { mtime => $st[9], size => $st[7], epoch => $slurp_epoch };
	return $text;
}

sub rel {
	my ($path) = @_;
	my $prefix = $root;
	$prefix =~ s{/+$}{};
	$path =~ s{^\Q$prefix\E/+}{};
	return $path;
}

sub usage {
	my ($code) = @_;
	my $text = <<'TXT';
usage: perl scripts/where.pl [options] NAME... | --outline FILE...

  NAME   a Manager helper (app_release_sync), a domain sub (subs::path_name or
         path_name), a route action (action_7408), a route path (/manager/pen),
         a function in perl/ or scripts/, a shareable probe in scripts/tools/
         (cpuspy), a help topic (budget), or a file
         (templates/apps/gallery.html.ep, which reports the help topics
         covering it). Several names may be given.

Prints file:line for each. A name the maps do not know is searched for as a
sub in lib/, perl/ or scripts/, then as a probe in scripts/tools/ (with its
catalog row), then as a help topic, then as a declaration in a controller, a
JavaScript file or a firmware sketch (jp/, jw/, jt/), then as a mention:
file:line plus the matching line, at most --limit lines; a name of several words
is also matched where the source spells it apart. A miss also prints up
to three `near` lines: the nearest names by edit distance (a typo) and by
shared word (a guessed name that is not in the tree). --context N adds N
lines after any hit, --terse prints only file:line, --topics lists every help
topic with the line it is defined on, and --tools lists the shareable probes
with what they answer (PATTERN... narrows either list; a pattern that matches
nothing says so and exits 1). Exits 0 if anything was found.

  --body        print the declaration and its body, stopping at the closing
                brace (or the dedent of a Python def), at most --body-lines
                (default 16) following lines. On by default when exactly one
                JavaScript or firmware declaration matches; --no-body stops it.
  --body-lines N  the cap for --body (implies --body).
  --body-chars N  the character cap for --body (default 2000; 0 is no cap).
  --context N   the plain N-line form; it wins over --body when both are given.
  --topics [PATTERN...]  list the help registry in one line each; a pattern
                matches an id, an app or a summary (case-insensitive).
  --tools [PATTERN...]   list the scripts/tools/ shelf in one line each; a
                pattern matches a tool name or the symptom it answers.
  --outline     for each FILE, print "line<TAB>kind name" for every declaration
                in it, so an agent can read a range instead of the whole file.
                A .ep template lists its ids, hint labels and included partials.
  --no-log      do not record this lookup in database/jawnos.db.
  --report NAME right|wrong|miss [--at LOC] [--found LOC] [--note TEXT]
                record an agent's verdict on a hit it acted on; --at is the hit
                it used, and --found the real location when that hit was wrong
                or the locator missed (a miss report requires --found). This is
                the signal that scripts/where_audit.pl learns from.

  --tech NAME  the tier-2 technical brief for an app or topic (routes, tables,
               settings, tests, source notes) - same as scripts/agent_help.pl
TXT
	if ($code) { print STDERR $text } else { print $text }
	return $code;
}

# --- entry ------------------------------------------------------------------
#
# Every printed answer is buffered and run through the privacy filter before it
# reaches stdout; stderr warnings stay on stderr, as before. The serve worker
# captures stderr too and returns it with the answer.

sub where_run_buffered {
	my ($capture_err, $run) = @_;
	my ($out, $err) = ('', '');
	open my $ocap, '>', \$out or die "where: cannot capture output: $!\n";
	my $old = select($ocap);
	my $code;
	if ($capture_err) {
		local *STDERR;
		open(STDERR, '>', \$err) or do {
			select($old);
			close $ocap;
			return (2, '', "where: cannot capture errors: $!\n");
		};
		$code = eval { $run->() };
		my $e = $@;
		$err .= "$e" if defined $e && length $e;
	}
	else {
		$code = eval { $run->() };
		my $e = $@;
		$err .= "$e" if defined $e && length $e;
	}
	select($old);
	close $ocap;
	return (defined $code ? $code : 2, $out, $err);
}

sub where_serve_request {
	my ($serve_root, $argv) = @_;
	my ($code, $out, $err) = where_run_buffered(1, sub {
		parse_options($argv) or return usage(2);
		$root = $serve_root;
		update_log_enabled();
		$slurp_epoch++;
		return where_main();
	});
	my $filtered = where_privacy_filter($out);
	return ($code, $filtered, $err);
}

# A persistent locator worker: bind a unix socket and answer one JSON line per
# connection with the same argv a one-shot call takes, so the MCP server pays
# where.pl's module loads, privacy state and per-request file-list walk without
# starting a fresh perl process each time. It exits when its parent server is
# gone (checked between accepts) or on SIGTERM.
sub where_serve {
	my $sock_path = defined $socket ? "$socket" : '';
	$serve_worker = 1;
	if (!length $sock_path) {
		print STDERR "where: --serve needs --socket PATH\n";
		return 2;
	}
	require IO::Socket::UNIX;
	require Socket;
	require IO::Select;
	require JSON::PP;
	unlink $sock_path if -e $sock_path;
	my $server = IO::Socket::UNIX->new(
		Type => Socket::SOCK_STREAM(), Local => $sock_path, Listen => 8,
	) or do {
		print STDERR "where: cannot listen on $sock_path: $!\n";
		return 1;
	};
	my $parent = getppid();
	my $serve_root = $root;
	my $json = JSON::PP->new->utf8->canonical;
	eval { where_privacy_filter('x') };    # build the filter state once
	$| = 1;
	while (1) {
		last if getppid() != $parent;
		my $sel = IO::Select->new($server);
		my @ready = $sel->can_read(2);
		next unless @ready;
		my $client = $server->accept();
		next unless $client;
		binmode($client, ':raw');
		my ($csel, $buf, $deadline) = (IO::Select->new($client), '', time() + 30);
		while (index($buf, "\n") < 0 && time() < $deadline) {
			my @r = $csel->can_read(0.5);
			next unless @r;
			my $n = sysread($client, my $chunk, 65536);
			last unless defined $n && $n > 0;
			$buf .= $chunk;
		}
		my ($line) = $buf =~ /^([^\n]*)/;
		my $req = eval { $json->decode($line // '') };
		my $r;
		if (ref $req eq 'HASH' && ref $req->{'argv'} eq 'ARRAY') {
			my @argv = grep { defined $_ && !ref $_ } @{ $req->{'argv'} };
			my ($code, $out, $err) = where_serve_request($serve_root, \@argv);
			$r = { ok => 1, code => $code, out => $out, err => $err };
		}
		else {
			$r = { ok => 0, code => 2, out => '', err => 'bad request' };
		}
		print $client $json->encode($r), "\n";
		close $client;
	}
	unlink $sock_path if -e $sock_path;
	return 0;
}

sub cli_main {
	my (@argv) = @_;
	return usage(2) unless parse_options(\@argv);
	return usage(0) if $help;
	return usage(2) unless defined $root && length $root && -d $root;
	return where_serve() if $serve;
	my ($code, $out, $err) = where_run_buffered(0, sub { return where_main(); });
	my $filtered = where_privacy_filter($out);
	print $filtered if length $filtered;
	print STDERR $err if length $err;
	return $code;
}

exit(cli_main(@ARGV));
