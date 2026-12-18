#!/usr/bin/perl

# Replay and score the Guide's small contract.
#
#   perl qa/guide-replay/bench.pl [--fixture] [--fixture-file FILE]
#   perl qa/guide-replay/bench.pl --ledger [--db PATH] [--days N] [--limit N]
#   perl qa/guide-replay/bench.pl --self-test
#   perl qa/guide-replay/bench.pl ... [--json] [--help]
#
# The contract (lib/JawnOS/Domain/GuideContract.pm) is six core verbs - answer,
# ask, search, read, act, plan - six record verbs - create, update, delete,
# undo, promote, discard - the house verbs stop and generate, and the teaching
# verbs alias and unalias, plus a
# candidate resolver that offers a few apps and actions for one question. This
# harness has two views of it:
#
#   --fixture  the new contract against a synthetic question set. It builds a
#               temporary HASHED semantic index (no embedder, no database),
#               runs subs::guide_contract_candidates with memory => 0, and
#               checks every expected contract object normalizes to the legacy
#               action the executor runs.
#
#   --ledger   the current Guide against its own turn ledger. It reads
#               guide_turn read-only, runs the candidate resolver on each
#               successful turn, and compares the result with the old lexical
#               short path, subs::voice_funnel_scope. action_args is never
#               selected or printed.
#
# Strictly read-only: it never writes the database, settings, the memory index
# or the semantic index. The fixture mode writes only
# /tmp/guide-replay-semantic.json (a hashed index) and, when asked, the
# self-test writes nothing at all. --self-test needs no database and no Ollama.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use Cwd ();
use JSON::PP ();
use Scalar::Util qw(refaddr);

# The fixture ceiling. It was 30, then 32 when the stop and generate rows
# landed; the alias row and room for its sibling take it to 34. model_bench.pl
# declares the same ceiling and both README and the tests name it, so the
# fixture, the harnesses and their checks cannot drift apart.
our $FIXTURE_ROW_CEILING = 34;

# A small result object so the shipped DB readers can use db_query without a
# writable handle. Only the methods those readers use are implemented.
package GuideReplay::Rows;

sub new {
	my ($class, $rows, $cols) = @_;
	return bless { rows => (ref $rows eq 'ARRAY' ? $rows : []),
		cols => (ref $cols eq 'ARRAY' ? $cols : []) }, $class;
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

package main;

my @args = @ARGV;
my %opt = (
	mode => 'fixture',
	fixture => "$FindBin::Bin/fixture.json",
	root => Cwd::abs_path("$FindBin::Bin/../..") || "$FindBin::Bin/../..",
	db => './database/jawnos.db',
	days => 7,
	limit => 0,
	json => 0,
	help => 0,
	memory_index => '',
	semantic_index => '',
	embed => 0,
);
my ($saw_fixture, $saw_ledger, $saw_self) = (0, 0, 0);

while (@args) {
	my $a = shift @args;
	if ($a eq '--fixture') { $opt{'mode'} = 'fixture'; $saw_fixture = 1; next; }
	if ($a eq '--ledger') { $opt{'mode'} = 'ledger'; $saw_ledger = 1; next; }
	if ($a eq '--self-test') { $opt{'mode'} = 'self-test'; $saw_self = 1; next; }
	if ($a eq '--json') { $opt{'json'} = 1; next; }
	if ($a eq '--embed') { $opt{'embed'} = 1; next; }
	if ($a eq '--help' || $a eq '-h') { $opt{'help'} = 1; next; }
	if ($a eq '--fixture-file') {
		my $v = shift @args;
		die "bench: --fixture-file needs a path\n" unless defined $v && length $v;
		$opt{'fixture'} = $v;
		next;
	}
	if ($a eq '--root' || $a eq '--db' || $a eq '--memory-index' || $a eq '--semantic-index') {
		my $v = shift @args;
		die "bench: $a needs a value\n" unless defined $v && length $v;
		my $key = $a;
		$key =~ s/^--//;
		$key =~ s/-/_/g;
		$opt{$key} = $v;
		next;
	}
	if ($a eq '--days' || $a eq '--limit') {
		my $v = shift @args;
		die "bench: $a needs a whole number\n" unless defined $v && $v =~ /^\d+$/;
		$opt{ substr($a, 2) } = int($v);
		next;
	}
	die "bench: unknown option $a (try --help)\n";
}

die "bench: choose one mode: --fixture, --ledger or --self-test\n"
	if ($saw_fixture + $saw_ledger + $saw_self) > 1;
$opt{'days'} = 7 unless $opt{'days'} > 0;
$opt{'limit'} = 0 unless $opt{'limit'} >= 0;

if ($opt{'help'}) {
	print <<'USAGE';
guide-replay bench - replay and score the Guide's contract (read-only)

  perl qa/guide-replay/bench.pl [--fixture] [--fixture-file FILE]
  perl qa/guide-replay/bench.pl --ledger [--db PATH] [--days N] [--limit N]
  perl qa/guide-replay/bench.pl --self-test
  perl qa/guide-replay/bench.pl [--root DIR] [--help]

  --fixture          score the synthetic fixture through the new contract
                     (the default). Builds a hashed index in /tmp; no model,
                     no database.
  --fixture-file F   fixture to read (default qa/guide-replay/fixture.json)
  --ledger           replay the last --days of guide_turn, read-only
  --db PATH          ledger database (default ./database/jawnos.db)
  --days N           ledger window in days (default 7)
  --limit N          score at most N successful ledger turns (default all)
  --memory-index P   memory index to read (default /tmp/guide-replay-memory.db)
  --semantic-index P semantic index to read
                     (default /tmp/guide-replay-semantic.json)
  --embed            allow the embedder for model-backed indexes; off by default
  --root DIR         checkout to load (default this worktree)
  --json             print one JSON object
  --self-test        validate the fixture and the contract with local stubs;
                     no database, no Ollama
  --help             this text

The fixture is the new contract on synthetic questions. The ledger is the
current Guide's own successful turns. action_args is never read or printed.
Nothing is written except /tmp/guide-replay-semantic.json (fixture) and
/tmp/guide-replay-*.json if --json is redirected there.
USAGE
	exit 0;
}

sub _trim {
	my ($text) = @_;
	return '' unless defined $text && !ref $text;
	$text = "$text";
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _norm_q {
	my ($text) = @_;
	my $s = lc(_trim($text));
	$s =~ s/\s+/ /g;
	return $s;
}

sub read_json {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "bench: cannot read $path: $!\n";
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP->new->utf8->decode($raw) };
	die "bench: $path is not valid JSON: $@\n" unless ref $data;
	return $data;
}

# Load only the shipped layer the contract reads. There is no application
# instance, no database connection and no config read here. The database
# accessors are stubbed so a missed branch can never bootstrap or write the
# live database; the ledger mode replaces db_query with its own read-only
# handle.
sub load_runtime {
	my ($root) = @_;
	chdir $root or die "bench: cannot chdir to $root: $!\n";
	unshift @INC, "$root/lib";
	require './perl/gb/03_engines_and_tools.pl';
	require './perl/help.pl';
	require JawnOS::Domain::Loader;
	# Load the modules whose accessors are stubbed below first, so a later lazy
	# load cannot redefine the stub and emit a redefinition warning.
	require JawnOS::Domain::Key;
	require JawnOS::Domain::Name;
	require JawnOS::Domain::Semantic;
	require JawnOS::Domain::Guide;
	require JawnOS::Domain::VoiceFunnel;
	require JawnOS::Domain::Render;
	{
		no warnings 'redefine';
		*subs::database_grabber = sub { return (); };
		*subs::settings_grabber = sub { return {}; };
		*subs::setting_grabber = sub { return undef; };
		*subs::log_writer = sub { return 0; };
		*subs::suds_grabber = sub { return ''; };
		*subs::device_setter = sub { return ''; };
		# A visibility read can ask for the machine identity, and the shipped
		# writer mirrors it beside the database. A benchmark must not write that
		# file, so answer with a fixed synthetic id and make the writer inert.
		*subs::signatorial_designer = sub { return '0000000000000000'; };
		*subs::signatorial_identity_write = sub {
			return defined $_[0] ? $_[0] : '';
		};
	}
	# Visibility reads an unset place rating without the live database. The
	# memory-index benchmark filters the same one line and keeps the rest.
	$SIG{'__WARN__'} = sub {
		my $message = shift;
		return if $message =~ /Use of uninitialized value \$rating in pattern match/;
		print STDERR $message;
	};
	return;
}

sub validate_fixture {
	my ($data, $rows, $path) = @_;
	die "bench: $path must be { rows: [...] }\n"
		unless ref $data eq 'HASH' && ref $rows eq 'ARRAY';
	die "bench: the fixture needs 20-$FIXTURE_ROW_CEILING rows, saw " . scalar(@{$rows}) . "\n"
		unless @{$rows} >= 20 && @{$rows} <= $FIXTURE_ROW_CEILING;
	my %verb = map { $_ => 1 } @{ subs::guide_contract_verbs() };
	my %seen_q;
	my %groups;
	my %verbs;
	foreach my $row ( @{$rows} ) {
		die "bench: a fixture row is not an object\n" unless ref $row eq 'HASH';
		my $q = _trim($row->{'q'});
		die "bench: a fixture row has no question\n" unless length $q;
		die "bench: duplicate fixture question: $q\n" if $seen_q{$q}++;
		my $group = _trim($row->{'group'});
		die "bench: the question '$q' has no group\n" unless length $group;
		my $expect = $row->{'expect'};
		die "bench: the question '$q' has no expect object\n" unless ref $expect eq 'HASH';
		my $v = _trim($expect->{'verb'});
		die "bench: '$q' has verb '$v', not one of the contract verbs\n" unless $verb{$v};
		die "bench: '$q' is an act without app and do\n"
			if $v eq 'act' && (!length(_trim($expect->{'app'})) || !length(_trim($expect->{'do'})));
		# A search finds a thing; a named app action is a read. The normalizer's
		# search branch carries no app or do, so a fixture that named them could
		# never match and would score a correct reply as a miss.
		die "bench: '$q' is a search with an app or do; a named app read action is read\n"
			if $v eq 'search'
				&& (length(_trim($expect->{'app'})) || length(_trim($expect->{'do'})));
		die "bench: '$q' is a $v without an app\n"
			if ($v eq 'create' || $v eq 'update' || $v eq 'delete' || $v eq 'stop')
				&& !length(_trim($expect->{'app'}));
		die "bench: '$q' is a generate without a kind and a prompt\n"
			if $v eq 'generate'
				&& (!length(_trim($expect->{'kind'})) || !length(_trim($expect->{'prompt'})));
			# Teaching a word carries the word and, for alias, the thing it names.
			# The controller's alias branch keys on both fields.
			die "bench: '$q' is an alias without an alias and a target\n"
				if $v eq 'alias'
					&& (!length(_trim($expect->{'alias'})) || !length(_trim($expect->{'target'})));
			die "bench: '$q' is an unalias without an alias\n"
				if $v eq 'unalias' && !length(_trim($expect->{'alias'}));
		die "bench: '$q' is a plan without steps\n"
			if $v eq 'plan' && (ref $expect->{'steps'} ne 'ARRAY' || !@{ $expect->{'steps'} });
		if ($v eq 'plan') {
			my $steps = $expect->{'steps'};
			die "bench: '$q' needs a plan with at least two steps\n" unless @{$steps} >= 2;
			foreach my $step ( @{$steps} ) {
				die "bench: '$q' has a plan step without a verb\n"
					unless ref $step eq 'HASH' && $verb{ _trim($step->{'verb'}) };
			}
		}
		$groups{$group}++;
		$verbs{$v}++;
	}
	foreach my $need (qw(direct paraphrase memory analytical)) {
		die "bench: the fixture needs a $need group\n" unless $groups{$need};
	}
	die "bench: the fixture needs one plan row\n" unless $verbs{'plan'};
	return { groups => \%groups, verbs => \%verbs };
}

# The contract object and the legacy action guide_contract_normalize must
# produce for one fixture row. `read` follows the same precedence as the
# shipped normalizer: a table/metric read, then a record kind, then an app
# action, then a find.
sub contract_for_expect {
	my ($row) = @_;
	my $e = $row->{'expect'};
	my $q = $row->{'q'};
	my $verb = $e->{'verb'};
	my $app = _trim($e->{'app'});
	my $do = _trim($e->{'do'});
	my $kind = _trim($e->{'kind'});
	my $table = _trim($e->{'table'});

	if ($verb eq 'answer') {
		return ({ verb => 'answer', text => $q }, { action => 'say', text => $q });
	}
	if ($verb eq 'ask') {
		return ({ verb => 'ask', text => $q }, { action => 'ask', text => $q });
	}
	if ($verb eq 'search') {
		return ({
			verb => 'search', query => $q,
			(length $app ? (app => $app) : ()),
			(length $do ? (do => $do) : ()),
		}, { action => 'find', query => $q });
	}
	if ($verb eq 'act') {
		if (lc($do) eq 'remind') {
			# A reminder is the general act shape with no app; it normalizes to
			# the purpose-built legacy remind action.
			return ({
				verb => 'act', do => 'remind',
				text => (length(_trim($e->{'text'})) ? $e->{'text'} : $q),
				(length(_trim($e->{'when'})) ? (when => $e->{'when'}) : ()),
				(length $app ? (app => $app) : ()),
			}, { action => 'remind' });
		}
		return ({
			verb => 'act', app => $app, do => $do, params => {},
		}, { action => 'app', app => $app, do => lc($do) });
	}
	if ($verb eq 'create' || $verb eq 'update' || $verb eq 'delete') {
		my %contract = (verb => $verb, app => $app);
		foreach my $k (qw(title when type duration delay notes which)) {
			$contract{$k} = _trim($e->{$k}) if length(_trim($e->{$k}));
		}
		return (\%contract, { action => $verb, app => $app });
	}
	if ($verb eq 'undo' || $verb eq 'promote' || $verb eq 'discard') {
		return ({ verb => $verb }, { action => $verb });
	}
	if ($verb eq 'stop') {
		my %contract = (verb => 'stop');
		foreach my $k (qw(app when title)) {
			$contract{$k} = _trim($e->{$k}) if length(_trim($e->{$k}));
		}
		my %want = (action => 'stop');
		$want{'app'} = $app if length $app;
		return (\%contract, \%want);
	}
	if ($verb eq 'generate') {
		my %contract = (verb => 'generate');
		foreach my $k (qw(kind prompt app)) {
			$contract{$k} = _trim($e->{$k}) if length(_trim($e->{$k}));
		}
		my %want = (action => 'generate', kind => lc(_trim($e->{'kind'})));
		$want{'app'} = $app if length $app;
		return (\%contract, \%want);
	}
	if ($verb eq 'alias') {
		# The word and its target keep the person's spelling; the controller's
		# alias branch keys on the legacy action name and these two fields.
		return (
			{ verb => 'alias', alias => _trim($e->{'alias'}), target => _trim($e->{'target'}) },
			{ action => 'alias', alias => _trim($e->{'alias'}), target => _trim($e->{'target'}) },
		);
	}
	if ($verb eq 'unalias') {
		return (
			{ verb => 'unalias', alias => _trim($e->{'alias'}) },
			{ action => 'unalias', alias => _trim($e->{'alias'}) },
		);
	}
	if ($verb eq 'plan') {
		my (@contract_steps, @want_steps);
		foreach my $step ( @{ $e->{'steps'} } ) {
			my ($c, $w) = contract_for_expect({ q => $q, expect => $step });
			push @contract_steps, $c;
			push @want_steps, $w;
		}
		return ({
			verb => 'plan', steps => \@contract_steps,
		}, {
			action => 'program', steps => \@want_steps,
			step_count => scalar @want_steps,
		});
	}
	if ($verb eq 'read') {
		if (length $table || length(_trim($e->{'metric'}))) {
			my %contract = (verb => 'read');
			$contract{'table'} = $table if length $table;
			$contract{'metric'} = _trim($e->{'metric'}) if length(_trim($e->{'metric'}));
			my %want = (action => 'data');
			$want{'table'} = $table if length $table;
			$want{'metric'} = _trim($e->{'metric'}) if length(_trim($e->{'metric'}));
			return (\%contract, \%want);
		}
		if (length $kind) {
			return ({ verb => 'read', kind => $kind }, { action => 'records', kind => $kind });
		}
		if (length $app && length $do) {
			return ({
				verb => 'read', app => $app, do => $do, params => {},
			}, { action => 'app', app => $app, do => lc($do) });
		}
		return ({ verb => 'read', query => $q }, { action => 'find', query => $q });
	}
	die "bench: cannot build a contract for verb '$verb'\n";
}

sub legacy_matches {
	my ($got, $want) = @_;
	return 0 unless ref $got eq 'HASH' && ref $want eq 'HASH';
	foreach my $key (qw(action app do kind table metric alias target)) {
		next unless exists $want->{$key};
		return 0 unless ((defined $got->{$key} ? $got->{$key} : '') eq (defined $want->{$key} ? $want->{$key} : ''));
	}
	my $action = $want->{'action'} // '';
	if ($action eq 'find') {
		return 0 unless (($got->{'query'} // '') eq ($want->{'query'} // ''));
	}
	if ($action eq 'say' || $action eq 'ask') {
		return 0 unless (($got->{'text'} // '') eq ($want->{'text'} // ''));
	}
	if ($action eq 'program') {
		return 0 unless ref $got->{'steps'} eq 'ARRAY'
			&& @{ $got->{'steps'} } == ($want->{'step_count'} // 0);
		for my $i ( 0 .. $#{ $want->{'steps'} } ) {
			return 0 unless legacy_matches($got->{'steps'}[$i], $want->{'steps'}[$i]);
		}
	}
	return 1;
}

sub run_normalize {
	my ($rows) = @_;
	my @fail;
	my $pass = 0;
	foreach my $row ( @{$rows} ) {
		my ($contract, $want) = contract_for_expect($row);
		my $got = eval { subs::guide_contract_normalize($contract) };
		if (ref $got ne 'HASH' || !legacy_matches($got, $want)) {
			push @fail, {
				q => $row->{'q'}, verb => $row->{'expect'}{'verb'},
				want => $want, got => $got,
			};
			next;
		}
		$pass++;
	}
	return ($pass, \@fail);
}

# A contract object with a verb is normalized; a legacy object passes through
# by identity. This is the seam the executor relies on.
sub contract_self_checks {
	my @errors;
	my $verbs = subs::guide_contract_verbs();
	push @errors, 'guide_contract_verbs did not return the six core, six record, two house and two teaching verbs'
		unless ref $verbs eq 'ARRAY'
			&& join(',', @{$verbs}) eq 'answer,ask,search,read,act,plan,create,update,delete,undo,promote,discard,stop,generate,alias,unalias';

	my $alias = subs::guide_contract_normalize({ verb => 'alias', alias => 'Zzz', target => 'sleep' });
	push @errors, 'alias did not normalize to the alias action with its word and target'
		unless ref $alias eq 'HASH'
			&& ($alias->{'action'} // '') eq 'alias'
			&& ($alias->{'alias'} // '') eq 'Zzz'
			&& ($alias->{'target'} // '') eq 'sleep';
	my $unalias = subs::guide_contract_normalize({ verb => 'unalias', alias => 'zzz' });
	push @errors, 'unalias did not normalize to the unalias action with its word'
		unless ref $unalias eq 'HASH'
			&& ($unalias->{'action'} // '') eq 'unalias'
			&& ($unalias->{'alias'} // '') eq 'zzz';
	my $alias_no_word = subs::guide_contract_normalize({ verb => 'alias', target => 'sleep' });
	push @errors, 'alias with no word did not ask which word'
		unless ref $alias_no_word eq 'HASH'
			&& ($alias_no_word->{'action'} // '') eq 'ask'
			&& ($alias_no_word->{'text'} // '') eq 'What should I call it?';

	my $legacy = { action => 'say', text => 'hello' };
	my $same = subs::guide_contract_normalize($legacy);
	push @errors, 'a legacy action did not pass through by identity'
		unless ref $same eq 'HASH' && refaddr($same) == refaddr($legacy);

	my $upper = subs::guide_contract_normalize({ verb => 'act', app => 'market', do => 'ADD_ITEM' });
	push @errors, 'act did not lower-case its do'
		unless ref $upper eq 'HASH' && ($upper->{'do'} // '') eq 'add_item'
			&& ($upper->{'action'} // '') eq 'app';

	my $test_setting;
	{
		no warnings 'redefine';
		local *subs::setting_grabber = sub { return $test_setting };
		$test_setting = undef;
		push @errors, 'the typed Guide is not on by default'
			unless subs::guide_contract_enabled('guide') == 1;
		push @errors, 'the window associate is not on by default'
			unless subs::guide_contract_enabled('associate') == 1;
		push @errors, 'the voice surface is not off by default'
			unless subs::guide_contract_enabled('voice') == 0;
		$test_setting = 'off';
		push @errors, "__president/guide_contract = off did not disable the Guide"
			unless subs::guide_contract_enabled('guide') == 0;
		$test_setting = 'on';
		push @errors, "__president/guide_contract = on did not enable the voice surface"
			unless subs::guide_contract_enabled('voice') == 1;
	}

	my $apps = subs::guide_contract_candidate_apps([
		{ kind => 'action', app => 'market', do => 'add_item' },
		{ kind => 'lexical', app => 'market', do => '' },
		{ kind => 'record', app => 'notes', uuid => 'fixture-note' },
		{ kind => 'action', app => 'clock', do => 'alarm' },
	], 3);
	push @errors, 'candidate apps did not dedupe, skip records and keep order'
		unless ref $apps eq 'ARRAY' && join(',', @{$apps}) eq 'market,clock';

	return @errors;
}

sub build_offline_index {
	my ($path) = @_;
	my $docs = eval { subs::semantic_documents() };
	my $error = $@ || '';
	unless (ref $docs eq 'ARRAY' && @{$docs}) {
		$error = 'semantic_documents returned no documents' unless length $error;
		return { ok => 0, docs => 0, error => _trim($error) };
	}
	my $built = eval {
		subs::semantic_build({ documents => $docs, backend => 'hashed', path => $path });
	};
	$error = $@ if $@;
	unless (ref $built eq 'HASH' && $built->{'ok'}) {
		$error = (ref $built eq 'HASH' ? ($built->{'error'} // '') : '') || 'semantic_build failed';
		return { ok => 0, docs => scalar @{$docs}, error => _trim($error) };
	}
	return {
		ok => 1,
		docs => 0 + ($built->{'count'} // scalar @{$docs}),
		dim => 0 + ($built->{'dim'} // 0),
		path => $path,
		backend => ($built->{'backend'} // 'hashed'),
	};
}

sub _pct {
	my ($part, $n) = @_;
	return 0 unless $n;
	return int($part / $n * 100 + 0.5);
}

sub run_fixture {
	my ($rows, $fixture_path) = @_;
	my $index_path = '/tmp/guide-replay-semantic.json';
	$ENV{'JAWNOS_SEMANTIC_INDEX'} = $index_path;
	$ENV{'JAWNOS_MEMORY_INDEX'} = '/tmp/guide-replay-memory.db';

	my @details;
	my %group;
	my %top_kind;
	my $tot = {
		n => 0, coverage => 0, n_app => 0, app_top1 => 0, app_hit => 0,
		n_do => 0, do_top1 => 0, do_hit => 0, n_memory => 0,
		record_turns => 0, record_hits => 0, errors => 0,
		confidence_sum => 0, confidence_n => 0,
	};

	my $index;
	{
		no warnings 'redefine';
		# The fixture is offline by construction: the hashed index never calls
		# the embedder, and the learned router is the only DB-backed candidate.
		local *subs::_semantic_embed = sub {
			return { ok => 0, error => 'offline fixture: embeddings disabled' };
		};
		local *subs::guide_turn_action_fast = sub { return undef };
		$index = build_offline_index($index_path);

		foreach my $row ( @{$rows} ) {
			my $q = $row->{'q'};
			my $e = $row->{'expect'};
			my $gkey = $row->{'group'};
			my $res = eval { subs::guide_contract_candidates($q, { memory => 0 }) };
			my $error = $@ || '';
			my @cand = ref $res eq 'HASH' && ref $res->{'candidates'} eq 'ARRAY'
				? @{ $res->{'candidates'} } : ();
			my $top = $cand[0] || {};
			my $top_app = defined $top->{'app'} ? "$top->{'app'}" : '';
			my $top_do = defined $top->{'do'} ? "$top->{'do'}" : '';
			my $top_kind = defined $top->{'kind'} ? "$top->{'kind'}" : '';
			my $conf = ref $res eq 'HASH' ? 0 + ($res->{'confidence'} // 0) : 0;

			my ($app_top1, $app_hit, $do_top1, $do_hit) = (0, 0, 0, 0);
			my $expect_app = _trim($e->{'app'});
			my $expect_do = _trim($e->{'do'});
			if (length $expect_app) {
				$app_top1 = ($top_app eq $expect_app) ? 1 : 0;
				$app_hit = (scalar grep { (defined $_->{'app'} ? "$_->{'app'}" : '') eq $expect_app } @cand) ? 1 : 0;
			}
			if (length $expect_do) {
				$do_top1 = ($top_do eq $expect_do) ? 1 : 0;
				$do_hit = (scalar grep { (defined $_->{'do'} ? "$_->{'do'}" : '') eq $expect_do } @cand) ? 1 : 0;
			}
			my $record_hit = scalar grep { (defined $_->{'kind'} ? "$_->{'kind'}" : '') eq 'record' } @cand;

			$tot->{'n'}++;
			$tot->{'coverage'}++ if @cand;
			$tot->{'errors'}++ if length $error;
			$top_kind{$top_kind}++ if length $top_kind;
			$tot->{'confidence_sum'} += $conf;
			$tot->{'confidence_n'}++ if @cand;
			if (length $expect_app) {
				$tot->{'n_app'}++;
				$tot->{'app_top1'} += $app_top1;
				$tot->{'app_hit'} += $app_hit;
			}
			if (length $expect_do) {
				$tot->{'n_do'}++;
				$tot->{'do_top1'} += $do_top1;
				$tot->{'do_hit'} += $do_hit;
			}
			if ($gkey eq 'memory') {
				$tot->{'n_memory'}++;
				$tot->{'record_turns'}++ if $record_hit;
				$tot->{'record_hits'} += $record_hit;
			}

			$group{$gkey} ||= {
				n => 0, coverage => 0, n_app => 0, app_hit => 0,
				n_do => 0, do_hit => 0, n_memory => 0, record_turns => 0,
			};
			my $g = $group{$gkey};
			$g->{'n'}++;
			$g->{'coverage'}++ if @cand;
			if (length $expect_app) { $g->{'n_app'}++; $g->{'app_hit'} += $app_hit }
			if (length $expect_do) { $g->{'n_do'}++; $g->{'do_hit'} += $do_hit }
			if ($gkey eq 'memory') {
				$g->{'n_memory'}++;
				$g->{'record_turns'}++ if $record_hit;
			}

			push @details, {
				q => $q, group => $gkey, verb => $e->{'verb'}, expect => $e,
				coverage => (@cand ? 1 : 0),
				top => {
					kind => $top_kind, app => $top_app, do => $top_do,
					score => 0 + ($top->{'score'} // 0),
					why => ($top->{'why'} // ''),
				},
				candidates => [ map {
					{
						kind => (defined $_->{'kind'} ? "$_->{'kind'}" : ''),
						app => (defined $_->{'app'} ? "$_->{'app'}" : ''),
						do => (defined $_->{'do'} ? "$_->{'do'}" : ''),
						score => 0 + ($_->{'score'} // 0),
						why => ($_->{'why'} // ''),
					}
				} @cand ],
				app_top1 => $app_top1, app_hit => $app_hit,
				do_top1 => $do_top1, do_hit => $do_hit,
				record_hit => $record_hit, confidence => $conf,
				error => _trim($error),
			};
		}
	}

	my ($norm_pass, $norm_fail) = run_normalize($rows);
	my $confidence = $tot->{'confidence_n'}
		? sprintf('%.3f', $tot->{'confidence_sum'} / $tot->{'confidence_n'}) : 0;

	my %summary = (
		ok => 1, mode => 'fixture', fixture => $fixture_path,
		index => $index,
		normalize => {
			pass => $norm_pass, fail => scalar @{$norm_fail},
			total => scalar @{$rows}, failures => $norm_fail,
		},
		totals => {
			%{$tot},
			coverage_pct => _pct($tot->{'coverage'}, $tot->{'n'}),
			app_top1_pct => _pct($tot->{'app_top1'}, $tot->{'n_app'}),
			app_hit_pct => _pct($tot->{'app_hit'}, $tot->{'n_app'}),
			do_top1_pct => _pct($tot->{'do_top1'}, $tot->{'n_do'}),
			do_hit_pct => _pct($tot->{'do_hit'}, $tot->{'n_do'}),
			confidence => 0 + $confidence,
		},
		groups => \%group,
		top_kinds => \%top_kind,
		rows => \@details,
	);
	delete $summary{'totals'}{'confidence_sum'};
	delete $summary{'totals'}{'confidence_n'};

	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode(\%summary), "\n";
		return 0;
	}

	print "Guide contract fixture replay\n";
	print "Fixture: $fixture_path\n";
	printf "Offline index: %s\n", $index->{'ok'}
		? "built ($index->{'docs'} docs, dim $index->{'dim'}) at $index->{'path'}"
		: "skipped (" . ($index->{'error'} // 'no documents') . ")";
	printf "Normalize: %d/%d pass%s\n", $norm_pass, scalar(@{$rows}),
		(@{$norm_fail} ? ' (' . scalar(@{$norm_fail}) . ' fail)' : '');
	print "\n";
	printf "Candidates (memory=0): coverage %d/%d  app top1 %d/%d  app hit %d/%d  do top1 %d/%d  do hit %d/%d\n",
		$tot->{'coverage'}, $tot->{'n'},
		$tot->{'app_top1'}, $tot->{'n_app'},
		$tot->{'app_hit'}, $tot->{'n_app'},
		$tot->{'do_top1'}, $tot->{'n_do'},
		$tot->{'do_hit'}, $tot->{'n_do'};
	printf "Record candidates: %d on %d memory-group turns (memory=0, so this is expected to be 0)\n",
		$tot->{'record_hits'}, $tot->{'n_memory'};
	printf "Mean confidence: %s\n", $confidence;

	print "\nBy group:\n";
	foreach my $gkey ( sort keys %group ) {
		my $g = $group{$gkey};
		printf "  %-12s n=%-2d coverage=%-2d app=%-2d/%-2d do=%-2d/%-2d\n",
			$gkey, $g->{'n'}, $g->{'coverage'},
			$g->{'app_hit'}, $g->{'n_app'},
			$g->{'do_hit'}, $g->{'n_do'};
	}

	my @kinds = map { $_ . '=' . $top_kind{$_} } sort keys %top_kind;
	print "\nTop candidate kind: ", (@kinds ? join(' ', @kinds) : '(none)'), "\n";

	my @misses = grep {
		(length(_trim($_->{'expect'}{'app'})) && !$_->{'app_hit'})
			|| (length(_trim($_->{'expect'}{'do'})) && !$_->{'do_hit'})
			|| length $_->{'error'}
	} @details;
	if (@misses) {
		print "\nMisses:\n";
		my $shown = 0;
		foreach my $row ( @misses ) {
			last if $shown++ >= 12;
			my $expect = $row->{'expect'};
			my @want;
			push @want, 'app=' . _trim($expect->{'app'}) if length(_trim($expect->{'app'}));
			push @want, 'do=' . _trim($expect->{'do'}) if length(_trim($expect->{'do'}));
			printf "  [%s] %s\n", $row->{'group'}, $row->{'q'};
			printf "    want %s; top %s/%s (%s)%s\n",
				(@want ? join(' ', @want) : $row->{'verb'}),
				($row->{'top'}{'app'} // ''), ($row->{'top'}{'do'} // ''),
				($row->{'top'}{'kind'} // 'none'),
				(length $row->{'error'} ? ' error: ' . $row->{'error'} : '');
		}
		printf "  ... %d more\n", scalar(@misses) - 12 if @misses > 12;
	}
	print "\ndone - nothing written except the /tmp/hashed index.\n";
	return 0;
}

# ---------------------------------------------------------------- ledger ----

my $MAIN_DBH;

sub _db_query {
	my ($sql, @params) = @_;
	return undef unless $MAIN_DBH;
	my $sth = eval { $MAIN_DBH->prepare($sql) };
	return undef unless $sth;
	return undef unless eval { $sth->execute(@params); 1 };
	my $rows = $sth->fetchall_arrayref({});
	my $cols = $sth->{'NAME'} || [];
	$sth->finish;
	return GuideReplay::Rows->new($rows || [], $cols);
}

sub open_readonly {
	my ($path) = @_;
	require DBI;
	my $dbh = eval {
		DBI->connect("dbi:SQLite:uri=file:$path?mode=ro", '', '',
			{ RaiseError => 1, PrintError => 0 });
	};
	return $dbh if $dbh;
	$dbh = eval {
		DBI->connect("dbi:SQLite:dbname=$path", '', '',
			{ RaiseError => 1, PrintError => 0, ReadOnly => 1 });
	};
	if ($dbh) {
		eval { $dbh->do('PRAGMA query_only=ON') };
	}
	return $dbh;
}

sub _is_success {
	my ($row) = @_;
	my $ok = defined $row->{'action_ok'} ? "$row->{'action_ok'}" : '';
	return 1 if $ok eq 'ok' || $ok eq '1';
	my $outcome = lc(defined $row->{'outcome'} ? "$row->{'outcome'}" : '');
	return 1 if $outcome eq 'verified' || $outcome eq 'confirmed';
	return 1 if (defined $row->{'verdict'} ? "$row->{'verdict'}" : '') eq '1';
	return 0;
}

sub _is_failed {
	my ($row) = @_;
	my $ok = defined $row->{'action_ok'} ? "$row->{'action_ok'}" : '';
	return 1 if $ok eq '0';
	my $outcome = lc(defined $row->{'outcome'} ? "$row->{'outcome'}" : '');
	return 1 if $outcome eq 'failed' || $outcome eq 'unverified';
	return 0;
}

sub _ledger_loop {
	my ($rows, $tot, $lex, $rescue, $limit) = @_;
	my $scored = 0;
	foreach my $row ( @{$rows} ) {
		last if $limit && $scored >= $limit;
		$tot->{'turns'}++;
		next unless _is_success($row);
		$tot->{'success'}++;
		$scored++;
		my $q = _trim($row->{'question'});
		unless (length $q) {
			$tot->{'skipped_question'}++;
			next;
		}
		my $app = defined $row->{'action_app'} ? "$row->{'action_app'}" : '';

		my $res = eval { subs::guide_contract_candidates($q, { memory => 1 }) };
		my $error = $@ || '';
		my @cand = ref $res eq 'HASH' && ref $res->{'candidates'} eq 'ARRAY'
			? @{ $res->{'candidates'} } : ();
		my $top = $cand[0] || {};
		my $top_app = defined $top->{'app'} ? "$top->{'app'}" : '';
		my $top_kind = defined $top->{'kind'} ? "$top->{'kind'}" : '';
		my $record_hit = scalar grep { (defined $_->{'kind'} ? "$_->{'kind'}" : '') eq 'record' } @cand;

		$tot->{'coverage'}++ if @cand;
		$tot->{'errors'}++ if length $error;
		$tot->{'record_turns'}++ if $record_hit;
		$tot->{'record_hits'} += $record_hit;
		# The evidence-only read shadow's own selector: the first action that is a
		# catalogue read with no required slot. It runs nothing here; the count is
		# how often the shadow would have a read to try, and how often its app is
		# the app the successful turn actually used.
		my $shadow = eval { subs::guide_semantic_shadow_candidate($q, { memory => 0 }) };
		if (ref $shadow eq 'HASH' && $shadow->{'ok'}) {
			$tot->{'shadow_candidate'}++;
			$tot->{'shadow_app_match'}++
				if length $app && ($shadow->{'app'} // '') eq $app;
		}

		if (length $app) {
			$tot->{'n_app'}++;
			$tot->{'top1'}++ if $top_app eq $app;
			$tot->{'app_hit'}++ if grep {
				(defined $_->{'app'} ? "$_->{'app'}" : '') eq $app
			} @cand;
		}

		my $lexical = eval { subs::voice_funnel_scope($q) };
		my $lex_ok = ref $lexical eq 'HASH' && $lexical->{'ok'} ? 1 : 0;
		my $lex_app = $lex_ok && defined $lexical->{'app'} ? "$lexical->{'app'}" : '';
		$lex->{'coverage'}++ if $lex_ok;
		if (length $app) {
			$lex->{'n_app'}++;
			$lex->{'top1'}++ if length $lex_app && $lex_app eq $app;
			$lex->{'app_hit'}++ if length $lex_app && $lex_app eq $app;
		}

		my $key = (defined $row->{'conversation'} ? "$row->{'conversation'}" : '')
			. "\x1f" . _norm_q($q);
		my $failed_repeated = ($rescue->{'attempts'}{$key} > 1
			|| $rescue->{'failed_key'}{$key}
			|| length(_trim($row->{'rescue'}))) ? 1 : 0;
		if ($failed_repeated) {
			$rescue->{'turns'}++;
			my $diff = (length $top_app && length $app && $top_app ne $app) ? 1 : 0;
			my $lexdiff = (length $lex_app && length $app && $lex_app ne $app) ? 1 : 0;
			$rescue->{'cand_differs'} += $diff;
			$rescue->{'lex_differs'} += $lexdiff;
			if ($diff && @{ $rescue->{'examples'} } < 10) {
				push @{ $rescue->{'examples'} }, {
					q => $q, action_app => $app,
					top_app => $top_app, top_kind => $top_kind,
					lexical_app => $lex_app,
				};
			}
		}
	}
	return;
}

sub run_ledger {
	my ($opt) = @_;
	my $path = $opt->{'db'};
	die "bench: no database at $path (use --db PATH)\n"
		unless defined $path && length $path && -e $path;
	my $dbh = open_readonly($path);
	die "bench: cannot open $path read-only: " . ($@ || $DBI::errstr || 'unknown error') . "\n"
		unless $dbh;
	$MAIN_DBH = $dbh;

	$ENV{'JAWNOS_MEMORY_INDEX'} = $opt->{'memory_index'}
		if length $opt->{'memory_index'};
	$ENV{'JAWNOS_SEMANTIC_INDEX'} = $opt->{'semantic_index'}
		if length $opt->{'semantic_index'};
	$ENV{'JAWNOS_MEMORY_INDEX'} = '/tmp/guide-replay-memory.db'
		unless defined $ENV{'JAWNOS_MEMORY_INDEX'} && length $ENV{'JAWNOS_MEMORY_INDEX'};
	$ENV{'JAWNOS_SEMANTIC_INDEX'} = '/tmp/guide-replay-semantic.json'
		unless defined $ENV{'JAWNOS_SEMANTIC_INDEX'} && length $ENV{'JAWNOS_SEMANTIC_INDEX'};

	my $now = int(time() * 1000);
	my $since = $now - $opt->{'days'} * 86400 * 1000;
	my $sql = 'select rowid as _rowid, uuid, timestamp, conversation, question,'
		. ' action, action_ok, action_app, outcome, verdict, rescue, device'
		. ' from guide_turn'
		. " where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ?"
		. " and coalesce(path, '') <> 'semantic_shadow'"
		. ' order by conversation asc, cast(timestamp as integer) asc, rowid asc';
	my $rows = eval { $dbh->selectall_arrayref($sql, { Slice => {} }, $since, $now) };
	unless (defined $rows) {
		print STDERR "bench: the turn ledger could not be read: $@\n";
		return 2;
	}

	my $tot = {
		turns => 0, success => 0, skipped_question => 0,
		coverage => 0, n_app => 0, top1 => 0, app_hit => 0,
		record_turns => 0, record_hits => 0, errors => 0,
		shadow_candidate => 0, shadow_app_match => 0,
	};
	my $lex = { coverage => 0, n_app => 0, top1 => 0, app_hit => 0 };
	my $rescue = { turns => 0, cand_differs => 0, lex_differs => 0, examples => [] };
	my (%attempts, %failed_key);
	foreach my $row ( @{$rows} ) {
		my $q = _norm_q($row->{'question'});
		next unless length $q;
		my $key = (defined $row->{'conversation'} ? "$row->{'conversation'}" : '')
			. "\x1f" . $q;
		$attempts{$key}++;
		$failed_key{$key} = 1 if _is_failed($row);
	}
	$rescue->{'attempts'} = \%attempts;
	$rescue->{'failed_key'} = \%failed_key;

	{
		no warnings 'redefine';
		local *subs::db_query = \&_db_query;
		if (!$opt->{'embed'}) {
			local *subs::_semantic_embed = sub {
				return { ok => 0, error => 'bench: embeddings disabled (use --embed)' };
			};
			_ledger_loop($rows, $tot, $lex, $rescue, $opt->{'limit'});
		}
		else {
			_ledger_loop($rows, $tot, $lex, $rescue, $opt->{'limit'});
		}
	}
	eval { $dbh->disconnect };

	my %out = (
		ok => 1, mode => 'ledger', db => $path, days => $opt->{'days'},
		since => $since, until => $now, embed => ($opt->{'embed'} ? 1 : 0),
		totals => {
			%{$tot},
			coverage_pct => _pct($tot->{'coverage'}, $tot->{'success'}),
			top1_pct => _pct($tot->{'top1'}, $tot->{'n_app'}),
			app_hit_pct => _pct($tot->{'app_hit'}, $tot->{'n_app'}),
			shadow_pct => _pct($tot->{'shadow_candidate'}, $tot->{'success'}),
			shadow_app_pct => _pct($tot->{'shadow_app_match'}, $tot->{'shadow_candidate'}),
		},
		candidate => {
			coverage => $tot->{'coverage'}, n => $tot->{'success'},
			n_app => $tot->{'n_app'}, top1 => $tot->{'top1'},
			app_hit => $tot->{'app_hit'}, record_turns => $tot->{'record_turns'},
			record_hits => $tot->{'record_hits'}, errors => $tot->{'errors'},
		},
		shadow => {
			candidate => $tot->{'shadow_candidate'}, n => $tot->{'success'},
			app_match => $tot->{'shadow_app_match'},
		},
		lexical => {
			coverage => $lex->{'coverage'}, n => $tot->{'success'},
			n_app => $lex->{'n_app'}, top1 => $lex->{'top1'},
			app_hit => $lex->{'app_hit'},
		},
		rescue => {
			turns => $rescue->{'turns'},
			cand_differs => $rescue->{'cand_differs'},
			lex_differs => $rescue->{'lex_differs'},
			examples => $rescue->{'examples'},
		},
	);

	if ($opt->{'json'}) {
		print JSON::PP->new->canonical->encode(\%out), "\n";
		return 0;
	}

	printf "Guide contract ledger replay - last %d day(s)\n", $opt->{'days'};
	print "Database: $path (read-only)\n";
	printf "Turns: %d   successful: %d   empty question skipped: %d\n",
		$tot->{'turns'}, $tot->{'success'}, $tot->{'skipped_question'};
	printf "Candidate resolver: coverage %d/%d (%d%%)  top1 app %d/%d (%d%%)  app hit %d/%d (%d%%)\n",
		$tot->{'coverage'}, $tot->{'success'}, _pct($tot->{'coverage'}, $tot->{'success'}),
		$tot->{'top1'}, $tot->{'n_app'}, _pct($tot->{'top1'}, $tot->{'n_app'}),
		$tot->{'app_hit'}, $tot->{'n_app'}, _pct($tot->{'app_hit'}, $tot->{'n_app'});
	printf "Lexical baseline:    coverage %d/%d (%d%%)  top1 app %d/%d (%d%%)  app hit %d/%d (%d%%)\n",
		$lex->{'coverage'}, $tot->{'success'}, _pct($lex->{'coverage'}, $tot->{'success'}),
		$lex->{'top1'}, $lex->{'n_app'}, _pct($lex->{'top1'}, $lex->{'n_app'}),
		$lex->{'app_hit'}, $lex->{'n_app'}, _pct($lex->{'app_hit'}, $lex->{'n_app'});
	printf "Record candidates:   %d on %d turns\n", $tot->{'record_hits'}, $tot->{'record_turns'};
	printf "Read shadow:         first read action %d/%d (%d%%)  app agrees %d/%d (%d%%)\n",
		$tot->{'shadow_candidate'}, $tot->{'success'}, _pct($tot->{'shadow_candidate'}, $tot->{'success'}),
		$tot->{'shadow_app_match'}, $tot->{'shadow_candidate'}, _pct($tot->{'shadow_app_match'}, $tot->{'shadow_candidate'});
	printf "Rescue check (failed/repeated): %d turns; top candidate differs %d; lexical differs %d\n",
		$rescue->{'turns'}, $rescue->{'cand_differs'}, $rescue->{'lex_differs'};
	printf "Resolver errors: %d\n", $tot->{'errors'} if $tot->{'errors'};
	if (@{ $rescue->{'examples'} }) {
		print "\nPotential rescues:\n";
		foreach my $row ( @{ $rescue->{'examples'} } ) {
			printf "  %s\n    recorded app=%s; top=%s (%s); lexical=%s\n",
				$row->{'q'}, $row->{'action_app'},
				($row->{'top_app'} // ''), ($row->{'top_kind'} // ''),
				($row->{'lexical_app'} || '(none)');
		}
	}
	print "\ndone - nothing written.\n";
	return 0;
}

# ---------------------------------------------------------------- self-test -

sub _assert {
	my ($ok, $message) = @_;
	die "self-test failed: $message\n" unless $ok;
	return;
}

sub run_self_test {
	my ($rows) = @_;
	my @errors = contract_self_checks();
	_assert(!@errors, join('; ', @errors)) if @errors;

	my ($norm_pass, $norm_fail) = run_normalize($rows);
	_assert($norm_pass == scalar(@{$rows}),
		'normalization failed for ' . join(', ', map { $_->{'q'} } @{$norm_fail}));

	my ($stub_row) = grep {
		($_->{'expect'}{'verb'} // '') eq 'act'
			&& _trim($_->{'expect'}{'app'}) eq 'market'
			&& _trim($_->{'expect'}{'do'}) eq 'add_item'
	} @{$rows};
	$stub_row ||= (grep { ($_->{'expect'}{'verb'} // '') eq 'act' } @{$rows})[0];
	_assert($stub_row, 'the fixture has no act row to exercise the candidate resolver');
	my $stub_q = $stub_row->{'q'};
	my $stub_app = _trim($stub_row->{'expect'}{'app'});
	my $stub_do = _trim($stub_row->{'expect'}{'do'});

	{
		no warnings 'redefine';
		local *subs::voice_funnel_scope = sub {
			return {
				ok => 1, app => $stub_app, action => $stub_do,
				score => 41, why => 'stub-lexical',
			};
		};
		local *subs::semantic_query = sub {
			return { ok => 1, matches => [
				{ app => $stub_app, action => $stub_do, score => 0.82 },
				{ app => $stub_app, action => 'list', score => 0.61 },
				{ app => 'notes', action => 'save', score => 0.44 },
			] };
		};
		local *subs::guide_turn_action_fast = sub {
			return { action => $stub_do, score => 0.90 };
		};

		my $res = eval { subs::guide_contract_candidates($stub_q, { memory => 0, limit => 6 }) };
		_assert(ref $res eq 'HASH' && $res->{'ok'}, 'the stub resolver returned no candidates');
		my @cand = @{ $res->{'candidates'} || [] };
		_assert(@cand, 'the stub resolver returned an empty list');
		_assert((defined $cand[0]{'app'} ? "$cand[0]{'app'}" : '') eq $stub_app,
			'the top candidate does not name the expected app');
		_assert((defined $cand[0]{'do'} ? "$cand[0]{'do'}" : '') eq $stub_do,
			'the top candidate does not name the expected do');
		_assert(grep({ (defined $_->{'kind'} ? "$_->{'kind'}" : '') eq 'lexical' } @cand),
			'the lexical candidate is missing');
		_assert(grep({ (defined $_->{'kind'} ? "$_->{'kind'}" : '') eq 'action' } @cand),
			'the semantic action candidate is missing');
		_assert(grep({ (defined $_->{'kind'} ? "$_->{'kind'}" : '') eq 'learned' } @cand),
			'the learned candidate is missing');

		my $apps = subs::guide_contract_candidate_apps(\@cand, 3);
		_assert(ref $apps eq 'ARRAY' && @{$apps} && $apps->[0] eq $stub_app,
			'candidate apps do not start with the expected app');
		_assert(scalar(@{$apps}) == 2, 'candidate apps did not collapse the duplicate market app');
	}

	print "self-test ok\n";
	return 0;
}

# ---------------------------------------------------------------- dispatch --

load_runtime($opt{'root'});
my $fixture_data = read_json($opt{'fixture'});
my $rows = ref $fixture_data eq 'HASH' ? $fixture_data->{'rows'} : $fixture_data;
validate_fixture($fixture_data, $rows, $opt{'fixture'});

if ($opt{'mode'} eq 'self-test') {
	my $code = eval { run_self_test($rows) };
	if (!defined $code) {
		print STDERR $@;
		exit 1;
	}
	exit $code;
}
if ($opt{'mode'} eq 'ledger') {
	exit run_ledger(\%opt);
}
exit run_fixture($rows, $opt{'fixture'});
