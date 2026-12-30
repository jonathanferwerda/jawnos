//! A7 compatibility harness: one runtime page per matrix row (job 00000223).
//!
//! Each row boots a small HTML page on the `jawnjs` runtime with the A7 shims
//! installed, reports its result through `globalThis.__a7`, and is compared
//! against a reference-oracle expectation table. A row reports PASS, FAIL or
//! SHIM-NEEDED (the recorded shim/policy decision for that row); a mismatch
//! is always FAIL.
//!
//! Run with:
//!   cargo test -p jawn-web --features jawnjs --test a7_compat_harness

#![cfg(feature = "jawnjs")]

use jawn_web::{select_runtime, JsValue, Page, Permission, PermissionDecision, PermissionPolicy};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[allow(dead_code)]
pub enum RowStatus {
    Pass,
    Fail,
    ShimNeeded,
}

impl RowStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            RowStatus::Pass => "PASS",
            RowStatus::Fail => "FAIL",
            RowStatus::ShimNeeded => "SHIM-NEEDED",
        }
    }
}

/// Reference-oracle expectation for one A7 matrix row.
pub struct OracleRow {
    pub id: &'static str,
    /// Value a reference browser would report for the row's probe.
    pub oracle: &'static str,
    /// Status recorded when jawn-web matches the oracle.
    pub expect: RowStatus,
}

/// One page probe per A7 row (canvas2d, WebGL, RTC data channel,
/// getUserMedia, MSE, WebAudio) against the reference-oracle expectations.
pub const ORACLE_ROWS: &[OracleRow] = &[
    OracleRow {
        id: "canvas2d",
        oracle: "0,255,0,255",
        expect: RowStatus::Pass,
    },
    OracleRow {
        id: "webgl",
        oracle: "webgl-ok",
        expect: RowStatus::Pass,
    },
    OracleRow {
        id: "rtc_datachannel",
        oracle: "matrix:function",
        expect: RowStatus::Pass,
    },
    OracleRow {
        id: "get_user_media",
        oracle: "1:1:video:fake-camera:640x480",
        expect: RowStatus::Pass,
    },
    OracleRow {
        id: "mse",
        oracle: "open:1",
        expect: RowStatus::Pass,
    },
    OracleRow {
        id: "webaudio",
        oracle: "webaudio-ok",
        expect: RowStatus::Pass,
    },
];

fn row_html(id: &str) -> &'static str {
    match id {
        "canvas2d" => r#"<html><body><script>
var c = jawnosCanvas.create(8, 8);
var ctx = c.getContext('2d');
ctx.fillStyle = '#00ff00';
ctx.fillRect(0, 0, 8, 8);
var d = ctx.getImageData(0, 0, 1, 1).data;
globalThis.__a7 = [d[0], d[1], d[2], d[3]].join(',');
</script></body></html>"#,
        "webgl" => r#"<html><body><script>
var gl = jawnosWebGL.create(8, 8).getContext('webgl');
gl.clearColor(0, 1, 0, 1);
gl.clear(gl.COLOR_BUFFER_BIT);
var pixels = gl.readPixels(0, 0, 1, 1);
globalThis.__a7 = pixels && pixels.length > 0 ? 'webgl-ok' : 'empty';
</script></body></html>"#,
        "rtc_datachannel" => r#"<html><body><script>
var pc = new RTCPeerConnection();
var ch = pc.createDataChannel('matrix', { ordered: true });
globalThis.__a7 = ch.label + ':' + (typeof ch.send);
</script></body></html>"#,
        "get_user_media" => r#"<html><body><script>
navigator.mediaDevices.getUserMedia({ video: true }).then(function (stream) {
  var video = stream.getVideoTracks();
  var track = video[0];
  var settings = track ? track.getSettings() : {};
  globalThis.__a7 = [
    stream.getTracks().length,
    video.length,
    track ? track.kind : 'none',
    track ? track.label : 'none',
    settings.width + 'x' + settings.height
  ].join(':');
}).catch(function (error) {
  globalThis.__a7 = 'error:' + (error && error.name ? error.name : String(error));
});
</script></body></html>"#,
        "mse" => r#"<html><body><script>
var source = jawnosMediaSource.create();
var buffer = source.addSourceBuffer('video/mp4');
buffer.appendBuffer({ byteLength: 1000 });
globalThis.__a7 = source.readyState + ':' + source.sourceBuffers.length;
</script></body></html>"#,
        "webaudio" => r#"<html><body><script>
var ctx = jawnosWebAudio.createContext();
var osc = ctx.createOscillator();
var gain = ctx.createGain();
osc.connect(gain);
gain.connect(ctx.destination);
osc.start();
var samples = ctx.render(2);
globalThis.__a7 = (samples.length === 2 && typeof osc.start === 'function')
  ? 'webaudio-ok' : 'bad';
</script></body></html>"#,
        _ => "",
    }
}

/// The matrix page URL and the first-party capture grant the getUserMedia row
/// asks the permission broker for.
const ROW_URL: &str = "https://house.test/a7";
const ROW_ORIGIN: &str = "https://house.test";

/// Run one row's page on the jawnjs runtime with the A7 shims installed.
fn run_row_page(id: &str) -> Result<String, String> {
    let html = row_html(id);
    if html.is_empty() {
        return Err(format!("unknown A7 row {id}"));
    }
    let mut page = Page::parse(html);
    let mut runtime = select_runtime(Some("jawnjs"))
        .map_err(|error| format!("no jawnjs runtime: {}", error.message))?;
    page.set_permission_policy(PermissionPolicy::first_party());
    page.permissions
        .decide(ROW_ORIGIN, Permission::Camera, PermissionDecision::Allow)
        .map_err(|error| error.to_string())?;
    page.permissions
        .decide(ROW_ORIGIN, Permission::Microphone, PermissionDecision::Allow)
        .map_err(|error| error.to_string())?;
    page.install_canvas_host_functions(&mut *runtime).map_err(|e| e.message)?;
    page.install_webgl_host_functions(&mut *runtime).map_err(|e| e.message)?;
    page.install_rtc_host_functions_for(ROW_URL, &mut *runtime)
        .map_err(|e| e.message)?;
    page.install_media_host_functions(&mut *runtime).map_err(|e| e.message)?;
    page.install_web_audio_host_functions(&mut *runtime).map_err(|e| e.message)?;
    page.run_scripts(&mut *runtime).map_err(|e| e.message)?;
    runtime.drain_jobs().map_err(|e| e.message)?;
    match runtime
        .eval("String(globalThis.__a7 === undefined ? 'undefined' : globalThis.__a7)")
        .map_err(|e| e.message)?
    {
        JsValue::String(value) => Ok(value),
        other => Err(format!("unexpected probe value {other:?}")),
    }
}

/// Evaluate one oracle row: PASS/SHIM-NEEDED when it matches the oracle,
/// FAIL on a mismatch or a page error.
pub fn evaluate_row(row: &OracleRow) -> (RowStatus, String) {
    match run_row_page(row.id) {
        Ok(actual) if actual == row.oracle => (row.expect, actual),
        Ok(actual) => (RowStatus::Fail, actual),
        Err(error) => (RowStatus::Fail, format!("error: {error}")),
    }
}

#[test]
fn a7_compat_matrix_rows_report_pass_or_shim() {
    assert_eq!(ORACLE_ROWS.len(), 6, "one runtime page per A7 row");
    let mut failures = Vec::new();
    for row in ORACLE_ROWS {
        let (status, actual) = evaluate_row(row);
        println!("A7 row {}: {} (oracle {}, got {})", row.id, status.as_str(), row.oracle, actual);
        if status == RowStatus::Fail {
            failures.push(format!(
                "{}: oracle {:?}, got {:?}",
                row.id, row.oracle, actual
            ));
        }
        if row.id == "get_user_media" {
            assert_eq!(
                status,
                RowStatus::Pass,
                "getUserMedia is granted through the host grant and returns a MediaStream"
            );
        }
    }
    assert!(failures.is_empty(), "A7 matrix row failures: {}", failures.join("; "));
}
