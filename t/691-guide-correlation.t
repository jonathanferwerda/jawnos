# tests-for: lib/JawnOS/Domain/Appointment2.pm lib/JawnOS/Domain/Loader.pm
# covers:    The Guide's correlation read. Two apps with shared daily history are
#           correlated at the best small lag and spoken as a sentence; a pair
#           with too little shared history says so; the episode scan answers when
#           the daily series is too sparse. A private app is named as private,
#           never denied as "no data", and the helper is registered in the
#           domain loader so the guide can call it by name.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require 'JawnOS/Domain/Appointment2.pm';
require 'JawnOS/Domain/Loader.pm';

# Load the modules that define these before the locals replace them.
&subs::preload($_) for qw(
	rightNow unformat_name format_name app_private_now private_reachable_now
	private_revealed db_query appointment_rollup evaluation_context_scan
);

ok(&subs::provides('guide_correlation'), 'the helper is in the domain loader');

package FakeRows;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { $_[0]->{'rows'} }
package main;

my $NOW = ts(2026, 6, 15, 12, 0, 0);
local *subs::rightNow = sub { $NOW };
local *subs::private_reachable_now = sub { return 1 };
local *subs::private_revealed = sub { return 1 };
local *subs::app_private_now = sub { return 0 };
local *subs::db_query = sub {
	my ($sql, @binds) = @_;
	# The stored key is singular: a plural "cigarettes" resolves to "cigarette".
	my $app = defined $binds[0] ? $binds[0] : '';
	return FakeRows->new([ { n => ($app =~ /s$/ ? 0 : 1) } ]);
};

# Thirty days that move together: the same count on every day.
my @days = map { sprintf('day%02d', $_) } 0 .. 29;
my %series = map { $days[$_] => ($_ % 3) } 0 .. 29;
my %other = %series;
local *subs::appointment_rollup = sub {
	my ($app, $since) = @_;
	my %daily = $app eq 'eczema' ? %series : %other;
	return { daily => { $app => \%daily } };
};
local *subs::evaluation_context_scan = sub { return [] };

my $r = &subs::guide_correlation('eczema', 'cigarettes');
ok($r && $r->{'ok'}, 'a pair with shared history answers');
like($r->{'text'}, qr/eczema/i, 'the sentence names the first app');
like($r->{'text'}, qr/cigarette/i, 'and the resolved second app (plural read singular)');
like($r->{'text'}, qr/r = 1\.00/, 'with the correlation it read');
like($r->{'text'}, qr/rise and fall together/, 'and a plain reading of the direction');

# --- a private app is named as private -------------------------------------
{
	local *subs::app_private_now = sub { return $_[0] eq 'eczema' ? 1 : 0 };
	local *subs::private_reachable_now = sub { return 0 };
	my $p = &subs::guide_correlation('eczema', 'cigarette');
	is($p->{'ok'}, 0, 'a locked private app is not read');
	like($p->{'text'}, qr/private/, 'the refusal says the app is private');
	unlike($p->{'text'}, qr/no data|no health|do not have data/i,
		'and never claims the house has no data');
}

# --- too little shared history ---------------------------------------------
{
	local *subs::appointment_rollup = sub { return { daily => {} } };
	local *subs::evaluation_context_scan = sub { return [] };
	my $n = &subs::guide_correlation('snow', 'rain');
	is($n->{'ok'}, 0, 'a pair with no shared history does not invent a correlation');
	like($n->{'text'}, qr/not have enough shared history/,
		'and says it cannot compare them yet');
}

# --- the episode scan answers a sparse daily series ------------------------
{
	local *subs::appointment_rollup = sub { return { daily => {} } };
	local *subs::evaluation_context_scan = sub {
		return [ { app => 'cigarette', hits => 6, of => 10, lift => '2.5', offset_minutes => '4' } ];
	};
	my $c = &subs::guide_correlation('eczema', 'cigarettes');
	ok($c->{'ok'}, 'the episode scan answers when the daily series cannot');
	like($c->{'text'}, qr/2\.5 times more often than chance/,
		'and states the lift over chance');
}

done_testing();
