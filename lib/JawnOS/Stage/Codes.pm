package JawnOS::Stage::Codes;

# Stage's remote-code library. A source row names a public code file for one
# brand/kind/model (IRDB's NEC CSV tree, or the LIRC XML remotes tree); the
# parsed NEC buttons are stored in `stage_remote_code`, so a brand or a type can
# be searched and imported without a second network call. The page asks for a
# source row (uuid or curated id) and never for a URL: the URL is code on the
# server, so a request cannot aim the house's HTTP client at another host.
#
# The catalogue is not fixed to the two curated brands. `stage_code_refresh`
# reads the public trees' brand directories and records every model file it
# finds, and `stage_code_paste` takes a LIRC XML or IRDB CSV file for a source no
# tree carries. The parsers are pure functions over text, so a test pins them
# from a fixture without the network. A fetch that fails says so; no code is
# invented.

use strict;
use warnings;

use Mojo::JSON qw(decode_json);
use Mojo::UserAgent ();

use JawnOS::Stage::Remote ();

my $CACHE_TTL = 3600;
my %HTTP_CACHE;
my $GITHUB_UA = 'JawnOS-Stage/1.0';

# The two curated sources, seeded into the catalogue on first use. The Toshiba
# set is a TV remote (NEC1 address 64); the Polaroid set is a DVD player's
# remote (NEC address 32), the only Polaroid source the public tree carries. A
# TV set for a Polaroid can be pasted or learned, and the brand refresh finds
# every other model the trees carry.
my @SEED = (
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
		'note'   => 'NEC address 32. A DVD player set; a Polaroid TV may use another address and can be pasted or learned.',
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

	# Climate handsets (heat pump, AC, dehumidifier). The cycle key is `Mode`;
	# the words that name one cycle (auto, heat, cool, dry) are deliberately
	# absent, so a source's own spelling is kept rather than pressed as Mode.
	'mode'                  => 'Mode',
	'key_mode'              => 'Mode',
	'operation mode'        => 'Mode',
	'operation'             => 'Mode',
	'fan'                   => 'Fan',
	'key_fan'               => 'Fan',
	'fan speed'             => 'Fan',
	'fan speed +'           => 'Fan',
	'fan speed -'           => 'Fan',
	'fan+'                  => 'Fan',
	'fan-'                  => 'Fan',
	'temp +'                => 'Temp Up',
	'temp+'                 => 'Temp Up',
	'temp up'               => 'Temp Up',
	'temperature +'         => 'Temp Up',
	'temperature up'        => 'Temp Up',
	'key_temperatureup'     => 'Temp Up',
	'key_tempup'            => 'Temp Up',
	'temp -'                => 'Temp Down',
	'temp-'                 => 'Temp Down',
	'temp down'             => 'Temp Down',
	'temperature -'         => 'Temp Down',
	'temperature down'      => 'Temp Down',
	'key_temperaturedown'   => 'Temp Down',
	'key_tempdown'          => 'Temp Down',
	'humidity +'            => 'Humidity Up',
	'humidity+'             => 'Humidity Up',
	'humidity up'           => 'Humidity Up',
	'hum+'                  => 'Humidity Up',
	'key_humidityup'        => 'Humidity Up',
	'humidity -'            => 'Humidity Down',
	'humidity-'             => 'Humidity Down',
	'humidity down'         => 'Humidity Down',
	'hum-'                  => 'Humidity Down',
	'key_humiditydown'      => 'Humidity Down',
	'swing'                 => 'Swing',
	'key_swing'             => 'Swing',
	'swing v'               => 'Swing',
	'swing vertical'        => 'Swing',
	'swing h'               => 'Swing',
	'swing horizontal'      => 'Swing',
	'louver'                => 'Swing',
	'key_louver'            => 'Swing',
	'timer'                 => 'Timer',
	'key_timer'             => 'Timer',
	'turbo'                 => 'Turbo',
	'key_turbo'             => 'Turbo',
	'powerful'              => 'Turbo',
	'eco'                   => 'Eco',
	'key_eco'               => 'Eco',
	'energy saving'         => 'Eco',
	'sleep'                 => 'Sleep',
	'key_sleep'             => 'Sleep',

	# A stereo/receiver names its input selector by its own words.
	'source'                => 'Input',
	'key_source'            => 'Input',
	'band'                  => 'Input',
	'tuner'                 => 'Input',
	'power on/off'          => 'Power',
	'power on'              => 'Power',
	'power off'             => 'Power',
	'cursor up'             => 'Up',
	'cursor down'           => 'Down',
	'cursor left'           => 'Left',
	'cursor right'          => 'Right',
	'cursor enter'          => 'OK',
	'guide'                 => 'Menu',
	'clear'                 => 'Back',
	'input'                 => 'Input',
	'input tv tuner'        => 'Input',
	'input scroll'          => 'Input',
);

my %HANDSET = map { $_ => 1 } values %CANONICAL;
$HANDSET{$_} = 1 for '0' .. '9';

our $SCHEMA_OK = 0;
our $SEEDED = 0;

sub _text {
	my ($value) = @_;
	return '' if !defined $value || ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub _now {
	return eval { &subs::rightNow() } || time() * 1000;
}

sub _canonical {
	my ($raw) = @_;
	my $key = lc _text($raw);
	$key =~ s/\s+/ /g;
	return $1 if $key =~ /^(?:key[_ ]*)?([0-9])$/;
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
	my ($raw, $address, $command, $protocol, $subaddress, $bits, $seq) = @_;
	my $canonical = _canonical($raw);
	return {
		'raw_name'  => _text($raw),
		'name'      => length $canonical ? $canonical : _label($raw),
		'label'     => length $canonical ? $canonical : _label($raw),
		'canonical' => length $canonical ? 1 : 0,
		'protocol'  => $protocol || 'NEC',
		'address'   => 0 + $address,
		'subaddress'=> defined $subaddress ? 0 + $subaddress : 0,
		'command'   => 0 + $command,
		'bits'      => $bits || 32,
		'repeats'   => 1,
		'seq'       => _text($seq),
	};
}

# ---------------------------------------------------------------- the parsers

# IRDB's CSV: functionname,protocol,device,subdevice,function. The NEC,
# Samsung32, Sony SIRC, RC5 and RC6 rows are usable by the watch's frame
# builder; a subdevice of -1 means the address is the 8-bit device alone, as
# every NEC1 TV row here is, and for Samsung32 it means the second address byte
# repeats the device.
sub _parse_irdb_csv {
	my ($text) = @_;
	my @buttons;
	for my $line ( split /\r?\n/, $text ) {
		next if $line =~ /^\s*(?:#|$)/;
		my @field = split /,/, $line, -1;
		next unless scalar @field >= 5;
		my ($raw, $protocol, $device, $subdevice, $function) = @field[0 .. 4];
		my $sony = $protocol =~ /^Sony(12|15|20)\b/i ? $1 : '';
		my $samsung = $protocol =~ /^Samsung(?:32)?$/i ? 1 : 0;
		my $rc5 = $protocol =~ /^RC5\b/i ? 1 : 0;
		my $rc6 = $protocol =~ /^RC6\b/i ? 1 : 0;
		next unless $sony || $samsung || $rc5 || $rc6 || $protocol =~ /^NEC/i;
		next unless $device =~ /^\d+$/ && $function =~ /^\d+$/;
		if ($rc5) {
			push @buttons, _button($raw, $device, $function, 'RC5', 0, 14,
				JawnOS::Stage::Remote::stage_ir_rc5_seq($device, $function, 0, 1));
			next;
		}
		if ($rc6) {
			push @buttons, _button($raw, $device, $function, 'RC6', 0, 21,
				JawnOS::Stage::Remote::stage_ir_rc6_seq($device, $function, 0, 1));
			next;
		}
		if ($sony) {
			my $extended = (defined $subdevice && $subdevice =~ /^-?\d+$/ && $subdevice >= 0)
				? 0 + $subdevice : 0;
			push @buttons, _button($raw, $device, $function, 'SIRC', $extended, $sony,
				JawnOS::Stage::Remote::stage_ir_sirc_seq($device, $function, $sony, $extended));
			next;
		}
		if ($samsung) {
			my $device_byte = (0 + $device) & 0xFF;
			my $second = (defined $subdevice && $subdevice =~ /^\d+$/ && $subdevice <= 255)
				? 0 + $subdevice : $device_byte;
			push @buttons, _button($raw, $device_byte, $function, 'Samsung32', $second, 32,
				JawnOS::Stage::Remote::stage_ir_samsung32_seq($device_byte, $function, $second, 1));
			next;
		}
		my $address = 0 + $device;
		$address |= (0 + $subdevice) << 8
			if defined $subdevice && $subdevice =~ /^-?\d+$/ && $subdevice >= 0;
		push @buttons, _button($raw, $address, $function);
	}
	return \@buttons;
}

# LIRC's XML: each <code> carries a <decoding protocol="NEC" device=".."
# subdevice=".." obc=".."> element. The `obc` is the command. A subdevice of
# -1 is absent, so the device alone is the address (and for Samsung32 the
# second address byte repeats the device). NEC, Samsung32, Sony SIRC, RC5 and
# RC6 rows are read.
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
		next unless defined $protocol;
		my $sony = $protocol =~ /^Sony(12|15|20)\b/i ? $1 : '';
		my $samsung = $protocol =~ /^Samsung(?:32)?$/i ? 1 : 0;
		my $rc5 = $protocol =~ /^RC5\b/i ? 1 : 0;
		my $rc6 = $protocol =~ /^RC6\b/i ? 1 : 0;
		next unless $sony || $samsung || $rc5 || $rc6 || $protocol =~ /^NEC$/i;
		my ($device) = $decoding =~ /\bdevice="(-?\d+)"/;
		my ($subdevice) = $decoding =~ /\bsubdevice="(-?\d+)"/;
		my ($command) = $decoding =~ /\bobc="(-?\d+)"/;
		next unless defined $device && $device >= 0 && defined $command && $command >= 0;
		if ($rc5) {
			push @buttons, _button($raw, $device, $command, 'RC5', 0, 14,
				JawnOS::Stage::Remote::stage_ir_rc5_seq($device, $command, 0, 1));
			next;
		}
		if ($rc6) {
			push @buttons, _button($raw, $device, $command, 'RC6', 0, 21,
				JawnOS::Stage::Remote::stage_ir_rc6_seq($device, $command, 0, 1));
			next;
		}
		if ($sony) {
			my $extended = (defined $subdevice && $subdevice >= 0) ? 0 + $subdevice : 0;
			push @buttons, _button($raw, $device, $command, 'SIRC', $extended, $sony,
				JawnOS::Stage::Remote::stage_ir_sirc_seq($device, $command, $sony, $extended));
			next;
		}
		if ($samsung) {
			my $device_byte = (0 + $device) & 0xFF;
			my $second = (defined $subdevice && $subdevice >= 0 && $subdevice <= 255)
				? 0 + $subdevice : $device_byte;
			push @buttons, _button($raw, $device_byte, $command, 'Samsung32', $second, 32,
				JawnOS::Stage::Remote::stage_ir_samsung32_seq($device_byte, $command, $second, 1));
			next;
		}
		my $address = 0 + $device;
		$address |= (0 + $subdevice) << 8
			if defined $subdevice && $subdevice >= 0;
		push @buttons, _button($raw, $address, $command);
	}
	return \@buttons;
}

# Exposed for the test and for a pasted file: the parser is chosen by the
# source word, not by a client-supplied URL.
sub stage_code_parse {
	my ($source, $text) = @_;
	return [] unless defined $text && length $text;
	return _parse_irdb_csv($text) if _text($source) =~ /^irdb$/i;
	return _parse_lirc_xml($text) if _text($source) =~ /^lirc$/i;
	return [];
}

# ---------------------------------------------------------------- the store

sub _ensure_schema {
	return 1 if $SCHEMA_OK;
	my $ok = eval {
		&subs::db_query('create table if not exists stage_code_source ('
			. ' uuid VARCHAR(255) unique, id VARCHAR(80), source VARCHAR(25),'
			. ' brand VARCHAR(120), kind VARCHAR(60), model VARCHAR(160),'
			. ' url LONGTEXT, note LONGTEXT, updated VARCHAR(25),'
			. ' server_time VARCHAR(255), ost VARCHAR(25))');
		&subs::db_query('create index if not exists idx1_stage_code_source on stage_code_source (brand, kind, model)');
		&subs::db_query('create index if not exists idx2_stage_code_source on stage_code_source (id)');
		&subs::db_query('create table if not exists stage_remote_code ('
			. ' uuid VARCHAR(255) unique, source_uuid VARCHAR(255), source VARCHAR(25),'
			. ' brand VARCHAR(120), kind VARCHAR(60), model VARCHAR(160),'
			. ' button VARCHAR(120), label VARCHAR(120), protocol VARCHAR(25),'
			. ' address INTEGER, subaddress INTEGER, command INTEGER, bits INTEGER,'
			. ' repeats INTEGER, seq LONGTEXT, updated VARCHAR(25),'
			. ' server_time VARCHAR(255), ost VARCHAR(25))');
		&subs::db_query('create index if not exists idx1_stage_remote_code on stage_remote_code (brand, kind, model)');
		&subs::db_query('create index if not exists idx2_stage_remote_code on stage_remote_code (source_uuid)');
		1;
	};
	$SCHEMA_OK = 1 if $ok;
	return $ok;
}

sub _seed_sources {
	return if $SEEDED;
	return unless _ensure_schema();
	for my $source ( @SEED ) {
		my $row = eval { &subs::db_query(
			'select uuid from stage_code_source where id = ? limit 1', $source->{'id'}
		)->hash };
		if ($row && $row->{'uuid'}) {
			&subs::db_update('stage_code_source', {
				'source'  => $source->{'source'},
				'brand'   => $source->{'brand'},
				'kind'    => $source->{'kind'},
				'model'   => $source->{'model'},
				'url'     => $source->{'url'},
				'note'    => $source->{'note'},
				'updated' => _now(),
			}, { 'uuid' => $row->{'uuid'} });
		}
		else {
			&subs::db_insert('stage_code_source', {
				'uuid'    => 'code_' . $source->{'id'},
				'id'      => $source->{'id'},
				'source'  => $source->{'source'},
				'brand'   => $source->{'brand'},
				'kind'    => $source->{'kind'},
				'model'   => $source->{'model'},
				'url'     => $source->{'url'},
				'note'    => $source->{'note'},
				'updated' => _now(),
			});
		}
	}
	$SEEDED = 1;
}

sub _source_by_key {
	my ($key) = @_;
	$key = _text($key);
	return undef unless length $key;
	return eval {
		&subs::db_query(
			'select * from stage_code_source where uuid = ? or id = ? limit 1',
			$key, $key,
		)->hash;
	};
}

# The row as the page sees it: no fetch URL, so the client cannot learn a target
# to ask for. `loaded` says whether the parsed buttons are already stored.
sub _public_row {
	my ($row) = @_;
	return {} unless ref $row eq 'HASH';
	return {
		'uuid'   => $row->{'uuid'} // '',
		'id'     => $row->{'id'} // '',
		'source' => $row->{'source'} // '',
		'brand'  => $row->{'brand'} // '',
		'kind'   => $row->{'kind'} // '',
		'model'  => $row->{'model'} // '',
		'note'   => $row->{'note'} // '',
		(defined $row->{'loaded'} ? ('loaded' => 0 + $row->{'loaded'}) : ()),
	};
}

sub _is_handset {
	my ($name) = @_;
	return 0 unless defined $name && length $name;
	return $HANDSET{$name} ? 1 : 0;
}

sub _codes_for {
	my ($source_uuid) = @_;
	return [] unless defined $source_uuid && length $source_uuid;
	my $rows = eval {
		&subs::db_query(
			'select * from stage_remote_code where source_uuid = ? order by button',
			$source_uuid,
		)->hashes;
	} || [];
	my @out;
	for my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $name = _text($row->{'button'});
		next unless length $name;
		push @out, {
			'name'      => $name,
			'label'     => _text($row->{'label'}) || $name,
			'canonical' => _is_handset($name) ? 1 : 0,
			'protocol'  => _text($row->{'protocol'}) || 'NEC',
			'address'   => 0 + ($row->{'address'} // 0),
			'command'   => 0 + ($row->{'command'} // 0),
			'bits'      => 0 + ($row->{'bits'} // 32),
			'repeats'   => 0 + ($row->{'repeats'} // 1),
			'seq'       => _text($row->{'seq'}),
		};
	}
	return \@out;
}

sub _store_codes {
	my ($source, $buttons) = @_;
	return 0 unless ref $source eq 'HASH' && length(_text($source->{'uuid'})) && ref $buttons eq 'ARRAY';
	&subs::db_delete('stage_remote_code', { 'source_uuid' => $source->{'uuid'} });
	my $saved = 0;
	for my $button ( @{$buttons} ) {
		next unless ref $button eq 'HASH';
		my $name = _text($button->{'name'});
		next unless length $name;
		my $seq = _text($button->{'seq'});
		$seq = JawnOS::Stage::Remote::stage_ir_nec_seq(
			$button->{'address'}, $button->{'command'},
			$button->{'bits'} // 32, $button->{'repeats'} // 1,
		) unless length $seq;
		my $added = &subs::db_insert('stage_remote_code', {
			'source_uuid' => $source->{'uuid'},
			'source'      => $source->{'source'} // '',
			'brand'       => $source->{'brand'} // '',
			'kind'        => $source->{'kind'} // '',
			'model'       => $source->{'model'} // '',
			'button'      => $name,
			'label'       => _text($button->{'label'}) || $name,
			'protocol'    => $button->{'protocol'} // 'NEC',
			'address'     => 0 + ($button->{'address'} // 0),
			'subaddress'  => 0 + ($button->{'subaddress'} // 0),
			'command'     => 0 + ($button->{'command'} // 0),
			'bits'        => 0 + ($button->{'bits'} // 32),
			'repeats'     => 0 + ($button->{'repeats'} // 1),
			'seq'         => $seq,
			'updated'     => _now(),
		});
		$saved++ if $added;
	}
	return $saved;
}

# ---------------------------------------------------------------- the HTTP

sub _http_get {
	my ($url, $accept) = @_;
	$url = _text($url);
	return { 'error' => 'no source file' } unless length $url;
	my $cache_key = 'body:' . $url;
	my $now = time;
	if (my $cached = $HTTP_CACHE{$cache_key}) {
		return { 'body' => $cached->{'body'} } if $now - $cached->{'at'} < $CACHE_TTL;
	}
	my $ua = Mojo::UserAgent->new(
		connect_timeout    => 5,
		inactivity_timeout => 10,
		max_redirects      => 2,
	);
	my %headers = ( 'User-Agent' => $GITHUB_UA );
	$headers{'Accept'} = $accept if defined $accept && length $accept;
	my $res = eval { $ua->get($url => \%headers)->result };
	return { 'error' => 'the online code library did not answer' }
		unless $res && $res->is_success;
	my $body = $res->body || '';
	$HTTP_CACHE{$cache_key} = { 'at' => $now, 'body' => $body };
	return { 'body' => $body };
}

sub _github_json {
	my ($url) = @_;
	$url = _text($url);
	return [] unless length $url;
	my $cache_key = 'json:' . $url;
	my $now = time;
	if (my $cached = $HTTP_CACHE{$cache_key}) {
		return $cached->{'json'} if $now - $cached->{'at'} < $CACHE_TTL;
	}
	my $got = _http_get($url, 'application/vnd.github+json');
	return [] unless $got->{'body'};
	my $json = eval { decode_json($got->{'body'}) };
	return [] unless ref $json eq 'ARRAY';
	$HTTP_CACHE{$cache_key} = { 'at' => $now, 'json' => $json };
	return $json;
}

# ---------------------------------------------------------------- the catalogue

# The catalogue, without the button lists. `loaded` says whether the parsed
# buttons are already in the store, so the page can offer Add all at once.
sub stage_code_catalog {
	_ensure_schema();
	_seed_sources();
	my $rows = eval {
		&subs::db_query(
			'select s.*, (select count(*) from stage_remote_code c'
				. ' where c.source_uuid = s.uuid) as loaded'
				. ' from stage_code_source s order by s.brand, s.kind, s.model'
		)->hashes;
	} || [];
	return [ map { _public_row($_) } @{$rows} ];
}

# A brand/word/type search over the catalogue. The UI can narrow by kind
# ("heatpump", "AC", "TV") as well as by brand or model.
sub stage_code_search {
	my ($query, $kind) = @_;
	_ensure_schema();
	_seed_sources();
	my $q = _text($query);
	my $k = _text($kind);
	my $like = '%' . $q . '%';
	my $rows = eval {
		if (length $q) {
			&subs::db_query(
				'select s.*, (select count(*) from stage_remote_code c'
					. ' where c.source_uuid = s.uuid) as loaded'
					. ' from stage_code_source s'
					. ' where (s.brand like ? or s.kind like ? or s.model like ?)'
					. " and (? = '' or s.kind = ?)"
					. ' order by s.brand, s.kind, s.model limit 80',
				$like, $like, $like, $k, $k,
			)->hashes;
		}
		else {
			&subs::db_query(
				'select s.*, (select count(*) from stage_remote_code c'
					. ' where c.source_uuid = s.uuid) as loaded'
					. ' from stage_code_source s'
					. " where (? = '' or s.kind = ?)"
					. ' order by s.brand, s.kind, s.model limit 80',
				$k, $k,
			)->hashes;
		}
	} || [];
	return [ map { _public_row($_) } @{$rows} ];
}

# One source's buttons. A source already in the store answers without a network
# call. A source not yet fetched is read from its public file, parsed, and
# stored, so the next press is local.
sub stage_code_source {
	my ($key) = @_;
	_ensure_schema();
	_seed_sources();
	my $row = _source_by_key($key);
	return { 'ok' => 0, 'error' => 'unknown code source', 'id' => _text($key) }
		unless ref $row eq 'HASH' && length(_text($row->{'uuid'}));

	my $buttons = _codes_for($row->{'uuid'});
	if (scalar @{$buttons}) {
		return {
			'ok' => 1, %{ _public_row({ %{$row}, 'loaded' => 1 }) },
			'buttons' => $buttons, 'loaded' => 1, 'cached' => 1,
		};
	}

	my $url = _text($row->{'url'});
	unless (length $url) {
		return {
			'ok' => 0, %{ _public_row($row) }, 'buttons' => [],
			'error' => 'that source has no code file yet; paste one or learn it',
		};
	}
	my $got = _http_get($url);
	unless ($got->{'body'}) {
		return {
			'ok' => 0, %{ _public_row($row) }, 'buttons' => [],
			'error' => $got->{'error'} || 'the online code library did not answer',
		};
	}
	my $parsed = stage_code_parse($row->{'source'}, $got->{'body'});
	unless (scalar @{$parsed}) {
		return {
			'ok' => 0, %{ _public_row($row) }, 'buttons' => [],
			'error' => 'the source named no codes this watch can send (NEC, Samsung32, Sony SIRC, RC5 or RC6)',
		};
	}
	_store_codes($row, $parsed);
	return {
		'ok' => 1, %{ _public_row({ %{$row}, 'loaded' => 1 }) },
		'buttons' => _codes_for($row->{'uuid'}), 'loaded' => 1, 'cached' => 0,
	};
}

# Record every model file the public trees carry for one brand. The page names
# a brand; the two roots are read once and cached in the process, then the
# brand's LIRC directory and each IRDB kind directory are read. This is how a
# brand the catalogue has never seen (a heat pump, an AC) becomes searchable.
sub stage_code_refresh {
	my ($brand) = @_;
	_ensure_schema();
	_seed_sources();
	my $want = _text($brand);
	return { 'ok' => 0, 'error' => 'name a brand to look up' } unless length $want;

	my $lirc_root = _github_json('https://api.github.com/repos/probonopd/lirc-remotes/contents?ref=xml');
	my $irdb_root = _github_json('https://api.github.com/repos/probonopd/irdb/contents/codes');
	unless (scalar @{$lirc_root} || scalar @{$irdb_root}) {
		return { 'ok' => 0, 'error' => 'the online brand index did not answer', 'brand' => $want };
	}

	my $added = 0;
	my ($lirc_dir) = grep {
		ref $_ eq 'HASH'
			&& ($_->{'type'} // '') eq 'dir'
			&& lc($_->{'name'} // '') eq lc $want
	} @{$lirc_root};
	if ($lirc_dir) {
		for my $file ( @{ _github_json($lirc_dir->{'url'}) } ) {
			next unless ref $file eq 'HASH' && ($file->{'type'} // '') eq 'file';
			my ($model) = ($file->{'name'} // '') =~ /^(.+)\.xml$/i;
			next unless defined $model && length $model;
			$added += _upsert_source({
				'source' => 'LIRC', 'brand' => $want, 'kind' => 'remote',
				'model' => $model, 'url' => $file->{'download_url'}, 'note' => 'LIRC XML',
			});
		}
	}

	my ($irdb_dir) = grep {
		ref $_ eq 'HASH'
			&& ($_->{'type'} // '') eq 'dir'
			&& lc($_->{'name'} // '') eq lc $want
	} @{$irdb_root};
	if ($irdb_dir) {
		for my $kind_dir ( @{ _github_json($irdb_dir->{'url'}) } ) {
			next unless ref $kind_dir eq 'HASH' && ($kind_dir->{'type'} // '') eq 'dir';
			my $kind = _text($kind_dir->{'name'});
			next unless length $kind;
			for my $file ( @{ _github_json($kind_dir->{'url'}) } ) {
				next unless ref $file eq 'HASH' && ($file->{'type'} // '') eq 'file';
				my ($model) = ($file->{'name'} // '') =~ /^(.+)\.csv$/i;
				next unless defined $model && length $model;
				$added += _upsert_source({
					'source' => 'IRDB', 'brand' => $want, 'kind' => $kind,
					'model' => $model, 'url' => $file->{'download_url'}, 'note' => 'IRDB CSV',
				});
			}
		}
	}

	return {
		'ok' => 1, 'brand' => $want, 'added' => $added,
		'sources' => stage_code_search($want),
	};
}

sub _upsert_source {
	my ($data) = @_;
	my $url = _text($data->{'url'});
	my $source = _text($data->{'source'});
	my $brand = _text($data->{'brand'});
	my $kind = _text($data->{'kind'});
	my $model = _text($data->{'model'});
	return 0 unless length $url && length $source && length $brand && length $model;
	my $row = eval {
		&subs::db_query(
			'select uuid from stage_code_source'
				. ' where url = ? or (source = ? and brand = ? and kind = ? and model = ?)'
				. ' limit 1',
			$url, $source, $brand, $kind, $model,
		)->hash;
	};
	if ($row && $row->{'uuid'}) {
		&subs::db_update('stage_code_source', {
			'source' => $source, 'brand' => $brand, 'kind' => $kind, 'model' => $model,
			'url' => $url, 'note' => _text($data->{'note'}),
			'updated' => _now(),
		}, { 'uuid' => $row->{'uuid'} });
		return 0;
	}
	my $added = &subs::db_insert('stage_code_source', {
		'uuid'    => 'src_' . &subs::random_string_creator(18),
		'id'      => '',
		'source'  => $source, 'brand' => $brand, 'kind' => $kind, 'model' => $model,
		'url'     => $url, 'note' => _text($data->{'note'}),
		'updated' => _now(),
	});
	return $added ? 1 : 0;
}

# A code file the public trees do not carry. The page pastes LIRC XML or IRDB
# CSV text, names the brand/kind/model, and the same parsers store it as an
# ordinary source. No URL is involved, so a pasted set works offline.
sub stage_code_paste {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $text = (defined $data->{'text'} && !ref $data->{'text'}) ? "$data->{'text'}" : '';
	return { 'ok' => 0, 'error' => 'paste the code file first' } unless length $text;
	return { 'ok' => 0, 'error' => 'that file is too large' } if length $text > 512 * 1024;

	my $source = uc _text($data->{'source'});
	$source = 'LIRC' if $text =~ /<lircremotes|<remote\b/i;
	$source = 'IRDB' if $text =~ /functionname\s*,\s*protocol/i;
	$source = 'LIRC' unless $source =~ /^(?:LIRC|IRDB)$/;
	my $brand = _text($data->{'brand'}) || 'Pasted';
	my $kind = _text($data->{'kind'}) || 'remote';
	my $model = _text($data->{'model'}) || ('Pasted ' . $source);

	my $buttons = stage_code_parse($source, $text);
	unless (scalar @{$buttons}) {
		return { 'ok' => 0, 'error' => 'no NEC, Samsung32, Sony SIRC, RC5 or RC6 codes were found in that file' };
	}
	my $row = {
		'uuid' => 'paste_' . &subs::random_string_creator(18),
		'id' => '', 'source' => $source, 'brand' => $brand, 'kind' => $kind,
		'model' => $model, 'url' => '', 'note' => 'pasted code file', 'updated' => _now(),
	};
	&subs::db_insert('stage_code_source', $row);
	_store_codes($row, $buttons);
	return {
		'ok' => 1, 'source' => $row->{'uuid'}, 'brand' => $brand,
		'kind' => $kind, 'model' => $model, 'pasted' => 1,
		'buttons' => _codes_for($row->{'uuid'}),
	};
}

# Which parsed buttons a request asks for. A request with no names takes the
# whole set (the page's Add all); a request with names takes exactly those.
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

# The blaster an import writes through. The three refusals are the same for
# `stage_code_import` and `stage_code_setup`, so they live here once. Returns
# ($endpoint, $problem); exactly one is defined.
sub _resolve_blaster {
	my ($endpoint_id) = @_;
	my $endpoint = JawnOS::Stage::Remote::stage_ir_endpoint($endpoint_id);
	unless (ref $endpoint eq 'HASH') {
		return (undef, { 'ok' => 0, 'error' => "unknown endpoint '$endpoint_id'", 'endpoint' => $endpoint_id });
	}
	unless (($endpoint->{'kind'} // '') eq 'blaster') {
		return (undef, {
			'ok' => 0, 'endpoint' => $endpoint->{'id'},
			'error' => 'that endpoint only receives IR; choose a blaster',
		});
	}
	unless ($endpoint->{'configured'}) {
		return (undef, {
			'ok' => 0, 'endpoint' => $endpoint->{'id'},
			'error' => 'configure that endpoint with an address or chip id first',
		});
	}
	return ($endpoint, undef);
}

# Build and store one NEC sequence per picked button. The saved/error lists are
# the import report; `stored` names the remote each button was written as, keyed
# by the button's own name, so a caller can build a capability -> remote map.
# `$name_for`, when given, decides the name written (setup namespaces it by
# brand); without it the button's own name is used, the raw import.
sub _save_buttons {
	my ($endpoint, $picked, $name_for) = @_;
	$name_for = sub { $_[0]->{'name'} } unless ref $name_for eq 'CODE';
	my $pin = $endpoint->{'pins'}->[0];
	my (@saved, @errors, %stored);
	for my $button ( @{$picked} ) {
		my $seq = _text($button->{'seq'});
		$seq = JawnOS::Stage::Remote::stage_ir_nec_seq(
			$button->{'address'}, $button->{'command'},
			$button->{'bits'} // 32, $button->{'repeats'} // 1,
		) unless length $seq;
		my $write_name = $name_for->($button);
		my $added = &subs::remote_store_add({
			'edt'     => $endpoint->{'edt'},
			'chip_id' => $endpoint->{'chip_id'},
			'pin'     => $pin,
			'seq'     => $seq,
			'name'    => $write_name,
		});
		$added = {} unless ref $added eq 'HASH';
		if ($added->{'ok'}) {
			my $name = _text($added->{'name'}) || $write_name;
			push @saved, $name;
			my $key = _text($button->{'name'});
			$stored{$key} = $name if length $key;
		}
		else {
			push @errors, _text($added->{'error'}) || 'not saved';
		}
	}
	return (\@saved, \@errors, \%stored);
}

# Save the chosen buttons on one endpoint as named remotes. The NEC sequence is
# the same frame the watch's firmware sends, so a library code, a typed code
# chart value and a learned capture all replay through the same send path. This
# is the raw import and keeps the source's own names (`Power`, `Volume Up`);
# `stage_code_setup` namespaces its names by brand so two remotes coexist.
sub stage_code_import {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $endpoint_id = _text($data->{'endpoint'});
	my ($endpoint, $problem) = _resolve_blaster($endpoint_id);
	return $problem if $problem;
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
			'source' => $source->{'uuid'} || $source->{'id'} || _text($data->{'source'}),
			'error' => 'that request names no codes from the source',
		};
	}

	my ($saved, $errors) = _save_buttons($endpoint, $picked);

	unless (scalar @{$saved}) {
		return {
			'ok' => 0, 'endpoint' => $endpoint->{'id'},
			'source' => $source->{'uuid'} || $source->{'id'},
			'error' => $errors->[0] || 'none of those codes could be saved',
		};
	}
	return {
		'ok'       => 1,
		'endpoint' => $endpoint->{'id'},
		'source'   => $source->{'uuid'} || $source->{'id'},
		'saved'    => $saved,
		'errors'   => $errors,
	};
}

# The Remote pill's skin for a source's kind. A source names an IRDB directory
# (`TV`, `AC`, `heatpump`) or a LIRC file (`remote`); the pill draws a TV, a
# stereo or a climate handset. An unknown or generic kind stays the default TV,
# so a source never disappears for want of a skin.
sub stage_code_skin {
	my ($kind) = @_;
	my $k = lc _text($kind);
	$k =~ s/[^a-z0-9]+/ /g;
	$k =~ s/\s+/ /g;
	$k =~ s/^\s+|\s+$//g;
	return 'heatpump'
		if $k =~ /(?:^| )(?:ac|air condition(?:er|ing)?|heat ?pump|dehumidifier|climate|fan)(?: |$)/;
	return 'stereo'
		if $k =~ /(?:^| )(?:stereo|audio|amp|amplifier|receiver)(?: |$)/;
	return 'tv'
		if $k =~ /(?:^| )(?:tv|television|projector|display)(?: |$)/;
	return 'tv';
}

# The probable set: the buttons the handset already draws, one per name. A
# source's extra keys (a service menu, a code the handset has no key for) stay
# out of a one-press setup; Add all still imports every code.
sub _probable_buttons {
	my ($buttons) = @_;
	my (@out, %seen);
	for my $button ( @{ ref $buttons eq 'ARRAY' ? $buttons : [] } ) {
		next unless ref $button eq 'HASH';
		next unless $button->{'canonical'};
		my $name = _text($button->{'name'});
		next unless length $name && $HANDSET{$name};
		next if $seen{$name}++;
		push @out, $button;
	}
	return \@out;
}

# A capability spelling: `Volume Up` and `volume_up` are one key.
sub _map_key {
	my ($name) = @_;
	my $key = lc _text($name);
	$key =~ s/\s+/_/g;
	return $key;
}

# One press sets up a whole remote: import the handset's probable buttons onto a
# blaster, then record the capability -> remote map on a Stage device (merging a
# named device's existing map). This is the backend behind "Set up this remote":
# a brand, a source or a type resolves without the person picking code by code,
# and a scene's `input => hdmi1` finds the imported HDMI 1 code. Stored names are
# namespaced by brand (`Sony Power`) because one watch serves every device.
sub stage_code_setup {
	my ($data) = @_;
	$data = {} unless ref $data eq 'HASH';
	my $endpoint_id = _text($data->{'endpoint'});
	my $source_key  = _text($data->{'source'});
	my $device_name = _text($data->{'device'});

	my ($endpoint, $problem) = _resolve_blaster($endpoint_id);
	return $problem if $problem;

	my $source = stage_code_source($source_key);
	unless ($source->{'ok'}) {
		return {
			'ok' => 0, 'endpoint' => $endpoint->{'id'}, 'source' => $source_key,
			'error' => $source->{'error'} || 'the code source could not be read',
		};
	}
	my $source_id = $source->{'uuid'} || $source->{'id'} || $source_key;

	my $probable = _probable_buttons($source->{'buttons'});
	unless (scalar @{$probable}) {
		return {
			'ok' => 0, 'endpoint' => $endpoint->{'id'}, 'source' => $source_id,
			'error' => 'that source has no buttons the handset knows; Add all imports every code',
		};
	}

	my @names;
	if (ref $data->{'names'} eq 'ARRAY') {
		@names = grep { length } map { _text($_) } @{ $data->{'names'} };
	}
	elsif (defined $data->{'names'} && !ref $data->{'names'}) {
		@names = grep { length } map { _text($_) } split /,/, "$data->{'names'}";
	}
	my $chosen = stage_code_pick($probable, \@names);
	unless (scalar @{$chosen}) {
		return {
			'ok' => 0, 'endpoint' => $endpoint->{'id'}, 'source' => $source_id,
			'error' => 'that request names no codes from the source',
		};
	}

	# One watch serves every device, and a stored remote is keyed by its name, so
	# a bare `Power` from a Sony would overwrite the Toshiba's. Namespace each
	# stored name by the source's brand, falling back to the model then `Remote`.
	my $namespace = _text($source->{'brand'});
	$namespace = _text($source->{'model'}) unless length $namespace;
	$namespace = 'Remote' unless length $namespace;
	my $stored_label = sub {
		my ($button) = @_;
		my $label = _text($button->{'label'}) || _text($button->{'name'});
		return '' unless length $label;
		return $label if $label =~ /^\s*\Q$namespace\E\b/i;
		return "$namespace $label";
	};

	my ($saved, $errors, $stored) = _save_buttons($endpoint, $chosen, $stored_label);
	unless (scalar @{$saved}) {
		return {
			'ok' => 0, 'endpoint' => $endpoint->{'id'}, 'source' => $source_id,
			'saved' => $saved, 'errors' => $errors,
			'error' => $errors->[0] || 'none of those codes could be saved',
		};
	}

	my %map;
	for my $button ( @{$chosen} ) {
		my $name = _text($button->{'name'});
		next unless length $name;
		my $remote = $stored->{$name};
		next unless defined $remote && length $remote;
		$map{ _map_key($name) } = $remote;
	}

	# A source's input selector is often a family of non-canonical keys (`HDMI 1`,
	# `HDMI 2`, `AV`). Give each a value-specific key, the spelling the driver
	# reads for a scene step like `input => hdmi1`.
	for my $button ( @{ ref $source->{'buttons'} eq 'ARRAY' ? $source->{'buttons'} : [] } ) {
		next unless ref $button eq 'HASH';
		my $label = _text($button->{'label'}) || _text($button->{'name'});
		next unless length $label;
		my ($family, $rest) = $label =~ /^\s*(HDMI|AV|Input|Source|TV)\s*(.+?)\s*$/i;
		next unless defined $family && defined $rest;
		(my $tail = lc $rest) =~ s/[^a-z0-9]+//g;
		next unless length $tail;
		my $button_name = _text($button->{'name'});
		my $value = (length $button_name && defined $stored->{$button_name} && length $stored->{$button_name})
			? $stored->{$button_name}
			: $stored_label->($button);
		next unless length $value;
		$map{ 'input_' . lc($family) . $tail } = $value;
	}

	my $brand = _text($source->{'brand'});
	my $skin  = stage_code_skin($source->{'kind'});
	my $save_error = '';
	if (length $device_name) {
		require JawnOS::Stage::Devices;
		my $existing = JawnOS::Stage::Devices::stage_device_get($device_name);
		my %remotes = (ref $existing eq 'HASH' && ref $existing->{'remotes'} eq 'HASH')
			? %{ $existing->{'remotes'} } : ();
		for my $key (keys %map) { $remotes{$key} = $map{$key} }
		my $saved_device = JawnOS::Stage::Devices::stage_device_save({
			'name'    => $device_name,
			'brand'   => $brand,
			'skin'    => $skin,
			'remotes' => \%remotes,
		});
		$saved_device = {} unless ref $saved_device eq 'HASH';
		$save_error = _text($saved_device->{'error'}) || 'the device could not be saved'
			unless $saved_device->{'ok'};
	}

	my @buttons = map {
		my $name = _text($_->{'name'});
		{
			'name'      => $name,
			'label'     => _text($_->{'label'}) || $name,
			'canonical' => $_->{'canonical'} ? 1 : 0,
			'stored'    => (length $name && defined $stored->{$name} && length $stored->{$name})
				? $stored->{$name}
				: $stored_label->($_),
		}
	} @{$chosen};

	my %answer = (
		'ok'       => $save_error ? 0 : 1,
		'endpoint' => $endpoint->{'id'},
		'source'   => $source_id,
		'device'   => $device_name,
		'brand'    => $brand,
		'skin'     => $skin,
		'added'    => scalar @{$saved},
		'buttons'  => \@buttons,
		'map'      => \%map,
		'saved'    => $saved,
		'errors'   => $errors,
	);
	$answer{'error'} = $save_error if $save_error;
	return \%answer;
}

1;
