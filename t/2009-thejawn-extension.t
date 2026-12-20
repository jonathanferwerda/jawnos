# tests-for: lib/JawnOS/Controller/manager_sound.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part18.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm
# covers:    the thejawn extension server contract: circle-look op capture/read/
#            translate (default detect unchanged), app suggestions, capture save
#            (named app and Camera unclaimed), context providers, context actions
#            and the shared ambient thread route.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64 decode_base64);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Controller/manager_sound.pm";
require "$root/lib/JawnOS/Controller/manager_help.pm";
require "$root/lib/JawnOS/Routes/manager_help.pm";
require "$root/lib/JawnOS/Manager/Part18.pm";

subs::preload($_) for qw(
	guide_speech_allowed language translate_engine ai_chat_role ai_role_thinking_effective
	coding_screen_grab app_private_now app_hidden_now unformat_name format_name path_name
	home device_setter setting_grabber rightNow random_string_creator session_suds
	file_encrypter ui accessibility_for accessibility_account_for accessibility_bridge_call
	signatorial_designer subprocessor_command person_for_device guide_active_character
	guide_conversation_key guide_transcript_from_archive internet_site_host
	internet_domain_app_map internet_site_app_for_host
);

{ package ExtCtl;
	sub new {
		my ($class, %params) = @_;
		return bless { params => { %params }, json => undef, session => {} }, $class;
	}
	sub param {
		my ($self, $key, $value) = @_;
		$self->{'params'}{$key} = $value if @_ > 2;
		return $self->{'params'}{$key};
	}
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = $args{'json'} if exists $args{'json'};
		return 1;
	}
	sub session {
		my ($self, $key, $value) = @_;
		$self->{'session'}{$key} = $value if @_ > 2;
		return $self->{'session'}{$key};
	}
}
package main;

sub run_look {
	my ($params, %opt) = @_;
	my $c = ExtCtl->new(%{$params || {}});
	my (@calls, @grabs);
	local *subs::ai_role_thinking_effective = sub { return '' };
	local *subs::coding_screen_grab = $opt{'grabs'} // sub { push @grabs, 1; return { ok => 1, width => 100, height => 100, data => 'raw' }; };
	local *Manager::companion_look_crop = $opt{'crop'} // sub { return { ok => 1, mime => 'image/webp', data => 'cropdata', width => 50, height => 40 }; };
	local *subs::ai_chat_role = sub {
		my ($role, $messages, $thinking) = @_;
		push @calls, { role => $role, messages => $messages, thinking => $thinking };
		my $reply = $opt{'reply'};
		$reply = $reply->($role, $messages) if ref $reply eq 'CODE';
		return ($reply, $opt{'err'});
	};
	local *subs::guide_speech_allowed = sub { return $opt{'speak'} ? 1 : 0 };
	local *subs::translate_engine = $opt{'translate'} // sub { return { ok => 0, error => 'no translator' } };
	local *subs::language = sub { return defined $opt{'language'} ? $opt{'language'} : 'en' };
	Manager::action_53061($c);
	return ($c, \@calls, \@grabs);
}

sub run_save {
	my ($params, %opt) = @_;
	my $c = ExtCtl->new(%{$params || {}});
	my (@writes, @enc);
	my $seq = 0;
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		return $opt{'folder'} if ($a->{'setting'} // '') eq 'photo_location';
		return undef;
	};
	local *subs::device_setter = sub { return 'dev1' };
	local *subs::home = sub { return $_[0] };
	local *subs::path_name = sub { my $s = lc(shift // ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_|_$//g; return $s };
	local *subs::unformat_name = $opt{'unformat'} // sub { my $s = lc(shift // ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_|_$//g; return $s };
	local *subs::format_name = sub { my $s = shift // ''; $s =~ s/_/ /g; return join(' ', map { ucfirst } split / /, $s) };
	local *subs::app_hidden_now = $opt{'hidden'} // sub { return 0 };
	local *subs::app_private_now = $opt{'private'} // sub { return 0 };
	local *subs::rightNow = $opt{'now'} // sub { return 1_800_000_000_000 };
	local *subs::random_string_creator = sub { $seq++; return 'r' . $seq };
	local *subs::session_suds = sub { return 'suds-key' };
	local *subs::file_encrypter = sub { my ($a) = @_; push @enc, $a; return 1 };
	local *subs::ui = sub { return shift };
	local *Manager::appointment_writer = sub { my ($cc, $w) = @_; push @writes, $w; return 1 };
	my $res = Manager::thejawn_capture_save($c, {
		image => $params->{'image'}, app => $params->{'app'}, shape => $params->{'shape'},
	});
	return ($res, \@writes, \@enc);
}

# --- 1. circle look: capture / read / translate --------------------------------
{
	my $raw = 'x' x 200;
	my $b64 = encode_base64($raw, '');
	my ($c, $calls, $grabs) = run_look(
		{ op => 'capture', text => "  Hello\nWorld  ", image => $b64, shape => 'ellipse' },
		speak => 1
	);
	is(scalar @$calls, 0, 'capture makes no model call');
	is(scalar @$grabs, 0, 'capture text never grabs the screen');
	is($c->{'json'}{'ok'}, 1, 'capture text succeeds');
	is($c->{'json'}{'kind'}, 'text', 'capture text reports kind text');
	is($c->{'json'}{'source'}, 'text', 'capture text reports source text');
	is($c->{'json'}{'text'}, "Hello\nWorld", 'capture text is trimmed');
	is($c->{'json'}{'shape'}, 'ellipse', 'capture echoes the shape');
	is($c->{'json'}{'speak'}, 1, 'capture reports speak from the speech setting');
}
{
	my $raw = 'y' x 200;
	my $b64 = encode_base64($raw, '');
	my ($c, $calls, $grabs) = run_look(
		{ op => 'capture', image => "data:image/webp;base64,$b64", shape => 'square' },
		speak => 0
	);
	is(scalar @$calls, 0, 'capture image makes no model call');
	is(scalar @$grabs, 0, 'capture image needs no screen grab');
	is($c->{'json'}{'ok'}, 1, 'capture image succeeds');
	is($c->{'json'}{'kind'}, 'image', 'capture image reports kind image');
	is($c->{'json'}{'source'}, 'image', 'capture image reports source image');
	is($c->{'json'}{'image'}{'mime'}, 'image/webp', 'the data-URI mime is kept for capture');
	is(decode_base64($c->{'json'}{'image'}{'data'}), $raw, 'the data-URI prefix is stripped and the base64 decodes to the crop');
	is($c->{'json'}{'speak'}, 0, 'capture reports speak 0 when speech is off');
}
{
	my $crop_args;
	my ($c, $calls, $grabs) = run_look(
		{ op => 'capture', x => '0.1', y => '0.2', w => '0.5', h => '0.4', shape => 'circle' },
		crop => sub { $crop_args = [ @_ ]; return { ok => 1, mime => 'image/webp', data => 'cropb64', width => 50, height => 40 }; },
		speak => 1
	);
	is(scalar @$grabs, 1, 'a capture region grabs the host screen');
	is(scalar @$calls, 0, 'a capture region makes no model call');
	is($c->{'json'}{'source'}, 'region', 'capture region reports source region');
	is($c->{'json'}{'image'}{'mime'}, 'image/webp', 'capture region keeps the crop mime');
	is($c->{'json'}{'image'}{'data'}, 'cropb64', 'capture region returns the crop data');
	is($c->{'json'}{'image'}{'width'}, 50, 'capture region includes width');
	is($c->{'json'}{'image'}{'height'}, 40, 'capture region includes height');
}
{
	my ($c) = run_look({ op => 'capture', image => encode_base64('x', '') });
	is($c->{'json'}{'ok'}, 0, 'a too-short image is refused');
	is($c->{'json'}{'error'}, 'that snapshot was not readable', 'the readable error matches the look route wording');
	my ($c2) = run_look({ op => 'capture', shape => 'square' });
	is($c2->{'json'}{'ok'}, 0, 'no image or region is refused');
	like($c2->{'json'}{'error'}, qr/circle that area again/, 'the missing-region wording matches');
}
{
	my ($c, $calls) = run_look({ op => 'read', text => "  line one\nline two  ", shape => 'circle' }, speak => 1);
	is(scalar @$calls, 0, 'read of supplied text makes no model call');
	is($c->{'json'}{'ok'}, 1, 'read of supplied text succeeds');
	is($c->{'json'}{'kind'}, 'read', 'read reports kind read');
	is($c->{'json'}{'text'}, "line one\nline two", 'read returns the trimmed supplied text');
	is($c->{'json'}{'speak'}, 1, 'read reports speak');
}
{
	my $b64 = encode_base64('z' x 200, '');
	my ($c, $calls) = run_look(
		{ op => 'read', image => $b64, shape => 'ellipse' },
		reply => ('a' x 5000), speak => 0
	);
	is(scalar @$calls, 1, 'read of an image calls Vision once');
	is($calls->[0]{'role'}, 'visual_assistant', 'read uses the Vision role');
	like($calls->[0]{'messages'}[1]{'content'}, qr/Transcribe all visible text/i, 'the read prompt asks for a transcript');
	like($calls->[0]{'messages'}[1]{'content'}, qr/Do not describe/i, 'the read prompt forbids description');
	ok(ref $calls->[0]{'messages'}[1]{'images'} eq 'ARRAY', 'the image is passed to Vision');
	is($c->{'json'}{'ok'}, 1, 'read of an image succeeds');
	is(length($c->{'json'}{'text'}), 4000, 'the transcript is capped at 4000 characters');
	is($c->{'json'}{'kind'}, 'read', 'read image reports kind read');
	is($c->{'json'}{'speak'}, 0, 'read image reports speak 0');
}
{
	my ($c) = run_look({ op => 'read', image => encode_base64('z' x 200, '') }, reply => '');
	is($c->{'json'}{'ok'}, 0, 'an empty transcript fails');
	like($c->{'json'}{'error'}, qr/vision model returned nothing/, 'the empty transcript error is clear');
}
{
	my $seen;
	my ($c, $calls) = run_look(
		{ op => 'translate', text => 'Hello', to => 'es' },
		translate => sub { $seen = $_[0]; return { ok => 1, translation => 'Hola', to => { name => 'Spanish', code => 'es' } }; }
	);
	is(scalar @$calls, 0, 'translate of supplied text makes no model call');
	is($c->{'json'}{'ok'}, 1, 'translate of supplied text succeeds');
	is($c->{'json'}{'kind'}, 'translate', 'translate reports kind translate');
	is($c->{'json'}{'text'}, 'Hola', 'translate returns text');
	is($c->{'json'}{'translation'}, 'Hola', 'translate returns translation');
	is($c->{'json'}{'source_text'}, 'Hello', 'translate returns the source text');
	is($c->{'json'}{'to'}, 'Spanish', 'translate returns the target language name');
	is($seen->{'to'}, 'es', 'the requested target language reaches translate_engine');
	is($seen->{'text'}, 'Hello', 'the source text reaches translate_engine');
	is($seen->{'any_source'}, 1, 'the circle translate asks the engine to detect the source language');
}
{
	my $seen;
	my ($c) = run_look(
		{ op => 'translate', text => 'Hello' },
		language => 'fr',
		translate => sub { $seen = $_[0]; return { ok => 1, translation => 'Bonjour', to => 'French' }; }
	);
	is($seen->{'to'}, 'fr', 'translate defaults to the current language');
	is($c->{'json'}{'translation'}, 'Bonjour', 'the default-language translation is returned');
}
{
	my $seen;
	my ($c, $calls) = run_look(
		{ op => 'translate', image => encode_base64('z' x 200, '') },
		reply => 'Visible words',
		translate => sub { $seen = $_[0]; return { ok => 1, translation => 'Mots visibles', to => 'French' }; }
	);
	is(scalar @$calls, 1, 'translate of an image transcribes it first');
	is($seen->{'text'}, 'Visible words', 'the transcription feeds the translator');
	is($c->{'json'}{'source_text'}, 'Visible words', 'source_text is the transcription');
	is($c->{'json'}{'translation'}, 'Mots visibles', 'the translation is returned');
}
{
	my ($c) = run_look(
		{ op => 'translate', text => 'Hello' },
		translate => sub { return { ok => 0, error => 'Unknown language.' }; }
	);
	is($c->{'json'}{'ok'}, 0, 'a translation error fails');
	is($c->{'json'}{'error'}, 'Unknown language.', 'the translation error is clear');
}
{
	my ($c, $calls) = run_look({ op => 'detect', text => 'Some text' }, reply => 'The answer');
	is(scalar @$calls, 1, 'explicit op=detect still calls the text model');
	is($calls->[0]{'role'}, 'help_assistant', 'detect still uses the Guide text role');
	is($c->{'json'}{'ok'}, 1, 'detect succeeds');
	is($c->{'json'}{'text'}, 'The answer', 'detect returns the answer');
}

# --- 2. routes -----------------------------------------------------------------
{
	my %routes = map { $_->[2] => [ $_->[1], $_->[3] ] } JawnOS::Routes::manager_help->routes;
	is_deeply($routes{'/manager/thejawn/apps/suggest'}, [ 'get', 'action_37761' ], 'apps/suggest route is registered');
	is_deeply($routes{'/manager/thejawn/capture/save'}, [ 'post', 'action_37762' ], 'capture/save route is registered');
	is_deeply($routes{'/manager/thejawn/context'}, [ 'post', 'action_37763' ], 'context route is registered');
	is_deeply($routes{'/manager/thejawn/context/act'}, [ 'post', 'action_37764' ], 'context/act route is registered');
	is_deeply($routes{'/manager/thejawn/thread'}, [ 'get', 'action_37765' ], 'thread route is registered');
}

# --- 3. app suggestions --------------------------------------------------------
{
	my $catalog = [
		{ app => 'internet', title => 'Internet' },
		{ app => 'notes', title => 'Notes' },
		{ app => 'notebook', title => 'Notebook' },
		{ app => 'my_notes', title => 'My Notes' },
		{ app => 'secret', title => 'Secret' },
		{ app => '', title => 'Empty' },
		{ app => 'alpha', title => 'Alpha' },
		{ app => 'beta', title => 'Beta' },
		{ app => 'gamma', title => 'Gamma' },
		{ app => 'zeta', title => 'Zeta' },
	];
	my @calls;
	local *Manager::internet_app_catalog = sub { push @calls, [ @_ ]; return $catalog };
	local *subs::app_private_now = sub { return ($_[0] // '') eq 'secret' ? 1 : 0 };
	local *subs::format_name = sub { my $s = shift // ''; $s =~ s/_/ /g; return join(' ', map { ucfirst } split / /, $s) };
	local *subs::ui = sub { return shift };

	my $c = ExtCtl->new();
	Manager::action_37761($c);
	is($c->{'json'}{'ok'}, 1, 'suggest succeeds');
	is(scalar @{ $c->{'json'}{'apps'} }, 6, 'default limit is 6');
	my @apps = map { $_->{'app'} } @{ $c->{'json'}{'apps'} };
	is_deeply(\@apps, [ 'internet', 'notes', 'notebook', 'my_notes', 'alpha', 'beta' ], 'empty query returns the first visible apps');
	ok(!grep({ $_ eq 'secret' } @apps), 'a private app is never returned even when the catalog listed it');

	my $c2 = ExtCtl->new(q => 'note');
	Manager::action_37761($c2);
	my @note = map { $_->{'app'} } @{ $c2->{'json'}{'apps'} };
	is_deeply(\@note, [ 'notebook', 'notes', 'my_notes' ], 'prefix matches rank before word-prefix, alphabetically within a rank');

	my $c3 = ExtCtl->new(q => 'alpha', limit => 100);
	Manager::action_37761($c3);
	is(scalar @{ $c3->{'json'}{'apps'} }, 1, 'limit is clamped above 8 without error');

	my $c4 = ExtCtl->new(limit => 0);
	Manager::action_37761($c4);
	is(scalar @{ $c4->{'json'}{'apps'} }, 1, 'limit is clamped to at least 1');

	my $c5 = ExtCtl->new(q => 'secret');
	Manager::action_37761($c5);
	is(scalar @{ $c5->{'json'}{'apps'} }, 0, 'a query matching only a private app returns nothing');

	my $c6 = ExtCtl->new(q => 'net');
	Manager::action_37761($c6);
	my @net = map { $_->{'app'} } @{ $c6->{'json'}{'apps'} };
	ok(grep({ $_ eq 'internet' } @net), 'a substring match finds the app');

	my $c7 = ExtCtl->new(limit => 100);
	Manager::action_37761($c7);
	is(scalar @{ $c7->{'json'}{'apps'} }, 8, 'limit is clamped to at most 8');
	is_deeply($calls[0], [ { visible_only => 1 } ], 'the catalog is read visible_only');
}

# --- 4. capture save -----------------------------------------------------------
{
	my $tmp = tempdir(CLEANUP => 1);
	my $png = "\x89PNG\r\n\x1a\n" . ('a' x 200);
	my $png_b64 = encode_base64($png, '');
	my ($res, $writes, $enc) = run_save(
		{ image => "data:image/png;base64,$png_b64", app => 'My Notes' },
		folder => $tmp
	);
	is($res->{'ok'}, 1, 'a named capture save succeeds');
	is($res->{'app'}, 'my_notes', 'the named app is unformatted');
	is($res->{'app_name'}, 'My Notes', 'the formatted app name is returned');
	is($res->{'unclaimed'}, 0, 'a named capture is not unclaimed');
	ok(-f $res->{'file'}, 'the capture file is written');
	like($res->{'file'}, qr{/my_notes/my_notes_\d+\.png$}, 'the file sits under the app folder with a png extension');
	is($res->{'uuid'}, $res->{'appointment_uuid'}, 'the appointment uuid is returned twice');
	is(scalar @{$writes}, 1, 'one appointment is written');
	my $w = $writes->[0];
	is($w->{'app'}, 'my_notes', 'the appointment belongs to the named app');
	is($w->{'type'}, 'image', 'the appointment type is image');
	is($w->{'duration'}, '1', 'the appointment duration is 1');
	is($w->{'uuid'}, $res->{'uuid'}, 'the appointment uuid matches');
	ok(!exists $w->{'source'}, 'a named capture has no unclaimed source');
	ok(!exists $w->{'warranty'}, 'a named capture has no Camera warranty');
	my $files = decode_json($w->{'file'});
	is(scalar @{$files}, 1, 'the appointment file list has one image');
	is($files->[0]{'f'}, $res->{'file'}, 'the file row names the written file');
	is($files->[0]{'type'}, 'image', 'the file row type is image');
	ok(length($files->[0]{'uuid'}), 'the file row has a uuid');
	is($files->[0]{'server_time'}, $w->{'server_time'}, 'the file row carries server_time');
	is(scalar @{$enc}, 1, 'file_encrypter is called once');
	is($enc->[0]{'app'}, 'my_notes', 'the encrypter is scoped to the app');
	is($enc->[0]{'suds'}, 'suds-key', 'the session suds is passed to the encrypter');
	is($enc->[0]{'timestamp'}, $w->{'timestamp'}, 'the encrypter timestamp matches the appointment');
}
{
	my $tmp = tempdir(CLEANUP => 1);
	my $png = "\x89PNG\r\n\x1a\n" . ('b' x 200);
	my ($res, $writes) = run_save({ image => encode_base64($png, '') }, folder => $tmp);
	is($res->{'ok'}, 1, 'an unnamed capture save succeeds');
	is($res->{'app'}, 'camera', 'an unnamed capture lands in camera');
	is($res->{'app_name'}, 'Camera', 'the Camera app name is returned');
	is($res->{'unclaimed'}, 1, 'an unnamed capture reports unclaimed');
	like($res->{'file'}, qr{/camera/camera_\d+\.png$}, 'the unnamed capture sits under the camera folder');
	my $w = $writes->[0];
	is($w->{'app'}, 'camera', 'the appointment is on camera');
	is($w->{'source'}, 'unclaimed', 'the appointment is source=unclaimed so /manager/unclaimed lists it');
	is($w->{'warranty'}, 1_800_000_000_000 + 7 * 24 * 60 * 60 * 1000, 'the appointment carries the 7-day Camera warranty');
}
{
	my $tmp = tempdir(CLEANUP => 1);
	my $png = "\x89PNG\r\n\x1a\n" . ('c' x 200);
	my ($res, $writes) = run_save(
		{ image => encode_base64($png, ''), app => 'Secret App' },
		folder => $tmp,
		hidden => sub { return ($_[0] // '') eq 'secret_app' ? 1 : 0 }
	);
	is($res->{'ok'}, 0, 'a hidden app is refused');
	is(scalar @{$writes}, 0, 'a hidden app writes no appointment');
	my ($res2, $writes2) = run_save(
		{ image => encode_base64($png, ''), app => 'Secret App' },
		folder => $tmp,
		private => sub { return ($_[0] // '') eq 'secret_app' ? 1 : 0 }
	);
	is($res2->{'ok'}, 0, 'a private app is refused');
	is(scalar @{$writes2}, 0, 'a private app writes no appointment');
}
{
	my $tmp = tempdir(CLEANUP => 1);
	my ($res, $writes) = run_save({ image => encode_base64('tiny', ''), app => 'notes' }, folder => $tmp);
	is($res->{'ok'}, 0, 'a too-short image is refused');
	is($res->{'error'}, 'that snapshot was not readable', 'the short image error is clear');
	is(scalar @{$writes}, 0, 'a bad image writes no appointment');

	my $bad = encode_base64('not an image' x 20, '');
	my ($res2) = run_save({ image => "data:text/plain;base64,$bad", app => 'notes' }, folder => $tmp);
	is($res2->{'ok'}, 0, 'a non-image data URI is refused');

	my $huge = encode_base64('a' x (8 * 1024 * 1024 + 10), '');
	my ($res3) = run_save({ image => $huge, app => 'notes' }, folder => $tmp);
	is($res3->{'ok'}, 0, 'an oversized image is refused');
	is($res3->{'error'}, 'that snapshot is too large', 'the oversized error is clear');
}
{
	my $tmp = tempdir(CLEANUP => 1);
	my $jpg = "\xFF\xD8\xFF" . ('d' x 200);
	my ($res) = run_save({ image => encode_base64($jpg, ''), app => 'notes' }, folder => $tmp);
	is($res->{'ok'}, 1, 'a jpeg capture saves');
	like($res->{'file'}, qr/\.(?:jpg|png)$/, 'a jpeg keeps a proper extension or normalizes to png');
}

# --- 5. context providers ------------------------------------------------------
{
	my $snapshot_pkg = '';
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::accessibility_for = sub { return { apps => [
		{ package => 'ca.libro.android', label => 'Libro', mode => 'ledger', account => '' },
		{ package => 'com.messenger', label => 'Messenger', mode => 'transcript', account => '' },
		{ package => 'com.example.note', label => 'Notes', mode => 'selection', account => '' },
		{ package => 'com.private.bank', label => 'SecretBank', mode => 'ledger', account => '' },
		{ package => 'com.example.bank', label => 'Bank', mode => 'ledger', account => '' },
	] } };
	local *subs::accessibility_account_for = sub {
		my ($e) = @_;
		my $l = lc($e->{'label'} // '');
		return 'libro_chequing' if $l eq 'libro';
		return 'secret_acct' if $l eq 'secretbank';
		return 'secret_acct' if $l eq 'bank';
		return '';
	};
	local *subs::unformat_name = sub { my $s = lc(shift // ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_|_$//g; return $s };
	local *subs::app_private_now = sub {
		my $a = lc(shift // '');
		return ($a eq 'secretbank' || $a eq 'secret_acct') ? 1 : 0;
	};
	local *subs::app_hidden_now = sub { return 0 };
	local *subs::ui = sub { return shift };
	local *subs::accessibility_bridge_call = sub {
		return { ok => 0, error => 'no bridge' } unless $snapshot_pkg;
		return { ok => 1, result => { snapshots => [ { package => $snapshot_pkg } ] } };
	};
	{
		my $c = ExtCtl->new(context => encode_json({ package => 'ca.libro.android' }));
		Manager::action_37763($c);
		is($c->{'json'}{'ok'}, 1, 'ledger context succeeds');
		is($c->{'json'}{'label'}, 'Libro · libro_chequing', 'the ledger label names the app and account');
		is($c->{'json'}{'app'}, 'libro', 'the ledger app slug is returned');
		is($c->{'json'}{'package'}, 'ca.libro.android', 'the package is returned');
		is(scalar @{ $c->{'json'}{'actions'} }, 1, 'the ledger context has one action');
		my $act = $c->{'json'}{'actions'}[0];
		is($act->{'id'}, 'reconcile', 'the ledger action id is reconcile');
		is($act->{'op'}, 'reconcile', 'the ledger action op is reconcile');
		is($act->{'label'}, 'Reconcile · libro_chequing', 'the reconcile label names the account when known');
		is($act->{'package'}, 'ca.libro.android', 'the reconcile action carries the package');
		is($act->{'account'}, 'libro_chequing', 'the reconcile action carries the account');
		is($act->{'app'}, 'libro', 'the reconcile action carries the app');
	}
	{
		my $c = ExtCtl->new(package => 'com.messenger', label => 'Messenger');
		Manager::action_37763($c);
		is($c->{'json'}{'label'}, 'Messenger', 'the transcript label is the app label');
		is(scalar @{ $c->{'json'}{'actions'} }, 1, 'the transcript context has one action');
		my $act = $c->{'json'}{'actions'}[0];
		is($act->{'id'}, 'save_conversation', 'the transcript action id is save_conversation');
		is($act->{'op'}, 'save_transcript', 'the transcript action op is save_transcript');
		is($act->{'app'}, 'messenger', 'the transcript action carries the unformatted app');
		is($act->{'package'}, 'com.messenger', 'the transcript action carries the package');
		is($act->{'label'}, 'Save this conversation', 'the transcript label is the save sentence');
	}
	{
		my $c = ExtCtl->new(app => 'web', title => 'My Page', url => 'https://example.com/data');
		Manager::action_37763($c);
		is($c->{'json'}{'label'}, 'My Page', 'the website label prefers the title');
		is($c->{'json'}{'app'}, 'web', 'the website app is web');
		is(scalar @{ $c->{'json'}{'actions'} }, 2, 'the website context has measure and save actions');
		is_deeply([ map { $_->{'id'} } @{ $c->{'json'}{'actions'} } ], [ 'web_measure', 'web_save' ], 'website actions are ordered measure then save');
		is($c->{'json'}{'actions'}[0]{'op'}, 'web_measure', 'the measure action op');
		is($c->{'json'}{'actions'}[0]{'url'}, 'https://example.com/data', 'the measure action carries the url');
		is($c->{'json'}{'actions'}[1]{'op'}, 'web_save', 'the save action op');
	}
	{
		local *subs::internet_site_host = sub { return 'example.com'; };
		local *subs::internet_domain_app_map = sub { return { 'example.com' => 'notes' }; };
		local *subs::internet_site_app_for_host = sub {
			my ($map, $host) = @_;
			return (ref $map eq 'HASH' && $map->{$host}) ? $map->{$host} : '';
		};
		my $c = ExtCtl->new(app => 'web', title => 'My Page', url => 'https://example.com/data');
		Manager::action_37763($c);
		is($c->{'json'}{'actions'}[0]{'app'}, 'notes', 'the measure action carries the site app from the domain map');
		is($c->{'json'}{'actions'}[1]{'app'}, 'notes', 'the save action carries the site app from the domain map');
	}
	{
		local *subs::internet_site_host = sub { return 'unknown.example'; };
		local *subs::internet_domain_app_map = sub { return {}; };
		local *subs::internet_site_app_for_host = sub { return ''; };
		my $c = ExtCtl->new(app => 'web', title => 'Unknown', url => 'https://unknown.example/x');
		Manager::action_37763($c);
		ok(!defined $c->{'json'}{'actions'}[0]{'app'}, 'an unassigned site leaves the app to the opener');
	}
	{
		my $c = ExtCtl->new(package => 'com.example.note', label => 'Notes', selection => 'secret words');
		Manager::action_37763($c);
		my @ids = map { $_->{'id'} } @{ $c->{'json'}{'actions'} };
		ok(grep({ $_ eq 'save_selection' } @ids), 'a selection offers save_selection');
		my ($save) = grep { $_->{'id'} eq 'save_selection' } @{ $c->{'json'}{'actions'} };
		is($save->{'op'}, 'save_selection', 'save_selection action op');
		is($save->{'text'}, 'secret words', 'the selection action carries the selected text');
		unlike($c->{'json'}{'label'}, qr/secret words/, 'the selection text is not echoed in label');
		unlike($c->{'json'}{'detail'}, qr/secret words/, 'the selection text is not echoed in detail');
	}
	{
		my $c = ExtCtl->new(package => 'com.example.note', text => 'picked words');
		Manager::action_37763($c);
		my ($save) = grep { ($_->{'id'} // '') eq 'save_selection' } @{ $c->{'json'}{'actions'} };
		ok($save, 'text acts as a selection for a selection-mode app');
		is($save->{'text'}, 'picked words', 'the selection-mode app text is carried');
		my $c2 = ExtCtl->new(package => 'com.messenger', text => 'not a selection');
		Manager::action_37763($c2);
		ok(!grep({ ($_->{'id'} // '') eq 'save_selection' } @{ $c2->{'json'}{'actions'} }),
			'text on a non-selection app does not become a selection action');
	}
	{
		my $c = ExtCtl->new(package => 'ca.libro.android', url => 'https://example.com', title => 'Page', selection => 'picked');
		Manager::action_37763($c);
		my @ids = map { $_->{'id'} } @{ $c->{'json'}{'actions'} };
		is_deeply(\@ids, [ 'reconcile', 'web_measure', 'web_save', 'save_selection' ],
			'tracked app actions come first, then website, then selection, capped at 4');
	}
	{
		my $c = ExtCtl->new(package => 'com.private.bank', label => 'SecretBank');
		Manager::action_37763($c);
		is(scalar @{ $c->{'json'}{'actions'} }, 0, 'a private tracked app offers no actions');
		unlike($c->{'json'}{'label'}, qr/SecretBank/, 'a private app name is not returned in label');
		unlike($c->{'json'}{'app'}, qr/secretbank/i, 'a private app slug is not returned');
	}
	{
		my $c = ExtCtl->new(package => 'com.example.bank', label => 'Bank');
		Manager::action_37763($c);
		my ($act) = @{ $c->{'json'}{'actions'} };
		is($act->{'account'}, '', 'a private ledger account is omitted');
		is($c->{'json'}{'label'}, 'Bank', 'the ledger label omits a private account');
		unlike($c->{'json'}{'label'}, qr/secret_acct/, 'the private account is not exposed');
	}
	{
		$snapshot_pkg = 'ca.libro.android';
		my $c = ExtCtl->new(view => 'home');
		Manager::action_37763($c);
		my ($act) = grep { ($_->{'id'} // '') eq 'reconcile' } @{ $c->{'json'}{'actions'} };
		ok($act, 'the latest snapshot package can match a tracked app when context names none');
		is($act->{'package'}, 'ca.libro.android', 'the matched snapshot package reaches the action');
		$snapshot_pkg = '';
	}
	{
		my $c = ExtCtl->new();
		Manager::action_37763($c);
		is($c->{'json'}{'ok'}, 1, 'empty context succeeds');
		is_deeply($c->{'json'}{'actions'}, [], 'empty context has no actions');
	}
	{
		my $seen;
		local *Manager::thejawn_context_for = sub { $seen = $_[0]; return { ok => 1, label => '', detail => '', app => '', package => '', actions => [] } };
		my $c = ExtCtl->new(context => encode_json({ package => 'p1', app => 'a1' }), selection => 'sel', url => 'https://x');
		Manager::action_37763($c);
		is($seen->{'package'}, 'p1', 'context JSON fields are read');
		is($seen->{'app'}, 'a1', 'context JSON app is read');
		is($seen->{'selection'}, 'sel', 'an individual selection field fills the context');
		is($seen->{'url'}, 'https://x', 'an individual url field fills the context');
	}
}

# --- 6. context actions --------------------------------------------------------
{
	my $c = ExtCtl->new();
	local *Manager::accessibility_ledger_check = sub { return { ok => 1, suggestions => [], count => 0 } };
	local *subs::ui = sub { return shift };
	Manager::action_37764($c);
	is($c->{'json'}{'op'}, undef, 'a missing op produces no success action');
	is($c->{'json'}{'ok'}, 0, 'a missing op is refused');
	like($c->{'json'}{'error'}, qr/Unknown action/, 'the unknown-action error is clear');

	my $seen_arg;
	local *Manager::accessibility_ledger_check = sub { $seen_arg = $_[0]; return { ok => 1, suggestions => [], count => 0 } };
	my $c2 = ExtCtl->new(op => 'reconcile', package => 'ca.koho', account => 'koho');
	Manager::action_37764($c2);
	is($c2->{'json'}{'ok'}, 1, 'reconcile succeeds');
	like($c2->{'json'}{'text'}, qr/match/i, 'a clean reconcile reports the match');
	is($seen_arg->{'package'}, 'ca.koho', 'reconcile passes the context package to the ledger check');
	is($seen_arg->{'account'}, 'koho', 'reconcile passes the context account to the ledger check');

	my $sugs = [
		{ title => 'Record expense: Coffee' },
		{ title => 'Record income: Pay' },
		{ title => 'Third title' },
	];
	local *Manager::accessibility_ledger_check = sub {
		return { ok => 1, suggestions => $sugs, count => scalar @{$sugs} };
	};
	my $c3 = ExtCtl->new(op => 'reconcile');
	Manager::action_37764($c3);
	is($c3->{'json'}{'ok'}, 1, 'a reconcile with suggestions succeeds');
	like($c3->{'json'}{'text'}, qr/Found 3 suggestions/, 'the summary names the suggestion count');
	like($c3->{'json'}{'text'}, qr/Record expense: Coffee/, 'the summary briefly mentions suggestion titles');
	is(scalar @{ $c3->{'json'}{'suggestions'} }, 3, 'the suggestions payload is returned');

	my $seen;
	local *Manager::accessibility_transcript_save = sub { $seen = $_[0]; return { ok => 1, app => $_[0]{'app'} } };
	my $c4 = ExtCtl->new(op => 'save_transcript', package => 'com.messenger', app => 'messenger', text => 'Hello');
	Manager::action_37764($c4);
	is($c4->{'json'}{'ok'}, 1, 'save_transcript succeeds');
	is($seen->{'package'}, 'com.messenger', 'save_transcript passes the package');
	is($seen->{'app'}, 'messenger', 'save_transcript passes the app');
	is($seen->{'text'}, 'Hello', 'save_transcript passes the text');

	my ($got_op, $got_arg);
	local *Manager::accessibility_selection_act = sub {
		my ($op, $arg) = @_;
		$got_op = $op; $got_arg = $arg;
		return { ok => 1, selection => $arg->{'text'} };
	};
	my $c5 = ExtCtl->new(op => 'save_selection', text => 'picked', package => 'com.example.note', app => 'notes');
	Manager::action_37764($c5);
	is($got_op, 'save_app', 'save_selection with an app uses save_app');
	is($got_arg->{'app'}, 'notes', 'save_selection passes the app');
	is($got_arg->{'text'}, 'picked', 'save_selection passes the text');
	is($c5->{'json'}{'ok'}, 1, 'save_selection succeeds');

	my $c6 = ExtCtl->new(op => 'save_selection', text => 'picked');
	Manager::action_37764($c6);
	is($got_op, 'note', 'save_selection without an app uses note');

	my $c7 = ExtCtl->new(op => 'translate_selection', text => 'Hello', to => 'es', package => 'com.example.note');
	Manager::action_37764($c7);
	is($got_op, 'translate', 'translate_selection uses translate');
	is($got_arg->{'to'}, 'es', 'translate_selection passes the target language');

	my $c8 = ExtCtl->new(op => 'read_selection', text => 'Read me', package => 'com.example.note');
	Manager::action_37764($c8);
	is($got_op, 'speak', 'read_selection uses speak');
	is($got_arg->{'text'}, 'Read me', 'read_selection passes the text');
	is($c8->{'json'}{'text'}, 'Read me', 'read_selection returns the text');

	local *Manager::accessibility_transcript_save = sub { die "boom\n" };
	my $c9 = ExtCtl->new(op => 'save_transcript', package => 'com.messenger');
	Manager::action_37764($c9);
	is($c9->{'json'}{'ok'}, 0, 'a thrown transcript save fails');
	like($c9->{'json'}{'error'}, qr/boom/, 'the thrown error is surfaced');
}

{
	my $seen;
	local *Manager::accessibility_ledger_check = sub { $seen = $_[0]; return { ok => 1 } };
	my $c = ExtCtl->new(package => 'ca.koho', account => 'koho');
	Manager::action_37757($c);
	is($seen->{'package'}, 'ca.koho', 'the manual ledger check passes the package');
	is($seen->{'account'}, 'koho', 'the manual ledger check passes the account');
}

# --- 7. shared conversation thread --------------------------------------------
{
	my ($key_seen, $archive_seen, $fallback_seen, $character_calls);
	my $archive_reply = [];
	my $local_reply = [];
	local *subs::device_setter = sub { return 'device-1' };
	local *subs::guide_active_character = sub { $character_calls++; return 'jawn' };
	local *subs::guide_conversation_key = sub {
		my ($opts) = @_;
		$key_seen = $opts;
		return 'character:jawn:person:p1';
	};
	local *subs::guide_transcript_from_archive = sub {
		my ($key, $opts) = @_;
		$archive_seen = [ $key, $opts ];
		return $archive_reply;
	};
	local *subs::person_for_device = sub { return { uuid => 'p-dev' } };
	local *Manager::guide_conversation_load = sub {
		my ($name) = @_;
		$fallback_seen = $name;
		return $local_reply;
	};
	local *subs::ui = sub { return shift };

	$archive_reply = [
		{ role => 'user', content => 'one' },
		{ role => 'assistant', content => 'reply one' },
		{ role => 'user', content => 'two' },
		{ role => 'assistant', content => '{"action":"say","text":"hidden"}' },
		{ role => 'user', content => 'three' },
		{ role => 'assistant', content => '{"foo":"bar"}' },
		{ role => 'user', content => 'four' },
		{ role => 'assistant', content => 'reply four' },
	];
	my $c = ExtCtl->new(limit => 4, character => 'strawbeery');
	$c->session('person_uuid', 'p1');
	Manager::action_37765($c);
	is($c->{'json'}{'ok'}, 1, 'thread succeeds');
	is($c->{'json'}{'conversation'}, 'thejawn_bubble', 'thread reports the ambient conversation name');
	is($archive_seen->[0], 'character:jawn:person:p1', 'the archive is read with the conversation key');
	is($archive_seen->[1]{'limit'}, 4, 'the archive limit is the clamped request limit');
	is($key_seen->{'base'}, 'thejawn_bubble', 'the key base is thejawn_bubble');
	is($key_seen->{'person'}, 'p1', 'the session person uuid is used');
	is($key_seen->{'device'}, 'device-1', 'the device is resolved');
	is($key_seen->{'character'}, 'strawbeery', 'the character parameter is used');
	is(scalar @{ $c->{'json'}{'turns'} }, 4, 'the last limit messages are returned');
	is_deeply($c->{'json'}{'turns'}, [
		{ role => 'user', content => 'two' },
		{ role => 'user', content => 'three' },
		{ role => 'user', content => 'four' },
		{ role => 'assistant', content => 'reply four' },
	], 'turns are oldest to newest with JSON/action assistant lines dropped');

	my $c2 = ExtCtl->new(limit => 0);
	$c2->session('person_uuid', 'p1');
	Manager::action_37765($c2);
	is($archive_seen->[1]{'limit'}, 1, 'limit clamps to at least 1');
	is($key_seen->{'character'}, 'jawn', 'the active character is used when none is supplied');
	ok($character_calls > 0, 'guide_active_character is consulted');

	my $c3 = ExtCtl->new(limit => 100);
	$c3->session('person_uuid', 'p1');
	Manager::action_37765($c3);
	is($archive_seen->[1]{'limit'}, 20, 'limit clamps to at most 20');

	my $c4 = ExtCtl->new();
	$c4->session('app_device', 'paired-device');
	Manager::action_37765($c4);
	is($archive_seen->[1]{'limit'}, 6, 'the default limit is 6');
	is($key_seen->{'person'}, 'p-dev', 'the paired device resolves the person when the session has none');

	$archive_reply = [];
	$local_reply = [
		{ role => 'user', content => 'hello' },
		{ role => 'assistant', content => '{"action":"x"}' },
		{ role => 'assistant', content => 'local reply' },
	];
	my $c5 = ExtCtl->new(limit => 6);
	$c5->session('person_uuid', 'p1');
	Manager::action_37765($c5);
	is($fallback_seen, 'thejawn_bubble', 'an empty archive falls back to the local thejawn_bubble thread');
	is_deeply($c5->{'json'}{'turns'}, [
		{ role => 'user', content => 'hello' },
		{ role => 'assistant', content => 'local reply' },
	], 'the fallback drops JSON assistant payloads');
}

done_testing();
