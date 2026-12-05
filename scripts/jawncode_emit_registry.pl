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
use FindBin ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();

use lib "$FindBin::Bin/../lib";

my $ROOT = abs_path("$FindBin::Bin/..");
my $FIXTURE = "$ROOT/t/fixtures/jawncode-app-actions.json";
my $MODULE = "$ROOT/perl/gb/app_actions_generated.pl";

my %opt;
GetOptions(
	\%opt,
	'out=s', 'check', 'fixture=s', 'module-out:s', 'module-check', 'module=s', 'help|h',
) or usage(2);
usage(0) if $opt{help};
usage(2) if @ARGV;
usage(2) if $opt{check} && defined $opt{out};
usage(2) if $opt{fixture} && !$opt{check};
usage(2) if $opt{module} && !$opt{'module-check'};
usage(2) if defined $opt{'module-out'} && $opt{'module-check'};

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

# Prove the emitted forms compile before they are pinned, matching the golden
# compile's read/write callback.
my $action_kind = sub {
	my ($app, $do) = @_;
	return $kind_by{ $app . '/' . $do } // 'write';
};
my $compiled = subs::capability_lang_compile($source_all, action_kind => $action_kind);
if (!$compiled->{ok}) {
	print STDERR "jawncode_emit_registry: emitted source does not compile:\n";
	print STDERR "  - $_\n" for @{ $compiled->{errors} || [] };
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
	my $module_document = _module_document(\@source_rows);
	if (!-f $module) {
		print STDERR "jawncode_emit_registry: module not found: $module\n";
		push @failures, 1;
	}
	else {
		open(my $fh, '<:raw', $module)
			or die "jawncode_emit_registry: cannot read $module: $!\n";
		my $bytes = do { local $/; <$fh> };
		close $fh;
		if ($bytes ne $module_document) {
			print STDERR "jawncode_emit_registry: drift from $module\n";
			print STDERR _first_difference($module_document, $bytes);
			push @failures, 1;
		}
	}
}

if (defined $opt{'module-out'} && !$opt{'module-check'}) {
	my $module = length $opt{'module-out'} ? $opt{'module-out'} : $MODULE;
	my $module_document = _module_document(\@source_rows);
	open(my $fh, '>:raw', $module)
		or die "jawncode_emit_registry: cannot write $module: $!\n";
	print {$fh} $module_document
		or die "jawncode_emit_registry: cannot write $module: $!\n";
	close $fh
		or die "jawncode_emit_registry: cannot close $module: $!\n";
}

if (defined $opt{out} && length $opt{out}) {
	open(my $fh, '>:raw', $opt{out})
		or die "jawncode_emit_registry: cannot write $opt{out}: $!\n";
	print {$fh} $document
		or die "jawncode_emit_registry: cannot write $opt{out}: $!\n";
	close $fh
		or die "jawncode_emit_registry: cannot close $opt{out}: $!\n";
}
elsif (!$opt{check} && !$opt{'module-check'} && !defined $opt{'module-out'}) {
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

# One data row: the fields the runtime reads, plus a `speaks` marker for the
# coderef. Speech itself never crosses into data.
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
	my $speaks = (ref $row->{'speech'} eq 'CODE') ? 1 : 0;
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
# scripts/jawncode_emit_registry.pl from @gb::app_actions_fallback. Data only:
# the speech coderefs stay in perl/gb/03 and 09..13 and are merged by
# perl/gb/14_app_actions_registry.pl. Regenerate and verify with:
#   perl scripts/jawncode_emit_registry.pl --module-out perl/gb/app_actions_generated.pl
#   perl scripts/jawncode_emit_registry.pl --module-check
our @app_actions_generated = (
HEAD
	$out .= _module_row($_) for @{$rows};
	$out .= ");\n\n1;\n";
	return $out;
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
  --out PATH      write the canonical JSON document (default stdout)
  --check         compare the emitted document to the pinned fixture
  --fixture PATH  compare against PATH instead of t/fixtures/jawncode-app-actions.json
  --module-out    write the static data module (default perl/gb/app_actions_generated.pl)
  --module-check  compare the emitted module to the checked-in one
  --module PATH   compare against PATH instead of perl/gb/app_actions_generated.pl
  -h, --help
USAGE
	print { $code ? *STDERR : *STDOUT } $msg;
	exit $code;
}
