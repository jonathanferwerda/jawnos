# tests-for: lib/JawnOS/Domain/Budget.pm lib/JawnOS/Controller/manager_budget2.pm lib/JawnOS/Manager/Part29.pm
# covers:    The Budget spend read. A year/vendor total over the money ledger
#           includes a matching expense and answers 0 (not an accounts failure)
#           when nothing matches; a period or vendor the route cannot measure is
#           named instead of being silently treated as a month or as "every
#           vendor"; and the Guide's money tool reaches the read even when the
#           turn is scoped to another window, speaking a real refusal instead of
#           the generic "I could not read the accounts."

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Controller/manager_budget2.pm';
&subs::preload('father_time unformat_name');

# --------------------------------------------------------------- the ledger
# The ledger is stubbed, as other Budget tests do, so the fixture is explicit
# and does not depend on the sandbox seed's column set. The stub honours the
# window and the vendor key the route binds, so the route's own SQL and binds
# are what is under test.
my $inside  = ts(2026, 3, 15, 12, 0, 0);
my $outside = ts(2025, 6, 1, 12, 0, 0);
my @ledger = (
	{ total => 42.50, vendor => 'cigarettes', timestamp => $inside },
	{ total => 99.00, vendor => 'cigarettes', timestamp => $outside },
	{ total => 10.00, vendor => 'circle_k', timestamp => $inside },
);

package FakeRows;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { $_[0]->{'rows'} }
package main;

sub vendor_key {
	my ($vendor) = @_;
	my $key = lc($vendor // '');
	$key =~ s/[^[:alnum:]]//g;
	return $key;
}

# Read-only over the fixture: honour the [start, end] binds and the optional
# normalized vendor bind, exactly as the route's WHERE clause does.
sub stub_ledger {
	my ($sql, @binds) = @_;
	my ($start, $end) = @binds[0, 1];
	my $vendor_key = @binds > 2 ? $binds[2] : undef;
	my ($total, $count) = (0, 0);
	foreach my $row (@ledger) {
		next if $row->{'timestamp'} < $start || $row->{'timestamp'} > $end;
		next if defined $vendor_key && vendor_key($row->{'vendor'}) ne $vendor_key;
		$total += $row->{'total'};
		$count++;
	}
	return FakeRows->new([ { total => $total, count => $count } ]);
}

# ------------------------------------------------------------- the route
package FakeBudgetController;
sub new {
	my ($class, $params) = @_;
	return bless { params => $params || {}, out => undef }, $class;
}
sub param { my ($s, $k) = @_; return $s->{'params'}{$k} }
sub render {
	my ($s, %how) = @_;
	$s->{'out'} = $how{'json'};
	return;
}
package main;

sub run_spend {
	my (%params) = @_;
	my @queries;
	my $out;
	{
		no warnings 'redefine';
		local *subs::db_query = sub {
			my ($sql, @binds) = @_;
			push @queries, [ $sql, @binds ];
			return &stub_ledger($sql, @binds);
		};
		my $c = FakeBudgetController->new({ %params });
		Manager::action_22561($c);
		$out = $c->{'out'} || {};
	}
	$out->{'_query'} = $queries[-1];
	return $out;
}

# The query is the money ledger: only expense transactions in the window.
my $hit = run_spend(period => 'year', vendor => 'cigarettes',
	timestamp => ts(2026, 12, 20, 12, 0, 0));
my ($sql, @binds) = @{ $hit->{'_query'} || [] };
like($sql // '', qr/kind='money'/, 'the spend read asks the money ledger');
like($sql // '', qr/type='transaction'/, 'for transactions');
like($sql // '', qr/movement='expense'/, 'on the expense side');
like($sql // '', qr/lower\(vendor\)/, 'and narrows by the vendor');
is($binds[2] // '', 'cigarettes', 'binding the normalized vendor key');
is($hit->{'ok'}, 1, 'the spend summary answers');
is($hit->{'total'}, 42.50, 'the year/vendor total includes the 2026 spend');
is($hit->{'count'}, 1, 'and counts it once, not the older or other-vendor row');
is($hit->{'vendor'}, 'cigarettes', 'the answer names the vendor it narrowed to');

# A vendor with no spends is an answer of zero, not an accounts failure.
my $none = run_spend(period => 'year', vendor => 'groceries',
	timestamp => ts(2026, 12, 20, 12, 0, 0));
is($none->{'ok'}, 1, 'an unmatched vendor still answers');
is($none->{'total'}, 0, 'with zero spent');
is($none->{'count'}, 0, 'and no matching rows');

# The control: no vendor totals every in-window expense.
my $all = run_spend(period => 'year', timestamp => ts(2026, 12, 20, 12, 0, 0));
is($all->{'ok'}, 1, 'the control read answers');
is($all->{'total'}, 52.50, 'the year total counts both in-window expenses');
is($all->{'count'}, 2, 'and leaves out the one before the window');

# A period the route cannot measure is named, not treated as a month.
my $bad_period = run_spend(period => 'fortnight', vendor => 'cigarettes',
	timestamp => ts(2026, 12, 20, 12, 0, 0));
is($bad_period->{'ok'}, 0, 'an unknown period is refused');
like($bad_period->{'error'} // '', qr/period/i, 'the error names the period field');
like($bad_period->{'error'} // '', qr/fortnight/, 'and quotes the value given');
ok(!exists $bad_period->{'total'}, 'and returns no total to mistake for an answer');

# A vendor with no letter or number would empty its key and match every row, so
# it is refused by name instead of totalling the whole ledger.
my $bad_vendor = run_spend(period => 'year', vendor => '!!!',
	timestamp => ts(2026, 12, 20, 12, 0, 0));
is($bad_vendor->{'ok'}, 0, 'a vendor with no letters or numbers is refused');
like($bad_vendor->{'error'} // '', qr/vendor/i, 'the error names the vendor field');
ok(!exists $bad_vendor->{'total'}, 'and does not fall back to the whole ledger');

# ------------------------------------------------- the money branch
package FakeMoneyController;
sub new { bless {}, shift }
package main;

my @calls;
{
	no warnings 'redefine';
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		push @calls, { action => $action, opts => $opts };
		return { ok => 1, speech => 'You spent 42.50 at cigarettes this year.' };
	};
	@calls = ();
	my $out = Manager::guide_verb_execute(FakeMoneyController->new,
		{ action => 'money', mode => 'spend', period => 'year', vendor => 'cigarettes' },
		{ scope_app => 'configure' });
	is($out, 'You spent 42.50 at cigarettes this year.', 'the money tool speaks the spend answer');
	is($calls[-1]{action}{'app'}, 'budget', 'spend maps to the budget app');
	is($calls[-1]{action}{'do'}, 'spend_summary', 'and the spend summary action');
	is($calls[-1]{action}{'params'}{'period'}, 'year', 'it carries the period');
	is($calls[-1]{action}{'params'}{'vendor'}, 'cigarettes', 'and the vendor');
	is($calls[-1]{opts}{'scope_app'}, '', 'the window scope is cleared so a scoped turn still reads money');
}

# When the read genuinely refuses, its reason is spoken rather than being
# replaced by the generic accounts failure.
{
	no warnings 'redefine';
	local *Manager::app_action_execute = sub {
		return { ok => 0, error => 'I do not know the period "fortnight"' };
	};
	my $out = Manager::guide_verb_execute(FakeMoneyController->new,
		{ action => 'money', mode => 'spend', period => 'fortnight' },
		{ scope_app => 'configure' });
	like($out, qr/I do not know the period/, 'the real refusal reaches the person');
	unlike($out, qr/^I could not read the accounts\.$/, 'not the bare generic failure');
}

# The real app-action speech names the window the route actually used; it used
# to say "this month" for every period.
{
	my ($spend) = grep {
		($_->{'app'} // '') eq 'budget' && ($_->{'do'} // '') eq 'spend_summary'
	} @gb::app_actions;
	ok($spend && ref $spend->{'speech'} eq 'CODE', 'the spend action carries its speech');
	is($spend->{'speech'}->({ period => 'this_year', total => 42.50, vendor => 'cigarettes' }, {}),
		'You spent 42.50 at cigarettes this year.', 'the speech names this year');
	is($spend->{'speech'}->({ period => 'month', total => 42.50 }, {}),
		'You spent 42.50 this month.', 'and still names this month');
}

done_testing();
