# tests-for: lib/JawnOS/Controller/public_view_misc.pm lib/JawnOS/Manager/Part08.pm
# covers:    The sessionless /public_view/:type/:uuid/:cx_uuid route serves one
#           named document. `uuid=all` was the manager's whole-ledger listing and
#           an empty uuid matched nothing; neither may be served without a
#           session. The action refuses both (and a type that is not a paper),
#           and store_printer only reads the all-listing when an internal caller
#           sets allow_all. A named document still prints, and the public action
#           never sets allow_all.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require './lib/JawnOS/Manager/Part08.pm';
require './lib/JawnOS/Controller/public_view_misc.pm';

# --- the pure guards ---------------------------------------------------------
ok(!Manager::public_view_uuid_ok('all'), "'all' is not a public document uuid");
ok(!Manager::public_view_uuid_ok(''), 'an empty uuid is not a public document uuid');
ok(!Manager::public_view_uuid_ok(undef), 'a missing uuid is not a public document uuid');
ok(Manager::public_view_uuid_ok('doc-1'), 'a named uuid is allowed');

for my $type (qw(invoice quote sale receipt order)) {
	ok(Manager::public_view_type_ok($type), "$type is a public document");
}
ok(!Manager::public_view_type_ok('transaction'), 'an appointment type is not a public document');
ok(!Manager::public_view_type_ok('start'), 'a calendar type is not a public document');
ok(!Manager::public_view_type_ok(''), 'an empty type is refused');
ok(!Manager::public_view_type_ok(undef), 'a missing type is refused');

# --- the action refuses a ledger-wide or nameless link ----------------------
{
	package PublicViewActionController;
	sub new {
		my ($class, $stash) = @_;
		return bless { stash => $stash || {}, rendered => undef, status => undef }, $class;
	}
	sub stash { return $_[0]->{'stash'}{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = \%args;
		$self->{'status'} = $args{'status'};
		return 1;
	}
	package main;

	for my $case (
		[ 'uuid=all', { uuid => 'all', type => 'invoice', cx_uuid => 'cx-1' } ],
		[ 'an empty uuid', { uuid => '', type => 'invoice', cx_uuid => 'cx-1' } ],
		[ 'a non-document type', { uuid => 'doc-1', type => 'transaction', cx_uuid => 'cx-1' } ],
	) {
		my ($label, $stash) = @{$case};
		my $c = PublicViewActionController->new($stash);
		local *Manager::store_printer = sub { die "store_printer was reached for $label\n" };
		my $ok = eval { Manager::action_6221($c); 1 };
		ok($ok, "$label returns instead of dying");
		is($@, '', "$label does not reach store_printer");
		is($c->{'status'}, 404, "$label is refused with 404");
		ok(!exists $c->{'rendered'}{'registers'}, "$label selects no rows");
	}
}

# --- a named document still prints, and never sets allow_all ----------------
{
	my $c = PublicViewActionController->new({ uuid => 'doc-1', type => 'invoice', cx_uuid => 'cx-1' });
	my $seen;
	local *Manager::store_printer = sub { $seen = $_[0]; return { registers => [] } };
	Manager::action_6221($c);
	ok($seen, 'a named document is passed to store_printer');
	ok(!$seen->{'allow_all'}, 'the public action never asks for the all-listing');
	is($seen->{'public'}, 1, 'it is still marked public');
	is($seen->{'uuid'}, 'doc-1', 'and names the one document');
	is($c->{'rendered'}{'layout'}, 'public_view', 'and renders the public layout');
}

# --- store_printer itself will not read the all-listing without the flag -----
{
	package PublicViewRowSet;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class }
	sub hashes { return $_[0]->{'rows'} }

	package PublicViewTx;
	sub new { return bless {}, shift }
	sub local_address { return '127.0.0.1' }

	package PublicViewPrinterController;
	sub new { return bless {}, shift }
	sub tx { return PublicViewTx->new }

	package main;

	my @calls;
	local *subs::controller_builder = sub { return PublicViewPrinterController->new };
	local *subs::settings_grabber = sub { return {} };
	local *subs::setting_grabber = sub { return undef };
	local *subs::ago_calc = sub { return 0 };
	local *subs::crest_qr_png = sub { return '' };
	local *subs::db_query = sub { return PublicViewRowSet->new([ { domain => '' } ]) };
	local *subs::db_select = sub {
		my ($table, $columns, $where) = @_;
		push @calls, [ $table, { %{ $where || {} } } ];
		return PublicViewRowSet->new([ { app => 'CxPublic' } ]) if ($table || '') eq 'settings';
		return PublicViewRowSet->new([ {
			type => 'invoice', app => 'CxPublic', uuid => 'doc-1',
			timestamp => 1_800_000_000_000,
			data => '{"id":"INV-1","numbers":{"total":10,"balance":10}}',
		} ]);
	};
	local $Manager::config = {};

	@calls = ();
	my $paper = Manager::store_printer({ uuid => 'all', type => 'invoice', cx_uuid => 'cx-1', public => 1 });
	my @appt = grep { $_->[0] eq 'appointments' } @calls;
	is(scalar @appt, 0, 'store_printer reads no appointments for all without allow_all');
	is(scalar @{ $paper->{'registers'} }, 0, 'and the returned sheet holds no rows');

	@calls = ();
	$paper = Manager::store_printer({ uuid => 'all', type => 'invoice', cx_uuid => 'cx-1', allow_all => 1 });
	@appt = grep { $_->[0] eq 'appointments' } @calls;
	is(scalar @appt, 1, 'an internal caller with allow_all reads the all-listing');
	is_deeply($appt[0][1], { type => 'invoice', app => 'CxPublic' },
		'and the all query stays scoped to the type and the app');
}

done_testing();
