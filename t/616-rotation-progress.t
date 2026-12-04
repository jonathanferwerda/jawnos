# tests-for: lib/JawnOS/Domain/Crypt.pm lib/JawnOS/Domain/House2.pm lib/JawnOS/Domain/Folders.pm lib/JawnOS/Domain/Key.pm lib/JawnOS/Domain/Loader.pm perl/jobs.pl lib/JawnOS/Routes/manager_security.pm lib/JawnOS/Controller/manager_security.pm lib/JawnOS/Controller/manager_misc3.pm templates/security/recovery.html.ep public/js/manager/security.js templates/folders/folders.html.ep public/js/manager/folders/02_archive_and_keyboard.js perl/help/topics_configure.pl perl/help/topics_apps.pl
# covers:    rotation_status() answers from the pending marker, the controller's
#           progress row, the queue's own notes and the last-completed row, and
#           walks no files. A marker carries the queue's key_job and files_job
#           ids and the push flag; an old marker without them still answers. The
#           marker now lives through the file walk and the push: the local
#           rotation names the files phase and writes progress, the tagged file
#           job keeps the counts live and finalizes on its last slice (even with
#           zero files), the push only records its phase, and the resume is
#           phase-aware. GET /manager/security/rotation_status is session-gated
#           and answers JSON.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

my $root = root();

for my $name (qw(
	rotation_status rotation_progress_write rotation_last_write
	rotation_resume_check rotation_marker_read rotation_marker_update
	folders_reseal_job
	db_select db_insert db_delete setting_setter
)) {
	subs::preload($name);
}

# --- the fakes the status reads ---------------------------------------------
{
	package FakeRotationJob;
	sub new { return bless { info => $_[1] || {} }, $_[0] }
	sub info { return $_[0]->{'info'} }

	package FakeRotationBackend;
	sub new { return bless { jobs => $_[1] || [] }, $_[0] }
	sub list_jobs {
		my ($self) = @_;
		return { jobs => $self->{'jobs'}, total => scalar @{ $self->{'jobs'} } };
	}

	package FakeRotationMinion;
	sub new {
		my ($class, %arg) = @_;
		my $jobs = $arg{'jobs'} || {};
		return bless {
			jobs     => $jobs,
			backend  => FakeRotationBackend->new($arg{'list'} || []),
			enqueued => [],
			next_id  => $arg{'next_id'} || 900,
		}, $class;
	}
	sub job {
		my ($self, $id) = @_;
		return undef unless defined $id && exists $self->{'jobs'}{$id};
		return FakeRotationJob->new($self->{'jobs'}{$id});
	}
	sub backend { return $_[0]->{'backend'} }
	sub enqueue {
		my ($self, $task, $args, $options) = @_;
		my $id = $self->{'next_id'}++;
		push @{ $self->{'enqueued'} }, { id => $id, task => $task, args => $args, options => $options };
		return $id;
	}
	sub enqueued { return $_[0]->{'enqueued'} }

	package FakeRotationRunJob;
	sub new { return bless { notes => {}, finished => undef, failed => undef }, $_[0] }
	sub note { my ($self, %note) = @_; $self->{'notes'}{$_} = $note{$_} for keys %note; return 1 }
	sub info { return { notes => $_[0]->{'notes'} } }
	sub finish { $_[0]->{'finished'} = $_[1]; return 1 }
	sub fail { $_[0]->{'failed'} = $_[1]; return 0 }

	package FakeRotationRows;
	sub new { return bless { hashes => $_[1] || [] }, $_[0] }
	sub hashes { return $_[0]->{'hashes'} }
}

sub clear_rotation_rows {
	foreach my $setting (qw(rotation_pending rotation_progress rotation_last)) {
		subs::db_delete('settings', { app => '__president', setting => $setting, device => 'all' });
	}
}

sub put_rotation_row {
	my ($setting, $value) = @_;
	subs::db_insert('settings', {
		app => '__president', setting => $setting, device => 'all',
		value => encode_json($value),
		timestamp => subs::rightNow(), server_time => subs::rightNow(),
	});
}

# Every status read gets a minion; the default one has nothing.
sub status_with {
	my (%arg) = @_;
	my $minion = $arg{'minion'} || FakeRotationMinion->new();
	no warnings 'redefine';
	local *subs::minion_grabber = sub { $minion };
	local $subs::device = $arg{'device'} || 'computer';
	return subs::rotation_status();
}

# --- the shape with nothing running ------------------------------------------
clear_rotation_rows();
{
	my $s = status_with();
	is($s->{'pending'}, 0, 'no marker means nothing is pending');
	is($s->{'phase'}, 'unknown', 'and no last rotation leaves the phase unknown');
	is($s->{'controller'}, 0, 'a computer is not a controller');
	is($s->{'push'}, 0, 'nothing is waiting to push');
	is($s->{'last'}, undef, 'no last-completed row');
	ok(ref $s->{'counts'} eq 'HASH' && !scalar keys %{ $s->{'counts'} }, 'counts is an empty hash');
	ok(!defined $s->{'key_reseal'} && !defined $s->{'folders_reseal'}, 'no job state to report');
	ok(!defined $s->{'progress'}, 'and no progress sentence');
}

# --- a last-completed rotation ----------------------------------------------
clear_rotation_rows();
put_rotation_row('rotation_last', { at => 1700000000000, settings => 4, security => 3, links => 2, files => 9 });
{
	my $s = status_with();
	is($s->{'pending'}, 0, 'a last row is not a pending rotation');
	is($s->{'phase'}, 'done', 'it makes the phase done');
	is($s->{'last'}{'at'}, 1700000000000, 'the last rotation carries its time');
	is($s->{'last'}{'settings'}, 4, 'and its database count');
	is($s->{'last'}{'files'}, 9, 'and its file count');
}

# --- a marker carries the jobs and the push ---------------------------------
clear_rotation_rows();
put_rotation_row('rotation_pending', {
	before => 1700000001000, push => 1, key_job => 77, files_job => 78,
});
{
	my $minion = FakeRotationMinion->new(jobs => {
		77 => { id => 77, state => 'finished', task => 'key_reseal',
			result => { settings => 5, security => 2, links => 1 } },
		78 => { id => 78, state => 'active', task => 'folders_reseal',
			notes => { progress => 're-sealed 120, current 40 of 340 sealed files', cursor => '/home/a' } },
	});
	my $s = status_with(minion => $minion);
	is($s->{'pending'}, 1, 'the marker is pending');
	is($s->{'before'}, 1700000001000, 'the marker start is reported');
	is($s->{'push'}, 1, 'the push flag is reported');
	is($s->{'phase'}, 'files', 'a finished sweep with an active file walk is the files phase');
	is($s->{'key_reseal'}{'state'}, 'finished', 'the key job state is read from the queue');
	is($s->{'folders_reseal'}{'state'}, 'active', 'and so is the file job state');
	is($s->{'folders_reseal'}{'cursor'}, '/home/a', 'with its cursor');
	is($s->{'counts'}{'settings'}, 5, 'the sweep counts are reported');
	is($s->{'counts'}{'security'}, 2, 'including security');
	is($s->{'counts'}{'links'}, 1, 'and links');
	like($s->{'progress'} // '', qr/re-sealed 120/, 'the progress sentence comes from the file job note');
}

# --- a controller's own progress row ----------------------------------------
clear_rotation_rows();
put_rotation_row('rotation_pending', { before => 1700000002000, push => 1 });
put_rotation_row('rotation_progress', { phase => 'files', cursor => '/home/b', resealed => 120, files => 340, at => 1700000003000 });
{
	my $s = status_with(device => 'controller');
	is($s->{'controller'}, 1, 'a controller knows it is one');
	is($s->{'phase'}, 'files', 'the progress row names the phase');
	is($s->{'counts'}{'resealed'}, 120, 'the re-sealed count is read from the progress row');
	is($s->{'counts'}{'files'}, 340, 'and the total sealed files');
	is($s->{'progress'}, 're-sealing 120 of 340 files', 'with a progress sentence the screen can show');
}

# --- an older marker still answers -----------------------------------------
clear_rotation_rows();
put_rotation_row('rotation_pending', { before => 1700000004000 });
{
	my $s = status_with();
	is($s->{'pending'}, 1, 'an old marker is still pending');
	is($s->{'push'}, 0, 'a missing push flag means no push');
	ok(!defined $s->{'key_reseal'} && !defined $s->{'folders_reseal'}, 'and no job ids are invented');
	is($s->{'phase'}, 'queued', 'it falls back to queued');
}

# --- the marker, progress and last rows have one writer each ---------------
sub sub_body {
	my ($rel, $name) = @_;
	my $text = read_file("$root/$rel");
	return $1 if $text =~ /^sub\s+\Q$name\E[^\n]*\n(.*?)^\}/ms;
	return '';
}

like(sub_body('lib/JawnOS/Domain/House2.pm', 'vault_pull_from_peer'),
	qr/key_job.*files_job/s, 'a pull stores both queue ids in the marker');
like(sub_body('lib/JawnOS/Domain/House2.pm', 'vault_pull_from_peer'),
	qr/push => 0/, 'and a pull never marks a push');
like(sub_body('lib/JawnOS/Domain/House2.pm', 'vault_pull_from_peer'),
	qr/folders_reseal.*rotation => 1/s, 'and tags its file walk as a rotation');
like(sub_body('perl/jobs.pl', 'job_rotation_reseal'),
	qr/rotation_progress_write/, 'the controller loop writes its progress row');
like(sub_body('perl/jobs.pl', 'job_rotation_reseal'),
	qr/rotation_last_write/, 'and records the last rotation');
like(sub_body('perl/jobs.pl', 'job_rotation_reseal'),
	qr/folders_reseal_job[^\n]*rotation => 1/, 'and tags its file walk');
like(sub_body('perl/jobs.pl', 'job_rotation_reseal'),
	qr/key_push_job\(\$shim, \{ rotation => 1 \}\)/, 'and its push');

my $rotate = sub_body('lib/JawnOS/Domain/Crypt.pm', 'rotate_house_key');
like($rotate, qr/rotation_marker_update\(\{ phase => 'files'/, 'a local rotation names the files phase');
like($rotate, qr/rotation_progress_write\(\{ phase => 'files'/, 'and writes the live progress row');
unlike($rotate, qr/&db_delete\([^\n]*rotation_pending/, 'and leaves the marker for the file walk');
unlike($rotate, qr/rotation_last_write/, 'it does not record the last rotation itself');

my $sweep = sub_body('lib/JawnOS/Domain/Crypt.pm', 'rotation_sweep_job');
like($sweep, qr/rotation_files_job_ensure\(\$before\)/, 'the sweep job hands the file walk to the queue');
unlike($sweep, qr/rotation_last_write/, 'and leaves finalization to the file walk');
unlike($sweep, qr/&db_delete\([^\n]*rotation_pending/, 'and does not clear the marker itself');

my $resume = sub_body('lib/JawnOS/Domain/Crypt.pm', 'rotation_resume_check');
like($resume, qr/phase eq 'files'/, 'resume knows the files phase');
like($resume, qr/return 0 if \$phase eq 'pushing'/, 'and does not sweep a pushing marker again');
like($resume, qr/enqueue\('key_reseal'/, 'a queued marker still gets the database sweep');

my $files = sub_body('lib/JawnOS/Domain/Folders.pm', 'folders_reseal_job');
like($files, qr/rotation_progress_write/, 'the file walk writes live progress');
like($files, qr/rotation_last_write/, 'and records the last rotation');
like($files, qr/&db_delete\([^\n]*rotation_pending/, 'and clears the marker on its last slice');
like($files, qr/\$next\{'rotation'\} = 1/, 'and tags any follow-up slice');

my $rotate_route = sub_body('lib/JawnOS/Controller/manager_security.pm', 'action_38414');
like($rotate_route, qr/folders_reseal[^\n]*rotation => 1/, 'the rotate route tags the file walk');
like($rotate_route, qr/key_push[^\n]*rotation => 1/, 'and the push');
like($rotate_route, qr/rotation_marker_update\(\{ phase => 'files', files_job/, 'and stores the file job in the marker');

# --- progress writes keep the sweep's totals when only the phase changes ----
clear_rotation_rows();
subs::rotation_progress_write({ phase => 'files', resealed => 120, files => 340, settings => 5, security => 2, links => 1 });
subs::rotation_progress_write({ phase => 'pushing' });
{
	my $rows = subs::db_select('settings', ['value'], { app => '__president', setting => 'rotation_progress', device => 'all' });
	my $h = ($rows && $rows->hashes) || [];
	my $p = $h->[0] ? eval { decode_json($h->[0]{'value'}) } : undef;
	is($p->{'phase'}, 'pushing', 'a new phase lands');
	is($p->{'settings'}, 5, 'and the sweep count survives');
	is($p->{'security'}, 2, 'as does security');
	is($p->{'links'}, 1, 'and links');
	is($p->{'resealed'}, 120, 'and the file count');
	is($p->{'files'}, 340, 'and the total');
}

# --- the resume is phase-aware ------------------------------------------------
sub resume_with {
	my ($minion) = @_;
	no warnings 'redefine';
	local *subs::minion_grabber = sub { $minion };
	return subs::rotation_resume_check();
}

clear_rotation_rows();
put_rotation_row('rotation_pending', { before => 1700000009000, push => 0, phase => 'files' });
{
	my $minion = FakeRotationMinion->new();
	is(resume_with($minion), 1, 'a files marker resumes the file walk');
	my $q = $minion->enqueued;
	is(scalar @{$q}, 1, 'one job is queued');
	is($q->[0]{'task'}, 'folders_reseal', 'it is the file walk');
	is($q->[0]{'args'}[0]{'rotation'}, 1, 'tagged as a rotation');
	is($q->[0]{'args'}[0]{'before'}, 1700000009000, 'with the marker start');
	my $marker = subs::rotation_marker_read();
	is($marker->{'files_job'}, $q->[0]{'id'}, 'the marker names the job it started');
}

clear_rotation_rows();
put_rotation_row('rotation_pending', { before => 1700000010000, push => 0, phase => 'files', files_job => 901 });
{
	my $minion = FakeRotationMinion->new(jobs => { 901 => { state => 'active', task => 'folders_reseal' } });
	is(resume_with($minion), 1, 'a live file walk is recoverable');
	is(scalar @{ $minion->enqueued }, 0, 'so no second walk is queued');
}

clear_rotation_rows();
put_rotation_row('rotation_pending', { before => 1700000011000, push => 1, phase => 'pushing' });
{
	my $minion = FakeRotationMinion->new();
	is(resume_with($minion), 0, 'a pushing marker is left alone');
	is(scalar @{ $minion->enqueued }, 0, 'it does not start another sweep');
}

clear_rotation_rows();
put_rotation_row('rotation_pending', { before => 1700000012000, push => 0, phase => 'queued' });
{
	my $minion = FakeRotationMinion->new();
	is(resume_with($minion), 1, 'a queued marker resumes the sweep');
	my $q = $minion->enqueued;
	is(scalar @{$q}, 1, 'one job is queued');
	is($q->[0]{'task'}, 'key_reseal', 'it is the database sweep');
	is($q->[0]{'args'}[0]{'rotation'}, 1, 'tagged as a rotation');
}

# --- the tagged file walk writes progress, then finalizes -------------------
sub run_folders_reseal {
	my ($data) = @_;
	my $job = FakeRotationRunJob->new;
	no warnings 'redefine';
	local *subs::suds_grabber = sub { 'rotation-test-key' };
	local *subs::sealed_files_under = sub { return () };
	local *subs::file_reference_read = sub { { paths => {} } };
	local *subs::setting_grabber = sub { 'aes-256-ctr' };
	local *subs::db_query = sub { FakeRotationRows->new() };
	subs::folders_reseal_job($job, $data);
	return $job;
}

sub rotation_row_count {
	my ($setting) = @_;
	my $rows = subs::db_select('settings', ['value'], { app => '__president', setting => $setting, device => 'all' });
	my $h = ($rows && $rows->hashes) || [];
	return scalar @{$h};
}

clear_rotation_rows();
put_rotation_row('rotation_pending', { before => 1700000013000, push => 0, phase => 'files', counts => { settings => 5, security => 2, links => 1 } });
put_rotation_row('rotation_progress', { phase => 'files', resealed => 0, files => 0, settings => 5, security => 2, links => 1 });
{
	run_folders_reseal({ before => 1700000013000, roots => ['/non-existent-rotation-root'], rotation => 1, nofollow => 1 });
	my $rows = subs::db_select('settings', ['value'], { app => '__president', setting => 'rotation_progress', device => 'all' });
	my $h = ($rows && $rows->hashes) || [];
	my $p = $h->[0] ? eval { decode_json($h->[0]{'value'}) } : undef;
	is($p->{'phase'}, 'files', 'the tagged walk writes the files phase');
	is($p->{'files'}, 0, 'with the zero-file count');
	is($p->{'settings'}, 5, 'and keeps the sweep count');
	is($p->{'security'}, 2, 'and security');
	is($p->{'links'}, 1, 'and links');
	is(rotation_row_count('rotation_pending'), 1, 'a nofollow walk leaves the marker for its driver');
}

clear_rotation_rows();
put_rotation_row('rotation_pending', { before => 1700000014000, push => 0, phase => 'files', counts => { settings => 5, security => 2, links => 1 } });
put_rotation_row('rotation_progress', { phase => 'files', resealed => 0, files => 0, settings => 5, security => 2, links => 1 });
{
	run_folders_reseal({ before => 1700000014000, roots => ['/non-existent-rotation-root'], rotation => 1 });
	my $rows = subs::db_select('settings', ['value'], { app => '__president', setting => 'rotation_last', device => 'all' });
	my $h = ($rows && $rows->hashes) || [];
	my $last = $h->[0] ? eval { decode_json($h->[0]{'value'}) } : undef;
	is($last->{'files'}, 0, 'a zero-file last slice still records the last rotation');
	is($last->{'settings'}, 5, 'with the sweep count');
	is($last->{'security'}, 2, 'and security');
	is($last->{'links'}, 1, 'and links');
	is(rotation_row_count('rotation_progress'), 0, 'finalization retires the progress row');
	is(rotation_row_count('rotation_pending'), 0, 'and clears the marker');
}

# --- the route answers JSON, and only to a citizen --------------------------
require "$root/lib/JawnOS/Controller/manager_security.pm";
{
	package RotationStatusController;
	sub new {
		my ($class, %arg) = @_;
		return bless { session => $arg{'session'} || {}, rendered => undef }, $class;
	}
	sub session { return $_[0]->{'session'}{$_[1]} // '' }
	sub render {
		my ($self, @args) = @_;
		my %args = @args;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

my $calls = 0;
{
	no warnings 'redefine';
	local *subs::rotation_status = sub {
		$calls++;
		return { pending => 1, phase => 'files', counts => { files => 340, resealed => 120 } };
	};

	my $ok = RotationStatusController->new(session => { authentication => 'approved', privilege => 'citizen' });
	Manager::action_99759($ok);
	is($calls, 1, 'a citizen reaches the status helper');
	is($ok->{'rendered'}{'ok'}, 1, 'the route answers ok');
	is($ok->{'rendered'}{'pending'}, 1, 'with the pending flag');
	is($ok->{'rendered'}{'phase'}, 'files', 'and the phase');

	my $guest = RotationStatusController->new(session => { authentication => 'approved', privilege => 'guest' });
	Manager::action_99759($guest);
	is($calls, 1, 'a guest never reaches the helper');
	is($guest->{'rendered'}{'ok'}, 0, 'and is refused');
	like($guest->{'rendered'}{'error'} // '', qr/citizen only/, 'with a clear reason');

	my $anon = RotationStatusController->new(session => {});
	Manager::action_99759($anon);
	is($anon->{'rendered'}{'ok'}, 0, 'an unsigned session is refused too');
}

# --- the two screens and the route row are wired ----------------------------
like(read_file("$root/templates/security/recovery.html.ep"), qr/id="rotation_status_card"/,
	'the Security Recovery view carries the rotation block');
like(read_file("$root/public/js/manager/security.js"), qr{/manager/security/rotation_status},
	'and its script asks the status route');
like(read_file("$root/templates/folders/folders.html.ep"), qr/class="folders_rotation_status"/,
	'the Folders page carries a rotation row');
like(read_file("$root/public/js/manager/folders/02_archive_and_keyboard.js"), qr{/manager/security/rotation_status},
	'and its script uses the same route');
like(read_file("$root/lib/JawnOS/Routes/manager_security.pm"),
	qr{/manager/security/rotation_status.*action_99759}, 'the route row is registered');
like(read_file("$root/lib/JawnOS/Controller/manager_security.pm"), qr/^sub action_99759\b/m,
	'and its action exists');

clear_rotation_rows();
done_testing();
