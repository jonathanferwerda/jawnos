package Manager;
use strict;
use warnings;
no warnings 'uninitialized';
use feature 'signatures';

use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode);
use Cwd ();
use File::Path ();
use File::Spec ();
use POSIX ();
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use MIME::Base64 ();

# One route, two roles. A browser opens it on this machine (session-cookie
# authenticated) and sends hello/PCM; the source manager opens it on each
# enabled remote with `peer=1&signatorial=...` and the peer signature, and the
# remote turns the PCM into sound. The gate exempts this path (hooks.pl); each
# role checks its caller here.
# ---- remote video: a separate websocket -----------------------------------
#
# The source window draws its #video into a canvas and sends JPEG/WebP frames
# with a 16-byte header (magic, media time, sequence). This window's manager
# forwards each frame to every peer it was told about; a peer's ws worker hands
# them to the receiver overlay its browser opened. Both sockets on a peer use
# ws_port, which is one worker, so the relay is in-process. The source socket is
# on the main port, exactly like the audio tap's.
my %music_video_receivers;
my %music_video_streams;

# ---- the native run's record ------------------------------------------------
#
# The native picture is a loopback StreamSink the shell dials itself. The page
# and the shell are separate processes (and may even be separate users), so the
# port cannot be trusted from a bridge message: the Music route mints a
# per-run token, writes a 0600 record under ~/.president/music_native, and the
# shell reads that record before it creates a window or dials anything. The
# token is a bearer capability for this one run, so only the native stream and
# state replies carry it; a non-native reply never does.
our $music_native_record_route = '/manager/music/video/mse';
our $music_native_record_ttl = 120;
my $music_native_token_re = qr/\A[A-Za-z0-9_-]{32,64}\z/;

sub music_native_token {
	require Crypt::PRNG;
	return unpack('H*', Crypt::PRNG::random_bytes(32));
}

sub music_native_record_dir {
	my $dir = &subs::home('~/.president/music_native');
	return '' unless defined $dir && length $dir;
	return $dir;
}

sub music_native_record_body {
	my ($port, $stream) = @_;
	return {
		v      => 1,
		port   => 0 + $port,
		stream => "$stream",
		exp    => time() + $music_native_record_ttl,
		route  => $music_native_record_route,
	};
}

sub music_native_record_remove {
	my ($token) = @_;
	return unless defined $token && $token =~ $music_native_token_re;
	my $dir = music_native_record_dir();
	return unless length $dir;
	my $path = File::Spec->catfile($dir, "$token.json");
	my @st = lstat($path);
	return unless @st;
	# Never unlink through a directory or a device; a stray symlink may itself
	# be removed (unlink does not follow it), which is the safe revocation.
	return unless -f _ || -l _;
	unlink $path;
	return;
}

# Create the directory and a new record. The native run must fail closed if the
# record cannot be written: a stream without `native_token` is refused by the
# shell, so the page falls back to MSE rather than showing an unauthenticated
# window. A final directory or file symlink is refused.
sub music_native_record_write {
	my ($token, $port, $stream) = @_;
	return 0 unless defined $token && $token =~ $music_native_token_re;
	return 0 unless defined $port && $port =~ /\A\d+\z/ && $port > 0 && $port < 65536;
	return 0 unless defined $stream && !ref $stream && length $stream;
	my $dir = music_native_record_dir();
	return 0 unless length $dir;
	my @dst = lstat($dir);
	if (@dst) {
		return 0 if -l _ || !-d _;
	}
	else {
		eval { File::Path::make_path($dir, { mode => 0700 }); };
		return 0 if $@;
	}
	@dst = lstat($dir);
	return 0 unless @dst && -d _ && !-l _;
	chmod 0700, $dir;
	my $path = File::Spec->catfile($dir, "$token.json");
	my $flags = O_WRONLY | O_CREAT | O_EXCL;
	$flags |= Fcntl::O_NOFOLLOW() if defined &Fcntl::O_NOFOLLOW;
	my $fh;
	return 0 unless sysopen($fh, $path, $flags, 0600);
	chmod 0600, $path;
	my $body = encode_json(music_native_record_body($port, $stream));
	my $ok = print {$fh} $body;
	$ok = 0 unless close $fh;
	unless ($ok) { unlink $path; return 0; }
	return 1;
}

# A live state heartbeat extends the same record's expiry. It never creates a
# missing record: removal is the revocation, and a lost/expired file must not be
# resurrected by a poll.
sub music_native_record_touch {
	my ($token, $port, $stream) = @_;
	return 0 unless defined $token && $token =~ $music_native_token_re;
	return 0 unless defined $port && $port =~ /\A\d+\z/ && $port > 0 && $port < 65536;
	return 0 unless defined $stream && !ref $stream && length $stream;
	my $dir = music_native_record_dir();
	return 0 unless length $dir;
	my @dst = lstat($dir);
	return 0 unless @dst && -d _ && !-l _;
	my $path = File::Spec->catfile($dir, "$token.json");
	my @st = lstat($path);
	return 0 unless @st && -f _ && !-l _;
	my $tmp = $path . '.tmp.' . $$ . '.' . int(rand(1_000_000));
	my $flags = O_WRONLY | O_CREAT | O_EXCL;
	$flags |= Fcntl::O_NOFOLLOW() if defined &Fcntl::O_NOFOLLOW;
	my $fh;
	return 0 unless sysopen($fh, $tmp, $flags, 0600);
	chmod 0600, $tmp;
	my $body = encode_json(music_native_record_body($port, $stream));
	my $ok = print {$fh} $body;
	$ok = 0 unless close $fh;
	unless ($ok) { unlink $tmp; return 0; }
	unless (rename $tmp, $path) { unlink $tmp; return 0; }
	return 1;
}

Manager::app->routes->websocket('/manager/music/video' => sub ($c) {
	if ($c->param('peer')) {
		my $signatorial = $c->param('signatorial');
		my $rm = ($signatorial ? &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0] : undef);
		unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm)) { $c->rendered(403); return; }
		my $id = $c->param('stream') || &subs::random_string_creator(20);
		my $st = { id => $id, tx => $c->tx, info => {}, open => 0 };
		$c->on(text => sub {
			my ($c, $msg) = @_;
			my $d = eval { decode_json $msg } || {};
			my $type = $d->{'type'} || '';
			if ($type eq 'hello') {
				$st->{'info'} = $d;
				$st->{'open'} = 1;
				$music_video_streams{$id} = $st;
				my $open_info = {
					stream => $id,
					title => ($d->{'title'} || ''),
					source => ($d->{'source'} || ''),
					width => ($d->{'width'} || 0),
					height => ($d->{'height'} || 0),
					fps => ($d->{'fps'} || 24),
					format => ($d->{'format'} || ''),
					ws_port => ($d->{'ws_port'} || ''),
					engine => ($d->{'engine'} ? 1 : 0),
					enhance => ($d->{'enhance'} || {}),
					delay_ms => ($d->{'delay_ms'} || 100)
				};
				$st->{'open_info'} = $open_info;
				&music_video_receiver_command($id, $open_info, 1);
				# a lost push (or a tab that was still loading) gets one more try;
				# once the receiver socket is here the timer does nothing
				Mojo::IOLoop->timer(4 => sub {
					return unless $st->{'open'};
					return if $music_video_receivers{$id} && keys %{$music_video_receivers{$id}};
					&music_video_receiver_command($id, $open_info, 1);
				});
				# a reconnecting source may find the screen already open
				if ($music_video_receivers{$id} && keys %{$music_video_receivers{$id}}) {
					eval { $c->tx->send({text => encode_json({ type => 'receiver', ready => 1 })}); };
				}
			}
			elsif ($type eq 'control') {
				# pause, resume, seek and the subtitle line ride the same socket as
				# the frames; the overlay needs them in order with the picture
				my $json = encode_json($d);
				foreach my $tx ( values %{ $music_video_receivers{$id} || {} } ) {
					next unless $tx && $tx->is_websocket;
					eval { $tx->send({text => $json}); };
				}
				if (($d->{'action'} || '') eq 'stop') {
					&music_video_receiver_command($id, {}, 0);
					$st->{'open'} = 0;
				}
			}
		});
		$c->on(binary => sub {
			my ($c, $msg) = @_;
			return unless $st->{'open'};
			foreach my $tx ( values %{ $music_video_receivers{$id} || {} } ) {
				next unless $tx && $tx->is_websocket;
				next if length($tx->{write} // '') > 2_000_000;
				eval { $tx->send({binary => $msg}); };
			}
		});
		$c->on(finish => sub {
			&music_video_receiver_command($id, {}, 0) if $st->{'open'};
			delete $music_video_receivers{$id};
			delete $music_video_streams{$id};
		});
		return;
	}

	if ($c->param('local')) {
		unless ($c->session('authentication') eq 'approved') { $c->rendered(403); return; }
		my $id = $c->param('stream') || '';
		return unless length $id;
		my $tx = $c->tx;
		$music_video_receivers{$id}->{$tx} = $tx;
		# tell the source a screen is actually listening; until then it does not
		# spend the link on frames nobody is showing
		if (my $peer = $music_video_streams{$id}) {
			if ($peer->{'tx'} && $peer->{'tx'}->is_websocket) {
				eval { $peer->{'tx'}->send({text => encode_json({ type => 'receiver', ready => 1 })}); };
			}
		}
		$c->on(finish => sub {
			delete $music_video_receivers{$id}->{$tx};
			if (!$music_video_receivers{$id} || !keys %{$music_video_receivers{$id}}) {
				delete $music_video_receivers{$id};
				if (my $peer = $music_video_streams{$id}) {
					if ($peer->{'tx'} && $peer->{'tx'}->is_websocket) {
						eval { $peer->{'tx'}->send({text => encode_json({ type => 'receiver', ready => 0 })}); };
					}
				}
			}
		});
		return;
	}

	unless ($c->session('authentication') eq 'approved') { $c->rendered(403); return; }
	my $st = { role => 'source', clients => {}, stream => &subs::random_string_creator(20), hello => {} };

	# The engine's broadcast sink is an alternative to the pump, chosen by the
	# `video` setting. The MSE route starts the run and plans that sink; this
	# socket dials its loopback port and relays the same frames the pump would
	# have rendered. The pump stays the fallback, and the two never run together.
	my $engine_wanted = (defined &music_video_engine_remote && &music_video_engine_remote()) ? 1 : 0;
	my ($relay_poll, $relay_open, $relay_fallback, $relay_ensure, $relay_restart);

	$relay_fallback = sub {
		my ($gen) = @_;
		return unless $engine_wanted;
		return unless $gen == ($st->{'engine_gen'} || 0);
		return unless $st->{'want'} && keys %{ $st->{'want'} };
		return unless $st->{'browser'} && $st->{'browser'}->tx->is_websocket;
		&music_video_pump_sync($st, $st->{'reported_time'} || 0, ($st->{'playing_hint'} ? 1 : 0));
	};

	$relay_open = sub {
		my ($gen, $port) = @_;
		return if $st->{'engine_relay'} || !$port;
		return unless $gen == ($st->{'engine_gen'} || 0);
		Mojo::IOLoop->client({host => '127.0.0.1', port => $port}, sub {
			my ($loop, $err, $stream) = @_;
			if ($err || !$stream) {
				$relay_fallback->($gen);
				return;
			}
			# A seek or a close may have won the race before the dial returned.
			if ($gen != ($st->{'engine_gen'} || 0) || $st->{'engine_relay'}) {
				eval { $stream->close; };
				return;
			}
			$st->{'engine_relay'} = $stream;
			$st->{'engine_buffer'} = '';
			# Two producers would double every frame: the dial is the picture now.
			&music_video_pump_stop($st);
			$stream->on(read => sub {
				my ($stream, $bytes) = @_;
				return unless $st->{'engine_relay'} && $st->{'engine_relay'} == $stream;
				$st->{'engine_buffer'} .= $bytes;
				my ($frames, $rest, $error) = studio_video_frames($st->{'engine_buffer'});
				$st->{'engine_buffer'} = $rest;
				# Paused keeps the last frame on the peers' screens. The stream is
				# still framed so a resume cannot land mid-frame, but no frame is
				# forwarded until it resumes.
				unless ($st->{'engine_paused'}) {
					for my $frame (@$frames) { &music_video_program_forward($st, $frame); }
				}
				if (defined $error) {
					# A seek restarts the engine, so an error is often a run in
					# flight, not a lost picture: ask for the new sink first.
					&music_video_engine_relay_stop($st);
					$relay_ensure->();
				}
			});
			$stream->on(close => sub {
				return unless $st->{'engine_relay'} && $st->{'engine_relay'} == $stream;
				$st->{'engine_relay'} = undef;
				delete $st->{'engine_buffer'};
				# The engine may be rebinding after a seek. Re-poll, and let the
				# poll's own window decide whether the pump is the fallback.
				&music_video_engine_relay_stop($st);
				$relay_ensure->();
			});
		});
	};

	$relay_poll = sub {
		my ($gen, $tries) = @_;
		unless ($gen == ($st->{'engine_gen'} || 0)) { delete $st->{'engine_polling'}; return; }
		unless ($st->{'want'} && keys %{ $st->{'want'} }) { delete $st->{'engine_polling'}; return; }
		unless ($st->{'browser'} && $st->{'browser'}->tx->is_websocket) { delete $st->{'engine_polling'}; return; }
		if ($st->{'engine_relay'}) { delete $st->{'engine_polling'}; return; }
		eval { require JawnOS::Video::Engine; };
		my $status = eval { &JawnOS::Video::Engine::video_engine_status() };
		my $port = &studio_video_broadcast_port($status);
		# Only a Music run's sink is ours: a Studio broadcast has no stream
		# sink, and its picture must never reach the Music peers.
		$port = 0 unless $port && &studio_video_has_stream_sink($status);
		if ($port) { delete $st->{'engine_polling'}; $relay_open->($gen, $port); return; }
		if ($tries >= $Manager::studio_video_poll_tries) {
			# No broadcast appeared in the window the MSE route allows: the pump
			# takes the peers, exactly as it did before the setting existed.
			delete $st->{'engine_polling'};
			$relay_fallback->($gen);
			return;
		}
		Mojo::IOLoop->timer($Manager::studio_video_poll_delay => sub { $relay_poll->($gen, $tries + 1) });
	};

	$relay_ensure = sub {
		return unless $engine_wanted;
		return if $st->{'engine_relay'} || $st->{'engine_polling'} || $st->{'pump_pid'};
		return unless $st->{'want'} && keys %{ $st->{'want'} };
		$st->{'engine_polling'} = 1;
		$relay_poll->(($st->{'engine_gen'} || 0), 0);
	};

	$relay_restart = sub {
		&music_video_engine_relay_stop($st);
		# A paused seek stays paused, as the pump's seek does.
		$st->{'engine_paused'} = 1 unless $st->{'playing_hint'};
		if ($st->{'pump_pid'}) {
			# The fallback is this mode's producer; move it to the new time.
			&music_video_pump_start($st, $st->{'reported_time'} || 0);
			&music_video_pump_pause($st) unless $st->{'playing_hint'};
			return;
		}
		$relay_ensure->();
	};

	if ($engine_wanted) {
		# One window every 2 s: measure the peers and step the shared encoder.
		$st->{'quality_timer'} = Mojo::IOLoop->recurring(2 => sub { &music_video_quality_tick($st); });
	}

	$c->on(text => sub {
		my ($c, $msg) = @_;
		my $d = eval { decode_json $msg } || {};
		my $type = $d->{'type'} || '';
		if ($type eq 'hello') {
			$st->{'hello'} = $d;
			$st->{'browser'} = $c;
			$st->{'file'} = $d->{'file'} || '';
			my $r = $d->{'rate'} || 1;
			$st->{'rate'} = ($r =~ /^\d+(?:\.\d+)?$/ && $r >= 0.25 && $r <= 4) ? $r : 1;
			$st->{'playing_hint'} = ($d->{'playing'} // 1) ? 1 : 0;
			&music_video_source_sync_outputs($c, $st, $d->{'outputs'} || [], $d->{'caps'});
			eval { $c->tx->send({text => encode_json({ type => 'stream', stream => $st->{'stream' } })}); };
			if ($engine_wanted) {
				my $time = $d->{'time'};
				$time = 0 unless defined $time && $time =~ /^\d+(?:\.\d+)?$/;
				$st->{'reported_time'} = $time;
				$relay_ensure->();
			}
			else { &music_video_pump_sync($st, $d->{'time'}, (($d->{'playing'} // 1) ? 1 : 0)); }
		}
		elsif ($type eq 'outputs') {
			&music_video_source_sync_outputs($c, $st, $d->{'outputs'} || [], $d->{'caps'});
			my $n = scalar keys %{ $st->{'want'} || {} };
			if (!$n) { &music_video_pump_stop($st); &music_video_engine_relay_stop($st); }
			elsif ($engine_wanted) { $relay_ensure->(); }
			elsif ($st->{'file'} && !$st->{'pump_pid'}) { &music_video_pump_sync($st, $st->{'reported_time'} || 0, 1); }
		}
		elsif ($type eq 'control') {
			my $action = $d->{'action'} || '';
			if ($action eq 'delay' && $d->{'key'}) {
				# a measured lip-sync correction; only that peer's picture waits
				my $cl = $st->{'clients'}->{$d->{'key'}};
				if ($cl && $cl->{'up'} && $cl->{'tx'}) {
					eval { $cl->{'tx'}->send({text => encode_json($d)}); };
				}
				return;
			}
			if ($action eq 'state') {
				my $r = $d->{'rate'} || 1;
				my $rate = ($r =~ /^\d+(?:\.\d+)?$/ && $r >= 0.25 && $r <= 4) ? $r : 1;
				my $rate_changed = (($st->{'rate'} || 1) != $rate);
				$st->{'rate'} = $rate;
				$st->{'playing_hint'} = $d->{'playing'} ? 1 : 0;
				if ($engine_wanted) {
					# The engine owns the frame rate now; only the pause state and
					# the fallback pump are ours to move.
					if ($st->{'playing_hint'}) {
						delete $st->{'engine_paused'};
						if ($st->{'pump_pid'}) { &music_video_pump_sync($st, $d->{'time'}, 1); }
						else { $relay_ensure->(); }
					}
					else { $st->{'engine_paused'} = 1; &music_video_pump_pause($st); }
					return;
				}
				if ($rate_changed) { &music_video_pump_start($st, $d->{'time'} || 0); }
				else { &music_video_pump_sync($st, $d->{'time'}, ($d->{'playing'} ? 1 : 0)); }
				return;
			}
			if ($action eq 'seek') {
				$st->{'reported_time'} = $d->{'time'} || 0;
				if ($engine_wanted) { $relay_restart->(); }
				else {
					&music_video_pump_start($st, $st->{'reported_time'});
					&music_video_pump_pause($st) unless $st->{'playing_hint'};
				}
			}
			elsif ($action eq 'pause') {
				$st->{'playing_hint'} = 0;
				$st->{'engine_paused'} = 1 if $engine_wanted;
				&music_video_pump_pause($st);
			}
			elsif ($action eq 'resume') {
				$st->{'playing_hint'} = 1;
				$st->{'reported_time'} = $d->{'time'} || 0;
				if ($engine_wanted) {
					delete $st->{'engine_paused'};
					&music_video_pump_resume($st);
					$relay_ensure->();
				}
				elsif ($st->{'pump_pid'}) { &music_video_pump_resume($st); }
				else { &music_video_pump_start($st, $st->{'reported_time'}); }
			}
			&music_video_source_forward($st, $d);
			&music_video_source_close($st) if ($action eq 'stop');
		}
	});
	$c->on(binary => sub {
		my ($c, $msg) = @_;
		foreach my $key (keys %{$st->{'clients'}}) {
			&music_video_peer_frame($st->{'clients'}->{$key}, $msg);
		}
	});
	$c->on(finish => sub { &music_video_source_close($st); });
});

# The sinks one Music engine run plans. The stream sink is the local MSE
# picture; the broadcast sink is added only when the Video section's producer
# choice asks for the engine, and it speaks MJPEG because that is the shape
# the remote receiver already draws. With the setting off this is the plan it
# has always been.
sub music_video_plan_sinks {
	my @sinks = ( { kind => 'stream', port => 0, format => 'fmp4' } );
	if (defined &music_video_engine_remote && &music_video_engine_remote()) {
		# Start the broadcast where the ladder already is rather than at the
		# default, so a seek or a re-plan does not send a burst at high first.
		my $tier = &music_video_quality_current_tier();
		push @sinks, {
			kind => 'broadcast',
			port => 0,
			format => 'mjpeg',
			profile => $tier->{'name'},
			quality => $tier->{'q'},
			height => $tier->{'height'},
		};
	}
	return \@sinks;
}

# ---- Music video: the audio engine as the master clock ----------------------
#
# An engine-primary track normally travels as one muxed fMP4: picture and
# sound share one element and its A/V sync. When the person picks the audio
# engine, jawnos-audio plays the sound instead. Its transport position is the
# master clock the video supervisor already feeds to the worker (perl/Video.pl
# feed_clock), so this route asks the stream sink for a video-only program
# (`mux_audio` false ) and drives the transport: start at the playhead, seek with
# the picture, stop on pause/stop, and follow the player's level through the
# clips' channel fader. The engine's transport `gain` is the CLICK trim, not the
# music level, so the transport always starts silent and the player's level moves
# Studio channel 1 with a `param`. The engine reads 16-bit WAV, so the source's
# audio is extracted once into a left and a right mono clip (panned hard, which
# reconstructs the stereo pair) and cached by path, size and mtime.
sub music_video_audio_master_rate { return 48_000 }

# The cache paths for a source's extracted audio, and whether both halves are
# already there. Extraction itself is a background child (below) so a first
# play does not block the worker.
sub music_video_audio_master_paths {
	my ($path) = @_;
	return (undef, undef, 'the video source has no path')
		unless defined $path && !ref $path && length $path && -f $path;
	require Digest::SHA;
	my @st = stat($path);
	return (undef, undef, 'the video source cannot be read') unless @st;
	my $home = $ENV{'HOME'} || '.';
	my $dir = "$home/.president/music_audio";
	unless (-d $dir) {
		File::Path::make_path($dir);
	}
	my $key = Digest::SHA::sha1_hex(join("\0", $path, $st[7] // 0, $st[9] // 0));
	my $rate = music_video_audio_master_rate();
	return ("$dir/$key-L-$rate.wav", "$dir/$key-R-$rate.wav", undef);
}

sub music_video_audio_master_cached {
	my ($path) = @_;
	my ($left, $right, $why) = music_video_audio_master_paths($path);
	return (undef, undef, $why) if defined $why;
	return (undef, undef, 'the source audio is not extracted yet')
		unless -s $left && -s $right;
	return ($left, $right, undef);
}

# The longest a single extraction may run, plus grace. The child's own `timeout`
# stops ffmpeg at 300 s, so a marker or temp file older than this cannot belong
# to a live extraction and is reclaimed. Without this an abandoned temp sat for
# good: the wrapper was signalled, its ffmpeg grandchild kept writing, and no
# rename or unlink ever ran.
our $music_video_audio_extract_max_age = 360;

# Signal an extraction by its process group first, then by pid alone. The child
# calls setpgid(0, 0), so `-$pid` reaches the `timeout`/`ffmpeg` grandchild a
# plain pid signal would leave running. Mirrors perl/Video.pl's signal_engine.
sub music_video_audio_extract_signal {
	my ($sig, $pid) = @_;
	return 0 unless defined $sig && defined $pid
		&& $pid =~ /\A[0-9]+\z/ && $pid > 0;
	my $sent = kill $sig, -$pid;
	$sent = kill $sig, $pid unless $sent;
	return $sent;
}

# One extraction per cache key. A reconnect or a second Music window would
# otherwise fork a second full-length decode of the same track.
sub music_video_audio_extract_marker {
	my ($left) = @_;
	return "$left.extracting";
}

# True when no live extraction owns `$marker`: it is gone, malformed, older than
# the bound, or names a pid that no longer exists. An empty marker younger than
# a few seconds is the claim between `sysopen` and the parent writing the pid.
sub music_video_audio_extract_marker_stale {
	my ($marker) = @_;
	my @st = stat($marker);
	return 1 unless @st;
	my $age = time - ($st[9] // 0);
	return 1 if $age > $music_video_audio_extract_max_age;
	open(my $fh, '<', $marker) or return 1;
	my $line = <$fh>;
	close $fh;
	my ($pid) = (defined $line && $line =~ /\A\s*([0-9]+)/) ? ($1) : ();
	return $age > 5 ? 1 : 0 unless defined $pid && $pid > 0;
	return 0 if $pid == $$;
	# The extraction group is the wrapper's pid (setpgid). Any member still
	# alive keeps the key claimed, even if the wrapper itself has gone.
	return 0 if kill(0, -$pid);
	return kill(0, $pid) ? 0 : 1;
}

# Remove temp WAVs an interrupted extraction left behind. Only the
# `<final>.wav.<pid>` shape the child writes is touched, and only when it is
# older than the bound above, so a live decode is never disturbed.
sub music_video_audio_extract_sweep {
	my ($dir) = @_;
	return 0 unless defined $dir && length $dir && -d $dir;
	opendir(my $dh, $dir) or return 0;
	my $now = time;
	my $removed = 0;
	for my $name (readdir($dh)) {
		next unless $name =~ /\.wav\.[0-9]+\z/;
		my $file = "$dir/$name";
		my @st = stat($file);
		next unless @st && -f _;
		next unless $now - ($st[9] // 0) > $music_video_audio_extract_max_age;
		$removed++ if unlink($file);
	}
	closedir($dh);
	return $removed;
}

# Start the extraction in a child and return its pid. The child writes two temp
# files and renames them, so a reader never sees half a WAV; the route polls the
# pid and starts the transport only when the child exits 0. A cached extraction
# returns no pid and the paths. One extraction per key runs at a time; a second
# caller is told to fall back to the muxed stream rather than decode the same
# track again.
sub music_video_audio_master_extract {
	my ($path) = @_;
	my ($left, $right, $why) = music_video_audio_master_paths($path);
	return (undef, undef, $why, undef) if defined $why;
	return ($left, $right, undef, undef) if -s $left && -s $right;
	my $rate = music_video_audio_master_rate();
	my $dir = $left;
	$dir =~ s{/[^/]+\z}{};
	music_video_audio_extract_sweep($dir);
	my $marker = music_video_audio_extract_marker($left);
	unlink $marker if music_video_audio_extract_marker_stale($marker);
	my $fh;
	unless (sysopen($fh, $marker, O_WRONLY | O_CREAT | O_EXCL, 0600)) {
		return ($left, $right, 'the source audio is already being extracted', undef)
			if -e $marker;
		return (undef, undef, 'the audio extraction could not be started', undef);
	}
	my $pid = fork();
	if (!defined $pid) {
		close $fh;
		unlink $marker;
		return (undef, undef, 'the audio extraction could not be started', undef);
	}
	if (!$pid) {
		close $fh;
		# The child's own pid names the temp files, so two extractions for one
		# track (a quick seek during the first) cannot collide.
		my $tmp_l = "$left.$$";
		my $tmp_r = "$right.$$";
		# Own process group, and a handler that unlinks the temps: a TERM must
		# take the `timeout`/`ffmpeg` grandchild with it and remove what it
		# wrote. Without both, the wrapper died, ffmpeg finished the episode
		# into a temp file, and the 500 MB pair sat there for good.
		POSIX::setpgid(0, 0);
		my $cleanup = sub {
			unlink $tmp_l, $tmp_r, $marker;
			POSIX::_exit(1);
		};
		$SIG{TERM} = $cleanup;
		$SIG{INT}  = $cleanup;
		$SIG{HUP}  = $cleanup;
		open(STDOUT, '>', '/dev/null');
		open(STDERR, '>', '/dev/null');
		unlink $tmp_l, $tmp_r;
		# `--foreground` is load-bearing: GNU timeout otherwise calls setpgid
		# itself and moves timeout/ffmpeg into their own group, escaping the
		# group the parent signals and orphaning a decoder when the wrapper
		# dies. In this group the TERM reaches ffmpeg too.
		my $ok = system('timeout', '--foreground', '300', 'ffmpeg', '-nostdin', '-hide_banner', '-loglevel', 'error', '-y',
			'-vn', '-i', $path,
			'-filter_complex', '[0:a]aformat=channel_layouts=stereo,channelsplit=channel_layout=stereo[l][r]',
			'-map', '[l]', '-c:a', 'pcm_s16le', '-ar', "$rate", '-f', 'wav', $tmp_l,
			'-map', '[r]', '-c:a', 'pcm_s16le', '-ar', "$rate", '-f', 'wav', $tmp_r);
		if ($ok == 0 && -s $tmp_l && -s $tmp_r) {
			rename $tmp_l, $left;
			rename $tmp_r, $right;
			unlink $marker;
			POSIX::_exit(0);
		}
		unlink $tmp_l, $tmp_r;
		unlink $marker;
		POSIX::_exit(1);
	}
	print {$fh} "$pid ", time, "\n";
	close $fh;
	return ($left, $right, undef, $pid);
}

# The Music equalizer and normalization as the audio engine's master rack.
# Music's ten bands are the engine's ten-band master_eq (32 Hz..16 kHz, -12..+12
# dB); the Bass shelf rides on the 64 Hz band, nearest its 90 Hz corner.
# Normalization is the maximizer's loudness drive, capped at -1 dBFS. Returns
# (master names, master values); an empty list leaves the rack alone.
#
# A Stage recall that armed this machine leaves a pending plan (see
# JawnOS::Stage::Dsp). It is merged here, read once, so the next transport arms
# the inserts the plan needs: Stage's controls override the Music controls of the
# same name, and Music's own EQ/normalization controls the plan does not name are
# kept. With no pending plan the answer is exactly the one above. Music never
# writes the plan; Stage owns it.
sub music_video_audio_master_values {
	my ($eq, $normalize) = @_;
	my @master = ();
	my @values = ();
	my @keys = qw(b32 b64 b125 b250 b500 b1k b2k b4k b8k b16k);
	my $bands = (ref $eq eq 'HASH' && ref $eq->{'bands'} eq 'ARRAY') ? $eq->{'bands'} : [];
	my $dirty = 0;
	my @db;
	for my $i (0 .. $#keys) {
		my $v = $bands->[$i];
		$v = 0 unless defined $v && !ref $v && $v =~ /\A-?\d+(?:\.\d+)?\z/;
		$v = 0 + $v;
		$v = 12 if $v > 12;
		$v = -12 if $v < -12;
		$db[$i] = $v;
		$dirty = 1 if abs($v) >= 0.05;
	}
	my $bass = (ref $eq eq 'HASH' && defined $eq->{'bass'} && !ref $eq->{'bass'}
		&& $eq->{'bass'} =~ /\A-?\d+(?:\.\d+)?\z/) ? 0 + $eq->{'bass'} : 0;
	if ($bass) {
		$db[1] += $bass;
		$db[1] = 12 if $db[1] > 12;
		$db[1] = -12 if $db[1] < -12;
		$dirty = 1;
	}
	if ($dirty) {
		push @master, 'master_eq';
		for my $i (0 .. $#keys) {
			push @values, { name => "master_eq.$keys[$i]", value => $db[$i] };
		}
	}
	my %loudness = (slight => 0.33, mild => 0.66, aggressive => 1);
	my $loud = (defined $normalize && !ref $normalize && exists $loudness{$normalize})
		? $loudness{$normalize} : 0;
	if ($loud) {
		push @master, 'master_maximizer';
		push @values, { name => 'master_maximizer.loudness', value => $loud };
		push @values, { name => 'master_maximizer.ceiling', value => -1 };
	}

	# A Stage recall's pending plan arms the next transport. A missing, malformed
	# or neutral plan changes nothing: this is the only place the rack is merged,
	# and it reads the plan, never writes it.
	my $pending = eval {
		require JawnOS::Stage::Dsp;
		JawnOS::Stage::Dsp::stage_dsp_pending({})
	};
	if (ref $pending eq 'HASH' && ref $pending->{'controls'} eq 'ARRAY'
		&& @{ $pending->{'controls'} }) {
		my $merged = eval {
			JawnOS::Stage::Dsp::stage_dsp_merge_master(\@master, \@values, $pending)
		};
		if (ref $merged eq 'HASH'
			&& ref $merged->{'master'} eq 'ARRAY' && ref $merged->{'values'} eq 'ARRAY') {
			@master = @{ $merged->{'master'} };
			@values = @{ $merged->{'values'} };
		}
	}

	return (\@master, \@values);
}

# The same equalizer and normalization as the master rack, in ffmpeg's filter
# syntax, so the browser-audio stream can carry them itself and keep one native
# element (picture and sound locked) instead of a Web Audio capture that moves
# the sound behind the picture. The loudness drive becomes a compressor, and
# `$gain` is the client's whole-track boost (its baseline plus the leveller's
# makeup). Without that boost the muxed sound was ~12 dB quieter than the
# browser's graph; the peak limiter is the same -1 dB / 20:1 guard the graph has.
sub music_video_stream_audio_filter {
	my ($eq, $normalize, $gain) = @_;
	$gain = (defined $gain && !ref $gain && $gain =~ /\A\d+(?:\.\d+)?\z/) ? 0 + $gain : 1;
	$gain = 1 if $gain < 1;
	$gain = 64 if $gain > 64;
	my @hz = (32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000);
	my $bands = (ref $eq eq 'HASH' && ref $eq->{'bands'} eq 'ARRAY') ? $eq->{'bands'} : [];
	my @db;
	for my $i (0 .. $#hz) {
		my $v = $bands->[$i];
		$v = 0 unless defined $v && !ref $v && $v =~ /\A-?\d+(?:\.\d+)?\z/;
		$v = 0 + $v;
		$v = 12 if $v > 12;
		$v = -12 if $v < -12;
		$db[$i] = $v;
	}
	my $bass = (ref $eq eq 'HASH' && defined $eq->{'bass'} && !ref $eq->{'bass'}
		&& $eq->{'bass'} =~ /\A-?\d+(?:\.\d+)?\z/) ? 0 + $eq->{'bass'} : 0;
	if ($bass) {
		$db[1] += $bass;
		$db[1] = 12 if $db[1] > 12;
		$db[1] = -12 if $db[1] < -12;
	}
	my @filters;
	for my $i (0 .. $#hz) {
		next if abs($db[$i]) < 0.05;
		push @filters, sprintf('equalizer=f=%d:t=q:w=1:g=%.2f', $hz[$i], $db[$i]);
	}
	my $eq_dirty = @filters ? 1 : 0;
	my %loudness = (slight => 0.33, mild => 0.66, aggressive => 1);
	my $loud = (defined $normalize && !ref $normalize && exists $loudness{$normalize})
		? $loudness{$normalize} : 0;
	if ($loud) {
		push @filters, sprintf('acompressor=threshold=-18dB:ratio=%.2f:attack=20:release=250', 1 + 2 * $loud);
	}
	if ($gain > 1.0001) {
		push @filters, sprintf('volume=%.4f', $gain);
	}
	if ($loud || $eq_dirty || $gain > 1.0001) {
		push @filters, 'acompressor=threshold=-1dB:ratio=20:attack=3:release=100:knee=1';
	}
	return join(',', @filters);
}

# The audio-effects rack the Audio drawer sends: the native insert names with
# their footswitches, and the natural-unit controls the engine's param command
# takes. The browser-only Stereo Widener is omitted (the engine's mono insert
# chain has no L/R pair) rather than refusing the whole rack.
sub music_video_audio_fx_inserts {
	my ($rack) = @_;
	my @out;
	for my $insert (@{ ref $rack eq 'ARRAY' ? $rack : [] }) {
		next unless ref $insert eq 'HASH';
		my $name = $insert->{'name'};
		next unless defined $name && !ref $name && $name =~ /\A[a-z_0-9]+\z/;
		next if $name eq 'stereowidener';
		push @out, { name => $name, bypass => ($insert->{'bypass'} ? 1 : 0) };
		last if @out >= 16;
	}
	return \@out;
}

sub music_video_audio_fx_controls {
	my ($rack) = @_;
	my @out;
	for my $insert (@{ ref $rack eq 'ARRAY' ? $rack : [] }) {
		next unless ref $insert eq 'HASH';
		my $name = $insert->{'name'};
		next unless defined $name && !ref $name && $name =~ /\A[a-z_0-9]+\z/;
		next if $name eq 'stereowidener';
		my $controls = $insert->{'controls'};
		next unless ref $controls eq 'HASH';
		for my $control (sort keys %$controls) {
			next unless $control =~ /\A[a-z_0-9]+\z/;
			my $value = $controls->{$control};
			next unless defined $value && !ref $value && $value =~ /\A-?\d+(?:\.\d+)?\z/;
			push @out, { name => "$name.$control", value => 0 + $value };
		}
	}
	return \@out;
}

# The two clips share the source timeline: `start` 0 and `offset` 0, with the
# transport position naming the playhead. Seeking the transport then seeks the
# sound, and the video worker follows the same position. Both clips ALWAYS sit
# on Studio channel 1: the audio rack's inserts ride there, and the player's
# level is that channel's fader (a `param`). The channel is not conditional on a
# rack, because a `param` refuses a track whose clips all lack a channel.
sub music_video_audio_master_clips {
	my ($left, $right, $rack) = @_;
	my $inserts = music_video_audio_fx_inserts($rack);
	return [
		{ file => $left,  start => 0, offset => 0, duration => 0, gain => 1, pan => -1, inserts => $inserts, channel => 1 },
		{ file => $right, start => 0, offset => 0, duration => 0, gain => 1, pan =>  1, inserts => $inserts, channel => 1 },
	];
}

# The streaming clips: one decoder per side, reading the source media from
# `start` seconds. The engine spawns ffmpeg for each and plays its PCM as a live
# clip, so a long film costs a small ring, not a gigabyte, and there is no
# extraction to wait for. The clip is live rather than placed on the timeline:
# a seek restarts both decoders at the new second (see `$audio_seek`), and the
# transport position stays the master clock. Both clips still sit on Studio
# channel 1, so the audio rack and the player's fader work exactly as they do on
# the extracted clips.
sub music_video_audio_episode_clips {
	my ($a_left, $a_right, $a_duration, $b_left, $b_right, $rack) = @_;
	my $inserts = music_video_audio_fx_inserts($rack);
	my $a_end = (defined $a_duration && !ref $a_duration && $a_duration =~ /\A\d+(?:\.\d+)?\z/)
		? 0 + $a_duration : 0;
	my @clips;
	for my $side ([ -1, $a_left ], [ 1, $a_right ]) {
		push @clips, {
			file => $side->[1], start => 0, offset => 0, duration => $a_end,
			gain => 1, pan => $side->[0], inserts => $inserts, channel => 1,
		};
	}
	for my $side ([ -1, $b_left ], [ 1, $b_right ]) {
		push @clips, {
			file => $side->[1], start => $a_end, offset => 0, duration => 0,
			gain => 1, pan => $side->[0], inserts => $inserts, channel => 1,
		};
	}
	return \@clips;
}

sub music_video_audio_stream_clips {
	my ($path, $start, $rack) = @_;
	my $inserts = music_video_audio_fx_inserts($rack);
	my $at = (defined $start && !ref $start && $start =~ /\A\d+(?:\.\d+)?\z/) ? 0 + $start : 0;
	return [
		{ stream => { file => $path, start => $at, channel => 'left' },
			gain => 1, pan => -1, inserts => $inserts, channel => 1 },
		{ stream => { file => $path, start => $at, channel => 'right' },
			gain => 1, pan =>  1, inserts => $inserts, channel => 1 },
	];
}

# ---- Music video: the engine's fMP4 stream to the browser's MSE player ------
#
# The ordinary <video> element remains the audio and the fallback. A hello
# resolves the file and answers with an ffprobe `probe` frame so the browser can
# choose its own decoder or the engine; it starts nothing. A `start` from the
# browser checks the engine (a stale Music stream is replaced, a Studio preview
# or broadcast is refused rather than killed), then plans one `stream` sink on
# the current Music file, seeks before start, and relays the engine's loopback
# fMP4 bytes unchanged. This route owns the engine it starts, so a viewer
# leaving never leaves a detached run behind.
#
# The engine is a singleton. `music_video_engine_owner` names the route whose
# start currently owns it; the claim is written before the start command, so a
# stale route finishing after a newer run took over cannot stop that newer run
# even in the gap before the engine answers. The audio transport is a singleton
# too, and
# `music_video_audio_owner` gives it the same fence: switching the Local audio
# path closes the old socket, and that route's finish must not silence the run
# that replaced it.
our $music_video_engine_owner;
our $music_video_audio_owner;

# A Music stream runs this far ahead of the wall clock so a stall upstream (a
# busy box, a slow encode, a worker recycle) drains the viewer's buffer instead
# of its picture. A live effect change must flush it, or the old effect would
# play for this long; see the `replan` branch below.
our $music_video_readahead_ms = 5000;

Manager::app->routes->websocket('/manager/music/video/mse' => sub ($c) {
	unless ($c->session('authentication') eq 'approved') { $c->rendered(403); return; }
	require JawnOS::Video::Engine;
	require JawnOS::Audio::Engine;

	my $st = {
		stream  => undef,
		id      => '',
		spec    => undef,
		time    => 0,
		port    => 0,
		# A native start plans and starts the engine but hands the shell the
		# sink port instead of dialling it and relaying its bytes here.
		native  => 0,
		started => 0,
		closed  => 0,
		gen     => 0,
		# The audio-engine path: when it is on, the stream is video-only and the
		# audio transport is the master clock. `audio_started` is ours to stop;
		# a Studio transport that was already playing is never touched.
		audio_engine  => 0,
		audio_started => 0,
		audio_clips   => undef,
		audio_time    => 0,
		# The last master position a state ask read from jawn-audio, and the
		# route's own pause intent. `audio_live` uses both when the transport
		# is stopped: only a route-intended pause keeps a stopped session live.
		audio_clock_time => undef,
		audio_paused     => 0,
		audio_level   => 1,
		# The client's whole-track normalization boost (baseline x leveller
		# makeup). The muxed stream has to carry it too, or the engine path is
		# much quieter than the browser's Web Audio graph.
		audio_norm_gain => 1,
		# The client has taken the overlay's sound into its Web Audio graph, so it
		# applies the equalizer/normalization and the muxed stream must stay raw.
		client_audio_fx => 0,
		# The engine path streams the source through ffmpeg (no extraction).
		# `audio_stream_used` says the running transport is a stream; `audio_stream_off`
		# disables it for this route after the engine refuses one (no ffmpeg), so the
		# extracted-WAV path takes over for the rest of the session.
		audio_stream_used => 0,
		audio_stream_off  => 0,
		# Whether the current video plan asked the sink to mux audio. The
		# `stream` frame and a running extraction both read it, so they agree
		# with the plan even when the requested path changes underneath them.
		audio_muxed => 1,
		# This route's identity for the singleton engine; only the route whose
		# token is the owner may stop a run it started.
		token   => &subs::random_string_creator(20),
	};

	# The client may carry a video-effects plan: `inserts` (the engine's effect
	# rack), `geometry` and `timeline`. Only the shapes are checked here; the
	# engine validates and repairs the contents. A `start` carries a changed
	# rack and overrides the hello's, key by key.
	my $take_fx = sub {
		my ($d) = @_;
		my $fx = $st->{'fx'} || {};
		$fx->{'inserts'} = $d->{'inserts'} if ref($d->{'inserts'}) eq 'ARRAY';
		$fx->{'geometry'} = $d->{'geometry'}
			if ref($d->{'geometry'}) eq 'HASH' && ref($d->{'geometry'}{'ops'}) eq 'ARRAY';
		$fx->{'timeline'} = $d->{'timeline'}
			if ref($d->{'timeline'}) eq 'HASH' && ref($d->{'timeline'}{'ops'}) eq 'ARRAY';
		$st->{'fx'} = $fx;
	};

	# The clock clears after an in-place seek are a short burst; they are defined
	# below, after the relay helpers that use them.
	my ($stop_clears, $schedule_clears, $stop_poll, $open_stream, $poll_stream, $begin, $watch_program);

	# One text frame out. Nothing is sent after a close, so a late timer or a
	# loopback read cannot land on a socket the browser has left.
	my $reply = sub {
		my ($message) = @_;
		return if $st->{'closed'};
		eval { $c->tx->send({text => encode_json($message)}); };
	};

	my $error = sub {
		my ($sentence) = @_;
		$sentence = 'the video stream could not be started'
			unless defined $sentence && !ref $sentence && length $sentence;
		my %frame = (type => 'error', error => $sentence);
		# A native failure is where the page falls back. Mark it, including a
		# plan/start/poll failure before any sink port exists, so the page can
		# deny the native path and reconnect without it instead of spending its
		# relay reconnect budget on a run that never had a port.
		$frame{'native'} = \1 if $st->{'native'};
		$reply->(\%frame);
	};

	# Refusing closes the browser's socket with one sentence, and nothing else.
	my $refuse = sub {
		my ($sentence) = @_;
		eval { $c->app->log->warn("music video: refusing: $sentence"); };
		$error->($sentence);
		$st->{'closed'} = 1;
		eval { $c->finish; };
	};

	# The record is the run's capability. Every path that ends or replaces a
	# native run drops it: a stop, a socket finish, a native-off rebuild and a
	# new stream/port (which mints its own token in announce_stream).
	my $drop_native_token = sub {
		my $token = delete $st->{'native_token'};
		music_native_record_remove($token) if defined $token;
	};

	my $close_stream = sub {
		$stop_clears->() if $stop_clears;
		$drop_native_token->();
		if (my $stream = $st->{'stream'}) {
			$st->{'stream'} = undef;
			eval { $stream->close; };
		}
	};

	# ---- the audio-engine master clock -------------------------------------
	#
	# `audio_started` is this route's own transport. Stopping only what we
	# started is what keeps a Studio transport out of a Music viewer's reach.
	my $audio_stop = sub {
		if (my $pid = delete $st->{'audio_extract_pid'}) {
			# The group, not the wrapper: the wrapper's `timeout`/`ffmpeg` child
			# must die too, or it finishes the whole episode into a temp that no
			# live process will rename or unlink.
			eval { music_video_audio_extract_signal('TERM', $pid); };
		}
		$st->{'audio_paused'} = 0;
		delete $st->{'audio_clock_time'};
		return unless $st->{'audio_started'};
		$st->{'audio_started'} = 0;
		$st->{'audio_clips'} = undef;
		# Only the route whose token owns the transport may stop it. A switch
		# closes the old socket first; its finish runs after the new route has
		# already started the sound, and used to silence that new run.
		return if defined $music_video_audio_owner
			&& $music_video_audio_owner ne $st->{'token'};
		eval { &JawnOS::Audio::Engine::audio_engine_transport('stop', undef, 10); };
		$music_video_audio_owner = undef
			if defined $music_video_audio_owner
				&& $music_video_audio_owner eq $st->{'token'};
	};

	# Send the rack's knob positions. The inserts themselves arrived with the
	# clips; this is the live half (and the values a fresh start applies).
	my $audio_apply_fx = sub {
		return unless $st->{'audio_started'};
		return if defined $music_video_audio_owner
			&& $music_video_audio_owner ne $st->{'token'};
		for my $control (@{ music_video_audio_fx_controls($st->{'audio_fx'}) }) {
			eval {
				&JawnOS::Audio::Engine::audio_engine_command({
					cmd   => 'param',
					target => 'transport',
					track => 0,
					name  => $control->{'name'},
					value => $control->{'value'},
				}, 5);
			};
		}
	};

	# The player's level is the clips' channel fader, never the transport's click
	# trim. `gain` on `transport start` is the metronome's gain (ClickSpec), so a
	# track started with the player's volume would click at that volume. Instead
	# the transport starts silent and this moves Studio channel 1 through the
	# same `param` a live slider uses.
	#
	# The start reply comes back before the engine's start worker has installed
	# the session, so a `param` sent right after it is refused ("no transport is
	# playing") while the transport is still `starting`. Dropping that refusal
	# left the channel on its silent default: the whole film played with no sound
	# until someone happened to move the volume. Retry until the fader takes,
	# within a window that covers the build, and never past the run that asked.
	my $audio_apply_level;
	$audio_apply_level = sub {
		my ($attempt) = @_;
		return unless $st->{'audio_started'} && $st->{'audio_clips'};
		return if defined $music_video_audio_owner
			&& $music_video_audio_owner ne $st->{'token'};
		my $reply = eval {
			&JawnOS::Audio::Engine::audio_engine_param(0, 'gain', $st->{'audio_level'}, 'transport');
		};
		return if ref $reply eq 'HASH' && $reply->{'ok'};
		$attempt = 0 unless defined $attempt;
		return if $attempt >= 50;
		return if $st->{'audio_level_timer'};
		my $token = $st->{'token'};
		$st->{'audio_level_timer'} = Mojo::IOLoop->timer(0.1 => sub {
			delete $st->{'audio_level_timer'};
			return if $st->{'closed'} || !$st->{'audio_started'};
			return if defined $music_video_audio_owner
				&& $music_video_audio_owner ne $token;
			$audio_apply_level->($attempt + 1);
		});
	};

	# The transport's current position in seconds, for a restart that must not
	# jump the sound (a rack change while streaming). Falls back to the last
	# start second when the engine will not answer.
	my $audio_position = sub {
		my $status = eval { &JawnOS::Audio::Engine::audio_engine_transport('status', undef, 5) };
		my $pos = (ref $status eq 'HASH' && ref $status->{'transport'} eq 'HASH')
			? $status->{'transport'}{'position'} : undef;
		return (defined $pos && !ref $pos && $pos =~ /\A\d+(?:\.\d+)?\z/)
			? 0 + $pos : ($st->{'audio_time'} // 0);
	};

	# The engine-primary native run is paced by jawn-audio, not by the parked
	# browser element or the video worker, so its transport status is the only
	# truthful state clock. A one-second bound keeps a state poll from holding
	# the worker behind a wedged engine; a failed read returns nothing and the
	# caller keeps the route's remembered second instead of inventing one.
	#
	# `live` is the explicit liveness marker: a playing (or starting) transport
	# is live, and a stopped one is live only when this route paused it (a
	# paused transport reports `stopped` because its render thread is joined).
	# An engine error, an ended session or another program's stopped transport
	# is not live even though its last position may still be readable.
	my $audio_clock = sub {
		my $status = eval { &JawnOS::Audio::Engine::audio_engine_transport('status', undef, 1) };
		return undef unless ref $status eq 'HASH' && $status->{'ok'}
			&& ref $status->{'transport'} eq 'HASH';
		my $transport = $status->{'transport'};
		my $pos = $transport->{'position'};
		return undef unless defined $pos && !ref $pos && $pos =~ /\A\d+(?:\.\d+)?\z/;
		my $time = 0 + $pos;
		if (defined $transport->{'error'} && !ref $transport->{'error'}
			&& length $transport->{'error'}) {
			return { time => $time, paused => 1, live => 0 };
		}
		my $state = $transport->{'state'} // '';
		my $playing = ($state eq 'playing' || $state eq 'starting') ? 1 : 0;
		my $paused = $playing ? 0 : 1;
		my $live = ($playing || ($state eq 'stopped' && $st->{'audio_paused'})) ? 1 : 0;
		return { time => $time, paused => $paused, live => $live };
	};

	# True while jawn-audio is this run's clock. The video supervisor feeds the
	# worker from the audio transport in that case, so the route must not clear
	# the master it is about to follow. The browser-audio path still owns its
	# clock and keeps the clears.
	my $audio_master = sub {
		return ($st->{'audio_engine'} && $st->{'audio_started'}) ? 1 : 0;
	};

	# True while this route's transport is already playing (or its start is
	# still building on the engine worker: a resume then needs no second
	# start either, and the build it waits for is already this route's). A
	# resume from the player is not a reason to start the sound again: the
	# overlay sends one after its start and its seek anchor, and a second
	# start while the stream plays is refused (which used to flip the whole
	# run to the WAV/mux fallback).
	my $audio_playing = sub {
		return 0 unless $st->{'audio_started'};
		my $status = eval { &JawnOS::Audio::Engine::audio_engine_transport('status', undef, 5) };
		return (ref $status eq 'HASH' && ref $status->{'transport'} eq 'HASH'
			&& (($status->{'transport'}{'state'} // '') eq 'playing'
				|| ($status->{'transport'}{'state'} // '') eq 'starting')) ? 1 : 0;
	};

	# Start the transport on two streaming clips. The engine spawns an ffmpeg per
	# side and plays its PCM live, so nothing is extracted and no whole file is
	# loaded. A refusal (the engine has no ffmpeg, or cannot decode the file)
	# sets `audio_stream_off`, and the next attempt uses the extracted WAVs.
	my $audio_stream_start = sub {
		my ($time) = @_;
		return 0 unless $st->{'audio_engine'} && !$st->{'audio_stream_off'};
		my $spec = $st->{'spec'} || {};
		my $path = $spec->{'path'};
		return 0 unless defined $path && !ref $path && length $path && -f $path;
		$time = 0 unless defined $time && !ref $time && $time =~ /\A\d+(?:\.\d+)?\z/;
		my $clips = music_video_audio_stream_clips($path, $time, $st->{'audio_fx'});
		my ($master, $values) = music_video_audio_master_values($st->{'audio_eq'}, $st->{'audio_normalize'});
		my $request = {
			position => 0 + $time,
			# A silent click, exactly as the extracted path starts.
			gain     => 0,
			clips    => $clips,
		};
		$request->{'master'} = $master if @$master;
		$request->{'master_values'} = $values if @$values;
		my $reply = eval {
			&JawnOS::Audio::Engine::audio_engine_transport_start($request, 180);
		};
		unless (ref $reply eq 'HASH' && $reply->{'ok'}) {
			$st->{'audio_stream_off'} = 1;
			# The fallback is a full-length extraction; log why the fast path
			# was refused so a fallback that never recovers is diagnosable.
			my $refusal = (ref $reply eq 'HASH' && defined $reply->{'error'}
				&& !ref $reply->{'error'} && length $reply->{'error'})
				? $reply->{'error'} : 'the audio engine refused the stream';
			eval { $c->app->log->warn("music video: audio stream refused: $refusal"); };
			# A refused start must not leave an older transport playing under a
			# picture that is about to mux its own sound - but only this route's
			# own transport is its to stop.
			if ($st->{'audio_started'}) {
				$st->{'audio_started'} = 0;
				if (!defined $music_video_audio_owner
					|| $music_video_audio_owner eq $st->{'token'}) {
					eval { &JawnOS::Audio::Engine::audio_engine_transport('stop', undef, 10); };
					$music_video_audio_owner = undef
						if defined $music_video_audio_owner
							&& $music_video_audio_owner eq $st->{'token'};
				}
			}
			return 0;
		}
		$st->{'audio_started'} = 1;
		$music_video_audio_owner = $st->{'token'};
		$st->{'audio_stream_used'} = 1;
		$st->{'audio_clips'} = $clips;
		$st->{'audio_time'} = 0 + $time;
		$st->{'audio_clock_time'} = 0 + $time;
		$st->{'audio_paused'} = 0;
		$audio_apply_fx->();
		$audio_apply_level->();
		return 1;
	};

	# Start the transport for two extracted halves. Music's equalizer and
	# normalization ride the engine's master rack, armed with the transport.
	my $audio_start = sub {
		my ($left, $right, $time) = @_;
		return 0 unless $st->{'audio_engine'};
		$time = 0 unless defined $time && !ref $time && $time =~ /\A\d+(?:\.\d+)?\z/;
		$st->{'audio_clips'} ||= music_video_audio_master_clips($left, $right, $st->{'audio_fx'});
		my ($master, $values) = music_video_audio_master_values($st->{'audio_eq'}, $st->{'audio_normalize'});
		my $request = {
			position => 0 + $time,
			# The click stays silent: this gain is the metronome trim, and Music
			# must never click. The player's level rides channel 1 below.
			gain     => 0,
			clips    => $st->{'audio_clips'},
		};
		$request->{'master'} = $master if @$master;
		$request->{'master_values'} = $values if @$values;
		my $reply = eval {
			&JawnOS::Audio::Engine::audio_engine_transport_start($request, 180);
		};
		unless (ref $reply eq 'HASH' && $reply->{'ok'}) {
			if ($st->{'audio_started'}) {
				$st->{'audio_started'} = 0;
				if (!defined $music_video_audio_owner
					|| $music_video_audio_owner eq $st->{'token'}) {
					eval { &JawnOS::Audio::Engine::audio_engine_transport('stop', undef, 10); };
					$music_video_audio_owner = undef
						if defined $music_video_audio_owner
							&& $music_video_audio_owner eq $st->{'token'};
				}
			}
			$st->{'audio_engine'} = 0;
			$st->{'audio_clips'} = undef;
			return 0;
		}
		$st->{'audio_started'} = 1;
		$music_video_audio_owner = $st->{'token'};
		$st->{'audio_stream_used'} = 0;
		$st->{'audio_time'} = 0 + $time;
		$st->{'audio_clock_time'} = 0 + $time;
		$st->{'audio_paused'} = 0;
		$audio_apply_fx->();
		$audio_apply_level->();
		return 1;
	};

	# Start the transport with the current episode's and the next one's placed
	# clips. B's clips sit at A's duration on the one timeline, so the Studio
	# mixer plays the pair with no gap; the picture cuts at the same end.
	my $audio_start_episode = sub {
		my ($a_left, $a_right, $a_dur, $b_left, $b_right, $time) = @_;
		return 0 unless $st->{'audio_engine'};
		$time = 0 unless defined $time && !ref $time && $time =~ /\A\d+(?:\.\d+)?\z/;
		$st->{'audio_clips'} = music_video_audio_episode_clips(
			$a_left, $a_right, $a_dur, $b_left, $b_right, $st->{'audio_fx'});
		my ($master, $values) = music_video_audio_master_values($st->{'audio_eq'}, $st->{'audio_normalize'});
		my $request = {
			position => 0 + $time,
			gain     => 0,
			clips    => $st->{'audio_clips'},
		};
		$request->{'master'} = $master if @$master;
		$request->{'master_values'} = $values if @$values;
		my $reply = eval {
			&JawnOS::Audio::Engine::audio_engine_transport_start($request, 180);
		};
		unless (ref $reply eq 'HASH' && $reply->{'ok'}) {
			if ($st->{'audio_started'}) {
				$st->{'audio_started'} = 0;
				if (!defined $music_video_audio_owner
					|| $music_video_audio_owner eq $st->{'token'}) {
					eval { &JawnOS::Audio::Engine::audio_engine_transport('stop', undef, 10); };
					$music_video_audio_owner = undef
						if defined $music_video_audio_owner
							&& $music_video_audio_owner eq $st->{'token'};
				}
			}
			$st->{'audio_engine'} = 0;
			$st->{'audio_clips'} = undef;
			return 0;
		}
		$st->{'audio_started'} = 1;
		$music_video_audio_owner = $st->{'token'};
		$st->{'audio_stream_used'} = 0;
		$st->{'audio_time'} = 0 + $time;
		$st->{'audio_clock_time'} = 0 + $time;
		$st->{'audio_paused'} = 0;
		$st->{'episode_audio'} = 1;
		$audio_apply_fx->();
		$audio_apply_level->();
		return 1;
	};

	# Choose the source and start the sound. The stream is tried first: it needs
	# no extraction and joins the picture at once. A stream the engine refuses
	# falls through to the extracted WAVs. A cached extraction starts before the
	# picture; a fresh one runs while the picture plays video-only, then joins at
	# the second it has reached. A failed extraction restarts the picture with its
	# muxed sound.
	my $audio_begin = sub {
		my ($time) = @_;
		return unless $st->{'audio_engine'};
		# An extraction already running will start the sound when it finishes;
		# a second begin (a resume, a seek) must not fork a second decoder.
		return if $st->{'audio_extract_pid'};
		$time = 0 unless defined $time && !ref $time && $time =~ /\A\d+(?:\.\d+)?\z/;
		if ($st->{'next'}) {
			# The gapless handoff needs both episodes' audio as placed clips. A
			# cached pair starts synchronously; otherwise this run keeps the
			# ordinary change (and warms the next episode's extraction).
			my ($al, $ar, $awhy) = music_video_audio_master_cached($st->{'spec'}{'path'});
			my ($bl, $br, $bwhy) = music_video_audio_master_cached($st->{'next'}{'path'});
			if (!defined $awhy && !defined $bwhy) {
				$st->{'audio_stream_off'} = 1;
				return if $audio_start_episode->($al, $ar, $st->{'next'}{'start'}, $bl, $br, $time);
				delete $st->{'next'};
				return;
			}
			music_video_audio_master_extract($st->{'next'}{'path'}) if defined $bwhy;
			delete $st->{'next'};
		}
		return if $audio_stream_start->($time);
		my $spec = $st->{'spec'} || {};
		my ($left, $right, $why, $pid) = music_video_audio_master_extract($spec->{'path'});
		if (defined $why) {
			$st->{'audio_engine'} = 0;
			return;
		}
		if (!defined $pid) {
			$audio_start->($left, $right, $time);
			return;
		}
		my $gen = $st->{'gen'};
		my $at = time;
		$st->{'audio_extract_pid'} = $pid;
		my $poll;
		$poll = sub {
			return if $st->{'closed'} || $gen != $st->{'gen'};
			my $got = waitpid($pid, POSIX::WNOHANG());
			if ($got == 0) {
				Mojo::IOLoop->timer(0.25 => $poll);
				return;
			}
			delete $st->{'audio_extract_pid'};
			my $now = $time + (time - $at);
			if ($got == $pid && $? == 0 && -s $left && -s $right) {
				# The picture may already be running with its muxed sound (a fresh
				# extraction started after the plan). Starting the engine now would
				# play a second copy under it, so this run keeps the browser's sound
				# and the next start - where the cached WAVs start synchronously -
				# takes the engine path again.
				if ($st->{'started'} && $st->{'audio_muxed'}) {
					$st->{'audio_engine'} = 0;
					return;
				}
				$begin->($now + 0.02) unless $audio_start->($left, $right, $now);
				return;
			}
			# The extraction failed: give the picture its muxed sound back.
			$st->{'audio_engine'} = 0;
			$begin->($now + 0.02) if $begin;
		};
		Mojo::IOLoop->timer(0.25 => $poll);
	};

	# A pause stops the transport but keeps the playhead, so a resume starts at
	# the same second. A seek while stopped only records it.
	my $audio_pause = sub {
		return unless $st->{'audio_started'};
		return if defined $music_video_audio_owner
			&& $music_video_audio_owner ne $st->{'token'};
		$st->{'audio_paused'} = 1;
		eval { &JawnOS::Audio::Engine::audio_engine_transport('stop', undef, 10); };
	};

	# A seek moves the sound with the picture. A placed WAV is seeked in place. A
	# stream is live, not placed: it has to restart its decoders at the new second,
	# which also resets the transport position (the master clock) to that second.
	my $audio_seek = sub {
		my ($time) = @_;
		return unless defined $time && !ref $time && $time =~ /\A\d+(?:\.\d+)?\z/;
		$st->{'audio_time'} = 0 + $time;
		$st->{'audio_clock_time'} = 0 + $time;
		return unless $st->{'audio_started'};
		if ($st->{'audio_stream_used'}) {
			$audio_stop->();
			$audio_begin->($time);
			return;
		}
		eval { &JawnOS::Audio::Engine::audio_engine_transport('seek', { position => 0 + $time }, 10); };
	};

	# A live volume or mute change moves channel 1's fader in place. It never
	# sends a transport `start`: that would retrigger the click at the new trim
	# and could restart the song. The level is remembered so the next start (a
	# resume, a seek's restart) applies it.
	my $audio_level = sub {
		my ($level) = @_;
		return unless defined $level && !ref $level && $level =~ /\A(?:0|1|0?\.\d+)\z/;
		$level = 0 + $level;
		$level = 1 if $level > 1;
		$st->{'audio_level'} = $level;
		$audio_apply_level->();
	};

	# A live effect change from the Audio drawer. Music's equalizer and
	# normalization move the engine's master rack in place; a change to the
	# pedal rack replaces the clips (the same files, the new inserts) and then
	# sends every knob. The rack is stored either way for the next start.
	my $audio_fx = sub {
		my ($d) = @_;
		$st->{'audio_eq'} = $d->{'eq'} if ref $d->{'eq'} eq 'HASH';
		$st->{'audio_normalize'} = $d->{'normalize'}
			if defined $d->{'normalize'} && !ref $d->{'normalize'};
		my $norm_gain = $d->{'norm_gain'};
		if (defined $norm_gain && !ref $norm_gain && $norm_gain =~ /\A\d+(?:\.\d+)?\z/) {
			$norm_gain = 0 + $norm_gain;
			$norm_gain = 1 if $norm_gain < 1;
			$norm_gain = 64 if $norm_gain > 64;
			$st->{'audio_norm_gain'} = $norm_gain;
		}
		$st->{'client_audio_fx'} = $d->{'client_audio_fx'} ? 1 : 0
			if exists $d->{'client_audio_fx'};
		my $rack_changed = 0;
		if (ref $d->{'fx'} eq 'ARRAY') {
			my $shape = sub {
				join('|', map { (($_->{'name'} // '') . ':' . ($_->{'bypass'} ? 1 : 0)) }
					grep { ref $_ eq 'HASH' } @{ $_[0] });
			};
			$rack_changed = $shape->($st->{'audio_fx'} || []) ne $shape->($d->{'fx'});
			$st->{'audio_fx'} = $d->{'fx'};
		}
		$st->{'audio_clips'} = undef if $rack_changed;
		return unless $st->{'audio_started'};
		if ($rack_changed) {
			my $spec = $st->{'spec'} || {};
			if ($st->{'audio_stream_used'}) {
				# The stream's clips are already the inserts; a changed rack means
				# fresh decoders with the new chain. Restarting at the current
				# second also resets the transport to it, so the picture and the
				# new decoder cannot drift apart. The clock is clear for the short
				# restart, then re-locks at the same position.
				$audio_seek->($audio_position->());
			} else {
				my ($left, $right, $why) = music_video_audio_master_cached($spec->{'path'});
				if (!defined $why) {
					$st->{'audio_clips'} = music_video_audio_master_clips($left, $right, $st->{'audio_fx'});
					eval {
						&JawnOS::Audio::Engine::audio_engine_transport('update', {
							clips => $st->{'audio_clips'},
						}, 60);
					};
				}
			}
		}
		$audio_apply_fx->();
		my ($master, $values) = music_video_audio_master_values($st->{'audio_eq'}, $st->{'audio_normalize'});
		eval {
			&JawnOS::Audio::Engine::audio_engine_transport('update', {
				master => $master,
				master_values => $values,
			}, 10);
		};
	};

	# One `stream` frame names the current run and its song start. The browser
	# resets its MediaSource on it, so an in-place seek sends it before the new
	# bytes are dialled rather than after the relay is up.
	my $announce_stream = sub {
		my ($opts) = @_;
		$opts = {} unless ref($opts) eq 'HASH';
		$st->{'id'} = &subs::random_string_creator(20);
		# The stream sink is fMP4: H.264 video, and the source file's audio muxed
		# in as AAC when it has one (engine/crates/jawn-video/src/sink.rs). The
		# browser builds its SourceBuffer from the full MIME, so a silent source
		# keeps the video-only type.
		my $probe = $st->{'probe'} || {};
		# The sink muxes audio exactly when the plan asked it to; the plan is
		# the source of truth, not the requested audio path.
		my $has_audio = $st->{'audio_muxed'} && (($probe->{'audio_codec'} // '') ne '') ? 1 : 0;
		my $audio_codec = $has_audio ? 'mp4a.40.2' : '';
		# A geometry plan can still change the final picture size, so the
		# decoder reads the true level from the stream's SPS; the announced level
		# follows the source/quality ceiling instead. Music's own rates are
		# 15/24/30 fps, so the ladder is baseline 3.1 (0x1F) up to 720p, level 4.0
		# (0x28) up to 1080p, level 5.0 (0x32) above that, level 5.1 (0x33) above
		# 1440p and level 6.0 (0x3C) above 4K.
		my $src_h = ($st->{'probe'} && $st->{'probe'}{'height'}) ? 0 + $st->{'probe'}{'height'} : 0;
		my $cap = $st->{'quality'} || 720;
		my $out_h = ($src_h > 0 && $src_h < $cap) ? $src_h : $cap;
		# The sink's H.264 profile follows the encoder: the software encoder pins
		# Baseline (sink.rs), while the hardware ones (VAAPI/QSV/NVENC) default to
		# High. The browser builds its SourceBuffer from this string, and a stream
		# whose SPS profile disagrees with it is refused as a black picture, so
		# announce the profile the engine actually emits. The level stays the
		# source/quality ceiling; the decoder reads the true level from the SPS.
		# The start/poll status replies already carry the engine's cached
		# `hwaccel.encoder`, so this adds no extra control round trip.
		my $encoder = $st->{'hwaccel_encoder'} // '';
		my $profile = ($encoder eq 'software' || !length $encoder) ? '42C0' : '6400';
		my $level = ($out_h > 2160) ? '3C'
			: ($out_h > 1440) ? '33'
			: ($out_h > 1080) ? '32'
			: ($out_h > 720)  ? '28'
			:                   '1F';
		my $video_codec = 'avc1.' . $profile . $level;
		my $mime = 'video/mp4; codecs="' . $video_codec
			. ($audio_codec ? ', ' . $audio_codec : '') . '"';
		my %frame = (
			type   => 'stream',
			stream => $st->{'id'},
			start  => 0 + $st->{'time'},
			format => 'fmp4',
			codec  => $video_codec,
			audio_codec => $audio_codec,
			mime   => $mime,
		);
		# A native run keeps the same frame shape and adds the sink the shell
		# must dial itself. `sink_port` is the engine's loopback StreamSink
		# port; no bytes cross this WebSocket in native mode.
		if ($st->{'native'}) {
			my $port = 0 + ($st->{'port'} || 0);
			my $token = music_native_token();
			if (music_native_record_write($token, $port, $st->{'id'})) {
				$drop_native_token->();
				$st->{'native_token'} = $token;
			}
			else {
				# Fail closed: without a record the shell refuses the show, so
				# the page falls back to the MSE relay instead of a window the
				# shell cannot authenticate.
				$drop_native_token->();
				eval { $c->app->log->warn('music video: native record could not be written'); };
			}
			$frame{'native'} = \1;
			$frame{'sink_port'} = $port;
			$frame{'native_token'} = $st->{'native_token'}
				if defined $st->{'native_token'} && length $st->{'native_token'};
		}
		else {
			$drop_native_token->();
		}
		# A flush replan must not hold the browser's sound while the picture
		# re-anchors; the browser treats this like a seek's announcement.
		$frame{'flush'} = 1 if $opts->{'flush'};
		$reply->(\%frame);
	};

	# A native start waits for its sink port on a timer. A stop, a failure or a
	# replacing start must cancel that wait, not merely suppress its frame: the
	# route's run is over and a late poll must not keep asking the engine.
	$stop_poll = sub {
		if (my $id = delete $st->{'poll_timer'}) {
			eval { Mojo::IOLoop->remove($id); };
		}
	};

	# Only the engine this route started, and still owns, is its to stop. A
	# stale route finishing after a newer Music run took the singleton must
	# leave that newer run alone.
	my $stop_engine = sub {
		$stop_poll->();
		$audio_stop->();
		return unless $st->{'started'};
		if ($st->{'owns'}
			&& (!defined $music_video_engine_owner
				|| $music_video_engine_owner eq $st->{'token'})) {
			eval { &JawnOS::Video::Engine::video_engine_stop(); };
		}
		$st->{'started'} = 0;
		$st->{'owns'} = 0;
		$music_video_engine_owner = undef
			if defined $music_video_engine_owner
				&& $music_video_engine_owner eq $st->{'token'};
	};

	my $fail = sub {
		my ($sentence) = @_;
		$st->{'gen'}++;
		$close_stream->();
		$stop_engine->();
		$refuse->($sentence);
	};

	# The worker applies a seek at the top of its next loop, so a clock clear
	# sent before that is overwritten by the seek's own master_sample. Clear now
	# and keep clearing every 0.2 s for ten seconds, then stop. The window must
	# outlast seek application under load (a 2 s window, or stopping at the
	# first fragment -- which may be a pre-seek in-flight frame -- left the
	# master pinned: the worker delivered its readahead burst, then held
	# every frame while the browser starved, laptop 2026-12-12). A clear that
	# fails is ignored.
	$stop_clears = sub {
		if (my $id = delete $st->{'clear_timer'}) {
			eval { Mojo::IOLoop->remove($id); };
		}
	};
	$schedule_clears = sub {
		my ($gen) = @_;
		$stop_clears->();
		$st->{'clear_left'} = 50;
		my $tick;
		$tick = sub {
			$st->{'clear_timer'} = undef;
			return if $st->{'closed'} || $gen != $st->{'gen'};
			return unless ($st->{'clear_left'} // 0) > 0;
			$st->{'clear_left'}--;
			eval { &JawnOS::Video::Engine::video_engine_clock_clear(); };
			$st->{'clear_timer'} = Mojo::IOLoop->timer(0.2 => $tick)
				if $st->{'clear_left'} > 0 && !$st->{'closed'} && $gen == $st->{'gen'};
		};
		$st->{'clear_timer'} = Mojo::IOLoop->timer(0.2 => $tick);
	};

	# One dial, one raw relay. The worker is single-threaded, so the loopback is
	# event-driven and each read is handed on as it arrives, exact bytes and
	# all. A stalled browser loses bytes rather than growing this worker.
	$open_stream = sub {
		my ($gen, $port, $announce) = @_;
		# A native run never dials here; the shell owns the only connection.
		return if $st->{'closed'} || $gen != $st->{'gen'} || $st->{'stream'}
			|| $st->{'native'} || !$port;
		# The sink keeps its listener bound across a client drop, so the port is
		# remembered; an in-place seek normally keeps the relay, and only an
		# absent relay re-dials this port (no status poll).
		$st->{'port'} = $port;
		Mojo::IOLoop->client({host => '127.0.0.1', port => $port}, sub {
			my ($loop, $err, $stream) = @_;
			if ($err || !$stream) {
				$fail->('the video stream could not be opened');
				return;
			}
			# A seek or a close may have won the race before the dial returned.
			if ($st->{'closed'} || $gen != $st->{'gen'} || $st->{'stream'}) {
				eval { $stream->close; };
				return;
			}
			$st->{'stream'} = $stream;
			eval { $c->app->log->info("music video: relay open port $port"); };
			# A legitimate hold must not let the loopback's idle timeout close the
			# relay at 15 s; the browser watchdog is what gives up on a hold.
			eval { $stream->timeout(0); };
			$stream->on(read => sub {
				my ($stream, $bytes) = @_;
				return unless $st->{'stream'} && $st->{'stream'} == $stream;
				return if $st->{'closed'};
				# Do not stop the seek's clock clears at the first fragment:
				# it may be a pre-seek frame still in flight, and the worker
				# may not have applied the seek (and re-pinned the master)
				# yet. The clears simply run out their window.
				unless ($st->{'relay_read'}) {
					$st->{'relay_read'} = 1;
					eval { $c->app->log->info('music video: relay first ' . length($bytes) . ' bytes'); };
				}
				# A viewer that cannot keep up must not buffer the whole stream.
				return if length($c->tx->{write} // '') > 8 * 1024 * 1024;
				eval { $c->tx->send({binary => $bytes}); };
			});
			$stream->on(close => sub {
				return unless $st->{'stream'} && $st->{'stream'} == $stream;
				$st->{'stream'} = undef;
				eval { $c->app->log->info('music video: relay closed'); };
				return if $st->{'closed'};
				# A clean end of the file closes the loopback too. The read-ahead
				# makes the worker finish a few seconds before the browser's buffered
				# tail ends, so a finished run is an `end`, not a fault: the browser
				# ends its source and plays the tail out. The engine publishes its
				# finish just after the sink closes, so poll a short grace (10 ticks x
				# 50 ms) rather than one look. `end_reason` is authoritative: a clean
				# EOF stays clean even when a recovered decoder restart left
				# `last_error` set, so an older engine without the field still works
				# through the finished-and-no-error fallback. A run still going after
				# the grace is a lost relay and reconnects.
				#
				# The relay must have carried at least one fragment before its close
				# can be the end of the file. A started run whose sink closes without
				# a byte was never a picture: a wedged engine (adopted for a day on the
				# laptop, 2026-12-13) answered status and start but closed the sink at
				# once, and calling that a clean end made the player treat a failed
				# start as a finished episode and skip to the next one.
				my $gen = $st->{'gen'};
				my $tries = 10;
				my $tick;
				$tick = sub {
					return if $st->{'closed'} || $gen != $st->{'gen'};
					my $status = eval { &JawnOS::Video::Engine::video_engine_status() };
					my $clean =
						$st->{'relay_read'}
						&& ref $status eq 'HASH'
						&& ((($status->{'end_reason'} // '') eq 'eof')
							|| (!$status->{'running'}
								&& !(defined $status->{'last_error'} && length $status->{'last_error'})));
					if ($clean) {
						eval { $c->app->log->info('music video: relay clean end'); };
						$reply->({ type => 'end' });
						$stop_engine->();
						return;
					}
					if ($tries-- > 1) {
						$st->{'end_timer'} = Mojo::IOLoop->timer(0.05 => $tick);
						return;
					}
					eval { $c->app->log->warn('music video: relay lost running='
						. ((ref $status eq 'HASH' && defined $status->{'running'}) ? ($status->{'running'} ? 1 : 0) : '?')
						. ' end=' . ((ref $status eq 'HASH') ? ($status->{'end_reason'} // '?') : '?')
						. ' err=' . ((ref $status eq 'HASH') ? ($status->{'last_error'} // '?') : '?')
						. ' read=' . ($st->{'relay_read'} ? 1 : 0)); };
					$error->($st->{'relay_read'}
						? 'the video stream stopped'
						: 'the video stream produced no picture');
					$st->{'closed'} = 1;
					$stop_engine->();
					eval { $c->finish; };
				};
				$st->{'end_timer'} = Mojo::IOLoop->timer(0.05 => $tick);
			});
			# The plan or seek may have pinned the audio master. This stream has no
			# transport publishing samples, so clear it now that the relay is up --
			# and keep clearing on the seek window: a single clear sent before the
			# worker applies its seek is overwritten by the seek's own
			# master_sample, and the worker then holds every frame after its
			# readahead burst (the 2026-12-12 stall). A failed reply is ignored.
			if (!$st->{'closed'} && $gen == $st->{'gen'} && !$audio_master->()) {
				$schedule_clears->($gen);
			}
			$announce_stream->() if $announce;
		});
	};

	# A start can answer before the stream listener is bound: ask status for a
	# moment with the Studio preview's own poll constants.
	$poll_stream = sub {
		my ($gen, $tries) = @_;
		return if $st->{'closed'} || $gen != $st->{'gen'} || $st->{'stream'};
		delete $st->{'poll_timer'};
		my $status = &JawnOS::Video::Engine::video_engine_status();
		$st->{'hwaccel_encoder'} = $status->{'hwaccel'}{'encoder'}
			if ref $status eq 'HASH' && ref $status->{'hwaccel'} eq 'HASH';
		my $port = studio_video_stream_port($status);
		if ($port) {
			if ($st->{'native'}) {
				# The shell dials the sink itself. Store the port, unpin the
				# clock a nonzero seek left pinned, and announce a fresh run;
				# a changed port is just another announcement.
				$st->{'port'} = $port;
				# A jawn-audio run follows the supervisor's feed, so its
				# pinned seek must not be cleared underneath it.
				$schedule_clears->($gen) unless $audio_master->();
				$announce_stream->();
			}
			else { $open_stream->($gen, $port, 1); }
			return;
		}
		if ($tries >= $Manager::studio_video_poll_tries) {
			$fail->($st->{'native'}
				? 'the native video stream has no sink port'
				: 'the video stream is not running');
			return;
		}
		$st->{'poll_timer'} = Mojo::IOLoop->timer(
			$Manager::studio_video_poll_delay => sub { $poll_stream->($gen, $tries + 1) });
	};

	# A running Music run seeks in place: the engine stores the request and its
	# worker applies it before the next frame, so the decoder keeps running. The
	# sink's listener stays bound and the engine keeps the relay's loopback
	# client, dropping only its encoder, so the fresh fragment arrives on this
	# same socket - no close, no re-dial. The `stream` reply goes out before the
	# seek so the browser has already reset its MSE when the new init segment
	# arrives. Returns false when this route did not start the run or never
	# learned its port, leaving the caller to take the full plan/seek/start
	# rebuild. A relay that is absent (the loopback was lost) still re-dials the
	# remembered port with an announcement, as before.
	my $seek_in_place = sub {
		my ($time, $opts) = @_;
		return 0 unless $st->{'started'} && !$st->{'closed'} && $st->{'port'};
		my $gen = ++$st->{'gen'};
		$st->{'time'} = $time;
		my $native = $st->{'native'} ? 1 : 0;
		my $kept = $st->{'stream'} ? 1 : 0;
		# A native run has no relay to keep, but the shell still needs the
		# fresh stream id and the current sink port announced before the new
		# fragment. It dials the same port itself.
		$announce_stream->($opts) if $kept;
		$announce_stream->($opts) if $native && !$kept;
		my $seek = &JawnOS::Video::Engine::video_engine_seek(int($time * 48000), 48000);
		return 0 unless ref $seek eq 'HASH' && $seek->{'ok'};
		# Clear now and keep clearing until the worker has taken the seek and the
		# relay has read its new fragment; the seek pins the master, and a single
		# clear sent before the worker's loop would be overwritten. A jawn-audio
		# run is the exception: the supervisor feeds its real master, so clearing
		# here would fight that feed. A stopped transport still gets the
		# supervisor's own clear on its next poll.
		unless ($audio_master->()) {
			eval { &JawnOS::Video::Engine::video_engine_clock_clear(); };
			$schedule_clears->($gen);
		}
		$open_stream->($gen, $st->{'port'}, 1) unless $kept;
		return 1;
	};

	# The plan both a first start and a live replan hand the engine: this route's
	# source, one stream sink, and the client's video-effects plan when it sent
	# one. Only the shapes it accepted are forwarded; the engine validates and
	# repairs the contents. A plan with no geometry is capped at the selected
	# stream height (1080 or 720) so the engine decodes and runs its effects at
	# that size instead of the source's full size; it never upscales. Geometry
	# coordinates are source pixels, so a geometry plan never carries the cap.
	# With no geometry and no timeline the client's chosen fps caps the frame
	# rate too (the engine never exceeds the source's), which cuts CPU on a
	# high-fps source.
	my $build_plan = sub {
		my $sinks = &music_video_plan_sinks();
		my $plan = {
			source  => $st->{'spec'},
			sinks   => $sinks,
			inserts => [],
		};
		if (ref($st->{'fx'}) eq 'HASH') {
			my $fx = $st->{'fx'};
			$plan->{'inserts'} = $fx->{'inserts'} if ref($fx->{'inserts'}) eq 'ARRAY';
			$plan->{'geometry'} = $fx->{'geometry'}
				if ref($fx->{'geometry'}) eq 'HASH' && ref($fx->{'geometry'}{'ops'}) eq 'ARRAY';
			$plan->{'timeline'} = $fx->{'timeline'}
				if ref($fx->{'timeline'}) eq 'HASH' && ref($fx->{'timeline'}{'ops'}) eq 'ARRAY';
		}
		my $has_geometry = ref($plan->{'geometry'}) eq 'HASH'
			&& ref($plan->{'geometry'}{'ops'}) eq 'ARRAY'
			&& scalar @{ $plan->{'geometry'}{'ops'} };
		my $has_timeline = ref($plan->{'timeline'}) eq 'HASH'
			&& ref($plan->{'timeline'}{'ops'}) eq 'ARRAY'
			&& scalar @{ $plan->{'timeline'}{'ops'} };
		$plan->{'max_height'} = $st->{'quality'} || 720 unless $has_geometry;
		$plan->{'max_fps'} = $st->{'fps'}
			if !$has_geometry && !$has_timeline && $st->{'fps'};
		# The audio engine plays the sound, so the stream carries pictures only -
		# but only once its transport has actually started. While a start is still
		# pending (an extraction, a refused takeover) the stream keeps the sound so
		# the picture is never silent, and `audio_muxed` records which way it went.
		$plan->{'mux_audio'} = ($st->{'audio_engine'} && $st->{'audio_started'}) ? 0 : 1;
		$st->{'audio_muxed'} = $plan->{'mux_audio'};
		# The browser-audio stream can run ahead; an audio-engine master cannot,
		# because the picture follows the sound.
		$plan->{'readahead_ms'} = $plan->{'mux_audio'} ? $music_video_readahead_ms : 0;
		# The browser-audio stream carries Music's equalizer and normalization
		# itself, so the element stays one native pipeline and never needs a Web
		# Audio capture (which delayed the sound behind the picture). When the
		# client has taken the overlay into its graph, the graph owns them and the
		# stream stays raw, so they are not applied twice.
		if ($plan->{'mux_audio'} && !$st->{'client_audio_fx'}) {
			my $af = music_video_stream_audio_filter($st->{'audio_eq'}, $st->{'audio_normalize'}, $st->{'audio_norm_gain'});
			if (length $af) {
				for my $sink (@$sinks) {
					$sink->{'audio_filter'} = $af if ($sink->{'kind'} // '') eq 'stream';
				}
			}
		}
		return $plan;
	};

	# Watch for the queued cut to land. The engine bumps `program_generation`
	# when a switch takes the program, so the route names the new episode and
	# the player advances its queue without touching the MSE.
	$watch_program = sub {
		my ($gen) = @_;
		return if $st->{'closed'} || $gen != $st->{'gen'} || !$st->{'next'};
		my $status = eval { &JawnOS::Video::Engine::video_engine_status() };
		my $now = (ref $status eq 'HASH') ? ($status->{'program_generation'} // 0) : 0;
		if ($now > ($st->{'program_base'} // 0)) {
			my $next = $st->{'next'};
			$st->{'spec'} = { kind => 'ffmpeg', path => $next->{'path'} };
			$st->{'probe'} = $next->{'probe'};
			$reply->({
				type     => 'program',
				file     => $next->{'path'},
				start    => $next->{'start'},
				duration => $next->{'duration'},
				%{ $next->{'probe'} },
			});
			delete $st->{'next'};
			return;
		}
		Mojo::IOLoop->timer(1 => sub { $watch_program->($gen) });
	};

	# Plan, seek, start, in the engine's order. A seek is sent before start so
	# the first frame is the one the browser asked for. A seek after playback
	# already began stops this route's run first; the engine is a singleton.
	$begin = sub {
		my ($time) = @_;
		return if $st->{'closed'} || !$st->{'spec'};
		my $gen = ++$st->{'gen'};
		$close_stream->();
		$stop_engine->();
		# A full rebuild has not bound a sink yet; a remembered port belongs
		# to the run this one replaces (a native fallback or a port rebind).
		$st->{'port'} = 0;
		$st->{'time'} = $time;
		$st->{'audio_paused'} = 0;
		delete $st->{'audio_clock_time'};
		delete $st->{'paused_at'};
		# Start the audio engine first: its transport position is the master
		# clock the supervisor feeds the worker, and a failed start falls back
		# to the muxed stream (the helper clears audio_engine).
		$audio_begin->($time) if $st->{'audio_engine'};
		my $plan = $build_plan->();
		my $planned = &JawnOS::Video::Engine::video_engine_plan($plan);
		$fail->($planned->{'error'})
			unless ref $planned eq 'HASH' && $planned->{'ok'};
		return if $st->{'closed'} || $gen != $st->{'gen'};
		# An engine staged before `mux_audio` ignores it and would mux the sound
		# while jawnos-audio also played it. Only a plan reply that echoes
		# mux_audio false can carry this path; otherwise fall back to the muxed
		# stream (the element's native A/V sync).
		if ($st->{'audio_engine'}
			&& !(exists $planned->{'mux_audio'} && !$planned->{'mux_audio'})) {
			$audio_stop->();
			$st->{'audio_engine'} = 0;
			$plan = $build_plan->();
			$planned = &JawnOS::Video::Engine::video_engine_plan($plan);
			$fail->($planned->{'error'})
				unless ref $planned eq 'HASH' && $planned->{'ok'};
			return if $st->{'closed'} || $gen != $st->{'gen'};
		}
		# A fresh start at zero must stay on the wall clock: a seek pins the
		# worker's audio master, and with no transport publishing samples that
		# master never advances, so every frame after the first would be held.
		# Only a nonzero start seeks.
		if ($time > 0) {
			my $seek = &JawnOS::Video::Engine::video_engine_seek(int($time * 48000), 48000);
			$fail->($seek->{'error'})
				unless ref $seek eq 'HASH' && $seek->{'ok'};
			return if $st->{'closed'} || $gen != $st->{'gen'};
		}
		# Claim the singleton before the worker exists. A stale route's finish
		# that lands between the engine's reply and the ownership write would
		# otherwise stop the run this route just began; the fence must exist
		# before the start command, not after it.
		$music_video_engine_owner = $st->{'token'};
		my $started = &JawnOS::Video::Engine::video_engine_start();
		unless (ref $started eq 'HASH' && $started->{'ok'}) {
			$music_video_engine_owner = undef
				if defined $music_video_engine_owner
					&& $music_video_engine_owner eq $st->{'token'};
			$fail->($started->{'error'});
		}
		if ($st->{'closed'} || $gen != $st->{'gen'}) {
			# A newer run may own the engine now; only stop the one this route
			# claimed, and never take the fence from it.
			if (defined $music_video_engine_owner
				&& $music_video_engine_owner eq $st->{'token'}) {
				eval { &JawnOS::Video::Engine::video_engine_stop(); };
				$music_video_engine_owner = undef;
			}
			return;
		}
		$st->{'started'} = 1;
		# This route's successful start owns the singleton engine, so only this
		# route (or a newer one) may stop it. The claim above is already in place.
		$st->{'owns'} = 1;
		$poll_stream->($gen, 0);
		if ($st->{'next'} && $st->{'audio_started'}) {
			my $sw = eval { &JawnOS::Video::Engine::video_engine_switch({
				source => { kind => 'ffmpeg', path => $st->{'next'}{'path'} },
				when   => 'end',
			}) };
			if (ref $sw eq 'HASH' && $sw->{'ok'}) {
				my $status = eval { &JawnOS::Video::Engine::video_engine_status() };
				$st->{'program_base'} = (ref $status eq 'HASH')
					? ($status->{'program_generation'} // 0) : 0;
				$watch_program->($gen);
			}
			else { delete $st->{'next'}; }
		}
		else { delete $st->{'next'}; }
	};

	# A hello carries the Music player's file and playhead. The file is resolved
	# through the same media-root check every Studio source uses; no root is
	# invented here. It answers with the ffprobe facts so the browser can choose
	# its own decoder or the engine, and starts nothing: `start` owns the engine
	# check and the plan/seek/start.
	my $hello = sub {
		my ($d) = @_;
		$st->{'closed'} = 0;
		# A shell may name its mode with the hello; a `start` still chooses the
		# mode for the run it begins, so an omitted `native` there means relay.
		$st->{'native'} = $d->{'native'} ? 1 : 0;
		$drop_native_token->() unless $st->{'native'};
		$take_fx->($d);
		# A new hello is a new track: this route's previous audio run, if any,
		# is stopped before the path is chosen again.
		$audio_stop->();
		# A new track retries the streaming path: a previous track may have failed
		# for a reason this one will not, and a refused spawn is cheap to re-ask.
		delete $st->{'audio_stream_off'};
		$st->{'audio_stream_used'} = 0;
		my $want_audio = $d->{'audio_engine'} ? 1 : 0;
		my $level = $d->{'level'};
		$st->{'audio_level'} = (defined $level && !ref $level && $level =~ /\A(?:0|1|0?\.\d+)\z/)
			? (0 + $level > 1 ? 1 : 0 + $level) : 1;
		$audio_fx->($d);
		$st->{'audio_engine'} = 0;
		if ($want_audio) {
			# The audio engine is a singleton too: a Studio session that is
			# already playing keeps it, and this track falls back to the muxed
			# stream (whose element carries native A/V sync).
			my $available = eval { require JawnOS::Audio::Engine; &JawnOS::Audio::Engine::audio_engine_available() };
			if ($available) {
				my $status = eval { &JawnOS::Audio::Engine::audio_engine_transport('status', undef, 5) };
				# A transport still starting is busy too: its build will own
				# the output, and only an owner of this route may take it over.
				my $busy = (ref $status eq 'HASH' && ref $status->{'transport'} eq 'HASH'
					&& (($status->{'transport'}{'state'} // '') eq 'playing'
						|| ($status->{'transport'}{'state'} // '') eq 'starting')) ? 1 : 0;
				# A switch closes the old Music socket before this hello. If that
				# route still owns the transport, take it over now: its own finish
				# is fenced out by the owner token. A Studio transport (no Music
				# owner) is never touched.
				if ($busy && defined $music_video_audio_owner
					&& $music_video_audio_owner ne $st->{'token'}) {
					eval { &JawnOS::Audio::Engine::audio_engine_transport('stop', undef, 10); };
					$music_video_audio_owner = undef;
					$busy = 0;
				}
				$st->{'audio_engine'} = 1 unless $busy;
			}
		}
		my ($why, $spec) = studio_video_source_file($d->{'file'});
		if (defined $why) { $refuse->($why); return; }
		$st->{'spec'} = $spec;
		my $time = $d->{'time'};
		$time = 0 unless defined $time && !ref $time && $time =~ /\A\d+(?:\.\d+)?\z/;
		$st->{'time'} = 0 + $time;
		# The player's own quality/fps choice caps the engine's work. The engine
		# never upscales, so the quality is a ceiling on the source; 4K/8K need a
		# hardware encoder that supports the size. Only the three fps the player
		# offers are accepted, and the engine still caps at the source's.
		my $quality = $d->{'quality'};
		my %quality_height = ( '720p' => 720, '1080p' => 1080, '2160p' => 2160, '4320p' => 4320 );
		$st->{'quality'} = (defined $quality && !ref $quality && exists $quality_height{$quality})
			? $quality_height{$quality} : 720;
		my $fps = $d->{'fps'};
		$st->{'fps'} = (defined $fps && !ref $fps && $fps =~ /\A(?:15|24|30)\z/)
			? 0 + $fps : undef;

		my $probe = &music_video_probe($spec->{'path'});
		unless (ref $probe eq 'HASH') {
			$refuse->('the video source could not be probed');
			return;
		}
		$st->{'probe'} = $probe;
		delete $st->{'next'};
		my $next = $d->{'next'};
		if ($st->{'audio_engine'} && defined $next && !ref $next && length $next) {
			my ($nwhy, $nspec) = studio_video_source_file($next);
			my $nprobe = defined $nwhy ? undef : &music_video_probe($nspec->{'path'});
			if (ref $nprobe eq 'HASH') {
				my $aw = $probe->{'width'} // 0;
				my $ah = $probe->{'height'} // 0;
				my $bw = $nprobe->{'width'} // 0;
				my $bh = $nprobe->{'height'} // 0;
				my $ar = $ah ? $aw / $ah : 0;
				my $br = $bh ? $bw / $bh : 0;
				if ($ar > 0 && $br > 0 && abs($ar - $br) <= $ar * 0.02) {
					$st->{'next'} = {
						path     => $nspec->{'path'},
						probe    => $nprobe,
						start    => 0 + ($probe->{'duration'} // 0),
						duration => 0 + ($nprobe->{'duration'} // 0),
					};
				}
			}
		}
		$reply->({ type => 'probe', audio_engine => ($st->{'audio_engine'} ? 1 : 0), %{$probe} });
	};

	$c->on(text => sub {
		my ($c, $msg) = @_;
		my $d = eval { decode_json $msg };
		$d = {} unless ref $d eq 'HASH';
		my $type = $d->{'type'} || '';
		if ($type eq 'hello') { $hello->($d); return; }
		return unless $type eq 'control';
		my $action = $d->{'action'} || '';
		if ($action eq 'start') {
			return unless $st->{'spec'} && !$st->{'closed'};
			# A second start while this route's run is up is ignored, with one
			# exception: a non-native start may replace a native run on the same
			# socket. A native run has no relay to keep, so when the page's shell
			# refuses the sink it asks once for the ordinary relay here. Stopping
			# the native run (and its pending port poll) before the rebuild lets
			# that ask take effect instead of being dropped.
			if ($st->{'started'}) {
				return unless $st->{'native'} && !$d->{'native'};
				$st->{'gen'}++;
				$close_stream->();
				$stop_engine->();
			}
			# The start names the mode for this run. `native` plans and starts
			# the same engine run but hands the shell the sink port; its absence
			# keeps the MSE relay, byte-for-byte as before.
			$st->{'native'} = $d->{'native'} ? 1 : 0;
			$drop_native_token->() unless $st->{'native'};
			# A changed rack or plan arrives with the start and applies here.
			$take_fx->($d);
			$audio_level->($d->{'level'}) if defined $d->{'level'};
			$audio_fx->($d);
			# The engine's own status decides whether it is free. A stale Music
			# MSE run is this route's to replace; a Studio preview or broadcast
			# is another program and is never killed.
			my $status = &JawnOS::Video::Engine::video_engine_status();
			$st->{'hwaccel_encoder'} = $status->{'hwaccel'}{'encoder'}
				if ref $status eq 'HASH' && ref $status->{'hwaccel'} eq 'HASH';
			if (ref $status eq 'HASH' && $status->{'ok'} && $status->{'running'}) {
				if (studio_video_has_stream_sink($status)) {
					$close_stream->();
					my $stopped = &JawnOS::Video::Engine::video_engine_stop();
					unless (ref $stopped eq 'HASH' && $stopped->{'ok'}) {
						$refuse->('the previous video stream could not be stopped');
						return;
					}
					$st->{'started'} = 0;
				} else {
					$refuse->('the video engine is busy with another program');
					return;
				}
			}
			$begin->($st->{'time'});
			return;
		}
		if ($action eq 'pause' || $action eq 'resume') {
			return unless $st->{'spec'} && !$st->{'closed'};
			# Idle the running worker in place: the relay, the port, the stream id,
			# the encoder and the browser's MediaSource all stay. A resume picks up
			# at the paused frame, so it never seeks.
			if ($action eq 'pause') {
				my $at = $d->{'time'};
				$st->{'paused_at'} = 0 + $at
					if defined $at && !ref $at && $at =~ /\A\d+(?:\.\d+)?\z/;
				eval { &JawnOS::Video::Engine::video_engine_pause(); };
				$audio_pause->();
			}
			else {
				$st->{'audio_paused'} = 0;
				$st->{'audio_clock_time'} = 0 + ($st->{'paused_at'} // $st->{'audio_time'} // 0);
				eval { &JawnOS::Video::Engine::video_engine_resume(); };
				# A resume that arrives while the sound is already playing (the
				# overlay's own start/anchor resume) must not start it again.
				if ($st->{'audio_engine'} && !$audio_playing->()) {
					$audio_begin->($st->{'paused_at'} // $st->{'audio_time'} // 0);
				}
			}
			return;
		}
		# The browser may hold a socket this machine no longer services (a
		# suspended laptop, a recycled worker) and a stale MediaSource that still
		# answers to play(). A play asks whether this route still owns the engine
		# run for the picture it is showing; if not, it rebuilds the run at the
		# second it left instead of resuming a dead stream. The answer names the
		# stream id the browser last saw, so a replaced run is also detected.
		if ($action eq 'state') {
			my $status = eval { &JawnOS::Video::Engine::video_engine_status() };
			my $running = (ref $status eq 'HASH' && $status->{'running'}) ? 1 : 0;
			my $known_stopped = (ref $status eq 'HASH' && $status->{'ok'} && !$running) ? 1 : 0;
			# A native run has no relay whose close ends it here. If status says
			# the engine is gone, release the run so a later start rebuilds
			# instead of being dropped as a second start; the mode stays named
			# in the reply, with no live sink port. A status that did not answer
			# proves nothing, so it never releases the claim (and its stop).
			if ($known_stopped && $st->{'started'}) {
				$st->{'started'} = 0;
				$st->{'owns'} = 0;
				$st->{'port'} = 0;
				$drop_native_token->();
				$music_video_engine_owner = undef
					if defined $music_video_engine_owner
						&& $music_video_engine_owner eq $st->{'token'};
			}
			# A native run follows the engine's sink if it rebinds. The shell
			# asks `state` as it plays, so a changed port is announced here
			# with a fresh stream id, still without dialling it in the Manager.
			# The reply names the live port itself: 0 while a rebound sink has
			# not bound yet, rather than a remembered port that no longer
			# listens. Non-native replies keep their old shape.
			my $discovered = studio_video_stream_port($status);
			if ($st->{'native'} && $st->{'started'}
				&& $discovered && $discovered != ($st->{'port'} || 0)) {
				$st->{'port'} = $discovered;
				$announce_stream->();
			}
			my $port = $st->{'native'}
				? $discovered
				: ($st->{'port'} || 0);
			my $stream_sink = 0;
			if (ref $status eq 'HASH' && ref $status->{'sinks'} eq 'ARRAY') {
				for my $sink (@{ $status->{'sinks'} }) {
					next unless ref $sink eq 'HASH' && ($sink->{'name'} // '') eq 'stream';
					my $sink_port = $sink->{'port'};
					$stream_sink = 1
						if $port && defined $sink_port && $sink_port == $port;
				}
			}
			my $owner = (defined $music_video_engine_owner
				&& $music_video_engine_owner eq $st->{'token'}) ? 1 : 0;
			# On the engine-primary native path the browser element is parked
			# and jawn-audio is the master, so its transport position and
			# play state are the clock. Non-native replies and a native run
			# without the audio engine keep their old video status fields.
			my $audio_native = ($st->{'native'} && $st->{'audio_engine'}) ? 1 : 0;
			my $clock;
			if ($audio_native && $st->{'audio_started'} && $st->{'started'}) {
				$clock = $audio_clock->();
				$st->{'audio_clock_time'} = 0 + $clock->{'time'} if $clock;
			}
			# A readable playing/paused transport is live. A read that failed,
			# an ended or externally stopped transport, and an engine error are
			# not: the page gets the last remembered position for display, but
			# `audio_live` says the master can no longer be trusted.
			my $audio_live = ($clock && $clock->{'live'}) ? 1 : 0;
			my $fallback_time = $audio_native
				? ($st->{'audio_clock_time'} // $st->{'time'} // 0)
				: ($st->{'time'} // 0);
			my $fallback_paused = $audio_native
				? ($st->{'audio_paused'} ? 1 : 0)
				: ((ref $status eq 'HASH' && $status->{'paused'}) ? 1 : 0);
			my %state = (
				type        => 'state',
				seq         => $d->{'seq'},
				stream      => $st->{'id'} // '',
				started     => $st->{'started'} ? 1 : 0,
				running     => $running,
				owner       => $owner,
				stream_sink => $stream_sink,
				paused      => $clock ? $clock->{'paused'} : $fallback_paused,
				time        => $clock ? 0 + $clock->{'time'} : 0 + $fallback_time,
			);
			if ($st->{'native'}) {
				$state{'native'} = \1;
				$state{'sink_port'} = $port;
				# The page polls state while the picture is live. Extend the
				# same record's expiry (never recreate a removed one), so a
				# normal film does not outlive its capability; removal by stop,
				# finish or replacement stays the revocation. A write that can
				# no longer be made drops the token, and the shell then refuses.
				if (defined $st->{'native_token'} && length $st->{'native_token'} && $port) {
					if (!music_native_record_touch($st->{'native_token'}, $port, $st->{'id'} // '')) {
						$drop_native_token->();
					}
				}
				$state{'native_token'} = $st->{'native_token'}
					if defined $st->{'native_token'} && length $st->{'native_token'};
				# The audio transport has no playback-rate control, so the
				# master clock is always realtime; name it explicitly for the
				# shell's clock rather than leaving a consumer to assume it.
				# `audio_live` is only on this path; a native video-only run
				# and every non-native reply keep their exact old shape.
				if ($st->{'audio_engine'}) {
					$state{'rate'} = 1;
					$state{'audio_live'} = $audio_live ? 1 : 0;
				}
			}
			$reply->(\%state);
			return;
		}
		if ($action eq 'seek') {
			return unless $st->{'spec'} && !$st->{'closed'};
			my $time = $d->{'time'};
			$time = 0 unless defined $time && !ref $time && $time =~ /\A\d+(?:\.\d+)?\z/;
			my $t = 0 + $time;
			delete $st->{'paused_at'};
			# In place while the Music run is up; otherwise rebuild it.
			$seek_in_place->($t) or $begin->($t);
			$audio_seek->($t);
			return;
		}
		if ($action eq 'level') {
			$audio_level->($d->{'value'});
			return;
		}
		if ($action eq 'audio_fx') {
			$audio_fx->($d);
			return;
		}
		elsif ($action eq 'replan') {
			return unless $st->{'spec'} && !$st->{'closed'};
			# A changed rack arrives like a start's and overrides the stored one.
			$take_fx->($d);
			# The client sends the live playhead with the change; a rebind below
			# must resume there, not at the second the run originally started.
			# A parked overlay reports zero while its source is reset, so only a
			# positive second replaces the stored playhead: adopting that zero
			# would rewind a rebind/rebuild to the start. Zero is already the
			# floor, so a real rewind there loses nothing.
			my $live = $d->{'time'};
			$st->{'time'} = 0 + $live
				if defined $live && !ref $live && $live =~ /\A\d+(?:\.\d+)?\z/ && $live > 0;
			# Before the run starts the merged rack is enough: the next start
			# plans with it, so nothing is sent to the engine here.
			unless ($st->{'started'}) {
				$reply->({ type => 'replanned', rebind => 0 });
				return;
			}
			my $planned = &JawnOS::Video::Engine::video_engine_replan($build_plan->());
			# A live replan keeps the decoder, relay, clock and stream id: the
			# smooth path. Only a rebind (the output size changed) or an engine
			# that cannot replan falls back to the full plan/seek/start rebuild,
			# whose fresh `stream` frame resets the browser's MediaSource.
			if (ref $planned eq 'HASH' && $planned->{'ok'} && !$planned->{'rebind'}) {
				# A read-ahead run has encoded picture past the playhead, with the
				# old effect baked into it. Flush the lead: seek in place at the live
				# second with the new chain; the announcement resets the browser's
				# MSE (the held frame keeps the picture) and the engine re-encodes
				# from here. Without read-ahead the smooth in-place replan stands.
				if ($st->{'audio_muxed'} && $music_video_readahead_ms > 0) {
					if ($seek_in_place->($st->{'time'}, { flush => 1 })) {
						$reply->({ type => 'replanned', rebind => 0, flush => 1 });
						return;
					}
					# The in-place flush could not run (no relay port, or the
					# engine refused the seek): a full rebuild flushes the lead
					# just as surely, and its fresh stream resets the browser.
					$begin->($st->{'time'});
					return;
				}
				$reply->({ type => 'replanned', rebind => 0 });
				return;
			}
			$begin->($st->{'time'});
		}
		if ($action eq 'stop') {
			$st->{'gen'}++;
			$st->{'closed'} = 1;
			delete $st->{'paused_at'};
			$close_stream->();
			$stop_engine->();
			eval { $c->finish; };
		}
	});

	# The browser draws the picture itself; the only bytes on this wire are the
	# engine's, manager to browser. Nothing comes back as a binary frame.
	$c->on(binary => sub { return; });

	$c->on(finish => sub {
		$st->{'gen'}++;
		$st->{'closed'} = 1;
		$close_stream->();
		$stop_engine->();
	});
});

Manager::app->routes->websocket('/manager/music/stream' => sub ($c) {
	if ($c->param('peer')) {
		my $signatorial = $c->param('signatorial');
		my $rm = ($signatorial ? &subs::db_select('remote_machines', undef, { signatorial => $signatorial })->hashes->[0] : undef);
		unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm)) {
			$c->rendered(403);
			return;
		}
		if (&music_receiving_refused()) {
			$c->rendered(403);
			return;
		}
		my $st = { role => 'remote', source => $signatorial, key => ($c->param('from') || ''), rate => 48000, tx => $c->tx };
		$c->on(text => sub {
			my ($c, $msg) = @_;
			my $d = eval { decode_json $msg } || {};
			my $type = $d->{'type'} || '';
			if ($type eq 'hello') {
				$st->{'file'} = $d->{'file'} || '';
				$st->{'type'} = ($d->{'music_data'} && $d->{'music_data'}->{'type'})
					? $d->{'music_data'}->{'type'}
					: (studio_video_source_video_name($st->{'file'}) ? 'video' : 'audio');
				$st->{'rate'} = &music_stream_rate($d->{'rate'});
				$st->{'codec'} = (($d->{'codec'} || 'pcm') eq 'opus') ? 'opus' : 'pcm';
				my $channel = lc($d->{'channel'} || 'stereo');
				$st->{'channel'} = ($channel eq 'left' || $channel eq 'right') ? $channel : 'stereo';
				# Opus has an encoder and decoder buffer in front of pacat's; the
				# ping measures only the network/player round trip, so the base
				# carries the extra for the remote's estimate.
				$st->{'base'} = ($st->{'codec'} eq 'opus') ? 280 : 80;
				$st->{'music_data'} = $d->{'music_data'};
				&music_stream_watcher_write($d->{'music_data'});
				my $ok = &music_remote_audio_start($st);
				$c->tx->send({text => encode_json({ type => 'ready', key => $st->{'key'}, base => $st->{'base'}, latency_ms => $st->{'base'}, ok => ($ok ? 1 : 0), error => ($st->{'error'} || '') })});
			}
			elsif ($type eq 'mark') {
				# The source's beacon: the media position at the moment the samples
				# around it were sent. It arrives in order with them, so every byte
				# written after it is audio from that position onwards, and the
				# report can say how far behind the player is running.
				my $tot = $st->{'rx_total'} || 0;
				my $prev = $st->{'mark'};
				if ($prev && ($st->{'codec'} || 'pcm') eq 'opus') {
					my $dm = ($d->{'media_ms'} || 0) - ($prev->{'media_ms'} || 0);
					my $db = $tot - ($prev->{'bytes'} || 0);
					if ($dm > 200 && $db > 0) {
						my $cand = $db / $dm;
						$st->{'rx_bpm'} = $cand if !$st->{'rx_bpm'} || $cand > $st->{'rx_bpm'};
					}
				}
				$st->{'mark'} = { seq => ($d->{'seq'} || 0), media_ms => ($d->{'media_ms'} || 0), at => &subs::rightNow(), bytes => $tot };
				# The first beacon after a player (re)start measures the fresh player.
				# Answer it soon instead of waiting for the two-second report, so the
				# source can move the lead before the old pipeline's offset is heard.
				my $started = $st->{'starts'} || 0;
				if (($st->{'early_for'} // -1) != $started) {
					$st->{'early_for'} = $started;
					Mojo::IOLoop->timer(0.4 => sub {
						return unless $st->{'stream'} && !$st->{'paused'};
						&music_rx_report_send($st);
					});
				}
			}
			elsif ($type eq 'ping') {
				$c->tx->send({text => encode_json({ type => 'pong', t => $d->{'t'}, base => (($st->{'base'} || 80) + ($st->{'sink_ms'} || 0)) })});
			}
			elsif ($type eq 'control') {
				my $action = $d->{'action'} || '';
				if ($action eq 'pause') {
					# Opus keeps its decoder alive: the source resumes the same
					# WebM stream, and a new ffmpeg would need a new header.
					if (($st->{'codec'} || 'pcm') ne 'opus') { &music_remote_audio_stop($st, 1); }
					$st->{'paused'} = 1;
					&music_stream_state_write($st);
				}
				elsif ($action eq 'resume') {
					$st->{'paused'} = 0;
					if (($st->{'codec'} || 'pcm') ne 'opus') { &music_remote_audio_start($st); }
					else { &music_stream_state_write($st); }
				}
				elsif ($action eq 'seek' || $action eq 'track' || $action eq 'flush') {
					if ($action eq 'track' && $d->{'file'}) {
						$st->{'file'} = $d->{'file'};
						$st->{'type'} = ($d->{'music_data'} && $d->{'music_data'}->{'type'}) ? $d->{'music_data'}->{'type'} : $st->{'type'};
						$st->{'music_data'} = $d->{'music_data'} if $d->{'music_data'};
						&music_stream_watcher_write($d->{'music_data'}) if $d->{'music_data'};
					}
					# Opus is a continuous WebM stream; seeking or changing the
					# track does not restart its decoder. PCM restarts pacat to
					# flush the buffer (a seek, a new track, or the source's flush
					# after it dropped a stale backlog).
					if (($st->{'codec'} || 'pcm') ne 'opus' && !$st->{'paused'}) {
						&music_remote_audio_stop($st, 1);
						&music_stream_state_write($st);
						&music_remote_audio_start($st);
					}
					elsif (($st->{'codec'} || 'pcm') eq 'opus') { &music_stream_state_write($st); }
				}
				elsif ($action eq 'stop') {
					&music_remote_audio_stop($st, 0);
				}
			}
		});
		$c->on(binary => sub { my ($c, $msg) = @_; &music_remote_write($st, $msg); });
		$c->on(finish => sub { &music_remote_audio_stop($st, 0); });
		return;
	}

	unless ($c->session('authentication') eq 'approved') {
		$c->rendered(403);
		return;
	}
	my $st = { role => 'source', clients => {} };
	$c->on(text => sub {
		my ($c, $msg) = @_;
		my $d = eval { decode_json $msg } || {};
		my $type = $d->{'type'} || '';
		if ($type eq 'hello') {
			$st->{'hello'} = $d;
			$st->{'started'} = 1;
			&music_source_sync_outputs($c, $st, $d->{'outputs'} || [], $d->{'channels'});
		}
		elsif ($type eq 'outputs') {
			&music_source_sync_outputs($c, $st, $d->{'outputs'} || [], $d->{'channels'});
		}
		elsif ($type eq 'sync_report') {
			&music_sync_log('source', '', $d);
		}
		elsif ($type eq 'mark') {
			# The beacon rides the same socket as the audio, so every receiver sees
			# it in order with the samples whose position it names.
			&music_source_forward($st, $d);
		}
		elsif ($type eq 'control') {
			if (($d->{'action'} || '') eq 'track') {
				$st->{'hello'}->{'file'} = $d->{'file'} if $d->{'file'};
				$st->{'hello'}->{'music_data'} = $d->{'music_data'} if $d->{'music_data'};
			}
			&music_source_forward($st, $d);
			&music_source_close($st) if (($d->{'action'} || '') eq 'stop');
		}
	});
	$c->on(binary => sub {
		my ($c, $msg) = @_;
		return unless $st->{'started'};
		foreach my $key (keys %{$st->{'clients'}}) {
			my $cl = $st->{'clients'}->{$key};
			next unless $cl->{'up'} && $cl->{'tx'} && $cl->{'tx'}->is_websocket;
			# a stalled remote must not grow this worker's buffer without bound
			next if length($cl->{'tx'}->{write} // '') > 1_000_000;
			eval { $cl->{'tx'}->send({binary => $msg}); };
		}
	});
	$c->on(finish => sub { &music_source_close($st); });
});

# ---- Studio video: the engine's preview on a websocket ---------------------
#
# The Studio page owns the plan and the controls, the engine owns the picture,
# and this socket is the one wire between them. Text in is a command (plan,
# start, stop, switch, status, param); the engine's reply goes back unchanged as one
# text frame. A plan may name its `source` instead of a whole plan: test,
# path, take or music, resolved here to an absolute server path (see
# studio_video_source_resolve) so a browser blob never reaches the engine.
# After a successful start the manager reads the engine's loopback
# preview sink and forwards each frame as one binary message, exact bytes and
# all: a 32-byte JVID header plus `stride * height` RGBA bytes (sink.rs).
#
# The engine is not started from here. perl/Video.pl supervises it; a missing
# engine is an answer the browser can show, not a reason to spawn one.

our $studio_video_frame_cap  = 64 * 1024 * 1024;
our $studio_video_poll_tries = 20;
our $studio_video_poll_delay = 0.1;

# A camera id names one publish sink (and one map key) on the browser wire, so
# it is bounded and drawn from the characters every layer can carry unchanged.
our $studio_video_publish_id_max = 64;

sub studio_video_id {
	my ($id) = @_;
	return undef unless defined $id && !ref $id && length $id
		&& length($id) <= $studio_video_publish_id_max
		&& $id =~ /\A[A-Za-z0-9_.:-]+\z/;
	return $id;
}

# The engine's `publish_ports` map, narrowed to the ids and ports this manager
# can dial. A bad pair is dropped; a bad map must not break a plan's reply.
sub studio_video_publish_ports {
	my ($raw) = @_;
	my %ports;
	return \%ports unless ref $raw eq 'HASH';
	for my $key (keys %$raw) {
		my $id = studio_video_id($key);
		next unless defined $id;
		my $port = $raw->{$key};
		next unless defined $port && !ref $port && $port =~ /\A\d+\z/;
		$port += 0;
		next unless $port > 0 && $port < 65536;
		$ports{$id} = $port;
	}
	return \%ports;
}

# One browser camera frame: [u8 id_len][id utf8][u32 BE payload_len][RGBA].
# Returns the id, the RGBA bytes and an error sentence for a frame that cannot
# be trusted. The cap is checked from the declared length, before the payload
# is copied, so a hostile length never grows this worker.
sub studio_video_publish_frame {
	my ($msg) = @_;
	return (undef, undef, 'the camera frame is empty')
		unless defined $msg && length $msg;
	my $id_len = unpack('C', substr($msg, 0, 1));
	return (undef, undef, 'the camera frame has no camera id')
		unless $id_len >= 1 && $id_len <= $studio_video_publish_id_max;
	return (undef, undef, 'the camera frame header is incomplete')
		if length($msg) < 1 + $id_len + 4;
	my $id = substr($msg, 1, $id_len);
	return (undef, undef, 'the camera frame has an invalid camera id')
		unless defined studio_video_id($id);
	my $length = unpack('N', substr($msg, 1 + $id_len, 4));
	return (undef, undef, 'the camera frame is larger than this manager forwards')
		if $length > $studio_video_frame_cap;
	return (undef, undef, 'the camera frame is incomplete')
		unless $length == length($msg) - (1 + $id_len + 4);
	return (undef, undef, 'the camera frame has no pixels')
		unless $length;
	return ($id, substr($msg, 1 + $id_len + 4), undef);
}

# One complete frame at a time out of a byte stream. Returns the frames that are
# whole, the bytes that belong to the next one, and an error for a header that
# cannot be trusted (magic, version, dimensions, size). Two wire shapes share
# the stream: raw JVID is self-describing (width, height, stride), while MVID is
# a fixed 16-byte Motion-JPEG header followed by one image, so its end is the
# JPEG's EOI. A partial header or image is not an error; it waits for the next
# read. An unknown magic or a bad JPEG start drops the buffer, because neither
# shape carries a marker to resynchronise on. The JVID size test divides rather
# than multiplies so a hostile 32-bit product cannot wrap.
sub studio_video_frames {
	my ($buffer) = @_;
	$buffer = '' unless defined $buffer;
	my @frames;
	while (length($buffer) >= 4) {
		my $magic = substr($buffer, 0, 4);
		if ($magic eq 'DIVM') {
			last if length($buffer) < 16;
			if (length($buffer) >= 18 && substr($buffer, 16, 2) ne "\xFF\xD8") {
				return (\@frames, '', 'the video program frame is not a JPEG');
			}
			last if length($buffer) < 18;
			my $end = index($buffer, "\xFF\xD9", 18);
			if ($end < 0) {
				return (\@frames, '', 'the video program frame is larger than this manager forwards')
					if length($buffer) > $studio_video_frame_cap;
				last;
			}
			push @frames, substr($buffer, 0, $end + 2);
			substr($buffer, 0, $end + 2) = '';
			next;
		}
		last if length($buffer) < 32;
		return (\@frames, '', 'the video preview frame does not start with JVID or DIVM')
			unless $magic eq 'JVID';
		my $version = unpack('n', substr($buffer, 4, 2));
		return (\@frames, '', 'the video preview frame version is not supported')
			unless $version == 1;
		my $width  = unpack('N', substr($buffer, 8, 4));
		my $height = unpack('N', substr($buffer, 12, 4));
		my $stride = unpack('N', substr($buffer, 16, 4));
		return (\@frames, '', 'the video preview frame has no size')
			unless $width && $height;
		return (\@frames, '', 'the video preview frame is larger than this manager forwards')
			if $width > int($studio_video_frame_cap / 4)
			|| $height > $studio_video_frame_cap
			|| $stride > int($studio_video_frame_cap / $height);
		return (\@frames, '', 'the video preview frame stride is narrower than its width')
			unless $stride >= $width * 4;
		my $len = $stride * $height;
		last if length($buffer) < 32 + $len;
		push @frames, substr($buffer, 0, 32 + $len);
		substr($buffer, 0, 32 + $len) = '';
	}
	return (\@frames, $buffer, undef);
}

# ---- Studio video: what the preview shows ----------------------------------
#
# A browser cannot hand a blob URL to the engine, so the manager resolves every
# source to an absolute path on this machine before the plan is forwarded. The
# media roots are the same ones /file_open and Music use (subs::media_path_allowed);
# no new root is invented here. A take file is the one exception: it is served by
# /manager/studio/take_file, whose own helper is the authority on that folder.
#
# The extension list mirrors the video half of %Manager::media_type_for_ext. It
# is the manager's only judgement before the engine probes the stream; a file
# with a video name that is not really video is still refused by ffprobe.
our %studio_video_source_ext = map { $_ => 1 } qw(mp4 m4v mkv webm mov wmv avi mpg mpeg ts m2ts mts 3gp 3g2 ogv flv asf qt m2v vob);

sub studio_video_source_video_name {
	my ($path) = @_;
	return 0 unless defined $path && !ref $path && length $path;
	my $base = $path;
	$base =~ s{.*/}{}s;
	# A sealed file is still the media it wraps: a single trailing .enc is not
	# part of its name, so x.webm.enc is named a video exactly as x.webm is.
	$base =~ s/\.enc\z//i;
	return 0 unless $base =~ /\.([A-Za-z0-9]+)\z/;
	return $studio_video_source_ext{ lc $1 } ? 1 : 0;
}

# A path from the browser, resolved and checked. Absolute, no `..` component,
# an existing readable video file inside a media root. The root check resolves
# symlinks, so a link inside a root cannot point out of it.
sub studio_video_source_file {
	my ($path) = @_;
	return ('the video source needs an absolute path', undef)
		unless defined $path && !ref $path && length $path;
	return ('the video source path must be absolute', undef)
		unless $path =~ m{\A/};
	return ('the video source path may not contain ..', undef)
		if $path =~ m{(?:\A|/)\.\.(?:/|\z)};
	return ('the video source is not a video file', undef)
		unless studio_video_source_video_name($path);
	# A sealed file's bytes are not what ffmpeg reads: the container has to be
	# opened first, which the engine cannot do yet. Say so plainly rather than
	# hand it a path it will fail on, or call it "not a video file" when the
	# name says it plainly is one.
	return ('the video is sealed; the engine cannot read it yet', undef)
		if $path =~ /\.enc\z/i;
	return ('the video source file does not exist', undef)
		unless -e $path && -f $path;
	return ('the video source file cannot be read', undef)
		unless -r $path;
	return ('the video source is outside the media folders', undef)
		unless &subs::media_path_allowed($path);
	my $abs = Cwd::abs_path($path);
	return ('the video source could not be resolved', undef)
		unless defined $abs && length $abs;
	return (undef, { kind => 'ffmpeg', path => $abs });
}

# ---- Music video: the server's ffprobe capability probe ---------------------
#
# The browser cannot see inside a file, so it cannot know which container and
# codecs it holds. ffprobe answers exactly that: the container, the video and
# audio stream codecs, and the RFC 6381 strings the browser's canPlayType /
# isTypeSupported need. One bounded run per file, cached by path, size and
# mtime so a reconnecting window does not re-probe. A sealed file never reaches
# here (studio_video_source_file refuses it first); the probe reads plaintext
# only.
my %music_video_probe_cache;

sub music_video_probe {
	my ($path) = @_;
	return undef unless defined $path && !ref $path && length $path;
	my @stat = stat($path);
	return undef unless @stat && -f _;
	my $key = join("\0", $path, $stat[7], $stat[9]);
	return $music_video_probe_cache{$key} if exists $music_video_probe_cache{$key};
	my $json = _music_video_probe_json($path);
	my $facts = defined $json ? _music_video_probe_facts($json, $path) : undef;
	$music_video_probe_cache{$key} = $facts;
	return $facts;
}

# One bounded ffprobe run. The child writes the JSON to a pipe; five seconds or
# a killed child is a failed probe, never a hung worker. An unreadable file and
# a missing ffprobe both fall out as undef.
sub _music_video_probe_json {
	my ($path) = @_;
	pipe(my $read_fh, my $write_fh) or return undef;
	my $pid = fork();
	unless (defined $pid) {
		close $read_fh;
		close $write_fh;
		return undef;
	}
	unless ($pid) {
		close $read_fh;
		open(STDOUT, '>&', $write_fh) or POSIX::_exit(127);
		open(STDERR, '>', File::Spec->devnull) or POSIX::_exit(127);
		close $write_fh;
		exec('ffprobe', '-v', 'error', '-show_streams', '-show_format', '-of', 'json', $path)
			or POSIX::_exit(127);
	}
	close $write_fh;
	my $output = '';
	my $ok = eval {
		local $SIG{ALRM} = sub { die "probe timeout\n" };
		alarm 5;
		local $/;
		$output = <$read_fh> // '';
		alarm 0;
		1;
	};
	alarm 0;
	if (!$ok) {
		kill 'KILL', $pid;
		close $read_fh;
		waitpid($pid, 0);
		return undef;
	}
	close $read_fh;
	waitpid($pid, 0);
	return undef unless $? == 0;
	return length $output ? $output : undef;
}

# The ffprobe JSON into the one shape the client reads. An empty probe (no
# format and no streams) is a failure, not an empty file.
sub _music_video_probe_facts {
	my ($json, $path) = @_;
	my $data = eval { decode_json($json) };
	return undef unless ref $data eq 'HASH';
	my $format = ref $data->{'format'} eq 'HASH' ? $data->{'format'} : {};
	my $streams = ref $data->{'streams'} eq 'ARRAY' ? $data->{'streams'} : [];
	my ($video) = grep { ref $_ eq 'HASH' && ($_->{'codec_type'} // '') eq 'video' } @{$streams};
	my ($audio) = grep { ref $_ eq 'HASH' && ($_->{'codec_type'} // '') eq 'audio' } @{$streams};
	my $format_name = $format->{'format_name'} // '';
	return undef unless length($format_name) || @{$streams};

	my ($container, $container_mime) = _music_video_container($path, $format_name);

	my $video_codec = $video ? ($video->{'codec_name'} // '') : '';
	my $audio_codec = $audio ? ($audio->{'codec_name'} // '') : '';

	my %video_codec_string = (
		hevc  => 'hvc1',
		vp9   => 'vp09.00.10.08',
		vp8   => 'vp8',
		mpeg4 => 'mp4v',
		av1   => 'av01.0.05M.08',
	);
	my %audio_codec_string = (
		aac    => 'mp4a.40.2',
		opus   => 'opus',
		mp3    => 'mp4a.40.34',
		vorbis => 'vorbis',
		ac3    => 'ac-3',
	);
	my $video_string = ($video_codec eq 'h264')
		? _music_video_h264_codec($video)
		: ($video_codec_string{$video_codec} // '');
	my $audio_string = $audio_codec_string{$audio_codec} // '';

	my $video_mime = (length($video_string) && length($container_mime))
		? $container_mime . '; codecs="' . $video_string . '"' : '';
	my $audio_mime = (length($audio_string) && length($container_mime))
		? $container_mime . '; codecs="' . $audio_string . '"' : '';

	my $fps = 0;
	if ($video) {
		for my $rate_key (qw(avg_frame_rate r_frame_rate)) {
			my $r = _music_video_rate($video->{$rate_key});
			if ($r > 0) { $fps = $r; last; }
		}
	}

	return {
		container      => $container,
		format         => $format_name,
		video_codec    => $video_codec,
		audio_codec    => $audio_codec,
		width          => $video ? int($video->{'width'} // 0) : 0,
		height         => $video ? int($video->{'height'} // 0) : 0,
		fps            => $fps,
		duration       => _music_video_duration($format, $video, $audio),
		container_mime => $container_mime,
		video_mime     => $video_mime,
		audio_mime     => $audio_mime,
	};
}

# The container family and its MIME. The path's extension decides: ffprobe
# reports "matroska,webm" for both WebM and a general MKV, and an MKV carrying
# H.264/AAC is not a WebM the browser can open. Only a .webm name earns the
# browser's WebM MIME; a .mkv (or an unknown name whose format is matroska/webm)
# is matroska/video-x-matroska, which the client gate sends to the engine. An
# unknown container has no MIME, so the client has nothing to ask the browser and
# falls to the engine too.
sub _music_video_container {
	my ($path, $name) = @_;
	my $base = defined $path && !ref $path ? $path : '';
	$base =~ s{.*/}{}s;
	$base =~ s/\.enc\z//i;
	my $ext = ($base =~ /\.([A-Za-z0-9]+)\z/) ? lc $1 : '';

	return ('webm', 'video/webm') if $ext eq 'webm';
	return ('matroska', 'video/x-matroska') if $ext eq 'mkv';
	return ('mp4', 'video/mp4')
		if $ext eq 'mp4' || $ext eq 'm4v' || $ext eq 'mov';
	return ('avi', 'video/x-msvideo') if $ext eq 'avi';
	return ('mpeg', 'video/mpeg') if $ext eq 'mpg' || $ext eq 'mpeg';
	return ('ogg', 'video/ogg') if $ext eq 'ogv';
	return ('mpegts', 'video/mp2t') if $ext eq 'ts' || $ext eq 'm2ts' || $ext eq 'mts';
	return ('flv', 'video/x-flv') if $ext eq 'flv';
	return ('asf', 'video/x-ms-asf') if $ext eq 'asf';
	return ('asf', 'video/x-ms-wmv') if $ext eq 'wmv';
	return ('mp4', 'video/3gpp') if $ext eq '3gp';
	return ('mp4', 'video/3gpp2') if $ext eq '3g2';
	return ('mp4', 'video/mp4') if $ext eq 'qt';
	return ('mpeg', 'video/mpeg') if $ext eq 'm2v' || $ext eq 'vob';

	# No recognised extension: let the probed format choose, but never claim a
	# WebM without a .webm name.
	my @names = map { lc } split /,/, ($name // '');
	my %has = map { $_ => 1 } @names;
	return ('matroska', 'video/x-matroska') if $has{'matroska'} || $has{'webm'};
	return ('mp4', 'video/mp4')
		if $has{'mp4'} || $has{'mov'} || $has{'m4a'} || $has{'3gp'} || $has{'3g2'} || $has{'mj2'};
	return ('ogg', 'video/ogg') if $has{'ogg'};
	return ('mpegts', 'video/mp2t') if $has{'mpegts'};
	return ('flv', 'video/x-flv') if $has{'flv'};
	return ('asf', 'video/x-ms-asf') if $has{'asf'};
	return ('avi', 'video/x-msvideo') if $has{'avi'};
	return ('mpeg', 'video/mpeg') if grep { $_ =~ /mpeg/ } @names;
	return ('other', '');
}

# The exact avc1.PPCCLL for an H.264 stream, from ffprobe's profile and level. A
# fixed baseline string would tell the client gate it can decode a High 10 file,
# so the profile byte is the stream's real profile and the level byte its real
# level. The plain baseline constant is only the fallback when ffprobe names
# neither.
sub _music_video_h264_codec {
	my ($stream) = @_;
	return 'avc1.42E01E' unless ref $stream eq 'HASH';
	my $level = $stream->{'level'};
	return 'avc1.42E01E'
		unless defined $level && !ref $level && $level =~ /\A\d+\z/ && $level <= 255;
	my $name = lc($stream->{'profile'} // '');
	$name =~ s/\s+/ /g;
	$name =~ s/\s+(?:predictive|intra)\z//;
	my %profile_idc = (
		'baseline'             => 0x42,
		'constrained baseline' => 0x42,
		'main'                 => 0x4D,
		'high'                 => 0x64,
		'high 10'              => 0x6E,
		'high 4:2:2'           => 0x7A,
		'high 4:4:4'           => 0xF4,
	);
	my $idc = $profile_idc{$name};
	return 'avc1.42E01E' unless defined $idc;
	my $constraint = ($name eq 'constrained baseline') ? 0xE0 : 0x00;
	return sprintf('avc1.%02X%02X%02X', $idc, $constraint, $level);
}

# ffprobe rates are "num/den" or a plain number; anything unreadable is 0.
sub _music_video_rate {
	my ($rate) = @_;
	return 0 unless defined $rate && !ref $rate && length $rate;
	if ($rate =~ m{\A(\d+)/(\d+)\z}) {
		my ($num, $den) = ($1, $2);
		return 0 unless $den > 0;
		return $num / $den;
	}
	return 0 + $rate if $rate =~ /\A\d+(?:\.\d+)?\z/;
	return 0;
}

# The container's duration first, then a stream's. 0 when none is readable.
sub _music_video_duration {
	my ($format, $video, $audio) = @_;
	my @candidates = ( $format->{'duration'} );
	push @candidates, $video->{'duration'} if ref $video eq 'HASH';
	push @candidates, $audio->{'duration'} if ref $audio eq 'HASH';
	foreach my $d (@candidates) {
		next unless defined $d && !ref $d && $d =~ /\A\d+(?:\.\d+)?\z/;
		return 0 + $d;
	}
	return 0;
}

# A take's src is only accepted when a server holds the bytes. A blob is the
# browser's own scratch space: the take must be saved or imported first.
sub studio_video_source_take {
	my ($src) = @_;
	return ('the selected take has no source', undef)
		unless defined $src && !ref $src && length $src;
	return ('the take is still a browser blob; save or import it as a server file first', undef)
		if $src =~ /\Ablob:/i;
	require Mojo::URL;
	my $url = eval { Mojo::URL->new($src) };
	return ('the selected take is not a server file URL', undef) unless $url;
	my $path = $url->path->to_string // '';
	if ($path eq '/manager/studio/take_file') {
		return ('the recorded takes cannot be read on this machine', undef)
			unless defined &Manager::studio_engine_take_source_path;
		my $abs = &Manager::studio_engine_take_source_path($src);
		return ('the selected take is not a recorded take on this machine', undef)
			unless defined $abs && length $abs;
		# The take route serves the engine's WAV or a browser video take; the
		# engine needs a video stream, so an audio take is refused here.
		return ('the selected take is audio, not a video file', undef)
			unless studio_video_source_video_name($abs);
		return (undef, { kind => 'ffmpeg', path => $abs });
	}
	if ($path eq '/file_open') {
		my $file = $url->query->param('file');
		return ('the file link has no file name', undef)
			unless defined $file && !ref $file && length $file;
		return studio_video_source_file($file);
	}
	return ('the selected take must be a recorded file or an imported file; save or import it as a server file first', undef);
}

# The Music app's player cache is written by the browser that is playing, so it
# is the only honest answer to "what is Music playing" from another app. When
# the helper is absent, or the track lives on a peer, this says so instead of
# guessing at a path.
sub studio_video_source_music {
	return ('the current Music track cannot be read on this machine', undef)
		unless defined &Manager::music_transport_state;
	my $state = eval { &Manager::music_transport_state() };
	return ('the current Music track could not be read', undef)
		unless ref $state eq 'HASH';
	my $file = $state->{'file'};
	return ('Music is not playing a track', undef)
		unless defined $file && !ref $file && length $file;
	return ('the current Music track is on another machine', undef)
		if defined $state->{'remote_uuid'} && length $state->{'remote_uuid'};
	# The cache normally holds a bare path, but a saved take can be a file_open
	# URL; resolve both through the same checks.
	if ($file =~ m{\A/file_open\?}) {
		require Mojo::URL;
		my $url = eval { Mojo::URL->new($file) };
		return ('the current Music track link could not be read', undef) unless $url;
		my $path = $url->path->to_string // '';
		return ('the current Music track link could not be read', undef)
			unless $path eq '/file_open';
		$file = $url->query->param('file');
		return ('the current Music track link has no file name', undef)
			unless defined $file && !ref $file && length $file;
	}
	return studio_video_source_file($file);
}

# One source object in, one engine source out, or one sentence that says why
# not. Returns (error, spec).
sub studio_video_source_resolve {
	my ($source) = @_;
	return ('the studio video source must be one object', undef)
		unless ref $source eq 'HASH';
	my $kind = $source->{'kind'};
	$kind = '' unless defined $kind && !ref $kind;
	return (undef, { kind => 'test', width => 320, height => 240, fps => 15, frames => 300 })
		if $kind eq 'test';
	if ($kind eq 'publish') {
		# A camera is a publish sink the engine already owns: the id is the
		# whole source, so no file path is resolved here.
		my $id = studio_video_id($source->{'id'});
		return ('the video publish source needs a bounded camera id', undef)
			unless defined $id;
		return (undef, { kind => 'publish', id => $id });
	}
	if ($kind eq 'camera') {
		# A native V4L2 camera the engine opens itself. The device must be a
		# bounded node under /dev/; the engine refuses the same shape again
		# before ffmpeg is spawned, so the manager only keeps the wire clean.
		my $device = $source->{'device'};
		$device = '' unless defined $device && !ref $device;
		return ('the camera source needs a device under /dev/ (for example /dev/video0)', undef)
			unless $device =~ m{\A/dev/[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z};
		my %bounds = (
			width  => [ 1280, 16, 8192 ],
			height => [ 720, 16, 8192 ],
			fps    => [ 15, 1, 60 ],
		);
		my %spec = ( kind => 'camera', device => $device );
		for my $key (qw(width height fps)) {
			my ($default, $min, $max) = @{ $bounds{$key} };
			my $value = $source->{$key};
			$value = $default unless defined $value && !ref $value && length $value;
			return ("the camera source $key must be an integer from $min to $max", undef)
				unless !ref $value && $value =~ /\A\d+\z/ && $value >= $min && $value <= $max;
			$spec{$key} = $value + 0;
		}
		return (undef, \%spec);
	}
	return studio_video_source_file($source->{'path'}) if $kind eq 'path';
	return studio_video_source_take($source->{'src'}) if $kind eq 'take';
	return studio_video_source_music() if $kind eq 'music';
	return ('the video source must be test, path, take, music, publish or camera', undef);
}

# Defaults and caps for a switch's transition. A field the browser sends as
# something other than its wire type falls back to the default rather than
# refusing a source the manager already resolved; an unknown field is dropped.
our $studio_video_switch_default_ms   = 500;
our $studio_video_switch_max_ms       = 10_000;
our $studio_video_switch_max_feather  = 1024;

# One transition in, one engine transition out. The browser sends what the
# Cut/Fade/Wipe/Blend and Duration controls hold; this narrows it to the
# mixer's wire (kind, duration_ms, for a wipe its edge direction and softness,
# and for a blend its math mode).
sub studio_video_switch_transition {
	my ($raw) = @_;
	$raw = {} unless ref $raw eq 'HASH';
	my $kind = $raw->{'kind'};
	$kind = 'cut'
		unless defined $kind && !ref $kind && $kind =~ /\A(?:cut|fade|wipe|blend)\z/;
	my $duration = $raw->{'duration_ms'};
	$duration = $studio_video_switch_default_ms
		unless defined $duration && !ref $duration && $duration =~ /\A[0-9]+\z/;
	$duration = 0 + $duration;
	$duration = 1 if $duration < 1;
	$duration = $studio_video_switch_max_ms if $duration > $studio_video_switch_max_ms;
	my %transition = (kind => $kind, duration_ms => $duration);
	if ($kind eq 'wipe') {
		my $direction = $raw->{'direction'};
		$direction = 'left'
			unless defined $direction && !ref $direction
			&& $direction =~ /\A(?:left|right|up|down)\z/;
		my $feather = $raw->{'feather'};
		$feather = 0
			unless defined $feather && !ref $feather && $feather =~ /\A[0-9]+\z/;
		$feather = 0 + $feather;
		$feather = $studio_video_switch_max_feather
			if $feather > $studio_video_switch_max_feather;
		$transition{'direction'} = $direction;
		$transition{'feather'} = $feather;
	}
	if ($kind eq 'blend') {
		my $mode = $raw->{'mode'};
		$mode = 'multiply'
			unless defined $mode && !ref $mode
			&& $mode =~ /\A(?:normal|multiply|screen|overlay|add|difference)\z/;
		$transition{'mode'} = $mode;
	}
	return \%transition;
}

# ---- Studio video: the engine's overlay stage ------------------------------
#
# The engine composites one tightly packed RGBA8 image over the program. A
# browser cannot hand it a filesystem path, so it sends a PNG data URL and the
# manager owns the two files in between: a fixed PNG and the raw RGBA
# ImageMagick writes beside it, both under ~/.president. A fixed name is what
# keeps a request from leaking a file; each request overwrites the last one, and
# both are removed once the engine has the pixels in memory.
our $studio_video_overlay_max_bytes     = 8 * 1024 * 1024;
our $studio_video_overlay_max_dimension = 8192;
our $studio_video_overlay_max_rgba      = 64 * 1024 * 1024;

sub studio_video_overlay_paths {
	my $dir = &subs::home('~/.president');
	$dir = '' unless defined $dir;
	$dir =~ s{/+\z}{};
	return ($dir . '/video-overlay.png', $dir . '/video-overlay.rgba', $dir);
}

# A tool on PATH, the same order the box already uses for ImageMagick (7's
# `magick`, then the traditional `convert`). A miss is not an error here; the
# caller answers ok:0 and the browser keeps its client-side overlay.
sub studio_video_overlay_tool {
	my ($name) = @_;
	my $path = $ENV{'PATH'} // '';
	for my $dir (split /:/, $path) {
		next unless length $dir;
		my $candidate = "$dir/$name";
		return $candidate if -f $candidate && -x $candidate;
	}
	return undef;
}

# PNG in, raw RGBA out at exactly width*height*4 bytes. `magick` first, then
# `convert`; a nonzero exit or a missing/short file is a refusal, never a
# half-written overlay.
sub studio_video_overlay_convert {
	my ($png, $rgba) = @_;
	unlink $rgba if -e $rgba;
	for my $name (qw(magick convert)) {
		my $tool = studio_video_overlay_tool($name);
		next unless defined $tool;
		my $status = system($tool, $png, '-depth', '8', "RGBA:$rgba");
		return 1 if $status == 0 && -f $rgba && -s $rgba;
		unlink $rgba if -e $rgba;
	}
	return 0;
}

# The IHDR width and height. The signature and chunk name are checked here so
# a base64 blob that is not really a PNG never reaches ImageMagick.
sub studio_video_overlay_dimensions {
	my ($bytes) = @_;
	return (0, 0)
		unless defined $bytes && length($bytes) >= 24
		&& substr($bytes, 0, 8) eq "\x89PNG\r\n\x1a\n"
		&& substr($bytes, 12, 4) eq 'IHDR';
	return unpack('NN', substr($bytes, 16, 8));
}

# A rendered overlay is raw RGBA the renderer owns; the engine takes the file's
# path, so the manager hands it over and removes it once the engine has the
# pixels in memory. The PNG data URL below stays the first path, so an existing
# browser is unchanged; a headless spec is only rendered when no png was sent.
sub studio_video_overlay_render {
	my ($d) = @_;
	my $loaded = eval { require JawnOS::Video::Overlay; 1 };
	return { ok => 0, error => 'the studio overlay renderer is not available on this machine' }
		unless $loaded;
	my @rendered = eval { JawnOS::Video::Overlay::render($d->{'spec'}) };
	my ($error, $rgba_path, $width, $height) = @rendered;
	return { ok => 0, error => $error }
		if defined $error;
	return { ok => 0, error => 'the studio overlay could not be rendered' }
		unless @rendered && defined $rgba_path && length $rgba_path
		&& defined $width && $width && defined $height && $height;
	my $answer = &JawnOS::Video::Engine::video_engine_command({
		cmd     => 'video',
		action  => 'overlay',
		path    => $rgba_path,
		width   => $width,
		height  => $height,
		x       => 0,
		y       => 0,
		opacity => 100,
	});
	eval { JawnOS::Video::Overlay::cleanup($rgba_path) };
	return $answer;
}

# No png clears the engine's overlay. A png is the only input accepted, and it
# must be a PNG data URL whose decoded bytes are within the cap and whose side
# is within the engine's 8192 limit. The browser's x/y/opacity are copied with
# the engine's own defaults and bounds. A spec instead of a png is rendered here.
sub studio_video_overlay_command {
	my ($d) = @_;
	$d = {} unless ref $d eq 'HASH';
	if (!(exists $d->{'png'} && defined $d->{'png'}) && ref $d->{'spec'} eq 'HASH') {
		return studio_video_overlay_render($d);
	}
	return &JawnOS::Video::Engine::video_engine_command({
		cmd    => 'video',
		action => 'overlay',
	}) unless exists $d->{'png'} && defined $d->{'png'};

	my $png = $d->{'png'};
	return { ok => 0, error => 'the overlay image must be a PNG data URL' }
		unless !ref $png && $png =~ /\Adata:image\/png;base64,([A-Za-z0-9+\/]+={0,2})\z/;
	my $encoded = $1;

	# The cap is applied to the encoded text before decoding, so a hostile data
	# URL is refused without allocating its decoded size.
	my $max_encoded = int($studio_video_overlay_max_bytes * 4 / 3) + 4;
	return { ok => 0, error => 'the overlay image is too large' }
		if length($encoded) > $max_encoded;

	my $bytes = MIME::Base64::decode_base64($encoded);
	return { ok => 0, error => 'the overlay image is too large' }
		if !defined $bytes || length($bytes) > $studio_video_overlay_max_bytes;
	my ($width, $height) = studio_video_overlay_dimensions($bytes);
	return { ok => 0, error => 'the overlay image is not a PNG' }
		unless $width && $height;
	return { ok => 0, error => "the overlay image is larger than $studio_video_overlay_max_dimension pixels on a side" }
		if $width > $studio_video_overlay_max_dimension
		|| $height > $studio_video_overlay_max_dimension;
	return { ok => 0, error => 'the overlay image is larger than the engine accepts' }
		if $width * $height * 4 > $studio_video_overlay_max_rgba;

	my $x = (defined $d->{'x'} && !ref $d->{'x'} && $d->{'x'} =~ /\A-?[0-9]+\z/)
		? 0 + $d->{'x'} : 0;
	$x = -1_000_000 if $x < -1_000_000;
	$x = 1_000_000 if $x > 1_000_000;
	my $y = (defined $d->{'y'} && !ref $d->{'y'} && $d->{'y'} =~ /\A-?[0-9]+\z/)
		? 0 + $d->{'y'} : 0;
	$y = -1_000_000 if $y < -1_000_000;
	$y = 1_000_000 if $y > 1_000_000;
	my $opacity = (defined $d->{'opacity'} && !ref $d->{'opacity'} && $d->{'opacity'} =~ /\A[0-9]+\z/)
		? 0 + $d->{'opacity'} : 100;
	$opacity = 100 if $opacity > 100;

	my ($png_path, $rgba_path, $dir) = studio_video_overlay_paths();
	return { ok => 0, error => 'the overlay image has no temporary folder' }
		unless length $dir && length $png_path && length $rgba_path;
	unless (-d $dir) {
		eval { File::Path::make_path($dir); };
	}
	return { ok => 0, error => 'the overlay image could not be stored' }
		unless -d $dir && -w $dir;

	my $fh;
	my $stored = open($fh, '>:raw', $png_path) && (print {$fh} $bytes) && close($fh);
	return { ok => 0, error => 'the overlay image could not be stored' }
		unless $stored;

	my $converted = studio_video_overlay_convert($png_path, $rgba_path);
	unlink $png_path if -e $png_path;
	unless ($converted) {
		unlink $rgba_path if -e $rgba_path;
		return { ok => 0, error => 'the overlay image could not be converted to RGBA (ImageMagick is required)' };
	}

	# A converter that ignored the declared size would hand the engine a file it
	# refuses anyway; refusing here keeps a bad file off the engine's path.
	my $expected = $width * $height * 4;
	my $actual = -s $rgba_path;
	unless (defined $actual && $actual == $expected) {
		unlink $rgba_path if -e $rgba_path;
		return { ok => 0, error => 'the overlay image did not convert to the expected size' };
	}

	my $answer = &JawnOS::Video::Engine::video_engine_command({
		cmd     => 'video',
		action  => 'overlay',
		path    => $rgba_path,
		width   => $width,
		height  => $height,
		x       => $x,
		y       => $y,
		opacity => $opacity,
	});
	unlink $rgba_path if -e $rgba_path;
	return $answer;
}

# ---- Studio video: the engine's own take ------------------------------------
#
# Unlike the browser recorder, this take is written by the engine after its
# overlay stage, so effects, switches and the overlay are in the file. The
# manager owns the name: it resolves the recording folder and reserves an empty
# .webm there, and the engine overwrites that reservation. A refused start
# removes the empty file, so a failed record never leaves a phantom take.
# Arming does not need a running engine; the engine's answer is the verdict.
our $studio_video_record_crf = 30;

# The browser sends a JSON boolean; a form or an older client may send 1/0 or
# true/false. Anything else is not an answer, rather than a guess.
sub studio_video_record_on {
	my ($on) = @_;
	return undef unless defined $on;
	if (ref $on) {
		# Mojo::JSON hands back JSON::PP::Boolean here, or its own _Bool on an
		# older stack; any other object is not an answer.
		return undef
			unless eval { $on->isa('JSON::PP::Boolean') || $on->isa('Mojo::JSON::_Bool') };
		return $on ? 1 : 0;
	}
	(my $word = lc "$on") =~ s/\A\s+|\s+\z//g;
	return 1 if $word eq 'true' || $word eq 'on' || $word eq 'yes' || $word eq '1';
	return 0 if $word eq 'false' || $word eq 'off' || $word eq 'no' || $word eq '0';
	return undef;
}

# The helper the upload route uses names the file. When it is not loaded (a
# focused test, or a worker that never loaded that route) the same shape is
# reserved here, O_EXCL, so a concurrent record cannot take the name.
sub studio_video_record_reserve {
	my ($folder) = @_;
	if (defined &Manager::studio_video_take_reserve) {
		return &Manager::studio_video_take_reserve($folder, 1, 'webm');
	}
	my $epoch = time();
	my $n = 1;
	while (1) {
		my $name = &subs::path_name("studio-take-$epoch-$n.webm");
		my $path = File::Spec->catfile($folder, $name);
		if (sysopen(my $fh, $path, O_WRONLY | O_CREAT | O_EXCL, 0666)) {
			close $fh;
			return (undef, $path);
		}
		if ($!{EEXIST}) { $n++; next; }
		return ("the recording folder could not reserve a video take: $!", undef);
	}
}

sub studio_video_record_command {
	my ($d) = @_;
	$d = {} unless ref $d eq 'HASH';
	my $on = studio_video_record_on($d->{'on'});
	return { ok => 0, error => 'recording needs on set to true or false' }
		unless defined $on;

	return &JawnOS::Video::Engine::video_engine_record(0)
		unless $on;

	my $folder = eval { &Manager::studio_take_folder() };
	$folder = '' unless defined $folder && !ref $folder;
	return { ok => 0, error => 'no recording folder is set, so a video take has nowhere to go' }
		unless length $folder;
	unless (-d $folder) {
		eval { File::Path::make_path($folder); };
	}
	return { ok => 0, error => 'the recording folder cannot be written' }
		unless -d $folder && -w $folder;

	my ($error, $path) = studio_video_record_reserve($folder);
	return { ok => 0, error => $error } if defined $error;

	my $crf = $d->{'crf'};
	$crf = $studio_video_record_crf
		unless defined $crf && !ref $crf && $crf =~ /\A\d+\z/;
	my $answer = &JawnOS::Video::Engine::video_engine_record(1, $path, $crf);
	$answer = { ok => 0, error => 'the video engine did not answer' }
		unless ref $answer eq 'HASH';
	unless ($answer->{'ok'}) {
		unlink $path if -e $path;
		return $answer;
	}
	$answer->{'armed'} = 1 if $answer->{'armed'};
	$answer->{'path'} = $path;
	$answer->{'src'} = '/manager/studio/take_file?file=' . uri_encode($path);
	return $answer;
}

# The browser's camera map and its displayed order, merged into the plan the
# engine sees. An entry that is not a bounded id naming a source object is
# dropped: one bad camera must not cost the plan its picture.
sub studio_video_plan_merge {
	my ($plan, $d) = @_;
	return $plan unless ref $plan eq 'HASH' && ref $d eq 'HASH';
	# The program's own chain and timeline, exactly as the browser built them.
	# The engine validates and repairs the contents; the manager only checks the
	# wire shape so a bad field cannot drop the picture.
	$plan->{'inserts'} = $d->{'inserts'} if ref $d->{'inserts'} eq 'ARRAY';
	$plan->{'geometry'} = $d->{'geometry'}
		if ref $d->{'geometry'} eq 'HASH' && ref $d->{'geometry'}{'ops'} eq 'ARRAY';
	$plan->{'timeline'} = $d->{'timeline'}
		if ref $d->{'timeline'} eq 'HASH' && ref $d->{'timeline'}{'ops'} eq 'ARRAY';
	$plan->{'time'} = $d->{'time'}
		if ref $d->{'time'} eq 'HASH';
	for my $cap (qw(max_height max_fps)) {
		next unless defined $d->{$cap} && !ref $d->{$cap} && $d->{$cap} =~ /\A\d+\z/;
		$plan->{$cap} = $d->{$cap} + 0;
	}
	if (ref $d->{'sources'} eq 'HASH') {
		my %sources;
		for my $raw (keys %{ $d->{'sources'} }) {
			my $id = studio_video_id($raw);
			next unless defined $id;
			my $spec = $d->{'sources'}{$raw};
			next unless ref $spec eq 'HASH';
			my $kind = $spec->{'kind'};
			next unless defined $kind && !ref $kind && length($kind) <= 32
				&& $kind =~ /\A[A-Za-z0-9_.:-]+\z/;
			$sources{$id} = $spec;
		}
		$plan->{'sources'} = \%sources;
	}
	if (ref $d->{'displayed'} eq 'ARRAY') {
		my @displayed;
		for my $raw (@{ $d->{'displayed'} }) {
			my $id = studio_video_id($raw);
			push @displayed, $id if defined $id;
		}
		$plan->{'displayed'} = \@displayed;
	}
	return $plan;
}

# Whether the running program is Music's, by its stream sink. Music refuses to
# hijack a Studio run the same way (its start checks this sink by name); a
# Studio preview or broadcast is never a Music run, and a stopped engine is
# nobody's.
sub studio_video_engine_is_music_run {
	my $status = eval { &JawnOS::Video::Engine::video_engine_status() };
	return 0 unless ref $status eq 'HASH' && $status->{'ok'} && $status->{'running'};
	return studio_video_has_stream_sink($status) ? 1 : 0;
}

# The browser's text is a command, never pixels. The engine's reply is relayed
# unchanged: it already carries `ok`, and a failure is one sentence the caller
# can show. Fully qualified calls keep the test free to replace one function.
sub studio_video_command {
	my ($action, $d) = @_;
	$d ||= {};
	return { ok => 0, error => 'the studio video socket needs an action' }
		unless defined $action && length $action;
	if ($action eq 'plan') {
		# A source names what to preview and is resolved here; a bare plan stays
		# a pass-through for the deterministic test source and older clients.
		if (exists $d->{'source'} && defined $d->{'source'}) {
			# Absent is the old API and means raw JVID; the UI sends its own
			# choice. Only the two formats the engine can bind are accepted.
			my $format = $d->{'broadcast_format'};
			$format = 'jvid' unless defined $format;
			unless (!ref $format && ($format eq 'jvid' || $format eq 'mjpeg')) {
				my $shown = ref $format ? '' : $format;
				return { ok => 0, error => 'unknown broadcast format "' . $shown . '"; expected "jvid" or "mjpeg"' };
			}
			my ($error, $spec) = studio_video_source_resolve($d->{'source'});
			return { ok => 0, error => $error } if defined $error;
			return { ok => 0, error => 'the video engine is busy with another program' }
				if studio_video_engine_is_music_run();
			my $plan = {
				source => $spec,
				inserts => [],
				# Preview caps by default, so a raw JVID program is never
				# uncapped; a client-sent cap still wins through the merge.
				max_height => 720,
				max_fps    => 30,
				# One preview for this Studio window, one broadcast the program
				# route relays to any other window on this machine. Each viewer
				# dials the broadcast loopback itself; the manager keeps no
				# fan-out of its own.
				sinks => [
					{ kind => 'preview',   port => 0 },
					{ kind => 'broadcast', port => 0, format => $format },
				],
			};
			studio_video_plan_merge($plan, $d);
			my $answer = &JawnOS::Video::Engine::video_engine_plan($plan);
			# An engine staged before the broadcast sink still gives the
			# preview: a no-cargo machine that has not rebuilt must not lose
			# its picture because the manager learned about a new sink.
			if (ref $answer eq 'HASH' && !$answer->{'ok'}
				&& (($answer->{'error'} // '') =~ /unknown sink|broadcast/i)) {
				$plan->{'sinks'} = [ { kind => 'preview', port => 0 } ];
				$answer = &JawnOS::Video::Engine::video_engine_plan($plan);
			}
			return $answer;
		}
		if (exists $d->{'plan'}) {
			my $plan = $d->{'plan'};
			studio_video_plan_merge($plan, $d) if ref $plan eq 'HASH';
			return &JawnOS::Video::Engine::video_engine_plan($plan);
		}
		return { ok => 0, error => 'the studio video plan needs a source' };
	}
	if ($action eq 'switch') {
		# A switch changes only the program's source: the engine keeps the plan's
		# effects, geometry and timeline, and a running worker applies the change
		# on its next frame. The source is resolved exactly as a plan resolves it.
		my ($error, $spec) = studio_video_source_resolve($d->{'source'});
		return { ok => 0, error => $error } if defined $error;
		return { ok => 0, error => 'the video engine is busy with another program' }
			if studio_video_engine_is_music_run();
		return &JawnOS::Video::Engine::video_engine_command({
			cmd        => 'video',
			action     => 'switch',
			source     => $spec,
			transition => studio_video_switch_transition($d->{'transition'}),
		});
	}
	if ($action eq 'replan') {
		# The same mergeable fields a plan accepts, and nothing else: the
		# engine applies the rack live, or answers rebind for a restart.
		my $plan = {};
		studio_video_plan_merge($plan, $d);
		return &JawnOS::Video::Engine::video_engine_replan($plan);
	}
	return &JawnOS::Video::Engine::video_engine_start()
		if $action eq 'start';
	if ($action eq 'overlay') {
		return { ok => 0, error => 'the video engine is busy with another program' }
			if studio_video_engine_is_music_run();
		return studio_video_overlay_command($d);
	}
	if ($action eq 'record') {
		my $on = studio_video_record_on($d->{'on'});
		return { ok => 0, error => 'the video engine is busy with another program' }
			if defined $on && $on && studio_video_engine_is_music_run();
		return studio_video_record_command($d);
	}
	return &JawnOS::Video::Engine::video_engine_stop()
		if $action eq 'stop';
	# A bounce pauses on the seeked frame, arms the record, then resumes, so the
	# recorded picture starts exactly where the printed audio does.
	# A bounce pauses on the seeked frame, clears the seek's master clock so the
	# worker can pace in wall mode again, arms the record, then resumes.
	return &JawnOS::Video::Engine::video_engine_clock_clear()
		if $action eq 'clock';
	return &JawnOS::Video::Engine::video_engine_pause()
		if $action eq 'pause';
	return &JawnOS::Video::Engine::video_engine_resume()
		if $action eq 'resume';
	return &JawnOS::Video::Engine::video_engine_status()
		if $action eq 'status';
	return &JawnOS::Video::Engine::video_engine_cameras()
		if $action eq 'cameras';
	if ($action eq 'param') {
		my $name = $d->{'name'};
		return { ok => 0, error => 'a video parameter needs a control name' }
			unless defined $name && length $name;
		return &JawnOS::Video::Engine::video_engine_param($name, $d->{'value'});
	}
	if ($action eq 'seek') {
		# A seek is a whole sample count, never a ref or a NaN. A finite
		# non-negative number is clamped to a day and converted at the engine's
		# 48 kHz rate.
		my $seconds = $d->{'seconds'};
		return { ok => 0, error => 'seek needs a non-negative number of seconds' }
			unless defined $seconds && !ref $seconds
				&& $seconds =~ /\A\s*\+?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
		$seconds += 0;
		return { ok => 0, error => 'seek needs a finite number of seconds' }
			unless $seconds >= 0 && $seconds == $seconds && ($seconds - $seconds) == 0;
		my $max = 24 * 60 * 60;
		$seconds = $max if $seconds > $max;
		return &JawnOS::Video::Engine::video_engine_command({
			cmd           => 'video',
			action        => 'seek',
			master_sample => int($seconds * 48000),
			rate          => 48000,
		});
	}
	return { ok => 0, error => 'the studio video socket does not know that action' };
}

# The port the engine's preview sink was granted. A start can answer before the
# listener is bound, so the route asks status until this names one.
sub studio_video_preview_port {
	my ($status) = @_;
	return 0 unless ref $status eq 'HASH' && $status->{'ok'};
	my $sinks = $status->{'sinks'};
	return 0 unless ref $sinks eq 'ARRAY';
	for my $sink (@$sinks) {
		next unless ref $sink eq 'HASH' && ($sink->{'name'} // '') eq 'preview';
		my $port = $sink->{'port'} // 0;
		return $port if $port =~ /\A\d+\z/ && $port > 0 && $port < 65536;
	}
	return 0;
}

# The port the engine's broadcast sink was granted. Same shape as the preview
# port but a separate name: a program viewer dials this one, so any number of
# windows can watch without touching the Studio preview's single connection.
sub studio_video_broadcast_port {
	my ($status) = @_;
	return 0 unless ref $status eq 'HASH' && $status->{'ok'};
	my $sinks = $status->{'sinks'};
	return 0 unless ref $sinks eq 'ARRAY';
	for my $sink (@$sinks) {
		next unless ref $sink eq 'HASH' && ($sink->{'name'} // '') eq 'broadcast';
		my $port = $sink->{'port'} // 0;
		return $port if $port =~ /\A\d+\z/ && $port > 0 && $port < 65536;
	}
	return 0;
}

# The port the engine's fMP4 stream sink was granted, by its `stream` name.
# The Music MSE route polls status until it appears, because a start can answer
# before the listener is bound, and treats an absent one as another program's
# run rather than a stream to take over.
sub studio_video_stream_port {
	my ($status) = @_;
	return 0 unless ref $status eq 'HASH' && $status->{'ok'};
	my $sinks = $status->{'sinks'};
	return 0 unless ref $sinks eq 'ARRAY';
	for my $sink (@$sinks) {
		next unless ref $sink eq 'HASH' && ($sink->{'name'} // '') eq 'stream';
		my $port = $sink->{'port'} // 0;
		return $port if $port =~ /\A\d+\z/ && $port > 0 && $port < 65536;
	}
	return 0;
}

# Whether a running status carries a stream sink at all. The port may still be
# zero while a start binds the listener, so the stale-run check is by name, not
# by port: a stream sink left by an earlier Music window is replaced, while any
# other sink (a Studio preview or broadcast) is another program's run.
sub studio_video_has_stream_sink {
	my ($status) = @_;
	return 0 unless ref $status eq 'HASH' && $status->{'ok'};
	my $sinks = $status->{'sinks'};
	return 0 unless ref $sinks eq 'ARRAY';
	for my $sink (@$sinks) {
		return 1 if ref $sink eq 'HASH' && ($sink->{'name'} // '') eq 'stream';
	}
	return 0;
}

# The wire format the engine's broadcast sink was asked to send. An engine
# staged before the format field always sends raw JVID, so a missing field (or
# an unknown one) is JVID; the manager trusts what the sink reports.
sub studio_video_broadcast_format {
	my ($status) = @_;
	return 'jvid' unless ref $status eq 'HASH' && $status->{'ok'};
	my $sinks = $status->{'sinks'};
	return 'jvid' unless ref $sinks eq 'ARRAY';
	for my $sink (@$sinks) {
		next unless ref $sink eq 'HASH' && ($sink->{'name'} // '') eq 'broadcast';
		my $port = $sink->{'port'} // 0;
		next unless $port =~ /\A\d+\z/ && $port > 0 && $port < 65536;
		my $format = $sink->{'format'};
		return 'mjpeg' if defined $format && !ref $format && $format eq 'mjpeg';
		return 'jvid';
	}
	return 'jvid';
}

# ---- Studio camera: the engine's V4L2 capture on a websocket --------------
#
# The browser opens one Studio camera channel through this socket when the
# engine can capture the device: text `{action:"start", id, device, width,
# height, fps}` asks the engine for a camera watch, then the manager relays
# its loopback JVID frames as binary messages (the same framing as the video
# preview). Closing the socket stops the watch, so the camera hub releases the
# capture when its last subscriber leaves. When the engine is absent or refuses
# (a busy device names itself), the page falls back to getUserMedia.

sub studio_camera_watch_request {
	my ($d) = @_;
	return ('the camera socket needs a start object', undef, undef)
		unless ref $d eq 'HASH';
	my $id = studio_video_id($d->{'id'});
	return ('the camera watch needs a bounded id', undef, undef) unless defined $id;
	my $device = $d->{'device'};
	$device = '' unless defined $device && !ref $device;
	return ('the camera watch needs a device under /dev/ (for example /dev/video0)', undef, undef)
		unless $device =~ m{\A/dev/[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\z};
	my %bounds = (
		width  => [ 640, 16, 3840 ],
		height => [ 480, 16, 2160 ],
		fps    => [ 15, 1, 60 ],
	);
	my %spec = ( kind => 'camera', device => $device );
	for my $key (qw(width height fps)) {
		my ($default, $min, $max) = @{ $bounds{$key} };
		my $value = $d->{$key};
		$value = $default unless defined $value && !ref $value && length $value;
		return ("the camera watch $key must be an integer from $min to $max", undef, undef)
			unless !ref $value && $value =~ /\A\d+\z/ && $value >= $min && $value <= $max;
		$spec{$key} = $value + 0;
	}
	return (undef, $id, \%spec);
}

# The remote machines a Studio camera may come from. The picker names one by its
# row uuid; a provider verifies the caller by its signatorial against the same
# roster. A server has no camera to lend and this machine is never a peer.
sub studio_camera_peer_row($name) {
	return unless defined $name && !ref $name && length $name;
	my $rows = &subs::remote_machine_lister({ self => 'no', connection => 'active' }) || [];
	for my $rm (@$rows) {
		next unless ref $rm eq 'HASH';
		next if (($rm->{'device'} || '') eq 'server');
		return $rm if ($rm->{'uuid'} || '') eq $name
			|| ($rm->{'signatorial'} || '') eq $name
			|| ($rm->{'fqdn'} || '') eq $name
			|| ($rm->{'ip'} || '') eq $name
			|| ($rm->{'hostname'} || '') eq $name;
	}
	return;
}

# The signed websocket URL a peer's camera rail answers on. The same host/port
# resolution the Music video rail uses: the proved listener first, then the
# row's ws_port and this machine's configured default, and never a dead port.
sub studio_camera_peer_uri($rm) {
	return unless ref $rm eq 'HASH';
	my $host = '';
	my $manager = eval { &subs::peer_live_manager($rm) } || '';
	($host) = $manager =~ m{^https?://([^/:]+)} if length $manager;
	if (!$host) {
		my $url = eval { Mojo::URL->new($rm->{'manager'}) };
		$host = $url ? $url->host : '';
	}
	$host ||= $rm->{'ip'};
	return unless $host;
	my $port = $rm->{'ws_port'} || &music_video_config()->{'ws_port'} || '';
	my $uri = 'wss://' . $host . ($port ? ':' . $port : '') . '/manager/studio/camera';
	return &subs::peer_secure_url($rm, $uri);
}

# A target on a camera start request: blank or `local` means this machine; a
# named machine is a bounded row identity, never a path or a control string.
sub studio_camera_target_request($value) {
	return (undef, undef) unless defined $value && !ref $value && length $value;
	$value =~ s/\A\s+|\s+\z//g;
	return (undef, undef) if !length $value || $value eq 'local';
	return (undef, 'the remote camera name is too long') if length $value > 128;
	return (undef, 'the remote camera name has an invalid character') if $value =~ /[\x00-\x1f\x7f]/;
	return ($value, undef);
}

# The stopped watch's sentence, so a provider and a consumer can relay a busy
# device or a capture failure as words rather than a closed socket.
sub studio_camera_watch_error($id) {
	return '' unless defined $id && length $id;
	require JawnOS::Video::Engine;
	my $status = eval { &JawnOS::Video::Engine::video_engine_camera_watch_status() };
	return '' unless ref $status eq 'HASH' && ref $status->{'watches'} eq 'ARRAY';
	for my $watch (@{ $status->{'watches'} }) {
		next unless ref $watch eq 'HASH' && ($watch->{'id'} // '') eq $id;
		my $error = $watch->{'error'};
		return defined $error && !ref $error ? $error : '';
	}
	return '';
}

sub studio_camera_trace($msg) {
	open(my $fh, '>>', '/tmp/jawn-camera-share.log') or return;
	print $fh time(), ' ', $$, ' ', $msg, "\n";
	close $fh;
}

Manager::app->routes->websocket('/manager/studio/camera' => sub ($c) {
	require JawnOS::Video::Engine;

	# A linked machine pulling this machine's camera: the engine captures it
	# once on the shared hub (so local Studio and vision share the same device),
	# and the JVID frames go back over the signed peer rail. The caller proves
	# its pinned key here; without that, a browser quoting peer=1 gets nothing.
	if (($c->param('peer') || '') =~ /\A(?:1|yes)\z/) {
		my $caller = $c->param('signatorial') || '';
		my $rm = $caller ? &subs::db_select('remote_machines', undef, { signatorial => $caller })->hashes->[0] : undef;
		unless ($rm && $rm->{'pubkey'} && &subs::peer_verify($c, $rm)) { $c->rendered(403); return; }
		studio_camera_trace('provider peer open caller=' . $caller);
		my ($error, $want_id, $spec) = studio_camera_watch_request({
			action => 'start', id => 'peer',
			device => $c->param('device'),
			width => $c->param('width'),
			height => $c->param('height'),
			fps => $c->param('fps'),
		});
		my $st = { id => '', stream => undef, buffer => '', closed => 0, started => 0, rm => $rm, spec => $spec, error => $error };
		my $reply = sub {
			my ($answer) = @_;
			$answer = { ok => 0, error => 'the camera stream did not answer' }
				unless ref $answer eq 'HASH';
			eval { $c->tx->send({ text => encode_json($answer) }); };
		};
		my $close_stream = sub {
			if (my $stream = delete $st->{'stream'}) { eval { $stream->close; }; }
		};
		my $stop_watch = sub {
			my $wid = delete $st->{'id'};
			return unless defined $wid && length $wid;
			eval { &JawnOS::Video::Engine::video_engine_camera_watch_stop($wid) };
		};
		my $start = sub {
			return if $st->{'started'};
			$st->{'started'} = 1;
			if (defined $error) {
				$reply->({ ok => 0, error => $error });
				eval { $c->finish };
				return;
			}
			my $id = 'peer-' . substr(($st->{'rm'}{'uuid'} || 'x'), 0, 8) . '-' . int(rand(1_000_000_000));
			$id =~ s/[^A-Za-z0-9_.:-]//g;
			$id = substr($id, 0, 64);
			$st->{'id'} = $id;
			my $answer = eval { &JawnOS::Video::Engine::video_engine_camera_watch_start($id, $st->{'spec'}) };
			$answer = { ok => 0, error => ($@ ? "$@" : 'the video engine did not answer') }
				unless ref $answer eq 'HASH';
			unless ($answer->{'ok'}) {
				$st->{'id'} = '';
				$reply->({ ok => 0, error => $answer->{'error'} // 'the video engine refused the camera' });
				studio_camera_trace('provider start refused: ' . ($answer->{'error'} // '?'));
				eval { $c->finish };
				return;
			}
			my $watch = ref $answer->{'watch'} eq 'HASH' ? $answer->{'watch'} : {};
			my $port = $watch->{'port'} // 0;
			unless ($port =~ /\A\d+\z/ && $port > 0 && $port < 65536) {
				$stop_watch->();
				$reply->({ ok => 0, error => 'the camera stream has no port' });
				eval { $c->finish };
				return;
			}
			my $fps = ref $watch->{'fps'} eq 'HASH' ? $watch->{'fps'}{'value'} : $watch->{'fps'};
			studio_camera_trace("provider watch $id started port $port");
			$reply->({
				ok => 1,
				camera => {
					id => $id,
					device => $watch->{'device'} // $st->{'spec'}{'device'},
					width => $watch->{'width'} // $st->{'spec'}{'width'},
					height => $watch->{'height'} // $st->{'spec'}{'height'},
					fps => $fps // $st->{'spec'}{'fps'},
					machine => ($st->{'rm'}{'uuid'} || ''),
				},
			});
			Mojo::IOLoop->client({ host => '127.0.0.1', port => $port }, sub {
				my ($loop, $err, $stream) = @_;
				if ($err || !$stream) {
					$st->{'closed'} = 1;
					$stop_watch->();
					studio_camera_trace("provider $id loopback open failed: " . ($err || 'no stream'));
					$reply->({ ok => 0, error => 'the camera stream could not be opened' });
					eval { $c->finish };
					return;
				}
				if ($st->{'closed'}) { eval { $stream->close; }; return; }
				studio_camera_trace("provider $id loopback connected");
				$st->{'stream'} = $stream;
				$stream->on(read => sub {
					my ($stream, $bytes) = @_;
					$st->{'buffer'} .= $bytes;
					my ($frames, $rest, $parse_error) = studio_video_frames($st->{'buffer'});
					$st->{'buffer'} = $rest;
					for my $frame (@$frames) {
						next if length($c->tx->{write} // '') > 8 * 1024 * 1024;
						eval { $c->tx->send({ binary => $frame }); };
					}
					if (defined $parse_error) {
						$st->{'closed'} = 1;
						studio_camera_trace("provider $id parse error: $parse_error");
						$reply->({ ok => 0, error => $parse_error });
						$close_stream->();
						$stop_watch->();
						eval { $c->finish };
					}
				});
				$stream->on(close => sub {
					return unless defined $st->{'stream'} && $st->{'stream'} == $stream;
					$st->{'stream'} = undef;
					return if $st->{'closed'};
					$st->{'closed'} = 1;
					my $watch_error = studio_camera_watch_error($st->{'id'});
					studio_camera_trace("provider $id loopback ended: " . ($watch_error || 'eof'));
					$stop_watch->();
					$reply->({ ok => 0, error => length $watch_error ? $watch_error : 'the camera stream stopped' });
					eval { $c->finish };
				});
			});
		};
		$c->on(text => sub {
			my ($c, $msg) = @_;
			my $d = eval { decode_json $msg } || {};
			my $action = $d->{'action'} || '';
			studio_camera_trace('provider action=' . $action);
			if ($action eq 'stop') {
				$st->{'closed'} = 1;
				$close_stream->();
				$stop_watch->();
				return;
			}
			$start->() if $action eq 'start';
		});
		$c->on(finish => sub {
			studio_camera_trace('provider socket finished id=' . ($st->{'id'} || ''));
			$st->{'closed'} = 1;
			$close_stream->();
			$stop_watch->();
		});
		return;
	}

	unless ($c->session('authentication') eq 'approved') { $c->rendered(403); return; }

	my $st = { id => '', stream => undef, buffer => '', closed => 0, peer => undef };

	my $reply = sub {
		my ($answer) = @_;
		$answer = { ok => 0, error => 'the camera stream did not answer' }
			unless ref $answer eq 'HASH';
		eval { $c->tx->send({ text => encode_json($answer) }); };
	};

	my $close_stream = sub {
		if (my $stream = $st->{'stream'}) {
			$st->{'stream'} = undef;
			eval { $stream->close; };
		}
	};

	my $stop_watch = sub {
		my $id = delete $st->{'id'};
		return unless defined $id && length $id;
		eval { &JawnOS::Video::Engine::video_engine_camera_watch_stop($id) };
	};

	my $close_peer = sub {
		if (my $tx = delete $st->{'peer'}) { eval { $tx->finish; }; }
		delete $st->{'peer_ua'};
	};

	# The engine keeps a stopped watch's sentence; relay it so a busy device or
	# a capture failure reaches the page as words rather than a closed socket.
	my $watch_error = sub {
		my $id = $st->{'id'} // '';
		return '' unless length $id;
		my $status = eval { &JawnOS::Video::Engine::video_engine_camera_watch_status() };
		return '' unless ref $status eq 'HASH' && ref $status->{'watches'} eq 'ARRAY';
		for my $watch (@{ $status->{'watches'} }) {
			next unless ref $watch eq 'HASH' && ($watch->{'id'} // '') eq $id;
			my $error = $watch->{'error'};
			return defined $error && !ref $error ? $error : '';
		}
		return '';
	};

	my $open_stream = sub {
		my ($port) = @_;
		return unless $port && !$st->{'stream'} && !$st->{'closed'};
		Mojo::IOLoop->client({ host => '127.0.0.1', port => $port }, sub {
			my ($loop, $err, $stream) = @_;
			if ($err || !$stream) {
				$reply->({ ok => 0, error => 'the camera stream could not be opened' });
				$stop_watch->();
				return;
			}
			if ($st->{'closed'}) { eval { $stream->close; }; return; }
			$st->{'stream'} = $stream;
			$st->{'buffer'} = '';
			$stream->on(read => sub {
				my ($stream, $bytes) = @_;
				$st->{'buffer'} .= $bytes;
				my ($frames, $rest, $error) = studio_video_frames($st->{'buffer'});
				$st->{'buffer'} = $rest;
				for my $frame (@$frames) {
					next if length($c->tx->{write} // '') > 8 * 1024 * 1024;
					eval { $c->tx->send({ binary => $frame }); };
				}
				if (defined $error) {
					$reply->({ ok => 0, error => $error });
					$st->{'closed'} = 1;
					$close_stream->();
					$stop_watch->();
				}
			});
			$stream->on(close => sub {
				return unless defined $st->{'stream'} && $st->{'stream'} == $stream;
				$st->{'stream'} = undef;
				return if $st->{'closed'};
				$st->{'closed'} = 1;
				my $error = $watch_error->();
				$stop_watch->();
				$reply->({ ok => 0, error => length $error ? $error : 'the camera stream stopped' });
			});
		});
	};

	$c->on(text => sub {
		my ($c, $msg) = @_;
		my $d = eval { decode_json $msg };
		$d = {} unless ref $d eq 'HASH';
		my $action = $d->{'action'} // '';
		if ($action eq 'stop') {
			$st->{'closed'} = 1;
			$close_stream->();
			$stop_watch->();
			$close_peer->();
			$reply->({ ok => 1 });
			return;
		}
		if ($action ne 'start') {
			$reply->({ ok => 0, error => 'the studio camera socket needs start or stop' });
			return;
		}
		return if $st->{'id'} || $st->{'peer_started'};
		my ($error, $id, $spec) = studio_camera_watch_request($d);
		if (defined $error) { $reply->({ ok => 0, error => $error }); return; }
		my ($target, $target_error) = studio_camera_target_request($d->{'target'});
		if (defined $target_error) { $reply->({ ok => 0, error => $target_error }); return; }
		if (defined $target) {
			# A camera on another linked machine. Its engine captures the device
			# and the signed peer rail carries JVID frames here; this socket
			# forwards the same bytes to the page, so the page's watch path and
			# busy sentences are unchanged.
			$st->{'peer_started'} = 1;
			my $peer = &studio_camera_peer_row($target);
			unless ($peer) {
				$st->{'peer_started'} = 0;
				$reply->({ ok => 0, error => 'that machine is not reachable' });
				return;
			}
			my ($uri, $verified, $listener) = &studio_camera_peer_uri($peer);
			studio_camera_trace('consumer target=' . $target . ' uri=' . ($uri // 'undef') . ' verified=' . ($verified // 'undef') . ' listener=' . (defined $listener ? $listener : 'undef'));
			if (!defined $uri || (defined $listener && !$listener)) {
				$st->{'peer_started'} = 0;
				$reply->({ ok => 0, error => defined $uri ? 'that machine did not answer' : 'that machine is not reachable' });
				return;
			}
			require Mojo::UserAgent;
			my $ua = Mojo::UserAgent->new()->connect_timeout(5)->request_timeout(0)->inactivity_timeout(0);
			# The socket belongs to the user agent: dropping this reference would
			# destroy the connection before the upgrade answers (the Music video
			# rail keeps its UA in the client record for the same reason).
			$st->{'peer_ua'} = $ua;
			if ($verified) { &subs::peer_tls_verify($ua) } else { $ua->insecure(1) }
			$ua->on(start => sub { my ($ua, $tx) = @_; &subs::peer_sign_request($tx->req); });
			my $signatory = &subs::signatorial_designer() || '';
			my $full = $uri . '?peer=1&signatorial=' . uri_encode($signatory)
				. '&device=' . uri_encode($spec->{'device'})
				. '&width=' . ($spec->{'width'} + 0)
				. '&height=' . ($spec->{'height'} + 0)
				. '&fps=' . ($spec->{'fps'} + 0);
			# A camera frame is raw RGBA and far larger than Mojo's 256 KiB
			# websocket default: build the transaction so the incoming cap matches
			# the manager's own publish frame bound, or the first frame arrives
			# as 1009 and the share closes.
			my $wtx = $ua->build_websocket_tx($full);
			$wtx->max_websocket_size($studio_video_frame_cap + 4096);
			$ua->start($wtx => sub {
				my ($ua, $tx) = @_;
				unless ($tx && $tx->is_websocket) {
					$st->{'closed'} = 1;
					$st->{'peer_started'} = 0;
					studio_camera_trace('consumer dial failed HTTP ' . (($tx && $tx->res) ? ($tx->res->code // '?') : '?'));
					$reply->({ ok => 0, error => 'that machine did not answer' });
					eval { $c->finish };
					return;
				}
				studio_camera_trace('consumer peer websocket open');
				$st->{'peer'} = $tx;
				$tx->on(text => sub {
					my ($tx, $msg) = @_;
					studio_camera_trace('consumer peer text ' . substr($msg, 0, 160));
					my $ans = eval { decode_json $msg };
					$ans = { ok => 0, error => 'that machine did not answer' } unless ref $ans eq 'HASH';
					unless ($ans->{'ok'}) {
						$st->{'closed'} = 1;
						$reply->($ans);
						eval { $tx->finish };
						eval { $c->finish };
						return;
					}
					$reply->($ans);
				});
				$tx->on(binary => sub {
					my ($tx, $msg) = @_;
					return if $st->{'closed'};
					return if length($c->tx->{write} // '') > 8 * 1024 * 1024;
					eval { $c->tx->send({ binary => $msg }); };
				});
				$tx->on(finish => sub {
					studio_camera_trace('consumer peer finished closed=' . ($st->{'closed'} ? 1 : 0));
					return if $st->{'closed'};
					$st->{'closed'} = 1;
					$reply->({ ok => 0, error => 'the remote camera stream stopped' });
					eval { $c->finish };
				});
				eval { $tx->send({ text => encode_json({ action => 'start' }) }); };
			});
			return;
		}
		my $answer = eval { &JawnOS::Video::Engine::video_engine_camera_watch_start($id, $spec) };
		$answer = { ok => 0, error => ($@ ? "$@" : 'the video engine did not answer') }
			unless ref $answer eq 'HASH';
		unless ($answer->{'ok'}) {
			$reply->({ ok => 0, error => $answer->{'error'} // 'the video engine refused the camera' });
			return;
		}
		my $watch = ref $answer->{'watch'} eq 'HASH' ? $answer->{'watch'} : {};
		my $port = $watch->{'port'} // 0;
		unless ($port =~ /\A\d+\z/ && $port > 0 && $port < 65536) {
			eval { &JawnOS::Video::Engine::video_engine_camera_watch_stop($id) };
			$reply->({ ok => 0, error => 'the camera stream has no port' });
			return;
		}
		$st->{'id'} = $id;
		$st->{'closed'} = 0;
		my $fps = ref $watch->{'fps'} eq 'HASH' ? $watch->{'fps'}{'value'} : $watch->{'fps'};
		$reply->({
			ok => 1,
			camera => {
				id => $id,
				device => $watch->{'device'} // $spec->{'device'},
				width => $watch->{'width'} // $spec->{'width'},
				height => $watch->{'height'} // $spec->{'height'},
				fps => $fps // $spec->{'fps'},
			},
		});
		$open_stream->($port);
	});

	$c->on(finish => sub {
		$st->{'closed'} = 1;
		$close_stream->();
		$stop_watch->();
		$close_peer->();
	});
});

Manager::app->routes->websocket('/manager/studio/video' => sub ($c) {
	unless ($c->session('authentication') eq 'approved') { $c->rendered(403); return; }
	require JawnOS::Video::Engine;
	# A browser-published camera sends one binary frame per picture; a 720p
	# RGBA frame is 3.7 MB, well over Mojo's 256 KiB default incoming message
	# cap, so the socket would close with 1009 on the first frame. Raise it to
	# the same bound the manager's publish frame check already enforces.
	eval { $c->tx->max_websocket_size($studio_video_frame_cap + 4096) }
		if $c->tx && $c->tx->can('max_websocket_size');

	my $st = {
		preview => undef, buffer => '', port => 0, closed => 0,
		# The engine's camera publish sinks, from its latest plan/status reply,
		# and the one relay connection this browser holds per camera id.
		publish_ports => {}, publish => {},
	};

	my $close_publish = sub {
		my ($id) = @_;
		my $client = delete $st->{'publish'}{$id};
		my $stream = ref $client eq 'HASH' ? $client->{'stream'} : $client;
		eval { $stream->close; } if $stream;
	};

	my $close_publishes = sub {
		$close_publish->($_) for keys %{ $st->{'publish'} };
	};

	# The engine's reply, one text frame, unchanged.
	my $reply = sub {
		my ($answer) = @_;
		$answer = { ok => 0, error => 'the video engine did not answer' }
			unless ref $answer eq 'HASH';
		# A plan or status reply may name the camera publish ports. A new map
		# replaces the old one; a relay to a port the engine dropped, or moved,
		# is closed so the next frame dials the current sink.
		if (ref $answer->{'publish_ports'} eq 'HASH') {
			my $ports = studio_video_publish_ports($answer->{'publish_ports'});
			for my $id (keys %{ $st->{'publish'} }) {
				my $slot = $st->{'publish'}{$id};
				next if exists $ports->{$id} && ref $slot eq 'HASH'
					&& defined $slot->{'port'} && $slot->{'port'} == $ports->{$id};
				$close_publish->($id);
			}
			$st->{'publish_ports'} = $ports;
		}
		eval { $c->tx->send({text => encode_json($answer)}); };
	};

	# Closing the preview is local: the engine keeps running until the browser
	# sends stop, or its own supervisor decides otherwise.
	my $close_preview = sub {
		$st->{'closed'} = 1;
		$st->{'buffer'} = '';
		if (my $stream = $st->{'preview'}) {
			$st->{'preview'} = undef;
			eval { $stream->close; };
		}
	};

	# One dial, one reader. The worker is single-threaded, so the socket is
	# event-driven and a frame is handed on as soon as it is complete.
	my $open_preview = sub {
		my ($port) = @_;
		return if $st->{'closed'} || $st->{'preview'} || !$port;
		$st->{'port'} = $port;
		Mojo::IOLoop->client({host => '127.0.0.1', port => $port}, sub {
			my ($loop, $err, $stream) = @_;
			if ($err || !$stream) {
				$reply->({ ok => 0, error => 'the video preview could not be opened' });
				return;
			}
			# stop or a reconnect may have won the race before the dial returned
			if ($st->{'closed'} || $st->{'preview'}) {
				eval { $stream->close; };
				return;
			}
			$st->{'preview'} = $stream;
			$st->{'buffer'} = '';
			$stream->on(read => sub {
				my ($stream, $bytes) = @_;
				$st->{'buffer'} .= $bytes;
				my ($frames, $rest, $error) = studio_video_frames($st->{'buffer'});
				$st->{'buffer'} = $rest;
				for my $frame (@$frames) {
					# a stalled browser must not grow this worker without bound
					next if length($c->tx->{write} // '') > 8 * 1024 * 1024;
					eval { $c->tx->send({binary => $frame}); };
				}
				if (defined $error) {
					$reply->({ ok => 0, error => $error });
					$close_preview->();
				}
			});
			$stream->on(close => sub {
				return unless defined $st->{'preview'} && $st->{'preview'} == $stream;
				$st->{'preview'} = undef;
				# A stop (or a browser leaving) closed this session first and
				# announced itself; only an engine-side close is told once.
				return if $st->{'closed'};
				$st->{'closed'} = 1;
				$st->{'buffer'} = '';
				$reply->({ ok => 0, error => 'the video preview stopped' });
			});
		});
	};

	# A browser publishes each camera on its own loopback stream: one persistent
	# TCP connection per camera id, one [u32 BE length][RGBA] write per frame.
	# The engine validates the payload's size; this worker only bounds it (see
	# studio_video_publish_frame) and refuses to queue a frame behind a stalled
	# engine.
	my $open_publish = sub {
		my ($id, $port, $rgba) = @_;
		return if $st->{'closed'};
		$st->{'publish'}{$id} = { port => $port, pending => $rgba };
		Mojo::IOLoop->client({host => '127.0.0.1', port => $port}, sub {
			my ($loop, $err, $stream) = @_;
			my $slot = $st->{'publish'}{$id};
			return unless ref $slot eq 'HASH' && exists $slot->{'pending'};
			if ($err || !$stream || $st->{'closed'}) {
				delete $st->{'publish'}{$id};
				eval { $stream->close; } if $stream;
				return;
			}
			my $first = delete $slot->{'pending'};
			$slot->{'stream'} = $stream;
			$stream->on(error => sub { eval { $stream->close; }; });
			$stream->on(close => sub {
				my $now = $st->{'publish'}{$id};
				delete $st->{'publish'}{$id}
					if ref $now eq 'HASH' && defined $now->{'stream'}
					&& $now->{'stream'} == $stream;
			});
			eval { $stream->write(pack('N', length($first)) . $first); };
		});
	};

	my $relay_publish = sub {
		my ($id, $rgba) = @_;
		my $ports = $st->{'publish_ports'};
		my $port = ref $ports eq 'HASH' ? $ports->{$id} : undef;
		return unless defined $port;
		my $slot = $st->{'publish'}{$id};
		unless (ref $slot eq 'HASH') { $open_publish->($id, $port, $rgba); return; }
		my $stream = $slot->{'stream'};
		# a dial is still in flight: drop this frame rather than queue it
		return unless $stream;
		return if $stream->is_writing;
		eval { $stream->write(pack('N', length($rgba)) . $rgba); };
	};

	# A start can return before the preview listener is bound: ask status for a
	# moment instead of guessing a port or blocking the worker on a sleep.
	my $poll_preview;
	$poll_preview = sub {
		my ($tries) = @_;
		return if $st->{'closed'} || $st->{'preview'};
		my $port = studio_video_preview_port(&JawnOS::Video::Engine::video_engine_status());
		if ($port) { $open_preview->($port); return; }
		return if $tries >= $studio_video_poll_tries;
		Mojo::IOLoop->timer($studio_video_poll_delay => sub { $poll_preview->($tries + 1) });
	};

	$c->on(text => sub {
		my ($c, $msg) = @_;
		my $d = eval { decode_json $msg };
		$d = {} unless ref $d eq 'HASH';
		my $action = $d->{'action'} || '';
		# A stop closes the picture first, then lets the engine go; the reverse
		# order would leave a frame in flight against a socket already gone.
		$close_preview->() if $action eq 'stop';
		$close_publishes->() if $action eq 'stop';
		my $answer = studio_video_command($action, $d);
		$reply->($answer);
		if ($action eq 'start' && ref $answer eq 'HASH' && $answer->{'ok'}) {
			$st->{'closed'} = 0;
			$poll_preview->(0);
		}
	});

	$c->on(binary => sub {
		my ($c, $msg) = @_;
		my ($id, $rgba) = studio_video_publish_frame($msg);
		# A malformed or unknown camera frame is dropped, never answered: one
		# text reply per frame would flood the browser's control socket.
		$relay_publish->($id, $rgba) if defined $id;
	});

	# The browser leaving is not a stop: the engine's own lifecycle owns that.
	$c->on(finish => sub { $close_preview->(); $close_publishes->(); });
});

# ---- Studio video: the program, relayed to a second window -----------------
#
# A true multi-viewer broadcast. The engine's broadcast sink already carries the
# final program (geometry, effects, timeline and overlay) on loopback, in either
# the preview's 32-byte JVID framing (raw RGBA) or the MVID framing (16-byte
# header and one JPEG). Each viewer dials that sink with its own loopback
# connection and this route relays it, so the manager keeps no fan-out
# singleton: the browser's preview and every broadcast window are independent,
# and the last viewer leaving stops neither the engine nor the preview.
Manager::app->routes->websocket('/manager/studio/video/program' => sub ($c) {
	unless ($c->session('authentication') eq 'approved') { $c->rendered(403); return; }
	require JawnOS::Video::Engine;

	my $st = { broadcast => undef, buffer => '', closed => 0 };
	# The remote program's source state, built once the broadcast port is
	# known. It is per viewer: leaving this viewer closes its own peers and
	# nothing else.
	my $remote;

	# A dial or header failure is one text sentence, then the viewer closes.
	my $reply = sub {
		my ($answer) = @_;
		$answer = { ok => 0, error => 'the video broadcast did not answer' }
			unless ref $answer eq 'HASH';
		eval { $c->tx->send({text => encode_json($answer)}); };
	};

	# Closing this viewer is local: the engine keeps rendering for the preview.
	my $close_broadcast = sub {
		$st->{'closed'} = 1;
		$st->{'buffer'} = '';
		if (my $stream = $st->{'broadcast'}) {
			$st->{'broadcast'} = undef;
			eval { $stream->close; };
		}
		if ($remote) {
			&music_video_source_close($remote);
			undef $remote;
		}
	};

	# One dial, one reader for this window. The manager worker is single
	# threaded, so the socket is event-driven and a complete frame is sent on
	# at once.
	my $open_broadcast = sub {
		my ($port, $format) = @_;
		$format = 'jvid'
			unless defined $format && !ref $format && ($format eq 'jvid' || $format eq 'mjpeg');
		return if $st->{'closed'} || $st->{'broadcast'} || !$port;
		# The same program also reaches the machines Music's TV boxes enable,
		# over the existing signed peer rail. A null context swallows the
		# peer's open/error text so it never lands on the Studio viewer.
		if (!$remote && defined &music_video_machines) {
			my $null_ctx = Manager::VideoNullCtx->new();
			$remote = {
				stream => &subs::random_string_creator(20),
				clients => {},
				want => {},
				# The engine's actual wire format is authoritative, not a
				# viewer-supplied one: the peers must decode what the sink sends.
				hello => { title => 'Studio program', width => 0, height => 0, fps => 15, format => $format, delay_ms => 0 }
			};
			$remote->{'browser'} = $null_ctx;
			foreach my $row ( @{ &music_video_machines() || [] } ) {
				next unless $row->{'enabled'};
				$remote->{'want'}->{$row->{'key'}} = 1;
				&music_video_source_client_open($null_ctx, $remote, $row->{'key'});
			}
		}
		Mojo::IOLoop->client({host => '127.0.0.1', port => $port}, sub {
			my ($loop, $err, $stream) = @_;
			if ($err || !$stream) {
				$reply->({ ok => 0, error => 'the video broadcast could not be opened' });
				$close_broadcast->();
				eval { $c->finish; };
				return;
			}
			# The window or the engine may have gone before the dial returned.
			if ($st->{'closed'} || $st->{'broadcast'}) {
				eval { $stream->close; };
				return;
			}
			$st->{'broadcast'} = $stream;
			$st->{'buffer'} = '';
			$stream->on(read => sub {
				my ($stream, $bytes) = @_;
				$st->{'buffer'} .= $bytes;
				my ($frames, $rest, $error) = studio_video_frames($st->{'buffer'});
				$st->{'buffer'} = $rest;
				for my $frame (@$frames) {
					# The remote peers have their own backpressure, so a slow
					# local viewer must not delay the program they receive.
					&music_video_program_forward($remote, $frame) if $remote;
					# a stalled viewer must not grow this worker without bound
					next if length($c->tx->{write} // '') > 8 * 1024 * 1024;
					eval { $c->tx->send({binary => $frame}); };
				}
				if (defined $error) {
					$reply->({ ok => 0, error => $error });
					$close_broadcast->();
					eval { $c->finish; };
				}
			});
			$stream->on(close => sub {
				return unless defined $st->{'broadcast'} && $st->{'broadcast'} == $stream;
				$st->{'broadcast'} = undef;
				return if $st->{'closed'};
				$st->{'closed'} = 1;
				$st->{'buffer'} = '';
				$reply->({ ok => 0, error => 'the video broadcast stopped' });
				eval { $c->finish; };
			});
		});
	};

	# A run that is still starting has not bound the sink yet: ask status for a
	# moment with the preview's own poll constants instead of guessing a port.
	my $poll_broadcast;
	$poll_broadcast = sub {
		my ($tries) = @_;
		return if $st->{'closed'} || $st->{'broadcast'};
		my $status = &JawnOS::Video::Engine::video_engine_status();
		my $port = studio_video_broadcast_port($status);
		if ($port) { $open_broadcast->($port, studio_video_broadcast_format($status)); return; }
		if ($tries >= $studio_video_poll_tries) {
			$reply->({ ok => 0, error => 'the video broadcast is not running' });
			$close_broadcast->();
			eval { $c->finish; };
			return;
		}
		Mojo::IOLoop->timer($studio_video_poll_delay => sub { $poll_broadcast->($tries + 1) });
	};

	# The viewer only watches: it sends no command, so nothing here can change
	# the program. Leaving closes this viewer's loopback stream and no more.
	$c->on(binary => sub { return; });
	$c->on(finish => sub { $close_broadcast->(); });

	$poll_broadcast->(0);
});

# A context the remote program opens peers with. It answers only what the
# source helpers ask of the browser - a websocket tx that discards - so a
# peer's open/error text never reaches the Studio viewer's broadcast socket.
package Manager::VideoNullCtx;
sub new { return bless {}, shift }
sub tx { return Manager::VideoNullTx->new }

package Manager::VideoNullTx;
sub new { return bless {}, shift }
sub is_websocket { return 1 }
sub send { return 1 }

package Manager;

1;
