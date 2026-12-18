#!/usr/bin/perl

# Compile the checked-in jawncode source and write the canonical registry
# document plus the boot-loadable static data module the runtime reads. The
# source is the input: edit perl/gb/app_actions.jawncode (or guide_tools.jawncode)
# and the next emitter run carries the change. --source-out/--tools-out bootstrap
# a source from the hand-written rows (the migration path); the fallback rows
# remain the home of the speech coderefs, the guide-tool `example`, `planned` and
# `peer` markers, and the non-prose example values a slot cannot carry.
#
#   perl scripts/jawncode_emit_registry.pl --out t/fixtures/jawncode-app-actions.json \
#       --module-out perl/gb/app_actions_generated.pl
#   perl scripts/jawncode_emit_registry.pl --check --module-check
#   perl scripts/jawncode_emit_registry.pl --guard
#
# The registry and the tier-3 contract are loaded the way t/628 loads them:
# the same gb parts, help.pl, and the domain loader. The script chdir's to the
# repo root first because those requires are cwd-relative.
#
# Exit: 0 ok, 1 compile/diff failure, 2 usage.
use strict;
use warnings;
no warnings 'once';
use utf8;

use Cwd qw(abs_path);
use B ();
use FindBin ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();

use lib "$FindBin::Bin/../lib";

my $ROOT = abs_path("$FindBin::Bin/..");
my $FIXTURE = "$ROOT/t/fixtures/jawncode-app-actions.json";
my $MODULE = "$ROOT/perl/gb/app_actions_generated.pl";
my $SOURCE = "$ROOT/perl/gb/app_actions.jawncode";
my $TOOLS_SOURCE = "$ROOT/perl/gb/guide_tools.jawncode";
my $TOOLS_MODULE = "$ROOT/perl/gb/guide_tools_generated.pl";
my $CODING_SOURCE = "$ROOT/perl/gb/coding_tools.jawncode";
my $CODING_MODULE = "$ROOT/perl/gb/coding_tools_generated.pl";
my $POLICY_SOURCE = "$ROOT/perl/gb/capability_policy.jawncode";
my $POLICY_MODULE = "$ROOT/perl/gb/capability_policy_generated.pl";

my %opt;
GetOptions(
	\%opt,
	'out=s', 'check', 'fixture=s', 'module-out:s', 'module-check', 'module=s',
	'source-out:s', 'source-check', 'source=s',
	'tools-out:s', 'tools-check', 'tools=s',
	'tools-module-out:s', 'tools-module-check', 'tools-module=s',
	'coding-out:s', 'coding-check', 'coding=s',
	'coding-module-out:s', 'coding-module-check', 'coding-module=s',
	'policy-out:s', 'policy-check', 'policy=s',
	'policy-module-out:s', 'policy-module-check', 'policy-module=s',
	'guard',
	'help|h',
) or usage(2);
usage(0) if $opt{help};
usage(2) if @ARGV;
usage(2) if $opt{check} && defined $opt{out};
usage(2) if $opt{fixture} && !$opt{check};
usage(2) if $opt{module} && !$opt{'module-check'};
usage(2) if defined $opt{'module-out'} && $opt{'module-check'};
usage(2) if $opt{'source-check'} && defined $opt{'source-out'};
usage(2) if defined $opt{'source-out'} && defined $opt{source};
usage(2) if $opt{'tools-check'} && defined $opt{'tools-out'};
usage(2) if defined $opt{'tools-out'} && defined $opt{tools};
usage(2) if $opt{'tools-module'} && !$opt{'tools-module-check'};
usage(2) if defined $opt{'tools-module-out'} && $opt{'tools-module-check'};
usage(2) if $opt{'coding-check'} && defined $opt{'coding-out'};
usage(2) if defined $opt{'coding-out'} && defined $opt{coding};
usage(2) if $opt{'coding-module'} && !$opt{'coding-module-check'};
usage(2) if defined $opt{'coding-module-out'} && $opt{'coding-module-check'};
usage(2) if $opt{'policy-check'} && defined $opt{'policy-out'};
usage(2) if $opt{policy} && !$opt{'policy-check'};
usage(2) if $opt{'policy-module'} && !$opt{'policy-module-check'};
usage(2) if defined $opt{'policy-module-out'} && $opt{'policy-module-check'};

# --guard is one read-only command that proves the checked-in sources, the
# fixture and every generated module agree. It is what the Coding agent runs
# after regenerating a declaration, and what CI runs before a push.
if ($opt{guard}) {
	usage(2) if grep { defined $opt{$_} }
		qw(out fixture module-out module source-out tools-out tools-module-out tools-module
		   coding-out coding-module-out coding-module policy-out policy-module-out policy-module);
	usage(2) if defined $opt{policy};
	$opt{check} = 1;
	$opt{'source-check'} = 1;
	$opt{'module-check'} = 1;
	$opt{'tools-check'} = 1;
	$opt{'tools-module-check'} = 1;
	$opt{'coding-check'} = 1;
	$opt{'coding-module-check'} = 1;
	$opt{'policy-check'} = 1;
	$opt{'policy-module-check'} = 1;
}

chdir $ROOT or die "jawncode_emit_registry: cannot enter $ROOT: $!\n";

# Same source loading as t/628-jawncode-golden.t. When the app has already
# required these files, the requires are a no-op.
require JawnOS::Domain::Loader;
require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/gb/11_voice_actions_system.pl';
require './perl/gb/12_voice_actions_errand.pl';
require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';

# Author and emit from the hand-written rows, never from a possibly stale
# generated registry: the contract the emitter reads is derived from
# @gb::app_actions, so point it at the fallback for the rest of this process.
my @source_rows = @gb::app_actions_fallback;
@gb::app_actions = @source_rows;

my %kind_by;
my %seen_name;
my $source_all = '';
my %contract_cache;

foreach my $row (@source_rows) {
	next unless ref $row eq 'HASH';
	my $app = $row->{app} // '';
	my $do  = $row->{do}  // '';
	if (!length $app || !length $do) {
		print STDERR "jawncode_emit_registry: registry row without app/do\n";
		exit 1;
	}
	$kind_by{ $app . '/' . $do } = ($row->{kind} // 'read') eq 'write' ? 'write' : 'read';
	next unless defined $opt{'source-out'} && !$opt{'source-check'};

	# The real tier-3 contract row for this action, exactly as t/628 builds it.
	my $contract = $contract_cache{$app} ||= help::capability_contract($app);
	my ($contract_row) = grep {
		($_->{source} // '') eq 'app' && ($_->{do} // '') eq $do
	} @{ $contract->{capabilities} || [] };
	if (!$contract_row) {
		print STDERR "jawncode_emit_registry: no contract row for $app/$do\n";
		exit 1;
	}

	my $group = subs::voice_action_group({ app => $app });
	my $source = subs::capability_lang_emit_app_action(
		$row,
		contract => $contract_row,
		group    => $group,
	);
	if (!length $source) {
		print STDERR "jawncode_emit_registry: $app/$do emitted nothing\n";
		exit 1;
	}

	my ($name) = $source =~ /^\(define-capability \(([^)\s]+)\)/;
	if (!defined $name || !length $name) {
		print STDERR "jawncode_emit_registry: $app/$do emitted no capability name\n";
		exit 1;
	}
	if ($seen_name{$name}++) {
		print STDERR "jawncode_emit_registry: duplicate capability name $name\n";
		exit 1;
	}

	$source_all .= $source;
}

if (defined $opt{'source-out'} && !$opt{'source-check'} && !length $source_all) {
	print STDERR "jawncode_emit_registry: the app-action registry is empty\n";
	exit 1;
}

# The source is the input. --source-out bootstraps it from the fallback rows (a
# migration path, not the normal loop); otherwise a checkout that has not run
# the emitter falls back to the rows in memory.
my $source_path = (defined $opt{source} && length $opt{source}) ? $opt{source} : $SOURCE;
my $checked_in_source = -f $source_path ? _slurp($source_path) : undef;
my $compile_source;
if (defined $opt{'source-out'} && !$opt{'source-check'}) {
	$compile_source = $source_all;
}
elsif (defined $checked_in_source) {
	$compile_source = $checked_in_source;
}
elsif (length $source_all) {
	$compile_source = $source_all;
}
else {
	print STDERR "jawncode_emit_registry: the app-action source is missing\n";
	exit 1;
}

# The source declares every app action's effect, so compile with a read-only
# action_kind and let the declaration stand. This is what makes a hand-edited
# source authoritative: a capability the fallback never carried still compiles
# and reaches the module.
my $compiled = subs::capability_lang_compile($compile_source, action_kind => sub { 'read' });
if (!$compiled->{ok}) {
	print STDERR "jawncode_emit_registry: the app-action source does not compile:\n";
	print STDERR "  - $_\n" for @{ $compiled->{errors} || [] };
	exit 1;
}
if (!@{ $compiled->{capabilities} || [] }) {
	print STDERR "jawncode_emit_registry: the app-action source is empty\n";
	exit 1;
}

my @app_rows = @{ _compiled_app_action_rows($compiled, \@source_rows) };
my $module_document = _module_document(\@app_rows);

# The fixture records the declaration text too, so map each top-level form to
# the capability it declares. A comment or blank line is not part of a form.
my %form_by_name;
foreach my $form ( @{ _source_forms($compile_source) } ) {
	next unless $form =~ /^\s*\(define-capability\s+\(([^)\s]+)\)/;
	$form_by_name{$1} = $form . "\n";
}
my @records;
foreach my $row (@app_rows) {
	my $form = $form_by_name{ $row->{name} } // '';
	if (!length $form) {
		print STDERR "jawncode_emit_registry: no checked-in form for $row->{name}\n";
		exit 1;
	}
	push @records, {
		app    => $row->{app},
		do     => $row->{do},
		name   => $row->{name},
		source => $form,
	};
}

# ---- guide tools -----------------------------------------------------------
# The source is the input, as with app actions. The fallback rows are the
# bootstrap for --tools-out and the home of the fields the language does not
# carry (the JSON `example`, the `planned` marker and the `peer` flag).
my @tool_rows = grep { ref $_ eq 'HASH' } @gb::guide_tools_fallback;
my %tool_fallback = map { ($_->{name} // '') => $_ }
	grep { length($_->{name} // '') } @tool_rows;
my $tools_source_all = '';
my %seen_tool;
foreach my $tool (@tool_rows) {
	my $name = $tool->{name} // '';
	if (!length $name) {
		print STDERR "jawncode_emit_registry: guide tool without a name\n";
		exit 1;
	}
	if ($seen_tool{$name}++) {
		print STDERR "jawncode_emit_registry: duplicate guide tool $name\n";
		exit 1;
	}
	my $source = subs::capability_lang_emit_guide_tool(
		$tool, group => subs::voice_verb_group($name),
	);
	if (!length $source) {
		print STDERR "jawncode_emit_registry: guide tool $name emitted nothing\n";
		exit 1;
	}
	$tools_source_all .= $source;
}

my $tools_source_path = (defined $opt{tools} && length $opt{tools}) ? $opt{tools} : $TOOLS_SOURCE;
my $checked_tools_source = -f $tools_source_path ? _slurp($tools_source_path) : undef;
my $tools_compile_source;
if (defined $opt{'tools-out'} && !$opt{'tools-check'}) {
	$tools_compile_source = $tools_source_all;
}
elsif (defined $checked_tools_source) {
	$tools_compile_source = $checked_tools_source;
}
elsif (length $tools_source_all) {
	$tools_compile_source = $tools_source_all;
}
else {
	print STDERR "jawncode_emit_registry: the guide-tool source is missing\n";
	exit 1;
}
my $tools_compiled = subs::capability_lang_compile($tools_compile_source);
if (!$tools_compiled->{ok}) {
	print STDERR "jawncode_emit_registry: the guide-tool source does not compile:\n";
	print STDERR "  - $_\n" for @{ $tools_compiled->{errors} || [] };
	exit 1;
}
if (!@{ $tools_compiled->{capabilities} || [] }) {
	print STDERR "jawncode_emit_registry: the guide-tool source is empty\n";
	exit 1;
}
my @tool_module_rows = @{ _compiled_guide_tool_rows($tools_compiled, \%tool_fallback) };
my $tools_module_document = _guide_tools_module_document(\@tool_module_rows);

# ---- coding tools ----------------------------------------------------------
# The same shape as the guide tools, on its own surfaces. The source is the
# input; the fallback rows bootstrap --coding-out and carry the JSON `example`,
# which the language's grounded-utterance example cannot express.
my @coding_rows = grep { ref $_ eq 'HASH' } @gb::coding_tools_fallback;
my %coding_fallback = map { ($_->{name} // '') => $_ }
	grep { length($_->{name} // '') } @coding_rows;
my $coding_source_all = '';
my %seen_coding;
foreach my $tool (@coding_rows) {
	my $name = $tool->{name} // '';
	if (!length $name) {
		print STDERR "jawncode_emit_registry: coding tool without a name\n";
		exit 1;
	}
	if ($seen_coding{$name}++) {
		print STDERR "jawncode_emit_registry: duplicate coding tool $name\n";
		exit 1;
	}
	my $source = subs::capability_lang_emit_coding_tool($tool);
	if (!length $source) {
		print STDERR "jawncode_emit_registry: coding tool $name emitted nothing\n";
		exit 1;
	}
	$coding_source_all .= $source;
}

my $coding_source_path = (defined $opt{coding} && length $opt{coding}) ? $opt{coding} : $CODING_SOURCE;
my $checked_coding_source = -f $coding_source_path ? _slurp($coding_source_path) : undef;
my $coding_compile_source;
if (defined $opt{'coding-out'} && !$opt{'coding-check'}) {
	$coding_compile_source = $coding_source_all;
}
elsif (defined $checked_coding_source) {
	$coding_compile_source = $checked_coding_source;
}
elsif (length $coding_source_all) {
	$coding_compile_source = $coding_source_all;
}
else {
	print STDERR "jawncode_emit_registry: the coding-tool source is missing\n";
	exit 1;
}
my $coding_compiled = subs::capability_lang_compile($coding_compile_source);
if (!$coding_compiled->{ok}) {
	print STDERR "jawncode_emit_registry: the coding-tool source does not compile:\n";
	print STDERR "  - $_\n" for @{ $coding_compiled->{errors} || [] };
	exit 1;
}
if (!@{ $coding_compiled->{capabilities} || [] }) {
	print STDERR "jawncode_emit_registry: the coding-tool source is empty\n";
	exit 1;
}
my @coding_module_rows = @{ _compiled_coding_tool_rows($coding_compiled, \%coding_fallback) };
my $coding_module_document = _coding_tools_module_document(\@coding_module_rows);

# ---- capability policy -----------------------------------------------------
# The five cross-cutting rows, in @CAPABILITY_POLICY_ORDER, emitted as atomic
# route/function capabilities. The runtime rows come from the data module built
# below; %CAPABILITY_POLICY stays the hand-written fallback and the source here.
my (@policy_records, $policy_source_all);
my %seen_policy;
foreach my $key (@help::CAPABILITY_POLICY_ORDER) {
	my $row = $help::CAPABILITY_POLICY{$key};
	if (ref $row ne 'HASH') {
		print STDERR "jawncode_emit_registry: policy row $key is missing\n";
		exit 1;
	}
	my $name = $row->{name} // $row->{function} // '';
	if (!length $name) {
		print STDERR "jawncode_emit_registry: policy row $key has no name\n";
		exit 1;
	}
	if ($seen_policy{$name}++) {
		print STDERR "jawncode_emit_registry: duplicate policy capability $name\n";
		exit 1;
	}
	my $source = subs::capability_lang_emit_policy($row);
	if (!length $source) {
		print STDERR "jawncode_emit_registry: policy row $key emitted nothing\n";
		exit 1;
	}
	push @policy_records, { name => $name, source => $source };
	$policy_source_all .= $source;
}
if (!@policy_records) {
	print STDERR "jawncode_emit_registry: the capability policy is empty\n";
	exit 1;
}
my $policy_compiled = subs::capability_lang_compile($policy_source_all);
if (!$policy_compiled->{ok}) {
	print STDERR "jawncode_emit_registry: emitted policy rows do not compile:\n";
	print STDERR "  - $_\n" for @{ $policy_compiled->{errors} || [] };
	exit 1;
}

# Stable order: by capability name (unique), then app/do as a tie-break.
@records = sort { $a->{name} cmp $b->{name} || $a->{app} cmp $b->{app} || $a->{do} cmp $b->{do} } @records;

my $JSON = JSON::PP->new->canonical->pretty->utf8;
my $document = $JSON->encode({ app_actions => \@records });

my @failures;

if ($opt{check} || $opt{'source-check'}) {
	my $fixture = defined $opt{fixture} && length $opt{fixture}
		? $opt{fixture}
		: $FIXTURE;
	if (!-f $fixture) {
		print STDERR "jawncode_emit_registry: fixture not found: ", ($fixture // ''), "\n";
		push @failures, 1;
	}
	else {
		open(my $fh, '<:raw', $fixture)
			or die "jawncode_emit_registry: cannot read $fixture: $!\n";
		my $bytes = do { local $/; <$fh> };
		close $fh;
		my $want = eval { JSON::PP->new->utf8(1)->decode($bytes) };
		if (!$want) {
			print STDERR "jawncode_emit_registry: fixture is not valid JSON: $@\n";
			push @failures, 1;
		}
		else {
			my $wanted = $JSON->encode($want);
			if ($wanted ne $document) {
				print STDERR "jawncode_emit_registry: drift from $fixture\n";
				print STDERR _first_difference($wanted, $document);
				push @failures, 1;
			}
		}
	}
}

if ($opt{'module-check'}) {
	my $module = (defined $opt{module} && length $opt{module}) ? $opt{module} : $MODULE;
	if (!-f $module) {
		print STDERR "jawncode_emit_registry: module not found: $module\n";
		push @failures, 1;
	}
	else {
		my $bytes = _slurp($module);
		if ($bytes ne $module_document) {
			print STDERR "jawncode_emit_registry: drift from $module\n";
			print STDERR _first_difference($module_document, $bytes);
			push @failures, 1;
		}
	}
}

if (defined $opt{'module-out'} && !$opt{'module-check'}) {
	my $module = length $opt{'module-out'} ? $opt{'module-out'} : $MODULE;
	_write_file($module, $module_document, 'app-action module');
}

# ---- app-action source -----------------------------------------------------
# --source-out bootstraps the checked-in source from the fallback rows; the
# normal loop treats the checked-in file as the input. --source-check compiles
# the source (above) and compares the resulting document to the fixture.
if (defined $opt{'source-out'} && !$opt{'source-check'}) {
	my $path = length $opt{'source-out'} ? $opt{'source-out'} : $SOURCE;
	_write_file($path, _app_action_source_document($source_all), 'app-action source');
}

# ---- guide-tool source and data module -------------------------------------
my $tools_source_document = _tools_source_document($tools_source_all);

if ($opt{'tools-check'} || $opt{'tools-module-check'}) {
	my $path = (defined $opt{'tools-module'} && length $opt{'tools-module'})
		? $opt{'tools-module'} : $TOOLS_MODULE;
	push @failures, 1 if _compare_file($path, $tools_module_document, 'guide-tool module');
}
if (defined $opt{'tools-out'} && !$opt{'tools-check'}) {
	my $path = length $opt{'tools-out'} ? $opt{'tools-out'} : $TOOLS_SOURCE;
	_write_file($path, $tools_source_document, 'guide-tool source');
}
if (defined $opt{'tools-module-out'} && !$opt{'tools-module-check'}) {
	my $path = length $opt{'tools-module-out'} ? $opt{'tools-module-out'} : $TOOLS_MODULE;
	_write_file($path, $tools_module_document, 'guide-tool module');
}

# ---- coding-tool source and data module ------------------------------------
my $coding_source_document = _coding_tools_source_document($coding_source_all);

if ($opt{'coding-check'}) {
	my $path = (defined $opt{coding} && length $opt{coding}) ? $opt{coding} : $CODING_SOURCE;
	push @failures, 1 if _compare_file($path, $coding_source_document, 'coding-tool source');
}
if ($opt{'coding-module-check'}) {
	my $path = (defined $opt{'coding-module'} && length $opt{'coding-module'})
		? $opt{'coding-module'} : $CODING_MODULE;
	push @failures, 1 if _compare_file($path, $coding_module_document, 'coding-tool module');
}
if (defined $opt{'coding-out'} && !$opt{'coding-check'}) {
	my $path = length $opt{'coding-out'} ? $opt{'coding-out'} : $CODING_SOURCE;
	_write_file($path, $coding_source_document, 'coding-tool source');
}
if (defined $opt{'coding-module-out'} && !$opt{'coding-module-check'}) {
	my $path = length $opt{'coding-module-out'} ? $opt{'coding-module-out'} : $CODING_MODULE;
	_write_file($path, $coding_module_document, 'coding-tool module');
}

# ---- policy source and data module -----------------------------------------
my $policy_source_document = _policy_source_document($policy_source_all);
my @policy_order_rows = map { $help::CAPABILITY_POLICY{$_} } @help::CAPABILITY_POLICY_ORDER;
my $policy_module_document = _policy_module_document(\@policy_order_rows);

if ($opt{'policy-check'}) {
	my $path = (defined $opt{policy} && length $opt{policy}) ? $opt{policy} : $POLICY_SOURCE;
	push @failures, 1 if _compare_file($path, $policy_source_document, 'policy source');
}
if ($opt{'policy-module-check'}) {
	my $path = (defined $opt{'policy-module'} && length $opt{'policy-module'})
		? $opt{'policy-module'} : $POLICY_MODULE;
	push @failures, 1 if _compare_file($path, $policy_module_document, 'policy module');
}
if (defined $opt{'policy-out'} && !$opt{'policy-check'}) {
	my $path = length $opt{'policy-out'} ? $opt{'policy-out'} : $POLICY_SOURCE;
	_write_file($path, $policy_source_document, 'policy source');
}
if (defined $opt{'policy-module-out'} && !$opt{'policy-module-check'}) {
	my $path = length $opt{'policy-module-out'} ? $opt{'policy-module-out'} : $POLICY_MODULE;
	_write_file($path, $policy_module_document, 'policy module');
}

if (defined $opt{out} && length $opt{out}) {
	open(my $fh, '>:raw', $opt{out})
		or die "jawncode_emit_registry: cannot write $opt{out}: $!\n";
	print {$fh} $document
		or die "jawncode_emit_registry: cannot write $opt{out}: $!\n";
	close $fh
		or die "jawncode_emit_registry: cannot close $opt{out}: $!\n";
}
elsif (!$opt{check} && !$opt{'module-check'} && !defined $opt{'module-out'}
	&& !$opt{'source-check'} && !defined $opt{'source-out'}
	&& !$opt{'tools-check'} && !defined $opt{'tools-out'}
	&& !$opt{'tools-module-check'} && !defined $opt{'tools-module-out'}
	&& !$opt{'coding-check'} && !defined $opt{'coding-out'}
	&& !$opt{'coding-module-check'} && !defined $opt{'coding-module-out'}
	&& !$opt{'policy-check'} && !defined $opt{'policy-out'}
	&& !$opt{'policy-module-check'} && !defined $opt{'policy-module-out'}) {
	binmode STDOUT, ':raw';
	print $document;
}

if ($opt{guard}) {
	if (@failures) {
		print STDERR "\njawncode source guard: the checked-in artifacts are stale.\n"
			. "Regenerate them from the sources, then run the guard again:\n"
			. "  perl scripts/jawncode_emit_registry.pl --out t/fixtures/jawncode-app-actions.json --module-out --tools-module-out --coding-module-out --policy-out --policy-module-out\n"
			. "  perl scripts/jawncode_emit_registry.pl --guard\n";
	}
	else {
		print STDERR "jawncode source guard: sources, fixture and modules are current.\n";
	}
}

exit(@failures ? 1 : 0);

# A Perl single-quoted string. The registry carries plain text (no newlines and
# no non-ASCII today), but escape what would end the quote so a future row cannot
# break the generated module.
sub _perl_quote {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/\\/\\\\/g;
	$s =~ s/'/\\'/g;
	$s =~ s/\n/\\n/g;
	$s =~ s/\r/\\r/g;
	$s =~ s/\t/\\t/g;
	return "'" . $s . "'";
}

sub _perl_hash {
	my ($hash) = @_;
	$hash = {} unless ref $hash eq 'HASH';
	my @keys = sort keys %{$hash};
	return '{}' unless @keys;
	my $out = "{\n";
	foreach my $key (@keys) {
		my $value = $hash->{$key};
		if (ref $value) {
			die "jawncode_emit_registry: nested value for '$key' cannot be serialized\n";
		}
		$out .= "\t\t\t" . _perl_quote($key) . ' => ' . _perl_quote($value) . ",\n";
	}
	$out .= "\t\t}";
	return $out;
}

# The data rows derived from the compiled source, kept in the fallback's own
# order (t/631 compares position by position). The compiled capability supplies
# every field. The hand-written row supplies only the presence of an explicitly
# empty `required` map, which the language does not distinguish: a row with no
# required slot and a row with `required => {}` carry the same contract.
# Split the checked-in source into its top-level forms. The reader does not keep
# text spans, and the fixture records the declaration text, so a small scanner is
# the honest way to recover it. Strings and `;` comments are respected.
sub _source_forms {
	my ($text) = @_;
	$text = defined $text ? $text : '';
	my (@forms, $depth, $start, $in_string, $escape);
	$depth = 0;
	$in_string = 0;
	$escape = 0;
	my @chars = split //, $text;
	for (my $i = 0; $i <= $#chars; $i++) {
		my $ch = $chars[$i];
		if ($in_string) {
			if ($escape) { $escape = 0; next; }
			if ($ch eq '\\') { $escape = 1; next; }
			if ($ch eq '"') { $in_string = 0; }
			next;
		}
		if ($ch eq '"') { $in_string = 1; next; }
		if ($ch eq ';') {
			$i++ while $i < $#chars && $chars[$i] ne "\n";
			next;
		}
		if ($ch eq '(') {
			$start = $i unless defined $start;
			$depth++;
			next;
		}
		if ($ch eq ')') {
			$depth-- if $depth > 0;
			if ($depth == 0 && defined $start) {
				push @forms, substr($text, $start, $i - $start + 1);
				undef $start;
			}
		}
	}
	return \@forms;
}

# Derive the runtime rows from the compiled source, in declaration order. The
# fallback row supplies only the presence of an explicitly empty `required` map
# (the language does not distinguish it from no required slot) and the speech
# coderef the runtime loader merges. Every fallback row must still be declared,
# so removing a capability is a deliberate edit to both files.
sub _compiled_app_action_rows {
	my ($compiled, $fallback_rows) = @_;
	my %fallback_by_key;
	foreach my $fb (@$fallback_rows) {
		next unless ref $fb eq 'HASH';
		$fallback_by_key{ ($fb->{app} // '') . '/' . ($fb->{do} // '') } = $fb;
	}
	my (@rows, %seen);
	foreach my $cap (@{ $compiled->{capabilities} || [] }) {
		next unless ref $cap eq 'HASH';
		my @terms = @{ $cap->{body} || [] };
		next unless @terms == 1
			&& ref $terms[0] eq 'HASH'
			&& ($terms[0]{prim} // '') eq 'app';
		my $body = $terms[0];
		my $key = ($body->{app} // '') . '/' . ($body->{do} // '');
		die "jawncode_emit_registry: duplicate app/do $key in the source\n"
			if $seen{$key}++;
		my $fb = $fallback_by_key{$key};
		my $speaks = length($cap->{speech} // '') ? 1 : 0;
		die "jawncode_emit_registry: $key declares speech but has no hand-written coderef\n"
			if $speaks && !(ref $fb eq 'HASH' && ref $fb->{speech} eq 'CODE');
		my %row = (
			name   => $cap->{name} // '',
			app    => $body->{app} // '',
			do     => $body->{do} // '',
			kind   => (($cap->{effect} // 'read') eq 'write') ? 'write' : 'read',
			method => $cap->{method} // '',
			route  => $cap->{route} // '',
			desc   => $cap->{desc} // '',
			params => { %{ $cap->{params} || {} } },
			applies => [ @{ ref $cap->{applies} eq 'ARRAY' ? $cap->{applies} : [] } ],
			speaks => $speaks,
		);
		my $required = ref $cap->{required} eq 'HASH' ? $cap->{required} : {};
		$row{required} = { %$required }
			if ($fb && exists $fb->{required}) || keys %$required;
		$row{confirm} = $cap->{confirm} // '' if length($cap->{confirm} // '');
		$row{verify} = $cap->{verify} if ref $cap->{verify} eq 'HASH';
		push @rows, \%row;
	}
	foreach my $key (sort keys %fallback_by_key) {
		die "jawncode_emit_registry: the source has no capability for $key\n"
			unless $seen{$key};
	}
	return \@rows;
}

# Derive the runtime guide-tool rows from the compiled source. The fallback row
# supplies the fields the language does not carry: the JSON `example`, the
# `planned` marker, and the `peer` flag that puts a tool on the peer rail. Every
# fallback tool must still be declared.
sub _compiled_guide_tool_rows {
	my ($compiled, $fallback_by_name) = @_;
	my (@rows, %seen);
	foreach my $cap (@{ $compiled->{capabilities} || [] }) {
		next unless ref $cap eq 'HASH';
		my @terms = @{ $cap->{body} || [] };
		next unless @terms == 1
			&& ref $terms[0] eq 'HASH'
			&& ($terms[0]{prim} // '') eq 'tool';
		my $name = $cap->{name} // '';
		next unless length $name;
		my $fb = $fallback_by_name->{$name} || {};
		# The source carries each slot's prose. A fallback arg may also be an
		# array, hash, number or empty string (an example value), which the
		# slot form cannot express: keep that value and let the prose win only
		# when the source actually has one.
		my %source_args = ref $cap->{params} eq 'HASH' ? %{ $cap->{params} } : ();
		my %args;
		%args = %{ $fb->{args} } if ref $fb->{args} eq 'HASH';
		foreach my $key (keys %{ $cap->{slots} || {} }) {
			my $prose = $source_args{$key};
			my $fallback = $args{$key};
			my $fallback_is_prose = exists $args{$key}
				&& defined $fallback
				&& !ref $fallback
				&& length $fallback
				&& $fallback !~ /^-?(?:\d+(?:\.\d*)?|\.\d+)$/;
			if (defined $prose && !ref $prose && length $prose) {
				$args{$key} = $prose if !exists $args{$key} || $fallback_is_prose;
			}
			elsif (!exists $args{$key}) {
				$args{$key} = '';
			}
		}
		my %row = (
			name => $name,
			desc => $cap->{desc} // '',
			args => \%args,
			applies => [ @{ ref $cap->{applies} eq 'ARRAY' ? $cap->{applies} : [] } ],
		);
		$row{example} = $fb->{example} if exists $fb->{example};
		$row{planned} = 1 if $fb->{planned};
		$row{peer} = 1 if $fb->{peer};
		push @rows, \%row;
		$seen{$name} = 1;
	}
	foreach my $name (sort keys %$fallback_by_name) {
		die "jawncode_emit_registry: the guide-tool source has no capability for $name\n"
			unless $seen{$name};
	}
	return \@rows;
}

# Derive the runtime coding-tool rows from the compiled source. The source
# carries the name, the description and the surfaces; the fallback supplies the
# JSON example and must still be declared. Order is the source's order, which is
# the order the prompt lists the verbs in.
sub _compiled_coding_tool_rows {
	my ($compiled, $fallback_by_name) = @_;
	my (@rows, %seen);
	foreach my $cap (@{ $compiled->{capabilities} || [] }) {
		next unless ref $cap eq 'HASH';
		my $name = $cap->{name} // '';
		next unless length $name;
		my $fb = $fallback_by_name->{$name} || {};
		my @surfaces = @{ ref $cap->{surfaces} eq 'ARRAY' ? $cap->{surfaces} : [] };
		my %row = (
			name     => $name,
			desc     => $cap->{desc} // '',
			surfaces => \@surfaces,
		);
		$row{'example'} = $fb->{'example'} if exists $fb->{'example'};
		push @rows, \%row;
		$seen{$name} = 1;
	}
	foreach my $name (sort keys %$fallback_by_name) {
		die "jawncode_emit_registry: the coding-tool source has no capability for $name\n"
			unless $seen{$name};
	}
	return \@rows;
}

# One data row: the fields the runtime reads, plus a `speaks` marker for the
# coderef. Speech itself never crosses into data. A row that already carries
# `speaks` (from the compiled source) keeps it; otherwise the marker is the
# presence of a coderef in the hand-written row.
sub _module_row {
	my ($row) = @_;
	my $out = "\t{\n";
	foreach my $field (qw(app do kind method route desc)) {
		$out .= "\t\t$field => " . _perl_quote($row->{$field}) . ",\n";
	}
	$out .= "\t\tparams => " . _perl_hash($row->{'params'}) . ",\n";
	if (exists $row->{'required'}) {
		$out .= "\t\trequired => " . _perl_hash($row->{'required'}) . ",\n";
	}
	if (exists $row->{'confirm'}) {
		$out .= "\t\tconfirm => " . _perl_quote($row->{'confirm'}) . ",\n";
	}
	if (ref $row->{'applies'} eq 'ARRAY' && @{ $row->{'applies'} }) {
		$out .= "\t\tapplies => [qw(" . join(' ', @{ $row->{'applies'} }) . ")],\n";
	}
	if (ref $row->{'verify'} eq 'HASH') {
		$out .= "\t\tverify => " . _perl_value($row->{'verify'}, "\t\t") . ",\n";
	}
	my $speaks = exists $row->{'speaks'}
		? ($row->{'speaks'} ? 1 : 0)
		: (ref $row->{'speech'} eq 'CODE' ? 1 : 0);
	$out .= "\t\tspeaks => $speaks,\n";
	$out .= "\t},\n";
	return $out;
}

# The whole static module, in the fallback's own order so the runtime array keeps
# the same count and order.
sub _module_document {
	my ($rows) = @_;
	my $out = <<'HEAD';
package gb;
use strict;
use warnings;
no warnings 'once';

# GENERATED FILE - do not edit by hand. Written by
# scripts/jawncode_emit_registry.pl by compiling perl/gb/app_actions.jawncode.
# Data only: the speech coderefs stay in perl/gb/03 and 09..13 and are merged by
# perl/gb/14_app_actions_registry.pl. Regenerate and verify with:
#   perl scripts/jawncode_emit_registry.pl --module-out --module-check
our @app_actions_generated = (
HEAD
	$out .= _module_row($_) for @{$rows};
	$out .= ");\n\n1;\n";
	return $out;
}

# A general Perl literal for the nested structures the newer modules carry: a
# guide tool's args hold lists and hashes, a policy row holds a params map and an
# answers list. A scalar keeps its own type (a number literal stays a number, a
# string that merely looks numeric stays a string); everything else is quoted.
sub _perl_value {
	my ($value, $indent) = @_;
	$indent = '' unless defined $indent;
	return 'undef' unless defined $value;
	if (ref $value eq 'HASH') {
		my @keys = sort keys %{$value};
		return '{}' unless @keys;
		my $pad = $indent . "\t";
		my $out = "{\n";
		foreach my $key (@keys) {
			$out .= $pad . _perl_quote($key) . ' => '
				. _perl_value($value->{$key}, $pad) . ",\n";
		}
		$out .= $indent . '}';
		return $out;
	}
	if (ref $value eq 'ARRAY') {
		return '[]' unless @{$value};
		my $pad = $indent . "\t";
		my $out = "[\n";
		foreach my $item (@{$value}) {
			$out .= $pad . _perl_value($item, $pad) . ",\n";
		}
		$out .= $indent . ']';
		return $out;
	}
	return "$value" if _scalar_is_number($value);
	return _perl_quote($value);
}

# Whether a scalar is stored as a number (IV/NV) rather than a string (PV). A
# string literal such as '180' is POK only, so it is quoted back as a string.
sub _scalar_is_number {
	my ($value) = @_;
	return 0 if !defined $value || ref $value;
	my $flags = B::svref_2object(\$value)->FLAGS;
	return ($flags & (B::SVf_IOK() | B::SVf_NOK())) ? 1 : 0;
}

# One guide-tool row: the fields the runtime reads. The voice group stays derived
# from the name, so it is not stored.
sub _guide_tool_module_row {
	my ($tool) = @_;
	my $out = "\t{\n";
	foreach my $field (qw(name desc example)) {
		$out .= "\t\t$field => " . _perl_quote($tool->{$field}) . ",\n";
	}
	$out .= "\t\targs => " . _perl_value($tool->{'args'} || {}, "\t\t") . ",\n";
	if (ref $tool->{'applies'} eq 'ARRAY' && @{ $tool->{'applies'} }) {
		$out .= "\t\tapplies => [qw(" . join(' ', @{ $tool->{'applies'} }) . ")],\n";
	}
	$out .= "\t\tpeer => 1,\n" if $tool->{'peer'};
	$out .= "\t\tplanned => 1,\n" if $tool->{'planned'};
	$out .= "\t},\n";
	return $out;
}

# The guide-tool data module, in the fallback's own order so @guide_tools keeps
# the same count and order.
sub _guide_tools_module_document {
	my ($rows) = @_;
	my $out = <<'HEAD';
package gb;
use strict;
use warnings;
no warnings 'once';

# GENERATED FILE - do not edit by hand. Written by
# scripts/jawncode_emit_registry.pl by compiling perl/gb/guide_tools.jawncode.
# Data only: name, desc, args and the fallback-supplied example/planned/peer
# fields. The voice group stays derived from the name. Loaded by perl/gb/03 at
# boot. Regenerate and verify with:
#   perl scripts/jawncode_emit_registry.pl --tools-module-out perl/gb/guide_tools_generated.pl
#   perl scripts/jawncode_emit_registry.pl --tools-check
our @guide_tools_generated = (
HEAD
	$out .= _guide_tool_module_row($_) for @{$rows};
	$out .= ");\n\n1;\n";
	return $out;
}

sub _coding_tool_module_row {
	my ($tool) = @_;
	my $out = "\t{\n";
	foreach my $field (qw(name desc example)) {
		$out .= "\t\t$field => " . _perl_quote($tool->{$field}) . ",\n";
	}
	$out .= "\t\tsurfaces => [qw(" . join(' ', @{ $tool->{'surfaces'} || [] }) . ")],\n";
	$out .= "\t},\n";
	return $out;
}

# The coding-tool data module, in the source's own order so @coding_tools keeps
# the prompt's order.
sub _coding_tools_module_document {
	my ($rows) = @_;
	my $out = <<'HEAD';
package gb;
use strict;
use warnings;
no warnings 'once';

# GENERATED FILE - do not edit by hand. Written by
# scripts/jawncode_emit_registry.pl by compiling perl/gb/coding_tools.jawncode.
# Data only: name, desc, surfaces and the fallback-supplied JSON example.
# Loaded by perl/gb/03 at boot. Regenerate and verify with:
#   perl scripts/jawncode_emit_registry.pl --coding-module-out perl/gb/coding_tools_generated.pl
#   perl scripts/jawncode_emit_registry.pl --coding-check --coding-module-check
our @coding_tools_generated = (
HEAD
	$out .= _coding_tool_module_row($_) for @{$rows};
	$out .= ");\n\n1;\n";
	return $out;
}

# One policy row, all fields kept (the emitted source carries the contract facts,
# not the parameter prose).
sub _policy_module_row {
	my ($row) = @_;
	my $out = "\t{\n";
	foreach my $key (sort keys %{$row}) {
		$out .= "\t\t" . _perl_quote($key) . ' => '
			. _perl_value($row->{$key}, "\t\t") . ",\n";
	}
	$out .= "\t},\n";
	return $out;
}

# The policy data module, in @CAPABILITY_POLICY_ORDER.
sub _policy_module_document {
	my ($rows) = @_;
	my $out = <<'HEAD';
package help;
use strict;
use warnings;
no warnings 'once';

# GENERATED FILE - do not edit by hand. Written by
# scripts/jawncode_emit_registry.pl from %help::CAPABILITY_POLICY. Data only:
# the cross-cutting policy rows, in @CAPABILITY_POLICY_ORDER, read by
# help::capability_policy. Regenerate and verify with:
#   perl scripts/jawncode_emit_registry.pl --policy-module-out perl/gb/capability_policy_generated.pl
#   perl scripts/jawncode_emit_registry.pl --policy-module-check
our @CAPABILITY_POLICY_GENERATED = (
HEAD
	$out .= _policy_module_row($_) for @{$rows};
	$out .= ");\n\n1;\n";
	return $out;
}

sub _app_action_source_document {
	my ($source) = @_;
	my $header = <<'HEAD';
; App actions as jawncode: one define-capability form per @gb::app_actions
; row, carrying the real contract row, the real voice group and each
; parameter's prose (the string after the slot type) and each required field's
; prose (the string after `required`). The speech coderef stays in code; the
; form carries only its marker.
; GENERATED FILE - do not edit by hand. Written by scripts/jawncode_emit_registry.pl
; from @gb::app_actions_fallback; checked by --source-check and compiled to
; perl/gb/app_actions_generated.pl.

HEAD
	return $header . $source;
}

sub _tools_source_document {
	my ($source) = @_;
	my $header = <<'HEAD';
; Guide tools as jawncode: one define-capability form per @gb::guide_tools row,
; in declaration order, each with its real voice group.
; GENERATED FILE - do not edit by hand. Written by scripts/jawncode_emit_registry.pl
; from @gb::guide_tools_fallback; checked by --tools-check, loaded at boot from
; perl/gb/guide_tools_generated.pl.

HEAD
	return $header . $source;
}

sub _coding_tools_source_document {
	my ($source) = @_;
	my $header = <<'HEAD';
; The Coding agent's tools as jawncode: one define-capability form per
; @gb::coding_tools row, in declaration order, each on its own surface.
; GENERATED FILE - do not edit by hand. Written by scripts/jawncode_emit_registry.pl
; from @gb::coding_tools_fallback; checked by --coding-check, loaded at boot from
; perl/gb/coding_tools_generated.pl.
;
; The body is a `tool` marker: the Coding agent's executor reads the name, and
; the surfaces say which prompt offers it (`coding` for a conversation, `watch`
; for the error watch). The JSON example lives in the fallback row.

HEAD
	return $header . $source;
}

sub _policy_source_document {
	my ($source) = @_;
	my $header = <<'HEAD';
; Capability policy as jawncode: the cross-cutting rows, in
; @help::CAPABILITY_POLICY_ORDER, each an atomic route/function capability.
; GENERATED FILE - do not edit by hand. Written by scripts/jawncode_emit_registry.pl
; from %help::CAPABILITY_POLICY; checked by --policy-check, read at runtime from
; perl/gb/capability_policy_generated.pl.

HEAD
	return $header . $source;
}

sub _slurp {
	my ($path) = @_;
	open(my $fh, '<:raw', $path)
		or die "jawncode_emit_registry: cannot read $path: $!\n";
	my $bytes = do { local $/; <$fh> };
	close $fh;
	return defined $bytes ? $bytes : '';
}

sub _compare_file {
	my ($path, $want, $label) = @_;
	if (!-f $path) {
		print STDERR "jawncode_emit_registry: $label not found: $path\n";
		return 1;
	}
	my $bytes = _slurp($path);
	return 0 if $bytes eq $want;
	print STDERR "jawncode_emit_registry: drift from $path\n";
	print STDERR _first_difference($want, $bytes);
	return 1;
}

sub _write_file {
	my ($path, $bytes, $label) = @_;
	open(my $fh, '>:raw', $path)
		or die "jawncode_emit_registry: cannot write $path: $!\n";
	print {$fh} $bytes
		or die "jawncode_emit_registry: cannot write $path: $!\n";
	close $fh
		or die "jawncode_emit_registry: cannot close $path: $!\n";
	return 0;
}

sub _first_difference {
	my ($want, $got) = @_;
	my @want = split /\n/, $want, -1;
	my @got  = split /\n/, $got,  -1;
	my $last = $#want > $#got ? $#want : $#got;
	for my $i (0 .. $last) {
		my $a = defined $want[$i] ? $want[$i] : '<missing>';
		my $b = defined $got[$i]  ? $got[$i]  : '<missing>';
		next if $a eq $b;
		return sprintf(
			"  first difference at line %d:\n    fixture: %s\n    emitted: %s\n",
			$i + 1, $a, $b,
		);
	}
	return "  the documents differ in encoding only\n";
}

sub usage {
	my ($code) = @_;
	my $msg = <<'USAGE';
usage: jawncode_emit_registry.pl [--out PATH | --check [--fixture PATH]]
                                [--module-out [PATH] | --module-check [--module PATH]]
                                [--source-out [PATH] | --source-check [--source PATH]]
                                [--tools-out [PATH] | --tools-check [--tools PATH]]
                                [--tools-module-out [PATH] | --tools-module-check [--tools-module PATH]]
                                [--coding-out [PATH] | --coding-check [--coding PATH]]
                                [--coding-module-out [PATH] | --coding-module-check [--coding-module PATH]]
                                [--policy-out [PATH] | --policy-check [--policy PATH]]
                                [--policy-module-out [PATH] | --policy-module-check [--policy-module PATH]]
                                [--guard]
  --guard               check both sources, the fixture and every data module together
  --out PATH            write the canonical app-action JSON document (default stdout)
  --check               compare the app-action document to the pinned fixture
  --fixture PATH        compare against PATH instead of t/fixtures/jawncode-app-actions.json
  --module-out          write the app-action data module (default perl/gb/app_actions_generated.pl)
  --module-check        compare the app-action module to the checked-in one
  --module PATH         compare against PATH instead of perl/gb/app_actions_generated.pl
  --source-out          bootstrap the app-action source from the fallback rows (default perl/gb/app_actions.jawncode)
  --source-check        compile the source and compare the document to the pinned fixture
  --source PATH         compile PATH instead of the checked-in app-action source
  --tools-out           bootstrap the guide-tool source from the fallback rows (default perl/gb/guide_tools.jawncode)
  --tools-check         compile the source and compare its module to the checked-in one
  --tools PATH          compile PATH instead of the checked-in guide-tool source
  --tools-module-out    write the guide-tool data module (default perl/gb/guide_tools_generated.pl)
  --tools-module-check  compare the guide-tool module to the checked-in one
  --tools-module PATH   compare against PATH instead of perl/gb/guide_tools_generated.pl
  --coding-out          bootstrap the coding-tool source from the fallback rows (default perl/gb/coding_tools.jawncode)
  --coding-check        compile the source and compare it to the checked-in one
  --coding PATH         compile PATH instead of the checked-in coding-tool source
  --coding-module-out   write the coding-tool data module (default perl/gb/coding_tools_generated.pl)
  --coding-module-check compare the coding-tool module to the checked-in one
  --coding-module PATH  compare against PATH instead of perl/gb/coding_tools_generated.pl
  --policy-out          write the policy jawncode source (default perl/gb/capability_policy.jawncode)
  --policy-check        compare the policy source to the checked-in one
  --policy PATH         compare against PATH instead of perl/gb/capability_policy.jawncode
  --policy-module-out   write the policy data module (default perl/gb/capability_policy_generated.pl)
  --policy-module-check compare the policy module to the checked-in one
  --policy-module PATH  compare against PATH instead of perl/gb/capability_policy_generated.pl
  -h, --help
USAGE
	print { $code ? *STDERR : *STDOUT } $msg;
	exit $code;
}
