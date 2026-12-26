package Manager;

# manager_office: the Office app's preview window and PDF edit surface.
#
# Word and spreadsheet previews are read-only. A PDF can be marked up, have its
# form fields filled and its pages reordered; its save writes a new copy beside
# the source and never changes the source. The preview route is a reader; the
# PDF save route is the only writer, and it never follows a symlink out of the
# house roots or writes over the original.

use strict;
use warnings;
use utf8;
use Cwd qw(abs_path);
use Fcntl qw(O_WRONLY O_CREAT O_EXCL O_NOFOLLOW);
use File::Slurp qw(read_file);
use Digest::SHA qw(sha256_hex);
use MIME::Base64 qw(decode_base64);
use Mojo::JSON qw(decode_json);

# Shared by the document actions below (99963+): the pdf_save error shape, a
# model decode that refuses anything but a JSON object, and the activity
# appointment a successful document op files (docs/office-roadmap.md §4.1,
# filed under office_app — 'office' is the inventory app). Filing is
# best-effort: it must never fail an op that already landed in the store.
my $office_fail = sub {
	my ($c, $code, $status, $error) = @_;
	$c->render(json => { status => $status, error => $error }, status => $code);
};

my $office_decode_model = sub {
	my ($raw) = @_;
	return undef unless defined $raw && !ref $raw && length $raw;
	my $model = eval { decode_json($raw) };
	return (ref $model eq 'HASH') ? $model : undef;
};

my $office_file_activity = sub {
	my ($c, $type, $uuid) = @_;
	eval {
		&appointment_writer($c, {
			app           => 'office_app',
			type          => $type,
			timestamp     => &subs::rightNow(),
			completed_row => 1,
			# No file row: appointments.file is a list of file descriptors (the
			# f/thumb/uuid shape log_reader_file_preparer reads), and a document
			# id is not one. A document is its own record; this appointment is
			# only the timeline entry, and an id here killed every timeline poll.
		});
		1;
	};
	return 1;
};

# Embedded images (docs/office-roadmap.md §4.5, §5.1): the model names an
# office_asset row and the bytes live under document_location/Office/assets.
# Only these picture types are accepted, and the bytes themselves decide which
# one they are (a mislabeled upload cannot make the house serve HTML). A
# private document's asset is unreadable while the private grant is closed,
# exactly as its model text is on the variables route.
my %OFFICE_ASSET_MIME = (
	'image/png'  => 'png',
	'image/jpeg' => 'jpg',
	'image/gif'  => 'gif',
	'image/webp' => 'webp',
);

my $office_asset_sniff = sub {
	my ($bytes) = @_;
	return undef unless defined $bytes && length $bytes >= 12;
	return 'image/png'  if substr($bytes, 0, 8) eq "\x89PNG\r\n\x1a\n";
	return 'image/jpeg' if substr($bytes, 0, 3) eq "\xFF\xD8\xFF";
	return 'image/gif'  if substr($bytes, 0, 6) eq 'GIF87a' || substr($bytes, 0, 6) eq 'GIF89a';
	return 'image/webp' if substr($bytes, 0, 4) eq 'RIFF' && substr($bytes, 8, 4) eq 'WEBP';
	return undef;
};

my $office_asset_private = sub {
	my ($doc) = @_;
	return 0 unless ref $doc eq 'HASH' && (($doc->{'visibility'} // '') eq 'private');
	return 0 if eval { &subs::private_revealed() } && eval { &subs::private_reachable_now() };
	return 1;
};

# One rule for a private document while the padlock grant is closed: the read,
# save, revision, restore, export and list routes refuse or hide it, not only
# the variables and asset routes.
my $office_private_locked = $office_asset_private;

# Preview Content-Types by extension, used for the local read and a relayed one.
my %OFFICE_PREVIEW_MIME = (
	pdf  => 'application/pdf',
	docx => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
	docm => 'application/vnd.ms-word.document.macroEnabled.12',
	dotx => 'application/vnd.openxmlformats-officedocument.wordprocessingml.template',
	xlsx => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
	xlsm => 'application/vnd.ms-excel.sheet.macroEnabled.12',
	xltx => 'application/vnd.openxmlformats-officedocument.spreadsheetml.template',
	pptx => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
	pptm => 'application/vnd.ms-powerpoint.presentation.macroEnabled.12',
	ppsx => 'application/vnd.openxmlformats-officedocument.presentationml.slideshow',
	odt  => 'application/vnd.oasis.opendocument.text',
	ods  => 'application/vnd.oasis.opendocument.spreadsheet',
	odp  => 'application/vnd.oasis.opendocument.presentation',
	doc  => 'application/msword',
	xls  => 'application/vnd.ms-excel',
	ppt  => 'application/vnd.ms-powerpoint',
	csv  => 'text/csv; charset=UTF-8',
	tsv  => 'text/tab-separated-values; charset=UTF-8',
);

# Remote reads (docs/office-roadmap.md §3.3, Phase 5): a read route asked for
# a peer (remote_uuid) relays the same request over the signed peer rail, and
# the peer answers from its own files. A relayed request carries remoted=yes
# and never relays again. Returns 1 when this helper rendered the answer.
my $office_remote_read = sub {
	my ($c, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $remote_uuid = $c->param('remote_uuid') || '';
	return 0 unless !ref $remote_uuid && length $remote_uuid
		&& ($c->param('remoted') || '') ne 'yes';
	my $result = eval { &subs::remote_relay_request($c) };
	unless (defined $result && length $result) {
		if ($opts->{'binary'}) {
			$c->render(text => 'remote file not found', status => 502);
		}
		else {
			$c->render(json => { status => 'error', error => 'That machine did not answer.' });
		}
		return 1;
	}
	if ($opts->{'binary'}) {
		$c->res->headers->content_type($opts->{'content_type'} || 'application/octet-stream');
		$c->res->headers->header('X-Content-Type-Options' => 'nosniff');
		$c->res->headers->header('Cache-Control' => 'private, no-store');
		$c->res->headers->header('Content-Disposition' => 'inline');
		$c->render(data => $result);
	}
	else {
		$c->res->headers->content_type('application/json; charset=utf-8');
		$c->render(data => $result);
	}
	return 1;
};

my $office_asset_dir = sub {
	my ($document_uuid) = @_;
	my $base = &subs::setting_grabber({ app => 'misc', setting => 'document_location' });
	$base = &subs::home($base || '~') . '/Office/assets';
	return $base . '/' . $document_uuid;
};

# A blank house document for a Guide/voice create, which names a kind and a
# title but cannot carry a model through the bridge's one-line parameters.
my $office_blank_model = sub {
	my ($kind) = @_;
	$kind = '' unless defined $kind && !ref $kind;
	if ($kind eq 'writer') {
		return {
			schema => 1,
			page   => { wMm => 210, hMm => 297, marginMm => { t => 20, r => 20, b => 20, l => 20 } },
			header => [], footer => [],
			blocks => [ { id => 'b1', type => 'p', runs => [] } ],
		};
	}
	if ($kind eq 'sheet') {
		return { schema => 1, sheets => [ { name => 'Sheet 1', rows => [] } ] };
	}
	if ($kind eq 'slides') {
		return {
			schema => 1,
			size   => { w => 1280, h => 720 },
			theme  => { background => '#ffffff', ink => '#111827', accent => '#3b7ddd' },
			slides => [ {
				id => 's1', layout => 'title-body', background => '', notes => '',
				shapes => [ { id => 'x1', type => 'title', text => '' }, { id => 'x2', type => 'text', text => '' } ],
			} ],
		};
	}
	return undef;
};

# GET /manager/office_app
sub action_99960 {
	my $c = shift;
	return if $office_remote_read->($c);
	my $remote_uuid = $c->param('remote_uuid') || '';
	$remote_uuid = '' if ref $remote_uuid;
	my $remote = (($c->param('remoted') || '') eq 'yes') ? 1 : 0;
	my $settings = &subs::settings_grabber({ app => 'ide' });
	my $folder = $c->param('folder') // '';
	$folder = $settings->{'folder_selector'} // '' unless length $folder;
	$folder = &subs::home($folder || '~');
	my $real_folder = eval { abs_path($folder) };
	$folder = $real_folder if defined $real_folder && -d $real_folder;
	$folder = &subs::home('~') unless -d $folder && &subs::media_path_allowed($folder);

	# Where the person left off: the last surface and the last house document
	# on it. A plain open (no file handed over by Folders or the IDE) starts on
	# that surface with a blank page of its kind — a blank spreadsheet after
	# the Spreadsheet, a blank deck after Presentation — reusing the previous
	# blank document while it is still untouched, so peeking costs no row. The
	# last edited document is one press away in the ribbon's Saved picker.
	# An explicit file still wins and previews as before; last_file is kept
	# up to date on that path but no longer autoplays on a plain open.
	my %office_surfaces = map { $_ => 1 } qw(writer sheet slides);
	my $start_surface = &subs::setting_grabber({ app => 'office_app', setting => 'last_surface' });
	$start_surface = 'sheet' unless defined $start_surface && !ref $start_surface && $office_surfaces{$start_surface};
	my $last_document = &subs::setting_grabber({ app => 'office_app', setting => 'last_document' });
	$last_document = '' unless defined $last_document && !ref $last_document && length $last_document;
	my $last_kind = '';
	# A private document is not shown while the private grant is closed:
	# clear the remembered document so its model is never read into the page.
	if (length $last_document && eval { &subs::app_private_now('office_app'); 1 }) {
		my $revealed = eval { &subs::private_revealed() };
		my $reachable = eval { &subs::private_reachable_now() };
		if (!$revealed || !$reachable) {
			$last_document = '';
		}
	}
	if (length $last_document) {
		my $last_doc = eval { require JawnOS::Office::Store; JawnOS::Office::Store::office_document_get($last_document) };
		if ($last_doc && $office_surfaces{ $last_doc->{'kind'} || '' }) {
			$last_kind = $last_doc->{'kind'};
			$start_surface = $last_kind if $last_doc->{'kind'};
		}
		else {
			$last_document = '';
		}
	}

	my $given = $c->param('file') // '';
	my $file = $given;

	my ($selected, $error);
	if (length $file) {
		my $real = eval { abs_path($file) };
		if ($file =~ /\.enc$/i) {
			$error = 'This file is sealed; unseal it in Folders first.';
		}
		elsif (!defined $real || !-f $real || !&subs::media_path_allowed($real)) {
			$error = 'That file is not there.';
		}
		else {
			$file = $real;
			my $info = &file_type_recognizer($file);
			my $type = $info->{'type'} || '';
			my ($ext) = $file =~ /\.([A-Za-z0-9]+)$/;
			my $is_sheet_text = (defined $ext && lc($ext) =~ /^(?:csv|tsv)$/) ? 1 : 0;
			if ($type eq 'office' || $type eq 'pdf' || $is_sheet_text) {
				$selected = {
					file => $file,
					name => (split '/', $file)[-1],
					type => $type,
					surface => $is_sheet_text ? 'sheet' : ($info->{'surface'} || ''),
					size => (-s $file || 0)
				};
				&subs::setting_setter({ app => 'office_app', setting => 'last_file', value => $file });
				if ($selected->{'surface'} && $office_surfaces{ $selected->{'surface'} }) {
					$start_surface = $selected->{'surface'};
					eval { &subs::setting_setter({ app => 'office_app', setting => 'last_surface', value => $start_surface }) };
				}
				my @parts = split '/', $file;
				pop @parts;
				my $dir = join '/', @parts;
				$folder = $dir if length $dir && -d $dir && &subs::media_path_allowed($dir);
			}
			else {
				$error = 'That is not an office file.';
			}
		}
	}

	my @files;
	my $listing = &subs::ide_folder_listing($folder);
	foreach my $entry ( @{ $listing || [] } ) {
		my $path = $entry->{'file'} // next;
		next if $path =~ /\.enc$/i;
		next unless -f $path;
		my $info = &file_type_recognizer($path);
		my $type = $info->{'type'} || '';
		my ($ext) = $path =~ /\.([A-Za-z0-9]+)$/;
		my $is_sheet_text = (defined $ext && lc($ext) =~ /^(?:csv|tsv)$/) ? 1 : 0;
		next unless $type eq 'office' || $type eq 'pdf' || $is_sheet_text;
		my $real = eval { abs_path($path) } // $path;
		push @files, {
			file => $real,
			name => $entry->{'short_name'} || (split '/', $path)[-1],
			type => $type,
			surface => $is_sheet_text ? 'sheet' : ($info->{'surface'} || ''),
			size => (-s $real || 0)
		};
		last if @files >= 200;
	}

	my $folder_label = &folders_display_name($folder);
	$folder_label = $folder unless defined $folder_label && length $folder_label;
	# The machine picker and a remote read's own name. A peer that has not
	# been updated renders no row for itself (it is "self" there); keep the
	# toolbar naming the machine being read.
	my $machines = eval { &subs::remote_machine_lister({ self => 'no' }) } || [];
	$machines = [ @{$machines} ] if ref $machines ne 'ARRAY';
	my $remote_host = '';
	if (length $remote_uuid) {
		my ($own) = grep { ($_->{'uuid'} || '') eq $remote_uuid } @{$machines};
		if ($own) {
			$remote_host = $own->{'hostname'} || $own->{'fqdn'} || $own->{'ip'} || '';
		}
		else {
			my $rm = eval { &subs::db_select('remote_machines', undef, { uuid => $remote_uuid })->hashes->[0] } || {};
			my $label = $rm->{'hostname'} || $rm->{'fqdn'} || $rm->{'ip'} || '';
			if (!length $label && $remote) {
				$label = `hostname`;
				chomp $label;
			}
			$label = $remote_uuid unless length $label;
			push @{$machines}, { uuid => $remote_uuid, hostname => $label };
			$remote_host = $label;
		}
	}
	$remote_host = '' unless $remote;
	my $window = eval {
		my $contents = $c->render_to_string(
			template => 'apps/office_app',
			selected => $selected,
			files => \@files,
			folder => $folder,
			folder_label => $folder_label,
			error => $error,
			start_surface => $start_surface,
			last_document => $last_document,
			last_kind => $last_kind,
			retention => eval { require JawnOS::Office::Store; JawnOS::Office::Store::office_revision_retain() } || 50,
			machines => $machines,
			remote_uuid => $remote_uuid,
			remote => $remote,
			remote_host => $remote_host,
		);
		&window_maker({
			user_agent => $c->param('user_agent'),
			app => 'office_app',
			title => &subs::ui('Office'),
			window_name => &subs::ui('Office'),
			contents => $contents,
		}, $c->param('timestamp'));
	};
	if ($@ || !defined $window || !length $window) {
		my $why = $@ || 'no window was built';
		$why =~ s/\s+/ /g;
		eval { $c->app->log->error('office window: ' . $why) };
		$c->render(json => { window => '', error => 'The Office window could not be built.' });
		return;
	}
	$c->render(json => { window => $window });
}

# GET /manager/office_app/file
#
# The preview's only read. The file must be a real office/PDF file inside the
# house's own roots, no symlink out and no sealed name; the preview cap keeps a
# big document from becoming a worker's memory. The browser parses the bytes.
sub action_99961 {
	my $c = shift;
	my $file = $c->param('file') // '';
	$file = '' if ref $file;
	my ($ext_hint) = $file =~ /\.([A-Za-z0-9]+)$/;
	$ext_hint = lc($ext_hint // '');
	return if $office_remote_read->($c, {
		binary => 1,
		content_type => $OFFICE_PREVIEW_MIME{$ext_hint} || 'application/octet-stream',
	});
	my $real = length $file ? eval { abs_path($file) } : undef;
	unless (defined $real && -f $real && &subs::media_path_allowed($real) && $real !~ /\.enc$/i) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	my $info = &file_type_recognizer($real);
	my $type = $info->{'type'} || '';
	my ($ext) = $real =~ /\.([A-Za-z0-9]+)$/;
	$ext = lc($ext // '');
	my $is_sheet_text = ($ext eq 'csv' || $ext eq 'tsv') ? 1 : 0;
	unless ($type eq 'office' || $type eq 'pdf' || $is_sheet_text) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	my $size = -s $real || 0;
	if ($size > 20 * 1024 * 1024) {
		$c->render(text => 'too large', status => 413);
		return;
	}
	my $mime = $OFFICE_PREVIEW_MIME{$ext} || 'application/octet-stream';
	my $bytes = eval { read_file($real, binmode => ':raw') };
	unless (defined $bytes && length $bytes) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	$c->res->headers->header('X-Content-Type-Options' => 'nosniff');
	$c->res->headers->header('Cache-Control' => 'private, no-store');
	$c->res->headers->header('Content-Type' => $mime);
	$c->res->headers->header('Content-Disposition' => 'inline');
	$c->render(data => $bytes);
}

# POST /manager/office_app/pdf_save
#
# The PDF surface's only write. The browser sends the document it built from
# the original bytes; this route writes a new copy beside the source and never
# touches the source itself. The target is derived, not supplied: a name the
# person already has is skipped, so a second save cannot clobber the first.
# The write is confined to the house roots, refuses a symlink, and lands through
# a temp file so a failed save leaves no half-written PDF.
sub action_99962 {
	my $c = shift;
	my $file = $c->param('file') // '';
	my $data = $c->param('data') // '';
	my $real = length $file ? eval { abs_path($file) } : undef;
	my $info = defined $real ? &file_type_recognizer($real) : {};
	unless (defined $real && -f $real && &subs::media_path_allowed($real)
		&& $real !~ /\.enc$/i && ($info->{'type'} || '') eq 'pdf') {
		$c->render(json => { status => 'denied', error => 'not a PDF in the house' }, status => 403);
		return;
	}
	my $bytes = length $data ? eval { decode_base64($data) } : undef;
	unless (defined $bytes && length $bytes && substr($bytes, 0, 5) eq '%PDF-') {
		$c->render(json => { status => 'denied', error => 'the copy is not a PDF' }, status => 400);
		return;
	}
	my $cap = 40 * 1024 * 1024;
	if (length($bytes) > $cap) {
		$c->render(json => { status => 'too_large', error => 'the copy is too large' }, status => 413);
		return;
	}
	my @parts = split '/', $real;
	my $name = pop @parts;
	my $dir = join '/', @parts;
	$name =~ s/\.pdf\z//i;
	$name =~ s/[\x00-\x1f\/\\]//g;
	$name = substr($name, 0, 120);
	$name = 'document' unless length $name;
	my $target;
	for my $n (1 .. 200) {
		my $suffix = $n == 1 ? '' : " ($n)";
		my $candidate = "$dir/$name edited$suffix.pdf";
		next if -e $candidate;
		next unless &subs::path_is_under($candidate, &subs::home('~'), '/sdcard');
		$target = $candidate;
		last;
	}
	unless (defined $target) {
		$c->render(json => { status => 'denied', error => 'no free name for the copy' }, status => 409);
		return;
	}
	my $tmp = "$dir/.office-save-" . &subs::random_string_creator(16) . '.pdf';
	my $opened = sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
	unless ($opened) {
		$c->render(json => { status => 'error', error => 'the copy could not be written' }, status => 500);
		return;
	}
	binmode $fh;
	my $written = print $fh $bytes;
	my $closed = close $fh;
	unless ($written && $closed) {
		unlink $tmp;
		$c->render(json => { status => 'error', error => 'the copy could not be written' }, status => 500);
		return;
	}
	# link() refuses an existing target atomically; a filesystem without hard
	# links (the phone's shared store) falls back to a checked rename.
	my $placed = link($tmp, $target);
	unless ($placed) {
		if (-e $target || !rename($tmp, $target)) {
			unlink $tmp;
			$c->render(json => { status => 'error', error => 'the copy could not be moved into place' }, status => 500);
			return;
		}
	}
	unlink $tmp if -e $tmp;
	chmod 0600, $target;
	eval { $c->app->log->info("office: saved PDF copy $target (" . length($bytes) . ' bytes)') };
	$c->render(json => {
		status => 'ok',
		file => $target,
		name => (split '/', $target)[-1],
		size => length $bytes
	});
}

# GET /manager/office_app/document — one house document and its revision list.
sub action_99963 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	unless (!ref $uuid && length $uuid) {
		$office_fail->($c, 400, 'invalid', 'a document uuid is required');
		return;
	}
	my $doc = JawnOS::Office::Store::office_document_get($uuid);
	unless ($doc) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	if ($office_private_locked->($doc)) {
		$office_fail->($c, 403, 'denied', 'this document is private');
		return;
	}
	my %document = %{ $doc };
	my $model = delete $document{'model'};
	$c->render(json => {
		status    => 'ok',
		document  => \%document,
		model     => $model,
		revisions => JawnOS::Office::Store::office_revision_list($uuid),
	});
}

# POST /manager/office_app/document — create (no uuid) or version-checked save.
# A stale save keeps the submitted model as a conflict revision and answers
# 409; neither copy is lost (docs/office-roadmap.md §5.4).
sub action_99964 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	my $kind = $c->param('kind') // '';
	my $title = $c->param('title') // '';
	my $summary = $c->param('summary') // '';
	my $raw_model = $c->param('model') // '';
	$raw_model = '' if ref $raw_model;
	if (length $raw_model > 8 * 1024 * 1024) {
		$office_fail->($c, 413, 'too_large', 'the model is too large');
		return;
	}
	my %kinds = map { $_ => 1 } qw(writer sheet slides);
	# A Guide/voice create names only a kind and a title (the bridge passes
	# one-line parameters, not a JSON model), so a create with no model gets
	# the same blank the ribbon's New builds. A save still needs its model.
	my $model;
	if (!length $raw_model && !length $uuid) {
		unless (!ref $kind && $kinds{$kind}) {
			$office_fail->($c, 400, 'invalid', 'a create needs kind writer, sheet or slides');
			return;
		}
		$model = $office_blank_model->($kind);
	}
	else {
		$model = $office_decode_model->($raw_model);
	}
	unless ($model) {
		$office_fail->($c, 400, 'invalid', 'the model must be a JSON object');
		return;
	}
	unless (defined $model->{'schema'} && !ref $model->{'schema'} && $model->{'schema'} =~ /^\d+$/ && (0 + $model->{'schema'} == 1 || 0 + $model->{'schema'} == 2)) {
		$office_fail->($c, 400, 'invalid', 'the model schema must be 1 or 2');
		return;
	}
	if (length $uuid) {
		unless (JawnOS::Office::Store::office_document_get($uuid)) {
			$office_fail->($c, 404, 'not_found', 'no such document');
			return;
		}
	}
	else {
		unless (!ref $kind && $kinds{$kind}) {
			$office_fail->($c, 400, 'invalid', 'a create needs kind writer, sheet or slides');
			return;
		}
	}
	if ((!ref $kind && length $kind && !$kinds{$kind}) || (ref $kind)) {
		$office_fail->($c, 400, 'invalid', 'kind must be writer, sheet or slides');
		return;
	}
	my $stored = length $uuid ? JawnOS::Office::Store::office_document_get($uuid) : undef;
	if ($stored && $office_private_locked->($stored)) {
		$office_fail->($c, 403, 'denied', 'this document is private');
		return;
	}
	my $effective_kind = (!ref $kind && length $kind) ? $kind : ($stored ? $stored->{'kind'} : '');
	if ($effective_kind eq 'sheet' && ref $model->{'sheets'} ne 'ARRAY') {
		$office_fail->($c, 400, 'invalid', 'a spreadsheet model needs a sheets list');
		return;
	}
	if ($effective_kind eq 'sheet') {
		my $total_rows = 0;
		my $total_cells = 0;
		for my $sheet (@{ $model->{'sheets'} }) {
			unless (ref $sheet eq 'HASH' && ref $sheet->{'rows'} eq 'ARRAY') {
				$office_fail->($c, 400, 'invalid', 'each sheet needs a rows list');
				return;
			}
			my $sheet_rows = scalar @{ $sheet->{'rows'} };
			my $sheet_cols = 0;
			$total_rows += $sheet_rows;
			if ($total_rows > 50000) {
				$office_fail->($c, 413, 'too_large', 'the spreadsheet is over the save cap');
				return;
			}
			for my $row (@{ $sheet->{'rows'} }) {
				unless (ref $row eq 'ARRAY') {
					$office_fail->($c, 400, 'invalid', 'each row needs a cells list');
					return;
				}
				if (scalar @{ $row } > 500) {
					$office_fail->($c, 413, 'too_large', 'the spreadsheet is over the save cap');
					return;
				}
				if (scalar @{ $row } > $sheet_cols) {
					$sheet_cols = scalar @{ $row };
				}
				# A cell is text, a number/bool, or a schema-2 object cell
				# {v,f,fmt,style} and nothing else (docs/office-roadmap.md §6.4): f is
				# the formula text starting '=', v its cached scalar value, and
				# fmt an optional short printable number format. The server
				# stores all verbatim and never evaluates f.
				for my $cell (@{ $row }) {
					next unless ref $cell;
					if (ref $cell eq 'HASH') {
						my $bad = 0;
						for my $key (keys %{ $cell }) {
							$bad = 1 unless $key eq 'v' || $key eq 'f' || $key eq 'fmt' || $key eq 'style' || $key eq 'link';
						}
						if (!$bad && exists $cell->{'f'}) {
							my $f = $cell->{'f'};
							$bad = 1 unless defined $f && !ref $f && substr($f, 0, 1) eq '=' && length $f <= 2048;
						}
						if (exists $cell->{'fmt'}) {
							my $fmt = $cell->{'fmt'};
							unless (defined $fmt && !ref $fmt && $fmt =~ /^[\x20-\x7e]{0,64}$/) {
								$office_fail->($c, 400, 'invalid', 'a number format must be short printable text');
								return;
							}
						}
						if (exists $cell->{'link'}) {
							my $link = $cell->{'link'};
							unless (defined $link && !ref $link && length($link) <= 2048 && $link =~ /^(?:https?:|mailto:|#)/i) {
								$office_fail->($c, 400, 'invalid', 'a cell link must be an http, https, mailto or # link');
								return;
							}
						}
						if (exists $cell->{'style'}) {
							my $style = $cell->{'style'};
							unless (ref $style eq 'HASH') {
								$office_fail->($c, 400, 'invalid', 'a cell style must be a style object');
								return;
							}
							for my $key (keys %{ $style }) {
								unless ($key eq 'b' || $key eq 'i' || $key eq 'u' || $key eq 'strike' || $key eq 'fill' || $key eq 'color' || $key eq 'align' || $key eq 'sz') {
									$office_fail->($c, 400, 'invalid', 'a cell style has an unknown key');
									return;
								}
							}
							for my $key (qw(b i u strike)) {
								# Parenthesize ref(): bare 'ref $x =~ /Boolean/' parses
								# as ref($x =~ /Boolean/) and never matches. JSON true
								# decodes to a Boolean object or scalar 1 by context.
								if (exists $style->{$key} && !(defined $style->{$key} && (((ref $style->{$key}) =~ /Boolean/) || (!ref $style->{$key} && $style->{$key} =~ /^[01]$/)))) {
									$office_fail->($c, 400, 'invalid', 'a cell style flag must be true or false');
									return;
								}
							}
							for my $key (qw(fill color)) {
								if (exists $style->{$key}) {
									my $colour = $style->{$key};
									unless (defined $colour && !ref $colour && $colour =~ /^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/) {
										$office_fail->($c, 400, 'invalid', 'a cell style colour must be short printable text');
										return;
									}
								}
							}
							if (exists $style->{'sz'}) {
								my $sz = $style->{'sz'};
								unless (defined $sz && !ref $sz && $sz =~ /^\d+$/ && $sz >= 8 && $sz <= 20) {
									$office_fail->($c, 400, 'invalid', 'a cell style size must be a number');
									return;
								}
							}
							if (exists $style->{'align'}) {
								my $align = $style->{'align'};
								unless (defined $align && !ref $align && ($align eq 'left' || $align eq 'center' || $align eq 'right')) {
									$office_fail->($c, 400, 'invalid', 'a cell style alignment is not recognised');
									return;
								}
							}
						}
						if (!$bad && exists $cell->{'v'} && defined $cell->{'v'} && ref $cell->{'v'} && ref $cell->{'v'} !~ /Boolean/) {
							$bad = 1;
						}
						unless (!$bad) {
							$office_fail->($c, 400, 'invalid', 'a formula cell needs only a value and a formula starting with =');
							return;
						}
						next;
					}
					next if ref $cell =~ /Boolean/;
					$office_fail->($c, 400, 'invalid', 'a cell must be text or a formula object');
					return;
				}
				$total_cells += scalar @{ $row };
				if ($total_cells > 1000000) {
					$office_fail->($c, 413, 'too_large', 'the spreadsheet is over the save cap');
					return;
				}
			}
			# Optional sheet props are stored verbatim only when well-formed:
			# merges anchored in the stored sheet (extending into blank
			# area is fine), non-overlapping, with empty slave cells.
			if (exists $sheet->{'merges'}) {
				my $merges = $sheet->{'merges'};
				unless (ref $merges eq 'ARRAY') {
					$office_fail->($c, 400, 'invalid', 'sheet merges must be a list');
					return;
				}
				if (scalar @{ $merges } > 256) {
					$office_fail->($c, 413, 'too_large', 'the spreadsheet is over the save cap');
					return;
				}
				my @rects;
				for my $merge (@{ $merges }) {
					my $bad_merge = 0;
					my ($r1, $c1, $r2, $c2);
					if (ref $merge ne 'HASH') {
						$bad_merge = 1;
					}
					else {
						my @keys = sort keys %{ $merge };
						$bad_merge = 1 if join(',', @keys) ne 'c1,c2,r1,r2';
						unless ($bad_merge) {
							($r1, $c1, $r2, $c2) = @{ $merge }{qw(r1 c1 r2 c2)};
							for my $n ($r1, $c1, $r2, $c2) {
								$bad_merge = 1 unless defined $n && !ref $n && $n =~ /^\d+$/;
							}
							unless ($bad_merge) {
								$bad_merge = 1 if $r1 > $r2 || $c1 > $c2 || ($r1 == $r2 && $c1 == $c2);
								$bad_merge = 1 if $r2 > 49999 || $c2 > 499 || $r1 >= $sheet_rows || $c1 >= $sheet_cols;
							}
						}
					}
					if ($bad_merge) {
						$office_fail->($c, 400, 'invalid', 'a merged range is out of bounds');
						return;
					}
					push @rects, [$r1, $c1, $r2, $c2];
				}
				for my $i (0 .. $#rects) {
					for my $j ($i + 1 .. $#rects) {
						my $a = $rects[$i];
						my $b = $rects[$j];
						if ($a->[0] <= $b->[2] && $b->[0] <= $a->[2] && $a->[1] <= $b->[3] && $b->[1] <= $a->[3]) {
							$office_fail->($c, 400, 'invalid', 'merged ranges must not overlap');
							return;
						}
					}
				}
				for my $rect (@rects) {
					my ($r1, $c1, $r2, $c2) = @{ $rect };
					my $r_end = $r2 < $sheet_rows - 1 ? $r2 : $sheet_rows - 1;
					for my $r ($r1 .. $r_end) {
						my $srow = $sheet->{'rows'}[$r];
						my $c_end = $c2 < scalar @{ $srow } - 1 ? $c2 : scalar @{ $srow } - 1;
						for my $col ($c1 .. $c_end) {
							next if $r == $r1 && $col == $c1;
							my $slave = $srow->[$col];
							my $bad_slave = 0;
							if (!defined $slave) {
							}
							elsif (ref $slave eq 'HASH') {
								$bad_slave = 1 if exists $slave->{'f'};
								if (!$bad_slave && exists $slave->{'v'} && defined $slave->{'v'} && (ref $slave->{'v'} || $slave->{'v'} ne '')) {
									$bad_slave = 1;
								}
							}
							elsif (ref $slave) {
								$bad_slave = 1;
							}
							elsif ($slave ne '') {
								$bad_slave = 1;
							}
							if ($bad_slave) {
								$office_fail->($c, 400, 'invalid', 'merged slave cells must be empty');
								return;
							}
						}
					}
				}
			}
			if (exists $sheet->{'comments'}) {
				my $comments = $sheet->{'comments'};
				unless (ref $comments eq 'ARRAY') {
					$office_fail->($c, 400, 'invalid', 'sheet comments must be a list');
					return;
				}
				if (scalar @{ $comments } > 1000) {
					$office_fail->($c, 413, 'too_large', 'the spreadsheet is over the save cap');
					return;
				}
				for my $comment (@{ $comments }) {
					my $bad_comment = 0;
					if (ref $comment ne 'HASH') {
						$bad_comment = 1;
					}
					else {
						my @keys = sort keys %{ $comment };
						$bad_comment = 1 if join(',', @keys) ne 'c,r,text';
						unless ($bad_comment) {
							my ($r, $c, $text) = @{ $comment }{qw(r c text)};
							$bad_comment = 1 unless defined $r && !ref $r && $r =~ /^\d+$/ && $r <= 49999;
							$bad_comment = 1 unless defined $c && !ref $c && $c =~ /^\d+$/ && $c <= 499;
							$bad_comment = 1 unless defined $text && !ref $text && length $text <= 2000;
						}
					}
					if ($bad_comment) {
						$office_fail->($c, 400, 'invalid', 'a cell comment needs r, c and text');
						return;
					}
				}
			}
			if (exists $sheet->{'freeze'}) {
				my $freeze = $sheet->{'freeze'};
				my $bad_freeze = 0;
				if (ref $freeze ne 'HASH') {
					$bad_freeze = 1;
				}
				else {
					for my $key (keys %{ $freeze }) {
						$bad_freeze = 1 unless $key eq 'rows' || $key eq 'cols';
					}
					for my $key (qw(rows cols)) {
						if (exists $freeze->{$key}) {
							my $v = $freeze->{$key};
							$bad_freeze = 1 unless defined $v && !ref $v && $v =~ /^\d+$/ && $v <= 20;
						}
					}
				}
				if ($bad_freeze) {
					$office_fail->($c, 400, 'invalid', 'a sheet freeze must be rows and cols up to 20');
					return;
				}
			}
			if (exists $sheet->{'colWidths'}) {
				my $widths = $sheet->{'colWidths'};
				unless (ref $widths eq 'ARRAY') {
					$office_fail->($c, 400, 'invalid', 'column widths must be whole pixels from 28 to 500');
					return;
				}
				if (scalar @{ $widths } > 500) {
					$office_fail->($c, 413, 'too_large', 'the spreadsheet is over the save cap');
					return;
				}
				for my $w (@{ $widths }) {
					next unless defined $w;
					unless (!ref $w && $w =~ /^\d+$/ && $w >= 28 && $w <= 500) {
						$office_fail->($c, 400, 'invalid', 'column widths must be whole pixels from 28 to 500');
						return;
					}
				}
			}
			for my $prop (['hiddenRows', 49999, 5000, 'hidden rows', 'row'], ['hiddenCols', 499, 500, 'hidden columns', 'column']) {
				my ($key, $max, $cap, $label, $one) = @{ $prop };
				next unless exists $sheet->{$key};
				my $list = $sheet->{$key};
				unless (ref $list eq 'ARRAY') {
					$office_fail->($c, 400, 'invalid', "sheet $label must be a list");
					return;
				}
				if (scalar @{ $list } > $cap) {
					$office_fail->($c, 413, 'too_large', 'the spreadsheet is over the save cap');
					return;
				}
				my %seen;
				for my $n (@{ $list }) {
					unless (defined $n && !ref $n && $n =~ /^\d+$/ && $n <= $max) {
						$office_fail->($c, 400, 'invalid', "a hidden $one index is out of bounds");
						return;
					}
					if ($seen{$n}++) {
						$office_fail->($c, 400, 'invalid', "sheet $label must not repeat an index");
						return;
					}
				}
			}
		}
	}
	if ($effective_kind eq 'writer') {
		# Writer models are byte-stored verbatim (docs/office-roadmap.md): the
		# server shape-checks only and never renders or evaluates them, so
		# unknown keys pass for forward compatibility. One recursive pass
		# enforces the per-value shapes and the document-wide caps.
		unless (ref $model->{'blocks'} eq 'ARRAY') {
			$office_fail->($c, 400, 'invalid', 'a writer model needs a blocks list');
			return;
		}
		my %writer_types = map { $_ => 1 } qw(p h1 h2 h3 h4 h5 h6 quote code list table image break placeholder);
		my %writer_aligns = map { $_ => 1 } qw(left center right justify);
		my $total_blocks = 0;
		my $total_runs = 0;
		my $total_text_len = 0;
		my $table_cells = 0;
		my $image_count = 0;
		my $writer_failed = 0;
		my $fail_writer = sub {
			my ($code, $message) = @_;
			$office_fail->($c, $code, $code == 413 ? 'too_large' : 'invalid', $message);
			$writer_failed = 1;
			return 0;
		};
		my $check_runs = sub {
			my ($runs) = @_;
			unless (ref $runs eq 'ARRAY') {
				return $fail_writer->(400, 'writer runs must be a list');
			}
			if (scalar @{ $runs } > 1000) {
				return $fail_writer->(413, 'the writer document is over the save cap');
			}
			for my $run (@{ $runs }) {
				unless (ref $run eq 'HASH') {
					return $fail_writer->(400, 'a writer run must be an object');
				}
				if (++$total_runs > 100000) {
					return $fail_writer->(413, 'the writer document is over the save cap');
				}
				if (exists $run->{'t'}) {
					my $t = $run->{'t'};
					unless (defined $t && !ref $t && length $t <= 65536) {
						return $fail_writer->(400, 'writer run text is too long');
					}
					$total_text_len += length $t;
					if ($total_text_len > 4 * 1024 * 1024) {
						return $fail_writer->(413, 'the writer document is over the save cap');
					}
				}
				# Parenthesize ref(): bare 'ref $x =~ /Boolean/' parses as
				# ref($x =~ /Boolean/) and never matches.
				for my $flag (qw(b i u s sup sub)) {
					if (exists $run->{$flag}) {
						my $v = $run->{$flag};
						unless (defined $v && (((ref $v) =~ /Boolean/) || (!ref $v && $v =~ /^[01]$/))) {
							return $fail_writer->(400, 'a writer run flag must be true or false');
						}
					}
				}
				if (exists $run->{'link'}) {
					my $link = $run->{'link'};
					unless (defined $link && !ref $link && $link =~ /^[\x20-\x7e]{1,2048}$/) {
						return $fail_writer->(400, 'a writer link is not recognised');
					}
				}
			}
			return 1;
		};
		my $walk;
		$walk = sub {
			my ($block, $depth) = @_;
			unless (ref $block eq 'HASH') {
				return $fail_writer->(400, 'a writer block must be an object');
			}
			if ($depth > 3) {
				return $fail_writer->(400, 'a writer block is nested too deeply');
			}
			if (++$total_blocks > 10000) {
				return $fail_writer->(413, 'the writer document is over the save cap');
			}
			my $type = $block->{'type'};
			unless (defined $type && !ref $type && $writer_types{$type}) {
				return $fail_writer->(400, 'a writer block has an unknown type');
			}
			if (exists $block->{'id'}) {
				my $id = $block->{'id'};
				unless (defined $id && !ref $id && $id =~ /^[\x20-\x7e]{1,64}$/) {
					return $fail_writer->(400, 'a writer block id is not recognised');
				}
			}
			if (exists $block->{'align'}) {
				my $align = $block->{'align'};
				unless (defined $align && !ref $align && $writer_aligns{$align}) {
					return $fail_writer->(400, 'a writer block alignment is not recognised');
				}
			}
			if (exists $block->{'runs'}) {
				return 0 unless $check_runs->($block->{'runs'});
			}
			if ($type eq 'list') {
				my @list_sources = ($block);
				if (exists $block->{'list'}) {
					unless (ref $block->{'list'} eq 'HASH') {
						return $fail_writer->(400, 'writer list items must be a list');
					}
					push @list_sources, $block->{'list'};
				}
				for my $src (@list_sources) {
					if (exists $src->{'ordered'}) {
						my $ord = $src->{'ordered'};
						unless (defined $ord && (((ref $ord) =~ /Boolean/) || (!ref $ord && $ord =~ /^[01]$/))) {
							return $fail_writer->(400, 'a writer list order flag must be true or false');
						}
					}
					if (exists $src->{'items'}) {
						unless (ref $src->{'items'} eq 'ARRAY') {
							return $fail_writer->(400, 'writer list items must be a list');
						}
						for my $item (@{ $src->{'items'} }) {
							unless (ref $item eq 'HASH') {
								return $fail_writer->(400, 'a writer list item must be an object');
							}
							if (exists $item->{'level'}) {
								my $lvl = $item->{'level'};
								unless (defined $lvl && !ref $lvl && $lvl =~ /^\d+$/ && $lvl <= 8) {
									return $fail_writer->(400, 'a writer list level is out of range');
								}
							}
							if (exists $item->{'runs'}) {
								return 0 unless $check_runs->($item->{'runs'});
							}
						}
					}
				}
			}
			elsif ($type eq 'table') {
				my @table_sources = ($block);
				if (exists $block->{'table'}) {
					unless (ref $block->{'table'} eq 'HASH') {
						return $fail_writer->(400, 'a writer table needs rows');
					}
					push @table_sources, $block->{'table'};
				}
				my $seen_rows = 0;
				for my $src (@table_sources) {
					if (exists $src->{'header'}) {
						my $hdr = $src->{'header'};
						unless (defined $hdr && (((ref $hdr) =~ /Boolean/) || (!ref $hdr && $hdr =~ /^[01]$/))) {
							return $fail_writer->(400, 'a writer table header flag must be true or false');
						}
					}
					if (exists $src->{'cols'}) {
						unless (ref $src->{'cols'} eq 'ARRAY') {
							return $fail_writer->(400, 'a writer table cols must be a list');
						}
						if (scalar @{ $src->{'cols'} } > 100) {
							return $fail_writer->(413, 'the writer document is over the save cap');
						}
					}
					next unless exists $src->{'rows'};
					$seen_rows = 1;
					unless (ref $src->{'rows'} eq 'ARRAY') {
						return $fail_writer->(400, 'a writer table needs rows');
					}
					if (scalar @{ $src->{'rows'} } > 1000) {
						return $fail_writer->(413, 'the writer document is over the save cap');
					}
					for my $row (@{ $src->{'rows'} }) {
						unless (ref $row eq 'ARRAY') {
							return $fail_writer->(400, 'a writer table row must be a cells list');
						}
						if (scalar @{ $row } > 100) {
							return $fail_writer->(400, 'a writer table row is too wide');
						}
						$table_cells += scalar @{ $row };
						if ($table_cells > 10000) {
							return $fail_writer->(413, 'the writer document is over the save cap');
						}
				for my $cell (@{ $row }) {
					my @cell_blocks;
					if (ref $cell eq 'ARRAY') {
						@cell_blocks = @{ $cell };
					}
					elsif (ref $cell eq 'HASH' && ref $cell->{'blocks'} eq 'ARRAY') {
						@cell_blocks = @{ $cell->{'blocks'} };
					}
					else {
						return $fail_writer->(400, 'a writer table cell must be a blocks list');
					}
					# A merged cell (docs/office-roadmap.md §6.3): the importer keeps span
					# (1..100) and vmerge ('restart' or 'continue') on the cell object, so
					# the save route shape-checks both and keeps the merge across a save.
					if (ref $cell eq 'HASH') {
						if (exists $cell->{'span'}) {
							my $span = $cell->{'span'};
							unless (defined $span && !ref $span && $span =~ /^\d+$/ && $span >= 2 && $span <= 100) {
								return $fail_writer->(400, 'a writer table cell span must be a number from 2 to 100');
							}
						}
						if (exists $cell->{'vmerge'}) {
							my $vm = $cell->{'vmerge'};
							unless (defined $vm && !ref $vm && ($vm eq 'restart' || $vm eq 'continue')) {
								return $fail_writer->(400, 'a writer table cell vmerge must be restart or continue');
							}
						}
					}
					for my $cell_block (@cell_blocks) {
						return 0 unless $walk->($cell_block, $depth + 1);
					}
				}
					}
				}
				unless ($seen_rows) {
					return $fail_writer->(400, 'a writer table needs rows');
				}
			}
			elsif ($type eq 'image') {
				my %img;
				for my $key (qw(src asset alt)) {
					$img{$key} = $block->{$key} if exists $block->{$key};
				}
				if (exists $block->{'image'}) {
					unless (ref $block->{'image'} eq 'HASH') {
						return $fail_writer->(400, 'a writer image needs a source');
					}
					for my $key (qw(src asset alt)) {
						$img{$key} = $block->{'image'}->{$key} if exists $block->{'image'}->{$key};
					}
				}
				my $has_src = exists $img{'src'} && defined $img{'src'} && (ref $img{'src'} || length $img{'src'});
				my $has_asset = exists $img{'asset'} && defined $img{'asset'} && (ref $img{'asset'} || length $img{'asset'});
				unless ((($has_src ? 1 : 0) + ($has_asset ? 1 : 0)) == 1) {
					return $fail_writer->(400, 'a writer image needs a source');
				}
				if ($has_src) {
					my $src = $img{'src'};
					unless (!ref $src && $src =~ /^data:image\/(png|jpe?g|gif|webp);base64,[A-Za-z0-9+\/=]+$/) {
						return $fail_writer->(400, 'a writer image source is not recognised');
					}
					if (length $src > 2 * 1024 * 1024) {
						return $fail_writer->(413, 'the writer document is over the save cap');
					}
				}
				else {
					my $asset = $img{'asset'};
					unless (!ref $asset && $asset =~ /^[A-Za-z0-9_-]{1,64}$/) {
						return $fail_writer->(400, 'a writer image source is not recognised');
					}
				}
				if (exists $img{'alt'}) {
					my $alt = $img{'alt'};
					unless (defined $alt && !ref $alt && length $alt <= 512) {
						return $fail_writer->(400, 'a writer image alt text is too long');
					}
				}
				if (++$image_count > 100) {
					return $fail_writer->(413, 'the writer document is over the save cap');
				}
			}
			elsif ($type eq 'placeholder') {
				my @placeholder_sources = ($block);
				if (exists $block->{'placeholder'}) {
					if (ref $block->{'placeholder'} eq 'HASH') {
						push @placeholder_sources, $block->{'placeholder'};
					}
					elsif (ref $block->{'placeholder'}) {
						return $fail_writer->(400, 'a writer block field must be text');
					}
				}
				for my $src (@placeholder_sources) {
					for my $field (qw(text kind)) {
						if (exists $src->{$field} && ref $src->{$field}) {
							return $fail_writer->(400, 'a writer block field must be text');
						}
					}
				}
			}
			return 1;
		};
		for my $block (@{ $model->{'blocks'} }) {
			$walk->($block, 0);
			return if $writer_failed;
		}
	}
	if ($effective_kind eq 'slides') {
		# Presentation models are shape-checked only, like Writer: the server
		# stores them verbatim and never renders them. A deck is slides with
		# title/text/image shapes; an image shape carries exactly one source —
		# a Marker drawing (its /file_open URL plus the ids that name it, so
		# Presentation feeds from the Marker app), a data: picture under the
		# Writer image cap, or a house asset id.
		unless (ref $model->{'slides'} eq 'ARRAY') {
			$office_fail->($c, 400, 'invalid', 'a presentation model needs a slides list');
			return;
		}
		if (exists $model->{'size'} && ref $model->{'size'} ne 'HASH') {
			$office_fail->($c, 400, 'invalid', 'a presentation size must be an object');
			return;
		}
		if (exists $model->{'theme'} && ref $model->{'theme'} ne 'HASH') {
			$office_fail->($c, 400, 'invalid', 'a presentation theme must be an object');
			return;
		}
		if (@{ $model->{'slides'} } > 200) {
			$office_fail->($c, 413, 'too_large', 'the presentation is over the save cap');
			return;
		}
		my %slide_layouts = map { $_ => 1 } qw(title title-body blank);
		my %slide_shape_types = map { $_ => 1 } qw(title text image table chart group);
		my $total_text_len = 0;
		my $bad_text = sub {
			my ($value, $cap) = @_;
			return 1 unless defined $value && !ref $value && length $value <= $cap;
			$total_text_len += length $value;
			return 0;
		};
		# One recursive shape checker (groups nest shapes): renders the
		# failure itself and latches $slides_failed for the caller to return on.
		my $slides_failed = 0;
		my $slide_shape_total = 0;
		my $check_shape;
		$check_shape = sub {
			my ($shape, $depth) = @_;
			my $fail = sub {
				my ($code, $message) = @_;
				$office_fail->($c, $code, $code == 413 ? 'too_large' : 'invalid', $message);
				$slides_failed = 1;
				return 0;
			};
			if (++$slide_shape_total > 200) {
				return $fail->(413, 'the presentation is over the save cap');
			}
			unless (ref $shape eq 'HASH') {
				return $fail->(400, 'a slide shape must be an object');
			}
			my $stype = $shape->{'type'};
			unless (defined $stype && !ref $stype && $slide_shape_types{$stype}) {
				return $fail->(400, 'a slide shape type is not recognised');
			}
			if (exists $shape->{'id'} && !(defined $shape->{'id'} && !ref $shape->{'id'} && $shape->{'id'} =~ /^[\x20-\x7e]{1,64}$/)) {
				return $fail->(400, 'a shape id is not recognised');
			}
			# Free positioning: an optional pos of slide fractions
			# ({x,y,w,h} in 0..1, the shape inside the slide — for a group
			# child, fractions of the group). Absent means the surface's
			# default band for that shape kind.
			if (exists $shape->{'pos'}) {
				my $pos = $shape->{'pos'};
				my $bad_pos = ref $pos ne 'HASH';
				my %pos_vals;
				unless ($bad_pos) {
					for my $key (keys %{ $pos }) {
						$bad_pos = 1 unless $key eq 'x' || $key eq 'y' || $key eq 'w' || $key eq 'h';
					}
					for my $key (qw(x y w h)) {
						if (!exists $pos->{$key}) { $bad_pos = 1; next; }
						my $v = $pos->{$key};
						if (!defined $v || ref $v || "$v" !~ /^\d+(?:\.\d+)?$/) { $bad_pos = 1; next; }
						$pos_vals{$key} = 0 + $v;
						$bad_pos = 1 if $pos_vals{$key} < 0 || $pos_vals{$key} > 1;
					}
					unless ($bad_pos) {
						$bad_pos = 1 if $pos_vals{'w'} <= 0 || $pos_vals{'h'} <= 0;
						$bad_pos = 1 if $pos_vals{'x'} + $pos_vals{'w'} > 1.001;
						$bad_pos = 1 if $pos_vals{'y'} + $pos_vals{'h'} > 1.001;
					}
				}
				if ($bad_pos) {
					return $fail->(400, 'a shape position must be fractions inside the slide');
				}
			}
			if ($stype eq 'title' || $stype eq 'text') {
				if (exists $shape->{'text'} && $bad_text->($shape->{'text'}, 10000)) {
					return $fail->(400, 'slide text is too long');
				}
				return 1;
			}
			if ($stype eq 'group') {
				if ($depth > 3) {
					return $fail->(400, 'a shape group is nested too deeply');
				}
				my $children = $shape->{'children'};
				unless (ref $children eq 'ARRAY' && @{ $children } >= 1) {
					return $fail->(400, 'a group shape needs children');
				}
				if (@{ $children } > 50) {
					return $fail->(413, 'the presentation is over the save cap');
				}
				for my $child (@{ $children }) {
					return 0 unless $check_shape->($child, $depth + 1);
					return 0 if $slides_failed;
				}
				return 1;
			}
			if ($stype eq 'table') {
				# A real slide table: rows of plain-text cells, capped like
				# the Writer table cells but smaller (a slide is not a page).
				unless (ref $shape->{'rows'} eq 'ARRAY' && @{ $shape->{'rows'} } >= 1) {
					return $fail->(400, 'a table shape needs rows');
				}
				if (@{ $shape->{'rows'} } > 100) {
					return $fail->(413, 'the presentation is over the save cap');
				}
				for my $row (@{ $shape->{'rows'} }) {
					unless (ref $row eq 'ARRAY' && @{ $row } >= 1 && @{ $row } <= 20) {
						return $fail->(400, 'a table row needs between 1 and 20 cells');
					}
					for my $cell (@{ $row }) {
						unless (ref $cell eq 'HASH') {
							return $fail->(400, 'a table cell must be an object');
						}
						for my $key (keys %{ $cell }) {
							unless ($key eq 'text') {
								return $fail->(400, 'a table cell has an unknown key');
							}
						}
						if (exists $cell->{'text'} && $bad_text->($cell->{'text'}, 2000)) {
							return $fail->(400, 'table cell text is too long');
						}
					}
				}
				return 1;
			}
			if ($stype eq 'chart') {
				# A native chart shape: bar, line, pie or scatter, with cached
				# categories and numeric series (scatter series may carry
				# xvalues alongside values).
				my $ctype = $shape->{'chart'};
				unless (defined $ctype && !ref $ctype && ($ctype eq 'bar' || $ctype eq 'line' || $ctype eq 'pie' || $ctype eq 'scatter')) {
					return $fail->(400, 'a chart shape needs chart bar, line, pie or scatter');
				}
				if (exists $shape->{'title'} && $bad_text->($shape->{'title'}, 200)) {
					return $fail->(400, 'a chart title is too long');
				}
				unless (ref $shape->{'categories'} eq 'ARRAY' && @{ $shape->{'categories'} } >= 1 && @{ $shape->{'categories'} } <= 50) {
					return $fail->(400, 'a chart needs 1 to 50 categories');
				}
				for my $cat (@{ $shape->{'categories'} }) {
					if ($bad_text->($cat, 100)) {
						return $fail->(400, 'a chart category is too long');
					}
				}
				unless (ref $shape->{'series'} eq 'ARRAY' && @{ $shape->{'series'} } >= 1 && @{ $shape->{'series'} } <= 10) {
					return $fail->(400, 'a chart needs 1 to 10 series');
				}
				for my $ser (@{ $shape->{'series'} }) {
					unless (ref $ser eq 'HASH') {
						return $fail->(400, 'a chart series must be an object');
					}
					for my $key (keys %{ $ser }) {
						unless ($key eq 'name' || $key eq 'values' || $key eq 'xvalues') {
							return $fail->(400, 'a chart series has an unknown key');
						}
					}
					if (exists $ser->{'name'} && $bad_text->($ser->{'name'}, 100)) {
						return $fail->(400, 'a chart series name is too long');
					}
					unless (ref $ser->{'values'} eq 'ARRAY' && @{ $ser->{'values'} } >= 1 && @{ $ser->{'values'} } <= 50) {
						return $fail->(400, 'a chart series needs 1 to 50 values');
					}
					for my $v (@{ $ser->{'values'} }) {
						unless (defined $v && !ref $v && "$v" =~ /^-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?$/) {
							return $fail->(400, 'a chart value must be a number');
						}
					}
					if (exists $ser->{'xvalues'}) {
						unless (ref $ser->{'xvalues'} eq 'ARRAY' && @{ $ser->{'xvalues'} } >= 1 && @{ $ser->{'xvalues'} } <= 50) {
							return $fail->(400, 'a chart xvalues list needs 1 to 50 numbers');
						}
						for my $xv (@{ $ser->{'xvalues'} }) {
							unless (defined $xv && !ref $xv && "$xv" =~ /^-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?$/) {
								return $fail->(400, 'a chart xvalue must be a number');
							}
						}
					}
				}
				return 1;
			}
			# image shape: exactly one source (marker, src data URL, asset id)
			my $sources = 0;
			$sources++ if exists $shape->{'marker'};
			$sources++ if exists $shape->{'src'};
			$sources++ if exists $shape->{'asset'};
			unless ($sources == 1) {
				return $fail->(400, 'an image shape needs exactly one source');
			}
			if (exists $shape->{'alt'} && !(defined $shape->{'alt'} && !ref $shape->{'alt'} && length $shape->{'alt'} <= 512)) {
				return $fail->(400, 'image alt text is too long');
			}
			if (exists $shape->{'marker'}) {
				my $marker = $shape->{'marker'};
				unless (ref $marker eq 'HASH') {
					return $fail->(400, 'a marker image must be an object');
				}
				for my $key (keys %{ $marker }) {
					unless ($key eq 'app' || $key eq 'app_uuid' || $key eq 'file_uuid' || $key eq 'session_uuid' || $key eq 'image' || $key eq 'timestamp') {
						return $fail->(400, 'a marker image has an unknown key');
					}
				}
				for my $key (qw(app app_uuid file_uuid session_uuid)) {
					if (exists $marker->{$key} && !(defined $marker->{$key} && !ref $marker->{$key} && $marker->{$key} =~ /^[A-Za-z0-9_-]{1,64}$/)) {
						return $fail->(400, 'a marker image id is not recognised');
					}
				}
				if (exists $marker->{'timestamp'} && !(defined $marker->{'timestamp'} && !ref $marker->{'timestamp'} && $marker->{'timestamp'} =~ /^\d{1,16}$/)) {
					return $fail->(400, 'a marker image timestamp is not recognised');
				}
				my $image = $marker->{'image'};
				my $image_ok = defined $image && !ref $image && (
					($image =~ /^\/file_open\?[\x20-\x7e]{1,2048}$/)
					|| ($image =~ /^data:image\/(?:png|jpe?g|gif|webp);base64,[A-Za-z0-9+\/=]+$/ && length $image <= 2 * 1024 * 1024)
				);
				unless ($image_ok) {
					return $fail->(400, 'a marker image source is not recognised');
				}
				unless ((exists $marker->{'file_uuid'} || exists $marker->{'session_uuid'})) {
					return $fail->(400, 'a marker image needs the drawing it came from');
				}
			}
			elsif (exists $shape->{'src'}) {
				my $src = $shape->{'src'};
				unless (defined $src && !ref $src && $src =~ /^data:image\/(?:png|jpe?g|gif|webp);base64,[A-Za-z0-9+\/=]+$/) {
					return $fail->(400, 'an image source is not recognised');
				}
				if (length $src > 2 * 1024 * 1024) {
					return $fail->(413, 'the presentation is over the save cap');
				}
			}
			else {
				my $asset = $shape->{'asset'};
				unless (defined $asset && !ref $asset && $asset =~ /^[A-Za-z0-9_-]{1,64}$/) {
					return $fail->(400, 'an image asset is not recognised');
				}
			}
			return 1;
		};
		for my $slide (@{ $model->{'slides'} }) {
			unless (ref $slide eq 'HASH') {
				$office_fail->($c, 400, 'invalid', 'a slide must be an object');
				return;
			}
			if (exists $slide->{'id'} && !(defined $slide->{'id'} && !ref $slide->{'id'} && $slide->{'id'} =~ /^[\x20-\x7e]{1,64}$/)) {
				$office_fail->($c, 400, 'invalid', 'a slide id is not recognised');
				return;
			}
			if (exists $slide->{'layout'} && !(defined $slide->{'layout'} && !ref $slide->{'layout'} && $slide_layouts{ $slide->{'layout'} })) {
				$office_fail->($c, 400, 'invalid', 'a slide layout is not recognised');
				return;
			}
			if (exists $slide->{'background'} && !(defined $slide->{'background'} && !ref $slide->{'background'} && ($slide->{'background'} eq '' || $slide->{'background'} =~ /^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/))) {
				$office_fail->($c, 400, 'invalid', 'a slide background is not recognised');
				return;
			}
			if (exists $slide->{'notes'} && $bad_text->($slide->{'notes'}, 10000)) {
				$office_fail->($c, 400, 'invalid', 'speaker notes are too long');
				return;
			}
			my $shapes = exists $slide->{'shapes'} ? $slide->{'shapes'} : [];
			unless (ref $shapes eq 'ARRAY') {
				$office_fail->($c, 400, 'invalid', 'a slide shapes list is required');
				return;
			}
			if (@{ $shapes } > 50) {
				$office_fail->($c, 413, 'too_large', 'the presentation is over the save cap');
				return;
			}
			$slide_shape_total = 0;
			for my $shape (@{ $shapes }) {
				$check_shape->($shape, 0);
				return if $slides_failed;
			}
			if ($total_text_len > 1000000) {
				$office_fail->($c, 413, 'too_large', 'the presentation is over the save cap');
				return;
			}
		}
	}
	# Remember where the person left off whenever a document lands: the
	# surface and the document, so the next open starts there (blank).
	my $office_remember_doc = sub {
		my ($kind, $uuid) = @_;
		eval {
			&subs::setting_setter({ app => 'office_app', setting => 'last_surface', value => $kind })
				if defined $kind && $kind =~ /^(?:writer|sheet|slides)$/;
			&subs::setting_setter({ app => 'office_app', setting => 'last_document', value => $uuid })
				if defined $uuid && !ref $uuid && length $uuid;
			1;
		};
		return 1;
	};
	unless (length $uuid) {
		my $source = $c->param('source') // '';
		$source = 'new' unless !ref $source && $source =~ /^(?:new|file|attachment|email|import)$/;
		my $appt = $c->param('appointment_uuid') // '';
		$appt = '' unless !ref $appt && $appt =~ /^[A-Za-z0-9_-]{1,64}$/;
		my $result = JawnOS::Office::Store::office_document_create({
			kind             => $kind,
			title            => (!ref $title && length $title) ? $title : 'Untitled document',
			model            => $model,
			summary          => (!ref $summary && length $summary) ? $summary : 'created',
			source           => $source,
			appointment_uuid => $appt,
		});
		unless ($result->{'ok'}) {
			$office_fail->($c, 500, 'error', $result->{'error'} || 'the document could not be created');
			return;
		}
		$office_file_activity->($c, 'create', $result->{'uuid'});
		$office_remember_doc->($kind, $result->{'uuid'});
		$c->render(json => { status => 'ok', uuid => $result->{'uuid'}, version => 0 + $result->{'version'}, created => 1 });
		return;
	}
	my $expected = $c->param('version') // '';
	unless (!ref $expected && $expected =~ /^\d+$/ && 0 + $expected > 0) {
		$office_fail->($c, 400, 'invalid', 'a save needs the version it read');
		return;
	}
	my $result = JawnOS::Office::Store::office_document_save(
		{ uuid => $uuid, kind => $kind, title => $title, model => $model },
		0 + $expected,
		{ summary => (!ref $summary && length $summary) ? $summary : 'save' }
	);
	if ($result->{'stale'}) {
		my $conflict = JawnOS::Office::Store::office_document_save_conflict($uuid, $model, 0 + $expected);
		$c->render(json => {
			status        => 'conflict',
			error         => 'the document is at a newer version; your copy was kept as a conflict revision',
			uuid          => $uuid,
			version       => 0 + ($result->{'version'} // $expected),
			conflict_uuid => $conflict->{'uuid'},
		}, status => 409);
		return;
	}
	if ($result->{'not_found'}) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	unless ($result->{'ok'}) {
		$office_fail->($c, 500, 'error', $result->{'error'} || 'the document could not be saved');
		return;
	}
	$office_file_activity->($c, 'save', $uuid);
	$office_remember_doc->($effective_kind, $uuid);
	$c->render(json => { status => 'ok', uuid => $uuid, version => 0 + $result->{'version'}, created => 0 });
}

# GET /manager/office_app/revision — one revision's model.
sub action_99965 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	my $version = $c->param('version') // '';
	unless (!ref $uuid && length $uuid && !ref $version && $version =~ /^\d+$/) {
		$office_fail->($c, 400, 'invalid', 'a document uuid and version are required');
		return;
	}
	my $doc = JawnOS::Office::Store::office_document_get($uuid);
	unless ($doc) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	if ($office_private_locked->($doc)) {
		$office_fail->($c, 403, 'denied', 'this document is private');
		return;
	}
	my $rev = JawnOS::Office::Store::office_revision_get($uuid, 0 + $version);
	unless ($rev) {
		$office_fail->($c, 404, 'not_found', 'no such revision');
		return;
	}
	$c->render(json => {
		status         => 'ok',
		uuid           => $rev->{'document_uuid'},
		revision_uuid  => $rev->{'uuid'},
		version        => 0 + $rev->{'version'},
		summary        => $rev->{'summary'},
		timestamp      => $rev->{'timestamp'},
		export_path    => $rev->{'export_path'},
		model          => $rev->{'model'},
	});
}

# POST /manager/office_app/restore — append an old revision as the new head.
sub action_99966 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	my $version = $c->param('version') // '';
	my $revision = $c->param('revision') // '';
	my $expected = $c->param('expected_version') // '';
	my $by_revision = (!ref $revision && length $revision) ? 1 : 0;
	unless (!ref $uuid && length $uuid && !ref $expected && $expected =~ /^\d+$/ && 0 + $expected > 0
		&& (($by_revision) || (!ref $version && $version =~ /^\d+$/))) {
		$office_fail->($c, 400, 'invalid', 'a document uuid, a revision or version, and the expected head version are required');
		return;
	}
	my $doc = JawnOS::Office::Store::office_document_get($uuid);
	unless ($doc) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	if ($office_private_locked->($doc)) {
		$office_fail->($c, 403, 'denied', 'this document is private');
		return;
	}
	my $result = $by_revision
		? JawnOS::Office::Store::office_document_restore_by_revision($uuid, $revision, 0 + $expected)
		: JawnOS::Office::Store::office_document_restore($uuid, 0 + $version, 0 + $expected);
	if ($result->{'not_found'}) {
		$office_fail->($c, 404, 'not_found', 'no such document or revision');
		return;
	}
	if ($result->{'stale'}) {
		$c->render(json => {
			status  => 'conflict',
			error   => 'the document is at a newer version; reload it before restoring',
			uuid    => $uuid,
			version => 0 + ($result->{'version'} // $expected),
		}, status => 409);
		return;
	}
	unless ($result->{'ok'}) {
		$office_fail->($c, 500, 'error', $result->{'error'} || 'the revision could not be restored');
		return;
	}
	$office_file_activity->($c, 'restore', $uuid);
	$c->render(json => { status => 'ok', uuid => $uuid, version => 0 + $result->{'version'} });
}

# POST /manager/office_app/import — a loose CSV/TSV file becomes a house
# spreadsheet document. The file is read only inside the house roots (the
# same guard as the preview route), parsed once, and never written.
sub action_99967 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; require JawnOS::Office::Csv; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $file = $c->param('file') // '';
	unless (!ref $file && length $file) {
		$office_fail->($c, 400, 'invalid', 'an import needs a file');
		return;
	}
	my ($ext) = $file =~ /\.([A-Za-z0-9]+)$/;
	$ext = lc($ext // '');
	my $format = $c->param('format') // '';
	$format = $ext unless !ref $format && length $format;
	unless (!ref $format && ($format eq 'csv' || $format eq 'tsv')) {
		$office_fail->($c, 400, 'invalid', 'only CSV and TSV import in this slice');
		return;
	}
	my $real = eval { abs_path($file) };
	unless (defined $real && -f $real && &subs::media_path_allowed($real) && $real !~ /\.enc$/i && ($ext eq 'csv' || $ext eq 'tsv')) {
		$office_fail->($c, 403, 'denied', 'that file is not a CSV or TSV in the house');
		return;
	}
	my $size = -s $real || 0;
	if ($size > 20 * 1024 * 1024) {
		$office_fail->($c, 413, 'too_large', 'the file is too large to import');
		return;
	}
	my $bytes = eval { read_file($real, binmode => ':raw') };
	unless (defined $bytes && length $bytes) {
		$office_fail->($c, 400, 'invalid', 'the file could not be read');
		return;
	}
	my $delimiter = ($format eq 'tsv') ? "\t" : ',';
	my $rows = JawnOS::Office::Csv::office_csv_parse($bytes, $delimiter);
	my $cols = 0;
	my $cells = 0;
	for my $row (@{ $rows }) {
		$cols = scalar @{ $row } if scalar @{ $row } > $cols;
		$cells += scalar @{ $row };
		for my $i (0 .. $#{ $row }) {
			$row->[$i] = (defined $row->[$i] && !ref $row->[$i]) ? "$row->[$i]" : '';
		}
	}
	if (scalar @{ $rows } > 50000 || $cols > 500 || $cells > 1000000) {
		$office_fail->($c, 413, 'too_large', 'the sheet is over the import cap');
		return;
	}
	my $title = $c->param('title') // '';
	$title = '' if ref $title;
	unless (length $title) {
		$title = (split '/', $real)[-1];
		$title =~ s/\.[A-Za-z0-9]+$//;
	}
	$title =~ s/[\x00-\x1f\/\\]//g;
	$title = substr($title, 0, 255);
	$title = 'Untitled spreadsheet' unless length $title;
	my $model = { schema => 1, sheets => [ { name => 'Sheet 1', rows => $rows } ] };
	my $result = JawnOS::Office::Store::office_document_create({
		kind    => 'sheet',
		title   => $title,
		model   => $model,
		summary => 'imported ' . (split '/', $real)[-1],
		source  => 'import',
	});
	unless ($result->{'ok'}) {
		$office_fail->($c, 500, 'error', $result->{'error'} || 'the import could not be stored');
		return;
	}
	$office_file_activity->($c, 'import', $result->{'uuid'});
	$c->render(json => {
		status  => 'ok',
		uuid    => $result->{'uuid'},
		version => 1,
		rows    => scalar @{ $rows },
		cols    => $cols,
		created => 1,
	});
}

# POST /manager/office_app/export — one sheet of a house document as CSV/TSV
# text, or with on_disk=1 a plain file under document_location/Office
# (docs/office-roadmap.md §5.2). A private document exports sealed instead.
sub action_99968 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; require JawnOS::Office::Csv; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	unless (!ref $uuid && length $uuid) {
		$office_fail->($c, 400, 'invalid', 'a document uuid is required');
		return;
	}
	my $format = $c->param('format') // 'csv';
	unless (!ref $format && ($format eq 'csv' || $format eq 'tsv')) {
		$office_fail->($c, 400, 'invalid', 'only csv and tsv export in this slice');
		return;
	}
	my $on_disk = ($c->param('on_disk') || '') =~ /^(?:1|true|yes)$/i ? 1 : 0;
	my $doc = JawnOS::Office::Store::office_document_get($uuid);
	unless ($doc) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	if (($doc->{'visibility'} // '') eq 'private') {
		$office_fail->($c, 400, 'invalid', 'a private document exports sealed');
		return;
	}
	my $model = $doc->{'model'};
	my $version_used = 0 + $doc->{'version'};
	my $want_version = $c->param('version') // '';
	if (defined $want_version && !ref $want_version && length $want_version) {
		unless ($want_version =~ /^\d+$/) {
			$office_fail->($c, 400, 'invalid', 'the version must be a number');
			return;
		}
		my $rev = JawnOS::Office::Store::office_revision_get($uuid, 0 + $want_version);
		unless ($rev) {
			$office_fail->($c, 404, 'not_found', 'no such revision');
			return;
		}
		$model = $rev->{'model'};
		$version_used = 0 + $want_version;
	}
	unless (($doc->{'kind'} // '') eq 'sheet' && ref $model eq 'HASH' && ref $model->{'sheets'} eq 'ARRAY' && scalar @{ $model->{'sheets'} }) {
		$office_fail->($c, 400, 'invalid', 'only a spreadsheet document can be exported as CSV');
		return;
	}
	my $sheet = $model->{'sheets'}->[0];
	unless (ref $sheet eq 'HASH' && ref $sheet->{'rows'} eq 'ARRAY') {
		$office_fail->($c, 400, 'invalid', 'the spreadsheet has no rows to export');
		return;
	}
	# Resolve variables in this request's decoded copy only: plain and
	# non-formula object cells take their text, formula cells keep their
	# cached value and formula untouched, and nothing is written back.
	my $appointment_uuid = $doc->{'appointment_uuid'};
	my $context_string = (defined $appointment_uuid && !ref $appointment_uuid && length $appointment_uuid)
		? 'document:' . $appointment_uuid
		: 'template:sheet';
	my $parsed_context;
	my $context_ready = 0;
	for my $row (@{ $sheet->{'rows'} }) {
		next unless ref $row eq 'ARRAY';
		for my $col (0 .. $#{ $row }) {
			my $cell = $row->[$col];
			my $text;
			if (!ref $cell) {
				$text = defined $cell ? "$cell" : undef;
			}
			elsif (ref $cell eq 'HASH' && !exists $cell->{'f'} && defined $cell->{'v'} && !ref $cell->{'v'}) {
				$text = "$cell->{'v'}";
			}
			next unless defined $text && index($text, '->') >= 0;
			unless ($context_ready) {
				my $parsed = eval { &text_area_context($context_string) };
				$parsed_context = $@ ? {} : $parsed;
				$context_ready = 1;
			}
			my ($resolved) = eval { &text_area_magic($text, $parsed_context, { plain => 1 }) };
			next if $@;
			next unless defined $resolved;
			if (ref $cell eq 'HASH') {
				$cell->{'v'} = $resolved;
			}
			else {
				$row->[$col] = $resolved;
			}
		}
	}
	my $delimiter = ($format eq 'tsv') ? "\t" : ',';
	my $data = JawnOS::Office::Csv::office_csv_generate($sheet->{'rows'}, $delimiter);
	my $filename = $doc->{'title'} // '';
	$filename =~ s/[\x00-\x1f\/\\]//g;
	$filename =~ s/[^A-Za-z0-9._-]+/-/g;
	$filename =~ s/^-+//;
	$filename =~ s/-+$//;
	$filename = substr($filename, 0, 200);
	$filename = 'document' unless length $filename;
	$filename .= '.' . $format;
	if ($on_disk) {
		# The plain on-disk export lives beside the sealed one under
		# document_location/Office, with a server-chosen name and no symlink out.
		my $base = &subs::setting_grabber({ app => 'misc', setting => 'document_location' });
		$base = &subs::home($base || '~') . '/Office';
		eval { require File::Path; File::Path::make_path($base) } if !-d $base;
		unless (-d $base && &subs::media_path_allowed($base)) {
			$office_fail->($c, 500, 'error', 'the Office export folder is not available');
			return;
		}
		my $stem = $doc->{'title'} // 'document';
		$stem =~ s/[\x00-\x1f\/\\]//g;
		$stem =~ s/[^A-Za-z0-9._-]+/-/g;
		$stem =~ s/^-+//;
		$stem =~ s/-+$//;
		$stem = substr($stem, 0, 160) || 'document';
		my $target = sprintf('%s/%s-v%d.%s', $base, $stem, $version_used, $format);
		my $n = 1;
		while (-e $target && $n < 200) {
			$target = sprintf('%s/%s-v%d-%d.%s', $base, $stem, $version_used, $n++, $format);
		}
		my $tmp = "$base/.export-" . &subs::random_string_creator(12) . '.' . $format;
		my $wrote = eval {
			open my $fh, '>:raw', $tmp or die "cannot stage export";
			print {$fh} $data or die "cannot write export";
			close $fh or die "cannot close export";
			rename $tmp, $target or die "cannot place export";
			1;
		};
		unlink $tmp if -e $tmp;
		unless ($wrote && -f $target) {
			unlink $target if -e $target;
			$office_fail->($c, 500, 'error', 'the export could not be written');
			return;
		}
		chmod 0600, $target;
		$office_file_activity->($c, 'export', $uuid);
		$c->render(json => {
			status   => 'ok',
			uuid     => $uuid,
			version  => $version_used,
			format   => $format,
			filename => $filename,
			file     => $target,
			name     => (split '/', $target)[-1],
			bytes    => length($data),
			on_disk  => 1,
		});
		return;
	}
	$office_file_activity->($c, 'export', $uuid);
	$c->render(json => {
		status   => 'ok',
		uuid     => $uuid,
		version  => $version_used,
		format   => $format,
		filename => $filename,
		data     => $data,
	});
}

# GET /manager/office_app/documents — the house document list for reopening.
sub action_99969 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $kind = $c->param('kind') // '';
	if (ref $kind || (length $kind && $kind !~ /^(?:writer|sheet|slides)$/)) {
		$office_fail->($c, 400, 'invalid', 'kind must be writer, sheet or slides');
		return;
	}
	my $documents = JawnOS::Office::Store::office_document_list(length $kind ? { kind => $kind } : {});
	my $locked = !(eval { &subs::private_revealed() } && eval { &subs::private_reachable_now() });
	if ($locked) {
		$documents = [ grep { ($_->{'visibility'} // '') ne 'private' } @{$documents} ];
	}
	$c->render(json => { status => 'ok', documents => $documents });
}

# GET /manager/office_app/variables — the variable names a document's text
# can say in its context, plus the tokens (and sheet cells) whose text
# resolves there. Writer and Presentation documents scan their text for
# tokens the same way sheet formulas do, so $app->setting; displays resolved
# on every surface while the stored model keeps the token.
sub action_99970 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	unless (!ref $uuid && length $uuid) {
		$office_fail->($c, 400, 'invalid', 'a document uuid is required');
		return;
	}
	my $doc = JawnOS::Office::Store::office_document_get($uuid);
	unless ($doc) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	# Private documents never leak their model text through the variables
	# route while the private grant is closed.
	if (($doc->{'visibility'} || '') eq 'private' && eval { &subs::app_private_now('office_app'); 1 }) {
		unless (eval { &subs::private_revealed() } && eval { &subs::private_reachable_now() }) {
			$office_fail->($c, 403, 'denied', 'this document is private');
			return;
		}
	}
	my $appointment_uuid = $doc->{'appointment_uuid'};
	my $doc_kind = ($doc->{'kind'} || '');
	$doc_kind = 'sheet' unless $doc_kind =~ /^(?:writer|sheet|slides)$/;
	my $context_string = (defined $appointment_uuid && !ref $appointment_uuid && length $appointment_uuid)
		? 'document:' . $appointment_uuid
		: 'template:' . $doc_kind;
	my $parsed_context = &text_area_context($context_string);
	my $rows = &text_editor_variables($parsed_context);
	my @variables;
	if (ref $rows eq 'ARRAY') {
		for my $row (@{ $rows }) {
			next unless ref $row eq 'HASH';
			push @variables, {
				name  => $row->{'name'},
				value => defined $row->{'value'} ? "$row->{'value'}" : '',
			};
		}
	}
	my %cells;
	my %tokens;
	my %seen_tokens;
	# One token scan shared by sheet formulas and Writer/Slides prose: find
	# $app->setting tokens, canonicalise the app the way the sheet path does,
	# and resolve each unseen token once in this document's context.
	my $scan_tokens = sub {
		my ($text) = @_;
		return unless defined $text && !ref $text && index($text, '->') >= 0;
		while ($text =~ /(\$\{[^}&\n]+\}|\$?[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)*)->([A-Za-z0-9_]+);?/g) {
			my ($raw_app, $setting) = ($1, $2);
			my $app = $raw_app;
			$app =~ s/^\$\{//;
			$app =~ s/\}$//;
			$app =~ s/^\$//;
			my $canonical_app = &subs::unformat_name($app);
			my $canonical = '$' . $canonical_app . '->' . $setting;
			next if $seen_tokens{$canonical}++;
			my ($resolved, $found) = eval { &text_area_magic($canonical . ';', $parsed_context, { plain => 1 }) };
			next if $@;
			next unless $found;
			$tokens{$canonical} = defined $resolved ? "$resolved" : '';
		}
	};
	my $model = $doc->{'model'};
	if (ref $model eq 'HASH' && ref $model->{'sheets'} eq 'ARRAY') {
		for my $sheet_idx (0 .. $#{ $model->{'sheets'} }) {
			my $sheet = $model->{'sheets'}->[$sheet_idx];
			next unless ref $sheet eq 'HASH' && ref $sheet->{'rows'} eq 'ARRAY';
			for my $r (0 .. $#{ $sheet->{'rows'} }) {
				my $row = $sheet->{'rows'}->[$r];
				next unless ref $row eq 'ARRAY';
				for my $col (0 .. $#{ $row }) {
					my $cell = $row->[$col];
					if (ref $cell eq 'HASH' && defined $cell->{'f'} && !ref $cell->{'f'}) {
						my $masked = $cell->{'f'};
						$masked =~ s/"(?:[^"]|"")*"/""/g;
						$scan_tokens->($masked);
					}
					my $text;
					if (!ref $cell) {
						$text = defined $cell ? "$cell" : undef;
					}
					elsif (ref $cell eq 'HASH' && !exists $cell->{'f'} && defined $cell->{'v'} && !ref $cell->{'v'}) {
						$text = "$cell->{'v'}";
					}
					next unless defined $text && index($text, '->') >= 0;
					my ($resolved) = eval { &text_area_magic($text, $parsed_context, { plain => 1 }) };
					next if $@;
					if (defined $resolved && "$resolved" ne $text) {
						$cells{"$sheet_idx:$r:$col"} = "$resolved";
					}
				}
			}
		}
	}
	# Writer blocks and slide shapes carry their text in runs/cells/notes:
	# walk every string in the model (depth-capped) for tokens to resolve.
	if (($doc_kind eq 'writer' || $doc_kind eq 'slides') && ref $model eq 'HASH') {
		my $scanned = 0;
		my $walk;
		$walk = sub {
			my ($value, $depth) = @_;
			return if $depth > 12 || $scanned > 20000;
			if (ref $value eq 'ARRAY') {
				$walk->($_, $depth + 1) for @{ $value };
				return;
			}
			if (ref $value eq 'HASH') {
				$walk->($value->{$_}, $depth + 1) for keys %{ $value };
				return;
			}
			return if ref $value || !defined $value;
			$scanned++;
			$scan_tokens->("$value");
		};
		$walk->($model, 0);
	}
	$c->render(json => {
		status    => 'ok',
		context   => $context_string,
		variables => \@variables,
		cells     => \%cells,
		tokens    => \%tokens,
	});
}

# GET /manager/office_app/email_compose — a new mail carrying an office
# (xlsx/docx/pptx) upload from an appointment, opened from a house document being sent.
sub action_99971 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	# The compose view carries the customer's address and decrypted drafts.
	unless ((($c->session('authentication') || '') eq 'approved'
			&& !&subs::guest_browser_session($c->session('privilege'), $c->session('source')))) {
		return $c->rendered(403);
	}
	my $appt_uuid = $c->param('appt_uuid') // '';
	my $file_uuid = $c->param('file_uuid') // '';
	my $doc_uuid = $c->param('doc_uuid') // '';
	my $email = $c->param('email') // '';
	$appt_uuid = '' if ref $appt_uuid;
	$file_uuid = '' if ref $file_uuid;
	$doc_uuid = '' if ref $doc_uuid;
	$email = '' if ref $email;
	my $appointment = eval { &subs::db_select('appointments', undef, { uuid => $appt_uuid })->hash };
	unless ($appointment && ref $appointment eq 'HASH') {
		$office_fail->($c, 400, 'invalid', 'no such upload');
		return;
	}
	my $files = $appointment->{'file'};
	if (!ref $files) {
		$files = eval { decode_json($files) };
	}
	$files = [] unless ref $files eq 'ARRAY';
	my $entry;
	for my $candidate (@{ $files }) {
		next unless ref $candidate eq 'HASH';
		next unless defined $candidate->{'uuid'} && !ref $candidate->{'uuid'} && $candidate->{'uuid'} eq $file_uuid;
		$entry = $candidate;
		last;
	}
	my $f = $entry ? $entry->{'f'} : undef;
	my $ext;
	if (defined $f && !ref $f) {
		($ext) = $f =~ /\.(xlsx|docx|pptx)\z/i;
	}
	unless (defined $f && !ref $f && defined $ext && length $ext && -f $f && &subs::media_path_allowed($f)) {
		$office_fail->($c, 400, 'invalid', 'that file is not an office upload');
		return;
	}
	$ext = lc($ext);
	my $base = (split '/', $f)[-1] // '';
	$base =~ s/\.(?:xlsx|docx|pptx)\z//i;
	$base =~ s/[\x00-\x1f\/\\]//g;
	$base = substr($base, 0, 255);
	my $title = '';
	if (length $doc_uuid) {
		my $doc = eval { JawnOS::Office::Store::office_document_get($doc_uuid) };
		if ($doc && ref $doc eq 'HASH' && defined $doc->{'title'} && !ref $doc->{'title'}) {
			$title = $doc->{'title'};
			$title =~ s/[\x00-\x1f\/\\]//g;
			$title = substr($title, 0, 255);
		}
	}
	$title = $base unless length $title;
	$title = ($ext eq 'docx' ? 'document' : $ext eq 'pptx' ? 'presentation' : 'spreadsheet') unless length $title;
	my $attachment = {
		uuid => $file_uuid,
		src => '/images/decipherable/file.png',
		file => {
			f => $f,
			uuid => $file_uuid,
			type => 'software',
			of => $title . '.' . lc($ext),
		},
	};
	my $draft = {};
	my $content = $c->render_to_string(
		template => 'mail/email_compose',
		email => $email,
		draft => $draft,
		drafts => [],
		timestamp => $draft->{'timestamp'} || &subs::rightNow(),
		attachments => [$attachment],
		purpose => '',
		compose_title => $title . ' — Office',
		magic_vars => length $doc_uuid ? 'document:' . $doc_uuid : ''
	);
	$c->render(json => { html => $content });
}

# POST /manager/office_app/remember — where the person left off: the surface
# they are on and (when a house document is open) that document. The window
# action reads both on the next plain open and starts on a blank page of that
# surface. Either field may be sent alone; a uuid must name a real document.
sub action_99972 {
	my $c = shift;
	my $surface = $c->param('surface') // '';
	my $uuid = $c->param('uuid') // '';
	$surface = '' if ref $surface;
	$uuid = '' if ref $uuid;
	unless (!length $surface || $surface =~ /^(?:writer|sheet|slides)$/) {
		$office_fail->($c, 400, 'invalid', 'a surface must be writer, sheet or slides');
		return;
	}
	unless (length $surface || length $uuid) {
		$office_fail->($c, 400, 'invalid', 'nothing to remember');
		return;
	}
	if (length $uuid) {
		unless (eval { require JawnOS::Office::Store; 1 }) {
			$office_fail->($c, 500, 'error', 'the document store is unavailable');
			return;
		}
		my $doc = JawnOS::Office::Store::office_document_get($uuid);
		unless ($doc) {
			$office_fail->($c, 404, 'not_found', 'no such document');
			return;
		}
		if (!length $surface && ($doc->{'kind'} || '') =~ /^(?:writer|sheet|slides)$/) {
			$surface = $doc->{'kind'};
		}
	}
	eval {
		&subs::setting_setter({ app => 'office_app', setting => 'last_surface', value => $surface }) if length $surface;
		&subs::setting_setter({ app => 'office_app', setting => 'last_document', value => $uuid }) if length $uuid;
		1;
	};
	$c->render(json => { status => 'ok', surface => $surface, uuid => $uuid });
}

# POST /manager/office_app/replace_attachment — Phase 3's confirmed second
# press. The client first exports the current head (the export route records
# the bytes in the revision's export_path), then calls here with that file
# descriptor. We re-read the appointment, keep every previous descriptor as
# a revision, and replace only the named entry — a standalone write could
# otherwise be overwritten by any other writer of appointments.file.
sub action_99973 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	my $expected = $c->param('expected_version') // '';
	my $file_uuid = $c->param('file_uuid') // '';
	my $file_path = $c->param('file') // '';
	$uuid = '' if ref $uuid;
	$expected = '' if ref $expected;
	$file_uuid = '' if ref $file_uuid;
	$file_path = '' if ref $file_path;
	unless (length $uuid && length $file_uuid && "$expected" =~ /^\d+$/ && 0 + $expected > 0) {
		$office_fail->($c, 400, 'invalid', 'a document, a version and a file uuid are required');
		return;
	}
	my $doc = JawnOS::Office::Store::office_document_get($uuid);
	unless ($doc) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	if ($office_private_locked->($doc)) {
		$office_fail->($c, 403, 'denied', 'this document is private');
		return;
	}
	if (0 + ($doc->{'version'} || 0) != 0 + $expected) {
		$office_fail->($c, 409, 'conflict', 'the document changed; export the current version first');
		return;
	}
	my $appt_uuid = $doc->{'appointment_uuid'} // '';
	unless (length $appt_uuid && $appt_uuid =~ /^[A-Za-z0-9_-]{1,64}$/) {
		$office_fail->($c, 400, 'invalid', 'this document is not linked to an appointment');
		return;
	}
	# Re-read at write time; never cache the descriptor across the confirm.
	my $appt = eval { &subs::db_select('appointments', undef, { uuid => $appt_uuid })->hash };
	unless ($appt && ref $appt eq 'HASH') {
		$office_fail->($c, 404, 'not_found', 'no such appointment');
		return;
	}
	my $files = $appt->{'file'};
	if (!ref $files) { $files = eval { decode_json($files) }; }
	$files = [] unless ref $files eq 'ARRAY';
	my ($found, $old);
	for my $entry (@{ $files }) {
		next unless ref $entry eq 'HASH';
		if ((defined $entry->{'f'} && !ref $entry->{'f'} && length $file_path && $entry->{'f'} eq $file_path) ||
				(defined $entry->{'export_document_uuid'} && $entry->{'export_document_uuid'} eq $uuid)) {
			$old = $entry;
		}
		if (defined $entry->{'uuid'} && !ref $entry->{'uuid'} && $entry->{'uuid'} eq $file_uuid) {
			$found = $entry;
		}
	}
	unless ($found) {
		$office_fail->($c, 404, 'not_found', 'the new export is not on this appointment');
		return;
	}
	# The file uuid being replaced is the new descriptor: any other export
	# descriptor on the appointment belongs to the previous attachment.
	if (!$old) {
		for my $entry (@{ $files }) {
			next unless ref $entry eq 'HASH';
			next if $entry == $found;
			next unless defined $entry->{'f'} || defined $entry->{'export_document_uuid'};
			$old = $entry;
			last;
		}
	}
	if (length $file_path) {
		my $real = eval { abs_path($file_path) };
		unless (defined $real && -f $real && &subs::media_path_allowed($real)) {
			$office_fail->($c, 403, 'denied', 'the export is not inside the house roots');
			return;
		}
	}
	# Keep the previous descriptor as an immutable revision record before
	# the appointment row changes (the old file itself is never deleted).
	if ($old && ref $old eq 'HASH') {
		eval {
			JawnOS::Office::Store::office_document_save_conflict($uuid, $doc->{'model'}, 0 + $expected);
			1;
		};
	}
	else {
		# No prior descriptor: still snapshot the head so the replace is
		# recorded in history (a fresh revision of the same model).
		eval {
			JawnOS::Office::Store::office_document_note_revision($uuid, 0 + $expected,
				'attachment replaced', $doc->{'model'}, $file_path);
			1;
		};
	}
	$found->{'replaces'} = $old ? (($old->{'f'} || $old->{'uuid'} || '')) : '';
	$found->{'replaced_at'} = &subs::rightNow();
	$found->{'export_document_uuid'} = $uuid;
	my $wrote = eval {
		&subs::db_update('appointments', { file => encode_json($files) }, { uuid => $appt_uuid });
		1;
	};
	unless ($wrote) {
		$office_fail->($c, 500, 'error', 'the appointment could not be updated');
		return;
	}
	$office_file_activity->($c, 'replace_attachment', $uuid);
	$c->render(json => {
		status => 'ok',
		uuid => $uuid,
		appointment_uuid => $appt_uuid,
		replaced => (defined $found->{'replaces'} && length $found->{'replaces'}) ? 1 : 0,
	});
}

# POST /manager/office_app/privacy — Phase 5: mark a house document private
# (or public again). The document envelope carries visibility like any other
# house row; the app's existing padlock and private-reveal rules decide when
# the window shows it, and exports of private documents are sealed by the
# export route below with the house key.
sub action_99974 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	my $visibility = $c->param('visibility') // '';
	$uuid = '' if ref $uuid;
	$visibility = '' if ref $visibility;
	unless (length $uuid && ($visibility eq 'private' || $visibility eq 'public')) {
		$office_fail->($c, 400, 'invalid', 'a document and private or public visibility are required');
		return;
	}
	my $doc = JawnOS::Office::Store::office_document_get($uuid);
	unless ($doc) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	my $wrote = eval {
		&subs::db_update('office_document', { visibility => ($visibility eq 'private' ? 'private' : '') }, { uuid => $uuid });
		1;
	};
	unless ($wrote) {
		$office_fail->($c, 500, 'error', 'the privacy setting could not be saved');
		return;
	}
	$c->render(json => { status => 'ok', uuid => $uuid, visibility => $visibility });
}

# POST /manager/office_app/sealed_export — Phase 5: a private document's
# export is written as a real sealed file under document_location/Office, not
# returned as plaintext JSON. The path is server-chosen, written through a
# temp file, and sealed with the same house key/suds the rest of the house
# uses (no second key path); the revision records the sealed path.
sub action_99975 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; require JawnOS::Office::Csv; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	my $format = $c->param('format') // 'csv';
	$uuid = '' if ref $uuid;
	$format = 'csv' if ref $format || ($format ne 'csv' && $format ne 'tsv');
	unless (length $uuid) {
		$office_fail->($c, 400, 'invalid', 'a document uuid is required');
		return;
	}
	my $doc = JawnOS::Office::Store::office_document_get($uuid);
	unless ($doc) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	unless (($doc->{'visibility'} || '') eq 'private') {
		$office_fail->($c, 400, 'invalid', 'only a private document exports sealed');
		return;
	}
	my $secret = eval { &subs::session_suds($c) };
	unless (defined $secret && length $secret) {
		$office_fail->($c, 403, 'denied', 'the house key is not available in this session');
		return;
	}
	my $model = $doc->{'model'};
	unless (ref $model eq 'HASH' && ref $model->{'sheets'} eq 'ARRAY' && scalar @{ $model->{'sheets'} }) {
		$office_fail->($c, 400, 'invalid', 'only a spreadsheet exports as CSV here');
		return;
	}
	my $sheet = $model->{'sheets'}->[0];
	unless (ref $sheet eq 'HASH' && ref $sheet->{'rows'} eq 'ARRAY') {
		$office_fail->($c, 400, 'invalid', 'the spreadsheet has no rows to export');
		return;
	}
	# Resolve variables in this request's copy only, as the plain export does.
	my $context_string = (defined $doc->{'appointment_uuid'} && length $doc->{'appointment_uuid'})
		? 'document:' . $doc->{'appointment_uuid'} : 'template:sheet';
	for my $row (@{ $sheet->{'rows'} }) {
		next unless ref $row eq 'ARRAY';
		for my $col (0 .. $#{ $row }) {
			my $cell = $row->[$col];
			my $text;
			if (!ref $cell) { $text = defined $cell ? "$cell" : undef; }
			elsif (ref $cell eq 'HASH' && !exists $cell->{'f'} && defined $cell->{'v'} && !ref $cell->{'v'}) { $text = "$cell->{'v'}"; }
			next unless defined $text && index($text, '->') >= 0;
			my $parsed = eval { &text_area_context($context_string) };
			next if $@;
			my ($resolved) = eval { &text_area_magic($text, $parsed, { plain => 1 }) };
			next if $@ || !defined $resolved;
			if (ref $cell eq 'HASH') { $cell->{'v'} = $resolved; }
			else { $row->[$col] = $resolved; }
		}
	}
	my $data = JawnOS::Office::Csv::office_csv_generate($sheet->{'rows'}, ($format eq 'tsv' ? "\t" : ','));
	# Server-chosen path: document_location/Office/<title>-v<version>.<fmt>.enc
	my $base = &subs::setting_grabber({ app => 'misc', setting => 'document_location' });
	$base = &subs::home($base || '~') . '/Office';
	eval { require File::Path; File::Path::make_path($base) } if !-d $base;
	unless (-d $base && &subs::media_path_allowed($base)) {
		$office_fail->($c, 500, 'error', 'the Office export folder is not available');
		return;
	}
	my $name = $doc->{'title'} // 'document';
	$name =~ s/[\x00-\x1f\/\\]//g;
	$name =~ s/[^A-Za-z0-9._-]+/-/g;
	$name =~ s/^-+//;
	$name =~ s/-+$//;
	$name = substr($name, 0, 160) || 'document';
	my $target = sprintf('%s/%s-v%d.%s.enc', $base, $name, 0 + ($doc->{'version'} || 1), $format);
	my $n = 1;
	while (-e $target && $n < 200) {
		$target = sprintf('%s/%s-v%d-%d.%s.enc', $base, $name, 0 + ($doc->{'version'} || 1), $n++, $format);
	}
	my $plainTmp = "$target.part." . &subs::random_string_creator(12) . '.plain';
	my $wrote = eval {
		open my $fh, '>:raw', $plainTmp or die "cannot stage export";
		print {$fh} $data or die "cannot write export";
		close $fh or die "cannot close export";
		1;
	};
	unless ($wrote) {
		$office_fail->($c, 500, 'error', 'the export could not be staged');
		return;
	}
	my $sealed = eval { &subs::seal_file($plainTmp, $target, $secret, 'aes-256-ctr'); 1 };
	unlink $plainTmp if -e $plainTmp;
	unless ($sealed && -f $target) {
		unlink $target if -e $target;
		$office_fail->($c, 500, 'error', 'the export could not be sealed');
		return;
	}
	chmod 0600, $target;
	$office_file_activity->($c, 'sealed_export', $uuid);
	$c->render(json => {
		status => 'ok',
		uuid => $uuid,
		version => 0 + ($doc->{'version'} || 1),
		format => $format,
		file => $target,
		name => (split '/', $target)[-1],
		size => -s $target || 0,
	});
}

# POST /manager/office_app/asset — store one embedded picture as a house file
# and an office_asset row (§4.5, §5.1). The document must exist and be one the
# caller may write; the bytes must be a PNG, JPEG, GIF or WebP under the Writer
# image cap. The path is server-chosen under document_location/Office/assets,
# written temp-file + rename at mode 0600, and the row carries its sha256. The
# model keeps only the asset id; the bytes travel by the file relay.
sub action_99976 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	$uuid = '' if ref $uuid;
	unless (length $uuid) {
		$office_fail->($c, 400, 'invalid', 'a document uuid is required');
		return;
	}
	my $doc = JawnOS::Office::Store::office_document_get($uuid);
	unless ($doc) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	if ($office_asset_private->($doc)) {
		$office_fail->($c, 403, 'denied', 'this document is private');
		return;
	}
	my ($bytes, $mime);
	my $data = $c->param('data');
	if (defined $data && !ref $data && length $data) {
		my ($declared, $b64) = $data =~ /^data:(image\/(?:png|jpe?g|gif|webp));base64,([A-Za-z0-9+\/=]+)$/;
		unless (defined $declared && defined $b64) {
			$office_fail->($c, 400, 'invalid', 'the image must be a PNG, JPEG, GIF or WebP data URL');
			return;
		}
		$mime = $declared eq 'image/jpg' ? 'image/jpeg' : $declared;
		$bytes = eval { decode_base64($b64) };
	}
	else {
		my @uploads = eval { @{ $c->req->uploads } };
		my $upload = $uploads[0];
		unless ($upload) {
			$office_fail->($c, 400, 'invalid', 'an image is required');
			return;
		}
		my $declared = lc($upload->headers->content_type // '');
		$declared =~ s/;.*//;
		$declared = 'image/jpeg' if $declared eq 'image/jpg';
		unless ($OFFICE_ASSET_MIME{$declared}) {
			$office_fail->($c, 400, 'invalid', 'the image must be a PNG, JPEG, GIF or WebP');
			return;
		}
		$mime = $declared;
		$bytes = eval { read_file($upload->asset->path, binmode => ':raw') };
	}
	unless (defined $bytes && length $bytes) {
		$office_fail->($c, 400, 'invalid', 'the image could not be read');
		return;
	}
	if (length $bytes > 2 * 1024 * 1024) {
		$office_fail->($c, 413, 'too_large', 'that image is over 2 MB');
		return;
	}
	# The bytes decide: every accepted type has a signature, so a file that
	# merely claims to be a PNG is refused rather than served as one.
	my $sniffed = $office_asset_sniff->($bytes);
	unless ($sniffed) {
		$office_fail->($c, 400, 'invalid', 'the image must be a PNG, JPEG, GIF or WebP');
		return;
	}
	if (defined $mime && $mime ne $sniffed) {
		$office_fail->($c, 400, 'invalid', 'the image is not the type it names');
		return;
	}
	$mime = $sniffed;
	my $ext = $OFFICE_ASSET_MIME{$mime};
	my $asset_uuid = &subs::random_string_creator(21);
	unless (defined $asset_uuid && $asset_uuid =~ /^[A-Za-z0-9_-]{1,64}$/) {
		$office_fail->($c, 500, 'error', 'the image could not be stored');
		return;
	}
	my $dir = $office_asset_dir->($uuid);
	eval { require File::Path; File::Path::make_path($dir) } unless -d $dir;
	unless (-d $dir && &subs::media_path_allowed($dir)) {
		$office_fail->($c, 500, 'error', 'the Office asset folder is not available');
		return;
	}
	my $target = $dir . '/' . $asset_uuid . '.' . $ext;
	my $temp = $target . '.part.' . &subs::random_string_creator(12);
	my $wrote = eval {
		open my $fh, '>:raw', $temp or die 'cannot stage asset';
		print {$fh} $bytes or die 'cannot write asset';
		close $fh or die 'cannot close asset';
		chmod 0600, $temp or die 'cannot mode asset';
		rename $temp, $target or die 'cannot place asset';
		1;
	};
	unless ($wrote) {
		unlink $temp if -e $temp;
		unlink $target if -e $target;
		$office_fail->($c, 500, 'error', 'the image could not be stored');
		return;
	}
	my $sha = sha256_hex($bytes);
	my $row = JawnOS::Office::Store::office_asset_put({
		uuid          => $asset_uuid,
		document_uuid => $uuid,
		file          => $target,
		mime          => $mime,
		size          => length($bytes),
		sha256        => $sha,
	});
	unless ($row->{'ok'}) {
		unlink $target if -e $target;
		$office_fail->($c, 500, 'error', $row->{'error'} || 'the image could not be stored');
		return;
	}
	$office_file_activity->($c, 'asset', $uuid);
	$c->render(json => {
		status => 'ok',
		uuid   => $asset_uuid,
		mime   => $mime,
		size   => length($bytes),
		url    => '/manager/office_app/asset?uuid=' . $asset_uuid,
	});
}

# GET /manager/office_app/asset — serve the bytes of one embedded picture to
# the document that names it. The same private-document guard as the model
# routes applies; a sealed name is never served, and the path must stay inside
# the house roots. No listing, no guessing: only a row that exists.
# GET /manager/office_app/templates — saved office templates, optional kind.
sub action_99986 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $kind = $c->param('kind') // '';
	$kind = '' if ref $kind || $kind !~ /^(?:writer|sheet|slides)$/;
	my $templates = JawnOS::Office::Store::office_template_list(length $kind ? { kind => $kind } : {});
	$c->render(json => { status => 'ok', templates => $templates });
}

# POST /manager/office_app/template — save an existing document as a template.
sub action_99987 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	unless (!ref $uuid && length $uuid) {
		$office_fail->($c, 400, 'invalid', 'a document uuid is required');
		return;
	}
	my $result = JawnOS::Office::Store::office_document_save_template($uuid, $c->param('title'));
	if ($result->{'not_found'}) {
		$office_fail->($c, 404, 'not_found', 'no such document');
		return;
	}
	unless ($result->{'ok'}) {
		$office_fail->($c, 400, 'invalid', $result->{'error'} || 'the template could not be saved');
		return;
	}
	$c->render(json => { status => 'ok', %{$result} });
}

# POST /manager/office_app/template_new — a fresh document from a template.
sub action_99988 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $uuid = $c->param('uuid') // '';
	unless (!ref $uuid && length $uuid) {
		$office_fail->($c, 400, 'invalid', 'a template uuid is required');
		return;
	}
	my $result = JawnOS::Office::Store::office_document_new_from_template($uuid, $c->param('title'));
	if ($result->{'not_found'}) {
		$office_fail->($c, 404, 'not_found', 'no such template');
		return;
	}
	unless ($result->{'ok'}) {
		$office_fail->($c, 400, 'invalid', $result->{'error'} || 'the document could not be created');
		return;
	}
	$office_file_activity->($c, 'create', $result->{'uuid'});
	$c->render(json => { status => 'ok', %{$result} });
}

# POST /manager/office_app/asset_gc — collect embedded Office pictures nothing
# references (docs/office-roadmap.md §4.5). A dry run reports the candidates;
# removing them needs apply=1 and confirm=1.
sub action_99989 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $apply = ($c->param('apply') || '') =~ /^(?:1|true|yes)$/i ? 1 : 0;
	if ($apply && ($c->param('confirm') || '') ne '1') {
		$office_fail->($c, 400, 'invalid', 'confirm=1 is required to remove unused images');
		return;
	}
	my $hours = $c->param('min_age_hours');
	my $result = JawnOS::Office::Store::office_asset_gc({
		apply         => $apply,
		min_age_hours => (defined $hours && !ref $hours ? $hours : 24),
	});
	$c->render(json => { status => 'ok', apply => $apply, %{$result} });
}

# GET /manager/office_app/search?q=...
#
# Search house documents by title and their model text. A private document is
# omitted while the private grant is closed.
sub action_99985 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $q = $c->param('q') // $c->param('term') // '';
	$q = '' if ref $q;
	my $kind = $c->param('kind') // '';
	$kind = '' if ref $kind || $kind !~ /^(?:writer|sheet|slides)$/;
	my $sealed_private = 0;
	if (eval { &subs::app_private_now('office_app'); 1 }) {
		$sealed_private = 1
			unless eval { &subs::private_revealed() } && eval { &subs::private_reachable_now() };
	}
	my $result = JawnOS::Office::Store::office_document_search($q, {
		kind => $kind, sealed_private => $sealed_private,
	});
	unless ($result->{'ok'}) {
		$office_fail->($c, 400, 'invalid', $result->{'error'} || 'the search could not run');
		return;
	}
	$c->render(json => { status => 'ok', %{$result} });
}

# POST /manager/office_app/retention
#
# How many revisions each document keeps (5-500, default 50). Older revisions
# named by an export or an appointment attachment, and conflict copies, are
# still kept beyond that count.
sub action_99984 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$office_fail->($c, 500, 'error', 'the document store is unavailable');
		return;
	}
	my $result = JawnOS::Office::Store::office_revision_retain_set($c->param('value'));
	if ($result->{'ok'}) {
		$c->render(json => { status => 'ok', value => $result->{'value'} });
		return;
	}
	$office_fail->($c, 400, 'invalid', $result->{'error'} || 'the retention setting is not valid');
}

sub action_99977 {
	my $c = shift;
	unless (eval { require JawnOS::Office::Store; 1 }) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	my $uuid = $c->param('uuid') // '';
	$uuid = '' if ref $uuid;
	my $asset = length $uuid ? JawnOS::Office::Store::office_asset_get($uuid) : undef;
	unless ($asset) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	my $doc = JawnOS::Office::Store::office_document_get($asset->{'document_uuid'});
	unless ($doc) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	if ($office_asset_private->($doc)) {
		$c->render(text => 'forbidden', status => 403);
		return;
	}
	my $mime = $asset->{'mime'} // '';
	unless ($OFFICE_ASSET_MIME{$mime}) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	my $file = $asset->{'file'} // '';
	my $real = length $file ? eval { abs_path($file) } : undef;
	unless (defined $real && -f $real && &subs::media_path_allowed($real) && $real !~ /\.enc$/i) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	my $bytes = eval { read_file($real, binmode => ':raw') };
	unless (defined $bytes) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	$c->res->headers->header('Content-Type' => $mime);
	$c->res->headers->header('Content-Length' => length $bytes);
	$c->res->headers->header('Cache-Control' => 'private, no-store');
	$c->res->headers->header('X-Content-Type-Options' => 'nosniff');
	$c->res->headers->header('Content-Disposition' => 'inline');
	$c->render(data => $bytes);
}

1;
