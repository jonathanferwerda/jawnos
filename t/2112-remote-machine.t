# tests-for: scripts/remote_machine.pl .agents/skills/remote-machine/SKILL.md .agents/skills/laptop-webui-screenshot/SKILL.md .agents/skills/webui-asset-border-diagnostics/SKILL.md
# covers:    the remote-machine resolver resolves a peer by signatorial/name from
#           remote_machines, prefers the stable fqdn/tailnet address over a
#           stale ip, reads ssh user/port/key from the roster or ~/.ssh/config,
#           and refuses ambiguous or unknown names instead of guessing.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use JSON::PP qw(decode_json);
use DBI ();
use Test::More;

my $root = "$FindBin::Bin/..";
my $script = "$root/scripts/remote_machine.pl";
ok(-f $script, 'scripts/remote_machine.pl exists');

my $dir = tempdir(CLEANUP => 1);
my $home = "$dir/home";
mkdir $home;
mkdir "$home/.ssh";
write_file("$home/.ssh/config", <<'SSH');
Host laptop
	HostName 198.51.100.10
	Port 8022
	User alice
	IdentityFile ~/.ssh/id_ed25519_github
	IdentitiesOnly yes

Host jawnos-dev
	HostName 198.51.100.11
	Port 8022
	User bob
	IdentityFile ~/.ssh/id_ed25519
	IdentitiesOnly yes
SSH
write_file("$home/.ssh/id_ed25519", "fixture key\n");
write_file("$home/.ssh/id_ed25519_github", "fixture key\n");
chmod 0600, "$home/.ssh/id_ed25519", "$home/.ssh/id_ed25519_github";

my $db = "$dir/jawnos.db";
my $handle = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
$handle->do(q{
	CREATE TABLE remote_machines (
		uuid TEXT, signatorial TEXT, hostname TEXT, fqdn TEXT,
		ip TEXT, tailnet_ip TEXT, data TEXT, network TEXT,
		device TEXT, status TEXT, connection TEXT, port TEXT
	)
});
my $insert = $handle->prepare('INSERT INTO remote_machines (uuid, signatorial, hostname, fqdn, ip, tailnet_ip, data, network, device, status, connection, port) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)');
$insert->execute('u-laptop', 'sig-laptop', 'Laptop', 'localhost', '198.51.100.90', '100.64.0.2',
	'{"ssh_port":8022}', '{}', 'computer', 'connected', 'active', '45545');
$insert->execute('u-table', 'sig-table', 'Table', 'table.invalid', '198.51.100.91', '100.64.0.3',
	'{"ssh_port":8022}', '{"lan":{"ip":"192.0.2.55"}}', 'computer', 'connected', 'active', '45545');
$insert->execute('u-phone', 'sig-phone', 'Phone', '', '', '',
	'{"ssh_port":8023,"ssh_user":"u0_a369"}', '{"lan":{"ip":"192.0.2.44"}}', 'mobile', 'connected', 'active', '45545');
$insert->execute('u-tablet', 'sig-tablet', 'Tablet', '', '198.51.100.92', '',
	'{}', '{}', 'computer', 'connected', 'active', '45545');
$insert->finish;
$handle->disconnect;

sub run_script {
	my $mode = shift @_;
	my @args = @_;
	my $err = gensym;
	local $ENV{'HOME'} = $home;
	my $pid = open3(my $in, my $out, $err, $^X, $script, $mode, '--db', $db, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# --- resolve by signatorial, preferring the resolvable fqdn over a stale ip ---
{
	my ($rc, $out) = run_script('resolve', 'sig-laptop', '--json');
	is($rc, 0, 'signatorial resolve succeeds');
	my $res = eval { decode_json($out) };
	ok(ref $res eq 'HASH', 'and prints JSON') or diag($out);
	is($res->{'address'}, 'localhost', 'the fqdn wins even though the stored ip is stale');
	is($res->{'source'}, 'fqdn', 'and names fqdn as the source');
	is($res->{'user'}, 'alice', 'the ssh config Host block supplies the user');
	is($res->{'identity'}, "$home/.ssh/id_ed25519_github", 'and the identity key');
	is($res->{'port'}, 8022, 'the port is the row ssh_port');
	is($res->{'target'}, 'alice@localhost', 'the target is user@address');
}

# --- hostname lookup and --print ---------------------------------------------
{
	my ($rc, $out) = run_script('resolve', 'Laptop', '--print', 'target');
	is($rc, 0, 'hostname resolve succeeds');
	is($out, "alice\@localhost\n", '--print target prints user@address');
	my ($rc2, $out2) = run_script('resolve', 'sig-laptop', '--print', 'address');
	is($rc2, 0, '--print address succeeds');
	is($out2, "localhost\n", '--print address prints only the host');
	my ($rc3, $out3) = run_script('resolve', 'sig-laptop', '--address', '198.51.100.77', '--print', 'address');
	is($rc3, 0, '--address overrides the roster address');
	is($out3, "198.51.100.77\n", 'and the override is what is printed');
}

# --- unresolvable fqdn falls back to the tailnet ip --------------------------
{
	my ($rc, $out) = run_script('resolve', 'sig-table', '--json');
	is($rc, 0, 'table resolves');
	my $res = eval { decode_json($out) };
	is($res->{'address'}, '100.64.0.3', 'an unresolvable fqdn falls back to tailnet_ip');
	is($res->{'source'}, 'tailnet_ip', 'and names the source');
	is($res->{'user'}, 'jawn', 'without a config block the default user is jawn');
	is($res->{'identity'}, "$home/.ssh/id_ed25519", 'and the first existing default key');
}

# --- LAN address and roster ssh_user/port ------------------------------------
{
	my ($rc, $out) = run_script('resolve', 'sig-phone', '--json');
	is($rc, 0, 'phone resolves from its LAN map');
	my $res = eval { decode_json($out) };
	is($res->{'address'}, '192.0.2.44', 'the network map supplies the literal address');
	is($res->{'source'}, 'lan:lan', 'and names the interface');
	is($res->{'user'}, 'u0_a369', 'the row ssh_user is read when present');
	is($res->{'port'}, 8023, 'and the row ssh_port');
}

# --- ssh mode dry-run carries the resolved details ---------------------------
{
	my ($rc, $out) = run_script('ssh', '--dry-run', 'Laptop', '--', 'echo', 'hi');
	is($rc, 0, 'ssh dry-run succeeds');
	like($out, qr/^ssh /, 'it plans an ssh command');
	like($out, qr/-p 8022/, 'with the resolved port');
	like($out, qr/-i \Q$home\E\/\.ssh\/id_ed25519_github/, 'with the ssh config key');
	ok(index($out, 'alice@localhost') >= 0, 'to the resolved target') or diag($out);
	like($out, qr/echo hi$/, 'and passes the remote command');
	my ($rc2, $out2) = run_script('ssh', 'Table', '--dry-run', '--json');
	is($rc2, 0, 'script options after the machine name are accepted');
	ok(index($out2, 'jawn@100.64.0.3') >= 0, 'using the fallback target') or diag($out2);
}

# --- ambiguous, unknown and addressless rows are refused ---------------------
{
	my ($rc, $out, $err) = run_script('resolve', 'tab', '--json');
	is($rc, 3, 'an ambiguous substring is refused');
	like($err, qr/more than one machine/, 'naming the ambiguity');
	like($err, qr/Table.*Tablet/s, 'and listing both candidates');
	is($out, '', 'with no JSON on stdout');

	my ($rc2, $out2, $err2) = run_script('resolve', 'no-such-machine');
	is($rc2, 3, 'an unknown machine is refused');
	like($err2, qr/no machine matches/, 'saying it was not found');
	is($out2, '', 'with no answer');
}

# --- list --------------------------------------------------------------------
{
	my ($rc, $out) = run_script('list', '--json');
	is($rc, 0, 'list succeeds');
	my $rows = eval { decode_json($out) };
	ok(ref $rows eq 'ARRAY' && @$rows == 4, 'one row per remote_machines entry') or diag($out);
	my %by = map { $_->{'signatorial'} => $_ } @$rows;
	is($by{'sig-laptop'}{'address'}, 'localhost', 'list resolves the laptop fqdn');
	is($by{'sig-table'}{'address'}, '100.64.0.3', 'list resolves the table tailnet ip');
	my ($rch, $outh) = run_script('list');
	is($rch, 0, 'human list succeeds');
	like($outh, qr/sig-laptop\tLaptop\tlocalhost\tlocalhost\tfqdn\t8022/, 'and prints the tab-separated row');
}

# --- the skill and map carry the rule ---------------------------------------
{
	my $skill = read_file("$root/.agents/skills/remote-machine/SKILL.md");
	like($skill, qr/^---\nname: remote-machine\n/m, 'the remote-machine skill has its name');
	like($skill, qr/description: .*signatorial/s, 'and a description naming signatorial');
	like($skill, qr/remote_machine\.pl ssh/, 'and shows the ssh command');
	like($skill, qr/\.secrets\/ssh\.txt/, 'and says not to read the old secrets file for an address');
	my $map = read_file("$root/AGENTS.md");
	like($map, qr/^- `remote-machine` —/m, 'the map indexes the skill');
	like($map, qr/Remote machines by signatorial/, 'and states the rule');
	my $shot = read_file("$root/.agents/skills/laptop-webui-screenshot/SKILL.md");
	like($shot, qr/remote_machine\.pl ssh laptop/, 'the laptop screenshot skill uses the resolver');
	my $border = read_file("$root/.agents/skills/webui-asset-border-diagnostics/SKILL.md");
	like($border, qr/remote_machine\.pl ssh laptop/, 'the border diagnostics skill uses the resolver too');
}

done_testing();
