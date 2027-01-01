#!/usr/bin/perl
# tests-for: scripts/jawnql_import_retrieval.pl
# covers:    jawnql slice 11 (job 00001035): jawnql_import_retrieval.pl reads
#            the local memory/code/semantic index fixtures, emits deterministic
#            retrieval_index JSONL rows (RetrievalDoc::to_json_line key order
#            and index:pointer storage keys), writes rows + manifest
#            watermarks, verifies freshness/tamper detection, never alters the
#            source index files, and pushes rows to a fake jawnqld via
#            DBD::JawnQL Commit retrieval_index.

use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Socket::UNIX ();
use JSON::PP ();
use POSIX ();
use Socket qw(SOCK_STREAM);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/jawnql_import_retrieval.pl";
unshift @INC, "$root/lib";
require DBI;

ok(-f $script, 'the retrieval importer script exists');

sub run_script {
	my (@args) = @_;
	pipe(my $rd, my $wr) or die "pipe: $!";
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		close $rd;
		open(STDOUT, '>&', $wr) or POSIX::_exit(127);
		close $wr;
		exec($^X, $script, @args);
		POSIX::_exit(127);
	}
	close $wr;
	local $/;
	my $out = <$rd>;
	$out = '' unless defined $out;
	close $rd;
	waitpid($pid, 0);
	my $rc = $? >> 8;
	return ($rc, $out);
}

sub read_bytes {
	my ($path) = @_;
	open my $fh, '<:raw', $path or return undef;
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return defined $bytes ? $bytes : '';
}

sub write_bytes {
	my ($path, $bytes) = @_;
	open my $fh, '>:raw', $path or die "write $path: $!";
	print $fh $bytes;
	close $fh;
	return 1;
}

sub sha_file {
	my ($path) = @_;
	my $bytes = read_bytes($path);
	return defined $bytes ? sha256_hex($bytes) : 'missing';
}

my $dir = tempdir(CLEANUP => 1);
my $run = "$dir/run";
make_path($run);
my $memory_db = "$run/memory_index.db";
my $code_db = "$run/code_index.db";
my $semantic_json = "$run/semantic_index.json";

# --- fixtures: real MemoryIndex/CodeIndex/Semantic shapes -------------------
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$memory_db", '', '', {
		RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1,
	});
	$dbh->do('create table chunk (id text primary key, source text, uuid text, app text, ts int, seq int, title text, title_words text, excerpt text, words text, text_hash text, dim int, vector blob)');
	$dbh->do('create table meta (k text primary key, v text)');
	$dbh->do('insert into chunk (id, source, uuid, app, ts, seq, title, excerpt, words, dim) values (?,?,?,?,?,?,?,?,?,?)',
		undef, 'note:note-1:0', 'note', 'note-1', 'notes', 1700000001000, 0,
		'Garden gate', 'the garden gate code', 'garden gate code', 0);
	$dbh->do('insert into chunk (id, source, uuid, app, ts, seq, title, excerpt, words, dim) values (?,?,?,?,?,?,?,?,?,?)',
		undef, 'appointment:appt-1:0', 'appointment', 'appt-1', 'appointments',
		1700000002000, 0, 'Dentist', 'bring insurance card', 'bring insurance card', 0);
	$dbh->do('insert into meta (k, v) values (?,?)', undef, 'built_at', '1700000003000');
	$dbh->do('insert into meta (k, v) values (?,?)', undef, 'model', 'test-embed');
	$dbh->do('insert into meta (k, v) values (?,?)', undef, 'backend', 'lexical');
	$dbh->do('insert into meta (k, v) values (?,?)', undef, 'source_watermark', 'wm-mem-1');
	$dbh->do('insert into meta (k, v) values (?,?)', undef, 'count', '2');
	$dbh->disconnect;
}
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$code_db", '', '', {
		RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1,
	});
	$dbh->do('create table chunk (id text primary key, path text, name text, kind text, start int, "end" int, words text, text_hash text, dim int, vector blob)');
	$dbh->do('create table meta (k text primary key, v text)');
	$dbh->do('insert into chunk (id, path, name, kind, start, "end", words, dim) values (?,?,?,?,?,?,?,?)',
		undef, 'src-1', 'lib/Foo.pm', 'foo_bar', 'source', 10, 20,
		'sub foo_bar garden gate', 0);
	$dbh->do('insert into chunk (id, path, name, kind, start, "end", words, dim) values (?,?,?,?,?,?,?,?)',
		undef, 'job-42', 'job:42', '42 Fix the gate', 'job', 0, 0,
		'job 42 fix gate', 0);
	$dbh->do('insert into chunk (id, path, name, kind, start, "end", words, dim) values (?,?,?,?,?,?,?,?)',
		undef, 'msg-m1', 'message:m1', 'm1', 'message', 0, 0,
		'message about gate', 0);
	$dbh->do('insert into meta (k, v) values (?,?)', undef, 'indexed_commit', 'c0ffee');
	$dbh->do('insert into meta (k, v) values (?,?)', undef, 'built_at', '1700000004000');
	$dbh->do('insert into meta (k, v) values (?,?)', undef, 'model', 'code-embed');
	$dbh->do('insert into meta (k, v) values (?,?)', undef, 'dim', '0');
	$dbh->disconnect;
}
{
	my $sem = {
		version => 4, dim => 2, backend => 'model', model => 'sem-embed',
		built_at => 1700000005000, source_hash => 'sem-hash-1',
		docs => [
			{ id => 'action:mailbox/count', app => 'mailbox', title => 'Count threads',
				kind => 'action', action => 'count', action_kind => 'read',
				text => 'count threads in a folder', vector => [ 0.5, -0.25 ] },
			{ id => 'notes', app => 'notes', title => 'Notes', kind => 'doc',
				action_kind => '', head_words => [ 'notes', 'records' ],
				body_words => [ 'write', 'read' ], vector => [ 0.25, 0.75 ] },
			{ id => 'learned:u1', app => 'mailbox', title => 'How many threads',
				kind => 'learned-action', action => 'count', action_kind => 'read',
				text => 'how many threads in my inbox' },
		],
	};
	write_bytes($semantic_json,
		JSON::PP->new->canonical(1)->utf8(1)->encode($sem));
}

my %before = map { $_ => sha_file($_) } ($memory_db, $code_db, $semantic_json);

# --- dry run: reports counts, writes nothing -------------------------------
{
	my ($rc, $out) = run_script('--root', $dir, '--dry-run', '--json');
	is($rc, 0, 'dry-run exits 0') or diag($out);
	my $sum = eval { JSON::PP->new->utf8(1)->decode($out) };
	ok(ref $sum eq 'HASH', 'dry-run prints a JSON summary') or diag($out);
	is($sum->{'total_rows'}, 8, 'dry-run counts all eight fixture rows');
	is($sum->{'indexes'}{'memory'}{'rows'}, 2, 'memory rows are counted');
	is($sum->{'indexes'}{'code'}{'rows'}, 3, 'code rows are counted');
	is($sum->{'indexes'}{'semantic'}{'rows'}, 3, 'semantic rows are counted');
	is($sum->{'indexes'}{'memory'}{'present'}, 1, 'the memory index is present');
	ok(!-e "$run/retrieval-import/retrieval_index.jsonl",
		'dry-run does not write a rows file');
	ok(!-e "$run/retrieval-import/retrieval_manifest.json",
		'dry-run does not write a manifest');
}

# --- write: deterministic rows + manifest watermarks -----------------------
my $out_dir = "$dir/out";
my $rows_path = "$out_dir/retrieval_index.jsonl";
my $manifest_path = "$out_dir/retrieval_manifest.json";
my (@lines, %by_key, $manifest);
{
	my ($rc, $out) = run_script('--root', $dir, '--write', '--out', $out_dir, '--json');
	is($rc, 0, 'write exits 0') or diag($out);
	my $sum = eval { JSON::PP->new->utf8(1)->decode($out) };
	ok(ref $sum eq 'HASH', 'write prints a JSON summary') or diag($out);
	is($sum->{'total_rows'}, 8, 'write reports eight rows');
	ok(-f $rows_path, 'write creates retrieval_index.jsonl');
	ok(-f $manifest_path, 'write creates retrieval_manifest.json');
	my $raw = read_bytes($rows_path) // '';
	@lines = grep { length } split /\n/, $raw;
	is(scalar @lines, 8, 'the rows file has one line per document');
	my $expected = '{"action_kind":"","app":"notes","index":"memory","kind":"note","pointer":"note:note-1","text":"the garden gate code","title":"Garden gate","ts":1700000001000,"uuid":"note-1","visibility":"house"}';
	my ($exact) = grep { /\Q"pointer":"note:note-1"\E/ } @lines;
	is($exact, $expected, 'the memory note row matches RetrievalDoc::to_json_line key order');
	foreach my $line (@lines) {
		my $row = eval { JSON::PP->new->utf8(1)->decode($line) };
		ok(ref $row eq 'HASH', 'each row line is valid JSON');
		next unless ref $row eq 'HASH';
		$by_key{ $row->{'index'} . '|' . $row->{'pointer'} } = $row;
	}
	my $note = $by_key{'memory|note:note-1'};
	is($note->{'kind'}, 'note', 'a note chunk rows as kind note');
	is($note->{'app'}, 'notes', 'a note chunk carries its app');
	is($note->{'ts'}, 1700000001000, 'a note chunk carries its ts');
	is($note->{'text'}, 'the garden gate code', 'a note chunk carries its excerpt text');
	is($note->{'visibility'}, 'house', 'a note chunk is house-visible');
	ok(!exists $note->{'vector'}, 'a memory row without a dense vector omits the key');
	my $appt = $by_key{'memory|appointment:appt-1'};
	is($appt->{'kind'}, 'appointment', 'an appointment note rows as appointment');
	is($appt->{'pointer'}, 'appointment:appt-1', 'an appointment note pointer names the record');
	my $src = $by_key{'code|lib/Foo.pm:10-20'};
	is($src->{'kind'}, 'source', 'a source chunk rows as source');
	is($src->{'title'}, 'foo_bar', 'a source chunk uses its symbol name as title');
	is($src->{'text'}, 'sub foo_bar garden gate', 'a source chunk carries its words line');
	is($src->{'uuid'}, 'src-1', 'a source chunk carries its chunk id as uuid');
	my $job = $by_key{'code|job:42'};
	is($job->{'kind'}, 'job', 'a job chunk rows as job');
	is($job->{'uuid'}, '42', 'a job pointer uses the job id');
	my $msg = $by_key{'code|message:m1'};
	is($msg->{'kind'}, 'message', 'a message chunk rows as message');
	my $act = $by_key{'semantic|action:mailbox/count'};
	is($act->{'kind'}, 'action', 'a semantic action rows as action');
	is($act->{'action_kind'}, 'read', 'a semantic action carries action_kind');
	is($act->{'app'}, 'mailbox', 'a semantic action carries its app');
	is_deeply($act->{'vector'}, [ 0.5, -0.25 ], 'a semantic row carries its dense vector');
	my $learned = $by_key{'semantic|learned:u1'};
	is($learned->{'text'}, 'how many threads in my inbox', 'a semantic row carries its text');
	ok(!exists $learned->{'vector'}, 'a semantic row without a vector omits the key');
	my $doc = $by_key{'semantic|notes'};
	like($doc->{'text'}, qr/notes/, 'a hashed semantic row reconstructs searchable text');
	$manifest = eval { JSON::PP->new->utf8(1)->decode(read_bytes($manifest_path)) };
	ok(ref $manifest eq 'HASH', 'the manifest is valid JSON');
	is($manifest->{'total_rows'}, 8, 'the manifest records the total row count');
	is($manifest->{'rows_sha256'}, sha256_hex($raw), 'the manifest pins the rows sha256');
	is($manifest->{'indexes'}{'memory'}{'rows'}, 2, 'the manifest records memory rows');
	is($manifest->{'indexes'}{'memory'}{'watermark'}{'built_at'}, 1700000003000,
		'the manifest records the memory built_at watermark');
	is($manifest->{'indexes'}{'memory'}{'watermark'}{'source_watermark'}, 'wm-mem-1',
		'the manifest records the memory source watermark');
	is($manifest->{'indexes'}{'code'}{'watermark'}{'indexed_commit'}, 'c0ffee',
		'the manifest records the code indexed_commit watermark');
	is($manifest->{'indexes'}{'semantic'}{'watermark'}{'source_hash'}, 'sem-hash-1',
		'the manifest records the semantic source_hash watermark');
	is($manifest->{'freshness'}{'semantic'}{'watermark'}{'built_at'}, 1700000005000,
		'the manifest records freshness watermarks per index');
}

is(sha_file($memory_db), $before{$memory_db}, 'the memory index DB is not altered');
is(sha_file($code_db), $before{$code_db}, 'the code index DB is not altered');
is(sha_file($semantic_json), $before{$semantic_json}, 'the semantic index JSON is not altered');

# --- verify: fresh passes, tampered rows and a changed source fail ----------
{
	my ($rc, $out) = run_script('--root', $dir, '--verify', '--out', $out_dir, '--json');
	is($rc, 0, 'verify passes on a fresh import') or diag($out);
	my $sum = eval { JSON::PP->new->utf8(1)->decode($out) };
	is(ref $sum eq 'HASH' ? $sum->{'verify'}{'ok'} : undef, 1, 'verify reports ok');
	is_deeply(ref $sum eq 'HASH' ? $sum->{'verify'}{'problems'} : undef, [],
		'verify reports no problems');
}
{
	my $saved = read_bytes($rows_path) // '';
	write_bytes($rows_path, $saved . qq({"action_kind":"","app":"","index":"memory","kind":"note","pointer":"tamper","text":"x","title":"x","ts":0,"uuid":"tamper","visibility":"house"}\n));
	my ($rc, $out) = run_script('--root', $dir, '--verify', '--out', $out_dir, '--json');
	ok($rc != 0, 'verify fails when the rows file is tampered');
	my $sum = eval { JSON::PP->new->utf8(1)->decode($out) };
	is(ref $sum eq 'HASH' ? $sum->{'verify'}{'ok'} : undef, 0, 'tampered verify reports not ok');
	like(join("\n", @{ ref $sum eq 'HASH' ? $sum->{'verify'}{'problems'} : [] }),
		qr/rows file differs|sha256 mismatch|row count mismatch/,
		'tampered verify names the rows mismatch');
	write_bytes($rows_path, $saved);
	($rc, $out) = run_script('--root', $dir, '--verify', '--out', $out_dir, '--json');
	is($rc, 0, 'verify passes again after restoring the rows file');
}
{
	my $sem = JSON::PP->new->utf8(1)->decode(read_bytes($semantic_json));
	$sem->{'source_hash'} = 'sem-hash-2-changed';
	$sem->{'built_at'} = 1700000009999;
	write_bytes($semantic_json, JSON::PP->new->canonical(1)->utf8(1)->encode($sem));
	my ($rc, $out) = run_script('--root', $dir, '--verify', '--out', $out_dir, '--json');
	ok($rc != 0, 'verify fails when a source index watermark changed');
	my $sum = eval { JSON::PP->new->utf8(1)->decode($out) };
	my $problems = ref $sum eq 'HASH' && ref $sum->{'verify'}{'problems'} eq 'ARRAY'
		? join("\n", @{ $sum->{'verify'}{'problems'} }) : '';
	like($problems, qr/semantic index source watermark changed|semantic index file changed/,
		'verify names the stale semantic index');
}

# --- socket push: Commit retrieval_index over a fake jawnqld ----------------
{
	my $sock_path = "$dir/jawnqld.sock";
	my $log_path = "$dir/commits.jsonl";
	my $server = IO::Socket::UNIX->new(
		Type => SOCK_STREAM, Local => $sock_path, Listen => 5,
	) or die "fake jawnqld listen: $!";
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if ($pid == 0) {
		$SIG{'TERM'} = sub { POSIX::_exit(0) };
		my $session = 99;
		my $token = '0123456789abcdef';
		my $commit = 0;
		while (my $conn = $server->accept) {
			my $read_exact = sub {
				my ($n) = @_;
				my $buf = '';
				my $complete = 1;
				while (length($buf) < $n) {
					my $chunk = '';
					my $got = sysread($conn, $chunk, $n - length $buf);
					if (!defined $got || $got <= 0) { $complete = 0; last; }
					$buf .= $chunk;
				}
				return $complete ? $buf : undef;
			};
			my $send = sub {
				my ($opcode, $id, $payload) = @_;
				print $conn pack('V C C v V', length $payload, $opcode, 0, 0, $id) . $payload;
				$conn->flush;
			};
			while (1) {
				my $head = $read_exact->(12);
				last unless defined $head;
				my ($len, $opcode, $flags, $reserved, $id) = unpack('V C C v V', $head);
				my $payload = $len ? $read_exact->($len) : '';
				last unless defined $payload;
				if ($opcode == 1) {
					$send->(6, $id, pack('Q<', $session) . $token);
				}
				elsif ($opcode == 16) {
					my ($sid, $tok) = unpack('Q< a16', substr($payload, 0, 24));
					my $body = substr($payload, 24);
					my ($version, $rop, $count) = unpack('C C V', substr($body, 0, 6));
					my $at = 6;
					my @rows;
					for (1 .. $count) {
						my ($rl) = unpack('V', substr($body, $at, 4));
						$at += 4;
						push @rows, substr($body, $at, $rl);
						$at += $rl;
					}
					if ($sid != $session || $tok ne $token) {
						$send->(7, $id, "SVC_UNAUTHORIZED\0bad session");
					}
					elsif ($version != 1 || $rop != 2 || $at != length $body) {
						$send->(7, $id, "SVC_BAD_FRAME\0expected a retrieval import");
					}
					else {
						open my $lfh, '>>:raw', $log_path;
						if ($lfh) {
							for my $value (@rows) {
								my $doc = eval { JSON::PP->new->utf8(1)->decode($value) };
								my $key = ref $doc eq 'HASH'
									? (($doc->{'index'} // '') . ':' . ($doc->{'pointer'} // '')) : '';
								print $lfh JSON::PP->new->utf8(1)->canonical(1)->encode({
									collection => 'retrieval_index', key => $key, value => $value,
								}), "\n";
							}
							close $lfh;
						}
						$commit++;
						$send->(6, $id, pack('C V V Q<', 1, scalar @rows, 1, $commit));
					}
				}
				elsif ($opcode == 4) {
					my ($sid, $tok) = unpack('Q< a16', substr($payload, 0, 24));
					my $body = substr($payload, 24);
					my $tag = ord(substr($body, 0, 1));
					my $at = 1;
					my $name = sub {
						my ($l) = unpack('v', substr($body, $at, 2));
						$at += 2;
						my $s = substr($body, $at, $l);
						$at += $l;
						return $s;
					};
					my $collection = $name->();
					my $key = $name->();
					my $vlen = unpack('V', substr($body, $at, 4));
					$at += 4;
					my $value = substr($body, $at, $vlen);
					if ($sid != $session || $tok ne $token) {
						$send->(7, $id, "SVC_UNAUTHORIZED\0bad session");
					}
					elsif ($tag != 2 || $collection ne 'retrieval_index') {
						$send->(7, $id, "SVC_BAD_FRAME\0expected a retrieval_index put");
					}
					else {
						open my $lfh, '>>:raw', $log_path;
						if ($lfh) {
							print $lfh JSON::PP->new->utf8(1)->canonical(1)->encode({
								collection => $collection, key => $key, value => $value,
							}), "\n";
							close $lfh;
						}
						$commit++;
						$send->(6, $id, pack('Q<', $commit));
					}
				}
				elsif ($opcode == 8) {
					$send->(6, $id, '');
					last;
				}
				else {
					$send->(7, $id, "SVC_UNSUPPORTED\0nope");
				}
			}
			close $conn;
		}
		POSIX::_exit(0);
	}
	$server->close;

	my ($rc, $out) = run_script('--root', $dir, '--socket', $sock_path, '--json');
	is($rc, 0, 'socket push exits 0') or diag($out);
	my $sum = eval { JSON::PP->new->utf8(1)->decode($out) };
	is(ref $sum eq 'HASH' ? $sum->{'pushed'} : undef, 8, 'socket push imports every row');
	is(ref $sum eq 'HASH' ? $sum->{'pages'} : undef, 1, 'socket push reports one packed page');
	is(ref $sum eq 'HASH' ? $sum->{'mode'} : undef, 'socket', 'socket push reports socket mode');
	my @commits = map { eval { JSON::PP->new->utf8(1)->decode($_) } }
		grep { length } split /\n/, (read_bytes($log_path) // '');
	is(scalar @commits, 8, 'the fake jawnqld saw eight imported rows');
	my %by_commit_key;
	foreach my $c (@commits) {
		next unless ref $c eq 'HASH';
		is($c->{'collection'}, 'retrieval_index', 'each Commit put targets retrieval_index');
		$by_commit_key{ $c->{'key'} } = $c->{'value'};
	}
	ok(exists $by_commit_key{'memory:note:note-1'}, 'the push key uses index:pointer for memory');
	ok(exists $by_commit_key{'code:lib/Foo.pm:10-20'}, 'the push key uses index:pointer for code');
	ok(exists $by_commit_key{'semantic:action:mailbox/count'}, 'the push key uses index:pointer for semantic');
	my $pushed_note = eval { JSON::PP->new->utf8(1)->decode($by_commit_key{'memory:note:note-1'} // '') };
	is(ref $pushed_note eq 'HASH' ? $pushed_note->{'pointer'} : undef, 'note:note-1',
		'the pushed value is the retrieval_index JSONL row');
	is(ref $pushed_note eq 'HASH' ? $pushed_note->{'text'} : undef, 'the garden gate code',
		'the pushed row keeps its excerpt text');
	kill 'KILL', $pid;
	waitpid($pid, 0);
}

# --- leaf window: recent rows plus pins; static code/semantic left to the hub --
{
	my $leaf_out = "$dir/leaf";
	my ($rc, $out) = run_script('--root', $dir, '--write', '--out', $leaf_out,
		'--leaf-window-ms', '0', '--leaf-now', '1700000002000',
		'--leaf-pin', 'memory:note:note-1', '--leaf-pin', 'code:lib/Foo.pm:10-20',
		'--json');
	is($rc, 0, 'leaf write exits 0') or diag($out);
	my $sum = eval { JSON::PP->new->utf8(1)->decode($out) };
	ok(ref $sum eq 'HASH', 'leaf write prints a JSON summary');
	is($sum->{'total_rows'}, 3, 'leaf mode keeps the recent row and the pinned rows');
	is($sum->{'leaf'}{'cutoff_ms'}, 1700000002000, 'leaf cutoff is now - window');
	is($sum->{'leaf'}{'pins'}, 2, 'leaf summary counts the pins');
	is($sum->{'indexes'}{'memory'}{'rows'}, 2, 'leaf keeps the recent memory row and the pinned note');
	is($sum->{'indexes'}{'code'}{'rows'}, 1, 'leaf keeps only the pinned code row');
	is($sum->{'indexes'}{'semantic'}{'rows'}, 0, 'leaf drops static semantic rows');
	my @lines = grep { length } split /\n/, (read_bytes("$leaf_out/retrieval_index.jsonl") // '');
	my %keys;
	foreach my $line (@lines) {
		my $row = eval { JSON::PP->new->utf8(1)->decode($line) };
		$keys{ $row->{'index'} . ':' . $row->{'pointer'} } = 1 if ref $row eq 'HASH';
	}
	ok($keys{'memory:appointment:appt-1'}, 'the recent appointment row is kept in leaf mode');
	ok($keys{'memory:note:note-1'}, 'the pinned note row is kept in leaf mode');
	ok($keys{'code:lib/Foo.pm:10-20'}, 'the pinned code row is kept in leaf mode');
	ok(!$keys{'semantic:action:mailbox/count'}, 'unpinned static semantic rows are dropped in leaf mode');
}

done_testing();
