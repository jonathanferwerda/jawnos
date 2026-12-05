#!/usr/bin/perl

# Emit every @gb::app_actions_fallback row as jawncode and write two artifacts:
# the canonical registry document, and the boot-loadable static data module the
# runtime registry is built from. The compiler can already express the whole
# registry (t/628); these are the reproducibility half of the flip: the emitted
# forms are pinned to t/fixtures/jawncode-app-actions.json, and the data module is
# loaded by perl/gb/14_app_actions_registry.pl by default.
#
#   perl scripts/jawncode_emit_registry.pl --out t/fixtures/jawncode-app-actions.json \
#       --module-out perl/gb/app_actions_generated.pl
#   perl scripts/jawncode_emit_registry.pl --check --module-check
#
# The registry and the tier-3 contract are loaded the way t/628 loads them:
# the same gb parts, help.pl, and the domain loader. The script chdir's to the
# repo root first because those requires are cwd-relative. It emits from the
# hand-written fallback rows (never from the generated data), so the module and
# the fixture always describe the source a person edits.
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
my $POLICY_SOURCE = "$ROOT/perl/gb/capability_policy.jawncode";
my $POLICY_MODULE = "$ROOT/perl/gb/capability_policy_generated.pl";

my %opt;
GetOptions(
	\%opt,
	'out=s', 'check', 'fixture=s', 'module-out:s', 'module-check', 'module=s',
	'source-out:s', 'source-check', 'source=s',
	'tools-out:s', 'tools-check', 'tools=s',
	'tools-module-out:s', 'tools-module-check', 'tools-module=s',
	'policy-out:s', 'policy-check', 'policy=s',
	'policy-module-out:s', 'policy-module-check', 'policy-module=s',
	'help|h',
) or usage(2);
usage(0) if $opt{help};
usage(2) if @ARGV;
usage(2) if $opt{check} && defined $opt{out};
usage(2) if $opt{fixture} && !$opt{check};
usage(2) if $opt{module} && !$opt{'module-check'};
usage(2) if defined $opt{'module-out'} && $opt{'module-check'};
usage(2) if $opt{'source-check'} && defined $opt{'source-out'};
usage(2) if $opt{source} && !$opt{'source-check'};
usage(2) if $opt{'tools-check'} && defined $opt{'tools-out'};
usage(2) if $opt{tools} && !$opt{'tools-check'};
usage(2) if $opt{'tools-module'} && !$opt{'tools-module-check'};
usage(2) if defined $opt{'tools-module-out'} && $opt{'tools-module-check'};
usage(2) if $opt{'policy-check'} && defined $opt{'policy-out'};
usage(2) if $opt{policy} && !$opt{'policy-check'};
usage(2) if $opt{'policy-module'} && !$opt{'policy-module-check'};
usage(2) if defined $opt{'policy-module-out'} && $opt{'policy-module-check'};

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
my @records;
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

	push @records, {
		app    => $app,
		do     => $do,
		name   => $name,
		source => $source,
	};
	$source_all .= $source;
}

if (!@records) {
	print STDERR "jawncode_emit_registry: the app-action registry is empty\n";
	exit 1;
}

# The checked-in source is the authority for the data module when it exists;
# a checkout without it falls back to the source just emitted from the fallback
# rows. When --source-out is writing, the newly emitted source is compiled (the
# checked-in file is about to change). The compile proves the checked-in source
# still produces a capability per row.
my $checked_in_source;
if (-f $SOURCE) {
	$checked_in_source = _slurp($SOURCE);
}
my $compile_source = (defined $checked_in_source
	&& !(defined $opt{'source-out'} && !$opt{'source-check'}))
	? $checked_in_source
	: $source_all;
my $action_kind = sub {
	my ($app, $do) = @_;
	return $kind_by{ $app . '/' . $do } // 'write';
};
my $compiled = subs::capability_lang_compile($compile_source, action_kind => $action_kind);
if (!$compiled->{ok}) {
	print STDERR "jawncode_emit_registry: the app-action source does not compile:\n";
	print STDERR "  - $_\n" for @{ $compiled->{errors} || [] };
	exit 1;
}
# The data rows come from the compiled source, in the fallback's own order so
# the runtime array keeps its count and position.
my $module_document = _module_document(
	_compiled_app_action_rows($compiled, \@source_rows),
);

# ---- guide tools -----------------------------------------------------------
# One define-capability form per @gb::guide_tools row, in declaration order,
# carrying the real voice group. The rows themselves are the emitter's source;
# the runtime array is loaded from the data module built below.
my @tool_rows = grep { ref $_ eq 'HASH' } @gb::guide_tools_fallback;
my (@tool_records, $tools_source_all);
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
	push @tool_records, { name => $name, source => $source };
	$tools_source_all .= $source;
}
if (!@tool_records) {
	print STDERR "jawncode_emit_registry: the guide-tool registry is empty\n";
	exit 1;
}
my $tools_compiled = subs::capability_lang_compile($tools_source_all);
if (!$tools_compiled->{ok}) {
	print STDERR "jawncode_emit_registry: emitted guide tools do not compile:\n";
	print STDERR "  - $_\n" for @{ $tools_compiled->{errors} || [] };
	exit 1;
}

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

if ($opt{check}) {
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
# The checked-in jawncode the data module is compiled from. --source-out writes
# it from the fallback rows; --source-check verifies it is current.
my $source_document = _app_action_source_document($source_all);
if ($opt{'source-check'}) {
	my $path = (defined $opt{source} && length $opt{source}) ? $opt{source} : $SOURCE;
	push @failures, 1 if _compare_file($path, $source_document, 'app-action source');
}
if (defined $opt{'source-out'} && !$opt{'source-check'}) {
	my $path = length $opt{'source-out'} ? $opt{'source-out'} : $SOURCE;
	_write_file($path, $source_document, 'app-action source');
}

# ---- guide-tool source and data module -------------------------------------
my $tools_source_document = _tools_source_document($tools_source_all);
my $tools_module_document = _guide_tools_module_document(\@tool_rows);

if ($opt{'tools-check'}) {
	my $path = (defined $opt{tools} && length $opt{tools}) ? $opt{tools} : $TOOLS_SOURCE;
	push @failures, 1 if _compare_file($path, $tools_source_document, 'guide-tool source');
}
if ($opt{'tools-module-check'}) {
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
	&& !$opt{'policy-check'} && !defined $opt{'policy-out'}
	&& !$opt{'policy-module-check'} && !defined $opt{'policy-module-out'}) {
	binmode STDOUT, ':raw';
	print $document;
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
sub _compiled_app_action_rows {
	my ($compiled, $fallback_rows) = @_;
	my %by_key;
	foreach my $cap (@{ $compiled->{capabilities} || [] }) {
		next unless ref $cap eq 'HASH';
		my ($body) = grep { ref $_ eq 'HASH' && ($_->{prim} // '') eq 'app' }
			@{ $cap->{body} || [] };
		next unless $body;
		$by_key{ ($body->{app} // '') . '/' . ($body->{do} // '') } = $cap;
	}
	my @rows;
	foreach my $fb (@$fallback_rows) {
		next unless ref $fb eq 'HASH';
		my $key = ($fb->{app} // '') . '/' . ($fb->{do} // '');
		my $cap = $by_key{$key};
		die "jawncode_emit_registry: the source has no capability for $key\n"
			unless $cap;
		my %row = (
			app    => $fb->{app} // '',
			do     => $fb->{do} // '',
			kind   => (($cap->{effect} // 'read') eq 'write') ? 'write' : 'read',
			method => $cap->{method} // '',
			route  => $cap->{route} // '',
			desc   => $cap->{desc} // '',
			params => { %{ $cap->{params} || {} } },
			speaks => length($cap->{speech} // '') ? 1 : 0,
		);
		$row{required} = { %{ $cap->{required} || {} } } if exists $fb->{required};
		$row{confirm} = $cap->{confirm} // '' if length($cap->{confirm} // '');
		push @rows, \%row;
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
# scripts/jawncode_emit_registry.pl by compiling perl/gb/app_actions.jawncode
# (the source emitted from @gb::app_actions_fallback). Data only: the speech
# coderefs stay in perl/gb/03 and 09..13 and are merged by
# perl/gb/14_app_actions_registry.pl. Regenerate and verify with:
#   perl scripts/jawncode_emit_registry.pl --source-out --source-check --module-out --module-check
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
# scripts/jawncode_emit_registry.pl from @gb::guide_tools_fallback. Data only:
# name, desc, example and args (and planned when a resolver is still missing).
# The voice group stays derived from the name. Loaded by perl/gb/03 at boot.
# Regenerate and verify with:
#   perl scripts/jawncode_emit_registry.pl --tools-module-out perl/gb/guide_tools_generated.pl
#   perl scripts/jawncode_emit_registry.pl --tools-module-check
our @guide_tools_generated = (
HEAD
	$out .= _guide_tool_module_row($_) for @{$rows};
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
                                [--policy-out [PATH] | --policy-check [--policy PATH]]
                                [--policy-module-out [PATH] | --policy-module-check [--policy-module PATH]]
  --out PATH            write the canonical app-action JSON document (default stdout)
  --check               compare the app-action document to the pinned fixture
  --fixture PATH        compare against PATH instead of t/fixtures/jawncode-app-actions.json
  --module-out          write the app-action data module (default perl/gb/app_actions_generated.pl)
  --module-check        compare the app-action module to the checked-in one
  --module PATH         compare against PATH instead of perl/gb/app_actions_generated.pl
  --source-out          write the app-action jawncode source (default perl/gb/app_actions.jawncode)
  --source-check        compare the app-action source to the checked-in one
  --source PATH         compare against PATH instead of perl/gb/app_actions.jawncode
  --tools-out           write the guide-tool jawncode source (default perl/gb/guide_tools.jawncode)
  --tools-check         compare the guide-tool source to the checked-in one
  --tools PATH          compare against PATH instead of perl/gb/guide_tools.jawncode
  --tools-module-out    write the guide-tool data module (default perl/gb/guide_tools_generated.pl)
  --tools-module-check  compare the guide-tool module to the checked-in one
  --tools-module PATH   compare against PATH instead of perl/gb/guide_tools_generated.pl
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
