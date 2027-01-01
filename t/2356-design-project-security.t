#!/usr/bin/env perl
# tests-for: lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Domain/Design.pm lib/JawnOS/Routes/manager_design.pm
# covers:    Design project route security hardening (job 00001247): failed
#            calls answer a stable code with no `detail` key (errors are logged
#            server-side), design_project_save caps the name at 120 bytes
#            (name_too_long) and the document JSON at 1 MiB (document_too_large),
#            and the GET read routes 44914-44917 serve only read ops and refuse
#            write ops with read_only, so a GET can never write.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();

my $root = "$FindBin::Bin/..";

package FakeResult;
sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class }
sub hashes { return [ @{ $_[0]->{'rows'} } ] }
sub hash { my ($self) = @_; return $self->{'rows'}[0] }

package FakeController;
sub new {
	my ($class, %params) = @_;
	return bless { params => \%params, rendered => undef }, $class;
}
sub param {
	my ($self, $name) = @_;
	return $self->{'params'}{$name};
}
sub render {
	my ($self, %args) = @_;
	$self->{'rendered'} = \%args;
	return;
}

package Manager;
use Mojo::JSON qw(decode_json encode_json);
sub appointment_writer {
	my ($c, $write) = @_;
	$main::APPOINTMENTS{ $write->{'uuid'} } = { %{$write} };
	return $write;
}

package main;

require "$root/lib/JawnOS/Domain/Design.pm";
require "$root/lib/JawnOS/Controller/manager_design.pm";

our %APPOINTMENTS;
our %SETTINGS;
my $UUID_SEQ = 0;

local *subs::rightNow = sub { return 1767225600000 };
local *subs::random_string_creator = sub { $UUID_SEQ++; return 'design-project-' . $UUID_SEQ };
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	if ($sql =~ /from appointments where type = \? order by server_time desc/i) {
		my $type = $args[0];
		return FakeResult->new([ map { { %{$APPOINTMENTS{$_}} } }
			grep { ($APPOINTMENTS{$_}{'type'} // '') eq $type }
			sort keys %APPOINTMENTS ]);
	}
	if ($sql =~ /from appointments where uuid = \? and type = \?/i) {
		my ($uuid, $type) = @args;
		my $row = $APPOINTMENTS{$uuid};
		return FakeResult->new($row && ($row->{'type'} // '') eq $type ? [ { %{$row} } ] : []);
	}
	return FakeResult->new([]);
};
local *subs::db_update = sub {
	my ($table, $data, $where) = @_;
	if ($table eq 'appointments' && ref $where eq 'HASH' && $where->{'uuid'} && $APPOINTMENTS{ $where->{'uuid'} }) {
		$APPOINTMENTS{ $where->{'uuid'} } = { %{ $APPOINTMENTS{ $where->{'uuid'} } }, %$data };
		return 1;
	}
	return 0;
};
local *subs::db_delete = sub {
	my ($table, $where) = @_;
	if ($table eq 'appointments' && ref $where eq 'HASH' && $where->{'uuid'}) {
		delete $APPOINTMENTS{ $where->{'uuid'} };
		return 1;
	}
	return 0;
};
local *subs::setting_setter = sub {
	my ($p) = @_;
	$SETTINGS{ ($p->{'app'} // '') . '|' . ($p->{'setting'} // '') } = $p->{'value'};
	return 1;
};
local *subs::setting_grabber = sub {
	my ($p) = @_;
	return $SETTINGS{ ($p->{'app'} // '') . '|' . ($p->{'setting'} // '') };
};
local *subs::design_save = sub {
	my ($uuid, $doc) = @_;
	$uuid = 'sess-made' unless defined $uuid && length $uuid;
	return { session => { uuid => $uuid, app => 'marker', layers => [] }, document => $doc };
};
local *subs::design_load = sub {
	my ($uuid) = @_;
	return { session => { uuid => $uuid, app => 'marker', layers => [] }, document => { version => 1, entities => [] } };
};

sub rendered_of {
	my ($fc) = @_;
	return $fc->{'rendered'} ? $fc->{'rendered'}{'json'} : undef;
}

# --- size caps in design_project_save ----------------------------------------
my $long_name = subs::design_project_save('', 'x' x 121, { version => 1 });
is($long_name->{'ok'}, 0, 'a name over 120 bytes is refused');
is($long_name->{'error'}, 'name_too_long', 'the long-name refusal names name_too_long');
ok(!exists $APPOINTMENTS{ 'design-project-1' }, 'the long-name refusal stored nothing');

my $trimmed = subs::design_project_save('', ('  ' . ('y' x 120) . '  '), { version => 1 });
ok($trimmed->{'ok'}, 'a 120-byte name after trim is accepted');
is(length($trimmed->{'name'}), 120, 'the trimmed name is exactly 120 bytes');

my $big_doc = subs::design_project_save('', 'Big', { version => 1, pad => ('x' x 1100000) });
is($big_doc->{'ok'}, 0, 'a document over 1 MiB is refused');
is($big_doc->{'error'}, 'document_too_large', 'the big-document refusal names document_too_large');

my $good = subs::design_project_save('', 'Shed', { version => 1, entities => [ { type => 'beam', id => 'b1' } ] });
ok($good->{'ok'}, 'a valid save still works');
is($good->{'name'}, 'Shed', 'the valid save keeps its name');
is($good->{'document'}{'entities'}[0]{'id'}, 'b1', 'the valid save keeps its document');

# --- controller failures carry no raw detail --------------------------------
my $ctl = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
foreach my $id (44907 .. 44912) {
	my ($body) = $ctl =~ /(sub action_$id\b.*?)(?=\nsub |\n1;\s*\z)/s;
	ok(defined $body, "action_$id exists");
	unlike($body // '', qr/\bdetail\s*=>/, "action_$id never returns a raw error detail");
}

{
	local *subs::design_parts_handle = sub { die "secret library path /home/x\n" };
	my $fc = FakeController->new(op => 'list');
	local $SIG{'__WARN__'} = sub { };
	Manager::action_44907($fc);
	my $out = rendered_of($fc);
	ok(ref $out eq 'HASH' && !$out->{'ok'}, 'a failing library call answers an error');
	is($out->{'error'}, 'library_failed', 'the library failure uses the stable code');
	ok(!exists $out->{'detail'}, 'the library failure leaks no detail key');
}
{
	local *subs::design_project_save = sub { die "secret save path /home/x\n" };
	my $fc = FakeController->new(name => 'Deck', document => JSON::PP::encode_json({ version => 1 }));
	local $SIG{'__WARN__'} = sub { };
	Manager::action_44908($fc);
	my $out = rendered_of($fc);
	is($out->{'error'}, 'project_failed', 'a failing project save uses the stable code');
	ok(!exists $out->{'detail'}, 'the project save failure leaks no detail key');
}
{
	local *subs::design_project_list = sub { die "secret list path /home/x\n" };
	my $fc = FakeController->new();
	local $SIG{'__WARN__'} = sub { };
	Manager::action_44909($fc);
	my $out = rendered_of($fc);
	is($out->{'error'}, 'project_failed', 'a failing project list uses the stable code');
	ok(!exists $out->{'detail'}, 'the project list failure leaks no detail key');
}
{
	local *subs::design_project_load = sub { die "secret load path /home/x\n" };
	my $fc = FakeController->new(uuid => 'design-project-1');
	local $SIG{'__WARN__'} = sub { };
	Manager::action_44910($fc);
	my $out = rendered_of($fc);
	is($out->{'error'}, 'project_failed', 'a failing project load uses the stable code');
	ok(!exists $out->{'detail'}, 'the project load failure leaks no detail key');
}
{
	local *subs::design_project_delete = sub { die "secret delete path /home/x\n" };
	my $fc = FakeController->new(uuid => 'design-project-1');
	local $SIG{'__WARN__'} = sub { };
	Manager::action_44911($fc);
	my $out = rendered_of($fc);
	is($out->{'error'}, 'project_failed', 'a failing project delete uses the stable code');
	ok(!exists $out->{'detail'}, 'the project delete failure leaks no detail key');
}
{
	local *subs::design_project_last = sub { die "secret last path /home/x\n" };
	my $fc = FakeController->new();
	local $SIG{'__WARN__'} = sub { };
	Manager::action_44912($fc);
	my $out = rendered_of($fc);
	is($out->{'error'}, 'project_failed', 'a failing last-project read uses the stable code');
	ok(!exists $out->{'detail'}, 'the last-project failure leaks no detail key');
}

# --- GET read routes serve read ops only -------------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
like($routes, qr/\[44914, 'get', '\/manager\/design\/kernel', 'action_44914'\]/, 'the GET kernel route is registered');
like($routes, qr/\[44915, 'get', '\/manager\/design\/sketch', 'action_44915'\]/, 'the GET sketch route is registered');
like($routes, qr/\[44916, 'get', '\/manager\/design\/graph', 'action_44916'\]/, 'the GET graph route is registered');
like($routes, qr/\[44917, 'get', '\/manager\/design\/library', 'action_44917'\]/, 'the GET library route is registered');
like($routes, qr/\[44894, 'post', '\/manager\/design\/kernel', 'action_44894'\]/, 'the POST kernel route stays');
like($routes, qr/\[44895, 'post', '\/manager\/design\/sketch', 'action_44895'\]/, 'the POST sketch route stays');
like($routes, qr/\[44902, 'post', '\/manager\/design\/graph', 'action_44902'\]/, 'the POST graph route stays');
like($routes, qr/\[44907, 'post', '\/manager\/design\/library', 'action_44907'\]/, 'the POST library route stays');

my $called;
{
	local *subs::design_kernel_handle = sub { my ($req) = @_; $called = 'kernel:' . ($req->{'op'} // ''); return { ok => 1, op => $req->{'op'}, session => $req->{'session'} }; };
	$called = undef;
	my $fc = FakeController->new(op => 'registry');
	Manager::action_44914($fc);
	my $out = rendered_of($fc);
	ok($out->{'ok'}, 'GET kernel serves the registry read');
	is($called, 'kernel:registry', 'the GET kernel action calls the kernel handler directly');
	$called = undef;
	my $fc2 = FakeController->new(op => 'param_set', session => 'sess-1');
	Manager::action_44914($fc2);
	my $out2 = rendered_of($fc2);
	is($out2->{'error'}, 'read_only', 'GET kernel refuses param_set');
	is($called, undef, 'the refused GET kernel op never calls the handler');
	my $fc3 = FakeController->new(op => 'run');
	Manager::action_44914($fc3);
	is(rendered_of($fc3)->{'error'}, 'read_only', 'GET kernel refuses run');
}
{
	local *subs::design_sketch_handle = sub { my ($req) = @_; $called = 'sketch:' . ($req->{'op'} // ''); return { ok => 1, op => $req->{'op'} }; };
	$called = undef;
	my $fc = FakeController->new(op => 'tools');
	Manager::action_44915($fc);
	ok(rendered_of($fc)->{'ok'}, 'GET sketch serves the tools read');
	is($called, 'sketch:tools', 'the GET sketch action calls the sketch handler directly');
	$called = undef;
	my $fc2 = FakeController->new(op => 'add');
	Manager::action_44915($fc2);
	is(rendered_of($fc2)->{'error'}, 'read_only', 'GET sketch refuses add');
	is($called, undef, 'the refused GET sketch op never calls the handler');
	my $fc3 = FakeController->new(op => 'constrain');
	Manager::action_44915($fc3);
	is(rendered_of($fc3)->{'error'}, 'read_only', 'GET sketch refuses constrain');
}
{
	local *subs::design_graph_handle = sub { my ($req) = @_; $called = 'graph:' . ($req->{'op'} // ''); return { ok => 1, op => $req->{'op'} }; };
	$called = undef;
	my $fc = FakeController->new(op => 'data', session => 'sess-1');
	Manager::action_44916($fc);
	ok(rendered_of($fc)->{'ok'}, 'GET graph serves the data read');
	is($called, 'graph:data', 'the GET graph action calls the graph handler directly');
	$called = undef;
	my $fc2 = FakeController->new(op => 'move');
	Manager::action_44916($fc2);
	is(rendered_of($fc2)->{'error'}, 'read_only', 'GET graph refuses move');
	is($called, undef, 'the refused GET graph op never calls the handler');
}
{
	local *subs::design_parts_handle = sub { my ($req) = @_; $called = 'library:' . ($req->{'op'} // ''); return { ok => 1, op => $req->{'op'} }; };
	$called = undef;
	my $fc = FakeController->new(op => 'list');
	Manager::action_44917($fc);
	ok(rendered_of($fc)->{'ok'}, 'GET library serves the list read');
	is($called, 'library:list', 'the GET library action calls the library handler directly');
	$called = undef;
	my $fc2 = FakeController->new(op => 'save');
	Manager::action_44917($fc2);
	is(rendered_of($fc2)->{'error'}, 'read_only', 'GET library refuses save');
	is($called, undef, 'the refused GET library op never calls the handler');
	$called = undef;
	my $fc3 = FakeController->new(op => 'candidate_accept');
	Manager::action_44917($fc3);
	is(rendered_of($fc3)->{'error'}, 'read_only', 'GET library refuses candidate_accept');
	is($called, undef, 'the refused candidate_accept never calls the handler');
}

done_testing();
