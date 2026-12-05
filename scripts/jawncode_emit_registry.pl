#!/usr/bin/perl

# Emit every @gb::app_actions row as jawncode and write the canonical registry
# document. The compiler can already express the whole registry (t/628); this is
# the reproducibility half of the flip: the emitted forms are pinned to
# t/fixtures/jawncode-app-actions.json so a later slice can make jawncode the
# source of truth without changing what the runtime sees.
#
#   perl scripts/jawncode_emit_registry.pl --out t/fixtures/jawncode-app-actions.json
#   perl scripts/jawncode_emit_registry.pl --check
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
use FindBin ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();

use lib "$FindBin::Bin/../lib";

my $ROOT = abs_path("$FindBin::Bin/..");
my $FIXTURE = "$ROOT/t/fixtures/jawncode-app-actions.json";

my %opt;
GetOptions(
	\%opt,
	'out=s', 'check', 'fixture=s', 'help|h',
) or usage(2);
usage(0) if $opt{help};
usage(2) if @ARGV;
usage(2) if $opt{check} && defined $opt{out};
usage(2) if $opt{fixture} && !$opt{check};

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

my %kind_by;
my @records;
my %seen_name;
my $source_all = '';
my %contract_cache;

foreach my $row (@gb::app_actions) {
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

if ($opt{check}) {
	my $fixture = defined $opt{fixture} && length $opt{fixture}
		? $opt{fixture}
		: $FIXTURE;
	if (!-f $fixture) {
		print STDERR "jawncode_emit_registry: fixture not found: ", ($fixture // ''), "\n";
		exit 1;
	}
	open(my $fh, '<:raw', $fixture)
		or die "jawncode_emit_registry: cannot read $fixture: $!\n";
	my $bytes = do { local $/; <$fh> };
	close $fh;
	my $want = eval { JSON::PP->new->utf8(1)->decode($bytes) };
	if (!$want) {
		print STDERR "jawncode_emit_registry: fixture is not valid JSON: $@\n";
		exit 1;
	}
	my $wanted = $JSON->encode($want);
	if ($wanted ne $document) {
		print STDERR "jawncode_emit_registry: drift from $fixture\n";
		print STDERR _first_difference($wanted, $document);
		exit 1;
	}
	exit 0;
}

if (defined $opt{out} && length $opt{out}) {
	open(my $fh, '>:raw', $opt{out})
		or die "jawncode_emit_registry: cannot write $opt{out}: $!\n";
	print {$fh} $document
		or die "jawncode_emit_registry: cannot write $opt{out}: $!\n";
	close $fh
		or die "jawncode_emit_registry: cannot close $opt{out}: $!\n";
}
else {
	binmode STDOUT, ':raw';
	print $document;
}
exit 0;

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
  --out PATH      write the canonical JSON document (default stdout)
  --check         compare the emitted document to the pinned fixture
  --fixture PATH  compare against PATH instead of t/fixtures/jawncode-app-actions.json
  -h, --help
USAGE
	print { $code ? *STDERR : *STDOUT } $msg;
	exit $code;
}
