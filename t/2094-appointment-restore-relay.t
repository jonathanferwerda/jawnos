# tests-for: lib/JawnOS/Domain/Generate.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Records2.pm lib/JawnOS/Manager/Part14.pm
# covers:    a restored appointment (undo log or records recovery) rebuilds its
#           default model/option sessions; the helper fills only fields the
#           snapshot left empty and skips non-session rows; a gallery_appts
#           appointment relays through the priority queue, including its played
#           announcement

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require 'JawnOS/Domain/Generate.pm';
require 'JawnOS/Domain/Records2.pm';
require 'JawnOS/Manager/Part29.pm';

my $root = "$FindBin::Bin/..";

# ------------------------------------------------------- the restore helper
my (@maker_calls, @updates);
{
	no warnings 'redefine';
	local *subs::unformat_name = sub { my ($name) = @_; $name //= ''; $name =~ s/[^A-Za-z0-9]+/_/g; return lc $name };
	local *subs::settings_grabber = sub { return { project => 'p' } };
	local *subs::db_update = sub {
		my ($table, $set, $where) = @_;
		push @updates, { table => $table, set => { %{$set} }, where => { %{$where} } };
		return 1;
	};
	local *subs::usual_appointment_maker = sub {
		my ($data, $settings) = @_;
		push @maker_calls, { data => { %{$data} }, settings => { %{$settings || {}} } };
		return (
			{ unit => 'tsp', quantity => 2, manufacturer => 'Acme' },
			[],
			'{"name":"liquid_soap","uuid":"model-soap"}',
			'[{"name":"liquid_soap","uuid":"option-soap"}]',
		);
	};

	@maker_calls = (); @updates = ();
	ok(subs::appointment_defaults_restore({
		app => 'Wash Hands', uuid => 'r1', type => 'start',
		timestamp => 1000, duration => -5000,
	}), 'a restored start row asks the maker for defaults');
	is(scalar @maker_calls, 1, 'the maker runs once');
	is($maker_calls[0]{'data'}{'app'}, 'wash_hands', 'under the unformatted app key');
	is($maker_calls[0]{'data'}{'uuid'}, 'r1', 'against the restored row');
	is($maker_calls[0]{'data'}{'type'}, 'start', 'as the restored kind');
	is(scalar @updates, 1, 'the row takes the defaults on its details list');
	is($updates[0]{'where'}{'uuid'}, 'r1', 'the update names the restored row');
	like($updates[0]{'set'}{'model'}, qr/liquid_soap/, 'with the default model');
	like($updates[0]{'set'}{'options'}, qr/liquid_soap/, 'and the default option');
	is($updates[0]{'set'}{'unit'}, 'tsp', 'and fills an empty unit');
	is($updates[0]{'set'}{'quantity'}, 2, 'and an empty quantity');

	# A hand-picked model/options in the snapshot survive: only the empty
	# fields are filled.
	@maker_calls = (); @updates = ();
	subs::appointment_defaults_restore({
		app => 'wash_hands', uuid => 'r2', type => 'stop',
		timestamp => 2000, duration => -5000,
		model => '{"name":"hand_picked"}', options => '[{"name":"hand_picked"}]',
		unit => 'mL',
	});
	is(scalar @maker_calls, 1, 'a stop row still asks for its defaults');
	ok(!exists $updates[0]{'set'}{'model'}, 'the snapshot model is kept');
	ok(!exists $updates[0]{'set'}{'options'}, 'the snapshot options are kept');
	ok(!exists $updates[0]{'set'}{'unit'}, 'the snapshot unit is kept');
	is($updates[0]{'set'}{'quantity'}, 2, 'an empty quantity is still filled');

	# A non-session row carries no default sessions.
	@maker_calls = (); @updates = ();
	subs::appointment_defaults_restore({
		app => 'wine', uuid => 'r3', type => 'measure', timestamp => 3000,
	});
	is(scalar @maker_calls, 0, 'a measure row does not ask the maker');
	is(scalar @updates, 0, 'and changes nothing');
}

# ---------------------------------------------------------- undo log restore
{
	package RestoreRows;
	sub new { my ($class, $row) = @_; return bless { row => $row }, $class }
	sub hash { return $_[0]->{'row'} }
	sub hashes { my $r = $_[0]->{'row'}; return $r ? [ $r ] : [] }

	package main;
	my (@inserted, @updated, @restore_calls);
	my $current;
	{
		no warnings 'redefine';
		local *subs::rightNow = sub { return 9_000 };
		local *subs::db_select = sub {
			my ($table) = @_;
			return RestoreRows->new(($table // '') eq 'appointments' ? $current : undef);
		};
		local *subs::db_insert = sub {
			my ($table, $row) = @_;
			push @inserted, { %{$row} } if ($table // '') eq 'appointments';
			return 1;
		};
		local *subs::db_update = sub {
			my ($table, $set, $where) = @_;
			push @updated, { set => { %{$set} }, where => { %{$where} } } if ($table // '') eq 'appointments';
			return 1;
		};
		local *subs::format_name = sub { return $_[0] };
		local *subs::appt_toggle_checker = sub { return 1 };
		local *Manager::guide_refresh_app = sub { return 1 };
		local *subs::appointment_defaults_restore = sub {
			my ($row) = @_;
			push @restore_calls, { %{$row} };
			return 1;
		};

		my $before = {
			uuid => 'log1', app => 'wash_hands', type => 'start', timestamp => 1000,
			duration => -5000, seen => 'yes', server_time => 1000,
		};
		$current = undef;
		my $r = Manager::appointment_log_apply({
			uuid => 'entry1', appointment_uuid => 'log1', app => 'wash_hands',
			before => Mojo::JSON::encode_json($before),
		}, { no_log => 1 });
		ok($r->{'ok'}, 'undoing a delete succeeds');
		is(scalar @inserted, 1, 'the row is re-inserted');
		is(scalar @restore_calls, 1, 'and the default restore runs for it');
		is($restore_calls[0]{'uuid'}, 'log1', 'against the restored row');
		is($restore_calls[0]{'type'}, 'start', 'with its restored type');
		is($restore_calls[0]{'app'}, 'wash_hands', 'and its restored app');

		@inserted = (); @updated = (); @restore_calls = ();
		$current = {
			uuid => 'log1', app => 'wash_hands', type => 'stop',
			timestamp => 1000, duration => -5000, seen => 'yes',
		};
		$r = Manager::appointment_log_apply({
			uuid => 'entry1', appointment_uuid => 'log1', app => 'wash_hands',
			before => Mojo::JSON::encode_json($before),
		}, { no_log => 1 });
		ok($r->{'ok'}, 'undoing a change succeeds');
		is(scalar @updated, 1, 'the fields are put back');
		is(scalar @restore_calls, 1, 'and the default restore runs for the restored row too');
		is($restore_calls[0]{'type'}, 'start', 'with the before side kind');
	}
}

# ------------------------------------------------------- records recovery
{
	package RecoverRows;
	sub new { my ($class, $row) = @_; return bless { row => $row }, $class }
	sub hash { return $_[0]->{'row'} }
	sub hashes { my $r = $_[0]->{'row'}; return $r ? [ $r ] : [] }

	package main;
	my (@inserted, @updated, @restore_calls, @order);
	my $live;
	{
		no warnings 'redefine';
		local *subs::rightNow = sub { return 9_000 };
		local *subs::db_select = sub {
			my ($table) = @_;
			return RecoverRows->new(($table // '') eq 'appointments' ? $live : undef);
		};
		local *subs::db_insert = sub {
			my ($table, $row) = @_;
			push @inserted, { %{$row} } if ($table // '') eq 'appointments';
			push @order, 'insert';
			return 1;
		};
		local *subs::db_update = sub {
			my ($table, $set, $where) = @_;
			push @updated, { set => { %{$set} }, where => { %{$where} } } if ($table // '') eq 'appointments';
			return 1;
		};
		local *subs::records_exempt_add = sub { return 1 };
		local *subs::records_exempt = sub { return {} };
		local *subs::appointment_defaults_restore = sub {
			my ($row) = @_;
			push @restore_calls, { %{$row} };
			push @order, 'restore';
			return 1;
		};
		my $old = {
			uuid => 'rec1', app => 'sleep', type => 'start', timestamp => 1000,
			duration => -5000, model => '{"name":"pillow"}',
		};

		$live = undef;
		my $res = subs::records_recover_apply({
			candidates => [ { status => 'missing', app => 'sleep', named => 1, old_row => $old } ],
		}, { any => 1 });
		is($res->{'reinstated'}, 1, 'a dropped row is reinstated');
		is(scalar @inserted, 1, 'the old row is inserted');
		ok(!exists $inserted[0]{'rowid'}, 'without its rowid');
		is(scalar @restore_calls, 1, 'the default restore runs after the reinsert');
		is_deeply(\@order, [ 'insert', 'restore' ], 'in that order, so the row is there for the maker');
		is($restore_calls[0]{'uuid'}, 'rec1', 'against the reinstated row');
		is($restore_calls[0]{'app'}, 'sleep', 'under its app');

		@inserted = (); @updated = (); @restore_calls = (); @order = ();
		$live = { uuid => 'rec1', app => 'sleep', type => 'stop', stop_timestamp => 2000 };
		$res = subs::records_recover_apply({
			candidates => [ { status => 'shortened', app => 'sleep', named => 1, old_row => $old } ],
		}, { any => 1 });
		is($res->{'restored'}, 1, 'a shortened row is restored');
		is(scalar @updated, 1, 'its end is written back');
		is(scalar @restore_calls, 1, 'and the defaults restore runs for the live row');
		is($restore_calls[0]{'uuid'}, 'rec1', 'with the row identity');
	}
}

# ------------------------------------------- gallery_appts relay priority
my $part14 = read_file("$root/lib/JawnOS/Manager/Part14.pm");
my ($played_branch) = $part14 =~ /(if \(\(\(\$type \/\/ ''\) eq 'played'\).*?\n\t\})/s;
ok($played_branch, 'the played announcement branch is one block');
like($played_branch // '', qr/&subs::subprocessor\(sub \{[\s\S]*?&remote_relay_request\(\$c, \$relay_params\);[\s\S]*?return \$returner;/,
	'the played announcement relays to the peers before its early return');
like($part14, qr/my \$gallery_appt = \(\(\$c->param\('account'\) \/\/ ''\) eq 'gallery'\) \? 1 : 0;/,
	'the reset names the gallery appointment case');
like($part14, qr/\$relay_params->\{'relay_key'\} = '__president\/gallery_appts' if \$gallery_appt;/,
	'and gives it the priority relay key so an away peer holds it on the relay queue');
# The gallery_appts gate governs only this machine's own Music press: a relayed
# copy (dissemination / targeted remoted / relay_id / source_signatorial) is
# another machine's play and must be mirrored even when this machine's
# device-class row says off (the phone's mobile row is off while the house row is on).
my ($gallery_gate) = $part14 =~ /(my \$gallery_relayed = .*?return \{ 'cv' => 'inapplicable' \};\n\t\})/s;
ok($gallery_gate, 'the gallery_appts gate is one block');
like($gallery_gate // '', qr/\$c->param\('remoted'\)/, 'a targeted relay is recognised as relayed');
like($gallery_gate // '', qr/\$c->param\('dissemination'\)/, 'a disseminated relay is recognised as relayed');
like($gallery_gate // '', qr/\$c->param\('relay_id'\)/, 'a gossip relay is recognised as relayed');
like($gallery_gate // '', qr/\$c->param\('source_signatorial'\)/, 'a peer-signed relay is recognised as relayed');
like($gallery_gate // '', qr/if \(!\$gallery_relayed &&/, 'and only a local press is refused when the setting is off');

done_testing();
