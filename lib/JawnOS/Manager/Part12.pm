package Manager;

# Manager helpers, part 12 of 37. Moved out of Manager.pl so a
# helper can be read and changed without opening 24k lines. The package is
# still Manager, and lib/JawnOS/Manager/Index.pm maps every sub name here to
# this file; Manager.pm loads it on the first call.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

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

sub pseudonym_maker($context,$app) {
	my $icon_set = &subs::icon_set();
	# A new entry in the list must appear on an install that already cached one:
	# the version below retires the older list once, and the migration loops under
	# the hit still run on whatever this key names.
	my $set_key = $context . '.' . $icon_set . '.usual3';
	if (my $ps = &subs::cache_get({ app => 'me', context => 'pseudonyms', subcontext => $set_key })) {
		# the console panel is now called sessions - migrate older cached lists
		my $renamed = 0;
		# names this build no longer ships (the beacon went away), dropped from
		# any list cached before the change
		my %retired = map { $_ => 1 } qw/beacon/;
		my @kept = grep { !$_->{'name'} || !$retired{$_->{'name'}} } @{$ps};
		if (scalar @kept != scalar @{$ps}) { $ps = \@kept; $renamed = 1; }
		# The ledger's own type glyphs (invoice, quote, encrypt, assign, reset,
		# software) are icons for appointment types, not dock faces: they have
		# no panel to open. Older cached lists carried them as 'on', which put
		# six dead icons in the dock; take them out but keep them in the
		# viewer's list, where the ledger reads them by name.
		my %dockless = map { $_ => 1 } qw/invoice quote encrypt assign reset software/;
		# The panels that now live in an app start off the dock: the keyboard and
		# calculator are start-menu apps, Notifications is its own app plus a
		# taskbar widget, and the Controller, time machine, Walkboy and Sessions
		# are sections of Network, Clock and Sound. A list cached before they
		# moved still says 'on', so switch those faces off once.
		my %retired_face = map { $_ => 1 } qw/keyboard calculator notifications controller delorean walkboy sessions remote_control/;
		foreach my $p ( @{$ps} ) {
			if ($p->{'name'} && $p->{'name'} eq 'console') {
				$p->{'name'} = 'sessions';
				$renamed = 1;
			}
			if ($p->{'name'} && $dockless{$p->{'name'}} && ($p->{'status'} || '') eq 'on') {
				$p->{'status'} = 'off';
				$renamed = 1;
			}
			if ($p->{'name'} && $retired_face{$p->{'name'}} && ($p->{'status'} || '') eq 'on') {
				$p->{'status'} = 'off';
				$renamed = 1;
			}
		}
		if ($renamed) { &subs::cache_set({ app => 'me', context => 'pseudonyms', subcontext => $set_key }, $ps); }
		return $ps;
	}
	my $pseudonyms = [
		{ status => 'off', name => "remote_control", icon => "Froggoli", speech => 'Ribbit' },
		# These panels are sections of an app now, so their old faces start off
		# the dock: the keyboard and calculator are start-menu apps, and the
		# time machine, Walkboy, Sessions and Controller live in Clock, Sound
		# and Network. Notifications likewise (its bell is the taskbar widget).
		{ status => 'off', name => "delorean", icon => "Mr. Sun", speech => 'Run for it Marty!' },
		{ status => 'off', name => "walkboy", icon => "headphones", speech => 'av room' },
		{ status => 'off', name => "keyboard", icon => "keyboard", speech => 'typewriter' },
		{ status => 'off', name => "calculator", icon => "calculator", speech => 'calculator' },
		{ status => 'off', name => "notifications", icon => "bell", speech => 'where are your friends now?' },
		{ status => 'off', name => "sessions", icon => "windows", speech => 'i watch the baytch' },
		{ status => 'off', name => "controller", icon => "heart", speech => 'Run for it Marty!' },
		# The ledger's own types wear the set's glyphs of the same name: a quote,
		# an invoice, the encrypt stamp and the rest of the appointment types that
		# had no pseudonym (they showed no icon in the details and the timeline
		# until now). They are glyphs, not dock faces: viewer context keeps every
		# status, so the ledger still reads them by name, while 'off' keeps them out
		# of the dock (the viewer's list reads on and off, so their glyph is still
		# theirs to change).
		{ status => 'off', name => "invoice", icon => "invoice" },
		{ status => 'off', name => "quote", icon => "quote" },
		{ status => 'off', name => "encrypt", icon => "encrypt" },
		{ status => 'off', name => "assign", icon => "assign" },
		{ status => 'off', name => "reset", icon => "reset" },
		{ status => 'off', name => "software", icon => "software" },
		# An all-day row is named by the appointment it belongs to, which is not a
		# pseudonym face: its dot wears the set's calendar glyph instead.
		{ status => 'off', name => "day", icon => "event" },
		{ status => 'button', name => 'record', icon => 'record', classmates => "medium_thumb save_appointment", colour => '', place => 'top' },
		{ status => 'button', name => 'text', icon => 'love letter', colour => '', place => 'top' },
		{ status => 'button', name => 'start', icon => 'play', classmates => "medium_thumb save_appointment", colour => '', place => 'top' },
		{ status => 'button', name => 'prev', icon => 'prev', classmates => "medium_thumb time_jump", colour => '', place => 'top' },
		{ status => 'button', name => 'next', icon => 'next', classmates => "medium_thumb time_jump", colour => '', place => 'top' },
		{ status => 'button', name => 'stop', icon => 'stop', classmates => "medium_thumb save_appointment", click => "", colour => '', place => 'top' },
		{ status => 'button', name => 'note', icon => 'Mr. President', classmates => "br medium_thumb save_appointment", colour => '', place => 'top' },
		{ status => 'button', name => 'msg', icon => 'mailbox', colour => '', place => 'top' },
		# the appointment's own buttons live behind three group buttons now: the
		# media clapper, the extra ellipsis and the linked pair. The group key says
		# which door a button sits behind, and the wrapper renders each row from it
		{ status => 'button', name => 'video', icon => 'camera', classmates => "little_thumb multimedia save_appointment", click => "", colour => '#bdd6c5', place => 'mid', group => 'media' },
		{ status => 'button', name => 'audio', icon => 'microphone', classmates => "little_thumb save_appointment", click => "", colour => '#bdd6c5', place => 'mid', group => 'media' },
		{ status => 'button', name => 'screen', icon => 'monitor', classmates => "little_thumb multimedia save_appointment", click => "", colour => '#bdd6c5', place => 'mid', group => 'media' },
		{ status => 'button', name => 'usual', icon => 'usual_button', hint => &subs::ui('Usual: fill in the usual extras'), classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'pre_usual', icon => 'pre_usual_button', hint => &subs::ui('Pre-usual: fill in the usual extras from now'), classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'cancel', icon => 'cancel_button', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'resume', icon => 'detour', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'renew', icon => 'renew', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'pause', icon => 'pause', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'complete', icon => 'cake', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'delay', icon => 'delay_button', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'mid', group => 'extra' },
		{ status => 'button', name => 'telephone', icon => 'telephone line', classmates => 'little_thumb save_appointment', colour => '#ffec1f', place => 'mid', group => 'connect' },
		# the rest wait on their names being configured into classmates, and on a
		# group to sit behind
		{ status => 'button', name => 'camera', icon => 'eye', colour => '#bdd6c5', place => 'mid', group => 'media' },
		{ status => 'button', name => 'marker', icon => 'marker', colour => '#ff0000', place => 'mid', group => 'media' },
		{ status => 'button', name => 'transaction', icon => 'register', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'inventory', icon => 'inventory', classmates => "little_thumb", colour => '#bdd6c5' },
		{ status => 'button', name => 'upload', icon => 'upload', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'entry', icon => 'eye', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'dingaling', icon => 'badge', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'id', icon => 'key', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'backup', icon => 'diskette', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'image', icon => 'gallery', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'leave', icon => 'exit', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'snapshot', icon => 'gallery', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'studio', icon => 'mixer', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'purchase', icon => 'cash', colour => '#bdd6c5', place => 'mid' },
		{ status => 'button', name => 'command', icon => 'code', classmates => "little_thumb save_appointment", colour => '#ff007b', place => 'bottom' },
		{ status => 'button', name => 'sms', icon => 'phone_sms', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'bottom' },
		{ status => 'button', name => 'email', icon => 'envelope', classmates => "", colour => '#bdd6c5',  },
		{ status => 'button', name => 'scan', icon => 'flatbed', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'bottom' },
		{ status => 'button', name => 'feeder', icon => 'feeder', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'bottom' },
		{ status => 'button', name => 'scraper', icon => 'scraper', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'none' },
		{ status => 'button', name => 'config', icon => 'wrench', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'none' },
		{ status => 'button', name => 'web', icon => 'web_button', classmates => "little_thumb save_appointment", colour => '#bdd6c5', place => 'bottom' },
		{ status => 'cursor', name => 'pointer', icon => 'pointer', classmates => "little_thumb", colour => '#ffec1f', place => 'bottom' },
		{	status => 'cursor', name => 'eyepointer', icon => 'eyepointer', classmates => "little_thumb", colour => "#ffec1f", place => 'bottom' },
		{	status => 'cursor', name => 'measure', icon => 'measures', classmates => "little_thumb", colour => "#ffec1f", place => 'bottom' },
	];

	my $custom_pseudonyms = eval { return decode_json &subs::setting_grabber({ 'app' => 'config', setting => 'pseudonyms' }) } || {};


	if ($context eq 'manager') {
		@{$pseudonyms} = grep { $_->{'status'} eq 'on' } @{$pseudonyms};
	}
	elsif ($context eq 'config') {
		@{$pseudonyms} = grep { $_->{'status'} eq 'on' || $_->{'status'} eq 'off' } @{$pseudonyms};
	}
	elsif ($context eq 'viewer') {
		#@{$pseudonyms} = grep { $_->{'status'} eq 'button' } @{$pseudonyms};
	}
	elsif ($context eq 'store') {
		@{$pseudonyms} = grep { $_->{'classmates'} !~ /save_appointment/ } @{$pseudonyms};
	}
	elsif ($context eq 'teletype') {
		@{$pseudonyms} = grep { $_->{'status'} eq 'cursor' } @{$pseudonyms};
	}
	foreach my $p ( @{$pseudonyms} ) {
		foreach my $k ( keys %{$custom_pseudonyms->{$p->{'name'}}} ) {

			$p->{$k} = $custom_pseudonyms->{$p->{'name'}}->{$k} if $custom_pseudonyms->{$p->{'name'}}->{$k};
		}
		unless ( $custom_pseudonyms->{$p->{'name'}}->{'icon'} ) {
			my $i = $p->{'icon'};
			my @candidates = (
				($icon_set ? "/icons/sets/" . $icon_set . "/" . $i . ".svg" : ()),
				"/images/decipherable/" . $i . ".png",
				"/images/studio/" . $i . ".png",
				"/images/make believe/" . $i . ".png",
				"/icons/" . $i . ".png",
				"/icons/" . $i . ".jpg",
				"/images/icons/" . $i . ".png",
				"/images/jonathans/" . $i . ".png",
			);
			$p->{'icon'} = $candidates[-1];
			foreach my $candidate ( @candidates ) {
				if (-e "public" . $candidate) {
					$p->{'icon'} = $candidate;
					last;
				}
			}
			$p->{'icon'} = &subs::icon_original($p->{'icon'});
		}
	}

	&subs::cache_set({ app => 'me', context => 'pseudonyms', subcontext => $set_key }, $pseudonyms);
	return $pseudonyms;
};

# Ticket management is the citizen's desk: minting, deleting, suspending,
# renewing and reinstating are the owner's acts, and the hook's tier check only
# knows that /manager is resident territory, not who the owner is. A
# neighbouring machine on the mesh is admitted too, over the same signed rail
# the other peer routes use: it names itself in `signatorial` and peer_verify
# checks its signature. The desk
# is exactly the thing a device without a ticket of its own needs, and the
# request it holds may live on a neighbour's database, so the owner must be
# able to answer it from a machine that is not the citizen session itself.
#
# A pinned pubkey is required, unlike the trust-on-first-contact peer routes:
# this desk hands out citizenship, so a machine that has merely linked and not
# yet completed a signed exchange must not reach it before its key is on file.
# A stored peer session is held to the same rung: it arrives resident, and only
# the caller's row granting `trusted` lets it mint.
sub ticket_desk_allowed($c) {
	return 1 if $c->session('authentication') eq 'approved' && $c->session('privilege') eq 'citizen';
	# A stored peer session (the Dev panel's Go) already passed the /manager gate,
	# but that gate only asks for resident. This desk hands out citizenship, so the
	# caller's row must trust it on the ladder: a resident peer may act in the
	# house, not mint a pass to it.
	if (($c->session('peer') || '') eq '1'
			&& &subs::privilege_is_house($c->session('privilege'))) {
		my $rm = &peer_row_for_request($c);
		return 1 if $rm && &subs::peer_allows($c, $rm, 'trusted');
	}
	my $signatorial = $c->param('signatorial');
	my $rm = ($signatorial && &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0]);
	# A pinned key is not a grant. This desk mints citizenship, so only a peer
	# that is trusted may reach it; a visitor-scope row stays out.
	return 1 if $rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm)
		&& &subs::peer_allows($c, $rm, 'trusted');
	return 0;
}

# The request desk's policy and its blacklist are rows read by the newest
# write, not device-scoped settings: the public page is served by the server
# while the owner may sit at a phone, so a choice made anywhere has to be seen
# everywhere the mesh carries the settings table.
sub ticket_policy() {
	my $row = &subs::db_query('select value from settings where app=? and setting=? order by server_time desc limit 1', 'box_office', 'request_policy')->hashes->[0];
	my $policy = eval { return decode_json $row->{'value'} } || {};
	$policy->{'guest_warranty'} = '-1d' unless defined $policy->{'guest_warranty'} && length $policy->{'guest_warranty'};
	$policy->{'issue_guest_on_request'} = 0 unless defined $policy->{'issue_guest_on_request'};
	return $policy;
}

sub ticket_policy_set($policy) {
	&subs::setting_setter({ app => 'box_office', setting => 'request_policy', value => encode_json $policy });
}

sub ticket_blacklist() {
	my $row = &subs::db_query('select value from settings where app=? and setting=? order by server_time desc limit 1', 'box_office', 'blacklist')->hashes->[0];
	return eval { return decode_json $row->{'value'} } || [];
}

sub ticket_blacklist_save($list) {
	&subs::setting_setter({ app => 'box_office', setting => 'blacklist', value => encode_json $list });
}

# The call blacklist is that same desk list seen from the phone: every entry
# that carries a phone, as the bare digits the app compares. A listed number is
# turned away before it can ring (the app's CallScreeningService reads this), so
# the numbers are handed to the phone on its own route.
sub ticket_blacklist_numbers() {
	my @numbers;
	foreach my $b ( @{&ticket_blacklist()} ) {
		next unless ref $b eq 'HASH';
		my $number = &ticket_contact_clean('phone', $b->{'phone'});
		push @numbers, $number if $number;
	}
	my %seen;
	return [ grep { !$seen{$_}++ } @numbers ];
}

# Block a number straight from the desk or from the phone's recents: one entry,
# keyed by the number so a second press never doubles it. The label is the app
# that owns the number when the house knows it, blank otherwise.
sub ticket_blacklist_block($number,$label,$note) {
	my $clean = &ticket_contact_clean('phone', $number);
	return '' unless $clean;
	my $list = &ticket_blacklist();
	foreach my $b ( @{$list} ) {
		next unless ref $b eq 'HASH';
		return $clean if &ticket_contact_clean('phone', $b->{'phone'}) eq $clean;
	}
	push @{$list}, {
		name => defined $label && length $label ? &subs::format_name($label) : '',
		email => '',
		phone => $clean,
		note => defined $note && length $note ? $note : 'blocked call',
		timestamp => &subs::rightNow()
	};
	&ticket_blacklist_save($list);
	return $clean;
}

# The house's numbers by name, for the app's in-call screen and its contact
# list: the same settings 'phone' rows the Phone app shows, keyed by the bare
# digits so the native side compares them the way it compares the blacklist.
sub phone_names() {
	my $rows = &subs::db_query('select app, value from settings where setting=? and value != ?', 'phone', '')->hashes;
	my %names;
	foreach my $r ( @{$rows} ) {
		my $number = &ticket_contact_clean('phone', $r->{'value'});
		next unless $number;
		$names{$number} = $r->{'app'};
	}
	# every extra line a person keeps - their home, their work - names a call too,
	# so the in-call screen shows the person rather than a bare number
	my $lists = &subs::db_query('select app, value from settings where setting=? and value != ?', 'phones', '')->hashes;
	foreach my $r ( @{$lists} ) {
		my $list = eval { return decode_json $r->{'value'} } || [];
		$list = [ $list ] if ref $list eq 'HASH';
		next unless ref $list eq 'ARRAY';
		foreach my $c ( @{$list} ) {
			next unless ref $c eq 'HASH';
			my $number = &ticket_contact_clean('phone', $c->{'value'});
			next unless $number;
			$names{$number} ||= $r->{'app'};
		}
	}
	return \%names;
}

# Every number the house holds, split the way the Phone app's panes want it: the
# people it knows, and the numbers that are only numbers (a stranger's call makes
# its number an app of its own, so those rows are the ones still to be named).
# One row per app, carrying every line the person keeps - the plain phone row
# first, then the typed list - so a person with a home and a work number is listed
# once, not once per number.
sub phone_directory() {
	my $lines = &subs::contact_lines('phone');
	my (@known, @numbers);
	foreach my $app ( keys %{$lines} ) {
		my @l = @{ $lines->{$app} };
		next unless scalar @l;
		my $row = { app => $app, value => $l[0]->{'value'}, numbers => \@l };
		if ( $app =~ /^\d+$/ ) { push @numbers, $row; }
		else { push @known, $row; }
	}
	@known = sort { lc $a->{'app'} cmp lc $b->{'app'} } @known;
	@numbers = sort { $a->{'app'} cmp $b->{'app'} } @numbers;
	return { known => \@known, numbers => \@numbers };
}

# The bodies a flow's callers may name, for the Phone app's picker: every person,
# vendor and corporation the house models as a pos/mab row. One entry per app,
# keyed by that row's uuid - the identity a caller entry travels with - and
# labelled the way the People app shows the name.
sub phone_caller_choices {
	my $rows = &subs::db_query("select uuid, app, setting, value from settings where setting in ('pos','mab') and value in ('person','vendor','corporation') order by value, app")->hashes;
	my (@choices, %seen);
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $kind = $row->{'value'} || '';
		my $app = $row->{'app'} || '';
		my $uuid = $row->{'uuid'} || '';
		next unless length $uuid && length $app;
		next if $seen{ $kind . "\0" . $app }++;
		push @choices, {
			kind => $kind,
			uuid => $uuid,
			app => $app,
			label => &subs::format_name($app),
		};
	}
	return \@choices;
}

# The desk's blacklist seen as calls: the numbers to refuse, each with whatever
# the desk knew about it (a name when the request carried one, the note). A
# blocked number that is later named to a person keeps its block on the number
# and shows that person's current name here, so the block reads the same as the
# person's directory row and their cancelled calls.
sub phone_blocked() {
	my $names = &phone_names();
	my @blocked;
	foreach my $b ( @{&ticket_blacklist()} ) {
		next unless ref $b eq 'HASH';
		my $number = &ticket_contact_clean('phone', $b->{'phone'});
		next unless $number;
		my $known = $names->{$number} || '';
		push @blocked, {
			number => $number,
			name => length $known ? &subs::format_name($known) : ($b->{'name'} || ''),
			note => $b->{'note'} || '',
			stamp => $b->{'timestamp'} || '',
		};
	}
	return \@blocked;
}

# Recent is the calls worth seeing: a blocked number is turned away before it
# rings, so its cancelled appointment is the house's record of the refusal, not a
# call to read. Drop it from the pane, matching on the same last-ten-digits form
# the blacklist uses (ticket_contact_clean), so a stored country code or dashes
# cannot let it back in.
sub phone_recent_unblocked($calls, $numbers) {
	my %blocked;
	foreach my $n ( @{ $numbers || [] } ) {
		my $clean = &ticket_contact_clean('phone', $n);
		$blocked{$clean} = 1 if $clean;
	}
	return [ grep {
		my $account = &ticket_contact_clean('phone', $_->{'account'});
		!$account || !$blocked{$account};
	} @{ $calls || [] } ];
}

# The reception settings the Phone app's IVR pane reads and writes. They are
# ordinary phone settings, so the phone that carries the SIM is the one that
# owns them; the selected machine is a remote_machines signatorial (or its IP
# when it has no signatorial yet).
sub phone_ivr_defaults {
	return &subs::phone_ivr_defaults();
}

# The six call-flow buckets. `route` is the older three-way knob; when a phone
# has no saved matrix, the matrix is derived from it so an existing phone keeps
# behaving the same way.
# A route for one number, set by tapping it in the Phone app. The value is the
# same five words the bucket flows use (ring, ivr, voicemail, reject), and an
# empty one means "let the person's relationship decide". Numbers are keyed by
# the cleaned ten digits the rest of the phone code matches on.
sub phone_routes_read {
	my $raw = &subs::setting_grabber({ app => 'phone', setting => 'ivr_routes', device => 'all', benign => 1 });
	my $stored = (defined $raw && length $raw) ? eval { decode_json($raw) } : undef;
	return {} unless ref $stored eq 'HASH';
	my %clean;
	foreach my $number ( keys %{$stored} ) {
		my $key = &ticket_contact_clean('phone', $number);
		next unless $key;
		my $flow = $stored->{$number};
		$flow = $flow->{'flow'} if ref $flow eq 'HASH';
		next unless defined $flow && $flow =~ /^(?:ring|ivr|voicemail|reject)$/;
		$clean{$key} = $flow;
	}
	return \%clean;
}

sub phone_routes_save {
	my ($routes) = @_;
	my %clean;
	my $given = ref $routes eq 'HASH' ? $routes : {};
	foreach my $number ( keys %{$given} ) {
		my $key = &ticket_contact_clean('phone', $number);
		next unless $key;
		my $flow = $given->{$number};
		$flow = $flow->{'flow'} if ref $flow eq 'HASH';
		next unless defined $flow && $flow =~ /^(?:ring|ivr|voicemail|reject)$/;
		$clean{$key} = $flow;
	}
	&subs::setting_setter({
		app => 'phone',
		setting => 'ivr_routes',
		value => encode_json(\%clean),
		device => 'all',
		timestamp => &subs::rightNow(),
	});
	return \%clean;
}

# Set or clear one number's route. 'default' (or '') removes the entry, so the
# person's relationship decides again.
sub phone_route_set {
	my ($number, $flow) = @_;
	my $key = &ticket_contact_clean('phone', $number);
	return { ok => 0, error => 'no number' } unless $key;
	my $routes = &phone_routes_read();
	my $want = defined $flow ? $flow : '';
	if (!length $want || $want eq 'default') {
		delete $routes->{$key};
	}
	elsif ($want =~ /^(?:ring|ivr|voicemail|reject)$/) {
		$routes->{$key} = $want;
	}
	else {
		return { ok => 0, error => 'unknown route' };
	}
	&phone_routes_save($routes);
	return { ok => 1, number => $key, flow => $routes->{$key} || '', routes => $routes };
}

# How a call from this number is handled: the number's own route first, then the
# flow that names the number or the body it belongs to, then the relationship it
# falls under, then 'unknown' for a number the house cannot name.
sub phone_route_for {
	my ($number) = @_;
	my $key = &ticket_contact_clean('phone', $number);
	# Silence sits above every rule: no number rings, no caller keeps a flow.
	return { flow => 'ivr', source => 'silence', number => $key } if &subs::silence_active();
	my $routes = &phone_routes_read();
	if ($key && $routes->{$key}) {
		return { flow => $routes->{$key}, source => 'number', number => $key };
	}
	my $ivr = &phone_ivr_settings();
	unless (($ivr->{'enabled'} || 'no') eq 'yes') {
		return { flow => 'ring', source => 'off', number => $key };
	}
	# A flow may name its callers: an exact line, or a person/vendor/corporation
	# whose own numbers include this one. That answer sits above the bucket.
	my $caller = &subs::phone_ivr_flow_for_number($key, undef, $ivr->{'flow_defs'});
	if (ref $caller eq 'HASH' && ($caller->{'key'} || '')) {
		return {
			flow => $caller->{'key'}, source => 'caller', number => $key,
			kind => $caller->{'caller'}->{'kind'} || '',
			label => $caller->{'caller'}->{'label'} || '',
		};
	}
	my $bucket = 'unknown';
	if ($key) {
		my $relations = &phone_relationships();
		my $row = $relations->{$key};
		if ($row && $row->{'value'}) {
			$bucket = $row->{'value'};
		}
		elsif (&phone_names()->{$key}) {
			$bucket = 'stranger';
		}
	}
	my $flow = $ivr->{'flows'}->{$bucket} || 'ring';
	return { flow => $flow, source => $bucket, number => $key };
}

sub phone_ivr_flow_defaults($route) {
	return &subs::phone_ivr_flow_defaults($route);
}

sub phone_ivr_flow_clean {
	return &subs::phone_ivr_flow_clean(@_);
}

# The ordered steps a flow speaks, and the cleaner a save runs them through.
# The gateway reads the same shape from the house's row, so both sides agree on
# what a step is without loading the panel.
sub phone_ivr_flow_steps {
	return &subs::phone_ivr_flow_steps(@_);
}

sub phone_ivr_steps_clean {
	return &subs::phone_ivr_steps_clean(@_);
}

sub phone_ivr_settings {
	return &subs::phone_ivr_settings();
}

# The Phone app's own ring: any audio file in the house's notification library,
# stored per device because the ring belongs to the phone that rings. The house
# vocabulary is notifications/<name>, which is also the file the app plays under
# public/sounds/; an unknown value falls back to the classic ring.
sub phone_ringtone {
	my $value = &subs::setting_grabber({ app => 'phone', setting => 'ringtone', benign => 1 });
	my $valid = &subs::clock_valid_alarm_sound($value);
	return (defined $valid && $valid =~ m{^notifications/}) ? $valid : 'notifications/ring.mp3';
}

sub phone_ivr_save($params) {
	my $next = &phone_ivr_settings();
	foreach my $key (qw(enabled route voice greeting prompt voicemail thanks hold away away_greeting)) {
		next unless exists $params->{$key};
		my $value = defined $params->{$key} ? $params->{$key} : '';
		$value =~ s/^\s+|\s+$//g;
		$next->{$key} = $value;
	}
	# The flows first: a bucket in this same save may name a flow this save adds.
	my $defs = $next->{'flow_defs'};
	$defs = &subs::phone_ivr_flow_defs() unless ref $defs eq 'HASH';
	my @caller_warnings;
	if (defined $params->{'flow_defs'} && (ref $params->{'flow_defs'} || length $params->{'flow_defs'})) {
		my $raw = $params->{'flow_defs'};
		$raw = eval { decode_json($raw) } if !ref $raw;
		# a payload that does not parse leaves the saved flows alone
		if (ref $raw eq 'HASH') {
			my $order = $params->{'flow_order'};
			$order = eval { decode_json($order) } if defined $order && !ref $order;
			# The caller lists are verified on save: a person/vendor/corporation
			# that no longer exists is dropped, a number has to look like one, and
			# a number put in two flows stays with the later one - which says so.
			$defs = &subs::phone_ivr_flow_defs_clean($raw, {
				verify => 1,
				previous => $defs,
				order => $order,
				warnings => \@caller_warnings,
			});
		}
	}
	# The older prompt rows edit the receptionist flow, so a client that does not
	# know about flows (and an older machine speaking from those rows) changes the
	# same words the pane shows.
	my $receptionist = $defs->{'receptionist'};
	if (ref $receptionist eq 'HASH') {
		my %edit;
		foreach my $key (qw(voice greeting prompt voicemail thanks hold)) {
			$edit{$key} = $next->{$key} if exists $params->{$key};
		}
		$defs->{'receptionist'} = &subs::phone_ivr_flow_def_clean(\%edit, $receptionist) if %edit;
	}
	$next->{'flow_defs'} = $defs;
	my $flows = (exists $params->{'flows'} && defined $params->{'flows'}) ? $params->{'flows'} : $next->{'flows'};
	$flows = eval { decode_json($flows) } if defined $flows && !ref $flows;
	$next->{'flows'} = &phone_ivr_flow_clean($flows, $next->{'route'}, $defs);
	# the top-level rows follow the receptionist flow, so the two cannot drift
	my $top = $defs->{'receptionist'};
	if (ref $top eq 'HASH') {
		foreach my $key (qw(voice greeting prompt voicemail thanks hold)) {
			$next->{$key} = $top->{$key};
		}
	}
	$next->{'enabled'} = ($next->{'enabled'} eq 'yes' || $next->{'enabled'} eq '1' || $next->{'enabled'} eq 'on') ? 'yes' : 'no';
	$next->{'away'} = ($next->{'away'} eq 'yes' || $next->{'away'} eq '1' || $next->{'away'} eq 'on') ? 'yes' : 'no';
	$next->{'away_greeting'} = defined $next->{'away_greeting'} ? substr($next->{'away_greeting'}, 0, 1000) : '';
	$next->{'away_greeting_file'} = defined $next->{'away_greeting_file'} ? substr($next->{'away_greeting_file'}, 0, 1000) : '';
	$next->{'route'} = 'unknown' unless $next->{'route'} =~ /^(?:unknown|all|off)$/;
	# The ordered gateway list. A save from the new pane posts `machines`; an
	# older client posts one machine/bluetooth pair, which updates the first
	# entry. The first enabled entry is mirrored to the scalar rows so every
	# current route and an older app still agree.
	my $raw_machines = exists $params->{'machines'} ? $params->{'machines'} : $next->{'machines'};
	my $machines = &subs::phone_ivr_machines_clean($raw_machines, $next);
	if (!exists $params->{'machines'} && exists $params->{'machine'}) {
		my $machine = defined $params->{'machine'} ? $params->{'machine'} : '';
		my $bluetooth = defined $params->{'bluetooth'} ? $params->{'bluetooth'} : '';
		$machine =~ s/^\s+|\s+$//g;
		$bluetooth =~ s/^\s+|\s+$//g;
		if (!length $machine) {
			# an older client clearing the scalar clears the list too; an empty
			# list must not fall back to the stale legacy row
			$machines = [];
		}
		elsif (@{$machines}) {
			$machines->[0]->{'key'} = $machine;
			$machines->[0]->{'bluetooth'} = $bluetooth if length $bluetooth;
			$machines->[0]->{'enabled'} = 1;
		}
		else {
			push @{$machines}, { key => $machine, bluetooth => $bluetooth, enabled => 1 };
		}
	}
	elsif (!exists $params->{'machines'} && exists $params->{'bluetooth'}) {
		my $bluetooth = defined $params->{'bluetooth'} ? $params->{'bluetooth'} : '';
		$bluetooth =~ s/^\s+|\s+$//g;
		$machines->[0]->{'bluetooth'} = $bluetooth if @{$machines} && length $bluetooth;
	}
	my $gateway_self = (-x './perl/sco/sco_helper') ? &phone_self_signatorial() : '';
	my @kept;
	foreach my $entry ( @{$machines} ) {
		my $key = $entry->{'key'} || '';
		$key = $gateway_self if $key eq 'local' && length $gateway_self;
		next unless length $key;
		my $known = ($gateway_self && $key eq $gateway_self)
			|| &subs::db_select('remote_machines', undef, { signatorial => $key })->hashes->[0]
			|| &subs::db_select('remote_machines', undef, { ip => $key })->hashes->[0]
			|| $key =~ /^[0-9a-f]{32}$/
			|| $key =~ /^[0-9a-fA-F.:]+$/;
		next unless $known;
		push @kept, { %{$entry}, key => $key };
		last if @kept >= 8;
	}
	my ($first) = grep { $_->{'enabled'} } @kept;
	$next->{'machines'} = \@kept;
	$next->{'machine'} = $first ? $first->{'key'} : '';
	$next->{'bluetooth'} = $first ? $first->{'bluetooth'} : '';
	my %voices = map { $_->{'value'} => 1 } &subs::say_voices();
	$next->{'voice'} = &subs::say_default_voice() unless $voices{ $next->{'voice'} };
	if (defined $next->{'machine'} && length $next->{'machine'}) {
		# a gateway may be a peer, this machine (which has no remote_machines row
		# for itself), or a peer another machine knows by its own key - the pane
		# only offers real ones, so the shape is enough to keep it
		my $machine = $next->{'machine'};
		my $self = (-x './perl/sco/sco_helper') ? &phone_self_signatorial() : '';
		my $known = ($self && $machine eq $self)
			|| &subs::db_select('remote_machines', undef, { signatorial => $machine })->hashes->[0]
			|| &subs::db_select('remote_machines', undef, { ip => $machine })->hashes->[0]
			|| $machine =~ /^[0-9a-f]{32}$/
			|| $machine =~ /^[0-9a-fA-F.:]+$/;
		$next->{'machine'} = $known ? $machine : '';
	}
	foreach my $key (qw(greeting prompt voicemail thanks)) {
		$next->{$key} = substr($next->{$key}, 0, 1000);
	}
	# a hold choice is '' (none), 'shuffle', or a track's path inside the
	# gateway's library; never a path out of it
	require JawnOS::Sco::Hold;
	$next->{'hold'} = &JawnOS::Sco::Hold::in_library($next->{'hold'});
	$next->{'hold'} = lc($next->{'hold'}) if lc($next->{'hold'}) eq 'shuffle';
	# the reception is the house's, not the device's: the phone turns it on and
	# the gateway machine plays it, so both read the same row
	# The recorded away greeting is not edited here: the greeting route names
	# ivr_away_greeting_file on its own, and an ordinary IVR save must leave the
	# file the person recorded alone.
	foreach my $key (qw(enabled machine route voice bluetooth greeting prompt voicemail thanks hold away away_greeting)) {
		&subs::setting_setter({ app => 'phone', setting => 'ivr_' . $key, value => $next->{$key}, device => 'all' });
	}
	&subs::setting_setter({ app => 'phone', setting => 'ivr_flows', value => encode_json($next->{'flows'}), device => 'all' });
	&subs::setting_setter({ app => 'phone', setting => 'ivr_flow_defs', value => encode_json($next->{'flow_defs'}), device => 'all' });
	&subs::setting_setter({ app => 'phone', setting => 'ivr_machines', value => encode_json($next->{'machines'}), device => 'all' });
	# Which service reads a screened call's words. It is a transcription role, not
	# a phone setting, so it lands in the same mail rows the Plat page edits; an
	# empty value clears the surface row and hands the call back to the shared
	# transcription choice.
	if (defined $params->{'transcription'}) {
		my $value = $params->{'transcription'};
		$value =~ s/^\s+|\s+$//g;
		$value = substr($value, 0, 200);
		&subs::setting_setter({ app => 'mail', setting => 'transcription_ivr', value => $value, device => 'all' });
	}
	$next->{'caller_warnings'} = \@caller_warnings;
	return $next;
}

# The Chat note a voicemail points at: the pane asks for the words by the uuid
# the kept index stored, never by a path or a number. The body is sealed with
# the house key, so this is the one place the Phone pane can read it.
sub phone_voicemail_transcript($uuid) {
	$uuid = defined $uuid ? $uuid : '';
	return { ok => 0, error => 'no transcript' }
		unless $uuid =~ /^[A-Za-z0-9_-]{1,80}$/;
	my $row = &subs::db_select('mailbox', undef, { uuid => $uuid })->hashes->[0];
	return { ok => 0, error => 'no transcript' } unless $row;
	my $text = eval { &subs::note_decrypter(&subs::suds_grabber(), $row->{'body'} || '', $row->{'ost'}) };
	$text = '' unless defined $text;
	return {
		ok => 1,
		uuid => $uuid,
		text => $text,
		timestamp => $row->{'timestamp'} || 0,
	};
}

# The machines the IVR pane can offer, online first. A machine is available when
# the mesh's own remote_machines row says it is connected; the pane shows the
# difference rather than hiding an offline choice the person may still want.
# This machine's own signatorial, read from the mirror beside the database. A
# gateway is usually the machine in front of you - the one with the adapter - and
# that machine has no remote_machines row for itself, so the pane would never
# offer it.
sub phone_self_signatorial {
	return $gb::phone_self_signatorial if defined $gb::phone_self_signatorial;
	my $sig = '';
	my $file = &subs::signatorial_identity_mirror();
	if ($file && -e $file) {
		if (open(my $fh, '<', $file)) {
			local $/;
			$sig = <$fh> // '';
			close $fh;
			$sig =~ s/\s+//g;
		}
	}
	$gb::phone_self_signatorial = ($sig =~ /^[0-9a-f]{32}$/) ? $sig : '';
	return $gb::phone_self_signatorial;
}

sub phone_ivr_machines {
	my @machines;
	# only a machine that can run the helper can be a gateway
	my $self = (-x './perl/sco/sco_helper') ? &phone_self_signatorial() : '';
	if ($self) {
		push @machines, {
			key         => $self,
			hostname    => &subs::machine_hostname() . ' (this machine)',
			ip          => '',
			connection  => 'active',
			available   => 1,
			device      => &subs::device_setter(),
			manager     => '',
			port        => '',
			signatorial => $self,
			server_time => '',
			local       => 1,
		};
	}
	foreach my $rm ( @{ &subs::db_select('remote_machines')->hashes } ) {
		next if $self && (($rm->{'signatorial'} || '') eq $self);
		next unless ref $rm eq 'HASH';
		my $key = $rm->{'signatorial'} || $rm->{'ip'} || '';
		next unless length $key;
		push @machines, {
			key         => $key,
			hostname    => $rm->{'hostname'} || $rm->{'ip'} || $key,
			ip          => $rm->{'ip'} || '',
			connection  => $rm->{'connection'} || 'inactive',
			available   => (($rm->{'connection'} || '') eq 'active') ? 1 : 0,
			device      => $rm->{'device'} || '',
			manager     => $rm->{'manager'} || '',
			port        => $rm->{'port'} || '',
			signatorial => $rm->{'signatorial'} || '',
			server_time => $rm->{'server_time'} || '',
		};
	}
	@machines = sort {
		($b->{'available'} <=> $a->{'available'})
			|| (lc($a->{'hostname'}) cmp lc($b->{'hostname'}))
	} @machines;
	return \@machines;
}

sub phone_ivr_machine($key) {
	return undef unless defined $key && length $key;
	my $self = (-x './perl/sco/sco_helper') ? &phone_self_signatorial() : '';
	if ($self && $key eq $self) {
		return {
			signatorial => $self,
			hostname => &subs::machine_hostname(),
			ip => '',
			connection => 'active',
			device => &subs::device_setter(),
			manager => '',
		};
	}
	return &subs::db_select('remote_machines', undef, { signatorial => $key })->hashes->[0]
		|| &subs::db_select('remote_machines', undef, { ip => $key })->hashes->[0];
}

# The ordered gateways the pane and the phone read: the saved list merged with
# the mesh's availability and the crew's `ivr` ability. That ability is a
# pre-filter; the phone's Bluetooth link and the gateway's live state are still
# the final gates (the app does those).
sub phone_ivr_candidates {
	eval { require './perl/crew.pl' } unless defined &crew::abilities || defined &crew::advert_get;
	my $settings = &phone_ivr_settings();
	my $catalog = &phone_ivr_machines();
	my %by_key = map { ($_->{'key'} || '') => $_ } @{$catalog};
	my $self = &phone_self_signatorial();
	my $now = eval { &subs::rightNow() } || int(time() * 1000);
	# The crew package defines its own can() (a job-capability check), so the
	# symbol check must be UNIVERSAL's, not crew->can.
	my $crew_pkg = 'crew';
	my (@out, $rank);
	foreach my $entry ( @{ $settings->{'machines'} || [] } ) {
		my $key = $entry->{'key'} || '';
		next unless length $key;
		my $row = $by_key{$key} || {
			key => $key, hostname => $key, ip => '', connection => 'inactive',
			available => 0, device => '', manager => '', signatorial => $key, local => 0,
		};
		my $advert;
		if (length $self && $key eq $self) {
			my $abilities = eval { &crew::abilities() };
			$advert = { abilities => $abilities, read_at => $now } if ref $abilities eq 'HASH';
		}
		else {
			# A feature check, not a hard dependency: an older crew has no
			# advert_get and simply leaves the machine unadvertised.
			my $advert_get = eval { UNIVERSAL::can($crew_pkg, 'advert_get') };
			$advert = $advert_get ? eval { $advert_get->($key) } : undef;
		}
		my $ivr = (ref $advert eq 'HASH' && ref $advert->{'abilities'}{'ivr'} eq 'HASH')
			? $advert->{'abilities'}{'ivr'} : {};
		my $available = $row->{'available'} ? 1 : 0;
		my $read_at = ref $advert eq 'HASH' ? ($advert->{'read_at'} || 0) : 0;
		push @out, {
			%{$row},
			key         => $key,
			enabled     => $entry->{'enabled'} ? 1 : 0,
			bluetooth   => (length($entry->{'bluetooth'} || '') ? $entry->{'bluetooth'} : ($ivr->{'bluetooth'} || '')),
			rank        => ++$rank,
			available   => $available,
			able        => ($available && $ivr->{'able'}) ? 1 : 0,
			audio       => $ivr->{'audio'} || '',
			armed       => $ivr->{'armed'} ? 1 : 0,
			listening   => $ivr->{'listening'} ? 1 : 0,
			advert_at   => $read_at,
			advert_age  => $read_at ? int(($now - $read_at) / 1000) : undef,
			load1       => ref $advert eq 'HASH' ? $advert->{'abilities'}{'load1'} : undef,
			ram_free_mb => ref $advert eq 'HASH' ? $advert->{'abilities'}{'ram_free_mb'} : undef,
		};
	}
	# The phone matches a gateway by its adapter name, and a blank name resolves to
	# the built-in jawn-gateway, so two enabled gateways on one name are a
	# configuration error: the phone answers on whichever it bonded first. Compare
	# the resolved name, trimmed and case-insensitively, the way the app reads it.
	my @names = map {
		$_->{'enabled'} ? do {
			my $name = lc($_->{'bluetooth'} || '');
			$name =~ s/^\s+//;
			$name =~ s/\s+$//;
			length($name) ? $name : 'jawn-gateway';
		} : undef
	} @out;
	my %shared;
	foreach my $name ( @names ) {
		next unless defined $name;
		$shared{$name}++;
	}
	foreach my $i ( 0 .. $#out ) {
		next unless defined $names[$i];
		next unless ($shared{$names[$i]} || 0) > 1;
		$out[$i]->{'bluetooth_conflict'} = 1;
		$out[$i]->{'bluetooth_conflict_count'} = $shared{$names[$i]};
	}
	return \@out;
}

# The caller's relationship by number, for the app's call screening. The house's
# phone names give the app; person_relationships gives the configuration word.
sub phone_relationships {
	my $names = &phone_names();
	my $relations = &subs::person_relationships();
	my %out;
	foreach my $number ( keys %{$names} ) {
		my $app = $names->{$number};
		my $rel = $relations->{$app} or next;
		$out{$number} = {
			app    => $app,
			value  => $rel->{'value'},
			rating => $rel->{'rating'},
		};
	}
	return \%out;
}

# A small square picture of a person for the app's call screen: the house's own
# image when there is one, downscaled once and kept beside the database, keyed by
# the source's name, size and mtime so a new picture makes a new thumbnail. The
# app shows its own logo when there is none, so nothing is drawn here for that.
sub phone_avatar_thumb($file) {
	return '' unless $file && -e $file;
	my $dir = &subs::database_dir() . '/.thumbs';
	mkdir $dir unless -d $dir;
	my @stat = stat($file);
	my $base = $file;
	$base =~ s{.*/}{};
	$base =~ s/[^A-Za-z0-9._-]+/-/g;
	my $thumb = $dir . '/' . $base . '-' . ($stat[7] || 0) . '-' . ($stat[9] || 0) . '.jpg';
	return $thumb if -e $thumb && -s $thumb > 0;
	my $covered = &subs::image_bridge_cover($file, 160, $thumb, 82);
	system('magick', $file, '-resize', '160x160^', '-gravity', 'center', '-extent', '160x160', '-quality', '82', $thumb) unless $covered;
	return (-e $thumb && -s $thumb > 0) ? $thumb : '';
}

# The person's picture as a data URI, for the one fetch the app makes: it hands
# the whole directory over at once, so an image per call would be a fetch the app
# (which may be ringing with no page up) cannot wait for.
sub phone_avatar_data($app) {
	my $settings = &subs::settings_grabber({ app => $app }) || {};
	return '' unless $settings->{'main_image'};
	my ($destination,$asset) = &subs::file_device_renamer({ file => $settings->{'main_image'}, app => $app, type => 'image' });
	my $thumb = &phone_avatar_thumb($destination . $asset);
	return '' unless $thumb;
	open(my $fh, '<', $thumb) or return '';
	binmode $fh;
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return '' unless defined $bytes && length $bytes;
	return 'data:image/jpeg;base64,' . encode_base64($bytes, '');
}

sub ticket_contact_clean($kind,$value) {
	return '' unless defined $value && length $value;
	if ($kind eq 'email') {
		$value = lc $value;
	}
	elsif ($kind eq 'phone') {
		$value =~ s/\D+//g;
		$value =~ s/^1//;
	}
	else {
		$value = &subs::unformat_name($value);
	}
	return $value;
}

# A request matches the blacklist when any one of its identifiers does.
sub ticket_blacklist_match($info) {
	my $name = &ticket_contact_clean('name', $info->{'name'});
	my $email = &ticket_contact_clean('email', $info->{'email'});
	my $phone = &ticket_contact_clean('phone', $info->{'phone'});
	foreach my $b ( @{&ticket_blacklist()} ) {
		next unless ref $b eq 'HASH';
		return 1 if $name && $name eq &ticket_contact_clean('name', $b->{'name'});
		return 1 if $email && $email eq &ticket_contact_clean('email', $b->{'email'});
		return 1 if $phone && $phone eq &ticket_contact_clean('phone', $b->{'phone'});
	}
	return 0;
}

# Is this requester already known to the house? The same rows the mailbox uses
# to name a thread: an email or a phone number kept on an app - the plain setting
# or a typed entry beside it (their work line, a second mailbox).
sub ticket_request_known($info) {
	my @known;
	my $email = &ticket_contact_clean('email', $info->{'email'});
	push @known, &subs::contact_apps('email', $email) if $email;
	my $phone = &ticket_contact_clean('phone', $info->{'phone'});
	push @known, &subs::contact_apps('phone', $phone) if $phone;
	@known = grep { defined $_ && length $_ } @known;
	my %seen;
	@known = grep { !$seen{$_}++ } @known;
	return \@known;
}

# The door's throttle: one request per browser tab at a time, and one per
# address per ten minutes. Over the line the form answers exactly as it does
# to a queued request, so the door never says who is on the list.
sub ticket_request_allowed($c) {
	my $browser_tab_id = $c->param('browser_tab_id') || '';
	if ($browser_tab_id) {
		my $open = &subs::db_query('select uuid from tickets where browser_tab_id=? and status=? and server_time > ? order by server_time desc limit 1', $browser_tab_id, 'request', &subs::rightNow() - 3600000)->hashes->[0];
		return 0 if $open && $open->{'uuid'};
	}
	my ($db) = &subs::database_grabber();
	return 1 unless $db;
	my $ip = $c->tx->remote_address;
	my $now = &subs::rightNow();
	my $seen = &subs::db_query('select server_time from cache where context=? and uuid=? order by server_time desc limit 1', 'ticket_request', $ip)->hashes->[0];
	return 0 if $seen->{'server_time'} && $seen->{'server_time'} > $now - 600000;
	&subs::db_query('delete from cache where context=? and uuid=?', 'ticket_request', $ip);
	&subs::db_query('insert into cache (uuid, context, app, server_time, timestamp) values (?,?,?,?,?)', $ip, 'ticket_request', 'box_office', $now, $now);
	return 1;
}

sub ticket_request_pending_html() {
	return '<h3>' . &subs::lang('home.request_received') . '</h3><p>' . &subs::lang('home.request_pending') . '</p>';
}

# What an approval mints: the box office's own mint, with the house's suds
# when a citizen is not the one pressing the button, and the requesting tab
# carried over so the waiting page can be let in.
sub ticket_request_mint($c, $request, $privilege, $warranty) {
	my $info = eval { return decode_json $request->{'information'} } || {};
	my $host = $c->req->url->base->host;
	my $local = &subs::local_domain();
	my $addresses = eval { &subs::device_lister(&subs::rightNow(), '')->[0]->{'address'} } || {};
	my $nic;
	foreach my $key ( sort keys %{$addresses} ) {
		next unless $addresses->{$key}->{'ip'};
		if ($addresses->{$key}->{'ip'} eq $host || $key eq $host) { $nic = $key; last; }
	}
	my $domain = &subs::config_reader()->{'domain'};
	$nic = $domain if !$nic && $domain && $addresses->{$domain};
	$nic = ( grep { $addresses->{$_}->{'ip'} } sort keys %{$addresses} )[0] unless $nic;
	my $suds = &subs::session_suds($c) || &subs::suds_grabber();
	return undef unless $nic && $suds;
	my $data = &qrcode_generator({
		timestamp => &subs::rightNow(),
		app => 'box_office',
		name => $request->{'name'},
		privilege => $privilege,
		project => $info->{'project'},
		host => (($local ne '' && ($host eq $local || $host eq '127.0.0.1')) ? $local : undef),
		nic => $nic,
		warranty => $warranty,
		keep_warranty => 1
	});
	$data->{'browser_tab_id'} = $request->{'browser_tab_id'};
	$data->{'information'} = $request->{'information'};
	$data->{'crest_uuid'} = $request->{'crest_uuid'} if $request->{'crest_uuid'};
	return $data;
}

sub ticket_request_notify($c, $request, $info) {
	my $who = $info->{'name'} || $info->{'email'} || 'Someone';
	my $awaiting = scalar @{ &subs::db_query('select uuid from tickets where status=?', 'request')->hashes };
	my (undef,$database) = &subs::database_grabber();
	&Websocket::send('tab', { type => 'ticket_request_arrival', count => $awaiting, message => $who . ' asks for a pass' });
	# an open box office refreshes itself; the visible test keeps a hidden window
	# from rebuilding under the user
	&Websocket::send('server', { console => &Websocket::console_command('boxOffice')});
	&notification_sender({ app => 'box_office', role => 'citizen', title => 'Pass Request', message => $who . ' asks for a pass', image => $gb::known_appts->{'box_office'}->{'icon'} }, $database);
}

sub ticket_peer_signatorial($c) {
	# The remote Go normally rides the stored peer session (a cookie) rather than
	# a fresh signature. That session already passed the peer gate; its
	# signatorial is the vouch. A freshly signed request is the fallback.
	if (($c->session('peer') || '') eq '1') {
		my $ssig = $c->session('peer_signatorial') || '';
		return $ssig if length $ssig;
	}
	my $sig = $c->param('signatorial') || '';
	return '' unless length $sig;
	my $rm = &subs::db_select('remote_machines', undef, { signatorial => $sig })->hashes->[0];
	return '' unless $rm && $rm->{'pubkey'};
	# Only a request that proves the pinned peer key may mint a peer ticket.
	# peer_verify memoises, so ticket_desk_allowed's check already covers this.
	return &subs::peer_verify($c, $rm) ? $sig : '';
}

# A ticket's redirect can name one local manager path to open after the pass
# is accepted: the per-window live view is reached that way. The value is a path
# only - never a scheme, a host or a protocol-relative `//` - so a crafted ticket
# cannot turn the box-office door into an open redirect. Both the mint and the
# redirect check it, because the URL is the visitor's to edit.
sub window_share_next_ok($value) {
	return 0 unless defined $value && length $value;
	return 0 unless length($value) <= 2048;
	return 0 if $value =~ /[\x00-\x20\x7f\\]/;
	return $value =~ m{\A/manager/(?![/\\])[A-Za-z0-9._~%/?=&:@+\-]*\z} ? 1 : 0;
}

sub qrcode_generator($params) {
	my $timestamp = $params->{'timestamp'} || &subs::rightNow();
	my $app = $params->{'app'};
	my $name = $params->{'name'};
	my $project = $params->{'project'};
	my $debriefer = $params->{'debriefer'};
	my $nic = $params->{'nic'};
	my $suds = $params->{'suds'};
	my $warranty = $params->{'warranty'};
	my $privilege = $params->{'privilege'};
	# A pass carries a rung the desk knows - blacklisted included: that is the
	# deny, and clamping it to a visitor would turn a refusal into an admission.
	# A missing or unknown name is never a promotion; the CLI and the approval
	# path name a rung directly, and the ticket routes whitelist it first.
	$privilege = 'visitor' unless defined $privilege && $privilege =~ /^(?:citizen|resident|guest|visitor|blacklisted)$/;
	my $peer_signatorial = $params->{'peer_signatorial'} || '';
	my $db = $params->{'db'};
	my $database = $params->{'database'};
	my $sql = $params->{'sql'};


	my $server_time = &subs::rightNow();
	unless ($db) {
		($db,$database,$sql) = &subs::database_grabber('new');
	}
	my $random_password = &subs::random_string_creator(40);
	my $sj = { ts => $timestamp, p => &subs::random_string_creator(25), uuid => &subs::random_string_creator(10) };

	my $secret_json = encode_json $sj;
	$suds = &subs::note_encrypter($sj->{'p'}, $suds);
	my $secret = &subs::note_encrypter($random_password, $secret_json);
	$secret = url_escape encode_base64($secret // '', '');

	my $uuid = $sj->{'uuid'};

	my $domain;
	if ($params->{'host'}) {
		# an app or self ticket names the local alias, which resolves to this
		# machine's loopback but keeps the wildcard certificate
		$domain = $params->{'host'};
	}
	elsif ($params->{'db'}) {
		$domain = '127.0.0.1';
	}
	else {
		# A caller that does not name a network device (the in-page invitation)
		# wants the house's own domain, which is the address a guest on another
		# machine can actually open.
		$nic = &subs::config_reader()->{'domain'} unless defined $nic && length $nic;
		$nic = &subs::local_domain() unless defined $nic && length $nic;
		if ($nic eq &subs::config_reader()->{'domain'}) {
			$domain = $nic;
		}
		else {
			my $x = &subs::device_lister($timestamp, '')->[0]->{'address'};
			$domain = $x->{$nic}->{'ip'};
		}
	}
	my $port = $ENV{PORT_AHOY};
	if ($device eq 'server') {
		$port = 443;
	}
	my $url = 'https://' . $domain . ':' . $ENV{'PORT_DOCK'} . '/box_office/' . $sj->{'uuid'} . '?s=' . $secret;
	# A caller may ask the pass to land on one local manager path (the shared
	# window viewer). A value that is not a plain /manager/ path is dropped, so a
	# ticket URL never carries an open redirect.
	my $next = $params->{'next'} || '';
	$url .= (($url =~ /\?/) ? '&' : '?') . 'next=' . url_escape($next)
		if &window_share_next_ok($next);
	$warranty = $warranty || &subs::setting_grabber({ app => 'box_office', setting => 'warranty' });
	# the issue form's warranty box is a choice about this ticket, not a new
	# house default; a request minted in the background must not move it
	unless ($params->{'db'} || $params->{'keep_warranty'}) {
		&subs::setting_setter({ app => 'box_office', setting => 'warranty', value => $warranty });
	}
	# "forever" is the apps' warranty: a far-future epoch no expiry check or
	# sweep will ever pass, so a ticket baked into an app never expires
	$warranty = (($warranty || '') =~ /^\s*forever\s*$/i) ? &subs::forever_warranty() : &subs::ago_calc($warranty,$timestamp);
	my $duration = $warranty - $timestamp;

	# The pass's url column is the ticket; the QR is a convenience drawn from it.
	# A phone runtime without qrencode used to write 'data:image/png;base64,' +
	# an empty body (a 22-byte "image") and the desk showed a blank thumbnail.
	# Now a failed encode stores '' and the pass still mints - see
	# markup.html.ep's <% if ($t->{'image'}) %> guard.
	# $url is handed over as a list: backticks would re-parse the shell-quoted
	# secret, and a ';' or '$' in it would run there.
	my $image = '';
	{
		my $qr = &qrencode_png($url);
		$image = 'data:image/png;base64,' . encode_base64($qr, '')
			if defined $qr && length $qr && substr($qr, 0, 4) eq "\x89PNG";
	}
	unless (length $image) {
		print STDERR "box_office: qrencode produced no PNG (is qrencode installed?); "
			. "pass " . $sj->{'uuid'} . " minted without a QR image\n";
	}
	my $data = {
		timestamp => $timestamp,
		uuid => $sj->{'uuid'},
		warranty => $warranty,
		url => $url,
		server_time => $server_time,
		name => $name,
		image => $image,
		privilege => $privilege,
		verification => $secret,
		status => 'active',
		duration => $duration,
		app => $app,
		password => $random_password,
		port => $ENV{PORT_AHOY},
		ip => $domain,
		secret => $secret,
		nic => $nic,
		project => $project,
		suds => $suds,
		debriefer => $debriefer
	};
	$data->{'peer_signatorial'} = $peer_signatorial if length $peer_signatorial;
	return $data;
}

# Does a ticket row's stored image hold a real PNG? The updater repairs a row
# only when it does not - a good QR is never rewritten. File-private: a `sub` at
# column 0 is a Manager helper by contract (and the name index must list it), and
# this is reachable only from the updater below, so it is a lexical.
my $ticket_image_is_png = sub ($image) {
	return 0 unless defined $image && length $image;
	return 0 unless $image =~ m{^data:image/png;base64,([A-Za-z0-9+/=]+)$};
	my $head = decode_base64(substr($1, 0, 8));
	return (length $head >= 4 && substr($head, 0, 4) eq "\x89PNG") ? 1 : 0;
};

sub qrcode_updater($c) {
	my ($db,$database,$sql) = &subs::database_grabber();
	my $timestamp = $c->param('timestamp');
	my $q = &subs::db_query('select * from tickets');
	my $tickets = $q->hashes;
	my $level_one_q = &subs::db_query('select timestamp from security where level=1 order by timestamp DESC limit 1');
	my $level_one = $level_one_q->hashes;

	foreach my $t ( @{$tickets} ) {
		# a request (or anything else that was never minted) has no secret to
		# re-encrypt; decoding its empty one used to die and take the whole
		# box office down with it
		next unless $t->{'secret'} && $t->{'password'};
		my $secretive = $t->{'secret'};
		# Decode in Perl: this row can arrive over the sync rail, and a shell
		# would expand $(...) inside the quotes before anything checks it.
		my $ver = url_unescape decode_base64($secretive // '');
		my $ts = &subs::note_decrypter($t->{'password'},$ver);

		my $sj = decode_json $ts;
		my $secret_json = encode_json $sj;
		my $secret = &subs::note_encrypter($t->{'password'}, $secret_json);
		$secret = url_escape encode_base64($secret // '', '');
		my $x = &subs::device_lister($timestamp, '')->[0]->{'address'};
		# A pass minted where qrencode was missing holds a blank image; its link is
		# the credential and the QR is how it is shown, so repair it here, on the
		# visit that reads the desk, rather than only when the row's port or key
		# age happens to ask for a re-encrypt. A good QR is never rewritten.
		if (defined $t->{'uuid'} && !$ticket_image_is_png->($t->{'image'})) {
			my $ip = (ref $x eq 'HASH' && $t->{'nic'} && $x->{$t->{'nic'}}) ? $x->{$t->{'nic'}}->{'ip'} : '';
			my $url = 'https://' . $ip . ':' . $ENV{'PORT_DOCK'} . '/box_office/' . $t->{'uuid'} . '?s=' . $secret;
			my $qr = &qrencode_png($url);
			if (defined $qr && length $qr && substr($qr, 0, 4) eq "\x89PNG") {
				&subs::db_update('tickets', {
					image => 'data:image/png;base64,' . encode_base64($qr, ''),
					server_time => &subs::rightNow()
				}, { uuid => $t->{'uuid'} });
			}
		}
		if ( $t->{'port'} ne $ENV{PORT_AHOY} || $level_one->[0]->{'timestamp'} >= $t->{'server_time'}) {
		#	$sj->{'ts'} = &subs::rightNow();
			&subs::db_update('tickets', {
				ip => $x->{$t->{'nic'}}->{'ip'},
				# the repair above owns the image; this write never touches it
				port => $ENV{PORT_AHOY},
				server_time => &subs::rightNow(),
			#	secret => $secret,
			},
			{ uuid => $t->{'uuid'} });
		}
	}
}

sub random_word_grabber($times) {
	$times = $times || 2;
	my ($db,$database,$sql) = &subs::database_grabber();

	my $sentence;
	for (my $t = 0; $t < $times; $t++) {
		my $labour = '%';
		foreach my $n ( 0..3 ) {
			my $r1 = &subs::random_string_creator(100);
			$r1 =~ s/[^0-9]//gi;

			my @r2 = split "", $r1;

			$labour .= $r2[0] . '%';
		}
		$labour .= '%';
		my $query = &subs::db_query('select app from appointments order by random() LIMIT 50');
		my $apps = $query->hashes;
		my @words;
		foreach my $a ( @{$apps} ) {

			my @split = shuffle split '_', $a->{'app'};
			foreach my $sp ( @split ) {
				push @words,$sp if $sp !~ /[^a-zA-z]/;
			}
		}
		@words = shuffle @words;
		$sentence .= $words[rand(50)];
		$sentence .= ' ' if $times > 1;
	}
	return $sentence;
};

# qrencode writes a PNG to stdout. The URL carries a secret and may contain any
# character a query string allows, so the program gets it as one argv word, never
# through a shell.
sub qrencode_png {
	my ($url) = @_;
	return '' unless defined $url && length $url;
	my $png = '';
	my $ok = open(my $fh, '-|', 'qrencode', '-o', '-', $url);
	return '' unless $ok;
	{
		local $/;
		$png = <$fh> // '';
	}
	close $fh;
	return $png;
}

1;
