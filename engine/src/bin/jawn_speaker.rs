//! `jawn-speaker`: one speaker embedding per WAV, as one JSON object.
//!
//! Built only with `--features sherpa` (`required-features` in Cargo.toml), so
//! the default engine and its suite never link the C libraries. The Perl side
//! compares the vector to the enrolled profiles; this binary owns the model and
//! nothing else (docs/voice-speaker.md).
//!
//! Output: `{"dim":192,"rate":16000,"seconds":3.2,"embedding":[0.1,...]}`

use std::path::PathBuf;
use std::process::ExitCode;

use jawn_audio::asr_args::wav_samples;
use jawn_audio::speaker::Extractor;

const USAGE: &str = "\
jawn-speaker — one speaker embedding from a WAV

  jawn-speaker --model FILE.onnx -f FILE.wav
  jawn-speaker --help

options:
  --model FILE      a sherpa-onnx speaker embedding model (.onnx)
  -f, --file FILE   a mono or stereo 16-bit PCM WAV; it is downmixed
  --threads N       ONNX Runtime threads (default 1)

One JSON object is printed: {\"dim\":N,\"rate\":R,\"seconds\":S,\"embedding\":[...]}.
Configuration errors go to stderr with exit status 2.
";

struct Args {
    model: PathBuf,
    wav: PathBuf,
    threads: i32,
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("jawn-speaker: {message}");
            ExitCode::from(2)
        }
    }
}

fn run() -> Result<(), String> {
    let mut model: Option<PathBuf> = None;
    let mut wav: Option<PathBuf> = None;
    let mut threads = 1i32;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--help" | "-h" => {
                print!("{USAGE}");
                return Ok(());
            }
            "--model" => {
                model = Some(PathBuf::from(next_value(&mut args, "--model")?));
            }
            "-f" | "--file" => {
                wav = Some(PathBuf::from(next_value(&mut args, "--file")?));
            }
            "--threads" => {
                let text = next_value(&mut args, "--threads")?;
                threads = text
                    .parse::<i32>()
                    .ok()
                    .filter(|n| *n >= 1)
                    .ok_or_else(|| format!("--threads wants a positive number, got `{text}`"))?;
            }
            other => {
                if let Some(rest) = other.strip_prefix("--model=") {
                    model = Some(PathBuf::from(rest));
                } else if let Some(rest) = other.strip_prefix("--file=") {
                    wav = Some(PathBuf::from(rest));
                } else if let Some(rest) = other.strip_prefix("--threads=") {
                    threads = rest
                        .parse::<i32>()
                        .ok()
                        .filter(|n| *n >= 1)
                        .ok_or_else(|| format!("--threads wants a positive number, got `{rest}`"))?;
                } else {
                    return Err(format!("unknown argument `{other}` (try --help)"));
                }
            }
        }
    }
    let args = Args {
        model: model.ok_or_else(|| "--model FILE is required (try --help)".to_string())?,
        wav: wav.ok_or_else(|| "an input is required: -f FILE (try --help)".to_string())?,
        threads,
    };
    let (samples, rate) = wav_samples(&args.wav)?;
    let extractor = Extractor::new(&args.model, args.threads)?;
    let embedding = extractor.embedding(&samples, rate)?;
    let seconds = if rate > 0 {
        samples.len() as f64 / f64::from(rate)
    } else {
        0.0
    };
    let mut line = String::with_capacity(embedding.len() * 12 + 64);
    line.push_str("{\"dim\":");
    line.push_str(&embedding.len().to_string());
    line.push_str(",\"rate\":");
    line.push_str(&rate.to_string());
    line.push_str(",\"seconds\":");
    line.push_str(&format!("{seconds:.3}"));
    line.push_str(",\"embedding\":[");
    for (index, value) in embedding.iter().enumerate() {
        if index > 0 {
            line.push(',');
        }
        line.push_str(&format!("{value:.7}"));
    }
    line.push_str("]}");
    println!("{line}");
    Ok(())
}

fn next_value<I: Iterator<Item = String>>(args: &mut I, flag: &str) -> Result<String, String> {
    args.next()
        .ok_or_else(|| format!("{flag} wants a value (try --help)"))
}
