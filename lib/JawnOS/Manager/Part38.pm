package Manager;

# Manager helpers, part 38 of 38. A season of videos (a folder of episodes) is
# one picture, not one poster per row: the folder's video posters are collected
# once into <folder>/.thumbs/.montage.png and every row points at its own tile
# from that one cached image. The rows therefore never ask /file_open for a
# poster again. Missing posters are made once in the same bounded background
# job, and a folder whose videos are too few to be a season keeps the ordinary
# per-row poster path.
#
# The package is still Manager, and lib/JawnOS/Manager/Index.pm maps every sub
# name here to this file; Manager.pm loads it on the first call.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use Digest::SHA qw(sha256_hex);
use Fcntl qw(:DEFAULT O_CREAT O_EXCL O_WRONLY);
use File::Slurp qw(read_file write_file);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);

# The montage is a grid of square tiles. A folder with two or more videos is a
# season worth one sheet; one video keeps the ordinary poster that /file_open
# already makes.
our $music_montage_min_files = 2;
our $music_montage_cols = 6;
our $music_montage_tile = 200;
our $music_montage_lock_stale = 900;

# A poster smaller than this is not a picture: ffmpeg's frame for a black
# leader (or a failed decode) is a few hundred bytes of flat pixels, while a
# drawn 200px tile is kilobytes. A blank must never count as done, or a season
# keeps its blank tiles for ever.
our $music_montage_poster_min = 1024;

# A frame this bright is a recognizable picture; a darker one is a black leader
# or a night scene, so the build keeps looking at the next candidate.
our $music_montage_poster_bright = 0.10;

# Manager.pm owns the worker's one Mojo::Log; a part reaches it by name.
our $log;

# The listing and the manifest are read once per request per folder. The keys
# carry the directory inode/mtime and the manifest inode/size/mtime, so a
# rebuilt sheet is seen on the next request without a cache flush.
our %music_montage_names_memo;
our %music_montage_manifest_memo;

# The video containers the poster path understands. A .enc wrapper is still the
# media it wraps, so the suffix is stripped before the extension is read.
my $music_montage_video_ext =
	qr/\.(?:mp4|m4v|webm|mpg|mpeg|mov|mkv|avi|ts|m2ts|3gp|3g2|ogv|flv|wmv)$/i;

# The video names in one folder, sorted, as the tiles are laid out. A hidden
# file (and the .thumbs folder itself) is not an episode.
sub music_montage_video_names($folder, $fresh = 0) {
	return [] unless defined $folder && length $folder && -d $folder;
	my @dir = stat($folder);
	my $key = join('|', $folder, (@dir ? @dir[1, 9] : (0, 0)));
	if ($fresh) {
		delete $music_montage_names_memo{$_}
			for grep { index($_, "$folder|") == 0 } keys %music_montage_names_memo;
	}
	elsif (exists $music_montage_names_memo{$key}) {
		return $music_montage_names_memo{$key};
	}
	my $dh;
	opendir($dh, $folder) or return [];
	my @names;
	while (defined(my $name = readdir($dh))) {
		next if $name eq '.' || $name eq '..';
		next if $name =~ /^\./;
		next unless -f "$folder/$name";
		utf8::decode($name) unless utf8::is_utf8($name);
		my $probe = $name;
		$probe =~ s/\.enc$//i;
		next unless $probe =~ $music_montage_video_ext;
		push @names, $name;
	}
	closedir($dh);
	@names = sort @names;
	my $out = \@names;
	$music_montage_names_memo{$key} = $out;
	return $out;
}

# The poster beside the video: .thumbs/<basename without its last extension>.png.
# One extension is stripped, exactly as /file_open's poster path does, so a
# .mp4.enc keeps the .mp4 in its poster name.
sub music_montage_poster_path($folder, $name) {
	my $stem = defined $name ? $name : '';
	$stem =~ s/\.[^.\/]+$//;
	return "$folder/.thumbs/$stem.png";
}

# A poster is done only when it is a real picture. The build records the chosen
# frame's brightness in a `.mean` sidecar, and a frame it could not draw at all
# gets a `.none` marker; either is a decision, not a missing poster. A poster
# with neither is an old /file_open thumb: the build reads its mean from the
# PNG and adopts it when it is bright, so populating the library does not
# decode every episode again, and rebuilds only the dark or blank ones, which
# is what repairs a season's dark tiles. This check stays cheap for requests.
sub music_montage_poster_ready($folder, $name) {
	my $poster = &music_montage_poster_path($folder, $name);
	return 0 unless -e $poster;
	return 1 if -e $poster . '.mean' || -e $poster . '.none';
	return 0;
}

# The mean brightness of a PNG tile (0..1), or undef. One cheap identify on a
# small tile decides whether a candidate is a picture or a black frame.
sub music_montage_frame_mean($folder, $bytes) {
	return undef unless defined $bytes && length $bytes;
	my $tmp = "$folder/.thumbs/.mean." . &subs::random_string_creator(8);
	return undef unless write_file($tmp, $bytes);
	my $out = &run_thumb_command(
		'magick identify -format ' . &subs::shell_quote('%[fx:mean]')
		. ' ' . &subs::shell_quote($tmp), 5);
	unlink $tmp;
	$out = '' unless defined $out;
	$out =~ s/\s+//g;
	return $out if $out =~ /^\d*\.?\d+$/;
	return undef;
}

# Tile positions for a sorted list of names: six across, 200px square.
sub music_montage_layout($names) {
	my $list = ref $names eq 'ARRAY' ? $names : [];
	my $cols = $music_montage_cols;
	my $tile = $music_montage_tile;
	my $n = scalar @$list;
	my $rows = $n ? int(($n + $cols - 1) / $cols) : 0;
	my %files;
	my $i = 0;
	for my $name ( @$list ) {
		$files{$name} = {
			x => ($i % $cols) * $tile,
			y => int($i / $cols) * $tile,
		};
		$i++;
	}
	return { cols => $cols, tile => $tile, rows => $rows, files => \%files };
}

# What the sheet was built from: the sorted names and each poster's presence,
# size and mtime. A generated or replaced poster changes this, which is what
# makes the cached manifest stale.
sub music_montage_signature($folder, $names) {
	my @parts;
	for my $name ( @{ ref $names eq 'ARRAY' ? $names : [] } ) {
		my $poster = &music_montage_poster_path($folder, $name);
		my @st = stat($poster);
		# A blank poster is not part of a finished sheet: encode it as missing
		# so the sheet is rebuilt instead of served with a black tile. A marker
		# makes a known-blank poster stable, so the sheet is not rebuilt for ever.
		my $ready = &music_montage_poster_ready($folder, $name) ? 1 : 0;
		my @mean = stat($poster . '.mean');
		my @none = stat($poster . '.none');
		my $part = join("\x1f", $name,
			$ready ? (1, $st[7] // 0, $st[9] // 0, $mean[9] // 0, $none[9] // 0) : (0, 0, 0, 0, 0));
		utf8::encode($part);
		push @parts, $part;
	}
	return sha256_hex(join("\x1e", @parts));
}

# The cached manifest, only when its sheet is there too. A missing or unreadable
# JSON is a miss, not an error: the job writes it atomically.
sub music_montage_manifest_read($folder) {
	return undef unless defined $folder && length $folder;
	my $png = "$folder/.thumbs/.montage.png";
	my $json = "$folder/.thumbs/.montage.json";
	my @pst = stat($png);
	return undef unless @pst && $pst[7] > 0;
	my @st = stat($json);
	return undef unless @st && $st[7] > 0;
	my $key = join('|', $folder, $st[1] // 0, $st[7], $st[9]);
	return $music_montage_manifest_memo{$key} if exists $music_montage_manifest_memo{$key};
	my $raw = eval { read_file($json) };
	my $data = (defined $raw && length $raw) ? eval { decode_json($raw) } : undef;
	return undef unless ref $data eq 'HASH' && ref $data->{'files'} eq 'HASH';
	$music_montage_manifest_memo{$key} = $data;
	# keep one read per folder; a rebuild would otherwise collect a new entry
	# every time the sheet changed in a long-lived worker
	delete $music_montage_manifest_memo{$_}
		for grep { $_ ne $key && index($_, "$folder|") == 0 } keys %music_montage_manifest_memo;
	return $data;
}

sub music_montage_url($folder, $sig) {
	my $token = (defined $sig && length $sig) ? substr($sig, 0, 16) : '0';
	return '/manager/music/montage?folder=' . &subs::url_escape_utf8($folder)
		. '&format=png&v=' . $token;
}

# What one video row should draw. A ready manifest gives the row its tile; a
# folder with a season but no sheet yet gives a pending marker, which the client
# turns into the tile when the background job finishes. A single video, an
# archive row or a peer's file keeps the ordinary poster path.
sub music_montage_row($f) {
	return undef unless ref $f eq 'HASH';
	return undef unless (($f->{'type'} // '') eq 'video');
	return undef if $f->{'archive'};
	return undef if length($f->{'remote_uuid'} // '');
	my $file = $f->{'filename'} // '';
	return undef unless length $file;
	my ($folder, $name) = $file =~ m{^(.*)/([^/]+)$};
	return undef unless defined $folder && length $folder && length $name;
	my $names = &music_montage_video_names($folder);
	return undef unless ref $names eq 'ARRAY' && @$names >= $music_montage_min_files;
	my $cached = &music_montage_manifest_read($folder);
	# A cached sheet is only ready if it still describes the posters on disk. A
	# blank poster regenerated, or any poster replaced, leaves the old signature
	# behind; the row must go pending so the client polls and the build repaints
	# the tile instead of keeping a black one.
	if ($cached && ref $cached->{'files'} eq 'HASH'
		&& ($cached->{'sig'} // '') eq &music_montage_signature($folder, $names)) {
		my $tile = $cached->{'files'}->{$name};
		if (ref $tile eq 'HASH') {
			return {
				ready => 1,
				folder => $folder,
				name => $name,
				url => &music_montage_url($folder, $cached->{'sig'}),
				cols => $cached->{'cols'} || $music_montage_cols,
				tile => $cached->{'tile'} || $music_montage_tile,
				rows => $cached->{'rows'} || 0,
				x => $tile->{'x'} || 0,
				y => $tile->{'y'} || 0,
			};
		}
	}
	return {
		ready => 0,
		folder => $folder,
		name => $name,
		cols => $music_montage_cols,
		tile => $music_montage_tile,
	};
}

# The JSON answer for the route. On a miss it starts the one background job for
# the folder and answers "not ready"; the next poll reads what the job wrote.
sub music_montage_status($folder) {
	my $names = &music_montage_video_names($folder, 1);
	my $layout = &music_montage_layout($names);
	my $pending = {
		ready => 0,
		cols => $layout->{'cols'},
		tile => $layout->{'tile'},
		rows => $layout->{'rows'},
		files => {},
	};
	return $pending unless ref $names eq 'ARRAY' && @$names >= $music_montage_min_files;
	# While a build owns the lock the sheet cannot be newer than it; answer
	# pending without statting every poster on each poll. The build removes the
	# lock when it finishes, and an abandoned one is reclaimed after the bound.
	my @lock = stat("$folder/.thumbs/.montage.lock");
	return $pending if @lock && time() - $lock[9] <= $music_montage_lock_stale;
	my $cached = &music_montage_manifest_read($folder);
	my $sig = &music_montage_signature($folder, $names);
	my @pst = stat("$folder/.thumbs/.montage.png");
	if ($cached && ($cached->{'sig'} // '') eq $sig && @pst && $pst[7] > 0) {
		return {
			ready => 1,
			url => &music_montage_url($folder, $sig),
			cols => $cached->{'cols'} || $layout->{'cols'},
			tile => $cached->{'tile'} || $layout->{'tile'},
			rows => $cached->{'rows'} || $layout->{'rows'},
			files => $cached->{'files'} || {},
		};
	}
	&music_montage_spawn($folder);
	return $pending;
}

# One job per folder. The marker is the claim; a child killed before it could
# clean up is abandoned after the bound, the same rule the poster cache uses.
sub music_montage_spawn($folder) {
	return 0 unless defined $folder && length $folder && -d $folder;
	my $thumbs = "$folder/.thumbs";
	mkdir $thumbs unless -d $thumbs;
	return 0 unless -d $thumbs && -w $thumbs;
	my $lock = "$thumbs/.montage.lock";
	my $fh;
	unless (sysopen($fh, $lock, O_CREAT | O_EXCL | O_WRONLY, 0600)) {
		my @st = stat($lock);
		return 0 unless @st && time() - $st[9] > $music_montage_lock_stale;
		unlink $lock;
		return 0 unless sysopen($fh, $lock, O_CREAT | O_EXCL | O_WRONLY, 0600);
	}
	close $fh;
	my $root = $folder;
	# fork => 1 is not optional: a build that runs inline holds the request worker
	# for the length of the season, and a die inside the inner eval used to leave
	# only a blank tile and no reason anywhere. The child is its own process, and
	# a build that does not finish says why in the log.
	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		my $result = eval { &music_montage_build($root, $lock) };
		my $error = $@;
		unless ($result) {
			my $why = $error ? ($error =~ s/\s+/ /gr) : 'the build did not finish';
			eval { $log->error('music montage: ' . $root . ' - ' . $why) } if $log;
		}
		unlink $lock;
	}, { name => 'music montage', fork => 1 });
	return 1;
}

# The exact poster command /file_open uses, at an explicit seek.
sub music_montage_poster_command_at($file, $seek) {
	return 'ffmpeg -nostdin -ss ' . &subs::shell_quote($seek)
		. ' -i ' . &subs::shell_quote($file)
		. ' -vframes 1 -c:v png -f image2pipe - | magick - -resize 200x200 -';
}

sub music_montage_poster_command($file, $duration) {
	return &music_montage_poster_command_at($file, &subs::thumbnail_seek_position($duration));
}

# The file's length in seconds, from one cheap ffprobe. The build is already a
# child and off the request path; a probe here costs tens of milliseconds and
# is what tells the poster which frame to take. Without it the seek falls back
# to one second, which is a black leader on a DVD transfer.
sub music_montage_duration($file) {
	return undef unless defined $file && length $file;
	my $out = &run_thumb_command(
		'ffprobe -v error -show_entries format=duration -of csv=p=0 '
		. &subs::shell_quote($file), 10);
	$out = '' unless defined $out;
	$out =~ s/\s+//g;
	return $out if $out =~ /^\d+(?:\.\d+)?$/;
	return undef;
}

# The frames worth trying for a poster: the duration's bucket first, then a
# later frame for a long file and a safer early one. A blank frame is only
# accepted when every candidate is blank (the file really has no picture).
sub music_montage_seek_list($duration) {
	my @seeks = (&subs::thumbnail_seek_position($duration));
	my $seconds = (defined $duration && $duration =~ /^\d+(?:\.\d+)?$/) ? $duration : 0;
	push @seeks, '00:05:00.020' if $seconds > 360;
	push @seeks, '00:00:20.000';
	my %seen;
	return [ grep { !$seen{$_}++ } @seeks ];
}

# The background child: adopt an old poster from its own pixels when it is
# bright, make every remaining poster (one ffmpeg at a time on the house slot),
# lay the tiles out with a blank for what could not be drawn, then write the
# sheet and the manifest. A missing poster leaves a blank tile; the job still
# completes.
sub music_montage_build($folder, $lock) {
	return unless defined $folder && length $folder && -d $folder;
	my $thumbs = "$folder/.thumbs";
	mkdir $thumbs unless -d $thumbs;
	return unless -d $thumbs;
	my $names = &music_montage_video_names($folder, 1);
	return unless ref $names eq 'ARRAY' && @$names;

	my $blank = "$thumbs/.blank.png";
	unless (-e $blank && (-s $blank) > 100) {
		my $slot = &thumb_generation_slot();
		if ($slot) {
			&run_thumb_command('magick -size 200x200 xc:none '
				. &subs::shell_quote('png:' . $blank), 30);
			close $slot;
		}
	}

	my $info = eval {
		&subs::cache_get({ app => 'music', context => 'file_information', subcontext => $folder })
	} || {};
	# Music's listing stores a folder's per-file facts under the *artist* folder
	# (the parent of the album folder), so this build's own read can be empty
	# even after a visit. Read that key too; a duration here is what makes the
	# frame land past a black leader.
	my $parent = $folder;
	$parent =~ s{/[^/]+$}{};
	if ($parent ne $folder) {
		my $more = eval {
			&subs::cache_get({ app => 'music', context => 'file_information', subcontext => $parent })
		} || {};
		for my $key ( keys %$more ) {
			$info->{$key} = $more->{$key} unless exists $info->{$key};
		}
	}

	for my $name ( @$names ) {
		# the builtin, never the &-form: Manager has an AUTOLOAD, and a &-call to
		# a builtin name resolves through it and dies.
		utime(undef, undef, $lock) if $lock && -e $lock;
		my $poster = &music_montage_poster_path($folder, $name);
		my $marker = $poster . '.none';
		next if &music_montage_poster_ready($folder, $name);
		# An old /file_open thumb has no sidecar. Read the picture it already is
		# and adopt it when it is bright enough: the library is being populated,
		# and a good poster must not cost another ffprobe + ffmpeg decode just to
		# learn what the PNG already shows. A dark or blank one falls through to
		# a fresh decode, which repairs a black leader.
		if (-e $poster && (-s $poster) >= $music_montage_poster_min) {
			my $raw = eval { read_file($poster) };
			my $mean = (defined $raw && length $raw) ? &music_montage_frame_mean($folder, $raw) : undef;
			if (defined $mean && $mean >= $music_montage_poster_bright
				&& write_file($poster . '.mean', sprintf('%.4f', $mean))) {
				next;
			}
		}
		# A sealed file is decrypted by its own path; this job cannot open it,
		# so it leaves the blank tile rather than a failed ffmpeg.
		next if $name =~ /\.enc$/i;
		my $file = "$folder/$name";
		next unless -f $file;
		my ($bytes, $best_mean) = (undef, -1);
		my $native = eval { &native_thumb_png($file, 200) };
		if (defined $native && length $native) {
			$bytes = $native;
			my $mean = &music_montage_frame_mean($folder, $native);
			$best_mean = defined $mean ? $mean : 0;
		}
		else {
			my $duration = (ref $info->{$file} eq 'HASH') ? $info->{$file}->{'duration'} : undef;
			$duration = &music_montage_duration($file) unless defined $duration;
			# A dark frame is as useless as a blank one, so try the candidates and
			# keep the brightest: the largest bytes could be a detailed night
			# scene. Stop at the first recognizable frame.
			for my $seek ( @{ &music_montage_seek_list($duration) } ) {
				my $command = &music_montage_poster_command_at($file, $seek);
				my $slot = &thumb_generation_slot();
				my $waited = 0;
				until ($slot || $waited >= 60) {
					select(undef, undef, undef, 1);
					$waited++;
					# the builtin, never the &-form: Manager has an AUTOLOAD, and
					# a &-call to a builtin name resolves through it and dies.
					utime(undef, undef, $lock) if $lock && -e $lock;
					$slot = &thumb_generation_slot();
				}
				my $got = $slot ? eval { &run_thumb_command($command) } : undef;
				close($slot) if $slot;
				next unless defined $got && length $got;
				my $mean = &music_montage_frame_mean($folder, $got);
				$mean = 0 unless defined $mean;
				if ($mean > $best_mean) { $best_mean = $mean; $bytes = $got; }
				last if $mean >= $music_montage_poster_bright;
			}
		}
		if (defined $bytes && length $bytes) {
			# write beside the cache and move it into place, so a reader never
			# sees a half-written poster
			my $tmp = $poster . '.tmp' . &subs::random_string_creator(6);
			if (write_file($tmp, $bytes)) {
				rename $tmp, $poster or unlink $tmp;
				# Record the chosen frame's brightness so a rebuild does not chase
				# a genuinely dark file; a frame too small to be a picture is
				# settled blank instead.
				unlink $marker;
				if (length($bytes) >= $music_montage_poster_min) {
					write_file($poster . '.mean', sprintf('%.4f', $best_mean >= 0 ? $best_mean : 0));
					unlink $poster . '.none';
				}
				else {
					write_file($marker, 'blank') or unlink $marker;
					unlink $poster . '.mean';
				}
			}
		}
	}

	my @tiles;
	for my $name ( @$names ) {
		my $poster = &music_montage_poster_path($folder, $name);
		if (&music_montage_poster_ready($folder, $name)) { push @tiles, $poster; }
		elsif (-e $blank && (-s $blank) > 100) { push @tiles, $blank; }
		else { return; }
	}
	return unless @tiles;

	my $tmp_png = "$thumbs/.montage.png.tmp" . &subs::random_string_creator(6);
	my $command = 'magick montage -background none -tile 6x -geometry 200x200+0+0 -border 0 '
		. join(' ', map { &subs::shell_quote($_) } @tiles)
		. ' ' . &subs::shell_quote('png:' . $tmp_png);
	&run_thumb_command($command, 120);
	if (-e $tmp_png && (-s $tmp_png) > 0) {
		rename $tmp_png, "$thumbs/.montage.png" or unlink $tmp_png;
	}
	else {
		unlink $tmp_png;
		eval { $log->error('music montage: the sheet command failed for ' . $folder) } if $log;
	}
	return unless -e "$thumbs/.montage.png" && (-s "$thumbs/.montage.png") > 0;

	my $sig = &music_montage_signature($folder, $names);
	my $layout = &music_montage_layout($names);
	my $json = encode_json({
		sig => $sig,
		cols => $layout->{'cols'},
		tile => $layout->{'tile'},
		rows => $layout->{'rows'},
		files => $layout->{'files'},
		built => time(),
	});
	my $tmp_json = "$thumbs/.montage.json.tmp" . &subs::random_string_creator(6);
	if (write_file($tmp_json, $json)) {
		rename $tmp_json, "$thumbs/.montage.json" or unlink $tmp_json;
	}
	return 1;
}

1;
