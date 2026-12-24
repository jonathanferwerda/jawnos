# tests-for: lib/JawnOS/Controller/manager_office.pm templates/apps/office_app.html.ep public/js/manager/office.js public/js/manager/office/02_previews.js public/js/manager/office/03_docx.js public/js/manager/office/04_sheet.js public/js/manager/office/10_slides.js public/js/manager/office/01_pdf.js public/js/manager/office/06_grid.js public/js/manager/office/08_writer.js public/js/manager/folders/01_view_and_commands.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Office remote reads (Phase 5): the window and file routes relay a
#            peer's office files over the signed peer rail when remote_uuid is
#            given, a relayed render never relays again, the peer's window names
#            itself in the machine picker and is read-only (no save, new or
#            import), and Folders hands a remote file to Office with its machine.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use RepoSource qw(repo_root);

require JawnOS::Manager::Part24;
require JawnOS::Controller::manager_office;

my $root = repo_root();
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

{
	package RemoteOfficeHeaders;
	sub new { return bless { headers => {} }, shift }
	sub header {
		my ($self, $name, $value) = @_;
		$self->{'headers'}->{$name} = $value if defined $value;
		return $self->{'headers'}->{$name};
	}
	sub content_type {
		my ($self, $value) = @_;
		$self->{'content_type'} = $value if defined $value;
		return $self->{'content_type'};
	}
	package RemoteOfficeRes;
	sub new { return bless { headers => RemoteOfficeHeaders->new }, shift }
	sub headers { return $_[0]->{'headers'}; }
	package RemoteOfficeController;
	sub new { my ($class, $params) = @_; return bless { params => $params, rendered => undef, template => undef, status => 200 }, $class }
	sub param { my ($self, $name) = @_; return $self->{'params'}->{$name}; }
	sub render {
		my ($self, @args) = @_;
		$self->{'rendered'} = \@args;
		my %h = @args;
		$self->{'status'} = $h{'status'} if defined $h{'status'};
		return $self;
	}
	sub render_to_string { my ($self, %args) = @_; $self->{'template'} = \%args; return '<div id="office"></div>'; }
	sub res { my $self = shift; $self->{'res'} ||= RemoteOfficeRes->new; return $self->{'res'}; }
}

sub rendered_data {
	my ($c) = @_;
	my @args = @{ $c->{'rendered'} || [] };
	return @args[1] if ($args[0] || '') eq 'data';
	return @args[1] if ($args[0] || '') eq 'json';
	return @args[1] if ($args[0] || '') eq 'text';
	return undef;
}

# ---- the source shape -------------------------------------------------------
my $controller = slurp('lib/JawnOS/Controller/manager_office.pm');
like($controller, qr/my \$office_remote_read = sub \{/, 'the controller has a remote-read relay helper');
like($controller, qr/&subs::remote_relay_request\(\$c\)/, 'which relays the same request to the peer');
like($controller, qr/return if \$office_remote_read->\(\$c\);/, 'the window route relays when remote_uuid is given');
like($controller, qr/return if \$office_remote_read->\(\$c, \{/, 'the file route relays when remote_uuid is given');
like($controller, qr/remoted[\'"]\) \|\| \'\'\) ne \'yes\'/, 'a relayed request never relays again');
like($controller, qr/machines => \$machines,/, 'the window carries the machine list');
like($controller, qr/remote_uuid => \$remote_uuid,/, 'the selected machine');
like($controller, qr/remote => \$remote,/, 'and whether this render is a remote read');
like($controller, qr/remote_host => \$remote_host,/, 'with the remote machine name');

my $template = slurp('templates/apps/office_app.html.ep');
like($template, qr/id="office_machine_select"/, 'the ribbon has a machine picker');
like($template, qr/data-remote_uuid="<%= \$remote_uuid \|\| \'\' %>"/, 'the root names the remote machine');
like($template, qr/office_remote_read/, 'a remote render carries the read-only class');
like($template, qr/id="office_remote_notice"/, 'and shows the remote read-only notice');
like($template, qr/\.office_writer_import, #office\.office_remote_read \.office_sheet_import/, 'imports are hidden in a remote read');
like($template, qr/\[data-pdf="save"\], #office\.office_remote_read \.office_history_restore \{ display: none/, 'so are PDF save and history restore');

my $office = slurp('public/js/manager/office.js');
like($office, qr/officeRemoteUuid: ''/, 'each window remembers its remote machine');
like($office, qr/function officeRemoteReadOnly\(win\)/, 'there is a read-only guard');
like($office, qr/function officeSwitchMachine\(remoteUuid, win\)/, 'and a machine switcher');
like($office, qr/\$\(document\)\.on\('change', '#office_machine_select'/, 'bound to the machine picker');
like($office, qr/if \(win\.length && winRemote === wantRemote\)/, 'a file from another machine opens in a window for that machine');
like($office, qr/officeRemoteUuid = root\.attr\('data-remote_uuid'\) \|\| '';/, 'the window reads the remote id from the markup');
like($office, qr/if \(typeof officeRemoteUuid !== 'undefined' && officeRemoteUuid\) \{ picker\.empty\(\); return; \}/,
	'the saved document picker stays empty in a remote read');

my $previews = slurp('public/js/manager/office/02_previews.js');
like($previews, qr/url \+= '&remote_uuid=' \+ encodeURIComponent\(remote\)/, 'the preview fetch passes the remote machine');
like(slurp('public/js/manager/office/03_docx.js'), qr/function importDocx\(\) \{\n\t\tif \(typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly\(\)\) \{ return; \}/,
	'a DOCX import is refused in a remote read');
like(slurp('public/js/manager/office/10_slides.js'), qr/function importPptx\(\) \{\n\t\tif \(typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly\(\)\) \{ return; \}/,
	'a PPTX import is refused in a remote read');
like(slurp('public/js/manager/office/04_sheet.js'), qr/function officeSheetImport\(file, format, onDone\) \{\n\tif \(typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly\(\)\) \{ return; \}/,
	'a CSV/TSV import is refused in a remote read');
like(slurp('public/js/manager/office/01_pdf.js'), qr/function officePdfSave\(\) \{\n\tif \(typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly\(\)\) \{ return; \}/,
	'a PDF save-a-copy is refused in a remote read');
like(slurp('public/js/manager/office/08_writer.js'), qr/function officeWriterSave\(manual, onDone\) \{[\s\S]{0,260}officeRemoteReadOnly\(\)/,
	'a Writer save is refused in a remote read');
like(slurp('public/js/manager/office/06_grid.js'), qr/function officeGridSave\(manual, onDone\) \{[\s\S]{0,260}officeRemoteReadOnly\(\)/,
	'a sheet save is refused in a remote read');

my $folders = slurp('public/js/manager/folders/01_view_and_commands.js');
like($folders, qr/officeOpenFile\(office_file, response\['office_type'\] \|\| 'office', response\['office_surface'\], '', \(st && st\['remote_uuid'\]\) \|\| ''\)/,
	'Folders hands a remote file to Office with its machine');

my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/Office machine/, 'the help topic names the machine picker');
like($help, qr/read-only/, 'and the remote read-only rule');

# ---- the relay on the window route ------------------------------------------
{
	my $relayed = 0;
	my $seen_path = '';
	local *subs::remote_relay_request = sub {
		my ($c) = @_;
		$relayed++;
		return '{"window":"<div id=\"window_9\">peer</div>"}';
	};
	my $c = RemoteOfficeController->new({ remote_uuid => 'peer-uuid', window_maker => 'yes', timestamp => 1 });
	Manager::action_99960($c);
	is($relayed, 1, 'the window action relays once to the picked machine');
	my %h = @{ $c->{'rendered'} || [] };
	is($h{'data'}, '{"window":"<div id=\"window_9\">peer</div>"}', 'the peer\'s window JSON comes back');
	is($c->{'res'}->headers->content_type, 'application/json; charset=utf-8', 'as JSON');
	ok(!defined $c->{'template'}, 'the local template is not rendered for the relay');
}
{
	my $relayed = 0;
	local *subs::remote_relay_request = sub { $relayed++; return undef; };
	my $c = RemoteOfficeController->new({ remote_uuid => 'peer-uuid', window_maker => 'yes' });
	Manager::action_99960($c);
	is($relayed, 1, 'a peer that does not answer is tried once');
	is($c->{'rendered'}->[0], 'json', 'the local window gets a JSON error');
	like($c->{'rendered'}->[1]->{'error'} || '', qr/did not answer/, 'naming the missing machine');
}

# ---- the relayed render names itself and stays read-only --------------------
{
	my $relayed = 0;
	local *subs::remote_relay_request = sub { $relayed++; return undef; };
	local *subs::settings_grabber = sub { return { folder_selector => '/' }; };
	local *subs::setting_grabber = sub { return ''; };
	local *subs::setting_setter = sub { 1 };
	local *subs::ide_folder_listing = sub { return [] };
	local *subs::media_path_allowed = sub { 1 };
	local *Manager::folders_display_name = sub { 'Remote folder' };
	local *subs::remote_machine_lister = sub { return [ { uuid => 'other-peer', hostname => 'Other' } ] };
	{
		package RemoteFakeRows;
		sub hashes { return $_[0]->{'rows'}; }
	}
	local *subs::db_select = sub { return bless { rows => [ { hostname => 'Peer box' } ] }, 'RemoteFakeRows'; };
	local *Manager::window_maker = sub { return '<div class="wind" app="office">Office</div>' };
	my $c = RemoteOfficeController->new({
		remote_uuid => 'peer-uuid', remoted => 'yes', window_maker => 'yes', timestamp => 1, user_agent => 'test',
	});
	Manager::action_99960($c);
	is($relayed, 0, 'a relayed render does not relay again');
	my $t = $c->{'template'} || {};
	is($t->{'remote'}, 1, 'the template knows it is a remote read');
	is($t->{'remote_uuid'}, 'peer-uuid', 'and which machine is being read');
	is($t->{'remote_host'}, 'Peer box', 'naming the peer');
	my @machines = @{ $t->{'machines'} || [] };
	my $has_peer = grep { ($_->{'uuid'} || '') eq 'peer-uuid' } @machines;
	my $has_other = grep { ($_->{'uuid'} || '') eq 'other-peer' } @machines;
	ok($has_peer, 'the peer appears in its own machine picker');
	ok($has_other, 'beside the other machines');
}

# ---- the file route relays bytes with the extension's Content-Type ---------
{
	my $relayed = 0;
	my $bytes = "PK\x03\x04peer-docx-bytes";
	local *subs::remote_relay_request = sub { $relayed++; return $bytes; };
	my $c = RemoteOfficeController->new({ remote_uuid => 'peer-uuid', file => '/peer/memo.docx' });
	Manager::action_99961($c);
	is($relayed, 1, 'the file route relays to the picked machine');
	is($c->{'rendered'}->[0], 'data', 'and returns the peer\'s bytes');
	is($c->{'rendered'}->[1], $bytes, 'unchanged');
	like($c->{'res'}->headers->content_type || '', qr/wordprocessingml/, 'with the Word Content-Type');
	is($c->{'res'}->headers->header('X-Content-Type-Options'), 'nosniff', 'and nosniff');
	is($c->{'res'}->headers->header('Cache-Control'), 'private, no-store', 'and no-store');
}
{
	local *subs::remote_relay_request = sub { return undef; };
	my $c = RemoteOfficeController->new({ remote_uuid => 'peer-uuid', file => '/peer/memo.docx' });
	Manager::action_99961($c);
	is($c->{'status'}, 502, 'a peer that does not answer is a 502 on the file route');
}
{
	my $relayed = 0;
	local *subs::remote_relay_request = sub { $relayed++; return 'x'; };
	my $c = RemoteOfficeController->new({ remote_uuid => 'peer-uuid', remoted => 'yes', file => '/no/such/file.docx' });
	Manager::action_99961($c);
	is($relayed, 0, 'a relayed file read never relays again');
	is($c->{'status'}, 404, 'and validates the local file as usual');
}

like(slurp('docs/office-roadmap.md'), qr/Remote reads and Guide actions live \(2026-12-24\)/, 'the roadmap records the slice');

done_testing();
