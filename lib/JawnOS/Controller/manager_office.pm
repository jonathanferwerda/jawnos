package Manager;

# manager_office: the Office app's read-only preview window.
#
# Phase 1 is deliberately read-only: the window lists the office files in the
# IDE's current folder, opens one, and hands its bytes to a local renderer.
# Nothing on this page writes a file. A sealed name is not previewed; Folders
# owns unsealing. The preview route is the only reader, and it never follows a
# symlink out of the house roots or serves more than the preview cap.

use strict;
use warnings;
use utf8;
use Cwd qw(abs_path);
use File::Slurp qw(read_file);

# GET /manager/office_app
sub action_99960 {
	my $c = shift;
	my $settings = &subs::setting_grabber({ app => 'ide' });
	my $folder = $c->param('folder') // '';
	$folder = $settings->{'folder_selector'} // '' unless length $folder;
	$folder = &subs::home($folder || '~');
	my $real_folder = eval { abs_path($folder) };
	$folder = $real_folder if defined $real_folder && -d $real_folder;
	$folder = &subs::home('~') unless -d $folder && &subs::media_path_allowed($folder);

	my $given = $c->param('file') // '';
	my $file = $given;
	unless (length $file) {
		my $last = &subs::setting_grabber({ app => 'office_app', setting => 'last_file' });
		$file = $last if defined $last && length $last && -f $last && &subs::media_path_allowed($last);
	}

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
			if ($type eq 'office' || $type eq 'pdf') {
				$selected = {
					file => $file,
					name => (split '/', $file)[-1],
					type => $type,
					surface => $info->{'surface'} || '',
					size => (-s $file || 0)
				};
				&subs::setting_setter({ app => 'office_app', setting => 'last_file', value => $file });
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
		next unless $type eq 'office' || $type eq 'pdf';
		my $real = eval { abs_path($path) } // $path;
		push @files, {
			file => $real,
			name => $entry->{'short_name'} || (split '/', $path)[-1],
			type => $type,
			surface => $info->{'surface'} || '',
			size => (-s $real || 0)
		};
		last if @files >= 200;
	}

	my $folder_label = &folders_display_name($folder);
	$folder_label = $folder unless defined $folder_label && length $folder_label;
	my $window = eval {
		my $contents = $c->render_to_string(
			template => 'apps/office_app',
			selected => $selected,
			files => \@files,
			folder => $folder,
			folder_label => $folder_label,
			error => $error,
		);
		&window_maker({
			user_agent => $c->param('user_agent'),
			app => 'office_app',
			title => &subs::ui('Office'),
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
	my $real = length $file ? eval { abs_path($file) } : undef;
	unless (defined $real && -f $real && &subs::media_path_allowed($real) && $real !~ /\.enc$/i) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	my $info = &file_type_recognizer($real);
	my $type = $info->{'type'} || '';
	unless ($type eq 'office' || $type eq 'pdf') {
		$c->render(text => 'not found', status => 404);
		return;
	}
	my $size = -s $real || 0;
	if ($size > 20 * 1024 * 1024) {
		$c->render(text => 'too large', status => 413);
		return;
	}
	my ($ext) = $real =~ /\.([A-Za-z0-9]+)$/;
	$ext = lc($ext // '');
	my %mime = (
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
	);
	my $mime = $mime{$ext} || 'application/octet-stream';
	my $bytes = eval { read_file($real, binmode => ':raw') };
	unless (defined $bytes && length $bytes) {
		$c->render(text => 'not found', status => 404);
		return;
	}
	$c->res->headers->header('X-Content-Type-Options' => 'nosniff');
	$c->res->headers->header('Cache-Control' => 'private, no-store');
	$c->render(data => $bytes, content_type => $mime, content_disposition => 'inline');
}

1;
