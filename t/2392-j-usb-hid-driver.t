# tests-for: kernel/crates/j-input/src/lib.rs kernel/crates/j-input/src/usb_host.rs kernel/crates/j-input/src/usb_hid_driver.rs kernel/crates/j-input/Cargo.toml kernel/Cargo.toml kernel/Cargo.lock docs/j-kernel.md
# covers:    Slice 8 host-testable USB HID driver model (job 00001459):
#            the xHCI register/TRB/ring model and the OHCI register/ED/TD/HCCA
#            model (usb_host), and the HID class driver over a UsbTransport seam
#            (usb_hid_driver) — setup packets, device/configuration/HID/endpoint
#            descriptors, the bounded report-descriptor item parser, the
#            HidDevice enumeration and interrupt-IN poll into InputQueue, and
#            the MockUsb fixture; host tests and the docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");

# --- static contract ---------------------------------------------------------

my $manifest = read_file("$root/kernel/crates/j-input/Cargo.toml");
like($manifest, qr/^name = "j-input"$/m, 'the j-input crate exists');
unlike($manifest, qr/^\[dependencies\]/m, 'j-input stays dependency-free');

my $lib = read_file("$root/kernel/crates/j-input/src/lib.rs");
like($lib, qr/^#!\[cfg_attr\(not\(test\), no_std\)\]$/m, 'j-input is no_std outside tests');
like($lib, qr/^pub mod usb_host;$/m, 'j-input exports the USB host-controller model');
like($lib, qr/^pub mod usb_hid_driver;$/m, 'j-input exports the USB HID class driver');

my $host = read_file("$root/kernel/crates/j-input/src/usb_host.rs");
like($host, qr/pub const XHCI_CAP_CAPLENGTH: u64 = 0x00;/, 'the xHCI CAPLENGTH register is pinned');
like($host, qr/pub const XHCI_OP_USBCMD: u64 = 0x00;/, 'the xHCI USBCMD register is pinned');
like($host, qr/pub const XHCI_OP_USBSTS: u64 = 0x04;/, 'the xHCI USBSTS register is pinned');
like($host, qr/pub const XHCI_OP_CRCR: u64 = 0x18;/, 'the xHCI CRCR register is pinned');
like($host, qr/pub const XHCI_PORT_REGISTER_BASE: u64 = 0x400;/, 'the port register sets start at 0x400');
like($host, qr/pub const USBSTS_CNR: u32 = 1 << 11;/, 'USBSTS.CNR is pinned');
like($host, qr/pub const PORTSC_CCS: u32 = 1 << 0;/, 'PORTSC.CCS is pinned');
like($host, qr/pub const PORTSC_CSC: u32 = 1 << 17;/, 'PORTSC.CSC is pinned');
like($host, qr/pub struct XhciCapabilities \{/, 'the capability fields are modelled');
like($host, qr/pub fn parse_xhci_capabilities\(/, 'the capability registers are parsed');
like($host, qr/pub fn xhci_port_register_set\(/, 'port register arithmetic is bounded');
like($host, qr/pub fn xhci_command_ring\(/, 'the command ring pointer is checked');
like($host, qr/pub struct Trb \{/, 'the 16-byte TRB is modelled');
like($host, qr/pub const TRB_NORMAL: u8 = 0x01;/, 'the Normal TRB type is pinned');
like($host, qr/pub const TRB_SETUP_STAGE: u8 = 0x02;/, 'the Setup Stage TRB type is pinned');
like($host, qr/pub const TRB_ADDRESS_DEVICE_CMD: u8 = 0x0B;/, 'the Address Device command is pinned');
like($host, qr/pub const TRB_CONFIGURE_ENDPOINT_CMD: u8 = 0x0C;/, 'the Configure Endpoint command is pinned');
like($host, qr/pub const TRB_TRANSFER_EVENT: u8 = 0x21;/, 'the Transfer Event type is pinned');
like($host, qr/pub const TRB_COMMAND_COMPLETION_EVENT: u8 = 0x22;/, 'the Command Completion Event type is pinned');
like($host, qr/pub const TRB_PORT_STATUS_CHANGE_EVENT: u8 = 0x23;/, 'the Port Status Change Event type is pinned');
like($host, qr/pub const CC_STALL_ERROR: u8 = 6;/, 'the Stall completion code is pinned');
like($host, qr/pub const CC_SHORT_PACKET: u8 = 13;/, 'the Short Packet completion code is pinned');
like($host, qr/pub fn normal\(/, 'a Normal TRB is built');
like($host, qr/pub fn setup_stage\(/, 'a Setup Stage TRB is built');
like($host, qr/pub fn transfer_event\(/, 'an event TRB is built');
like($host, qr/pub struct TrbRing \{/, 'the cycle-bit ring is modelled');
like($host, qr/pub fn push\(&mut self, mut trb: Trb\)/, 'ring pushes stamp the producer cycle');
like($host, qr/pub fn pop\(&mut self\)/, 'ring pops check the consumer cycle');
like($host, qr/pub const OHCI_HC_CONTROL: u32 = 0x04;/, 'the OHCI HcControl register is pinned');
like($host, qr/pub const OHCI_HC_HCCA: u32 = 0x18;/, 'the OHCI HcHCCA register is pinned');
like($host, qr/pub const OHCI_HC_DONE_HEAD: u32 = 0x30;/, 'the OHCI HcDoneHead register is pinned');
like($host, qr/pub const OHCI_HC_RH_PORT_STATUS_BASE: u32 = 0x54;/, 'the OHCI root-hub port statuses start at 0x54');
like($host, qr/pub const OHCI_HCFS_OPERATIONAL: u32 = 0x02 << 6;/, 'the OHCI operational state is pinned');
like($host, qr/pub const OHCI_HCCA_SIZE: usize = 0x100;/, 'the HCCA is 256 bytes');
like($host, qr/pub const OHCI_CC_STALL: u8 = 0x4;/, 'the OHCI Stall completion code is pinned');
like($host, qr/pub struct OhciEd \{/, 'the OHCI endpoint descriptor is modelled');
like($host, qr/pub struct OhciTd \{/, 'the OHCI transfer descriptor is modelled');
like($host, qr/pub fn ohci_operational\(/, 'the OHCI state check exists');
like($host, qr/pub fn ohci_hcca_done_head\(/, 'the HCCA done head is read');

my $driver = read_file("$root/kernel/crates/j-input/src/usb_hid_driver.rs");
like($driver, qr/pub enum UsbError \{/, 'the bounded USB error exists');
like($driver, qr/pub fn code\(self\) -> &'static str/, 'every error carries a stable code');
like($driver, qr/pub struct SetupPacket \{/, 'the 8-byte setup packet is modelled');
like($driver, qr/pub fn get_descriptor\(/, 'GET_DESCRIPTOR is built');
like($driver, qr/pub fn set_address\(/, 'SET_ADDRESS is built');
like($driver, qr/pub fn set_configuration\(/, 'SET_CONFIGURATION is built');
like($driver, qr/pub fn hid_set_protocol\(/, 'HID SET_PROTOCOL is built');
like($driver, qr/pub fn hid_set_idle\(/, 'HID SET_IDLE is built');
like($driver, qr/pub struct DeviceDescriptor \{/, 'the 18-byte device descriptor is modelled');
like($driver, qr/pub struct ConfigurationInfo \{/, 'the configuration walk result is modelled');
like($driver, qr/pub struct HidInfo \{/, 'the HID class descriptor is modelled');
like($driver, qr/pub fn parse_configuration\(/, 'the configuration descriptors are walked');
like($driver, qr/pub struct HidLayout \{/, 'the report layout is modelled');
like($driver, qr/pub fn parse_report_descriptor\(/, 'the report-descriptor items are parsed');
like($driver, qr/pub const HID_MAX_ITEMS: usize = 64;/, 'the report-descriptor walk is bounded');
like($driver, qr/pub trait UsbTransport \{/, 'the transport seam exists');
like($driver, qr/pub struct HidDevice</, 'the HID class driver exists');
like($driver, qr/pub fn enumerate\(mut transport: T\)/, 'enumeration reads the descriptors');
like($driver, qr/pub fn poll\(&mut self, queue: &mut InputQueue, cap: InputCap\)/, 'poll injects decoded reports into the input queue');
like($driver, qr/pub struct MockUsb \{/, 'the mock USB device exists');
like($driver, qr/pub fn keyboard\(\) -> MockUsb/, 'a mock keyboard fixture exists');
like($driver, qr/pub fn mouse\(\) -> MockUsb/, 'a mock mouse fixture exists');
like($driver, qr/fn queue_with_owner/, 'the tests use the capability-gated input queue');
like($driver, qr/HID_KEYBOARD_REPORT_LEN/, 'reports decode through the usb_hid boot decoder');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/kernel\/crates\/j-input\/src\/usb_host\.rs/, 'the docs name the USB host-controller model');
like($doc, qr/kernel\/crates\/j-input\/src\/usb_hid_driver\.rs/, 'the docs name the USB HID class driver');
like($doc, qr/t\/2392-j-usb-hid-driver\.t/, 'and the USB HID driver test is named');
like($doc, qr/ks5 VM 104/, 'the kernel VM runs stay on ks5 VM 104');

# --- host tests -------------------------------------------------------------

sub find_exe {
	my ($name, @extra) = @_;
	my @dirs = split /:/, ($ENV{'PATH'} || '');
	push @dirs, @extra;
	for my $dir (@dirs) {
		next unless length $dir;
		return "$dir/$name" if -x "$dir/$name";
	}
	return '';
}

my $cargo = $ENV{'CARGO'} || find_exe('cargo', "$ENV{'HOME'}/.cargo/bin");

SKIP: {
	skip 'no cargo toolchain on this machine', 6 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$root/kernel/Cargo.toml' -p j-input 2>&1`;
	is($? >> 8, 0, 'host tests pass for j-input') or diag($out);
	like($out, qr/test result: ok\. 33 passed; 0 failed/, 'the j-input host tests ran');
	like($out, qr/usb_hid_driver::tests::enumeration_reads_descriptors_and_selects_boot_protocol \.\.\. ok/, 'the enumeration test ran');
	like($out, qr/usb_hid_driver::tests::keyboard_reports_decode_into_the_input_queue \.\.\. ok/, 'the keyboard poll test ran');
	like($out, qr/usb_host::tests::trb_ring_wraps_and_flips_the_cycle_bit \.\.\. ok/, 'the TRB ring test ran');
	like($out, qr/usb_host::tests::ohci_transfer_descriptor_completes_and_reports_remaining \.\.\. ok/, 'the OHCI TD test ran');
}

done_testing();
