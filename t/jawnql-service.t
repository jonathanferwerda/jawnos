# tests-for: engine/crates/jawnql-service/ engine/crates/jawnql-service/src/lib.rs engine/crates/jawnql-service/src/peer.rs engine/crates/jawnql-ffi/src/lib.rs engine/crates/jawnql-ffi/Cargo.toml engine/crates/jawnql-service/src/jawncode.rs engine/crates/jawnql-service/src/jawncode_ir.rs engine/crates/jawnql-service/src/jawncode_wire.rs engine/crates/jawnql-service/src/retrieval.rs engine/crates/jawnql-service/src/retrieval_wire.rs
# covers:    jawnql slice 6 part 1 (job 768, child of 706): length-prefixed
#            binary framing with incremental decoding, per-process session
#            tokens stored as hashes only, the ServiceHandler embedded-mode
#            seam, error frames for auth/handler refusals, and the status
#            metrics surface; part 2 (job 706): the jawnqld Unix-socket
#            transport and client, the durable embedded handler, the
#            adaptive page-cache policy, key holder / database lock /
#            doctor-verify / backup-restore ops, plus the crate's tests.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-service";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $lib = slurp("$crate/src/lib.rs");
my $cargo_toml = slurp("$crate/Cargo.toml");
my $embedded = slurp("$crate/src/embedded.rs");
my $foreground = slurp("$crate/src/foreground.rs");
my $ops = slurp("$crate/src/ops.rs");
my $policy = slurp("$crate/src/policy.rs");
my $peer = slurp("$crate/src/peer.rs");
my $queue = slurp("$crate/src/queue.rs");
my $shun = slurp("$crate/src/shun.rs");
my $ffi_lib = slurp("$root/engine/crates/jawnql-ffi/src/lib.rs");
my $ffi_manifest = slurp("$root/engine/crates/jawnql-ffi/Cargo.toml");
like($ffi_manifest, qr/jawnql-service\s*=\s*\{\s*path\s*=\s*"\.\.\/jawnql-service"/, 'the FFI boundary depends on the service crate');
like($ffi_lib, qr/pub extern "C" fn jawnql_ffi_service_status/, 'the FFI boundary exposes the daemon status');
like($ffi_lib, qr/pub extern "C" fn jawnql_ffi_service_backup/, 'the FFI boundary exposes the daemon backup');
like($ffi_lib, qr/pub extern "C" fn jawnql_ffi_service_restore/, 'the FFI boundary exposes the daemon restore');
like($ffi_lib, qr/pub extern "C" fn jawnql_ffi_doctor/, 'the FFI boundary exposes the offline doctor check');
like($ffi_lib, qr/decode_backup_report\(&report\)/, 'the FFI backup decodes the daemon report');
like($ffi_lib, qr/decode_restore_report\(&report\)/, 'the FFI restore decodes the daemon report');
my $transport = slurp("$crate/src/transport.rs");
my $ops_cli = slurp("$crate/tests/ops_cli.rs");
my $wire = slurp("$crate/src/jawncode_wire.rs");
my $jawncode = slurp("$crate/src/jawncode.rs");
my $jawncode_ir = slurp("$crate/src/jawncode_ir.rs");
my $main = slurp("$crate/src/main.rs");
my $daemon_test = "$crate/tests/daemon_cli.rs";
ok(-f $daemon_test, 'the daemon integration test exists');
my $service_doc = "$root/docs/jawnql-service.md";
ok(-f $service_doc, 'the jawnqld service contract doc exists');
my $service_doc_text = slurp($service_doc);
like($service_doc_text, qr/Windows.*named pipe|named pipe.*Windows/is, 'the contract documents the Windows named pipe');
like($service_doc_text, qr/Phone foreground-service state file/, 'the contract documents the phone foreground state file');
like($service_doc_text, qr/Queue.*11|Queue.*opcode/is, 'the contract documents the Queue opcode');
like($service_doc_text, qr/IrQuery/, 'the contract documents the IrQuery envelope');
like($service_doc_text, qr/`Peer`.*13|Peer.*opcode/is, 'the contract documents the Peer opcode');
like($service_doc_text, qr/SVC_SHUNNED/, 'the contract documents shun refusal');
like($service_doc_text, qr/--shun-file/, 'the contract documents the shun snapshot file');
like($service_doc_text, qr/--node/, 'the contract documents the peer node flag');
like($service_doc_text, qr/--auth-token-file/, 'the contract documents the local auth token file');
like($service_doc_text, qr/Local client authentication/, 'the contract documents local client authentication');
like($service_doc_text, qr/--sync-key-file/, 'the contract documents the peer sync key flag');
like($service_doc_text, qr/PeerSyncHandler/, 'the contract documents the PeerSyncHandler wiring');
like($service_doc_text, qr/state file.*atomic|atomic.*rename/is, 'the contract pins the atomic state-file write');
like($cargo_toml, qr/^name = "jawnql-service"$/m, 'the crate manifest names jawnql-service');
like($lib, qr/pub enum Opcode/, 'wire opcodes are defined');
like($lib, qr/pub struct Frame \{/, 'frame type is public');
like($lib, qr/MAX_PAYLOAD/, 'payload cap is defined');
like($lib, qr/SVC_FRAME_TOO_LARGE/, 'oversize stable code is carried');
like($lib, qr/SVC_UNAUTHORIZED/, 'unauthorized stable code is carried');
like($lib, qr/SVC_UNKNOWN_OPCODE/, 'unknown-opcode stable code is carried');
like($lib, qr/pub struct FrameDecoder/, 'incremental decoder is public');
like($lib, qr/pub struct SessionRegistry/, 'session registry is public');
like($lib, qr/token_hash/, 'tokens are stored as hashes');
like($lib, qr/with_os_entropy/, 'the session registry can draw OS-random tokens');
like($lib, qr/fill_random/, 'session tokens come from the OS CSPRNG');
like($lib, qr/pub trait ServiceHandler/, 'embedded-mode handler seam is public');
like($lib, qr/pub struct StatusMetrics/, 'status metrics surface is public');
like($lib, qr/pub fn handle\(/, 'request handling is public');
like($lib, qr/never leaves the key holder|never the database DEK/, 'key isolation is documented');
like($lib, qr/LOCAL_AUTH_TOKEN_LEN/, 'the local auth token length is defined');
like($lib, qr/with_local_auth_token/, 'the core can require a local auth token');
like($lib, qr/encode_hello_with_local_auth/, 'the authenticated hello body codec is public');
like($lib, qr/hello_requires_the_local_auth_token_when_configured/, 'a test pins the local auth hello gate');

like($lib, qr/pub mod transport/, 'transport module is wired');
like($lib, qr/pub mod embedded/, 'embedded handler module is wired');
like($lib, qr/pub mod ops/, 'ops module is wired');
like($lib, qr/pub mod policy/, 'policy module is wired');
like($lib, qr/pub mod foreground/, 'foreground-service module is wired');
like($lib, qr/pub mod queue/, 'queue module is wired');
like($lib, qr/pub mod shun/, 'shun module is wired');
like($lib, qr/SVC_SHUNNED/, 'shunned peer error code is carried');
like($lib, qr/pub fn with_shun_file/, 'the core accepts a shun snapshot file');
like($shun, qr/pub struct ShunIdentities/, 'shun identities are public');
like($shun, qr/pub fn extract_peer_identities/, 'peer envelope identities are extracted');
like($shun, qr/fn is_shunned/, 'identity matching is exposed');
like($lib, qr/Queue = 11/, 'Queue opcode is defined');
like($lib, qr/IrQuery = 12/, 'IrQuery opcode is defined');
like($lib, qr/Peer = 13/, 'Peer opcode is defined');
like($lib, qr/fn peer_envelope\(&mut self/, 'handler seam has a peer envelope default');
like($lib, qr/fn queue\(&mut self, payload: &\[u8\]\)/, 'handler seam has a queue default');
like($lib, qr/fn ir_query\(&mut self, payload: &\[u8\]\)/, 'handler seam has an IR query default');
like($lib, qr/Jawncode = 15/, 'Jawncode opcode is defined');
like($lib, qr/fn jawncode\(&mut self, payload: &\[u8\]\)/, 'handler seam has a jawncode default');
like($lib, qr/pub mod jawncode_wire/, 'the jawncode wire module is wired');
like($service_doc_text, qr/`Jawncode`/, 'the contract documents the Jawncode opcode');
like($wire, qr/pub fn encode_jawncode_lookup/, 'the jawncode lookup body codec is public');
like($wire, qr/pub fn decode_jawncode_lookup/, 'the jawncode lookup body decoder is public');
like($wire, qr/pub fn encode_jawncode_reply/, 'the jawncode reply codec is public');
like($wire, qr/pub fn decode_jawncode_reply/, 'the jawncode reply decoder is public');
like($wire, qr/fn malformed_lookup_bodies_are_refused/, 'a crate test pins malformed lookup refusal');
like($transport, qr/pub fn jawncode_lookup/, 'the transport client exposes the one-call lookup');
like($peer, qr/fn jawncode\(&mut self, payload: &\[u8\]\)/, 'PeerHandler forwards the jawncode body');
like($embedded, qr/fn jawncode_opcode_serves_the_one_call_lookup_through_the_core/, 'a test drives Jawncode=15 through ServiceCore');
like($embedded, qr/fn jawncode_commit_puts_and_deletes_drive_the_memory_handler_index/, 'a test pins the memory handler change-feed Put/Delete');
like($embedded, qr/fn durable_jawncode_index_persists_change_feed_rows_and_serves_lookup_after_reopen/, 'a test pins the durable jawncode registry across reopen');
like($ops, qr/fn dispatch_jawncode/, 'the jawncode ops subcommand is exposed');
like($ops, qr/"jawncode" => Some\(dispatch_jawncode/, 'run_ops_command dispatches jawncode');
like($ops, qr/jawnqld jawncode --socket PATH --query TEXT/, 'the ops usage documents the jawncode lookup');
like($service_doc_text, qr/jawnqld jawncode/, 'the contract documents the jawncode ops subcommand');
like($ops_cli, qr/fn jawncode_subcommand_serves_the_one_call_lookup/, 'an end-to-end test drives jawnqld jawncode');
like($lib, qr/pub fn handler_mut/, 'the core exposes its handler for embedded tools');
like($foreground, qr/pub struct ForegroundService/, 'foreground controller is public');
like($foreground, qr/pub struct ForegroundState/, 'foreground state is public');
like($foreground, qr/pub fn read_state/, 'state file reader is public');
like($foreground, qr/fn notification_text/, 'notification text is derived from state');
like($foreground, qr/fn observe_power/, 'power observation drives the cache');
like($foreground, qr/write_state_atomic/, 'state file is written atomically');
like($lib, qr/ServiceError::Transport/, 'transport error variant is carried');
like($lib, qr/Backup = 9/, 'Backup opcode is defined');
like($lib, qr/Restore = 10/, 'Restore opcode is defined');
like($lib, qr/SVC_UNSUPPORTED/, 'unsupported handler code is stable');
like($lib, qr/pub fn encode_path_body/, 'Backup body codec is public');
like($lib, qr/pub fn encode_restore_body/, 'Restore body codec is public');
like($lib, qr/fn backup\(&mut self, dest: &str\)/, 'handler seam has a backup default');
like($lib, qr/fn restore\(&mut self, src: &str, dest: &str\)/, 'handler seam has a restore default');
like($lib, qr/pub fn error_frame\(/, 'the transport can frame protocol errors');
like($lib, qr/pub p50_ms: u64/, 'status carries explicit p50/p95/p99 fields');

like($cargo_toml, qr/^default\s*=\s*\["service",\s*"peer"\]/m, 'service and peer are the default features');
like($cargo_toml, qr/service\s*=\s*\["dep:jawnql-storage",\s*"dep:jawnql-txn"\]/, 'service gates the storage/txn deps');
like($cargo_toml, qr/^peer\s*=\s*\["dep:jawnql-repl"\]/m, 'peer gates the repl dependency (service -> repl only)');
like($cargo_toml, qr/jawnql-repl\s*=\s*\{[^}]*optional\s*=\s*true/, 'jawnql-repl is an optional dependency');
ok(!(-f "$root/engine/crates/jawnql-repl/Cargo.toml" && slurp("$root/engine/crates/jawnql-repl/Cargo.toml") =~ /jawnql-service/), 'jawnql-repl never depends on jawnql-service');
like($lib, qr/pub mod peer/, 'the peer module is exported behind the feature');
like($peer, qr/pub struct PeerHandler/, 'PeerHandler wraps a ServiceHandler');
like($peer, qr/fn peer_envelope/, 'PeerHandler handles the Peer opcode body');
like($peer, qr/PeerSyncHandler::new/, 'PeerHandler delegates to jawnql_repl::PeerSyncHandler');
like($peer, qr/fn map_repl_error/, 'ReplError maps to a service error');
like($peer, qr/fn parse_sync_key/, 'sync key parsing accepts bytes, hex and secret');
like($peer, qr/fn worker_handles_peer_opcode_through_service_core/, 'a test drives Peer=13 through ServiceCore');
like($cargo_toml, qr/^\[\[bin\]\]\s*\nname\s*=\s*"jawnqld"/m, 'declares the jawnqld bin');
like($cargo_toml, qr/required-features\s*=\s*\["service"\]/, 'the daemon bin is gated by the service feature');

like($transport, qr/pub fn serve_connection/, 'serve loop is public');
like($transport, qr/pub struct Client</, 'local client is public');
like($transport, qr/pub enum LocalServer/, 'platform-neutral listener exists');
like($transport, qr/SVC_PLATFORM_UNSUPPORTED/, 'unsupported platform code is stable');
like($transport, qr/UnixServer/, 'Unix socket listener is present');
like($transport, qr/0o600/, 'the socket is owner-only');
like($transport, qr/pub fn backup\(/, 'client requests an online backup');
like($transport, qr/pub fn restore\(/, 'client requests an online restore');
like($transport, qr/pub fn enqueue\(/, 'client enqueues a Minion job');
like($transport, qr/pub fn dequeue\(/, 'client dequeues a Minion job');
like($transport, qr/pub fn assistant\(/, 'client records an assistant');
like($transport, qr/pub fn finish\(/, 'client finishes a job');
like($transport, qr/pub fn ir_query\(/, 'client runs an IR query envelope');
like($transport, qr/pub mod windows/, 'Windows named-pipe module exists');
like($transport, qr/CreateNamedPipeW/, 'named-pipe server binding is implemented');
like($transport, qr/pub fn pipe_name/, 'pipe name mapping is public');
like($transport, qr/LocalServer::Windows/, 'Windows listener is a LocalServer variant');
like($transport, qr/pub fn peer_envelope\(/, 'client sends a peer envelope');
like($transport, qr/hello_with_local_auth/, 'client can hello with the local auth token');
like($transport, qr/fill_random/, 'os_seed prefers the OS CSPRNG');

like($embedded, qr/pub struct DurableHandler/, 'durable embedded handler is public');
like($embedded, qr/pub struct MemoryHandler/, 'in-memory handler is public');
like($embedded, qr/impl ServiceHandler for DurableHandler/, 'the durable store speaks the service seam');
like($embedded, qr/pub fn encode_get/, 'body codec helpers are public');
like($embedded, qr/open_with_house_key/, 'the durable handler takes the house key by value');
like($embedded, qr/house_key: jawnql_crypto::HouseKey/, 'the handler holds the key in a zeroizing type');
like($embedded, qr/durable_handler_keeps_the_house_key_zeroized_and_unprinted/, 'a test pins handler key isolation');
like($embedded, qr/pub fn encode_backup_report/, 'backup report codec is public');
like($embedded, qr/pub fn encode_restore_report/, 'restore report codec is public');
like($embedded, qr/SVC_RESTORE_LIVE_DB/, 'live-database restore refusal is carried');
like($embedded, qr/fn backup\(&mut self, dest: &str\)/, 'DurableHandler serves backups');
like($embedded, qr/fn restore\(&mut self, src: &str, dest: &str\)/, 'DurableHandler serves restores');
like($embedded, qr/pub fn enqueue_job/, 'DurableHandler persists queue enqueues');
like($embedded, qr/pub fn dequeue_job/, 'DurableHandler dequeues durably');
like($embedded, qr/pub fn assistant_record/, 'DurableHandler records assistants');
like($embedded, qr/pub fn finish_job/, 'DurableHandler finishes/requeues jobs');
like($embedded, qr/minion_jobs/, 'queue jobs use the durable minion table');

like($policy, qr/pub struct PageCache/, 'bounded page cache is public');
like($policy, qr/pub struct AdaptiveCache/, 'adaptive cache is public');
like($policy, qr/pub enum DeviceClass/, 'device class policy exists');
like($policy, qr/pub enum PowerState/, 'power state policy exists');
like($policy, qr/pub fn page_cache_bytes/, 'page cache sizing is a pure function');
like($queue, qr/QUEUE_ENQUEUE/, 'enqueue op tag is defined');
like($queue, qr/QUEUE_DEQUEUE/, 'dequeue op tag is defined');
like($queue, qr/QUEUE_ASSISTANT/, 'assistant op tag is defined');
like($queue, qr/QUEUE_FINISH/, 'finish op tag is defined');
like($queue, qr/pub fn encode_ir_body/, 'IR query envelope codec is public');
like($queue, qr/pub struct MemoryQueue/, 'in-memory queue is public');
like($queue, qr/IR_BODY_VERSION/, 'IR body version is carried');

like($ops, qr/pub struct KeyHolder/, 'key holder is public');
like($ops, qr/KeyHolder\(<redacted>\)/, 'key holder debug output is redacted');
like($ops, qr/never serialises it/, 'key isolation is documented in ops');
like($ops, qr/jawnql_crypto::HouseKey/, 'the key holder keeps the house key in a zeroizing type');
like($ops, qr/zeroize/, 'transient key buffers are zeroized');
like($cargo_toml, qr/zeroize\s*=\s*"1"/, 'the service depends on zeroize');
like($ops, qr/pub struct DbLock/, 'database lock is public');
like($ops, qr/SVC_DB_LOCKED/, 'locked database code is stable');
like($ops, qr/pid_is_alive/, 'a stale lock from a dead pid is reclaimed');
like($ops, qr/pub fn doctor/, 'doctor is public');
like($ops, qr/pub fn verify/, 'verify is public');
like($ops, qr/pub fn backup/, 'online backup is public');
like($ops, qr/pub fn restore/, 'restore is public');
like($ops, qr/pub fn status_json/, 'status json renderer is public');
like($ops, qr/load_local_auth_token_file/, 'the local auth token file loader is public');
like($ops, qr/open_with_house_key/, 'open_durable moves the held key into the handler');
like($ops, qr/auth-token-file/, 'the ops subcommands accept an auth token file');

like($embedded, qr/fn set_cache_limit_bytes/, 'the durable handler resizes the live page cache');
like($embedded, qr/fn cache_stats\(&self\)/, 'the durable handler exposes cache stats');
like($embedded, qr/cache\.hits/, 'HandlerStatus reports real cache hits');
like($embedded, qr/cache\.misses/, 'HandlerStatus reports real cache misses');
like($embedded, qr/fn handler_status_reports_live_cache_hits_and_resize/, 'a test pins live cache hits/misses and resize');
like($main, qr/set_cache_limit_bytes\(policy\.cache_bytes\)/, 'jawnqld wires the adaptive policy capacity into the store');

like($main, qr/jawnqld/, 'daemon entry names jawnqld');
like($main, qr/DbLock::acquire/, 'the daemon takes the exclusive database lock');
like($main, qr/LocalServer::bind/, 'the daemon binds the local socket');
like($main, qr/--state-file/, 'the daemon accepts a foreground state file');
like($main, qr/--auth-token-file/, 'the daemon accepts a local auth token file');
like($main, qr/with_local_auth_token/, 'the daemon wires the local auth token into the core');
like($main, qr/--shun-file/, 'the daemon accepts a shun snapshot file');
like($main, qr/--node/, 'the daemon accepts a peer node name');
like($main, qr/--sync-key-file/, 'the daemon accepts a peer sync key file');
like($main, qr/PeerHandler::new/, 'the daemon wraps the durable handler with PeerHandler');
like($main, qr/with_shun_file/, 'the daemon enforces the shun snapshot');
like($main, qr/ForegroundService::new/, 'the daemon starts the foreground controller');
like($main, qr/ServiceCore::with_os_entropy/, 'the daemon issues OS-random session tokens');

like($jawncode_ir, qr/pub fn execute_plan\(/, 'the lowered jawncode plan executor is public');
like($jawncode_ir, qr/pub fn read_capability_rows\(/, 'read capability lowering plus execution is public');
like($jawncode_ir, qr/pub fn lower_program_step\(/, 'program step lowering is public');
like($jawncode_ir, qr/pub fn lower_program\(/, 'program lowering is public');
like($jawncode_ir, qr/pub fn run_lowered_program\(/, 'lowered program execution is public');
like($jawncode_ir, qr/pub fn run_program\(/, 'service-side program execution is public');
like($jawncode_ir, qr/pub fn compile_and_run_programs\(/, 'program source compile-and-run is public');
like($jawncode_ir, qr/pub fn program_capabilities\(/, 'program capability set is exposed for the allow-list');
like($jawncode_ir, qr/fn lowered_read_plan_executes_against_the_index_rows/, 'a crate test pins read-plan execution');
like($jawncode_ir, qr/fn read_plan_executes_scan_project_and_limit_generally/, 'a crate test pins general plan execution');
like($jawncode_ir, qr/fn program_lowering_carries_effect_args_wrappers_and_schedule/, 'a crate test pins program lowering');
like($jawncode_ir, qr/fn program_runs_against_the_index_with_fallback_optional_retry_and_let/, 'a crate test pins program execution semantics');
like($jawncode_ir, qr/fn missing_capability_fails_unless_wrapped_and_optional_swallows_it/, 'a crate test pins optional/fallback failure handling');
like($wire, qr/pub const JAWNCODE_READ: u8 = 2;/, 'the jawncode read wire op is defined');
like($wire, qr/pub const JAWNCODE_PROGRAM: u8 = 3;/, 'the jawncode program wire op is defined');
like($wire, qr/pub fn encode_jawncode_read\(/, 'the jawncode read request codec is public');
like($wire, qr/pub fn decode_jawncode_read\(/, 'the jawncode read request decoder is public');
like($wire, qr/pub fn encode_jawncode_read_reply\(/, 'the jawncode read reply codec is public');
like($wire, qr/pub fn decode_jawncode_read_reply\(/, 'the jawncode read reply decoder is public');
like($wire, qr/pub fn encode_jawncode_program\(/, 'the jawncode program request codec is public');
like($wire, qr/pub fn decode_jawncode_program\(/, 'the jawncode program request decoder is public');
like($wire, qr/pub fn encode_jawncode_program_reply\(/, 'the jawncode program reply codec is public');
like($wire, qr/pub fn decode_jawncode_program_reply\(/, 'the jawncode program reply decoder is public');
like($wire, qr/pub fn decode_jawncode_request\(/, 'the jawncode op dispatcher is public');
like($wire, qr/fn read_and_program_bodies_round_trip_and_refuse_garbage/, 'a crate test pins read/program wire bodies');
like($embedded, qr/fn jawncode_read_and_program_ops_run_through_the_core/, 'a test drives read/program ops through ServiceCore');
like($transport, qr/pub fn jawncode_read\(/, 'the transport client exposes read-plan execution');
like($transport, qr/pub fn jawncode_run_programs\(/, 'the transport client exposes program execution');
like($jawncode, qr/pub fn program_to_line\(/, 'program definitions encode to a canonical line');
like($jawncode, qr/pub fn program_from_line\(/, 'program definitions decode from the canonical line');
like($jawncode, qr/pub fn put_program_line\(/, 'the index upserts a program from its canonical line');
like($jawncode, qr/pub fn programs_manifest\(/, 'the index exposes its durable program manifest');
like($jawncode, qr/pub fn apply_programs_manifest\(/, 'the index restores programs from the manifest');
like($jawncode, qr/pub fn program_count\(/, 'the index reports its program count');
like($jawncode, qr/fn program_definitions_round_trip_through_the_manifest/, 'a crate test pins program persistence round-trip');
like($jawncode_ir, qr/pub struct CapabilityPolicy/, 'the closed capability allow-list/confirm policy is public');
like($jawncode_ir, qr/pub fn dispatch_capability\(/, 'capability dispatch through the policy is public');
like($jawncode_ir, qr/pub fn run_program_with_policy\(/, 'program execution with an explicit policy is public');
like($jawncode_ir, qr/pub fn compile_and_run_programs_with_policy\(/, 'program source execution with a policy is public');
like($jawncode_ir, qr/pub requires_confirmation: bool/, 'call records carry the confirmation flag');
like($jawncode_ir, qr/fn dispatch_policy_gates_reads_writes_and_confirmation/, 'a crate test pins the allow-list and confirmation gates');
like($wire, qr/pub allowed: Vec<String>/, 'the program request carries the allow-list');
like($wire, qr/pub confirmed: Vec<String>/, 'the program request carries recorded confirmations');
like($wire, qr/pub requires_confirmation: bool/, 'program reply calls carry the confirmation flag');
like($embedded, qr/const JAWNCODE_PROGRAMS: &str = "jawncode_programs"/, 'the embedded handlers persist program rows');
like($embedded, qr/fn jawncode_program_wire_enforces_allow_list_and_confirmation/, 'a test drives the policy gate through ServiceCore');
like($embedded, qr/fn durable_jawncode_programs_persist_across_reopen/, 'a test pins durable program persistence across reopen');
like($jawncode_ir, qr/pub struct NativeJawncodeSource/, 'the native FTS/vector row source is public');
like($jawncode_ir, qr/pub fn read_capability_rows_native\(/, 'read capability execution over the native index is public');
like($jawncode_ir, qr/pub fn run_program_with_policy_and_source\(/, 'program execution with a native read source is public');
like($jawncode_ir, qr/pub fn compile_and_run_programs_with_policy_and_source\(/, 'program source execution with a native read source is public');
like($jawncode_ir, qr/fn native_index_serves_ranked_read_plan_with_vector_and_row_fallback/, 'a crate test pins native BM25/vector ranking and row-scan fallback');
like($wire, qr/pub vector: Option<Vec<f32>>/, 'the read request carries an optional query vector');
like($embedded, qr/read_capability_rows_native\(/, 'the handler executes read plans over the native index');
like($embedded, qr/NativeJawncodeSource::new\(index, fts\)/, 'the handler runs programs with the native read source');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-service 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-service passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the service crate unit tests passed');
}

done_testing();
