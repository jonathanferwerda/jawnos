#!/usr/bin/perl
# mcp_profile_check.pl - check a Zed profile enables every jawnos MCP tool.
#
#   perl scripts/mcp_profile_check.pl [--settings PATH] [--profile NAME]
#                                     [--server PATH] [--fix] [--json]
#
# A profile with enable_all_context_servers false silently hides any tool
# missing from context_servers.jawnos-write.tools; when a tool_permissions
# mcp:jawnos-write:* block exists, a tool with no entry waits on the default
# confirm policy. This asks a fresh scripts/agent_write_mcp.pl for tools/list,
# reads the Zed settings file (JSONC; // and /* */ comments are allowed), and
# reports missing, disabled, stale and permission-less tools. --fix inserts the
# missing entries in place, keeping comments, after a .bak backup. Exit 0
# clean, 1 drift, 2 error. Doc: docs/agent-write-mcp.md.
use strict;
use warnings;

use File::Copy qw(copy);
use FindBin qw($Bin);
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX ();
use Symbol qw(gensym);
use Time::HiRes ();

my $SERVER_DEFAULT = "$Bin/agent_write_mcp.pl";
my $SERVER_NAME = 'jawnos-write';

sub fail {
	my ($msg) = @_;
	print STDERR "mcp_profile_check: $msg\n";
	exit 2;
}

sub usage {
	print <<"USAGE";
usage: perl scripts/mcp_profile_check.pl [options]
  --settings PATH   Zed settings file (default: ~/.config/zed/settings.json)
  --profile NAME    agent profile (default: agent.default_profile, else jawnos-write)
  --server PATH     MCP server script (default: scripts/agent_write_mcp.pl)
  --fix             insert missing tool and permission entries (keeps a .bak)
  --json            print one JSON object
USAGE
}

# Replace // and /* */ comments with spaces, preserving every byte offset and
# newline, so scanner positions map straight back onto the original file.
sub blank_jsonc {
	my ($t) = @_;
	my $out = '';
	my $in_str = 0;
	my $esc = 0;
	my $i = 0;
	my $n = length $t;
	while ($i < $n) {
		my $c = substr($t, $i, 1);
		my $d = substr($t, $i, 2);
		if ($in_str) {
			$out .= $c;
			if ($esc) { $esc = 0 }
			elsif ($c eq '\\') { $esc = 1 }
			elsif ($c eq '"') { $in_str = 0 }
			$i++;
			next;
		}
		if ($d eq '//') {
			while ($i < $n) {
				my $cc = substr($t, $i, 1);
				if ($cc eq "\n") { $out .= "\n"; $i++; last }
				$out .= ' ';
				$i++;
			}
			next;
		}
		if ($d eq '/*') {
			$out .= '  ';
			$i += 2;
			while ($i < $n && substr($t, $i, 2) ne '*/') {
				my $cc = substr($t, $i, 1);
				$out .= $cc eq "\n" ? "\n" : ' ';
				$i++;
			}
			if ($i < $n) { $out .= '  '; $i += 2 }
			next;
		}
		$out .= $c;
		$in_str = 1 if $c eq '"';
		$i++;
	}
	return $out;
}

sub skip_ws {
	my ($c, $p) = @_;
	$p++ while $p < length($c) && substr($c, $p, 1) =~ /[ \t\r\n]/;
	return $p;
}

sub scan_string {
	my ($c, $p) = @_;
	return (undef, undef) unless substr($c, $p, 1) eq '"';
	my $i = $p + 1;
	my $start = $i;
	my $n = length $c;
	my $esc = 0;
	while ($i < $n) {
		my $ch = substr($c, $i, 1);
		if ($esc) { $esc = 0 }
		elsif ($ch eq '\\') { $esc = 1 }
		elsif ($ch eq '"') { return (substr($c, $start, $i - $start), $i + 1) }
		$i++;
	}
	return (undef, undef);
}

sub skip_value {
	my ($c, $p) = @_;
	$p = skip_ws($c, $p);
	my $n = length $c;
	return undef if $p >= $n;
	my $ch = substr($c, $p, 1);
	if ($ch eq '"') {
		my (undef, $np) = scan_string($c, $p);
		return $np;
	}
	if ($ch eq '{') {
		$p++;
		while (1) {
			$p = skip_ws($c, $p);
			return undef if $p >= $n;
			return $p + 1 if substr($c, $p, 1) eq '}';
			my (undef, $np) = scan_string($c, $p);
			return undef unless defined $np;
			$p = skip_ws($c, $np);
			return undef unless $p < $n && substr($c, $p, 1) eq ':';
			$p = skip_value($c, $p + 1);
			return undef unless defined $p;
			$p = skip_ws($c, $p);
			return undef if $p >= $n;
			my $s = substr($c, $p, 1);
			if ($s eq ',') { $p++; next }
			return $p + 1 if $s eq '}';
			return undef;
		}
	}
	if ($ch eq '[') {
		$p++;
		while (1) {
			$p = skip_ws($c, $p);
			return undef if $p >= $n;
			return $p + 1 if substr($c, $p, 1) eq ']';
			$p = skip_value($c, $p);
			return undef unless defined $p;
			$p = skip_ws($c, $p);
			return undef if $p >= $n;
			my $s = substr($c, $p, 1);
			if ($s eq ',') { $p++; next }
			return $p + 1 if $s eq ']';
			return undef;
		}
	}
	my $start = $p;
	$p++ while $p < $n && substr($c, $p, 1) !~ /[\s,}\]]/;
	return $p > $start ? $p : undef;
}

# Parse the object at $pos: its member rows (key, key_pos, value_pos,
# value_end) and the position of its closing brace.
sub object_entries {
	my ($c, $pos) = @_;
	$pos = skip_ws($c, $pos);
	return (undef, undef) unless substr($c, $pos, 1) eq '{';
	$pos++;
	my @entries;
	while (1) {
		$pos = skip_ws($c, $pos);
		return (undef, undef) if $pos >= length $c;
		return (\@entries, $pos) if substr($c, $pos, 1) eq '}';
		my $key_pos = $pos;
		my ($raw, $np) = scan_string($c, $pos);
		return (undef, undef) unless defined $np;
		my $key = $raw;
		$key =~ s/\\(.)/$1/g;
		$pos = skip_ws($c, $np);
		return (undef, undef) unless $pos < length $c && substr($c, $pos, 1) eq ':';
		my $vpos = skip_ws($c, $pos + 1);
		my $vend = skip_value($c, $vpos);
		return (undef, undef) unless defined $vend;
		push @entries, { key => $key, key_pos => $key_pos, value_pos => $vpos, value_end => $vend };
		$pos = skip_ws($c, $vend);
		return (undef, undef) if $pos >= length $c;
		my $sep = substr($c, $pos, 1);
		if ($sep eq ',') { $pos++; next }
		return (\@entries, $pos) if $sep eq '}';
		return (undef, undef);
	}
}

sub member {
	my ($c, $obj_pos, $key) = @_;
	my ($entries) = object_entries($c, $obj_pos);
	return undef unless $entries;
	for my $e (@$entries) {
		return $e if $e->{key} eq $key;
	}
	return undef;
}

sub obj_member {
	my ($c, $obj_pos, $key) = @_;
	my $e = member($c, $obj_pos, $key);
	return undef unless $e && substr($c, $e->{value_pos}, 1) eq '{';
	return $e;
}

sub token_at {
	my ($c, $e) = @_;
	my $t = substr($c, $e->{value_pos}, $e->{value_end} - $e->{value_pos});
	$t =~ s/^\s+|\s+$//g;
	return $t;
}

sub line_indent_at {
	my ($s, $pos) = @_;
	my $ls = rindex($s, "\n", $pos - 1);
	$ls = $ls < 0 ? 0 : $ls + 1;
	my $prefix = substr($s, $ls, $pos - $ls);
	return $prefix =~ /^([ \t]*)$/ ? $1 : '';
}

# Edits that append member rows to the object at $entry->{value_pos}. Each item
# is one member's text, its continuation lines indented relative to the key.
sub insert_members {
	my ($orig, $clean, $entry, $items) = @_;
	return (undef, 'not an object') unless substr($clean, $entry->{value_pos}, 1) eq '{';
	my ($entries, $close) = object_entries($clean, $entry->{value_pos});
	return (undef, 'cannot scan object') unless $entries;
	my $key_indent = line_indent_at($orig, $entry->{key_pos});
	my $inner_indent = $key_indent . '  ';
	if (@$entries) {
		my $first = line_indent_at($orig, $entries->[0]{key_pos});
		$inner_indent = $first if length $first;
	}
	my $ls = rindex($orig, "\n", $close - 1);
	$ls = $ls < 0 ? 0 : $ls + 1;
	my $before = substr($orig, $ls, $close - $ls);
	my ($outer_indent) = $before =~ /^([ \t]*)$/;
	my $own_line = defined $outer_indent;
	$outer_indent = $key_indent unless $own_line;
	my @blob;
	for my $it (@$items) {
		push @blob, join("\n", map { $inner_indent . $_ } split /\n/, $it);
	}
	my @edits;
	my $last = $close - 1;
	$last-- while $last > $entry->{value_pos} && substr($clean, $last, 1) =~ /[ \t\r\n]/;
	if (@$entries && substr($clean, $last, 1) ne ',') {
		push @edits, [ $last + 1, 0, ',' ];
	}
	if ($own_line) {
		push @edits, [ $ls, 0, join(",\n", @blob) . "\n" ];
	}
	else {
		push @edits, [ $close, 0, "\n" . join(",\n", @blob) . "\n" . $outer_indent ];
	}
	return (\@edits, undef);
}

sub apply_edits {
	my ($text, $edits) = @_;
	my @sorted = sort { $b->[0] <=> $a->[0] } @$edits;
	my $limit = length($text) + 1;
	for my $ed (@sorted) {
		my ($pos, $len, $new) = @$ed;
		return (undef, 'overlapping edits') if $pos < 0 || $pos + $len > $limit;
		$limit = $pos;
		substr($text, $pos, $len, $new);
	}
	return ($text, undef);
}

sub server_tools {
	my ($script) = @_;
	return (undef, "no such server script: $script") unless -f $script;
	$script = "$script" if $script =~ /^\.{0,2}\//;
	local $ENV{'JAWNOS_MCP_LOG_OFF'} = 1;
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = eval { open3($in, $out, $err, $^X, $script) };
	return (undef, "cannot start $script: " . ($@ || 'open3 failed')) unless $pid;
	binmode $in, ':raw';
	binmode $out, ':raw';
	binmode $err, ':raw';
	my $J = JSON::PP->new->utf8->canonical;
	my @lines = (
		$J->encode({ jsonrpc => '2.0', id => 1, method => 'initialize',
			params => { protocolVersion => '2024-11-05', clientInfo => { name => 'mcp_profile_check' } } }),
		$J->encode({ jsonrpc => '2.0', id => 2, method => 'tools/list' }),
	);
	for my $line (@lines) {
		my $bytes = "$line\n";
		my $off = 0;
		while ($off < length $bytes) {
			my $n = syswrite($in, $bytes, length($bytes) - $off, $off);
			last unless defined $n && $n > 0;
			$off += $n;
		}
	}
	my $sel = IO::Select->new($out);
	my $buf = '';
	my $deadline = Time::HiRes::time() + 30;
	my (@names, $why);
	while (Time::HiRes::time() < $deadline) {
		my $left = $deadline - Time::HiRes::time();
		my @ready = $sel->can_read($left < 0.2 ? $left : 0.2);
		next unless @ready;
		my $n = sysread($out, my $chunk, 65536);
		last if !defined $n || $n == 0;
		$buf .= $chunk;
		while ((my $nl = index($buf, "\n")) >= 0) {
			my $l = substr($buf, 0, $nl);
			substr($buf, 0, $nl + 1, '');
			next unless $l =~ /\S/;
			my $msg = eval { JSON::PP->new->utf8->decode($l) };
			next unless ref $msg eq 'HASH';
			next unless defined $msg->{id} && "$msg->{id}" eq '2';
			if (ref $msg->{error} eq 'HASH') {
				$why = 'tools/list error: ' . ($msg->{error}{message} // 'unknown');
				last;
			}
			my $tools = ref $msg->{result} eq 'HASH' ? $msg->{result}{tools} : undef;
			last unless ref $tools eq 'ARRAY';
			for my $t (@$tools) {
				push @names, $t->{name} if ref $t eq 'HASH' && defined $t->{name} && !ref $t->{name};
			}
			$why = 'tools/list returned no tools' unless @names;
			last;
		}
		last if defined $why || @names;
	}
	eval { close $in };
	my $dead = Time::HiRes::time() + 2;
	while (Time::HiRes::time() < $dead) {
		my $r = waitpid($pid, POSIX::WNOHANG());
		$pid = undef if $r == $pid || $r == -1;
		last unless defined $pid;
		select(undef, undef, undef, 0.05);
	}
	if (defined $pid) {
		kill 'TERM', $pid;
		select(undef, undef, undef, 0.2);
		kill 'KILL', $pid;
		waitpid($pid, 0);
	}
	eval { close $out };
	eval { close $err };
	return (undef, $why) if defined $why;
	return (undef, 'server timed out before answering tools/list') unless @names;
	return (undef, 'server returned no tools') unless @names;
	return ([ sort @names ], undef);
}

# Read one settings file and report drift for the profile.
sub analyze {
	my ($path, $tools, $profile_opt, $server_name) = @_;
	open my $fh, '<:raw', $path or return { error => "cannot read $path: $!" };
	local $/;
	my $orig = <$fh>;
	close $fh;
	my $clean = blank_jsonc($orig);
	my $root = skip_ws($clean, 0);
	return { error => "invalid settings: no top-level object" } unless substr($clean, $root, 1) eq '{';
	my $agent_e = obj_member($clean, $root, 'agent');
	return { error => 'no agent object in settings' } unless $agent_e;
	my $profile_name = $profile_opt;
	if (!defined $profile_name || !length $profile_name) {
		my $dp = obj_member($clean, $agent_e->{value_pos}, 'default_profile');
		if ($dp) {
			my $v = substr($clean, $dp->{value_pos}, $dp->{value_end} - $dp->{value_pos});
			$profile_name = $1 if $v =~ /^\s*"((?:[^"\\]|\\.)*)"/;
		}
		$profile_name = $SERVER_NAME unless defined $profile_name && length $profile_name;
	}
	my $profiles_e = obj_member($clean, $agent_e->{value_pos}, 'profiles');
	return { error => 'no agent.profiles in settings' } unless $profiles_e;
	my $prof_e = obj_member($clean, $profiles_e->{value_pos}, $profile_name);
	return { error => "profile '$profile_name' not found in settings" } unless $prof_e;

	my %res = (
		ok => 1,
		settings => $path,
		profile => $profile_name,
		server_name => $server_name,
		tools => [@$tools],
		missing => [],
		disabled => [],
		stale => [],
		missing_permissions => [],
		enable_all => 0,
		orig => $orig,
		clean => $clean,
		profile_pos => $prof_e->{value_pos},
	);
	$res{server_tool} = { map { $_ => 1 } @$tools };

	my $ea = member($clean, $prof_e->{value_pos}, 'enable_all_context_servers');
	if ($ea && token_at($clean, $ea) eq 'true') {
		$res{enable_all} = 1;
	}

	my ($srv_e, $tools_e);
	if (!$res{enable_all}) {
		my $cs_e = obj_member($clean, $prof_e->{value_pos}, 'context_servers');
		$srv_e = $cs_e ? obj_member($clean, $cs_e->{value_pos}, $server_name) : undef;
		$tools_e = $srv_e ? obj_member($clean, $srv_e->{value_pos}, 'tools') : undef;
		if (!$tools_e) {
			push @{$res{missing}}, @$tools;
			$res{no_tools_object} = 1;
		}
		else {
			my ($entries) = object_entries($clean, $tools_e->{value_pos});
			$entries ||= [];
			my %vals;
			for my $e (@$entries) {
				next unless $e->{key} =~ /^[A-Za-z0-9_.:-]+$/;
				$vals{$e->{key}} = { tok => token_at($clean, $e), entry => $e };
			}
			for my $t (@$tools) {
				if (!exists $vals{$t}) {
					push @{$res{missing}}, $t;
				}
				elsif ($vals{$t}{tok} ne 'true' && $vals{$t}{tok} ne '1') {
					push @{$res{disabled}}, $t;
					push @{$res{disabled_entries}}, $vals{$t}{entry};
				}
			}
			for my $k (sort keys %vals) {
				push @{$res{stale}}, $k unless $res{server_tool}{$k};
			}
			$res{tools_entry} = $tools_e;
		}
	}

	my $pt_e;
	my $tp_e = obj_member($clean, $agent_e->{value_pos}, 'tool_permissions');
	$pt_e = $tp_e ? obj_member($clean, $tp_e->{value_pos}, 'tools') : undef;
	if ($pt_e) {
		my ($entries) = object_entries($clean, $pt_e->{value_pos});
		my %perm;
		for my $e (@{$entries || []}) {
			if ($e->{key} =~ /^\Qmcp:$server_name:\E(.+)$/) {
				$perm{$1} = $e;
			}
		}
		if (%perm) {
			for my $t (@$tools) {
				if (!exists $perm{$t}) {
					push @{$res{missing_permissions}}, "mcp:$server_name:$t";
				}
			}
			$res{perm_entry} = $pt_e;
		}
	}

	my @problems = (@{$res{missing}}, @{$res{disabled}}, @{$res{stale}}, @{$res{missing_permissions}});
	$res{ok} = @problems ? 0 : 1;
	return \%res;
}

sub fix_file {
	my ($res, $tools, $server_name) = @_;
	my $orig = $res->{orig};
	my $clean = $res->{clean};
	my @edits;
	my @fixed;
	if ($res->{tools_entry} && @{$res->{disabled_entries} || []}) {
		for my $e (@{$res->{disabled_entries}}) {
			push @edits, [ $e->{value_pos}, $e->{value_end} - $e->{value_pos}, 'true' ];
			push @fixed, "enabled $e->{key}";
		}
	}
	if ($res->{tools_entry} && @{$res->{missing}}) {
		my @items = map { qq{"$_": true} } @{$res->{missing}};
		my ($eds, $err) = insert_members($orig, $clean, $res->{tools_entry}, \@items);
		if ($eds) {
			push @edits, @$eds;
			push @fixed, "added tools: @{$res->{missing}}";
		}
	}
	if ($res->{perm_entry} && @{$res->{missing_permissions}}) {
		my @items = map { qq{"$_": {\n  "default": "allow"\n}} } @{$res->{missing_permissions}};
		my ($eds, $err) = insert_members($orig, $clean, $res->{perm_entry}, \@items);
		if ($eds) {
			push @edits, @$eds;
			push @fixed, "added permissions: @{$res->{missing_permissions}}";
		}
	}
	return ([], undef) unless @edits;
	my ($new, $err) = apply_edits($orig, \@edits);
	return (undef, $err) if defined $err;
	my $path = $res->{settings};
	my $stamp = POSIX::strftime('%Y%m%d-%H%M%S', gmtime);
	my $bak = "$path.bak-mcp-profile-check-$stamp";
	my $seq = 1;
	while (-e $bak) { $bak = "$path.bak-mcp-profile-check-$stamp-" . ++$seq }
	copy($path, $bak) or return (undef, "cannot write backup $bak: $!");
	my $dir = $path;
	$dir =~ s{[^/]+$}{};
	my $tmp_name = $dir . '.mcp_profile_check.' . $$ . '.tmp';
	open my $out, '>:raw', $tmp_name or return (undef, "cannot write $tmp_name: $!");
	print $out $new;
	close $out or return (undef, "cannot close $tmp_name: $!");
	my $mode = (stat($path))[2];
	chmod($mode & 07777, $tmp_name) if defined $mode;
	rename($tmp_name, $path) or do { unlink $tmp_name; return (undef, "cannot replace $path: $!") };
	return (\@fixed, undef);
}

my %opt = (
	settings => (defined $ENV{'HOME'} && length $ENV{'HOME'} ? "$ENV{'HOME'}/.config/zed/settings.json" : ''),
	fix => 0,
	json => 0,
);
while (@ARGV) {
	my $a = shift @ARGV;
	if ($a eq '--settings') { $opt{settings} = shift @ARGV }
	elsif ($a eq '--profile') { $opt{profile} = shift @ARGV }
	elsif ($a eq '--server') { $opt{server} = shift @ARGV }
	elsif ($a eq '--server-name') { $opt{server_name} = shift @ARGV }
	elsif ($a eq '--fix') { $opt{fix} = 1 }
	elsif ($a eq '--json') { $opt{json} = 1 }
	elsif ($a eq '--help' || $a eq '-h') { usage(); exit 0 }
	else { fail("unknown argument: $a") }
}
my $server_name = $opt{server_name} // $SERVER_NAME;
my $server = $opt{server} // $SERVER_DEFAULT;
fail('no settings file named; pass --settings PATH') unless defined $opt{settings} && length $opt{settings};
fail("settings file not found: $opt{settings}") unless -f $opt{settings};

my ($tools, $serr) = server_tools($server);
fail($serr) unless $tools;

my $res = analyze($opt{settings}, $tools, $opt{profile}, $server_name);
fail($res->{error}) if $res->{error};

my @fixed;
if ($opt{fix} && !$res->{ok}) {
	my ($f, $ferr) = fix_file($res, $tools, $server_name);
	fail($ferr) if defined $ferr;
	if ($f && @$f) {
		my $again = analyze($opt{settings}, $tools, $opt{profile}, $server_name);
		fail($again->{error}) if $again->{error};
		$res = $again;
		@fixed = @$f;
	}
}

if ($opt{json}) {
	my $J = JSON::PP->new->utf8->canonical;
	my %out = (
		ok => $res->{ok} ? JSON::PP::true() : JSON::PP::false(),
		settings => $res->{settings},
		profile => $res->{profile},
		server_name => $server_name,
		tools => $res->{tools},
		missing => $res->{missing},
		disabled => $res->{disabled},
		stale => $res->{stale},
		missing_permissions => $res->{missing_permissions},
		enable_all => $res->{enable_all} ? JSON::PP::true() : JSON::PP::false(),
		fixed => \@fixed,
	);
	print $J->encode(\%out), "\n";
	exit($res->{ok} ? 0 : 1);
}

if ($res->{ok}) {
	my $n = scalar @{$res->{tools}};
	print "mcp_profile_check: OK - profile $res->{profile} enables all $n tools in $res->{settings}\n";
	print "mcp_profile_check: fixed " . join('; ', @fixed) . "\n" if @fixed;
	exit 0;
}
print "mcp_profile_check: drift in $res->{settings} (profile $res->{profile})\n";
print "  profile map is not consulted (enable_all_context_servers is true)\n" if $res->{enable_all};
print "  missing from context_servers.$server_name.tools: " . join(', ', @{$res->{missing}}) . "\n" if @{$res->{missing}};
print "  disabled in context_servers.$server_name.tools: " . join(', ', @{$res->{disabled}}) . "\n" if @{$res->{disabled}};
print "  stale (not advertised by the server): " . join(', ', @{$res->{stale}}) . "\n" if @{$res->{stale}};
print "  missing from agent.tool_permissions.tools: " . join(', ', @{$res->{missing_permissions}}) . "\n" if @{$res->{missing_permissions}};
print "  fixed " . join('; ', @fixed) . "\n" if @fixed;
exit 1;
