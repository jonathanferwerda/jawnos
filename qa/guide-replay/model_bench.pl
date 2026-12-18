#!/usr/bin/perl

# Model-backed replay for the Guide's sixteen-verb contract (six core, six
# record, the house verbs stop and generate, and the teaching verbs alias and
# unalias).
#
#   perl qa/guide-replay/model_bench.pl [--limit N] [--contract-only]
#   perl qa/guide-replay/model_bench.pl --self-test
#   perl qa/guide-replay/model_bench.pl --json [--report /tmp/...]
#
# The deterministic bench scores the contract's resolver and normalizer. This
# bench asks the same question through two prompts and compares what the model
# picks:
#
#   contract  help::guide_contract_prompt, the six core verbs, six record
#             verbs, the house verbs stop and generate and the teaching verbs
#             alias and unalias, plus the contract app-action block for the
#             expected app (and a plan's step apps);
#   old       help::actions_prompt, the legacy action list, plus the legacy
#             app-action block for the same apps.
#
# Both prompts carry the same app-action rows, so the difference measured is
# the shape, not missing context. The reply is parsed with json_from_model and
# normalized with guide_contract_normalize, exactly as the controller does.
#
# The script's own checkout supplies the code; --root names the checkout whose
# live settings and database the replay reads, so a worktree can measure the
# prompt it is changing.
#
# Strictly read-only: no database write, no setting write, no index build. The
# live settings are read through a read-only SQLite handle; the spend note,
# vault seed and log writers are stubbed, and a missed write path still lands
# on a query_only handle. It writes only the optional --report JSON file.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use Cwd ();
use JSON::PP ();
use Time::HiRes qw(time);

# The live model output that made the three-step Music plan a fixture row. It is
# the realistic example for the README and --self-test; the fixture records it
# as the expected plan, and the bench scores whatever the model returns against
# that expectation rather than replaying this string.
our $SAMPLE_PLAN_JSON = '{"verb":"plan","steps":[{"verb":"act","app":"music","do":"transport","params":{"action":"play"}},{"verb":"act","app":"music","do":"transport","params":{"action":"volume","value":0.3}},{"verb":"act","app":"music","do":"fullscreen","params":{"value":1}}]}';

# The fixture ceiling. It was 30, then 32 when the stop and generate rows
# landed; the alias row and room for its sibling take it to 34. bench.pl
# declares the same ceiling and both README and the tests name it, so the
# fixture, the harnesses and their checks cannot drift apart.
our $FIXTURE_ROW_CEILING = 34;

# ---------------------------------------------------------------- result rows -
package GuideModelBench::Rows;

sub new {
	my ($class, $rows, $cols) = @_;
	return bless {
		rows => (ref $rows eq 'ARRAY' ? $rows : []),
		cols => (ref $cols eq 'ARRAY' ? $cols : []),
	}, $class;
}
sub hashes { return $_[0]{'rows'} }
sub hash { return $_[0]{'rows'}[0] }
sub rows { return scalar @{ $_[0]{'rows'} } }
sub columns { return $_[0]{'cols'} }
sub array {
	my ($self) = @_;
	my $row = $self->{'rows'}[0] or return undef;
	return [ map { $row->{$_} } @{ $self->{'cols'} } ];
}
sub arrays {
	my ($self) = @_;
	return [ map {
		my $row = $_;
		[ map { $row->{$_} } @{ $self->{'cols'} } ]
	} @{ $self->{'rows'} } ];
}
sub finish { return 1 }

# A tiny read-only stand-in for the Mojo::SQLite database object the shipped
# readers expect. It offers query/select/dbh; every write method refuses. The
# DBI handle underneath is opened mode=ro with query_only=ON.
package GuideModelBench::DB;

sub new {
	my ($class, $dbh, $path) = @_;
	return bless { dbh => $dbh, path => $path }, $class;
}
sub dbh { return $_[0]{'dbh'} }
sub path { return $_[0]{'path'} }

sub query {
	my ($self, $sql, @bind) = @_;
	return GuideModelBench::Rows->new([], []) unless defined $sql && length $sql;
	# The wrapper is a read door even if a caller forgets the stubs above.
	return GuideModelBench::Rows->new([], [])
		if $sql =~ /^\s*(?:insert|update|delete|replace|drop|alter|create|vacuum|attach|detach|pragma\s+\w+\s*=)\b/i;
	my $sth = eval { $self->{'dbh'}->prepare($sql) };
	return GuideModelBench::Rows->new([], []) unless $sth;
	return GuideModelBench::Rows->new([], []) unless eval { $sth->execute(@bind); 1 };
	my $rows = eval { $sth->fetchall_arrayref({}) } || [];
	my $cols = $sth->{'NAME'} || [];
	eval { $sth->finish };
	return GuideModelBench::Rows->new($rows, $cols);
}

sub select {
	my ($self, $table, $columns, $params, $filters) = @_;
	require SQL::Abstract;
	my ($sql, @bind) = SQL::Abstract->new->select($table, $columns, $params, $filters);
	return $self->query($sql, @bind);
}

sub insert { die "model_bench: the replay database is read-only\n" }
sub update { die "model_bench: the replay database is read-only\n" }
sub delete { die "model_bench: the replay database is read-only\n" }

package main;

my @args = @ARGV;
my %opt = (
	fixture => "$FindBin::Bin/fixture.json",
	root => Cwd::abs_path("$FindBin::Bin/../..") || "$FindBin::Bin/../..",
	db => '',
	limit => 8,
	limit_set => 0,
	all => 0,
	model => '',
	contract_only => 0,
	old_only => 0,
	surface => 'guide',
	json => 0,
	self_test => 0,
	help => 0,
	report => '',
);

while (@args) {
	my $a = shift @args;
	if ($a eq '--fixture') {
		my $v = shift @args;
		die "model_bench: --fixture needs a path\n" unless defined $v && length $v;
		$opt{'fixture'} = $v;
		next;
	}
	if ($a eq '--root' || $a eq '--db' || $a eq '--model') {
		my $v = shift @args;
		die "model_bench: $a needs a value\n" unless defined $v && length $v;
		my $key = $a;
		$key =~ s/^--//;
		$key =~ s/-/_/g;
		$opt{$key} = $v;
		next;
	}
	if ($a eq '--limit') {
		my $v = shift @args;
		die "model_bench: --limit needs a whole number\n" unless defined $v && $v =~ /^\d+$/;
		$opt{'limit'} = int($v);
		$opt{'limit_set'} = 1;
		next;
	}
	if ($a eq '--all') { $opt{'all'} = 1; next; }
	if ($a eq '--contract-only') { $opt{'contract_only'} = 1; next; }
	if ($a eq '--surface') {
		my $v = shift @args;
		die "model_bench: --surface needs guide or voice\n"
			unless defined $v && $v =~ /^(?:guide|voice)$/;
		$opt{'surface'} = $v;
		next;
	}
	if ($a eq '--old-only') { $opt{'old_only'} = 1; next; }
	if ($a eq '--json') { $opt{'json'} = 1; next; }
	if ($a eq '--self-test') { $opt{'self_test'} = 1; next; }
	if ($a eq '--help' || $a eq '-h') { $opt{'help'} = 1; next; }
	if ($a eq '--report') {
		my $v = (@args && $args[0] !~ /^--/) ? shift @args : '';
		$opt{'report'} = length $v ? $v : 'AUTO';
		next;
	}
	die "model_bench: unknown option $a (try --help)\n";
}

die "model_bench: choose one prompt: --contract-only or --old-only, not both\n"
	if $opt{'contract_only'} && $opt{'old_only'};
$opt{'limit'} = 0 if $opt{'all'};

if ($opt{'help'}) {
	print <<'USAGE';
guide-replay model_bench - ask a live model the same question through the
contract prompt and the old action prompt, then score both replies (read-only)

  perl qa/guide-replay/model_bench.pl [--limit N] [--contract-only]
  perl qa/guide-replay/model_bench.pl [--old-only] [--json]
  perl qa/guide-replay/model_bench.pl --self-test
  perl qa/guide-replay/model_bench.pl [--root DIR] [--db PATH] [--model NAME]
                                      [--fixture FILE] [--report [FILE]] [--help]

  --fixture FILE     fixture to replay (default qa/guide-replay/fixture.json)
  --limit N          score at most N rows (default 8; keeps the model bill small)
  --all              score every row
  --contract-only    run only the contract prompt
  --old-only         run only the legacy action prompt
  --model NAME       use this model instead of mail/help_assistant
  --surface SURFACE  compare as `guide` (default) or `voice`; voice uses the
                     spoken prompt shape and the voice model selection
  --root DIR         checkout whose live settings and database the replay reads;
                     code always comes from this script's own checkout
                     (default this worktree; use --root ~/jawnos for live rows)
  --db PATH          database to read (default ROOT/database/jawnos.db)
  --json             print one JSON object instead of the table
  --report [FILE]    write the JSON report to FILE (default
                     /tmp/guide-model-replay-<time>-<pid>.json)
  --self-test        validate the fixture and exercise the prompt builders and
                     normalizer with local stubs; no database, no model
  --help             this text

Both prompts carry the same app-action rows for the expected app (and a plan's
step apps), so the comparison is about the shape of the prompt. The model reply
is parsed with json_from_model and normalized with guide_contract_normalize.

Nothing is written except the optional --report file (and a model call's own
usage note is stubbed). The database is opened with mode=ro and query_only=ON.
USAGE
	exit 0;
}

# ---------------------------------------------------------------- utilities --

sub _trim {
	my ($text) = @_;
	return '' unless defined $text && !ref $text;
	$text = "$text";
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub read_json {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "model_bench: cannot read $path: $!\n";
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP->new->utf8->decode($raw) };
	die "model_bench: $path is not valid JSON: $@\n" unless ref $data;
	return $data;
}

# ---------------------------------------------------------------- the runtime -

# Load the shipped layer the two prompt builders read. Offline mode stubs every
# door to the database and settings; live mode opens ROOT/database/jawnos.db
# read-only and lets setting_grabber read the model name and the encrypted key.
sub load_runtime {
	my ($root, $live, $db_path) = @_;
	# The script's own tree is the code; --root is the checkout that holds the
	# live settings and database. Keeping them apart lets a worktree replay the
	# live rows against the prompt it is changing.
	my $code_root = Cwd::abs_path("$FindBin::Bin/../..") || "$FindBin::Bin/../..";
	my $run_cwd = Cwd::getcwd();
	$root = Cwd::abs_path($root) || $root if defined $root && length $root;
	$db_path = "$run_cwd/$db_path"
		if defined $db_path && length $db_path && $db_path !~ m{^/};
	chdir $code_root or die "model_bench: cannot chdir to $code_root: $!\n";
	unshift @INC, "$code_root/lib";

	require './perl/gb/03_engines_and_tools.pl';
	require './perl/gb/09_voice_actions_house.pl';
	require './perl/gb/10_voice_actions_comms.pl';
	require './perl/gb/11_voice_actions_system.pl';
	require './perl/gb/12_voice_actions_errand.pl';
	require './perl/gb/13_voice_actions_media.pl';
	require './perl/gb/14_app_actions_registry.pl';
	require './perl/help.pl';
	require JawnOS::Domain::Loader;

	# Load every module whose sub is stubbed below first, so a later lazy load
	# cannot replace the stub with the real writer.
	require JawnOS::Domain::Key;
	require JawnOS::Domain::Name;
	require JawnOS::Domain::Ai;
	require JawnOS::Domain::Ai2;
	require JawnOS::Domain::Run;
	require JawnOS::Domain::House2;
	require JawnOS::Domain::Crypt;
	require JawnOS::Domain::Note;
	require JawnOS::Domain::Tunnel;
	require JawnOS::Domain::Say;
	require JawnOS::Domain::Render;
	require Mojo::UserAgent;
	require Mojo::JSON;

	my $ro;
	my $ro_path = '';
	if ($live) {
		$ro_path = length $db_path ? $db_path : "$root/database/jawnos.db";
		die "model_bench: no database at $ro_path (use --db PATH)\n"
			unless -e $ro_path;
		my $dbh = open_readonly($ro_path);
		die "model_bench: cannot open $ro_path read-only\n" unless $dbh;
		$ro = GuideModelBench::DB->new($dbh, $ro_path);
	}

	# The vault row is keyed by this machine's signatorial. Read the identity
	# file directly instead of signatorial_designer(), which heals the missing
	# home copy by writing it.
	my $signatorial = '0000000000000000';
	if ($live) {
		my @files = ("$root/database/.jawnos_signatorial_id");
		push @files, "$ENV{'HOME'}/.jawnos_signatorial_id"
			if defined $ENV{'HOME'} && length $ENV{'HOME'};
		foreach my $file (@files) {
			next unless -e $file;
			my $id = eval {
				open(my $fh, '<', $file) or die;
				local $/;
				my $v = <$fh>;
				close $fh;
				$v;
			};
			next unless defined $id;
			$id =~ s/\s+//g;
			if ($id =~ /^[0-9a-f]{16,64}$/i) { $signatorial = lc $id; last; }
		}
	}

	$subs::NOTE_MEMO_MAX = 1000 unless defined $subs::NOTE_MEMO_MAX;
	$gb::duty_time = 0 unless defined $gb::duty_time;
	$gb::suds = '' unless defined $gb::suds;
	{
		no warnings 'redefine';
		# The Crew places a role by reading the roster. A replay is one call
		# against the model the settings name, so keep the placement local.
		*crew::resolve_model = sub {
			my ($want) = @_;
			return (defined $want ? $want : '', 'model_bench');
		};
		*crew::peer_machine_row = sub { return undef };

		*subs::database_grabber = sub {
			return $live ? ($ro, $ro_path, undef) : ();
		};
		# Every writer is inert. The read-only handle is the second guard.
		*subs::db_insert = sub { return undef };
		*subs::db_update = sub { return 0 };
		*subs::db_delete = sub { return 0 };
		*subs::setting_setter = sub { return 0 };
		*subs::setting_deleter = sub { return 0 };
		*subs::log_writer = sub { return 0 };
		*subs::say_it = sub { return 0 };
		*subs::ai_spend_note = sub { return 0 };
		*subs::vault_seed = sub { return 0 };
		*subs::vault_pull_from_peer = sub { return undef };
		*subs::door_set = sub { return 0 };
		*subs::signatorial_identity_write = sub {
			return defined $_[0] ? $_[0] : '';
		};
		*subs::signatorial_designer = sub { return $signatorial };
		*subs::device_setter = sub { return 'computer' };
		*subs::setting_grabber = sub { return undef } unless $live;
		*subs::suds_grabber = sub { return '' } unless $live;
	}
	# Visibility reads an unset place rating without the live database. Keep the
	# one known benign warning quiet, exactly as the deterministic bench does.
	$SIG{'__WARN__'} = sub {
		my $message = shift;
		return if $message =~ /Use of uninitialized value \$rating in pattern match/;
		print STDERR $message;
	};
	return;
}

sub open_readonly {
	my ($path) = @_;
	require DBI;
	my $dbh = eval {
		DBI->connect("dbi:SQLite:uri=file:$path?mode=ro", '', '',
			{ RaiseError => 1, PrintError => 0 });
	};
	if (!$dbh) {
		$dbh = eval {
			DBI->connect("dbi:SQLite:dbname=$path", '', '',
				{ RaiseError => 1, PrintError => 0, ReadOnly => 1 });
		};
	}
	if ($dbh) {
		eval { $dbh->do('PRAGMA query_only=ON') };
	}
	return $dbh;
}

# ---------------------------------------------------------------- the fixture -

sub validate_fixture {
	my ($data, $rows, $path) = @_;
	die "model_bench: $path must be { rows: [...] }\n"
		unless ref $data eq 'HASH' && ref $rows eq 'ARRAY';
	die "model_bench: the fixture needs 20-$FIXTURE_ROW_CEILING rows, saw " . scalar(@{$rows}) . "\n"
		unless @{$rows} >= 20 && @{$rows} <= $FIXTURE_ROW_CEILING;
	my %verb = map { $_ => 1 } @{ subs::guide_contract_verbs() };
	my (%seen_q, %groups, %verbs);
	foreach my $row ( @{$rows} ) {
		die "model_bench: a fixture row is not an object\n" unless ref $row eq 'HASH';
		my $q = _trim($row->{'q'});
		die "model_bench: a fixture row has no question\n" unless length $q;
		die "model_bench: duplicate fixture question: $q\n" if $seen_q{$q}++;
		my $group = _trim($row->{'group'});
		die "model_bench: the question '$q' has no group\n" unless length $group;
		my $expect = $row->{'expect'};
		die "model_bench: the question '$q' has no expect object\n" unless ref $expect eq 'HASH';
		my $v = _trim($expect->{'verb'});
		die "model_bench: '$q' has verb '$v', not one of the contract verbs\n" unless $verb{$v};
		my $act_do = lc(_trim($expect->{'do'}));
		die "model_bench: '$q' is an act without app and do\n"
			if $v eq 'act'
				&& (!length $act_do
					|| ($act_do ne 'remind' && !length(_trim($expect->{'app'}))));
		# A search finds a thing; a named app action is a read. The normalizer's
		# search branch carries no app or do, so a fixture that named them could
		# never match and would score a correct reply as a miss.
		die "model_bench: '$q' is a search with an app or do; a named app read action is read\n"
			if $v eq 'search'
				&& (length(_trim($expect->{'app'})) || length $act_do);
		die "model_bench: '$q' is a $v without an app\n"
			if ($v eq 'create' || $v eq 'update' || $v eq 'delete' || $v eq 'stop')
				&& !length(_trim($expect->{'app'}));
		die "model_bench: '$q' is a generate without a kind and a prompt\n"
			if $v eq 'generate'
				&& (!length(_trim($expect->{'kind'})) || !length(_trim($expect->{'prompt'})));
		# Teaching a word carries the word and, for alias, the thing it names.
		# The controller's alias branch keys on both fields.
		die "model_bench: '$q' is an alias without an alias and a target\n"
			if $v eq 'alias'
				&& (!length(_trim($expect->{'alias'})) || !length(_trim($expect->{'target'})));
		die "model_bench: '$q' is an unalias without an alias\n"
			if $v eq 'unalias' && !length(_trim($expect->{'alias'}));
		die "model_bench: '$q' is a plan without steps\n"
			if $v eq 'plan' && (ref $expect->{'steps'} ne 'ARRAY' || !@{ $expect->{'steps'} });
		if ($v eq 'plan') {
			my $steps = $expect->{'steps'};
			die "model_bench: '$q' needs a plan with at least two steps\n" unless @{$steps} >= 2;
			foreach my $step ( @{$steps} ) {
				die "model_bench: '$q' has a plan step without a verb\n"
					unless ref $step eq 'HASH' && $verb{ _trim($step->{'verb'}) };
			}
		}
		$groups{$group}++;
		$verbs{$v}++;
	}
	foreach my $need (qw(direct paraphrase memory analytical)) {
		die "model_bench: the fixture needs a $need group\n" unless $groups{$need};
	}
	die "model_bench: the fixture needs one plan row\n" unless $verbs{'plan'};
	return { groups => \%groups, verbs => \%verbs };
}

# The legacy action guide_contract_normalize must produce for one expectation.
# For a plan the top-level app/do are descriptive; the steps are the contract.
sub expected_action {
	my ($expect) = @_;
	$expect = {} unless ref $expect eq 'HASH';
	my $verb = lc(_trim($expect->{'verb'}));
	if ($verb eq 'answer') { return { action => 'say' } }
	if ($verb eq 'ask') { return { action => 'ask' } }
	if ($verb eq 'search') { return { action => 'find' } }
	if ($verb eq 'act') {
		my $do = lc(_trim($expect->{'do'}));
		# A reminder is the general act shape with no app; it normalizes to the
		# purpose-built legacy remind action, not the app bridge.
		return { action => 'remind' } if $do eq 'remind';
		return { action => 'app', app => _trim($expect->{'app'}), do => $do };
	}
	if ($verb eq 'read') {
		my $table = _trim($expect->{'table'});
		my $metric = _trim($expect->{'metric'});
		if (length $table || length $metric) {
			my %want = (action => 'data');
			$want{'table'} = $table if length $table;
			$want{'metric'} = $metric if length $metric;
			return \%want;
		}
		my $kind = lc(_trim($expect->{'kind'}));
		return { action => 'records', kind => $kind } if length $kind;
		my $app = _trim($expect->{'app'});
		my $do = lc(_trim($expect->{'do'}));
		return { action => 'app', app => $app, do => $do } if length $app && length $do;
		return { action => 'find' };
	}
	if ($verb eq 'create' || $verb eq 'update' || $verb eq 'delete') {
		return { action => $verb, app => _trim($expect->{'app'}) };
	}
	if ($verb eq 'undo' || $verb eq 'promote' || $verb eq 'discard') {
		return { action => $verb };
	}
	if ($verb eq 'stop') {
		return { action => 'stop', app => _trim($expect->{'app'}) };
	}
	if ($verb eq 'generate') {
		my %want = (action => 'generate', kind => lc(_trim($expect->{'kind'})));
		$want{'app'} = _trim($expect->{'app'}) if length(_trim($expect->{'app'}));
		return \%want;
	}
	if ($verb eq 'alias') {
		# The word and its target keep the person's spelling; the controller's
		# alias branch keys on the legacy action name and these two fields.
		return {
			action => 'alias',
			alias => _trim($expect->{'alias'}),
			target => _trim($expect->{'target'}),
		};
	}
	if ($verb eq 'unalias') {
		return { action => 'unalias', alias => _trim($expect->{'alias'}) };
	}
	if ($verb eq 'plan') {
		my $steps = ref $expect->{'steps'} eq 'ARRAY' ? $expect->{'steps'} : [];
		return { action => 'program', steps => [ map { expected_action($_) } @{$steps} ] };
	}
	return { action => $verb };
}

# Compare the normalized reply with the expected action. A plan is compared by
# step count and each step's app/do; everything else by the fields the fixture
# names.
sub action_matches {
	my ($got, $want) = @_;
	return 0 unless ref $got eq 'HASH' && ref $want eq 'HASH';
	my $wa = $want->{'action'} // '';
	return 0 unless (($got->{'action'} // '') eq $wa);
	if ($wa eq 'program') {
		my $gs = ref $got->{'steps'} eq 'ARRAY' ? $got->{'steps'} : [];
		my $ws = ref $want->{'steps'} eq 'ARRAY' ? $want->{'steps'} : [];
		return 0 unless @{$gs} == @{$ws};
		for my $i ( 0 .. $#{$ws} ) {
			return 0 unless action_matches($gs->[$i], $ws->[$i]);
		}
		return 1;
	}
	foreach my $k (qw(app do kind table metric alias target)) {
		next unless exists $want->{$k};
		my $g = defined $got->{$k} ? "$got->{$k}" : '';
		my $w = defined $want->{$k} ? "$want->{$k}" : '';
		return 0 unless $g eq $w;
	}
	return 1;
}

# ---------------------------------------------------------------- the prompts -

sub app_list_for_row {
	my ($row) = @_;
	my $expect = ref $row->{'expect'} eq 'HASH' ? $row->{'expect'} : {};
	my @apps;
	my $add = sub {
		my ($app) = @_;
		$app = _trim($app);
		return unless length $app;
		return if grep { $_ eq $app } @apps;
		push @apps, $app;
	};
	$add->($expect->{'app'});
	if (($expect->{'verb'} // '') eq 'plan' && ref $expect->{'steps'} eq 'ARRAY') {
		foreach my $step ( @{ $expect->{'steps'} } ) {
			next unless ref $step eq 'HASH';
			$add->($step->{'app'});
		}
	}
	return \@apps;
}

# Build both system prompts with the same app-action rows. The dynamic house
# context (persona, learned lines, memory hints) is stubbed for both, so the
# comparison is the shape of the action list, not a different house mood on
# each call.
sub build_prompts {
	my ($row, $surface) = @_;
	$surface = 'guide' unless defined $surface && length $surface;
	my $q = _trim($row->{'q'});
	my $expect = ref $row->{'expect'} eq 'HASH' ? $row->{'expect'} : {};
	my $expect_app = _trim($expect->{'app'});
	my $apps = app_list_for_row($row);
	my ($contract, $old);
	{
		no warnings 'redefine';
		local *subs::guide_contract_candidates = sub {
			my ($text, $opts) = @_;
			my $first = ref $expect->{'steps'} eq 'ARRAY' && @{ $expect->{'steps'} }
				? $expect->{'steps'}[0] : $expect;
			my $app = length $expect_app ? $expect_app : _trim($first->{'app'});
			my $do = _trim($expect->{'do'}) || _trim($first->{'do'});
			return { ok => 0, candidates => [], confidence => 0 } unless length $app;
			return {
				ok => 1, confidence => 1,
				candidates => [ {
					kind => 'action', app => $app, do => $do,
					score => 1, why => 'fixture',
				} ],
			};
		};
		local *help::learned_tool_lines = sub { return '' };
		local *help::prompt_rules = sub { return '' };
		local *help::live_ability_lines = sub { return '' };
		local *help::macro_lines = sub { return '' };
		local *subs::setting_grabber = sub { return undef };
		local *subs::guide_turn_action_hint = sub { return '' };
		local *subs::guide_turn_lessons = sub { return '' };
		local *subs::the_jawn_block = sub { return '' };
		local *subs::the_jawn_mood_words = sub { return '' };
		local *subs::the_jawn_mirror = sub { return '' };
		local *subs::the_jawn_grounding_words = sub { return '' };
		local *subs::data_query_prompt_facts = sub { return '' };

		my $with_bindings = ($surface eq 'voice') ? 1 : 0;
		my $allowed;
		if ($surface eq 'voice') {
			$allowed = {};
			my $live = eval { help::live_verb_names('voice') } || {};
			$allowed->{$_} = 1 for grep { defined && length } keys %{$live};
			$allowed->{$_} = 1 for qw(remember_rule forget_rule close_windows);
		}
		$contract = help::guide_contract_prompt($surface, $expect_app, 'principal', $q, $with_bindings, $allowed);
		foreach my $app ( @{$apps} ) {
			my $block = help::guide_contract_action_lines($app);
			$contract .= "\n" . $block if length $block;
		}
		$old = help::actions_prompt(undef, 0, $q, ($surface eq 'voice' ? 1 : undef), $surface, $expect_app, 'principal', '', 0);
		foreach my $app ( @{$apps} ) {
			my $block = help::app_action_lines($app);
			$old .= "\n" . $block if length $block;
		}
		if ($surface eq 'voice') {
			my $tail = "\nOnly the actions listed above exist on this turn; ignore any rule that names an action not listed.\n"
				. "This is a spoken conversation to the person's watch or deck, transcribed on-device: words may be misheard. Use the conversation so far to resolve a follow-up or an answer to your own question; when the intent is clear, act or answer. Keep spoken answers to one or two short sentences.\n";
			$contract .= $tail;
			$old .= $tail;
		}
	}
	return ($contract, $old, $apps);
}

# ---------------------------------------------------------------- the model --

sub raw_shape {
	my ($raw) = @_;
	return 'verb' if ref $raw eq 'HASH' && defined $raw->{'verb'} && length "$raw->{'verb'}";
	return 'action' if ref $raw eq 'HASH' && defined $raw->{'action'} && length "$raw->{'action'}";
	return 'none';
}

sub ask_model {
	my ($system, $question, $model, $fallback, $thinking) = @_;
	my $started = time;
	my ($parts, $err) = eval {
		subs::ai_chat_parts_with_fallback(
			$model, $fallback,
			[ { role => 'system', content => $system },
			  { role => 'user', content => $question } ],
			$thinking, 'help_assistant', { json => 1 },
		);
	};
	if ($@) {
		$parts = undef;
		$err = 'model call died: ' . ($@ =~ s/\s+/ /gr);
	}
	my $latency = int((time - $started) * 1000 + 0.5);
	my $text = '';
	$text = subs::ai_parts_text($parts, 'text') if ref $parts eq 'ARRAY';
	$text = '' unless defined $text;
	my $parsed = length $text ? eval { subs::json_from_model($text) } : undef;
	my $normalized = ref $parsed eq 'HASH'
		? eval { subs::guide_contract_normalize($parsed) } : undef;
	return {
		ok => (defined $err ? 0 : 1),
		err => (defined $err ? "$err" : ''),
		latency_ms => $latency,
		reply_chars => length $text,
		reply_snippet => substr($text, 0, 400),
		raw => (ref $parsed eq 'HASH' ? $parsed : undef),
		normalized => (ref $normalized eq 'HASH' ? $normalized : undef),
	};
}

sub score_result {
	my ($expect, $res, $mode) = @_;
	my $want = expected_action($expect);
	my $norm = $res->{'normalized'};
	my $shape = raw_shape($res->{'raw'});
	my $out = {
		shape => $shape,
		shape_match => ($mode eq 'contract' ? ($shape eq 'verb') : ($shape eq 'action')) ? 1 : 0,
		action => (ref $norm eq 'HASH' ? ($norm->{'action'} // '') : ''),
		app => (ref $norm eq 'HASH' ? ($norm->{'app'} // '') : ''),
		do => (ref $norm eq 'HASH' ? lc($norm->{'do'} // '') : ''),
		kind => (ref $norm eq 'HASH' ? ($norm->{'kind'} // '') : ''),
		table => (ref $norm eq 'HASH' ? ($norm->{'table'} // '') : ''),
		metric => (ref $norm eq 'HASH' ? ($norm->{'metric'} // '') : ''),
		terminal => (ref $norm eq 'HASH' && ($norm->{'action'} // '') =~ /^(?:say|ask|done)$/) ? 1 : 0,
		full_match => 0,
		action_match => 0,
		error => $res->{'err'},
		latency_ms => $res->{'latency_ms'},
		reply_chars => $res->{'reply_chars'},
		reply_snippet => $res->{'reply_snippet'},
	};
	my $want_action = $want->{'action'} // '';
	if ($want_action eq 'program') {
		$out->{'want_steps'} = scalar @{ ref $want->{'steps'} eq 'ARRAY' ? $want->{'steps'} : [] };
		$out->{'step_count'} = 0;
		$out->{'plan_match'} = 0;
		$out->{'steps'} = [];
	}
	else {
		$out->{'app_match'} = 0 if exists $want->{'app'};
		$out->{'do_match'} = 0 if exists $want->{'do'};
		$out->{'kind_match'} = 0 if exists $want->{'kind'};
		$out->{'table_match'} = 0 if exists $want->{'table'};
		$out->{'metric_match'} = 0 if exists $want->{'metric'};
	}
	if (ref $norm eq 'HASH') {
		$out->{'action_match'} = (($norm->{'action'} // '') eq $want_action) ? 1 : 0;
		$out->{'full_match'} = action_matches($norm, $want) ? 1 : 0;
		if ($want_action eq 'program') {
			my $gs = ref $norm->{'steps'} eq 'ARRAY' ? $norm->{'steps'} : [];
			$out->{'step_count'} = scalar @{$gs};
			$out->{'plan_match'} = $out->{'full_match'};
			$out->{'steps'} = [ map {
				my $s = ref $_ eq 'HASH' ? $_ : {};
				{ action => ($s->{'action'} // ''), app => ($s->{'app'} // ''), do => lc($s->{'do'} // '') };
			} @{$gs} ];
		}
		else {
			$out->{'app_match'} = (($norm->{'app'} // '') eq $want->{'app'}) ? 1 : 0
				if exists $want->{'app'};
			$out->{'do_match'} = (lc($norm->{'do'} // '') eq $want->{'do'}) ? 1 : 0
				if exists $want->{'do'};
			$out->{'kind_match'} = (($norm->{'kind'} // '') eq $want->{'kind'}) ? 1 : 0
				if exists $want->{'kind'};
			$out->{'table_match'} = (($norm->{'table'} // '') eq $want->{'table'}) ? 1 : 0
				if exists $want->{'table'};
			$out->{'metric_match'} = (($norm->{'metric'} // '') eq $want->{'metric'}) ? 1 : 0
				if exists $want->{'metric'};
		}
	}

	return $out;
}

# ---------------------------------------------------------------- the run ----

sub _mode_line {
	my ($label, $r) = @_;
	return sprintf('%-8s no reply%s', $label, (length $r->{'error'} ? ' (' . $r->{'error'} . ')' : ''))
		unless length $r->{'action'};
	my $what = $r->{'action'};
	if ($what eq 'program') {
		$what = 'program[' . ($r->{'step_count'} // 0) . '/' . ($r->{'want_steps'} // 0) . ']';
	}
	elsif (length $r->{'app'} || length $r->{'do'}) {
		$what .= '/' . $r->{'app'} if length $r->{'app'};
		$what .= '/' . $r->{'do'} if length $r->{'do'};
	}
	elsif (length $r->{'kind'}) { $what .= '/' . $r->{'kind'} }
	elsif (length $r->{'table'}) { $what .= '/' . $r->{'table'} }
	return sprintf('%-8s shape=%-6s -> %-28s full=%s%s  %dms',
		$label, $r->{'shape'}, $what,
		($r->{'full_match'} ? 'yes' : 'no'),
		(length $r->{'error'} ? ' error=' . $r->{'error'} : ''),
		$r->{'latency_ms'} // 0);
}

sub run_replay {
	my ($opt, $all_rows) = @_;
	my $run_contract = !$opt->{'old_only'};
	my $run_old = !$opt->{'contract_only'};
	my $surface = $opt->{'surface'} || 'guide';

	my $model = $opt->{'model'};
	my $fallback = '';
	my $role_primary = _trim(eval { subs::setting_grabber({ app => 'mail', setting => 'help_assistant' }) });
	my $role_fallback = _trim(eval { subs::setting_grabber({ app => 'mail', setting => 'help_assistant_fallback' }) });
	unless (length $model) {
		if ($surface eq 'voice') {
			# The spoken turn tries an explicit voice_assistant first, with the role's
			# primary as its own fallback; otherwise it uses the role's primary with
			# the role fallback, the same pair the typed Guide uses. Replay that pair.
			my $voice_fast = _trim(eval { subs::setting_grabber({ app => 'mail', setting => 'voice_assistant' }) });
			if (length $voice_fast) {
				$model = $voice_fast;
				$fallback = $role_primary;
			}
			else {
				$model = $role_primary;
				$fallback = $role_fallback;
			}
		}
		else {
			$model = $role_primary;
			$fallback = $role_fallback;
		}
	}
	else {
		$fallback = $role_fallback;
	}
	die "model_bench: no help_assistant model is set (use --model NAME)\n"
		unless length $model;
	my $thinking = eval { subs::ai_role_thinking_effective('help_assistant') } || '';

	my $total = scalar @{$all_rows};
	my $limit = $opt->{'limit'} ? $opt->{'limit'} : $total;
	$limit = $total if $limit > $total;
	my @rows = @{$all_rows}[0 .. $limit - 1];
	@rows = () unless $limit;

	my %summary;
	foreach my $mode (qw(contract old)) {
		next if $mode eq 'contract' && !$run_contract;
		next if $mode eq 'old' && !$run_old;
		$summary{$mode} = {
			n => 0, shape => 0, action => 0, full => 0, terminal => 0, errors => 0,
			n_app => 0, app => 0, n_do => 0, do => 0, n_plan => 0, plan => 0,
			latency_sum => 0, latency_n => 0,
		};
	}

	my @details;
	foreach my $row ( @rows ) {
		my ($contract_system, $old_system, $apps) = build_prompts($row, $surface);
		my $entry = {
			q => _trim($row->{'q'}),
			group => _trim($row->{'group'}),
			expect => $row->{'expect'},
			apps => $apps,
		};
		if ($run_contract) {
			my $res = ask_model($contract_system, $entry->{'q'}, $model, $fallback, $thinking);
			my $score = score_result($row->{'expect'}, $res, 'contract');
			$entry->{'contract'} = $score;
			_add_score($summary{'contract'}, $score);
		}
		if ($run_old) {
			my $res = ask_model($old_system, $entry->{'q'}, $model, $fallback, $thinking);
			my $score = score_result($row->{'expect'}, $res, 'old');
			$entry->{'old'} = $score;
			_add_score($summary{'old'}, $score);
		}
		push @details, $entry;
	}

	foreach my $mode ( keys %summary ) {
		my $s = $summary{$mode};
		$s->{'mean_ms'} = $s->{'latency_n'} ? int($s->{'latency_sum'} / $s->{'latency_n'}) : 0;
		delete $s->{'latency_sum'};
		delete $s->{'latency_n'};
	}

	my %out = (
		ok => 1,
		mode => 'model-replay',
		fixture => $opt->{'fixture'},
		root => $opt->{'root'},
		surface => $surface,
		model => $model,
		fallback => $fallback,
		thinking => ($thinking ? 1 : 0),
		rows_total => $total,
		rows_run => scalar @rows,
		limit => $opt->{'limit'},
		summary => \%summary,
		rows => \@details,
	);

	if ($opt->{'json'}) {
		print JSON::PP->new->canonical->utf8->encode(\%out), "\n";
	} else {
		print "Guide model replay\n";
		print "Surface: $surface\n";
		print "Fixture: $opt->{'fixture'}\n";
		print "Model: $model" . (length $fallback ? " (fallback $fallback)" : '') . "\n";
		printf "Rows: %d of %d%s\n", scalar(@rows), $total,
			($opt->{'limit'} && $limit < $total ? " (--limit $opt->{'limit'})" : '');
		foreach my $mode (qw(contract old)) {
			next unless $summary{$mode};
			my $s = $summary{$mode};
			printf "%-8s shape %d/%d  action %d/%d  full %d/%d  terminal %d/%d  errors %d  mean %dms\n",
				$mode, $s->{'shape'}, $s->{'n'},
				$s->{'action'}, $s->{'n'},
				$s->{'full'}, $s->{'n'},
				$s->{'terminal'}, $s->{'n'},
				$s->{'errors'}, $s->{'mean_ms'};
			printf "         app %d/%d  do %d/%d  plan %d/%d\n",
				$s->{'app'}, $s->{'n_app'},
				$s->{'do'}, $s->{'n_do'},
				$s->{'plan'}, $s->{'n_plan'};
		}
		print "\n";
		foreach my $entry ( @details ) {
			printf "[%s] %s\n", $entry->{'group'}, $entry->{'q'};
			foreach my $mode (qw(contract old)) {
				next unless $entry->{$mode};
				print '  ', _mode_line($mode, $entry->{$mode}), "\n";
			}
		}
		my @miss = grep {
			my $entry = $_;
			grep { $entry->{$_} && !$entry->{$_}{'full_match'} } qw(contract old)
		} @details;
		if (@miss) {
			print "\nMisses:\n";
			foreach my $entry ( @miss ) {
				printf "  [%s] %s\n", $entry->{'group'}, $entry->{'q'};
				foreach my $mode (qw(contract old)) {
					next unless $entry->{$mode};
					next if $entry->{$mode}{'full_match'};
					print '    ', _mode_line($mode, $entry->{$mode}), "\n";
				}
			}
		}
		print "\ndone - nothing written except the optional report.\n";
	}

	if (length $opt->{'report'}) {
		my $path = $opt->{'report'};
		if ($path eq 'AUTO') {
			$path = '/tmp/guide-model-replay-' . time() . '-' . $$ . '.json';
		}
		open(my $fh, '>', $path)
			or die "model_bench: cannot write $path: $!\n";
		print $fh JSON::PP->new->canonical->utf8->encode(\%out);
		close $fh;
		print "report: $path\n" unless $opt->{'json'};
	}

	my $errors = 0;
	$errors += ($summary{$_}{'errors'} // 0) for keys %summary;
	return $errors ? 2 : 0;
}

sub _add_score {
	my ($s, $r) = @_;
	$s->{'n'}++;
	$s->{'shape'} += $r->{'shape_match'} ? 1 : 0;
	$s->{'action'} += $r->{'action_match'} ? 1 : 0;
	$s->{'full'} += $r->{'full_match'} ? 1 : 0;
	$s->{'terminal'} += $r->{'terminal'} ? 1 : 0;
	$s->{'errors'}++ if length $r->{'error'};
	$s->{'latency_sum'} += $r->{'latency_ms'} // 0;
	$s->{'latency_n'}++;
	if (exists $r->{'app_match'}) {
		$s->{'n_app'}++;
		$s->{'app'} += $r->{'app_match'};
	}
	if (exists $r->{'do_match'}) {
		$s->{'n_do'}++;
		$s->{'do'} += $r->{'do_match'};
	}
	if (exists $r->{'plan_match'}) {
		$s->{'n_plan'}++;
		$s->{'plan'} += $r->{'plan_match'};
	}
	return;
}

# ---------------------------------------------------------------- self-test --

sub _assert {
	my ($ok, $message) = @_;
	die "self-test failed: $message\n" unless $ok;
	return;
}

sub run_self_test {
	my ($rows, $path) = @_;
	validate_fixture({ rows => $rows }, $rows, $path);

	my ($music) = grep { _trim($_->{'q'}) eq 'Play music at 30% volume in fullscreen' } @{$rows};
	_assert($music, 'the fixture has the Music volume/fullscreen plan row');
	_assert((_trim($music->{'expect'}{'verb'}) eq 'plan'), 'that row expects a plan');
	_assert(ref $music->{'expect'}{'steps'} eq 'ARRAY' && @{ $music->{'expect'}{'steps'} } >= 2,
		'that plan has at least two steps');

	my ($reminder) = grep {
		_trim($_->{'q'}) eq 'add milk to the shopping list and then remind me to buy it tomorrow at nine'
	} @{$rows};
	_assert($reminder, 'the fixture has the shopping-list reminder plan row');
	my $remind_step = ref $reminder->{'expect'}{'steps'} eq 'ARRAY'
		? $reminder->{'expect'}{'steps'}[1] : undef;
	_assert(ref $remind_step eq 'HASH' && _trim($remind_step->{'do'}) eq 'remind',
		'the reminder plan names the remind act');
	_assert((expected_action($remind_step)->{'action'} // '') eq 'remind',
		'the remind expectation compares against the legacy remind action');
	my $remind = eval {
		subs::guide_contract_normalize({
			verb => 'act', do => 'remind',
			text => 'buy it', when => 'tomorrow at nine',
		});
	};
	_assert(ref $remind eq 'HASH' && ($remind->{'action'} // '') eq 'remind',
		'a remind contract object normalizes to the legacy remind action');
	_assert(($remind->{'text'} // '') eq 'buy it' && ($remind->{'when'} // '') eq 'tomorrow at nine',
		'and keeps the text and the person\'s when');
	_assert(action_matches($remind, expected_action($remind_step)),
		'the remind round-trip matches the fixture expectation');

	my ($contract, $old, $apps) = build_prompts($music);
	_assert(index($contract, 'answer, ask, search, read, act, plan, create, update, delete, undo, promote, discard, stop, generate, alias, unalias') >= 0,
		'the contract prompt names the sixteen verbs');
	_assert(index($contract, '{"verb":"act"') >= 0, 'the contract prompt shows the act shape');
	_assert(index($contract, '{"verb":"create"') >= 0, 'the contract prompt shows the create shape');
	_assert(index($contract, '{"verb":"undo"') >= 0, 'the contract prompt shows the undo shape');
	_assert(index($contract, '{"verb":"stop"') >= 0, 'the contract prompt shows the stop shape');
	_assert(index($contract, '{"verb":"generate"') >= 0, 'the contract prompt shows the generate shape');
	_assert(index($contract, '{"verb":"alias"') >= 0, 'the contract prompt shows the alias shape');
	_assert(index($contract, '{"verb":"unalias"') >= 0, 'the contract prompt shows the unalias shape');
	_assert(index($old, '{"action":"say"') >= 0, 'the old prompt shows the legacy say shape');
	my ($voice_contract, $voice_old, $voice_apps) = build_prompts($music, 'voice');
	_assert(index($voice_contract, '{"verb":"act"') >= 0, 'the voice contract prompt shows the act shape');
	_assert(index($voice_old, '{"action":"say"') >= 0, 'the voice old prompt shows the legacy say shape');
	_assert(index($voice_contract, 'This is a spoken conversation') >= 0,
		'the voice contract prompt carries the spoken suffix');
	_assert(index($voice_old, 'This is a spoken conversation') >= 0,
		'the voice old prompt carries the spoken suffix');
	_assert(index($voice_old, '{"verb":"answer"') < 0,
		'the voice old prompt does not carry the contract shape');
	_assert(grep { $_ eq 'music' } @{$apps}, 'the music app is in the shared app list');
	my $contract_block = help::guide_contract_action_lines('music');
	my $old_block = help::app_action_lines('music');
	_assert(length $contract_block && index($contract, $contract_block) >= 0,
		'the contract prompt carries the contract app-action block');
	_assert(length $old_block && index($old, $old_block) >= 0,
		'the old prompt carries the legacy app-action block');
	_assert(index($contract_block, '"transport" (act)') >= 0,
		'the contract block names transport as an act');
	_assert(index($old_block, '"transport" (write)') >= 0,
		'the old block names transport as a write');

	my $parsed = eval { subs::json_from_model($SAMPLE_PLAN_JSON) };
	_assert(ref $parsed eq 'HASH', 'the sample plan JSON parses');
	_assert((_trim($parsed->{'verb'}) eq 'plan'), 'the sample names the plan verb');
	my $normalized = eval { subs::guide_contract_normalize($parsed) };
	_assert(ref $normalized eq 'HASH' && ($normalized->{'action'} // '') eq 'program',
		'the sample plan normalizes to a program');
	_assert(ref $normalized->{'steps'} eq 'ARRAY' && @{ $normalized->{'steps'} } == 3,
		'the sample plan keeps all three steps');
	_assert(($normalized->{'steps'}[0]{'app'} // '') eq 'music'
		&& ($normalized->{'steps'}[0]{'do'} // '') eq 'transport',
		'the first step is music/transport');
	_assert(($normalized->{'steps'}[1]{'params'}{'value'} // '') eq '0.3',
		'the volume step keeps 0.3');
	_assert(($normalized->{'steps'}[2]{'do'} // '') eq 'fullscreen',
		'the third step is fullscreen');
	_assert(action_matches($normalized, expected_action($music->{'expect'})),
		'the sample plan matches the Music fixture expectation');

	my $legacy = { action => 'say', text => 'ok' };
	my $same = subs::guide_contract_normalize($legacy);
	_assert(ref $same eq 'HASH' && ($same->{'action'} // '') eq 'say',
		'a legacy action passes through the normalizer');

	my ($alias_row) = grep { _trim($_->{'expect'}{'verb'}) eq 'alias' } @{$rows};
	_assert($alias_row, 'the fixture has an alias row');
	_assert((expected_action($alias_row->{'expect'})->{'action'} // '') eq 'alias',
		'the alias expectation compares against the legacy alias action');
	_assert((expected_action({ verb => 'unalias', alias => 'zzz' })->{'action'} // '') eq 'unalias',
		'the unalias expectation compares against the legacy unalias action');

	# The six record verbs, the two house verbs and the two teaching verbs: each
	# normalizes to the same legacy action and keeps only its own fields.
	my @record_cases = (
		[ { verb => 'create', app => 'meditate', title => 'evening sit', when => 'in 3 hours', type => 'start', duration => '20 minutes' },
			{ action => 'create', app => 'meditate', when => 'in 3 hours', type => 'start', duration => '20 minutes' } ],
		[ { verb => 'update', app => 'email test', delay => '5 minutes' },
			{ action => 'update', app => 'email test', delay => '5 minutes' } ],
		[ { verb => 'delete', app => 'email test', which => 'upcoming' },
			{ action => 'delete', app => 'email test', which => 'upcoming' } ],
		[ { verb => 'undo' }, { action => 'undo' } ],
		[ { verb => 'promote' }, { action => 'promote' } ],
		[ { verb => 'discard' }, { action => 'discard' } ],
		[ { verb => 'stop', app => 'email test', when => 'in 10 minutes', title => 'email test' },
			{ action => 'stop', app => 'email test', when => 'in 10 minutes', title => 'email test' } ],
		[ { verb => 'generate', kind => 'image', prompt => 'a red barn at dawn', app => 'kitchen renovation' },
			{ action => 'generate', kind => 'image', prompt => 'a red barn at dawn', app => 'kitchen renovation' } ],
		[ { verb => 'alias', alias => 'Zzz', target => 'sleep' },
			{ action => 'alias', alias => 'Zzz', target => 'sleep' } ],
		[ { verb => 'unalias', alias => 'zzz' },
			{ action => 'unalias', alias => 'zzz' } ],
	);
	foreach my $case ( @record_cases ) {
		my $got = eval { subs::guide_contract_normalize($case->[0]) };
		_assert(ref $got eq 'HASH', "the $case->[0]{'verb'} shape did not normalize");
		_assert(($got->{'action'} // '') eq $case->[1]{'action'},
			"the $case->[0]{'verb'} shape did not normalize to $case->[1]{'action'}");
		foreach my $k ( keys %{ $case->[1] } ) {
			next if $k eq 'action';
			_assert((defined $got->{$k} ? "$got->{$k}" : '') eq "$case->[1]{$k}",
				"the $case->[0]{'verb'} shape lost $k");
		}
	}
	my $from_params = subs::guide_contract_normalize({
		verb => 'update', params => { app => 'email test', delay => '5 minutes' },
	});
	_assert(ref $from_params eq 'HASH' && ($from_params->{'action'} // '') eq 'update'
		&& ($from_params->{'app'} // '') eq 'email test'
		&& ($from_params->{'delay'} // '') eq '5 minutes',
		'a record verb reads its fields from params');
	my $missing = subs::guide_contract_normalize({ verb => 'create', title => 'evening sit' });
	_assert(ref $missing eq 'HASH' && ($missing->{'action'} // '') eq 'ask'
		&& ($missing->{'text'} // '') eq 'Which appointment?',
		'a record verb with no app asks which appointment');

	my $stop_missing = subs::guide_contract_normalize({ verb => 'stop' });
	_assert(ref $stop_missing eq 'HASH' && ($stop_missing->{'action'} // '') eq 'ask'
		&& ($stop_missing->{'text'} // '') eq 'Which app?',
		'stop with no app asks which app');
	my $stop_params = subs::guide_contract_normalize({
		verb => 'stop', params => { app => 'email test', when => 'in 10 minutes' },
	});
	_assert(ref $stop_params eq 'HASH' && ($stop_params->{'action'} // '') eq 'stop'
		&& ($stop_params->{'app'} // '') eq 'email test'
		&& ($stop_params->{'when'} // '') eq 'in 10 minutes',
		'a stop reads its fields from params');

	my $generate_no_kind = subs::guide_contract_normalize({ verb => 'generate', prompt => 'a red barn' });
	_assert(ref $generate_no_kind eq 'HASH' && ($generate_no_kind->{'action'} // '') eq 'ask'
		&& ($generate_no_kind->{'text'} // '') =~ /image, a sound or a video/,
		'generate with no kind asks for one');
	my $generate_no_prompt = subs::guide_contract_normalize({ verb => 'generate', kind => 'image' });
	_assert(ref $generate_no_prompt eq 'HASH' && ($generate_no_prompt->{'action'} // '') eq 'ask'
		&& ($generate_no_prompt->{'text'} // '') eq 'What should I make?',
		'generate with no prompt asks what to make');
	my $generate_params = subs::guide_contract_normalize({
		verb => 'generate', params => { kind => 'Audio', prompt => 'rain on a tin roof' },
	});
	_assert(ref $generate_params eq 'HASH' && ($generate_params->{'action'} // '') eq 'generate'
		&& ($generate_params->{'kind'} // '') eq 'audio'
		&& ($generate_params->{'prompt'} // '') eq 'rain on a tin roof'
		&& !exists $generate_params->{'app'},
		'generate reads params, lower-cases kind and leaves app optional');

	my $alias_no_word = subs::guide_contract_normalize({ verb => 'alias', target => 'sleep' });
	_assert(ref $alias_no_word eq 'HASH' && ($alias_no_word->{'action'} // '') eq 'ask'
		&& ($alias_no_word->{'text'} // '') eq 'What should I call it?',
		'alias with no word asks which word');
	my $alias_no_target = subs::guide_contract_normalize({ verb => 'alias', alias => 'zzz' });
	_assert(ref $alias_no_target eq 'HASH' && ($alias_no_target->{'action'} // '') eq 'ask'
		&& ($alias_no_target->{'text'} // '') eq 'What does "zzz" mean?',
		'alias with no target asks what the word means, never invents it');
	my $unalias_no_word = subs::guide_contract_normalize({ verb => 'unalias' });
	_assert(ref $unalias_no_word eq 'HASH' && ($unalias_no_word->{'action'} // '') eq 'ask'
		&& ($unalias_no_word->{'text'} // '') eq 'Which word should I forget?',
		'unalias with no word asks which word to forget');

	print "self-test ok\n";
	return 0;
}

# ---------------------------------------------------------------- dispatch --

my $data = read_json($opt{'fixture'});
my $rows = ref $data eq 'HASH' ? $data->{'rows'} : $data;
if ($opt{'self_test'}) {
	load_runtime($opt{'root'}, 0, '');
	validate_fixture($data, $rows, $opt{'fixture'});
	my $code = eval { run_self_test($rows, $opt{'fixture'}) };
	if (!defined $code) {
		print STDERR $@;
		exit 1;
	}
	exit $code;
}

my $db_path = length $opt{'db'} ? $opt{'db'} : "$opt{'root'}/database/jawnos.db";
load_runtime($opt{'root'}, 1, $db_path);
validate_fixture($data, $rows, $opt{'fixture'});
exit run_replay(\%opt, $rows);
