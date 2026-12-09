# tests-for: lib/JawnOS/Controller/manager_agent_tools.pm lib/JawnOS/Domain/AgentTools.pm templates/configure/agent_tools.html.ep public/js/manager/configure/15_agent_tools.js
# covers:    The person's Write a macro path on the agent-tools card. The
#            controller turns a definition request into the fingerprint path only
#            when the screen is unlocked (a server fact, never a posted flag): a
#            locked screen refuses a source that declares a new macro and files no
#            row, an unlocked screen files a proposed definition carrying the
#            source, and an ordinary definition (no defmacro) still files a row
#            row while locked. The panel carries the form and posts the real route,
#            naming this screen's own device uuid so the server's unlock check keys
#            off this screen and trust none of the client's other input.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use JSON::PP ();
use Mojo::JSON qw(decode_json);
use File::Slurp qw(read_file);

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require "$FindBin::Bin/../lib/JawnOS/Controller/manager_agent_tools.pm";

# Load every module before a local stub replaces its sub: a later `require` would
# recompile the definition over the stub.
subs::preload($_) for qw(
	agent_tool_create agent_tool_kinds agent_tool_hash
	agent_tool_definition_validate agent_tool_get agent_tool_list
	capability_lang_compile capability_lang_hash capability_lang_macros
	private_reachable_now private_revealed
	db_select db_insert db_update
	setting_grabber setting_setter
	machine_hostname signatorial_designer device_setter
	jawn_version rightNow random_string_creator
);

package FakeATMacroController;

sub new {
	my ($class, %params) = @_;
	return bless { params => { %params }, json => undef }, $class;
}
sub param  { return $_[0]->{'params'}{ $_[1] }; }
sub render { my ($self, %args) = @_; $self->{'json'} = $args{'json'}; return; }

package FakeResult;

sub new { return bless { rows => $_[1] }, $_[0] }
sub hashes { return [ @{ $_[0]->{'rows'} } ] }
sub hash   { return $_[0]->{'rows'}->[0] }

package main;

my (%TABLES, %SETTINGS, %UNLOCK);
my $uuid_seq = 0;
my $clock = 1000;

sub fake_rows {
	my ($table, $params) = @_;
	$params ||= {};
	my @out;
	for my $row ( @{ $TABLES{$table} || [] } ) {
		my $match = 1;
		for my $key ( sort keys %{$params} ) {
			my $want = $params->{$key};
			if (defined $want) {
				$match = 0 unless defined $row->{$key} && $row->{$key} eq $want;
			}
			else {
				$match = 0 if defined $row->{$key};
			}
			last unless $match;
		}
		push @out, { %{$row} } if $match;
	}
	return FakeResult->new(\@out);
}

{
	local *subs::db_select = sub {
		my ($table, $columns, $params) = @_;
		return fake_rows($table, $params);
	};
	local *subs::db_insert = sub {
		my ($table, $data) = @_;
		my %row = %{ $data || {} };
		$row{'uuid'} = 'uuid' . (++$uuid_seq) unless defined $row{'uuid'} && length $row{'uuid'};
		$row{'ost'} = 1 unless defined $row{'ost'};
		$row{'server_time'} = 1 unless defined $row{'server_time'};
		push @{ $TABLES{$table} ||= [] }, \%row;
		return 1;
	};
	local *subs::db_update = sub { return 1 };
	local *subs::setting_grabber = sub {
		my ($settings) = @_;
		my $key = join("\0", $settings->{'app'} // '', $settings->{'setting'} // '', $settings->{'device'} // '');
		return $SETTINGS{$key};
	};
	local *subs::setting_setter = sub {
		my ($settings) = @_;
		my $key = join("\0", $settings->{'app'} // '', $settings->{'setting'} // '', $settings->{'device'} // '');
		$SETTINGS{$key} = $settings->{'value'};
		return 1;
	};
	local *subs::machine_hostname = sub { return 'testhost' };
	local *subs::signatorial_designer = sub { return 'testsig' };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::jawn_version = sub { return '9.9.9' };
	local *subs::rightNow = sub { return ++$clock };
	local *subs::random_string_creator = sub { return 'id' . (++$uuid_seq) };
	local *subs::_agent_tool_head = sub { return 'basecommit' };
	# The unlock is the server's: these stand in for a screen's media grant.
	local *Manager::media_unlock_device = sub { return 'device01' };
	local *subs::private_reachable_now = sub { return $UNLOCK{'reachable'} ? 1 : 0 };
	local *subs::private_revealed = sub { return $UNLOCK{'revealed'} ? 1 : 0 };

	my $author_source = '(defmacro (dim x) `(nudge-volume ,x))'
		. '(define-capability (dim_room) (words "dim the room") (surfaces :guide) (does (dim -5)))';
	my $plain_source = '(define-capability (panel_nudge)'
		. ' (words "nudge the panel") (surfaces :guide)'
		. ' (does (app "sound" "set_target" (delta "-3"))))';

	# ---- locked: a new macro is refused and files no row -------------------
	%UNLOCK = (reachable => 0, revealed => 0);
	my $locked = FakeATMacroController->new(kind => 'definition', source => $author_source);
	Manager::action_86201($locked);
	is($locked->{'json'}{'ok'}, 0, 'a locked screen refuses a new-macro source');
	is($locked->{'json'}{'error'}, 'macro_authoring_requires_fingerprint',
		'and the refusal is the domain gate');
	like($locked->{'json'}{'message'} // '', qr/fingerprint/i,
		'and the answer names the fingerprint unlock in on-screen words');
	is(scalar @{ $TABLES{'agent_tools'} || [] }, 0, 'nothing is filed while locked');

	# ---- unlocked: the same source files a proposed definition --------------
	%UNLOCK = (reachable => 1, revealed => 1);
	my $open = FakeATMacroController->new(kind => 'definition', source => $author_source);
	Manager::action_86201($open);
	ok($open->{'json'}{'ok'}, 'an unlocked screen accepts the new-macro source')
		or diag explain $open->{'json'};
	my ($macro_row) = grep { ($_->{'name'} // '') eq 'dim_room' } @{ $TABLES{'agent_tools'} || [] };
	ok($macro_row, 'the unlocked request files a row');
	is($macro_row->{'kind'}, 'definition', 'it is a definition');
	is($macro_row->{'status'}, 'proposed', 'it is only proposed, never approved here');
	my $macro_spec = decode_json($macro_row->{'spec'});
	is($macro_spec->{'source'}, $author_source, 'the row carries the source exactly');
	ok($macro_spec->{'fingerprint'}, 'the row records the fingerprint path');
	ok($macro_spec->{'compiled'}{'capability'}{'macro_authoring'},
		'and the compiled record carries the authoring marker');

	# ---- ordinary definition while locked is still allowed -------------------
	%UNLOCK = (reachable => 0, revealed => 0);
	my $ordinary = FakeATMacroController->new(kind => 'definition', source => $plain_source);
	Manager::action_86201($ordinary);
	ok($ordinary->{'json'}{'ok'}, 'an ordinary definition needs no unlock')
		or diag explain $ordinary->{'json'};
	my ($plain_row) = grep { ($_->{'name'} // '') eq 'panel_nudge' } @{ $TABLES{'agent_tools'} || [] };
	ok($plain_row, 'and it files its proposed row');
	my $plain_spec = decode_json($plain_row->{'spec'});
	ok(!$plain_spec->{'fingerprint'}, 'without the fingerprint flag');
}

# ---- the panel carries the form and posts the real route --------------------
my $root = JawnOSTest::root();
my $partial = read_file("$root/templates/configure/agent_tools.html.ep");
like($partial, qr/id="agent_tools_source"/, 'the card has a source box');
like($partial, qr/id="agent_tools_propose_source"/, 'and a Propose button');
like($partial, qr/&subs::ui\('Write a macro'\)/, 'the box is labelled Write a macro');
like($partial, qr/&subs::ui\('Propose'\)/, 'the button is labelled Propose');
like($partial, qr/fingerprint/i, 'the box says a new macro needs the fingerprint unlock');

my $js = read_file("$root/public/js/manager/configure/15_agent_tools.js");
like($js, qr#/manager/agent_tools/request#, 'the JS posts the real request route');
like($js, qr/agentToolsProposeSource/, 'the JS has the propose handler');
like($js, qr/kind: 'definition'/, 'the form posts a definition kind');
like($js, qr/macro_authoring_requires_fingerprint/,
	'the JS names the locked refusal instead of showing a raw code');
like($js, qr/fingerprint/i, 'and says the fingerprint unlock is what it needs');
like($js, qr/device_uuid\s*:\s*\(typeof jawnDeviceUuid === 'function'\) \? jawnDeviceUuid\(\) : ''/,
	'the propose POST sends this screen\'s own device uuid (jawnDeviceUuid)');
unlike($js, qr/agentToolsProposeSource[\s\S]*agent_tools\/approve/,
	'the propose path never approves automatically');

# The controller still decides the unlock server-side: the posted device uuid only
# names the screen, never a flag the request may set.
my $controller = read_file("$root/lib/JawnOS/Controller/manager_agent_tools.pm");
like($controller, qr/Manager::media_unlock_device\(\$c\)/,
	'the controller reads the unlock device from the server-side helper');
like($controller, qr/\$subs::request_device_uuid/,
	'and falls back to the request-scoped screen uuid hooks.pl sets');
like($controller, qr/&subs::private_revealed\(\$device\)/,
	'and checks the reveal row for that device');
unlike($controller, qr/param\(['"](?:fingerprint|unlocked)['"]\)/,
	'no client flag may set the fingerprint unlock');

done_testing();
