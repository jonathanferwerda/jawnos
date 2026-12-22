# tests-for: lib/JawnOS/Domain/Generate.pm lib/JawnOS/Manager/Part14.pm lib/JawnOS/Manager/Part32.pm lib/JawnOS/Controller/manager_store.pm lib/JawnOS/Controller/manager_store2.pm templates/apps/transaction/options.html.ep
# covers:    a model/option child started under, or deleted from, a parent keeps that parent's model/options list in step; a child added to an ended record brings its own defaults closed over the same span; a cyclic catalogue is cut at the ancestor

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use Mojo::SQLite;

require JawnOS::Domain::Calendar;
require JawnOS::Domain::Generate;
require JawnOS::Manager::Part01;
require JawnOS::Manager::Part20;

# A parent appointment's model and options columns are the list its details
# view reads; source_uuid is only the link to the child session. A manually
# started app that attaches to a running parent must appear in that list, and
# deleting the child must take the entry with it. The helpers touch only an
# entry whose name is the child's app, so the other users of source_uuid (a
# purchase to its transaction, the two legs of a transfer, a browser tab) are
# left alone.

my ($fh, $dbfile) = tempfile('jawnos-source-follow-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (
	app text, uuid text, type text, timestamp text, server_time text,
	source_uuid text, source text, model text, options text, seen text, stop_seen text,
	stop_timestamp text, duration text, app_uuid text, ost text,
	unit text, quantity text, project text, manufacturer text,
	device text, warranty text, pos text
)');
$db->query('create table settings (
	id integer primary key autoincrement,
	app text, setting text, value text, device text, subsetting text,
	server_time text, timestamp text, uuid text, ost text, browser_tab_id text
)');
foreach my $catalog ( qw/model option/ ) {
	$db->query("create table $catalog (
		app text, name text, uuid text, quantity text, unit text,
		delay_start text, delay_stop text, def text, save_app text
	)");
}
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};

{
	no warnings 'redefine';
	local *Websocket::send = sub { return 1 };
	local *subs::source_header_printer = sub { return 1 };
	local *subs::construct_uuid = sub { return 'test-app-uuid' };
	local *subs::log_writer = sub { diag('log_writer: ' . ($_[0] // '')); return 1 };
	local *Manager::budget_runner = sub { return 1 };

	my $now    = 1_800_000_000_000;
	my $parent = 'parent-uuid-test';
	my $child  = 'child-uuid-test';
	$db->insert('appointments', {
		app         => 'dinner-test',
		uuid        => $parent,
		type        => 'start',
		timestamp   => $now - 60_000,
		server_time => $now - 60_000,
		seen        => 'yes',
		model       => '{"uuid":"model-a","name":"wine-test","quantity":1,"unit":"glass"}',
		options     => '[{"uuid":"option-a","name":"side-test","quantity":1,"unit":"plate"}]',
	});
	$db->insert('appointments', {
		app          => 'wine-test',
		uuid         => $child,
		type         => 'start',
		timestamp    => $now - 30_000,
		server_time  => $now - 30_000,
		source_uuid  => $parent,
	});

	# deleting the child leaves the parent's list
	ok(&subs::source_model_option_remove($parent, 'wine-test', $child, 'start'), 'the delete finds the parent');
	my $row = $db->query('select * from appointments where uuid = ?', $parent)->hash;
	is($row->{'model'}, undef, 'the model entry is gone');
	like($row->{'options'}, qr/side-test/, 'the other option is untouched');

	# a second live child of the same app holds the entry in place
	$db->query('update appointments set model = ? where uuid = ?',
		'{"uuid":"model-a","name":"wine-test"}', $parent);
	$db->insert('appointments', {
		app         => 'wine-test',
		uuid        => 'twin-child-test',
		type        => 'start',
		timestamp   => $now,
		server_time => $now,
		source_uuid => $parent,
	});
	ok(&subs::source_model_option_remove($parent, 'wine-test', $child, 'start'), 'the parent is still there');
	$row = $db->query('select * from appointments where uuid = ?', $parent)->hash;
	like($row->{'model'}, qr/wine-test/, 'the entry stays while a live child of that app remains');

	# starting an app that is an option of a running parent adds it
	ok(&subs::source_model_option_add($parent, 'option', {
		uuid => 'option-b', name => 'side-test', timestamp => $now, quantity => 2, unit => 'plate',
	}), 'the start finds the parent');
	$row = $db->query('select * from appointments where uuid = ?', $parent)->hash;
	my @side = grep { ($_->{'name'} // '') eq 'side-test' && ($_->{'uuid'} // '') eq 'option-b' }
		@{ decode_json($row->{'options'}) };
	is(scalar @side, 1, 'the started option is in the parent list');

	# the same catalog entry twice is still one row
	&subs::source_model_option_add($parent, 'option', {
		uuid => 'option-b', name => 'side-test', timestamp => $now, quantity => 2, unit => 'plate',
	});
	$row = $db->query('select * from appointments where uuid = ?', $parent)->hash;
	@side = grep { ($_->{'name'} // '') eq 'side-test' && ($_->{'uuid'} // '') eq 'option-b' }
		@{ decode_json($row->{'options'}) };
	is(scalar @side, 1, 'adding the same option twice keeps one entry');

	# a start that names a model replaces the parent's single model
	ok(&subs::source_model_option_add($parent, 'model', {
		uuid => 'model-b', name => 'wine-test', timestamp => $now, quantity => 2, unit => 'bottle',
	}), 'the started model finds the parent');
	$row = $db->query('select * from appointments where uuid = ?', $parent)->hash;
	my $model = decode_json($row->{'model'});
	is($model->{'uuid'}, 'model-b', 'the parent now names the running model');

	# adding a model/option to an appointment that has already ended writes a
	# closed record over the parent's span
	my $tea = 'tea-uuid-test';
	$db->insert('appointments', {
		app            => 'tea-test',
		uuid           => $tea,
		type           => 'stop',
		timestamp      => $now - 600_000,
		stop_timestamp => $now - 300_000,
		duration       => -300_000,
		server_time    => $now - 300_000,
		seen           => 'yes',
		stop_seen      => 'yes',
		options        => '[]',
	});
	# The child app owns defaults of its own. The open path starts them in
	# appointment_writer; the closed path must write the same tree over the
	# parent's span instead of writing only the child.
	$db->insert('model', {
		app => 'cream-test', name => 'sugar-test', uuid => 'model-sugar',
		def => 'on', save_app => 'on', quantity => 2, unit => 'spoon',
	});
	$db->insert('option', {
		app => 'cream-test', name => 'biscuit-test', uuid => 'option-biscuit',
		def => 'on', save_app => '', quantity => 1, unit => 'each',
	});
	&subs::source_appt_writer(
		{ name => 'cream-test', unit => 'splash', quantity => 1, characteristics => '[]' },
		{ app => 'tea-test', uuid => $tea, type => 'stop', duration => -300_000, timestamp => $now - 600_000 },
		'option'
	);
	my $cream = $db->query('select * from appointments where app = ?', 'cream-test')->hash;
	ok($cream && $cream->{'uuid'}, 'an option added to a stopped appointment is written');
	is($cream->{'type'}, 'stop', 'as a closed record');
	is(int($cream->{'timestamp'}), $now - 600_000, 'beginning with the parent');
	is(int($cream->{'stop_timestamp'}), $now - 300_000, 'and ending with it');
	is(int($cream->{'duration'}), -300_000, 'over the parent duration');
	is( $cream->{'source_uuid'}, $tea, 'linked to the parent' );
	is( $cream->{'source'}, 'default', 'and says an option, not the person, started it' );

	my $cream_model = decode_json($cream->{'model'}) || {};
	is($cream_model->{'uuid'}, 'model-sugar', 'the child names its own default model');
	my @cream_options = @{ decode_json($cream->{'options'}) || [] };
	ok((grep { ($_->{'uuid'} // '') eq 'option-biscuit' } @cream_options),
		'and carries its own default option');
	my $sugar = $db->query('select * from appointments where app = ?', 'sugar-test')->hash;
	ok($sugar && $sugar->{'uuid'}, 'the default model is written beneath the retroactive child');
	is($sugar->{'source_uuid'}, $cream->{'uuid'}, 'linked to the child, not the parent');
	is($sugar->{'type'}, 'stop', 'closed over the same span');
	is(int($sugar->{'timestamp'}), $now - 600_000, 'beginning with the parent');
	is(int($sugar->{'stop_timestamp'}), $now - 300_000, 'and ending with it');

	# A model or option the person chose by hand is their own step, so the child
	# names the manual origin and the clothesline can learn it. Its own default
	# characteristics are still defaults, not the person's hand.
	my $manual_tea = 'tea-uuid-manual';
	$db->insert('appointments', {
		app => 'tea-test', uuid => $manual_tea, type => 'stop', timestamp => $now - 800_000,
		stop_timestamp => $now - 500_000, duration => -300_000,
		server_time => $now - 500_000, seen => 'yes', stop_seen => 'yes',
	});
	&subs::source_appt_writer(
		{ name => 'manual-cream-test', unit => 'splash', quantity => 1,
		  characteristics => encode_json([ { name => 'manual-sugar-test', value => 1, unit => 'spoon', save_appt => 'on' } ]) },
		{ app => 'tea-test', uuid => $manual_tea, type => 'stop', duration => -300_000,
		  timestamp => $now - 800_000, source => 'manual' },
		'option'
	);
	my $picked = $db->query('select * from appointments where app = ?', 'manual-cream-test')->hash;
	ok($picked && $picked->{'uuid'}, 'a hand-picked option is written');
	is($picked->{'source'}, 'manual', 'and says the person chose it');
	my $picked_default = $db->query('select * from appointments where app = ?', 'manual-sugar-test')->hash;
	is($picked_default->{'source'}, 'default', 'while its own default characteristic stays a default');
	# A parent row already carrying its own origin (an internet session, say) does
	# not hand that origin to a child the catalogue started for it.
	&subs::source_appt_writer(
		{ name => 'parent-cream-test', unit => 'splash', quantity => 1, characteristics => '[]' },
		{ app => 'tea-test', uuid => $manual_tea, type => 'stop', duration => -300_000,
		  timestamp => $now - 800_000, source => 'internet' },
		'option'
	);
	my $inherited = $db->query('select * from appointments where app = ?', 'parent-cream-test')->hash;
	is($inherited->{'source'}, 'default', "a parent row's own origin never becomes the child's");

	# A default model the catalogue starts for a session begun by hand is the
	# session's step, not the person's. The press's `manual` origin used to ride
	# into the child, so the clothesline learned programming's own vibe_coding
	# every time it started. The default chain now drops that origin and the
	# child says default.
	$db->insert('model', {
		app => 'prog-test', name => 'vibe-test', uuid => 'model-vibe',
		def => 'on', save_app => 'on', quantity => 1, unit => 'session',
	});
	my $manual_start = 'prog-parent-manual';
	$db->insert('appointments', {
		app => 'prog-test', uuid => $manual_start, type => 'stop',
		timestamp => $now - 300_000, stop_timestamp => $now, duration => -300_000,
		server_time => $now, seen => 'yes', stop_seen => 'yes',
	});
	&subs::usual_appointment_maker(
		{ app => 'prog-test', uuid => $manual_start, type => 'stop', timestamp => $now - 300_000,
		  duration => -300_000, source => 'manual' },
		{}
	);
	my $vibe = $db->query('select * from appointments where app = ?', 'vibe-test')->hash;
	ok($vibe && $vibe->{'uuid'}, 'a default model child of a hand-started session is written');
	is($vibe->{'source'}, 'default', 'and it is the session\'s step, not the person\'s');

	# A non-session row sharing source_uuid and the app name (a purchase, a
	# transfer leg or a browser tab) is not the parent's model session and must
	# not suppress the default child.
	$db->insert('model', {
		app => 'share-test', name => 'share-child-test', uuid => 'model-share',
		def => 'on', save_app => 'on', quantity => 1, unit => 'x',
	});
	my $share_parent = 'share-parent';
	$db->insert('appointments', {
		app => 'share-test', uuid => $share_parent, type => 'stop',
		timestamp => $now - 400_000, stop_timestamp => $now - 100_000, duration => -300_000,
		server_time => $now - 100_000, seen => 'yes', stop_seen => 'yes',
	});
	$db->insert('appointments', {
		app => 'share-child-test', uuid => 'purchase-share', type => 'purchase',
		timestamp => $now - 300_000, server_time => $now - 300_000, source_uuid => $share_parent,
	});
	&subs::usual_appointment_maker(
		{ app => 'share-test', uuid => $share_parent, type => 'stop', timestamp => $now - 400_000,
		  duration => -300_000 },
		{}
	);
	my $share_default = $db->query('select * from appointments where app = ? and source_uuid = ? and type = ?', 'share-child-test', $share_parent, 'stop')->hash;
	ok($share_default && $share_default->{'uuid'},
		'a non-session child sharing source_uuid does not suppress the default');

	# A row restored from an undo log or records recovery runs the same helper
	# against the row it put back; a missing default child is re-created and the
	# row takes the model/options on its details list.
	$db->insert('model', {
		app => 'restore-test', name => 'restore-child-test', uuid => 'model-restore',
		def => 'on', save_app => 'on', quantity => 1, unit => 'x',
	});
	my $restore_parent = 'restore-parent';
	$db->insert('appointments', {
		app => 'restore-test', uuid => $restore_parent, type => 'stop',
		timestamp => $now - 400_000, stop_timestamp => $now - 100_000, duration => -300_000,
		server_time => $now - 100_000, seen => 'yes', stop_seen => 'yes',
	});
	ok(&subs::appointment_defaults_restore({
		app => 'restore-test', uuid => $restore_parent, type => 'stop',
		timestamp => $now - 400_000, duration => -300_000,
	}), 'the restore helper handles a restored stop row');
	my $restore_child = $db->query('select * from appointments where app = ? and source_uuid = ?', 'restore-child-test', $restore_parent)->hash;
	ok($restore_child && $restore_child->{'uuid'}, 'a missing default child is written back');
	is($restore_child->{'type'}, 'stop', 'closed over the restored span');
	my $restore_row = $db->query('select * from appointments where uuid = ?', $restore_parent)->hash;
	like($restore_row->{'model'} // '', qr/restore-child-test/, 'the restored row names its default model');

	# The child's app key is unformatted: an option named `Cream Test` writes the
	# existing `cream_test` app, and the recursion check looks there too.
	my $tea_cap = 'tea-uuid-capital';
	$db->insert('appointments', {
		app => 'tea-test', uuid => $tea_cap, type => 'stop', timestamp => $now - 700_000,
		server_time => $now - 400_000, seen => 'yes', stop_seen => 'yes',
	});
	&subs::source_appt_writer(
		{ name => 'Cream Test', unit => 'splash', quantity => 1, characteristics => '[]' },
		{ app => 'tea-test', uuid => $tea_cap, type => 'stop', duration => -300_000, timestamp => $now - 700_000 },
		'option'
	);
	my $capital = $db->query('select * from appointments where source_uuid = ? and app = ?', $tea_cap, 'cream_test')->hash;
	ok($capital && $capital->{'uuid'}, 'a capitalized option name writes the unformatted app');
	my $raw = $db->query('select * from appointments where source_uuid = ? and app = ?', $tea_cap, 'Cream Test')->hash;
	ok(!$raw, 'and not a second app under the raw name');

	# a purchase whose item matches a model keeps that model: it shared
	# source_uuid and the name, but it is not the parent's model session
	my $txn = 'transaction-uuid-test';
	$db->insert('appointments', {
		app         => 'store-test',
		uuid        => $txn,
		type        => 'transaction',
		timestamp   => $now,
		server_time => $now,
		model       => '{"uuid":"model-banana","name":"banana-test"}',
	});
	$db->insert('appointments', {
		app         => 'banana-test',
		uuid        => 'purchase-child-test',
		type        => 'purchase',
		timestamp   => $now,
		server_time => $now,
		source_uuid => $txn,
	});
	&subs::source_model_option_remove($txn, 'banana-test', 'purchase-child-test', 'purchase');
	$row = $db->query('select * from appointments where uuid = ?', $txn)->hash;
	like($row->{'model'}, qr/banana-test/, 'a purchase child does not clear the transaction model');

	# A catalogue name is shared by every app that offers it. Starting
	# programming by hand while laydown runs must attach to laydown, even when
	# the same option is catalogued for apps with no session at all - that is
	# the case that cleared the running parent and left the child unlinked.
	my $laydown = 'laydown-uuid-test';
	$db->insert('appointments', {
		app         => 'laydown-test',
		uuid        => $laydown,
		type        => 'start',
		timestamp   => $now - 60_000,
		server_time => $now - 60_000,
		seen        => 'yes',
		options     => '[]',
	});
	$db->insert('appointments', {
		app         => 'office-test',
		uuid        => 'office-uuid-test',
		type        => 'start',
		timestamp   => $now - 300_000,
		server_time => $now - 300_000,
		seen        => 'yes',
		stop_seen   => 'yes',
	});
	$db->insert('option', { app => 'laydown-test',       name => 'programming-test', uuid => 'option-laydown' });
	$db->insert('option', { app => 'office-test',        name => 'programming-test', uuid => 'option-office' });
	$db->insert('option', { app => 'garage-office-test', name => 'programming-test', uuid => 'option-garage' });
	$db->insert('option', { app => 'office-test',        name => 'closed-only-test', uuid => 'option-closed' });

	my $link = &subs::source_parent_link('programming-test', $now);
	ok($link, 'a hand-started option finds a parent');
	is($link->{'parent_uuid'}, $laydown, 'the running app, not the catalogued apps with no session');
	is($link->{'table'}, 'option', 'found through the option catalogue');
	ok(&subs::source_model_option_add($link->{'parent_uuid'}, $link->{'table'}, {
		uuid => $link->{'catalog'}->{'uuid'}, name => 'programming-test', timestamp => $now, unit => 'programming',
	}), 'the start finds the parent');
	$row = $db->query('select * from appointments where uuid = ?', $laydown)->hash;
	my @programming = grep { ($_->{'name'} // '') eq 'programming-test' } @{ decode_json($row->{'options'}) };
	is(scalar @programming, 1, 'the option lands in the running parent list');

	ok(!&subs::source_parent_link('closed-only-test', $now), 'a closed parent does not take the session');

	# A catalogue can name a cycle: cycle-a's default is cycle-b, whose default
	# is cycle-a again. Every level used to mint a fresh uuid, so the writer had
	# nothing to stop it. The ancestry guard must cut at the app already in flight.
	$db->insert('model', {
		app => 'cycle-a-test', name => 'cycle-b-test', uuid => 'model-cycle-b',
		def => 'on', save_app => 'on', quantity => 1, unit => 'x',
	});
	$db->insert('model', {
		app => 'cycle-b-test', name => 'cycle-a-test', uuid => 'model-cycle-a',
		def => 'on', save_app => 'on', quantity => 1, unit => 'x',
	});
	# A second default names the root app itself. This exercises the seed: the
	# source app is already on the chain before the first child is written.
	$db->insert('model', {
		app => 'cycle-a-test', name => 'root-test', uuid => 'model-cycle-root',
		def => 'on', save_app => 'on', quantity => 1, unit => 'x',
	});
	my $cycle_root = 'cycle-root-uuid';
	$db->insert('appointments', {
		app => 'root-test', uuid => $cycle_root, type => 'stop',
		timestamp => $now - 900_000, stop_timestamp => $now - 800_000,
		duration => -100_000, server_time => $now - 800_000,
		seen => 'yes', stop_seen => 'yes',
	});
	my $cycle_returned = 0;
	{
		local $SIG{ALRM} = sub { alarm 5; die "recursive child write did not stop\n" };
		alarm 5;
		eval {
			&subs::source_appt_writer(
				{ name => 'cycle-a-test', unit => 'x', quantity => 1, characteristics => '[]' },
				{ app => 'root-test', uuid => $cycle_root, type => 'stop', duration => -100_000, timestamp => $now - 900_000 },
				'model'
			);
			$cycle_returned = 1;
		};
		alarm 0;
	}
	ok($cycle_returned, 'a cyclic catalogue returns instead of writing forever');
	is($db->query("select count(*) c from appointments where app = 'cycle-a-test'")->hash->{'c'}, 1,
		'the guard stops at the app already in flight');
	is($db->query("select count(*) c from appointments where app = 'cycle-b-test'")->hash->{'c'}, 1,
		'and still writes the one child it had not made yet');
	is($db->query("select count(*) c from appointments where app = 'root-test'")->hash->{'c'}, 1,
		'and does not write the root app under its own descendant');
}

# The delete path detaches a child, and the start path attaches one, in the
# places the behaviour rides.
my $part32 = read_file(root() . '/lib/JawnOS/Manager/Part32.pm');
like($part32, qr/source_model_option_remove\(\$app->\{'source_uuid'\}, \$app->\{'app'\}, \$app->\{'uuid'\}, \$app->\{'type'\}\)/,
	'delete_app detaches the deleted child');
my $part14 = read_file(root() . '/lib/JawnOS/Manager/Part14.pm');
like($part14, qr/source_model_option_add\(\$source_link->\{'parent_uuid'\}, \$source_link->\{'table'\}/,
	'a start that attached a child updates the parent');

my $generate = read_file(root() . '/lib/JawnOS/Domain/Generate.pm');
like($generate, qr/&Manager::budget_runner\(\$done\{'app'\}\);\s*&subs::source_header_printer\(\[\$done\{'app'\}\]/,
	'a retroactive child refreshes the app budget and then rewrites its header');
like($generate, qr/&usual_appointment_maker\(\\%done, \$settings\)/,
	'a closed child starts its own defaults over the same span');
like($generate, qr/return if grep \{ \$_ eq \$child_app \} \@SOURCE_APPT_CHAIN;/,
	'the child write is guarded against a cyclic catalogue');

my $store = read_file(root() . '/lib/JawnOS/Controller/manager_store.pm');
like($store, qr/app => &subs::unformat_name\(\$existing_model->\{'name'\}\)/,
	'the model selector deletes the child by its unformatted app key');
my $store2 = read_file(root() . '/lib/JawnOS/Controller/manager_store2.pm');
like($store2, qr/app => &subs::unformat_name\(\$deleters->\{'name'\} \/\/ \$op->\{'name'\} \/\/ ''\)/,
	'the option selector deletes the child by the name it was written under');

my $options = read_file(root() . '/templates/apps/transaction/options.html.ep');
my ($option_cell) = $options =~ /(<td class="appointment_option_name.*?<\/td>)/s;
my $open_at = index($option_cell // '', 'appointment_option_open');
my $name_at = index($option_cell // '', '<b>');
ok($open_at >= 0 && $name_at > $open_at,
	'the open button anchors to the left of the option name');

done_testing();
