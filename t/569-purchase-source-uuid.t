# tests-for: lib/JawnOS/Domain/Accounting.pm
# covers:    purchase_source_uuid_parent - the shared uuid prefix, the same
#            moment and account, the same account and total within the hour,
#            a second candidate at the winning rank, and no match.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

require "$FindBin::Bin/../lib/JawnOS/Domain/Accounting.pm";

no warnings 'redefine';
*subs::numeric_formatter = sub {
	my $v = shift;
	$v = 0 unless defined $v;
	$v =~ s/[^0-9.\-]//g;
	return $v;
};

sub row {
	my (%a) = @_;
	return {
		uuid => $a{'uuid'},
		timestamp => $a{'timestamp'} // '1000',
		account => $a{'account'} // 'cash',
		total => $a{'total'} // '10.00',
		amount => $a{'amount'} // $a{'total'} // '10.00',
	};
}

{
	my $p = row(uuid => 'tx1-abc', timestamp => '9999', account => 'other', total => '99');
	my $t = row(uuid => 'tx1');
	is(subs::purchase_source_uuid_parent($p, [$t])->{'uuid'}, 'tx1', 'the shared uuid prefix wins');
}

{
	my $p = row(uuid => 'p1', timestamp => '1000', account => 'cash', total => '10.00');
	my $t = row(uuid => 't1', timestamp => '1000', account => 'cash', total => '10.00');
	is(subs::purchase_source_uuid_parent($p, [$t])->{'uuid'}, 't1', 'the same moment and account links');
}

{
	my $p = row(uuid => 'p1', timestamp => '1000', account => 'cash', total => '10.00');
	my $t = row(uuid => 't1', timestamp => '1000', account => 'cash', total => '20.00');
	is(subs::purchase_source_uuid_parent($p, [$t])->{'uuid'}, 't1', 'a lone same-moment candidate still links');
}

{
	my $p = row(uuid => 'p1', timestamp => '1000000', account => 'cash', total => '10.00');
	my $t = row(uuid => 't1', timestamp => '1060000', account => 'cash', total => '10.00');
	is(subs::purchase_source_uuid_parent($p, [$t])->{'uuid'}, 't1', 'the same amount within the hour links');
}

{
	my $p = row(uuid => 'p1', timestamp => '1000', account => 'cash', total => '10.00');
	my $a = row(uuid => 't1', timestamp => '1000', account => 'cash', total => '10.00');
	my $b = row(uuid => 't2', timestamp => '1000', account => 'cash', total => '10.00');
	is(subs::purchase_source_uuid_parent($p, [$a, $b]), undef, 'two candidates at the winning rank are not guessed');
}

{
	my $p = row(uuid => 'p1', timestamp => '1000', account => 'cash', total => '10.00');
	my $same = row(uuid => 't1', timestamp => '1000', account => 'cash', total => '10.00');
	my $near = row(uuid => 't2', timestamp => '1060000', account => 'cash', total => '10.00');
	is(subs::purchase_source_uuid_parent($p, [$near, $same])->{'uuid'}, 't1', 'the same-moment match outranks the nearby one');
}

{
	my $p = row(uuid => 'p1', timestamp => '1000', account => 'cash', total => '10.00');
	my $t = row(uuid => 't1', timestamp => '1000', account => 'koho', total => '10.00');
	is(subs::purchase_source_uuid_parent($p, [$t]), undef, 'a different account is not a match');
}

{
	my $p = row(uuid => 'p1', timestamp => '1000', account => 'cash', total => '10.00');
	is(subs::purchase_source_uuid_parent($p, []), undef, 'no transaction means no link');
}

done_testing();
