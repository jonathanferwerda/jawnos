# tests-for: perl/crew.pl
# covers:    A fan-out reaches every able peer in parallel when fork is
#            available, and falls back to one-at-a-time without it.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
require "$root/perl/crew.pl";
require JawnOS::Platform;

my $crew = read_file("$root/perl/crew.pl");
like($crew, qr/^sub _dispatch_peer\b/m, 'one peer turn is its own helper');
like($crew, qr/fork\(\)/, 'the fan-out forks a worker per peer');
like($crew, qr/waitpid\(\$pid/, 'and waits for each worker');
like($crew, qr/tempfile\('jawnos-fanout-/, 'each worker hands its answer back through a temp file');
like($crew, qr/JawnOS::Platform::use_fork/, 'a house without fork keeps the sequential path');
like($crew, qr/^sub dispatch_each\b/m, 'the fan-out entry point is still there');

{ package FanRows;
	sub new { my ($class, @rows) = @_; return bless { rows => \@rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
}

my @adverts = (
	{ signatorial => 'S1', abilities => { hostname => 'one', ollama => 1, tools => {}, cores => 4, load1 => 0 } },
	{ signatorial => 'S2', abilities => { hostname => 'two', ollama => 1, tools => {}, cores => 4, load1 => 0 } },
);

my $call = sub {
	my ($fork) = @_;
	no warnings 'redefine';
	local *crew::abilities = sub {
		return { hostname => 'dev', ollama => 0, tools => {}, cores => 4, load1 => 0 };
	};
	local *crew::advert_list = sub { return [ @adverts ] };
	local *subs::db_select = sub {
		my ($table) = @_;
		die "unexpected db_select($table)" unless $table eq 'remote_machines';
		return FanRows->new(
			{ signatorial => 'S1', hostname => 'one', manager => 'https://one' },
			{ signatorial => 'S2', hostname => 'two', manager => 'https://two' },
		);
	};
	local *crew::_dispatch_peer = sub {
		my ($rm) = @_;
		return {
			signatorial => $rm->{'signatorial'},
			hostname    => $rm->{'hostname'},
			local       => 0,
			ok          => 1,
			result      => { model => 'smollm2:135m', host => $rm->{'hostname'} },
		};
	};
	local *JawnOS::Platform::use_fork = sub { $fork ? 1 : 0 };
	return crew::dispatch_each('ollama.rm', { model => 'smollm2:135m' });
};

my $parallel = $call->(1);
is($parallel->{'ok'}, 1, 'the forked fan-out answers');
is(scalar @{ $parallel->{'results'} }, 2, 'with one row for each able peer');
is_deeply([ sort map { $_->{'hostname'} } @{ $parallel->{'results'} } ], [ 'one', 'two' ],
	'both peers are represented');
for my $row ( @{ $parallel->{'results'} } ) {
	ok($row->{'ok'}, $row->{'hostname'} . ' answered');
	is($row->{'result'}{'model'}, 'smollm2:135m', 'and carried the model back');
}

my $sequential = $call->(0);
is($sequential->{'ok'}, 1, 'the no-fork fallback answers');
is_deeply([ sort map { $_->{'hostname'} } @{ $sequential->{'results'} } ], [ 'one', 'two' ],
	'and reaches the same peers');

done_testing();
