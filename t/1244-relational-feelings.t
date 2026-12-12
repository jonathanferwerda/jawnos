# tests-for: perl/gb/02_labels_and_collectives.pl lib/JawnOS/Manager/Part23.pm lib/JawnOS/Manager/Part25.pm lib/JawnOS/Manager/Part37.pm lib/JawnOS/Controller/mail_ws.pm perl/help/topics_people.pl docs/roadmap-handoff.md
# covers:    Relational reads a wider construct list than the mailbox does. The
#            board's library, drop groups and relational_link() know feelings
#            (pos=feel) and actions (pos=action), while the mailbox address
#            tuple stays the eleven social constructs and never grows a feeling
#            or action column. A feeling and an action link both ways, and the
#            link is removed the same way. Reads a sandbox database.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(decode_json);
use JawnOSTest;

my $root = root();
local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	setting_grabber setting_setter rightNow device_setter update_database
	db_query db_insert db_update db_select random_string_creator
);
require "$root/perl/gb/02_labels_and_collectives.pl";
require "$root/lib/JawnOS/Domain/Guide.pm";
require "$root/lib/JawnOS/Manager/Part23.pm";

# Manager.pm wires this wrapper in the live tree; a bare test defines it.
*Manager::people_index = sub { &subs::people_index(@_) };

# ------------------------------------------------------------- the two lists
subtest 'the board list is the social tuple plus feelings and actions' => sub {
	is($gb::relational_constructs->{'feelings'}->{'name'}, 'feelings', 'the board has a feelings kind');
	is($gb::relational_constructs->{'feelings'}->{'sing'}, 'feel', 'whose singular is feel');
	is($gb::relational_constructs->{'actions'}->{'name'}, 'actions', 'the board has an actions kind');
	is($gb::relational_constructs->{'actions'}->{'sing'}, 'action', 'whose singular is action');
	ok(!$gb::social_constructs->{'feelings'}, 'the mailbox tuple does not grow feelings');
	ok(!$gb::social_constructs->{'actions'}, 'nor actions');
	my @social = sort keys %{$gb::social_constructs};
	my @wider = sort keys %{$gb::relational_constructs};
	is_deeply(\@wider, [ sort(@social, 'feelings', 'actions') ], 'the wider list is the social list and the two new kinds');
	for my $name (@social) {
		is($gb::relational_constructs->{$name}->{'sing'}, $gb::social_constructs->{$name}->{'sing'}, "$name keeps its singular on both lists");
	}
};

# ------------------------------------------------------- the board resolves
subtest 'the board resolves a feeling and an action' => sub {
	is(Manager::relational_social_sing({ pos => 'feel' }), 'feel', 'a feeling app resolves as feel');
	is(Manager::relational_social_sing({ pos => 'action' }), 'action', 'an action app resolves as action');
	is(Manager::relational_social_sing({ pos => 'person' }), 'person', 'a person still resolves as person');
	is(Manager::relational_social_sing({ pos => 'idea' }), '', 'an idea is not a board kind');
};

# ------------------------------------------------------------- the link
subtest 'a feeling links to an action both ways' => sub {
	local $subs::device = 'relational-feelings-test';
	local *subs::device_setter = sub { 'relational-feelings-test' };
	my $NOW = 1_800_000_000_000;
	local *subs::rightNow = sub { $NOW };
	subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'relational-feelings-test' });
	subs::update_database({});

	my $insert = sub {
		my ($app, $setting, $value, $row_uuid) = @_;
		subs::db_insert('settings', {
			app => $app, setting => $setting, value => $value,
			device => 'relational-feelings-test', server_time => "$NOW", timestamp => "$NOW",
			uuid => $row_uuid,
		});
	};
	$insert->('relational_test_feel', 'pos', 'feel', 'row-d-pos');
	$insert->('relational_test_feel', 'uuid', 'feel-uuid', 'row-d-uuid');
	$insert->('relational_test_walk', 'pos', 'action', 'row-w-pos');
	$insert->('relational_test_walk', 'uuid', 'action-uuid', 'row-w-uuid');

	my $list = sub {
		my ($app, $setting) = @_;
		my $row = subs::db_query('select value from settings where app=? and setting=?', $app, $setting)->hash;
		return [] unless $row;
		my $decoded = eval { decode_json($row->{'value'} // '') } || [];
		return ref $decoded eq 'ARRAY' ? $decoded : [];
	};

	ok(Manager::relational_link('relational_test_feel', 'relational_test_walk', 'action', 'add'),
		'a feeling focus links to an action member');
	is_deeply($list->('relational_test_feel', 'sc_action'), ['action-uuid'],
		'the feeling lists the action');
	is_deeply($list->('relational_test_walk', 'sc_feel'), ['feel-uuid'],
		'the action lists the feeling');

	ok(Manager::relational_link('relational_test_feel', 'relational_test_walk', 'action', 'delete'),
		'the link is removed');
	is_deeply($list->('relational_test_feel', 'sc_action'), [], 'the feeling no longer lists the action');
	is_deeply($list->('relational_test_walk', 'sc_feel'), [], 'the action no longer lists the feeling');
};

# ------------------------------------------------- the mailbox tuple is safe
subtest 'the mailbox tuple stays the social constructs' => sub {
	my $part37 = read_file("$root/lib/JawnOS/Manager/Part37.pm");
	like($part37, qr/sub mail_construct_columns\(\) \{\s*return map \{ \$gb::social_constructs->\{\$_\}->\{'sing'\} \}/s,
		'mail_construct_columns reads the social list');
	unlike($part37, qr/relational_constructs/, 'and never the wider board list');
	for my $path (qw(
		lib/JawnOS/Manager/Part25.pm
		lib/JawnOS/Controller/mail_ws.pm
	)) {
		unlike(read_file("$root/$path"), qr/relational_constructs/, "$path keeps the mailbox on the social list");
	}
};

# ----------------------------------------------------------- the board source
subtest 'the board reads the wider list' => sub {
	my $part23 = read_file("$root/lib/JawnOS/Manager/Part23.pm");
	like($part23, qr/relational_constructs/, 'the Relational subs read the wider list');
	unlike($part23, qr/social_constructs/, 'and no Relational sub reads the mailbox list');
};

# ------------------------------------------------------------------ the help
subtest 'the help and the handoff say the same' => sub {
	my $help = read_file("$root/perl/help/topics_people.pl");
	like($help, qr/feelings Health records and the actions the house does/,
		'the Relational topic names feelings and actions');
	like($help, qr/Linking a feeling to an action/, 'and what the link means');
	my $doc = read_file("$root/docs/roadmap-handoff.md");
	like($doc, qr/relational_constructs/, 'the handoff names the wider list');
	like($doc, qr/must never grow a feeling or action column/,
		'and the mailbox boundary');
};

done_testing();
