# tests-for: lib/JawnOS/Stage/Remote.pm lib/JawnOS/Stage/Codes.pm perl/help/topics_apps.pl docs/stage-samsung32.md
# covers:    Samsung32 IR frames: the frame builder's 4500/4500 leader, 32
#            LSB-first bits of device, second address, command and command
#            complement, the 560/1690 bit timing and trailing mark, the default
#            second address byte, a 16-bit address pair, a subaddress override
#            and repeats. The save route builds the same frame from a
#            Samsung32/samsung protocol, address, optional subaddress and
#            command, refuses a bad field, and still refuses an unknown
#            protocol. The IRDB CSV and LIRC XML parsers read Samsung32 rows and
#            their device/subdevice/function into that frame while NEC rows keep
#            their old shape.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

use JawnOSTest;
use JawnOS::Stage::Remote ();
use JawnOS::Stage::Codes ();

subs::preload($_) for qw(
	setting_grabber setting_setter rightNow format_name unformat_name
	remote_store_read remote_store_add remote_store_delete
);

my $SAMSUNG = JawnOS::Stage::Remote::stage_ir_samsung32_seq(7, 2, 7, 1);

# ------------------------------------------------------------ the frame
{
	my @legs = split /,/, $SAMSUNG;
	is(scalar @legs, 67, 'Samsung32 has a leader, 32 bits and a trailing mark');
	is($legs[0], 4500, 'the leader mark is 4500us');
	is($legs[1], 4500, 'the leader space is 4500us');
	is($legs[2], 560, 'the first bit mark is 560us');
	is($legs[3], 1690, 'device 7 bit 0 is a 1, so its space is 1690us');
	is($legs[-1], 560, 'the frame ends with a 560us mark');

	my $zero = JawnOS::Stage::Remote::stage_ir_samsung32_seq(0, 0, 0, 1);
	is($zero, '4500,4500,' . ('560,560,' x 24) . ('560,1690,' x 8) . '560',
		'a zero device, second address and command are zero bits and the complement is all ones');

	my $one = JawnOS::Stage::Remote::stage_ir_samsung32_seq(0, 1, 0, 1);
	my @one = split /,/, $one;
	# Bit 0 is the command byte's low bit (the first bit of the 3rd byte).
	my $command_bit = 2 + (16 * 2);
	is($one[$command_bit], 560, 'the command bit mark is 560us');
	is($one[$command_bit + 1], 1690, 'command bit 0 of 1 is a 1690us space');
	# The command complement comes next: ~1 = 0xFE, whose low bit is 0.
	my $complement_bit = 2 + (24 * 2);
	is($one[$complement_bit + 1], 560, 'the command complement starts with a 0 bit');

	my $default = JawnOS::Stage::Remote::stage_ir_samsung32_seq(7, 2);
	is($default, $SAMSUNG, 'an absent subaddress repeats the 8-bit device');
	my $paired = JawnOS::Stage::Remote::stage_ir_samsung32_seq(0x0707, 2);
	is($paired, $SAMSUNG, 'a 16-bit address pair carries the second address byte');
	my $different = JawnOS::Stage::Remote::stage_ir_samsung32_seq(0x0107, 2);
	my $override = JawnOS::Stage::Remote::stage_ir_samsung32_seq(7, 2, 1, 1);
	is($different, $override, 'the high byte of a 16-bit address can be overridden');

	my @repeat = split /,/, JawnOS::Stage::Remote::stage_ir_samsung32_seq(7, 2, 7, 2);
	is(scalar @repeat, 135, 'one repeat is a gap and a second full frame');
	is($repeat[67], 45000, 'the repeat gap is 45000us');
	is($repeat[68], 4500, 'and the repeat frame starts with the leader mark');
}

# ------------------------------------------------------------ RC5/RC6 frames
{
	my $rc5 = JawnOS::Stage::Remote::stage_ir_rc5_seq(0, 1, 0, 1);
	my @legs = split /,/, $rc5;
	is($legs[0], 889, 'RC5 starts with an 889us mark');
	is($legs[1], 889, 'and its 889us space (start bit 1)');
	is($legs[2], 889, 'the second start bit continues with a mark');
	is($legs[3], 1778, 'the start space merges with the next zero half-bit (toggle 0)');
	my $total = 0;
	$total += $_ for @legs;
	is($total, 14 * 1778, 'RC5 frame duration is 14 bits of 1778us');
	my $toggled = JawnOS::Stage::Remote::stage_ir_rc5_seq(0, 1, 1, 1);
	isnt($toggled, $rc5, 'the RC5 toggle bit changes the frame');
	my @repeat = split /,/, JawnOS::Stage::Remote::stage_ir_rc5_seq(0, 1, 0, 2);
	is($repeat[scalar @legs], 89000, 'an RC5 repeat gap is 89000us');
	is(scalar @repeat, scalar(@legs) * 2 + 1, 'one repeat is a gap and a second frame');

	my $rc6 = JawnOS::Stage::Remote::stage_ir_rc6_seq(4, 16, 0, 1);
	my @r6 = split /,/, $rc6;
	is($r6[0], 2666, 'RC6 leader mark is 2666us');
	is($r6[1], 888, 'RC6 leader space is 888us');
	my $total6 = 0;
	$total6 += $_ for @r6;
	is($total6, 2666 + 888 + 22 * 888, 'RC6 mode 0 frame duration is the leader plus 22 half-bit units');
	my $toggled6 = JawnOS::Stage::Remote::stage_ir_rc6_seq(4, 16, 1, 1);
	isnt($toggled6, $rc6, 'the RC6 toggle bit changes the frame');
	my @repeat6 = split /,/, JawnOS::Stage::Remote::stage_ir_rc6_seq(4, 16, 0, 2);
	is($repeat6[scalar @r6], 89000, 'an RC6 repeat gap is 89000us');
}

# ------------------------------------------------------- the save route
my @added;
local *JawnOS::Stage::Remote::stage_ir_endpoint = sub {
	my ($id) = @_;
	return undef unless defined $id && $id eq 'watch:w1';
	return {
		'id' => 'watch:w1', 'label' => 'T-Watch', 'kind' => 'blaster',
		'edt' => 'watch', 'chip_id' => 'w1', 'address' => 'watch.test', 'port' => 3000,
		'pins' => [2], 'configured' => 1, 'source' => 'watch',
	};
};
local *subs::remote_store_read = sub { return {} };
local *subs::remote_store_add = sub {
	my ($args) = @_;
	push @added, { %{ $args } };
	return { ok => 1, name => $args->{'name'}, remotes => {} };
};

{
	my $saved = JawnOS::Stage::Remote::stage_ir_save({
		endpoint => 'watch:w1', name => 'Samsung Power',
		protocol => 'Samsung32', address => 7, subaddress => 7, command => 2,
	});
	ok($saved->{'ok'}, 'a Samsung32 save is accepted');
	is(scalar @added, 1, 'and stored once');
	my $seq = $added[0]{'seq'};
	is($seq, $SAMSUNG, 'the stored sequence is the Samsung32 frame');
	is($added[0]{'pin'}, 2, 'the watch emitter pin still wins');
}

{
	my $short = JawnOS::Stage::Remote::stage_ir_save({
		endpoint => 'watch:w1', name => 'samsung short',
		protocol => 'samsung', address => 7, command => 2,
	});
	ok($short->{'ok'}, 'the short protocol word is accepted');
	is($added[-1]{'seq'}, $SAMSUNG, 'and repeats the device as the second address');
}

{
	my $rc5 = JawnOS::Stage::Remote::stage_ir_save({
		endpoint => 'watch:w1', name => 'RC5 Power',
		protocol => 'RC5', address => 0, command => 12, toggle => 1,
	});
	ok($rc5->{'ok'}, 'an RC5 save is accepted');
	is($added[-1]{'seq'}, JawnOS::Stage::Remote::stage_ir_rc5_seq(0, 12, 1, 1),
		'the stored sequence is the RC5 frame');
}
{
	my $rc6 = JawnOS::Stage::Remote::stage_ir_save({
		endpoint => 'watch:w1', name => 'RC6 Mute',
		protocol => 'RC6', address => 4, command => 16, toggle => 0,
	});
	ok($rc6->{'ok'}, 'an RC6 save is accepted');
	is($added[-1]{'seq'}, JawnOS::Stage::Remote::stage_ir_rc6_seq(4, 16, 0, 1),
		'the stored sequence is the RC6 frame');
}

my $before_rc = scalar @added;
my @bad_rc = (
	[ { protocol => 'RC5', address => 32, command => 1 }, qr/RC5 address must be 0\.\.31/, 'RC5 address above 31' ],
	[ { protocol => 'RC5', address => 1, command => 64 }, qr/RC5 command must be 0\.\.63/, 'RC5 command above 63' ],
	[ { protocol => 'RC5', address => 1, command => 1, toggle => 2 }, qr/RC5 toggle must be 0 or 1/, 'RC5 toggle above 1' ],
	[ { protocol => 'RC5', address => 1, command => 1, bits => 13 }, qr/RC5 is 14 bits/, 'RC5 bits other than 14' ],
	[ { protocol => 'RC6', address => 256, command => 1 }, qr/RC6 address must be 0\.\.255/, 'RC6 address above 255' ],
	[ { protocol => 'RC6', address => 1, command => 256 }, qr/RC6 command must be 0\.\.255/, 'RC6 command above 255' ],
	[ { protocol => 'RC6', address => 1, command => 1, toggle => 2 }, qr/RC6 toggle must be 0 or 1/, 'RC6 toggle above 1' ],
	[ { protocol => 'RC6', address => 1, command => 1, bits => 20 }, qr/RC6 is 21 bits/, 'RC6 bits other than 21' ],
);
for my $case ( @bad_rc ) {
	my ($fields, $pattern, $label) = @{ $case };
	my $saved = JawnOS::Stage::Remote::stage_ir_save({
		endpoint => 'watch:w1', name => 'bad rc',
		%{ $fields },
	});
	ok(!$saved->{'ok'}, "$label is refused");
	like($saved->{'error'}, $pattern, "$label names the field");
}
is(scalar @added, $before_rc, 'no refused RC5/RC6 code reached the store');

{
	my $repeat = JawnOS::Stage::Remote::stage_ir_save({
		endpoint => 'watch:w1', name => 'samsung repeat',
		protocol => 'Samsung32', address => 7, command => 2, repeats => 2,
	});
	ok($repeat->{'ok'}, 'a repeated Samsung32 save is accepted');
	is(scalar(split /,/, $added[-1]{'seq'}), 135, 'with the second full frame after a gap');
}

my $before = scalar @added;
my @bad = (
	[ { address => '', command => 1 }, qr/needs an address/, 'a missing address' ],
	[ { address => 1, command => '' }, qr/needs a command/, 'a missing command' ],
	[ { address => 'x', command => 1 }, qr/address must be a whole number/, 'a non-numeric address' ],
	[ { address => 1, command => 'y' }, qr/command must be a whole number/, 'a non-numeric command' ],
	[ { address => 1, command => 256 }, qr/command must be 0..255/, 'a command above 255' ],
	[ { address => 1, command => 1, subaddress => 256 }, qr/subaddress must be 0..255/, 'a subaddress above 255' ],
	[ { address => 1, command => 1, bits => 16 }, qr/Samsung32 is 32 bits/, 'bits other than 32' ],
	[ { address => 1, command => 1, repeats => 0 }, qr/repeats must be 1..10/, 'repeats below one' ],
	[ { address => 1, command => 1, repeats => 11 }, qr/repeats must be 1..10/, 'repeats above ten' ],
);
for my $case ( @bad ) {
	my ($fields, $pattern, $label) = @{ $case };
	my $saved = JawnOS::Stage::Remote::stage_ir_save({
		endpoint => 'watch:w1', name => 'bad',
		protocol => 'Samsung32', %{ $fields },
	});
	ok(!$saved->{'ok'}, "$label is refused");
	like($saved->{'error'}, $pattern, "$label names the field");
}
is(scalar @added, $before, 'no refused Samsung32 code reached the store');

{
	my $unknown = JawnOS::Stage::Remote::stage_ir_save({
		endpoint => 'watch:w1', name => 'bad proto',
		protocol => 'rc9', address => 1, command => 1,
	});
	ok(!$unknown->{'ok'}, 'an unknown protocol is still refused');
	like($unknown->{'error'}, qr/unknown IR protocol 'rc9'/, 'naming the protocol');
}

# ------------------------------------------------------------- the parser
{
	my $csv = <<'CSV';
functionname,protocol,device,subdevice,function
POWER,Samsung32,7,7,2
VOLUME UP,Samsung32,7,7,7
SOURCE,Samsung32,7,-1,1
POWER,NEC1,64,-1,18
CSV
	my $parsed = JawnOS::Stage::Codes::stage_code_parse('IRDB', $csv);
	is(scalar @{ $parsed }, 4, 'the IRDB CSV parses all four rows');
	my ($power) = grep { ($_->{'raw_name'} // '') eq 'POWER' && ($_->{'protocol'} // '') eq 'Samsung32' } @{ $parsed };
	ok($power, 'the Samsung32 power row is parsed');
	is($power->{'name'}, 'Power', 'with the handset name');
	is($power->{'protocol'}, 'Samsung32', 'and its protocol');
	is($power->{'address'}, 7, 'the device byte is the address');
	is($power->{'subaddress'}, 7, 'the subdevice is the second address');
	is($power->{'command'}, 2, 'the function is the command');
	is($power->{'bits'}, 32, 'Samsung32 is 32 bits');
	is($power->{'seq'}, $SAMSUNG, 'and the frame is built from the device, subdevice and function');

	my ($source) = grep { ($_->{'raw_name'} // '') eq 'SOURCE' } @{ $parsed };
	is($source->{'subaddress'}, 7, 'a -1 subdevice repeats the device as the second address');
	is($source->{'seq'}, JawnOS::Stage::Remote::stage_ir_samsung32_seq(7, 1, 7, 1),
		'and builds the matching frame');

	my ($nec) = grep { ($_->{'raw_name'} // '') eq 'POWER' && ($_->{'protocol'} // '') eq 'NEC' } @{ $parsed };
	ok($nec, 'the NEC row keeps its old shape');
	is($nec->{'address'}, 64, 'with its NEC address');
	is($nec->{'seq'}, '', 'and no prebuilt frame');
}

{
	my $xml = <<'XML';
<lircd>
  <code name="KEY_POWER">
    <decoding protocol="Samsung32" device="7" subdevice="7" obc="2"/>
  </code>
  <code name="KEY_VOLUMEUP">
    <decoding protocol="Samsung32" device="7" obc="7"/>
  </code>
</lircd>
XML
	my $parsed = JawnOS::Stage::Codes::stage_code_parse('LIRC', $xml);
	is(scalar @{ $parsed }, 2, 'the LIRC XML parses both Samsung32 rows');
	my ($power) = grep { ($_->{'raw_name'} // '') eq 'KEY_POWER' } @{ $parsed };
	ok($power, 'the Samsung32 power row is parsed');
	is($power->{'name'}, 'Power', 'with the handset name');
	is($power->{'protocol'}, 'Samsung32', 'and its protocol');
	is($power->{'address'}, 7, 'the device byte is the address');
	is($power->{'subaddress'}, 7, 'the subdevice is the second address');
	is($power->{'command'}, 2, 'the command is obc');
	is($power->{'seq'}, $SAMSUNG, 'and the frame is built');
	my ($vol) = grep { ($_->{'raw_name'} // '') eq 'KEY_VOLUMEUP' } @{ $parsed };
	is($vol->{'subaddress'}, 7, 'an absent subdevice repeats the device');
	is($vol->{'seq'}, JawnOS::Stage::Remote::stage_ir_samsung32_seq(7, 7, 7, 1),
		'and builds its frame');
}

done_testing();
