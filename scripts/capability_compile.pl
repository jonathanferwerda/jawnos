#!/usr/bin/perl
# Compile a jawncode source to its normalized IR. This is the developer-facing
# half of lib/JawnOS/Domain/CapabilityLang.pm: the same compiler the Guide will
# call when it proposes a capability. A source may be a file (the base surface)
# or a synced setting (an extension); both compile to the same closed-primitive
# record.
#
# Exit: 0 compiled, 1 compile/validation error, 2 usage.
use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Getopt::Long qw(GetOptions);
use JSON::PP ();

require JawnOS::Domain::Loader;

my %opt;
GetOptions(
	\%opt,
	'file=s', 'data=s', 'setting=s',
	'surface=s', 'level=s', 'revealed',
	'json', 'check', 'help|h',
) or usage(2);
usage(0) if $opt{help};

my %src;
$src{$_} = $opt{$_} for grep { defined $opt{$_} && length $opt{$_} } qw(file data setting);
if (!%src) {
	local $/;
	my $text = <STDIN>;
	$src{data} = defined $text ? $text : '';
}

my $run = subs::capability_lang_run(%src);
if (!$run->{ok}) {
	print STDERR "capability compile failed:\n";
	print STDERR "  - $_\n" for @{ $run->{errors} || [] };
	exit 1;
}

if (defined $opt{surface} && length $opt{surface}) {
	my %types = map { $_ => 1 } qw(records apps media comms house system generate remote);
	$run->{surface} = $opt{surface};
	$run->{offer} = subs::capability_lang_offer(
		$run->{capabilities},
		$opt{surface},
		{
			level    => (defined $opt{level} && length $opt{level} ? $opt{level} : 'full'),
			revealed => ($opt{revealed} ? 1 : 0),
			types    => \%types,
		},
	);
}

if ($opt{json}) {
	print JSON::PP->new->canonical->pretty->encode($run);
}
else {
	printf "%s: %d capability(ies) (ok)\n",
		($run->{via} // 'source'), scalar @{ $run->{capabilities} || [] };
	foreach my $c (@{ $run->{capabilities} || [] }) {
		printf "  %-26s %-8s %-10s%s\n",
			$c->{name}, $c->{effect}, $c->{group},
			($c->{fingerprint} ? ' fingerprint' : '');
	}
	if ($run->{programs} && @{ $run->{programs} }) {
		printf "  %d program(s):\n", scalar @{ $run->{programs} };
		foreach my $p (@{ $run->{programs} }) {
			printf "    %-24s %-8s %d step(s)%s\n",
				$p->{name}, $p->{effect}, scalar @{ $p->{steps} || [] },
				($p->{fingerprint} ? ' fingerprint' : '');
		}
	}
	if ($run->{offer}) {
		print "  offer [$run->{surface}]: ", join(', ', @{ $run->{offer} }), "\n";
	}
}
exit 0;

sub usage {
	my ($code) = @_;
	my $msg = <<'USAGE';
usage: capability_compile.pl (jawncode) [--file PATH | --data TEXT | --setting NAME | stdin]
  --surface voice|guide|associate|peer|script   also print the offered set
  --level answers|act|full                      voice level (default full)
  --revealed                                    grant the fingerprint unlock
  --json                                        print the compiled IR as JSON
  --check                                       compile only; the exit status is the result
  -h, --help
USAGE
	print { $code ? *STDERR : *STDOUT } $msg;
	exit $code;
}
