package Manager;

# manager_agent_tools: the Configure -> Plat -> QA panel for the agent-tools
# holding table.
#
# Every action here is a person action taken from that panel. The routes pass
# `person` themselves; no action reads an `actor` parameter, because the Guide
# and the Coding agent are the only other actors and they call the domain
# directly. A person may ask the Coding agent to build a proposal, but the
# status machine is what decides whether a move is allowed.
#
# The panel lists rows and the devices a patch may be merged on; it requests a
# binding or a patch, asks for a build, and approves, rejects, merges or
# disables one. Every answer is JSON and every value the domain accepts from
# here is bounded by the domain, not by this layer.
use strict;
use warnings;
use utf8;

use Mojo::JSON qw(decode_json);

# GET /manager/agent_tools - the panel's list: the bounded rows plus the
# machines a patch may be merged on. The local machine is always offered, even
# when it is not in the roster (the roster excludes it on purpose).
sub action_86200 {
	my $c = shift;

	my %opts;
	for my $key (qw(status kind)) {
		my $value = $c->param($key);
		$opts{$key} = $value if defined $value && length $value;
	}
	my $tools = eval { &subs::agent_tool_list(\%opts) };
	$tools = [] unless ref $tools eq 'ARRAY';

	$c->render(json => { tools => $tools, devices => &agent_tools_devices() });
}

# The device picker's choices. A patch merge is local in v1, but the picker
# names the machine the person chose and the domain records it (and refuses a
# machine that is not this one until the signed relay lands).
sub agent_tools_devices {
	my @devices;

	my $self = eval { &subs::signatorial_designer() };
	push @devices, {
		signatorial => (defined $self ? $self : ''),
		device      => 'local',
		hostname    => 'me',
		local       => 1,
	};

	my $machines = eval { &subs::qa_target_machines() };
	for my $machine ( ref $machines eq 'ARRAY' ? @{$machines} : () ) {
		next unless ref $machine eq 'HASH';
		push @devices, {
			signatorial => $machine->{'signatorial'},
			device      => $machine->{'device'},
			hostname    => $machine->{'hostname'},
			local       => 0,
		};
	}

	return \@devices;
}

# POST /manager/agent_tools/request - a person proposes a binding or a patch.
# requested_by is a literal here: the screen's session is the actor, not a field
# the request may set.
sub action_86201 {
	my $c = shift;

	my $req = { requested_by => 'person' };

	# Scalar fields: a missing one is left out so the domain's own refusal names
	# it rather than this layer inventing a value.
	for my $key (qw(kind name words desc app scope device test_path base_version base_commit model requested_turn)) {
		my $value = $c->param($key);
		$req->{$key} = $value if defined $value && length $value;
	}

	# The binding document. The panel may post it whole as JSON, or post the
	# primitive, its params/args and the speech beside the top-level name and
	# words; both shapes end as one hash the domain validates.
	my $spec = &agent_tools_json($c->param('spec'));
	if (ref $spec ne 'HASH') {
		my %spec;
		for my $key (qw(name words desc primitive speech)) {
			my $value = $c->param($key);
			$spec{$key} = $value if defined $value && length $value;
		}
		for my $key (qw(params args)) {
			my $value = &agent_tools_json($c->param($key));
			$spec{$key} = $value if ref $value eq 'HASH';
		}
		$spec = \%spec if scalar keys %spec;
	}
	$req->{'spec'} = $spec if ref $spec eq 'HASH';

	# The patch: { relative path => whole file content }. An array of
	# { path, content } is accepted too, because that is the shape a list renders.
	my $files = &agent_tools_json($c->param('files'));
	if (ref $files eq 'ARRAY') {
		my %map;
		for my $entry (@{$files}) {
			next unless ref $entry eq 'HASH' && defined $entry->{'path'};
			$map{$entry->{'path'}} =
				defined $entry->{'content'} ? $entry->{'content'} : ($entry->{'body'} // '');
		}
		$files = \%map;
	}
	$req->{'files'} = $files if ref $files eq 'HASH';

	my $result = eval { &subs::agent_tool_create($req) };
	$c->render(json => &agent_tools_answer($result, $@, 'the request could not be saved'));
}

# POST /manager/agent_tools/build - a person asks the Coding agent to build a
# proposal. The row moves to building now, so the panel shows the work in
# flight, and the build itself runs in a subprocessor: the Coding model can take
# minutes and a request must not hold it. The transition asserts the coding
# actor because that is who does the work the person asked for; the person
# cannot build a row by any other path.
sub action_86202 {
	my $c = shift;
	my $uuid = &agent_tools_uuid($c);
	unless (defined $uuid) {
		$c->render(json => { ok => 0, error => 'a tool id is required' });
		return;
	}

	my $moved = eval { &subs::agent_tool_transition($uuid, 'building', 'coding', {}) };
	unless (ref $moved eq 'HASH' && $moved->{'ok'}) {
		$c->render(json => &agent_tools_answer($moved, $@, 'the tool could not be started'));
		return;
	}

	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		eval { &subs::agent_tool_build($uuid) };
	}, { name => 'agent tool build', warranty => '20m' });

	$c->render(json => { ok => 1, status => 'building' });
}

# POST /manager/agent_tools/approve - a person accepts a tested row.
sub action_86203 {
	my $c = shift;
	my $uuid = &agent_tools_uuid($c);
	unless (defined $uuid) {
		$c->render(json => { ok => 0, error => 'a tool id is required' });
		return;
	}
	my $result = eval { &subs::agent_tool_transition($uuid, 'approved', 'person', {}) };
	$c->render(json => &agent_tools_answer($result, $@, 'the tool could not be approved'));
}

# POST /manager/agent_tools/reject - a person turns a proposal down.
sub action_86204 {
	my $c = shift;
	my $uuid = &agent_tools_uuid($c);
	unless (defined $uuid) {
		$c->render(json => { ok => 0, error => 'a tool id is required' });
		return;
	}
	my $result = eval { &subs::agent_tool_transition($uuid, 'rejected', 'person', {}) };
	$c->render(json => &agent_tools_answer($result, $@, 'the tool could not be rejected'));
}

# POST /manager/agent_tools/merge - a person merges an approved row on the
# machine they name. A binding is appended to the house's synced binding list; a
# patch is applied through staged_fixes on this machine (v1) and the answer
# names the device it was asked for.
sub action_86205 {
	my $c = shift;
	my $uuid = &agent_tools_uuid($c);
	unless (defined $uuid) {
		$c->render(json => { ok => 0, error => 'a tool id is required' });
		return;
	}
	my $result = eval {
		&subs::agent_tool_merge($uuid, { device => $c->param('device') })
	};
	$c->render(json => &agent_tools_answer($result, $@, 'the tool could not be merged'));
}

# POST /manager/agent_tools/disable - a person turns off a merged binding. A
# patch is reverted in the repo instead, so this is the binding's own switch.
sub action_86206 {
	my $c = shift;
	my $uuid = &agent_tools_uuid($c);
	unless (defined $uuid) {
		$c->render(json => { ok => 0, error => 'a tool id is required' });
		return;
	}
	my $result = eval { &subs::agent_tool_disable($uuid) };
	$c->render(json => &agent_tools_answer($result, $@, 'the tool could not be disabled'));
}

# A JSON document posted as a string. `undef` when it is absent or is not JSON;
# the domain refuses anything it does not recognise, so a bad shape is never
# invented into a good one here.
sub agent_tools_json {
	my ($value) = @_;
	return undef unless defined $value && length $value;
	my $decoded = eval { decode_json($value) };
	return undef unless ref $decoded;
	return $decoded;
}

# The row id, bounded before it reaches a query. The domain owns the exact shape;
# this only refuses a missing or absurdly long value.
sub agent_tools_uuid {
	my ($c) = @_;
	my $uuid = $c->param('uuid');
	return undef unless defined $uuid && length $uuid;
	return undef if length($uuid) > 255;
	return $uuid;
}

# A domain answer as JSON. A hash is passed through; a die or a bare value is
# turned into the same { ok => 0, error } shape the panel already reads.
sub agent_tools_answer {
	my ($result, $error, $fallback) = @_;
	return $result if ref $result eq 'HASH';
	$error = $fallback unless defined $error && $error =~ /\S/;
	$error =~ s/\s+/ /g;
	$error =~ s/^\s+|\s+$//g;
	return { ok => 0, error => (length $error ? $error : $fallback) };
}

1;
