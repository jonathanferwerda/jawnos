#!/usr/bin/perl
package Manager;

# manager_misc6: route actions moved out of Manager.pl, one sub per route so a
# route can be read and changed without opening the whole file. The package
# is still Manager, so unqualified calls to its helpers and its package
# state work exactly as they did in the single file.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use strict;
use warnings ;#'uninitialized';
use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Clone qw(clone);
use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;
use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
use Data::Dumper;
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;
use Mojo::SQLite;
use Mojo::IOLoop;

use Mojolicious::Sessions;
use Mojo::Server::Daemon;
use Mojolicious::Renderer;
use Crypt::Simple;
use CryptX;
use HTML::Strip;
use HTML::Parser;
use Data::UUID;
use Storable;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use MIME::Base64;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
use Minion;

use IPC::Open2 qw(open2);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# A condensed note heading, keyed by a digest of the note's words and the guide
# model that wrote it. The list asks once per note; a reload, a peer reopening
# the window, or a second browser on the same machine reads this instead of
# spending another model call. A failed answer is not cached, so a guide that was
# briefly away is asked again rather than wearing a word cut for good.
my %note_header_cache;

# GET /manager/icons
sub action_18867 {
	my $c = shift;
	# the desktop's own buttons are rendered with whichever icon set was active at
	# the time, so when the set changes the browser asks what the new one calls
	# each of the paths it is already showing. A live theme change passes refresh,
	# because the worker handling this request may still hold the other cut in
	# its short memo.
	&subs::icon_set_forget() if $c->param('refresh');
	my $paths = eval { decode_json $c->param('paths') } || [];
	my %icons;
	foreach my $p ( @{$paths} ) {
		next unless defined $p && $p =~ m{^/};
		$icons{$p} = &subs::icon_for($p);
	}
	$c->render(json => { icons => \%icons });
}

# GET /manager/notifications/list
sub action_22696 {
	my $c = shift;
	my $content = &notification_grabber({});
	my $contents = &window_maker({ user_agent => $c->param('user_agent'), app => 'notifications', title => 'Notifications', contents => $content },$c->param('timestamp'));
	$c->render(text => $contents);
}

# GET /manager/notifications
#
# The Notifications app: the same list, search and app filter the keyboard's
# notifications panel draws, in a window of its own. The panel stays as it is;
# both read notification_grabber.
sub action_22699 {
	my $c = shift;
	my $notifications = &notification_grabber({});
	$notifications->{'appointment_settings'} = &subs::notification_appointments();
	my $content = $c->render_to_string(template => 'apps/notifications', notifications => $notifications);
	my $contents = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'notifications',
		title => 'Notifications',
		contents => $content,
	}, $c->param('timestamp'));
	$c->render(text => $contents);
}

# GET /manager/notes
sub action_22702 {
	my $c = shift;
	# Every note, newest first, with the category it is filed under. Notes are no
	# longer appointments - a note is its text and its category. The chips, their
	# counts and the picker are drawn here so their labels go through subs::lang.
	# The list shows a one-line heading per note, not the whole note. The Guide
	# condenses a note when a model is configured; without one the template's own
	# word cut is the heading and the app never asks. header_agent tells the browser
	# which of the two it is looking at, so a house with no guide pays no requests.
	# One settings read per render, not a worker's short memo: a category saved a
	# moment ago (here or on a peer) must be on the chips and in the pickers the
	# next time the window draws. The memo still serves every row within this
	# render, so the list does not ask the settings table three hundred times.
	&subs::notes_categories_forget();
	my $notes = &subs::notes_category_rows();
	my ($counts, $total) = &subs::notes_category_counts($notes);
	my $guide_model = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' });
	# Whether a model is NAMED, not whether it answers: asking the daemon here would
	# hold the window open on a machine whose model is away. The heading route asks
	# in its own subprocess and falls back to the word cut when the answer is no.
	my $header_agent = ( defined $guide_model && length $guide_model ) ? 1 : 0;
	my $content = $c->render_to_string(
		template => 'notes/notes',
		notes => $notes,
		categories => &subs::notes_category_list(),
		statuses => &subs::notes_status_list(),
		counts => $counts,
		total => $total,
		selected => &subs::notes_category_default(),
		header_agent => $header_agent
	);
	my $contents = &window_maker({ user_agent => $c->param('user_agent'), app => 'notes', title => 'Notes', contents => $content }, $c->param('timestamp'));
	$c->render(text => $contents);
}

# GET /manager/camera
sub action_23193 {
	my $c = shift;
	# The Camera app: a panel whose buttons drive the app's own camera
	# (window.JawnCamera). In a browser there is no bridge, so the panel says so.
	my $content = $c->render_to_string(template => 'apps/camera');
	my $contents = &window_maker({ user_agent => $c->param('user_agent'), app => 'camera', title => 'Camera', contents => $content }, $c->param('timestamp'));
	$c->render(text => $contents);
}

# POST /manager/camera/photo
sub action_92011 {
	my $c = shift;
	&_camera_command($c, 'photo');
}

# POST /manager/camera/video
sub action_92012 {
	my $c = shift;
	&_camera_command($c, 'video');
}

# Ask the open Camera window to press one of its own two buttons. It is the
# same press the person makes, so the app's source, orientation and Unclaimed
# media rules all still run. Only a tab showing the Camera window acts; the
# channel is the app's own, and the handler ignores a hidden tab.
sub _camera_command {
	my ($c, $what) = @_;
	$what = '' unless defined $what;
	unless ($what eq 'photo' || $what eq 'video') {
		$c->render(json => { ok => 0, error => 'no such camera action' });
		return;
	}
	my $js = &Websocket::console_command('cameraAction', $what);
	&Websocket::send('camera', { console => $js });
	$c->render(json => { ok => 1, action => $what });
}

# A member machine hands the crest holder its cosignature. The request carries
# the peer's signature and the statement carries it again, so the roster row
# keeps a signature that still verifies after the request is gone. Only a
# machine on this house's roster can cosign, and only this house's crest.
# POST /manager/crest/cosign
sub action_24039 {
	my $c = shift;
	my $signatorial = $c->param('signatorial') || '';
	my $rm = $signatorial
		? &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]
		: undef;
	unless ($rm) { return $c->render(json => { ok => 0, error => 'no such machine' }); }
	# A keyless row must not let an unsigned caller in: the cosignature is a
	# signature, so the request has to carry one too, and the row's own key must
	# already be pinned. Without that precondition peer_verify(22456) would pin
	# whatever X-Peer-Key the first caller offered, and a keyless signatorial
	# could be claimed by whoever signs first.
	unless ($c->req->headers->header('X-Peer-Signature')) {
		return $c->render(json => { ok => 0, error => 'a signed request is required' });
	}
	unless ($rm->{'pubkey'} && &subs::peer_verify($c, $rm)) {
		return $c->render(json => { ok => 0, error => 'the signature is not that machine' });
	}
	my $body = eval { $c->req->json } || {};
	my $crest_uuid = $body->{'crest_uuid'} || $c->param('crest_uuid') || '';
	my $cosig = $body->{'cosig'};
	unless (ref $cosig eq 'HASH') {
		my $raw = $c->param('cosig') || '';
		$cosig = eval { decode_json($raw) };
	}
	unless (ref $cosig eq 'HASH') {
		return $c->render(json => { ok => 0, error => 'no cosignature' });
	}
	my $crest = &subs::crest_record_read();
	if ($crest_uuid && ($crest->{'uuid'} || '') ne $crest_uuid) {
		return $c->render(json => { ok => 0, error => 'this house holds another crest' });
	}
	return $c->render(json => &subs::crest_member_cosig_accept($rm, $crest, $cosig));
}

# GET /manager/app_draft
sub action_24861 {
	my $c = shift;
	my $app = $c->param('app') || '';
	$app =~ s/[^[:print:]]//g;
	my $field = ($c->param('field') || 'notes') =~ /^(notes|ago|duration)$/ ? $1 : 'notes';
	return $c->render(json => { ok => 0 }) unless length $app;
	my $row = &subs::db_select('notes', ['text', 'server_time', 'timestamp'], { uuid => &app_draft_uuid($app, $field) })->hash;
	$c->render(json => {
		ok => 1,
		text => ($row ? ($row->{'text'} || '') : ''),
		server_time => ($row ? ($row->{'server_time'} || '') : ''),
		timestamp => ($row ? ($row->{'timestamp'} || '') : ''),
	});
}

# POST /manager/app_draft
sub action_24875 {
	my $c = shift;
	my $app = $c->param('app') || '';
	$app =~ s/[^[:print:]]//g;
	$app = substr($app, 0, 200);
	my $field = ($c->param('field') || 'notes') =~ /^(notes|ago|duration)$/ ? $1 : 'notes';
	return $c->render(json => { ok => 0 }) unless length $app;
	my $text = $c->param('text');
	$text = '' unless defined $text;
	$text = substr($text, 0, 200000);
	my $uuid = &app_draft_uuid($app, $field);
	my $now = &subs::rightNow();
	my $row = &subs::db_select('notes', ['uuid', 'timestamp'], { uuid => $uuid })->hash;
	my $fresh = !($row && $row->{'uuid'});
	if ($text =~ /^\s*$/ || $text eq '<br>') {
		&subs::db_update('notes', { text => '', server_time => $now }, { uuid => $uuid }) if !$fresh;
		&Websocket::send('tab', { console => &Websocket::console_command('notesReload')}) if !$fresh;
		return $c->render(json => { ok => 1, cleared => 1 });
	}
	if (!$fresh) {
		&subs::db_update('notes', { text => $text, server_time => $now }, { uuid => $uuid });
	}
	else {
		&subs::db_insert('notes', {
			uuid => $uuid,
			app => $app,
			text => $text,
			timestamp => $now,
			server_time => $now,
			device => &subs::device_setter()
		});
		&Websocket::send('tab', { console => &Websocket::console_command('notesReload')});
	}
	$c->render(json => { ok => 1, uuid => $uuid, server_time => $now });
}

# A one-time sweep from the browsers: every manager page that still holds notes
# in its localStorage offers them up. The first browser to report an app wins and
# a draft that already exists is kept, so an old copy on a machine that was left
# off cannot overwrite newer words. The client clears its local copies once this
# answers, and the house becomes the authority.
# POST /manager/app_draft/backfill
sub action_24915 {
	my $c = shift;
	my $raw = $c->param('drafts');
	my $list = eval { decode_json($raw || '') } || [];
	$list = [] unless ref $list eq 'ARRAY';
	my ($added, $kept) = (0, 0);
	my $now = &subs::rightNow();
	my $seen = 0;
	foreach my $d ( @{$list} ) {
		last if ++$seen > 500;
		next unless ref $d eq 'HASH';
		my $app = $d->{'app'} || '';
		$app =~ s/[^[:print:]]//g;
		$app = substr($app, 0, 200);
		next unless length $app;
		my $text = $d->{'text'};
		$text = '' unless defined $text;
		$text = substr($text, 0, 200000);
		next if $text =~ /^\s*$/ || $text eq '<br>';
		my $uuid = &app_draft_uuid($app, 'notes');
		my $row = &subs::db_select('notes', ['uuid'], { uuid => $uuid })->hash;
		if ($row && $row->{'uuid'}) { $kept++; next; }
		&subs::db_insert('notes', {
			uuid => $uuid,
			app => $app,
			text => $text,
			timestamp => $now,
			server_time => $now,
			device => &subs::device_setter()
		});
		$added++;
	}
	&Websocket::send('tab', { console => &Websocket::console_command('notesReload')}) if $added;
	$c->render(json => { ok => 1, added => $added, kept => $kept });
}

# POST /manager/note_save
sub action_24950 {
	my $c = shift;
	# Write a note by hand, or save one being edited: a uuid that is already a note
	# updates in place, anything else is a new note. A save names the category and
	# the status it wants (the per-note editor sends both); a field the caller did
	# not send is left as it was, and a new note falls back to Uncategorized and
	# open. Every open Notes window is refreshed, so the list stays live.
	my $uuid = $c->param('uuid');
	my $text_param = $c->param('text');
	my $has_text = defined $text_param;
	my $text = $has_text ? $text_param : '';
	$text =~ s/\r\n/\n/g;
	$text =~ s/^\s+|\s+$//g;
	my $category_param = $c->param('category');
	# Validate against the list the database holds, not a worker's short memo: a
	# category added seconds ago must be accepted, and one just removed must not be
	# silently re-created. One settings read per save is what that costs.
	&subs::notes_categories_forget();
	my $category = defined $category_param ? &subs::notes_category_valid($category_param) : '';
	$category = &subs::notes_category_default() if defined $category_param && !length $category;
	my $status_param = $c->param('status');
	my $status = defined $status_param ? &subs::notes_status_valid($status_param) : '';
	$status = &subs::notes_status_default() if defined $status_param && !length $status;
	my $now = &subs::rightNow();
	my $exists = $uuid ? &subs::db_select('notes', ['uuid'], { uuid => $uuid })->hash : undef;
	my $created = 0;
	if ($exists && $exists->{'uuid'}) {
		my %set = ( server_time => $now );
		$set{'text'} = $text if $has_text;
		$set{'category'} = $category if defined $category_param;
		$set{'status'} = $status if defined $status_param;
		&subs::db_update('notes', \%set, { uuid => $uuid });
	}
	else {
		$uuid = &subs::random_string_creator(21);
		&subs::db_insert('notes', {
			uuid => $uuid,
			app => 'notes',
			text => $text,
			category => ( defined $category_param && length $category ? $category : &subs::notes_category_default() ),
			status => ( defined $status_param && length $status ? $status : &subs::notes_status_default() ),
			timestamp => $now,
			server_time => $now
		});
		$created = 1;
	}
	# A note saved in the Notes app can teach the Guide the same bounded summary
	# the journal does, when the person has ticked it. The words are sent, never
	# the editor's HTML; a model failure never loses the note.
	if ($has_text && $text =~ /\S/ && (&subs::setting_grabber({ app => 'handbook', setting => 'guide_learn_notes' }) || '') eq 'on') {
		my $plain = $text;
		$plain =~ s/<br\s*\/?>/\n/gi;
		$plain =~ s/<[^>]+>//g;
		$plain =~ s/&nbsp;/ /g;
		$plain =~ s/[ \t]+/ /g;
		$plain =~ s/^\s+|\s+$//g;
		eval { &handbook_journal_learn($c, $plain, $uuid, $now, 'note') } if length $plain;
	}
	&Websocket::send('tab', { console => &Websocket::console_command('notesReload')});
	$c->render(json => { uuid => $uuid, text => $text, category => $category, status => $status, created => $created });
}

# POST /manager/note_delete
sub action_24980 {
	my $c = shift;
	# The Notes app's X (two-click: arm, then delete). Notes live in their own
	# table now, so this is scoped to it. The row is tombstoned rather than
	# removed: a peer that still holds it must learn it is gone, and the read path
	# hides the marker everywhere.
	my $uuid = $c->param('uuid');
	my $tombstoned = &subs::notes_tombstone($uuid);
	&Websocket::send('tab', { console => &Websocket::console_command('notesReload')});
	$c->render(json => { uuid => $uuid, tombstoned => $tombstoned });
}

# POST /manager/notes_delete
sub action_92004 {
	my $c = shift;
	# The Notes app's bulk delete: the person ticked rows, pressed Delete selected
	# once to arm it and again to remove them. The uuids are the only thing acted
	# on, and each goes through the same tombstone as the single X, so the checks
	# and the `deleting` marker are identical. A uuid that is not a row in this
	# house's notes table is refused, never written.
	my $raw = $c->param('uuids') // '';
	my $list = ( length $raw && length($raw) <= 20000 ) ? eval { decode_json($raw) } : undef;
	$list = [] unless ref $list eq 'ARRAY';
	my ( $deleted, $refused ) = &subs::notes_tombstones( $list );
	&Websocket::send('tab', { console => &Websocket::console_command('notesReload')}) if @{$deleted};
	$c->render(json => { ok => 1, deleted => $deleted, refused => $refused });
}

# POST /manager/note_to_appt
sub action_24989 {
	my $c = shift;
	# A note dragged onto an appointment window. Dropped on one of the window's
	# appointment rows (an .appointment_detail, which carries its own uuid) the
	# note's text is appended to THAT appointment's notes; dropped anywhere else on
	# the window it becomes a new appointment for the app. Either way the notes are
	# encrypted exactly the way manager_reset encrypts a reset's notes.
	my $uuid = $c->param('uuid');
	my $app = &subs::unformat_name($c->param('app'));
	my $appt_uuid = $c->param('appt_uuid');
	my $note = &subs::db_select('notes', undef, { uuid => $uuid })->hash;
	return $c->render(json => { error => 'no such note' }) unless $note && defined $note->{'text'};
	my $text = $note->{'text'};
	my $suds = &subs::session_suds($c);
	my $now = &subs::rightNow();
	if ($appt_uuid) {
		my $appt = &subs::db_select('appointments', undef, { uuid => $appt_uuid })->hash;
		return $c->render(json => { error => 'no such appointment' }) unless $appt && $appt->{'uuid'};
		my $existing = $appt->{'notes'} ? &subs::note_decrypter($suds, $appt->{'notes'}, $appt->{'server_time'}) : '';
		$existing .= "\n" if $existing =~ /\S/;
		&subs::db_update('appointments', { notes => &subs::note_encrypter($suds, $existing . $text), server_time => $now }, { uuid => $appt->{'uuid'} });
		&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $app, $appt->{'uuid'})});
		return $c->render(json => { app => $app, uuid => $appt->{'uuid'}, created => 0 });
	}
	my $new_uuid = &subs::random_string_creator(21);
	&subs::db_insert('appointments', {
		app => $app,
		timestamp => $now,
		server_time => $now,
		type => 'note',
		pos => &subs::setting_grabber({ app => $app, setting => 'pos' }),
		notes => &subs::note_encrypter($suds, $text),
		uuid => $new_uuid,
		seen => 'yes'
	});
	&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $app, $new_uuid)});
	$c->render(json => { app => $app, uuid => $new_uuid, created => 1 });
}

# POST /manager/note_header
#
# One line for a note in the list. The Guide writes a heading from the note's
# words when a model is configured; otherwise (and whenever the answer is empty
# or fails) the server's own word cut is the line, so the list never depends on
# a model being up. The note is read here by uuid so the browser never has to
# hand its words back, and the answer is memoized by a digest of those words.
sub action_53027 {
	my $c = shift;
	my $uuid = $c->param('uuid') || '';
	my $row = $uuid ? &subs::db_select('notes', [ 'text', 'ost' ], { uuid => $uuid })->hash : undef;
	my $text = $row ? ( $row->{'text'} || '' ) : '';
	return $c->render(json => { ok => 0, header => '' }) unless length $text;
	my $fallback = &subs::notes_header_fallback($text);
	my $model = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' });
	unless ( defined $model && length $model ) {
		return $c->render(json => { ok => 1, header => $fallback, agent => 0 });
	}
	my $digest_text = $text;
	utf8::encode($digest_text);
	my $sig = md5_sum($digest_text) . '|' . $model;
	if ( defined $note_header_cache{$sig} ) {
		return $c->render(json => { ok => 1, header => $note_header_cache{$sig}, agent => 1, cached => 1 });
	}
	my $fallback_model = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant_fallback' });
	my $thinking = &subs::ai_role_thinking_effective('help_assistant');
	my $system = 'You write the one-line heading for a personal note. Reply with the heading only: at most 8 words and at most 60 characters, one line, no quotation marks, no markdown, no trailing full stop, no explanation. Keep the note\'s own meaning and words where you can; never invent details.';
	# A note can be long and the heading is the whole point, not the body: the
	# first 4000 characters carry enough of it, and bound what a note costs.
	my $user = substr($text, 0, 4000);
	&subs::render_in_subprocess($c, sub {
		# The daemon check lives here, with the model call, so a model that is
		# configured but away costs a fallback and never a held-open window.
		unless ( eval { &subs::evaluation_model_available($model) } ) {
			return { header => '', fallback => $fallback, err => 'no guide model available' };
		}
		my ($out, $err) = &subs::evaluation_model_call_with_fallback($model, $fallback_model, $system, $user, $thinking, 'help_assistant');
		return { header => &subs::notes_header_clean( defined $out ? $out : '' ), fallback => $fallback, err => $err };
	}, sub {
		my ($c, $r) = @_;
		$r ||= {};
		my $header = $r->{'header'} || '';
		my $agent = length $header ? 1 : 0;
		$header = $fallback unless length $header;
		# Only a real answer is memoized. A failure leaves the heading to be
		# asked for again on the next open rather than frozen for the process.
		$note_header_cache{$sig} = $header if $agent && length $header;
		$c->render(json => { ok => 1, header => $header, agent => $agent });
	});
}

# POST /manager/notes_categories
#
# Save the house's category list from the Notes category screen. The screen posts
# the rows it kept (with their codes) and the rows it added (without one); the
# store validates and writes them as one setting, then returns the resolved list
# so the chips, pickers and row labels all speak the new names. Deleting a
# category rewrites no note: a code that is no longer in the list reads as
# Uncategorized, so the notes stay and can be refiled at leisure.
sub action_53040 {
	my $c = shift;
	my $raw = $c->param('categories') // '';
	if ( length($raw) > 20000 ) {
		return $c->render(json => { ok => 0, error => &subs::ui('The category list could not be read.') });
	}
	my $list = eval { decode_json($raw) };
	my ( $ok, $err ) = &subs::notes_categories_store($list);
	unless ($ok) {
		return $c->render(json => { ok => 0, error => $err });
	}
	&Websocket::send('tab', { console => &Websocket::console_command('notesCategoriesReload')});
	$c->render(json => { ok => 1, categories => &subs::notes_category_list() });
}

# POST /manager/notifications/remove
sub action_25102 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $tag = $c->param('tag');
	my $title = $c->param('title');
	my $uuid = $c->param('uuid');
	my $app = $c->param('app');
	my $server_time = $c->param('server_time');
	my $scope = $c->param('scope');
	my ($db,$database,$sql) = &subs::database_grabber();
	my $deletions = [];
	if ($tag) {
		if ($device eq 'mobile') {
			&subs::device_call('notification.remove', { id => $tag });
		}
	}
	if ($scope eq 'all') {
		my $notifications = &notification_grabber({ delete => 'yes' });
		foreach my $n ( @{$notifications->{'list'}} ) {
			&subs::db_delete('notifications', { uuid => $n->{'uuid'} });
			push @{$deletions}, $n->{'uuid'};
			&deletion_registration({ table => 'notifications', uuid => $n->{'uuid'}, server_time => $n->{'server_time'} });
		}
	}
	else {
		&subs::db_delete('notifications', { timestamp => $timestamp, title => $title, uuid => $uuid });
		&deletion_registration({ table => 'notifications', uuid => $uuid, server_time => $server_time });
		push @{$deletions}, $uuid;
	}
	$c->render(json => $deletions );
}

# GET /manager/notifications/filter
sub action_25133 {
	my $c = shift;
	my $app = $c->param('app');
	&subs::setting_setter({ app => 'notifications', setting => 'filter', value => $app });
	my $returner = notification_grabber({});
	$c->render(json => $returner);
}

# GET /manager/notifications/search
sub action_25140 {
	my $c = shift;
	my $search = $c->param('search');
	&subs::setting_setter({ app => 'notifications', setting => 'search', value => $search });
	my $returner = &notification_grabber({});
	$c->render(json => $returner);
}

# GET /manager/notifications/scroll
sub action_25147 {
	my $c = shift;
	my $returner = &notification_grabber({ scroll => 'down', position => $c->param('position') });
	$c->render(json => $returner);
}

# GET /manager/notifications/status
#
# The newest notices as JSON, for the taskbar widget's bell and its panel. The
# widget polls this rather than the rendered list, so a minute's poll does not
# carry the whole app's markup.
sub action_25150 {
	my $c = shift;
	my $rows = eval {
		&subs::db_query('select title, message, app, timestamp, image, uuid from notifications order by cast(timestamp as integer) desc limit 50')->hashes;
	} || [];
	# The mark is the house's, so every machine's bell counts from the same
	# moment: a notice read on the phone is read on the laptop too.
	my $seen = eval { &subs::setting_grabber({ app => 'notifications', setting => 'seen', device => 'all' }) } || 0;
	# A notice a coding agent's question posted carries the question too, so the
	# panel can draw the pills under its row; a notice no run is asking about
	# carries nothing extra.
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $q = _notification_choice_question($row->{'uuid'});
		$row->{'question'} = $q if ref $q eq 'HASH';
	}
	$c->render(json => { ok => 1, total => scalar(@{$rows}), seen => $seen + 0, notifications => $rows });
}

# POST /manager/notifications/seen
#
# Opening the list (or the bell's panel) marks the house's notices read. The
# mark is one value on the 'all' device row - like the language and the
# warranty - so every machine reads and syncs the same moment instead of each
# browser keeping its own. A caller may offer its own moment; the mark never
# moves backwards, and it always covers the newest notice already on screen, so
# a browser whose clock trails the machine that announced a notice cannot make
# it unread again.
#
# The mark is one for the House, so a bell opened here must clear on the other
# machines now rather than at their next settings pull. Relay the resolved
# moment - never the caller's raw one - so every peer stores the same value;
# remote_relay_request floods once and relay_id drops the copies that arrive by
# another route. A relayed request, and this machine, then tell their own open
# widgets, so the count clears without waiting for the sixty-second poll.
sub action_25151 {
	my $c = shift;
	my $seen = $c->param('seen');
	$seen = 0 unless defined $seen && $seen =~ /^\d{1,19}$/;
	my $stored = eval { &subs::setting_grabber({ app => 'notifications', setting => 'seen', device => 'all' }) } || 0;
	$seen = $stored + 0 if ($stored + 0) > $seen;
	my $newest = eval {
		&subs::db_query('select timestamp from notifications order by cast(timestamp as integer) desc limit 1')->hashes->[0]->{'timestamp'};
	} || 0;
	$seen = $newest + 0 if ($newest + 0) > $seen;
	$seen = &subs::rightNow() unless $seen;
	&subs::setting_setter({ app => 'notifications', setting => 'seen', device => 'all', value => $seen });
	if (($stored + 0) < ($seen + 0)) {
		$c->req->body_params->param(seen => $seen);
		&subs::subprocessor(sub {
			Mojo::IOLoop->reset;
			&remote_relay_request($c, { dissemination => 'yes', server_time => &subs::rightNow() });
		}, { name => 'notification seen relay' });
	}
	&Websocket::send('server', { type => 'notification_seen', seen => $seen + 0 });
	$c->render(json => { ok => 1, seen => $seen + 0 });
}

# The rail's one unprompted pill: when the house gate is open and the Health
# initiative has a hint for today, a "Rest?" pill leads this response's rail.
# It is never written into the shared __president/clothesline cache - that is
# house-wide - so it exists only in the reply being built from $line.
sub _clothesline_health_line {
	my ($c, $line) = @_;
	$line = [] unless ref $line eq 'ARRAY';
	my $locked = eval { &padlock_global_locked($c) };
	return $line if !defined $locked || $locked;
	my $hint = eval { &subs::health_initiative_hint({ allow => 1, now => &subs::rightNow() }) } || {};
	return $line unless ref $hint eq 'HASH' && $hint->{'ok'};
	my $health_settings = eval { &subs::settings_grabber({ app => 'health' }) } || {};
	return [ {
		app            => 'health',
		name           => 'health',
		formatted_name => &subs::ui('Rest?'),
		title          => $hint->{'text'},
		head           => 1,
		health_hint    => 1,
		colour         => $health_settings->{'colour'},
		dark_colour    => $health_settings->{'dark_colour'},
	}, @{$line} ];
}

# GET /manager/appointment_viewer
sub action_25183 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $readable = $c->param('readable');
	my $timeshift = $c->param('timeshift');
	my $scope = $c->param('scope');
	my $sorts = $c->param('sorts');
	my $time_machine = $c->param('time_machine');
	my $filter = $c->param('filter');
	my $account = $c->param('account');
	my $project = $c->param('project');
	my $appt_view_toggle = $c->param('appt_view_toggle');
	my $layout = $c->param('layout');
	my $stats = eval { return decode_json $c->param('stats') } || {};
	my $timeshift_max;
	my $chosen_appts;
	if ($c->param('appts')) {
		$chosen_appts = decode_json $c->param('appts');
	}
	else { $chosen_appts = \@appointments; }
	# the anchor the words are read against, kept before the machine resolves them
	my $anchor = (defined $timestamp && $timestamp =~ /\S/) ? $timestamp : &subs::rightNow();
	if ($time_machine) {
		$timestamp = &time_machine_resolve($time_machine,$timestamp);
	}
	# The centre the time machine alone stands for. The timeline writes a slide back
	# into #time_machine as a relative string, and that string must anchor here -
	# anchoring it on the final centre would fold the separate timeshift into it,
	# and the server would apply the timeshift a second time on every poll, so the
	# view marched further back with every slide.
	my $time_machine_timestamp = $timestamp;
	# Resolve the same words an hour later: a relative time machine (now, "-3h",
	# "in 20 minutes") moves with the anchor, while a named moment stays put. The
	# clock reads this to know whether its face should keep ticking between polls.
	my $time_machine_stationary = 0;
	if ($time_machine) {
		my $later = &time_machine_resolve($time_machine, $anchor + 3600000);
		$time_machine_stationary = 1 if abs($later - $time_machine_timestamp) < 1000;
	}
	if ($timeshift && $timeshift =~ /[0-9]/) {
		$timestamp = &subs::ago_calc($timeshift,$timestamp);
	#	$timestamp = $timestamp - ($timeshift);
	}
	my $period = eval { &subs::time_span($scope, $timestamp) };
	# All-day rows are grown over the window about to be drawn. Birthdays and
	# holidays are the house's own calendars; the rows are the cache the view
	# reads, and an edit or a deletion of one is left alone.
	eval {
		&subs::day_rows_ensure(
			from => $period,
			to   => (defined $period ? $timestamp + ($timestamp - $period) : undef),
		);
	} if defined $period;

	my $appts = &log_reader({
		appts => $chosen_appts,
		project => $project,
		account => $account,
		scope => $scope,
		sorts => $sorts,
		'timestamp' => $timestamp,
		filter => $filter,
		appt_view_toggle => $appt_view_toggle,
		view => 'appointment_viewer',
		stats => $stats
	});
	# log_reader returns a bare 0 when it has no view to build (no timestamp,
	# or a scope it cannot resolve). The caller reads __specs below, so name
	# the empty answer here instead of dying on a string.
	unless (ref $appts eq 'HASH') {
		$c->render(json => { appts => {}, timestamp => $timestamp, clothesline => [] });
		return;
	}
	$appts->{'__specs'}->{'layout'} = $layout;
	$appts->{'__specs'}->{'time_machine_timestamp'} = $time_machine_timestamp;
	$appts->{'__specs'}->{'time_machine_stationary'} = $time_machine_stationary;
	# The Display pick belongs in every answer, including the nothing-new
	# short-circuit below: that poll runs once a second and the client copies its
	# __specs over the last full one, so a picture left out here was wiped a
	# second after it appeared. Shuffle is no exception: its pick is stable for
	# the whole wallpaper_timeout window (a clock bucket, not a fresh draw per
	# poll), so attaching it here paints the same picture on every short-circuit
	# and the painter's same-picture check leaves the pixels alone - leaving it
	# out instead blanked the backdrop on the first short-circuit after a full pass.
	my $wallpaper_setting = &subs::misc_setting('wallpaper');
	my $theme_wallpaper = '';
	eval {
		my $bundle = &subs::active_theme_bundle();
		$theme_wallpaper = ref $bundle eq 'HASH' ? ($bundle->{'wallpaper'} // '') : '';
	};
	my $attach_wallpaper = ( (defined $wallpaper_setting && length $wallpaper_setting) || length $theme_wallpaper ) ? 1 : 0;
	if ($attach_wallpaper) {
		$appts->{'__specs'}->{'wallpaper'} = eval { &subs::wallpaper_pick() };
	}
	if (($appts->{'updateable'} || '') eq 'no') {
		$c->render(json => { updateable => 'no', '__specs' => $appts->{'__specs'} });
		$c->rendered;
		return;
	}
	my @results;
	my @log_watch;
	foreach my $a (@{$chosen_appts}) {
		next if &subs::app_private_now($a) || &subs::app_hidden_now($a);



		foreach my $type (qw/list/) {
			last unless $appts->{$a}->{$type};
			if (@{$appts->{$a}->{$type}} && scalar @{$appts->{$a}->{$type}} > 0) {
				my $window_end = $timestamp + ($timestamp - $period);
				if (my @present = grep {
					if ((($_->{'type'} // '') eq 'day')) {
						my $s = ($_->{'timestamp'} // 0) + 0;
						my $e = (defined $_->{'stop_timestamp'} && $_->{'stop_timestamp'} =~ /^\d+$/)
							? $_->{'stop_timestamp'} + 0
							: (&subs::day_span($s))[1];
						$s < $window_end && $e > $period;
					}
					else {
						my $s = ($_->{'timestamp'} // 0) + 0;
						my $e = (defined $_->{'stop_timestamp'} && $_->{'stop_timestamp'} =~ /^\d+$/)
							? $_->{'stop_timestamp'} + 0 : undef;
						# A stopped span is present whenever it overlaps the window,
						# even one that began before it and stopped after it; a row
						# with no stop keeps the start-inside-window test.
						defined $e ? ($s < $window_end && $e > $period)
						           : ($s > $period && $s < $window_end);
					}
				} @{$appts->{$a}->{$type}}) {
					$appts->{$a}->{$scope . '_occurrences'} = scalar @present;

					foreach my $p (@present) {

						$p->{'formatted_name'} = &subs::format_name($p->{'app'});
						my $is_day = (($p->{'type'} // '') eq 'day') ? 1 : 0;
						if ($is_day) {
							$p->{'all_day'} = 1;
							$p->{'formatted_item'} = &subs::day_label($p);
							# A day written without its span (a hand-made row) still
							# reads as midnight to the next midnight.
							if (!defined $p->{'stop_timestamp'} || $p->{'stop_timestamp'} !~ /^\d+$/) {
								my (undef, $day_end) = &subs::day_span(($p->{'timestamp'} // 0) + 0);
								$p->{'stop_timestamp'} = $day_end;
							}
							if (!defined $p->{'duration'} || $p->{'duration'} eq '') {
								$p->{'duration'} = ($p->{'timestamp'} // 0) - $p->{'stop_timestamp'};
							}
						}

						my $point = $p->{'timestamp'} - $period;
						my $total = $timestamp - $period;
						my $percent = $point / $total;
						$appts->{$a}->{$scope . '_percent'} = $percent;
						if ($p->{'duration'}) {
							my $point = $p->{'timestamp'} - $p->{'duration'} - $period;
							my $total = $timestamp - $period;
							my $percent = $point / $total;
							$p->{$scope . '_start_percent'} = $percent;
						}


						$p->{$scope . '_percent'} = $percent;
						$p->{$scope . '_occurrences'} = $appts->{$a}->{$scope . '_occurrences'};
						$p->{'start_notes'} = undef;
						$p->{'end_notes'} = undef;

						# A day is not activity: it has no length, quantity or since,
						# so the budget and pace block is for timed rows only.
						unless ($is_day) {
							if ($p->{'type'} eq 'transaction') {
								if ($p->{'amount'} && !$p->{'tax'} && $p->{'total'} > $p->{'amount'}) {
									$appts->{$a}->{$scope . '_tax' } += sprintf("%.2f",($p->{'amount'} * 1.13) - $p->{'amount'});
								}
								$appts->{$a}->{$scope . '_tax' } += sprintf("%.2f", ($p->{'tax'})) if $p->{'tax'};
								$appts->{$a}->{$scope . '_total' } += unformat_number($p->{'total'} || $p->{'amount'}) if $p->{'total'} || $p->{'amount'};
								$appts->{$a}->{$scope . '_amount' } += unformat_number($p->{'amount'}) if $p->{'amount'};
							}
							$appts->{$a}->{$scope . '_quantity' } += $p->{'quantity'} if $p->{'_occurrences'};
							$appts->{$a}->{'since'} = ($timestamp - $p->{'timestamp'}) / 1000;
							if ($p->{'type'} =~ 'start|pause|record' ) {
								$appts->{$a}->{'setting'}->{'status'} = $p->{'type'};
								$appts->{$a}->{$scope . '_duration'} += $timestamp - $p->{'timestamp'};
								$appts->{$a}->{'formatted_since'} = &subs::duration_sayer(($timestamp - $p->{'timestamp'}) / 1000);

							}
							else {
								$appts->{$a}->{$scope . '_duration'} += abs $p->{'duration'} || $appts->{$a}->{'setting'}->{$scope . '_duration'} if (abs $p->{'duration'} || $appts->{$a}->{'setting'}->{$scope . '_duration'});
								$appts->{$a}->{'formatted_since'} = &subs::duration_sayer(($timestamp - $appts->{$a}->{'last_reset'}) / 1000) if $appts->{$a}->{'last_reset'};
							}
							$appts->{$a}->{'formatted_since'} = 'in ' . $appts->{$a}->{'formatted_since'} if ($timestamp - $p->{'timestamp'}) < 0;

							$appts->{$a}->{$scope . '_timestamp'} = $p->{'timestamp'};

							if ($sorts eq 'log') {
								push @{$appts->{'__logwatch'}}, $p;
							}
							foreach my $ts ( &subs::time_span_list() ) {
								if ($type eq 'list') {
									$appts->{'__stash'}->{$ts . '_total_' . $sorts} += (unformat_number($p->{'total'} || $p->{'amount'})) if $p->{'total'} || $p->{'amount'};
								}
								else {
									$appts->{'__stash'}->{$ts . '_total_' . $sorts} += -(unformat_number($p->{'total'} || $p->{'amount'})) if $p->{'total'} || $p->{'amount'};
								}

							}
							$appts->{$a}->{$scope . '_duration_percent'} =  ($appts->{$a}->{$scope . '_duration'} / abs &subs::time_span($scope, 0)) * 100 if $appts->{$a}->{$scope . '_duration'};
							$appts->{$a}->{$scope . '_duration_percent'} = sprintf("%.2f",$appts->{$a}->{$scope . '_duration_percent'}) . "%" if ($appts->{$a}->{$scope . '_duration_percent'} );
						}
					}
				}

			}
			$appts->{$a}->{$scope . '_formatted_duration'} = &subs::duration_sayer($appts->{$a}->{$scope . '_duration'} / 1000) if $appts->{$a}->{$scope . '_duration'};
		}
	};
	# Ghost appointments: the events an app's records say will probably happen, that
	# are not scheduled - drawn faded ahead of now. Gated on the delorean toggle,
	# and only within the view the clock is showing.
	if ((&subs::setting_grabber({ app => 'keyboard', setting => 'ghost_appointments' }) || '') eq 'checked') {
		my $ghost_now = &subs::rightNow();
		my $ghost_end = (defined $period && $period) ? ($timestamp + ($timestamp - $period)) : $timestamp;
		foreach my $a (@{$chosen_appts}) {
			next if &subs::app_private_now($a) || &subs::app_hidden_now($a);
			my $g = &subs::ghost_rows_for($a, $ghost_now, $ghost_end);
			$appts->{$a}->{'ghosts'} = $g if scalar @{$g};
		}
	}
	$appts->{'__specs'}->{'pseudonyms'} = &pseudonym_maker('viewer','');
	my $clothesline = eval { return decode_json &subs::clothesline_house_setting('__president', 'clothesline') } || [];
	# The Health pill leads this response only; the shared cache above is untouched.
	$clothesline = _clothesline_health_line($c, $clothesline);
	# The Display pick is authoritative and must not depend on the legacy
	# background_images toggle: an explicit pick, or the active theme's own
	# wallpaper, is attached on every poll, so the next viewer pass paints the
	# same picture the Display app (or a theme switch) just chose. With neither,
	# the legacy draw and the desk's own paint are left alone. The pick was
	# already attached above, before the short-circuit; this only backstops it.
	if ($attach_wallpaper && !defined $appts->{'__specs'}->{'wallpaper'}) {
		$appts->{'__specs'}->{'wallpaper'} = eval { &subs::wallpaper_pick() };
	}
	if (($c->param('background_images') || '') eq 'on') {
		$appts->{'__specs'}->{'backgrounds'} = eval { return decode_json &subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }) } || [];
		$appts->{'__specs'}->{'background'} = $appts->{'__specs'}->{'backgrounds'}->[rand(scalar @{$appts->{'__specs'}->{'backgrounds'}})];
	}
	$c->render(
		json => {
			appts => $appts,
			timestamp => $timestamp,
			clothesline => $clothesline
		}
	);
}

# The desk's own rail. With the desk as the background there is no timeline or
# leaderboard to build, so desk.js asks this instead of appointment_viewer once a
# minute: the stored clothesline, and the picture when the background is on.
# GET /manager/clothesline_rail
sub action_25345 {
	my $c = shift;
	my $clothesline = eval { return decode_json &subs::clothesline_house_setting('__president', 'clothesline') } || [];
	# The Health pill leads this response only; the shared cache above is untouched.
	$clothesline = _clothesline_health_line($c, $clothesline);
	my $now_ms = &subs::rightNow();
	my %payload = ( clothesline => $clothesline, timestamp => $now_ms );

	# The day's window flow, painted server-side from window_events so the rail
	# carries when the person opened and closed windows. The partial bounds its
	# read to today and guards it; this eval guards the render too, so a missing
	# table or one bad row can never break the rail.
	my $flow = eval { $c->render_to_string(template => 'apps/clothesline/flow') };
	$payload{'flow'} = $flow if defined $flow && length $flow;

	# The same day's flow as numbers the canvas can paint: [ from_ms, to_ms,
	# open_flag, app ] per span, today only, an open span running to now. The
	# partial is not ours to pass data through, so this is its own bounded read;
	# the same guard means no day bounds, a missing table or one bad row leaves
	# the rail exactly as it was.
	my $flow_spans = [];
	my ($flow_day_from, $flow_day_to);
	eval {
		require Time::Local;
		my $restore_zone = &subs::clock_zone_adopt(&subs::clock_zone_house());
		eval {
			my @house_now = localtime(int($now_ms / 1000));
			$flow_day_from = Time::Local::timelocal(0, 0, 0, $house_now[3], $house_now[4], $house_now[5]) * 1000;
			# The next local midnight, not timelocal(day + 1): that rejects the
			# 31st of a 30-day month and the 32nd of any month, which left the
			# rail with no day bounds on the last day. Noon 36 hours on lands on
			# the next calendar day even across a daylight-saving change.
			my @flow_next_noon = localtime(int($flow_day_from / 1000) + 36 * 3600);
			$flow_day_to = Time::Local::timelocal(0, 0, 0, $flow_next_noon[3], $flow_next_noon[4], $flow_next_noon[5]) * 1000 - 1;
		};
		# put the worker's own zone back even when the bounds above throw
		$restore_zone->() if $restore_zone;
		die "no day bounds\n" unless defined $flow_day_from && defined $flow_day_to;
		my $flow_read = &subs::window_events_spans(from => $flow_day_from, to => $flow_day_to, limit => 5000);
		my $flow_day = (ref $flow_read eq 'HASH' && ref $flow_read->{'spans'} eq 'ARRAY') ? $flow_read->{'spans'} : [];
		my @compact;
		foreach my $flow_span ( @{$flow_day} ) {
			next unless ref $flow_span eq 'HASH';
			my $flow_app = defined $flow_span->{'app'} ? $flow_span->{'app'} : '';
			next unless length $flow_app;
			my $flow_opened = $flow_span->{'opened'};
			my $flow_closed = $flow_span->{'closed'};
			my $flow_begin = defined $flow_opened ? $flow_opened + 0 : (defined $flow_closed ? $flow_closed + 0 : undef);
			next unless defined $flow_begin;
			my $flow_end = defined $flow_closed ? $flow_closed + 0 : $now_ms;
			# keep the band inside today, as the strip does
			$flow_begin = $flow_day_from if $flow_begin < $flow_day_from;
			$flow_end = $flow_day_to if $flow_end > $flow_day_to;
			$flow_end = $flow_begin if $flow_end < $flow_begin;
			push @compact, [ $flow_begin, $flow_end, (defined $flow_closed ? 0 : 1), $flow_app ];
		}
		# Bound the reply: a few painted pixels cannot resolve more than a few
		# hundred spans and every rail poll would carry them. Past 300 we thin
		# evenly across the day rather than truncate, so evening stays covered.
		my $flow_cap = 300;
		if (scalar @compact > $flow_cap) {
			my $flow_step = scalar(@compact) / $flow_cap;
			@compact = map { $compact[ int($_ * $flow_step) ] } 0 .. $flow_cap - 1;
		}
		$flow_spans = \@compact;
	};
	$payload{'flow_spans'} = $flow_spans;
	$payload{'flow_day'} = [ $flow_day_from, $flow_day_to ] if defined $flow_day_from && defined $flow_day_to;

	# The Display pick, or the active theme's own wallpaper, is authoritative and
	# is attached on every rail poll; the legacy random draw below stays behind its
	# own toggle. With neither, the desk's own paint is left alone.
	my $wallpaper_setting = &subs::misc_setting('wallpaper');
	my $theme_wallpaper = '';
	eval {
		my $bundle = &subs::active_theme_bundle();
		$theme_wallpaper = ref $bundle eq 'HASH' ? ($bundle->{'wallpaper'} // '') : '';
	};
	if ((defined $wallpaper_setting && length $wallpaper_setting) || length $theme_wallpaper) {
		$payload{'wallpaper'} = eval { &subs::wallpaper_pick() };
	}
	if (($c->param('background_images') || '') eq 'on') {
		my $backgrounds = eval { return decode_json &subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }) } || [];
		$payload{'backgrounds'} = $backgrounds;
		$payload{'background'} = $backgrounds->[ int(rand(scalar @{$backgrounds})) ] if scalar @{$backgrounds};
	}
	$c->render(json => \%payload);
}

# GET /manager/tasks
sub action_25356 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $app = $c->param('app');
	my $settings_uuid = $c->param('settings_uuid');
	if (defined $settings_uuid && length $settings_uuid) {
		my $html = &subs::task_settings_html($app, $settings_uuid);
		$c->render(json => { ok => ($html ? 1 : 0), html => ($html // '') });
		return;
	}
	my $tasks = &subs::task_grabber($app);
	$c->render(json => $tasks);
}

# POST /manager/tasks
sub action_25364 {
	my $c = shift;
	my $server_time = $c->param('server_time') || &subs::rightNow();
	# A tab left open since a bad backfill posts the clock it was served, so the
	# app's `tasks` row was written at the incident/bulk stamp and every pull
	# then re-read that whole hour. A live write cannot precede the task's own
	# timestamp; take a stale millisecond stamp as now, and relay that.
	my $task_ts = $c->param('timestamp');
	if (($server_time // '') =~ /^\s*\d{12,}\s*$/ && ($task_ts // '') =~ /^\s*\d{12,}\s*$/
		&& $server_time + 0 < $task_ts + 0 - 60000) {
		$server_time = &subs::rightNow();
	}
	$c->param('server_time' => $server_time);
	&subs::subprocessor(sub {
    Mojo::IOLoop->reset;
		&remote_relay_request($c, { dissemination => 'yes', server_time => $server_time });
	}, { name => 'task remote relay' });
	my $papp = &subs::unformat_name($c->param('papp'));
	my $app = &subs::unformat_name($c->param('app'));
	# A checkbox change reads the whole tasks row, edits it and writes it back,
	# and the prefork workers can run two at once: one would read before the
	# other wrote and drop the other's check. A per-app lock serializes them on
	# this machine; the shared server_time does the same across machines.
	my $task_lock = &subs::home('~/.president/.task_lock_' . &subs::shorthand_name($app || 'app', 20));
	my $task_lock_fh;
	open($task_lock_fh, '>>', $task_lock);
	flock($task_lock_fh, LOCK_EX) if $task_lock_fh;

	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $name = $c->param('name');
	my $value = $c->param('value');
	my $colour = $c->param('colour');
	my $tasks = &subs::task_writer($c,{
		papp => $papp,
		app => $app,
		timestamp => $timestamp,
		uuid => $uuid,
		name => $name,
		value => $value,
		colour => $colour,
		project => $c->param('project'),
		account => $c->param('account'),
		movement => $c->param('movement'),
		server_time => $server_time
	});

	my $tasks_json = encode_json $tasks;
	# the row wears the same server_time every machine recorded the change under,
	# so a later database merge compares like with like and cannot let one
	# machine's older copy win a tie the clocks decided
	&subs::setting_setter({ app => $app, setting => 'tasks', value => $tasks_json, server_time => $server_time, browser_tab_id => $c->param('browser_tab_id') });
	flock($task_lock_fh, LOCK_UN) if $task_lock_fh;
	close($task_lock_fh) if $task_lock_fh;
	# task_checker already rendered this list when the write was recorded; reuse
	# that render instead of building the same checklist twice. task_writer empties
	# the stash at the start of every write, so only this request's render can be
	# here, and only the written app is keyed - a nested panel still renders its
	# own parent.
	my $rendered = defined $papp ? delete $subs::task_render_last{$papp} : undef;
	$c->render(json => (ref $rendered eq 'HASH' ? $rendered : &subs::task_grabber($papp)));

}

# POST /manager/tasks/delete
sub action_25413 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $app = $c->param('app');
	my $papp = $c->param('papp');
	# Only a render this request records may answer it; the stash is not carried
	# over from an earlier request in this worker.
	%subs::task_render_last = ();
	my $tasks_json = &subs::setting_grabber({ app => $app, setting => 'tasks' }) || '[]';
	my $tasks =  decode_json $tasks_json;
	@{$tasks} = grep { $_->{'uuid'} ne $uuid } @{$tasks};
	$tasks_json = encode_json $tasks;
	&subs::setting_setter({ app => $app, setting => 'tasks', value => $tasks_json, browser_tab_id => $c->param('browser_tab_id') });
	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		eval { &subs::remote_relay_request($c, { dissemination => 'yes' }); };
	}, { name => 'task delete relay' });
	my $rendered = defined $papp ? delete $subs::task_render_last{$papp} : undef;
	$c->render(json => (ref $rendered eq 'HASH' ? $rendered : &subs::task_grabber($papp)));
}

# GET /manager/appointment_measures
sub action_25425 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app'));
	my $timestamp = $c->param('timestamp');

	my $appts = &log_reader({ app => $app, view => 'centre_view' });
	$appts->{$app}->{'settings'}->{'ia'} = eval { return decode_json $appts->{$app}->{'setting'}->{'ia'} } || {};




	$appts->{$app}->{'setting'}->{'app_measures'} = eval { return decode_json $appts->{$app}->{'setting'}->{'app_measures'} } || {};
	$c->render(
		template => 'apps/app_measures',
		settings => $appts->{$app}->{'setting'},
		a => $app,
		appts => $appts
	);
}


# GET /manager/notes/list
#
# The spoken and JSON read of one note category: the rows the Notes app lists,
# filtered to the category the caller names, with the newest first. It is the
# same rows and the same labels the window draws, so "what notes are in errands"
# answers from what the person would see.
sub action_58310 {
	my $c = shift;
	$c->render(json => &subs::life_notes_category($c->param('category')));
}

# GET /manager/notes/categories
#
# The house's note categories, in chip order, with their resolved labels. This is
# the Notes window's own list handed to voice and to any caller that needs it.
sub action_58311 {
	my $c = shift;
	$c->render(json => &subs::life_note_categories());
}

# GET /manager/camera/ocr
# Read the text in one picture on the phone. The bridge method is fixed here so
# the executor only has to reach the path. The picture path is the phone's own
# file: it travels to the bridge and is never logged, and the answer carries the
# text rather than the path back out.
sub action_99836 {
	my $c = shift;
	my $path = $c->param('path') // '';
	$path =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => 'path_required' })
		unless length $path;
	return $c->render(json => { ok => 0, error => 'path_too_long' })
		if length($path) > 500 || $path =~ /[\r\n]/;
	my $result = eval { &subs::device_call('image.ocr', { path => $path }, 20) };
	unless (ref $result eq 'HASH') {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => { ok => 1, result => $result });
}

# POST /manager/notifications/open
#
# A native notification card (on the Sway session bar) asks the open pages to
# open the app the notice names: the same press the in-page notice card makes
# (jawnosNotificationOpener). The page owns the window, so the route only
# broadcasts the console command, like start_menu/toggle; a page that is locked
# or not open ignores it.
sub action_25153 {
	my $c = shift;
	my $app = $c->param('app') // '';
	$app =~ s/^\s+|\s+$//g;
	$app = substr($app, 0, 80);
	$app =~ s/[^A-Za-z0-9_.:-]//g;
	my $timestamp = $c->param('timestamp') // '';
	$timestamp = $timestamp =~ /^\d{1,20}$/ ? $timestamp : '';
	&Websocket::send('server', {
		console => &Websocket::console_command('notificationOpen', $app, $timestamp),
	});
	$c->render(json => { ok => 1, app => $app, timestamp => $timestamp });
}

# POST /manager/notifications/progress
# Start a live update in the phone's notification shade. The bridge method is
# fixed here so the executor only has to reach the path. The id is a plain key
# the later updates address, the words are clamped, and nothing is logged.
sub action_99841 {
	my $c = shift;
	my $id = $c->param('id') // '';
	$id =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => 'id_required' })
		unless length $id;
	return $c->render(json => { ok => 0, error => 'id_invalid' })
		unless length($id) <= 64 && $id =~ /^[A-Za-z0-9_.:-]+$/;
	my %args = (id => $id);
	foreach my $key (qw(title text)) {
		my $v = $c->param($key) // '';
		$v =~ s/[\r\n\t]+/ /g;
		$v =~ s/^\s+|\s+$//g;
		$args{$key} = substr($v, 0, 200) if length $v;
	}
	# Progress is a share of a bounded total: an out-of-range total is the
	# default, and a progress past it clamps to it rather than wrapping.
	my $max = $c->param('max') // '';
	$max = ($max =~ /^\d{1,3}$/ && $max >= 1 && $max <= 100) ? int($max) : 100;
	my $progress = $c->param('progress') // '';
	$progress = 0 unless $progress =~ /^\d{1,3}$/;
	$progress = int($progress);
	$progress = $max if $progress > $max;
	$args{'max'} = $max;
	$args{'progress'} = $progress;
	my $result = eval { &subs::device_call('notification.progress_start', \%args, 8) };
	unless (ref $result eq 'HASH') {
		return $c->render(json => { ok => 0, error => 'bridge_unavailable' });
	}
	$c->render(json => { ok => 1, started => 1, result => $result });
}

# The question a notification uuid is asking, joined into the status route: the
# run, its options and whether the person has answered (so a reload cannot offer
# the same pills again). Nothing is returned for a uuid no run is asking under.
sub _notification_choice_question {
	my ($uuid) = @_;
	return undef unless defined $uuid && $uuid =~ /^[A-Za-z0-9_-]+$/;
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_choice_' . $uuid }) };
	return undef unless defined $raw && length $raw;
	my $rec = eval { decode_json($raw) };
	return undef unless ref $rec eq 'HASH' && defined $rec->{'run'} && $rec->{'run'} =~ /^[0-9]+$/;
	my $run = $rec->{'run'} + 0;
	my $state = eval { &subs::coding_run_state_load($run) };
	return undef unless ref $state eq 'HASH';
	my $pq = $state->{'pending_question'};
	return undef unless ref $pq eq 'HASH' && ref $pq->{'options'} eq 'ARRAY';
	# Answered once the run has moved on, or once a verdict is sitting in the slot.
	my $answered = ($rec->{'answered'} ? 1 : 0)
		|| ((($state->{'state'} // '') eq 'awaiting_approval') ? 0 : 1);
	my $verdict = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_verdict_' . $run }) } || '';
	$answered = 1 if defined $verdict && length $verdict;
	return {
		run          => $run,
		conversation => $rec->{'conversation'} // '',
		options      => [ map { { key => $_->{'key'}, label => $_->{'label'} } } grep { ref $_ eq 'HASH' } @{$pq->{'options'}} ],
		answered     => $answered ? 1 : 0,
	};
}

# POST (or GET) /manager/notifications/choice
#
# The person answers a coding agent's multiple-choice question: from a pill
# under the notice in the taskbar panel, or from one of the phone notification's
# own buttons (which opens this path in the app's web view). The notification
# uuid names the run that asked, so a forged uuid cannot answer another thread;
# the choice must be one the run is still offering; and only the first answer
# is taken, so a reloaded panel or a second press cannot overwrite it. The
# notice is cleared and the open panels are told, so the row goes away at once.
sub action_99848 { return _notification_choice_answer(shift); }
sub action_99849 { return _notification_choice_answer(shift); }

sub _notification_choice_answer {
	my $c = shift;
	my $uuid   = $c->param('uuid')   // '';
	my $choice = $c->param('choice') // '';
	my $run    = $c->param('run')    // '';
	$uuid =~ s/^\s+|\s+$//g;
	$choice =~ s/[^A-Za-z0-9_-]//g;
	$choice = substr($choice, 0, 40);
	my $wants_json = $c->param('json') ? 1 : 0;
	my $accept = $c->req->headers->accept // '';
	$wants_json = 1 if !$c->param('json') && $accept =~ /json/i;
	$wants_json = 1 if $c->req->method eq 'POST';
	my $answer = sub {
		my ($out) = @_;
		if ($wants_json) {
			return $c->render(json => $out);
		}
		my $status = $out->{'ok'} ? '200 OK' : '409 Conflict';
		my $words = $out->{'ok'} ? 'Answered - you can close this.' : 'That answer was not taken.';
		$c->render(text => '<!doctype html><meta charset="utf-8"><title>' . $words
			. '</title><p>' . $words . '</p>', status => $status);
		return;
	};
	return $answer->({ ok => 0, error => 'uuid_required' }) unless $uuid =~ /^notevent-[0-9a-f]{32}$/;
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_choice_' . $uuid }) };
	return $answer->({ ok => 0, error => 'not waiting for that answer' }) unless defined $raw && length $raw;
	my $rec = eval { decode_json($raw) };
	return $answer->({ ok => 0, error => 'not waiting for that answer' })
		unless ref $rec eq 'HASH' && defined $rec->{'run'} && $rec->{'run'} =~ /^[0-9]+$/;
	my $id = $rec->{'run'} + 0;
	return $answer->({ ok => 0, error => 'not waiting for that answer' })
		if length $run && $run !~ /^[0-9]+$/;
	return $answer->({ ok => 0, error => 'not waiting for that answer' })
		if length $run && ($run + 0) != $id;
	if ($rec->{'answered'}) {
		return $answer->({ ok => 0, error => 'already answered', run => $id, choice => $rec->{'answered'} });
	}
	my $state = &subs::coding_run_state_load($id);
	my $pq = (ref $state eq 'HASH') ? $state->{'pending_question'} : undef;
	return $answer->({ ok => 0, error => 'not waiting for that answer' })
		unless ref $state eq 'HASH' && ($state->{'state'} // '') eq 'awaiting_approval'
			&& ref $pq eq 'HASH' && ref $pq->{'options'} eq 'ARRAY';
	my $ok_choice = grep { ref $_ eq 'HASH' && defined $_->{'key'} && $_->{'key'} eq $choice } @{$pq->{'options'}};
	return $answer->({ ok => 0, error => 'not waiting for that answer' }) unless $ok_choice && length $choice;
	# Claim the slot: the first answer wins, and a slot already holding one
	# means somebody answered before this press landed.
	my $slot = 'coding_verdict_' . $id;
	my $had = eval { &subs::setting_grabber({ app => '__president', setting => $slot }) };
	$had = defined $had ? "$had" : '';
	if (length $had) {
		return $answer->({ ok => 0, error => 'already answered', run => $id, choice => $rec->{'answered'} // '' });
	}
	&subs::coding_verdict_set($id, 'choice:' . $choice);
	$rec->{'answered'} = $choice;
	$rec->{'answered_at'} = &subs::rightNow();
	eval { &subs::setting_setter({ app => '__president', setting => 'coding_choice_' . $uuid, value => encode_json($rec) }) };
	# Clear the shade and the house row, and tell the open taskbar panel to drop
	# the row it drew.
	eval { &subs::device_call('notification.remove', { id => $uuid }) };
	eval { &subs::db_delete('notifications', { uuid => $uuid }) };
	eval { &Websocket::send('server', { type => 'notification_seen', uuid => $uuid, choice => $choice, run => $id }) };
	return $answer->({ ok => 1, run => $id, choice => $choice, conversation => $rec->{'conversation'} // '' });
}

1;
