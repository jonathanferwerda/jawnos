package JawnOS::Stage::Codes;

# Stage's online remote-code library. A small, curated catalogue names a public
# source file for a brand (IRDB's NEC CSV tree, or the LIRC XML remotes tree),
# parses it into the address/command pair the watch's NEC frame builder wants,
# and imports the chosen buttons as named remotes on one IR endpoint. The page
# only ever names a catalogue id: the URL is code here, never a client value, so
# a request cannot aim the house's HTTP client at another host.
#
# The parsers are pure functions over text, so a test pins them from a fixture
# without the network. A fetch that fails says so; no code is invented.

use strict;
use warnings;

use Mojo::UserAgent ();

use JawnOS::Stage::Remote ();

my $CACHE_TTL = 3600;
my %CACHE;

# The catalogue. The Toshiba set is a TV remote (NEC1 address 64); the Polaroid
# set is a DVD player's remote (NEC address 32), the only Polaroid source the
# public tree carries. A TV set for a Polaroid can be added here when one is
# known, and learned codes cover what no library has.
my @SOURCES = (
	{
		'id'     => 'toshiba_tv',
		'brand'  => 'Toshiba',
		'kind'   => 'TV',
		'model'  => 'TV (IRDB)',
		'source' => 'IRDB',
		'url'    => 'https://raw.githubusercontent.com/probonopd/irdb/master/codes/Toshiba/TV/64%2C-1.csv',
		'note'   => 'NEC address 64. Power, input, volume, channels and the menu keys.',
	},
	{
		'id'     => 'polaroid_dvp1000',
		'brand'  => 'Polaroid',
		'kind'   => 'DVD',
		'model'  => 'DVP-1000',
		'source' => 'LIRC',
		'url'    => 'https://raw.githubusercontent.com/probonopd/lirc-remotes/xml/polaroid/DVP-1000.xml',
		'note'   => 'NEC address 32. A DVD player set; a Polaroid TV may use another address and can be learned.',
	},
);

# One spelling for the buttons a handset draws. A source's own name is kept as
# the label when it has no canonical match, so nothing is hidden.
my %CANONICAL = (
	'power'               => 'Power',
	'key_power'           => 'Power',
	'input source'        => 'Input',
	'tv/video'            => 'Input',
	'tvpicture'           => 'Input',
	'volume +'            => 'Volume Up',
	'volume up'           => 'Volume Up',
	'key_volumeup'        => 'Volume Up',
	'volume -'            => 'Volume Down',
	'volume down'         => 'Volume Down',
	'key_volumedown'      => 'Volume Down',
	'mute'                => 'Mute',
	'key_mute'            => 'Mute',
	'channel +'           => 'Channel Up',
	'channel up'          => 'Channel Up',
	'channel -'           => 'Channel Down',
	'channel down'        => 'Channel Down',
	'menu/enter'          => 'Menu',
	'menu / enter'        => 'Menu',
	'menu'                => 'Menu',
	'key_menu'            => 'Menu',
	'enter'               => 'OK',
	'key_enter'           => 'OK',
	'key_ok'              => 'OK',
	'exit'                => 'Back',
	'back'                => 'Back',
	'key_back'            => 'Back',
	'channel +/cursor up' => 'Up',
	'key_up'              => 'Up',
	'up'                  => 'Up',
	'channel -/cursor dn' => 'Down',
	'key_down'            => 'Down',
	'down'                => 'Down',
	'volume -/cursor lt'  => 'Left',
	'key_left'            => 'Left',
	'left'                => 'Left',
	'volume +/cursor rt'  => 'Right',
	'key_right'           => 'Right',
	'right'               => 'Right',
	'setup'               => 'Setup',
	'key_setup'           => 'Setup',
	'title'               => 'Title',
	'key_title'           => 'Title',
	'play'                => 'Play',
	'key_play'            => 'Play',
	'pause'               => 'Pause',
	'key_pause'           => 'Pause',
	'stop'                => 'Stop',
	'key_stop'            => 'Stop',
	'next'                => 'Next',
	'key_next'            => 'Next',
	'previous'            => 'Previous',
	'key_previous'        => 'Previous',
	'eject'               => 'Open/Close',
	'key_ejectcd'         => 'Open/Close',
	'subtitle'            => 'Subtitle',
	'key_subtitle'        => 'Subtitle',
	'zoom'                => 'Zoom',
	'key_zoom'            => 'Zoom',
);

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _canonical {
	my ($raw) = @_;
	my $key = lc _text($raw);
	$key =~ s/\s+/ /g;
	return $1 if $key =~ /^(?:key_)?([0-9])$/;
	return $CANONICAL{$key} // '';
}

sub _label {
	my ($raw) = @_;
	my $text = _text($raw);
	return '' unless length $text;
	$text =~ s/^key_//i;
	$text =~ s/_/ /g;
	$text =~ s/\s+/ /g;
	$text =~ s/\b([a-z])/uc $1/ge;
	return $text;
}

sub _button {
	my ($raw, $address, $command) = @_;
	my $canonical = _canonical($raw);
	return {
		'raw_name'  => _text($raw),
		'name'      => length $canonical ? $canonical : _label($raw),
		'label'     => length $canonical ? $canonical : _label($raw),
		'canonical' => length $canonical ? 1 : 0,
		'protocol'  => 'NEC',
		'address'   => 0 + $address,
		'command'   => 0 + $command,
		'bits'      => 32,
		'repeats'   => 1,
	};
}

# IRDB's CSV: functionname,protocol,device,subdevice,function. Only the NEC
# rows are usable by the watch's frame builder; a subdevice of -1 means the
# address is the 8-bit device alone, as every NEC1 TV row here is.
sub _parse_irdb_csv {
	my ($text) = @_;
	my @buttons;
	for my $line ( split /\r?\n/, $text ) {
		next if $line =~ /^\s*(?:#|$)/;
		my @field = split /,/, $line, -1;
		next unless scalar @field >= 5;
		my ($raw, $protocol, $device, $subdevice, $function) = @field[0 .. 4];
		next unless $protocol =~ /^NEC/i;
		next unless $device =~ /^\d+$/ && $function =~ /^\d+$/;
		my $address = 0 + $device;
		$address |= (0 + $subdevice) << 8
			if defined $subdevice && $subdevice =~ /^-?\d+$/ && $subdevice >= 0;
		push @buttons, _button($raw, $address, $function);
	}
	return \@buttons;
}

# LIRC's XML: each <code> carries a <decoding protocol="NEC" device=".."
# subdevice=".." obc=".."> element. The `obc` is the command. A subdevice of
# -1 is absent, so the device alone is the address.
sub _parse_lirc_xml {
	my ($text) = @_;
	my @buttons;
	while ($text =~ /<code\b([^>]*)>(.*?)<\/code>/gs) {
		my ($attr, $body) = ($1, $2);
		my ($raw) = $attr =~ /\bname="([^"]*)"/;
		next unless defined $raw && length $raw;
		my ($decoding) = $body =~ /<decoding\b([^>]*)\/?>/s;
		next unless defined $decoding;
		my ($protocol) = $decoding =~ /\bprotocol="([^"]*)"/;
		next unless defined $protocol && $protocol =~ /^NEC$/i;
		my ($device) = $decoding =~ /\bdevice="(-?\d+)"/;
		my ($subdevice) = $decoding =~ /\bsubdevice="(-?\d+)"/;
		my ($command) = $decoding =~ /\bobc="(-?\d+)"/;
		next unless defined $device && $device >= 0 && defined $command && $command >= 0;
		my $address = 0 + $device;
		$address |= (0 + $subdevice) << 8
			if defined $subdevice && $subdevice >= 0;
		push @buttons, _button($raw, $address, $command);
	}
	return \@buttons;
}

# Exposed for the test and for a future source: the parser is chosen by the
# catalogue's `source` word, not by a client-supplied value.
sub stage_code_parse {
	my ($source, $text) = @_;
	return [] unless defined $text && length $text;
	return _parse_irdb_csv($text) if _text($source) =~ /^irdb$/i;
	return _parse_lirc_xml($text) if _text($source) =~ /^lirc$/i;
	return [];
}

# The catalogue, without the button lists: a page can draw the choices without
# a network fetch. `stage_code_source` fetches one.
sub stage_code_catalog {
	my @out;
	for my $source ( @SOURCES ) {
		push @out, {
			'id'     => $source->{'id'},
			'brand'  => $source->{'brand'},
			'kind'   => $source->{'kind'},
			'model'  => $source->{'model'},
			'source' => $source->{'source'},
			'note'   => $source->{'note'},
		};
	}
	return \@out;
}

sub _catalog_source {
	my ($id) = @_;
	$id = _text($id);
	return undef unless length $id;
	for my $source ( @SOURCES ) {
		return $source if $source->{'id'} eq $id;
	}
	return undef;
}

# The catalogue entry as the page sees it: everything but the fetch URL, so the
# client cannot learn a target to ask for and the URL stays the server's.
sub _public_source {
	my ($source) = @_;
	return { map { $_ => $source->{$_} } grep { $_ ne 'url' } keys %{$source} };
}

# Fetch one source and parse it. The parsed list is held for an hour in this
# process, so pressing the same source twice does not dial the network twice.
# A failed fetch or an empty parse is a named error with no buttons.
sub stage_code_source {
	my ($id) = @_;
	my $source = _catalog_source($id);
	return { 'ok' => 0, 'error' => 'unknown code source', 'id' => _text($id) }
		unless $source;

	my $now = time;
	my $cached = $CACHE{$source->{'id'}};
	if ($cached && $now - $cached->{'at'} < $CACHE_TTL) {
		return {
			'ok' => 1, %{_public_source($source)}, 'buttons' => $cached->{'buttons'}, 'cached' => 1,
		};
	}

	my $ua = Mojo::UserAgent->new(
		connect_timeout    => 3,
		inactivity_timeout => 5,
		max_redirects      => 2,
	);
	my $res = eval { $ua->get($source->{'url'})->result };
	unless ($res && $res->is_success) {
		return {
			'ok' => 0, %{_public_source($source)}, 'buttons' => [],
			'error' => 'the online code library did not answer',
		};
	}
	my $buttons = stage_code_parse($source->{'source'}, $res->body || '');
	unless (ref $buttons eq 'ARRAY' && scalar @{$buttons}) {
		return {
			'ok' => 0, %{_public_source($source)}, 'buttons' => [],
			'error' => 'the source named no NEC codes',
		};
	}
	$CACHE{$source->{'id'}} = { 'at' => $now, 'buttons' => $buttons };
	return { 'ok' => 1, %{_public_source($source)}, 'buttons' => $buttons, 'cached' => 0 };
}

# Which parsed buttons a request asks for. A request with no names takes the
# whole set (the page's "Add all"); a request with names takes exactly those.
# Exposed so the selection is tested without a database or a socket.
sub stage_code_pick {
	my ($buttons, $names) = @_;
	$buttons = [] unless ref $buttons eq 'ARRAY';
	my @want = grep { defined $_ && length $_ }
		map { _text($_) }
		@{ ref $names eq 'ARRAY' ? $names : [] };
	return [ @{$buttons} ] unless @want;
	my %want = map { $_ => 1 } @want;
	return [ grep { ref $_ eq 'HASH' && $want{$_->{'name'} // ''} } @{$buttons} ];
}

# Save the chosen buttons on one endpoint as named remotes. The NEC sequence is
# the same frame the watch's firmware sends, so a library code, a typed code
# chart value and a learned capture all replay through the same send path.
sub stage_code_import {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $endpoint_id = _text($data->{'endpoint'});
	my $endpoint = JawnOS::Stage::Remote::stage_ir_endpoint($endpoint_id);
	unless (ref $endpoint eq 'HASH') {
		return { 'ok' => 0, 'error' => "unknown endpoint '$endpoint_id'", 'endpoint' => $endpoint_id };
	}
	unless (($endpoint->{'kind'} // '') eq 'blaster') {
		return {
			'ok' => 0, 'endpoint' => $endpoint->{'id'},
			'error' => 'that endpoint only receives IR; choose a blaster',
		};
	}
	unless ($endpoint->{'configured'}) {
		return {
			'ok' => 0, 'endpoint' => $endpoint->{'id'},
			'error' => 'configure that endpoint with an address or chip id first',
		};
	}
	my $source = stage_code_source(_text($data->{'source'}));
	unless ($source->{'ok'}) {
		return {
			'ok' => 0,
			'endpoint' => $endpoint->{'id'},
			'source' => _text($data->{'source'}),
			'error' => $source->{'error'} || 'the code source could not be read',
		};
	}
	my $picked = stage_code_pick($source->{'buttons'}, $data->{'names'});
	unless (scalar @{$picked}) {
		return {
			'ok' => 0, 'endpoint' => $endpoint->{'id'},
			'source' => $source->{'id'},
			'error' => 'that request names no codes from the source',
		};
	}

	my $pin = $endpoint->{'pins'}->[0];
	my (@saved, @errors);
	for my $button ( @{$picked} ) {
		my $seq = JawnOS::Stage::Remote::stage_ir_nec_seq(
			$button->{'address'}, $button->{'command'},
			$button->{'bits'} // 32, $button->{'repeats'} // 1,
		);
		my $added = &subs::remote_store_add({
			'edt'     => $endpoint->{'edt'},
			'chip_id' => $endpoint->{'chip_id'},
			'pin'     => $pin,
			'seq'     => $seq,
			'name'    => $button->{'name'},
		});
		$added = {} unless ref $added eq 'HASH';
		if ($added->{'ok'}) {
			push @saved, _text($added->{'name'}) || $button->{'name'};
		}
		else {
			push @errors, _text($added->{'error'}) || 'not saved';
		}
	}

	unless (@saved) {
		return {
			'ok' => 0, 'endpoint' => $endpoint->{'id'}, 'source' => $source->{'id'},
			'error' => $errors[0] || 'none of those codes could be saved',
		};
	}
	return {
		'ok'       => 1,
		'endpoint' => $endpoint->{'id'},
		'source'   => $source->{'id'},
		'saved'    => \@saved,
		'errors'   => \@errors,
	};
}

1;
