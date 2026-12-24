#!/usr/bin/env perl

# taste_gate.pl - jawn-oracle's Tier A gate: a changed source file must obey
# the house taste rules that can be checked mechanically.
#
#   perl scripts/taste_gate.pl --range A..B [--rev REV] [--root DIR] [--allow FILE] [--json]
#   perl scripts/taste_gate.pl --staged [--root DIR] [--allow FILE] [--json]
#   perl scripts/taste_gate.pl --worktree [--root DIR] [--allow FILE] [--json]
#   perl scripts/taste_gate.pl PATH ... [--root DIR] [--allow FILE] [--json]
#
# Rules:
#   no-private-in-suggestions
#     A changed Perl/JS/EP file that builds app suggestions or autocomplete from
#     an app list (internet_app_catalog, %gb::known_appts, ui_protocol_apps,
#     start_menu_maker, `select distinct app` ...) must filter private apps.
#     Use subs::apps_suggestible() (lib/JawnOS/Domain/Appointment.pm), the one
#     catalog read that excludes every private app even when a live fingerprint
#     unlock would reveal it in the window list; app_private_now() is the same
#     rule when the caller filters the catalog itself. A suggestion is never a
#     way to surface a private app.
#
# This is the enforcement half of jawn-oracle's Tier A rules: judge a change
# set, not the whole tree, so a new autocomplete cannot ship the leak the old
# code had. The escape is scripts/taste_gate_accepted.json: a JSON object
# mapping a changed path (or "path::rule") to a one-line reason. With --rev the
# accepted map is read at that revision (like the docs gate), so a reason added
# on the branch is honored before it reaches the primary.
#
# Exit: 0 pass, 1 rule violation(s), 2 usage or configuration error.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin qw($Bin);
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my %opt = (
	root => undef,
	range => undef,
	rev => undef,
	allow => undef,
	staged => 0,
	worktree => 0,
	json => 0,
	help => 0,
);
GetOptions(
	'root=s'   => \$opt{'root'},
	'range=s'  => \$opt{'range'},
	'rev=s'    => \$opt{'rev'},
	'allow=s'  => \$opt{'allow'},
	'staged'   => \$opt{'staged'},
	'worktree' => \$opt{'worktree'},
	'json'     => \$opt{'json'},
	'help|h'   => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

my $root = defined $opt{'root'} ? abs_path($opt{'root'}) : abs_path("$Bin/..");
die "taste_gate: --root directory does not exist\n"
	unless defined $root && length $root && -d $root;

my $mode = ($opt{'range'} ? 'range' : '') || ($opt{'staged'} ? 'staged' : '')
	|| ($opt{'worktree'} ? 'worktree' : '');
my @explicit = map { normalize_path($_) } @ARGV;
die "taste_gate: choose one of --range, --staged, --worktree or PATH args\n"
	if !length $mode && !@explicit;

my $SUGGEST_CONTEXT = qr/\b(?:suggest\w*|autocomplete\w*|typeahead\w*|app[_-]?complet\w*|complete_apps?)\b/i;
my $APP_SOURCE = qr/\b(?:internet_app_catalog|ui_protocol_apps|known_appts|start_menu_maker|search_app_matches)\b|select\s+distinct\s+app\b/i;
my $PRIVATE_FILTER = qr/\b(?:apps_suggestible|app_private_now)\b/;

my %RULES = (
	'no-private-in-suggestions' => \&check_no_private_in_suggestions,
);
my @RULE_ORDER = qw(no-private-in-suggestions);

# --- the accepted-reason allowlist -----------------------------------------
my $allow_given = defined $opt{'allow'};
my $allow_file = $allow_given ? abs_path($opt{'allow'}) : "$root/scripts/taste_gate_accepted.json";
$allow_file = $opt{'allow'} unless defined $allow_file && length $allow_file;

my (%accepted, @errors);
my $allow_rev = !$allow_given && defined $opt{'rev'} && length $opt{'rev'} ? $opt{'rev'} : undef;
my $allow_label = defined $allow_rev ? "$allow_rev:scripts/taste_gate_accepted.json"
	: (defined $allow_file && length $allow_file ? $allow_file : 'scripts/taste_gate_accepted.json');
my $allow_raw;
if (defined $allow_rev) {
	$allow_raw = git_show($allow_rev, 'scripts/taste_gate_accepted.json');
}
elsif (defined $allow_file && -f $allow_file) {
	open my $fh, '<', $allow_file or do {
		push @errors, "cannot read allowlist '$allow_file': $!";
	};
	if ($fh) {
		local $/;
		$allow_raw = <$fh>;
		close $fh;
	}
}
elsif ($allow_given) {
	push @errors, "allowlist '$allow_file' does not exist";
}
if (defined $allow_raw) {
	my $data = eval { JSON::PP::decode_json(defined $allow_raw ? $allow_raw : '') };
	if ($@ || ref $data ne 'HASH') {
		push @errors, "allowlist '$allow_label' is not a JSON object";
	}
	else {
		for my $key (sort keys %{$data}) {
			my $reason = $data->{$key};
			my $text = '';
			if (defined $reason && !ref $reason) {
				$text = "$reason";
				$text =~ s/^\s+|\s+$//g;
			}
			unless (length $text) {
				push @errors, "accepted entry '$key' has no reason";
				next;
			}
			$accepted{normalize_path($key)} = $text;
		}
	}
}
if (@errors) {
	finish_with_errors(\@errors);
}

# --- changed files ----------------------------------------------------------
my $mode_label = length $mode ? $mode : 'paths';
my @changed = length $mode ? changed_paths($mode) : @explicit;
my %seen;
@changed = grep { length && !$seen{$_}++ } @changed;

my (@violations, @accepted_hits, @judged);
for my $path (sort @changed) {
	next unless is_taste_source($path);
	my $text = content_for($path);
	next unless defined $text;
	push @judged, $path;
	for my $rule (@RULE_ORDER) {
		my @hits = $RULES{$rule}->($path, $text);
		for my $hit (@hits) {
			my $key = "$path\::$rule";
			if (exists $accepted{$key} || exists $accepted{$path}) {
				push @accepted_hits, {
					path => $path,
					rule => $rule,
					reason => (exists $accepted{$key} ? $accepted{$key} : $accepted{$path}),
				};
				next;
			}
			push @violations, $hit;
		}
	}
}

my $report = {
	ok => @violations ? 0 : 1,
	mode => $mode_label,
	root => $root,
	rev => defined $opt{'rev'} ? $opt{'rev'} : undef,
	allow_file => $allow_label,
	changed_count => scalar @judged,
	violations => \@violations,
	accepted => \@accepted_hits,
	errors => [],
};

if ($opt{'json'}) {
	print JSON::PP->new->canonical->encode($report), "\n";
	exit(@violations ? 1 : 0);
}

if (!@judged) {
	print "taste_gate: no changed source files\n";
	exit 0;
}
if (!@violations) {
	print 'taste_gate: pass (' . scalar(@judged) . ' changed file(s)'
		. (@accepted_hits ? ', ' . scalar(@accepted_hits) . ' accepted' : '') . ")\n";
	exit 0;
}

print 'taste_gate: ' . scalar(@violations) . " violation(s):\n";
for my $v (@violations) {
	print "  $v->{'path'}:$v->{'line'}  $v->{'rule'}\n";
	print "    $v->{'detail'}\n";
}
print "\nUse the canonical helper, or record a one-line reason in scripts/taste_gate_accepted.json\n";
print "(path or path::rule -> reason):\n";
for my $v (@violations) {
	my $key = $v->{'path'};
	print '  "' . $key . '": "why the rule does not apply"' . "\n";
}
exit 1;

# --- rules ---------------------------------------------------------------

sub is_taste_source {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	return 0 unless $path =~ /\.(?:pm|pl|js|mjs|cjs|ep)$/;
	return 0 if $path =~ m{^t/} || $path =~ m{^docs/};
	return 0 if $path =~ m{^scripts/taste_gate};
	return 1;
}

sub check_no_private_in_suggestions {
	my ($path, $text) = @_;
	return () unless $text =~ $SUGGEST_CONTEXT;
	my $source_line = 0;
	my @lines = split /\n/, $text, -1;
	for my $i (0 .. $#lines) {
		if ($lines[$i] =~ $APP_SOURCE) {
			$source_line = $i + 1;
			last;
		}
	}
	return () unless $source_line;
	return () if $text =~ $PRIVATE_FILTER;
	return ({
		path => $path,
		rule => 'no-private-in-suggestions',
		line => $source_line,
		detail => 'app suggestions must use subs::apps_suggestible() (or app_private_now) so a private app never surfaces',
	});
}

# --- helpers ----------------------------------------------------------------

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
taste_gate.pl - require a change that builds app suggestions to filter private apps

  perl scripts/taste_gate.pl --range A..B [--rev REV] [--root DIR] [--allow FILE] [--json]
  perl scripts/taste_gate.pl --staged [--root DIR] [--allow FILE] [--json]
  perl scripts/taste_gate.pl --worktree [--root DIR] [--allow FILE] [--json]
  perl scripts/taste_gate.pl PATH ... [--root DIR] [--allow FILE] [--json]

  --range A..B  changed paths from git diff A..B
  --staged      changed paths staged for commit
  --worktree    changed and untracked paths in the working tree
  --rev REV     read files and the accepted map from git revision REV instead of the working tree
  --root DIR    the git checkout to judge (default: this checkout)
  --allow FILE  accepted reasons JSON (default: scripts/taste_gate_accepted.json; read at --rev when given)
  --json        machine-readable report

Rules: no-private-in-suggestions - an app suggestion/autocomplete source must
use subs::apps_suggestible() (or app_private_now()) so a private app never
surfaces. Escape with a one-line reason per changed path (or path::rule) in
scripts/taste_gate_accepted.json: {"path": "why the rule does not apply"}.
USAGE
	exit $code;
}

sub finish_with_errors {
	my ($errs) = @_;
	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode({ ok => 0, errors => $errs }), "\n";
	}
	else {
		print STDERR "taste_gate: error: $_\n" for @$errs;
	}
	exit 2;
}

sub normalize_path {
	my ($path) = @_;
	return '' unless defined $path;
	$path =~ s/\\/\//g;
	$path =~ s/^\.\///;
	$path =~ s/^\.worktrees\/[^\/]+\///;
	return $path;
}

sub git {
	my @args = @_;
	delete local @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	open(my $fh, '-|', 'git', '-C', $root, @args) or return (127, '');
	local $/;
	my $out = <$fh>;
	$out = '' unless defined $out;
	close $fh;
	return ($? >> 8, $out);
}

sub git_show {
	my ($rev, $path) = @_;
	my ($rc, $out) = git('show', "$rev:$path");
	return $rc == 0 ? $out : undef;
}

sub slurp {
	my ($file) = @_;
	open my $fh, '<', $file or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub content_for {
	my ($path) = @_;
	return undef unless defined $path && length $path;
	if (defined $opt{'rev'} && length $opt{'rev'}) {
		my $text = git_show($opt{'rev'}, $path);
		return $text if defined $text;
	}
	return slurp("$root/$path");
}

sub changed_paths {
	my ($which) = @_;
	my ($rc, $out);
	if ($which eq 'range') {
		my $range = $opt{'range'};
		($rc, $out) = git('diff', '--name-only', '--no-renames', $range);
		die "taste_gate: git diff $range failed\n" if $rc != 0;
	}
	elsif ($which eq 'staged') {
		($rc, $out) = git('diff', '--cached', '--name-only', '--no-renames');
		die "taste_gate: git diff --cached failed\n" if $rc != 0;
	}
	elsif ($which eq 'worktree') {
		($rc, $out) = git('status', '--porcelain', '--untracked-files=all');
		die "taste_gate: git status failed\n" if $rc != 0;
		my @paths;
		for my $line (split /\n/, $out) {
			next unless length $line;
			my $path = substr($line, 3);
			$path = $1 if $path =~ /^.* -> (.+)$/;
			$path =~ s/^"(.*)"$/$1/;
			$path = normalize_path($path);
			push @paths, $path if length $path;
		}
		return @paths;
	}
	my @paths;
	for my $line (split /\n/, $out) {
		my $path = normalize_path($line);
		push @paths, $path if length $path;
	}
	return @paths;
}
