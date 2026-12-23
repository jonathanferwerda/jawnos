//! `jawn-speaker`: one speaker embedding per WAV, or speaker clusters for a
//! multi-speaker clip, as one JSON object.
//!
//! Built only with `--features sherpa` (`required-features` in Cargo.toml), so
//! the default engine and its suite never link the C libraries. The Perl side
//! compares the vectors to the enrolled profiles; this binary owns the models
//! and nothing else (docs/voice-speaker.md).
//!
//! Output: `{"dim":192,"rate":16000,"seconds":3.2,"embedding":[0.1,...]}`
//! or, with `--diarize`:
//! `{"rate":16000,"seconds":5.2,"num_speakers":2,"segments":[...],
//!   "speakers":[{"speaker":0,"seconds":3.1,"segments":2,"confidence":0.8,
//!                "embedded":true,"embedding":[...]},...]}`

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::process::ExitCode;

use jawn_audio::asr_args::wav_samples;
use jawn_audio::speaker::{segment_ranges, DiarizationOptions, Diarizer, Extractor};
use jawn_audio::speaker_math::cluster_samples;

const USAGE: &str = "\
jawn-speaker — one speaker embedding, or speaker clusters, from a WAV

  jawn-speaker --model FILE.onnx -f FILE.wav
  jawn-speaker --diarize --model EMBED.onnx --seg-model SEG.onnx -f FILE.wav
  jawn-speaker --help

options:
  --model FILE             a sherpa-onnx speaker embedding model (.onnx)
  --seg-model FILE         pyannote segmentation model (.onnx), with --diarize
  -f, --file FILE          a mono or stereo 16-bit PCM WAV; it is downmixed
  --diarize                segment and cluster speakers, then embed each cluster
  --num-speakers N         known speaker count (0 lets clustering decide)
  --cluster-threshold F    clustering distance when N is 0 (default 0.5)
  --min-duration-on F      drop segments shorter than this many seconds
  --min-duration-off F     merge gaps shorter than this many seconds
  --threads N              ONNX Runtime threads (default 1)

One embedding: {\"dim\":N,\"rate\":R,\"seconds\":S,\"embedding\":[...]}.
Diarization: {\"rate\":R,\"seconds\":S,\"num_speakers\":N,
  \"segments\":[{\"start\":A,\"end\":B,\"speaker\":K,\"confidence\":C},...],
  \"speakers\":[{\"speaker\":K,\"seconds\":S,\"segments\":M,\"confidence\":C,
                \"embedded\":true,\"embedding\":[...]},...]}.
Configuration errors go to stderr with exit status 2.
";

struct Args {
    model: PathBuf,
    seg_model: Option<PathBuf>,
    wav: PathBuf,
    threads: i32,
    diarize: bool,
    num_speakers: i32,
    cluster_threshold: f32,
    min_duration_on: f32,
    min_duration_off: f32,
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

fn parse_f32(text: &str, flag: &str) -> Result<f32, String> {
    text.parse::<f32>()
        .ok()
        .filter(|value| value.is_finite())
        .ok_or_else(|| format!("{flag} wants a number, got `{text}`"))
}

fn run() -> Result<(), String> {
    let mut model: Option<PathBuf> = None;
    let mut seg_model: Option<PathBuf> = None;
    let mut wav: Option<PathBuf> = None;
    let mut threads = 1i32;
    let mut diarize = false;
    let mut num_speakers = 0i32;
    let mut cluster_threshold = 0.5f32;
    let mut min_duration_on = 0.0f32;
    let mut min_duration_off = 0.0f32;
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
            "--seg-model" => {
                seg_model = Some(PathBuf::from(next_value(&mut args, "--seg-model")?));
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
            "--diarize" => {
                diarize = true;
            }
            "--num-speakers" => {
                let text = next_value(&mut args, "--num-speakers")?;
                num_speakers = text
                    .parse::<i32>()
                    .ok()
                    .filter(|n| *n >= 0)
                    .ok_or_else(|| format!("--num-speakers wants zero or more, got `{text}`"))?;
            }
            "--cluster-threshold" => {
                let text = next_value(&mut args, "--cluster-threshold")?;
                cluster_threshold = parse_f32(&text, "--cluster-threshold")?;
            }
            "--min-duration-on" => {
                let text = next_value(&mut args, "--min-duration-on")?;
                min_duration_on = parse_f32(&text, "--min-duration-on")?;
            }
            "--min-duration-off" => {
                let text = next_value(&mut args, "--min-duration-off")?;
                min_duration_off = parse_f32(&text, "--min-duration-off")?;
            }
            other => {
                if let Some(rest) = other.strip_prefix("--model=") {
                    model = Some(PathBuf::from(rest));
                } else if let Some(rest) = other.strip_prefix("--seg-model=") {
                    seg_model = Some(PathBuf::from(rest));
                } else if let Some(rest) = other.strip_prefix("--file=") {
                    wav = Some(PathBuf::from(rest));
                } else if let Some(rest) = other.strip_prefix("--threads=") {
                    threads = rest
                        .parse::<i32>()
                        .ok()
                        .filter(|n| *n >= 1)
                        .ok_or_else(|| format!("--threads wants a positive number, got `{rest}`"))?;
                } else if let Some(rest) = other.strip_prefix("--num-speakers=") {
                    num_speakers = rest
                        .parse::<i32>()
                        .ok()
                        .filter(|n| *n >= 0)
                        .ok_or_else(|| format!("--num-speakers wants zero or more, got `{rest}`"))?;
                } else if let Some(rest) = other.strip_prefix("--cluster-threshold=") {
                    cluster_threshold = parse_f32(rest, "--cluster-threshold")?;
                } else if let Some(rest) = other.strip_prefix("--min-duration-on=") {
                    min_duration_on = parse_f32(rest, "--min-duration-on")?;
                } else if let Some(rest) = other.strip_prefix("--min-duration-off=") {
                    min_duration_off = parse_f32(rest, "--min-duration-off")?;
                } else {
                    return Err(format!("unknown argument `{other}` (try --help)"));
                }
            }
        }
    }
    let args = Args {
        model: model.ok_or_else(|| "--model FILE is required (try --help)".to_string())?,
        seg_model,
        wav: wav.ok_or_else(|| "an input is required: -f FILE (try --help)".to_string())?,
        threads,
        diarize,
        num_speakers,
        cluster_threshold,
        min_duration_on,
        min_duration_off,
    };
    if args.diarize && args.seg_model.is_none() {
        return Err("--diarize needs --seg-model FILE (try --help)".to_string());
    }
    if !args.diarize && args.seg_model.is_some() {
        return Err("--seg-model needs --diarize (try --help)".to_string());
    }
    let (samples, rate) = wav_samples(&args.wav)?;
    let seconds = if rate > 0 {
        samples.len() as f64 / f64::from(rate)
    } else {
        0.0
    };
    if args.diarize {
        let options = DiarizationOptions {
            segmentation_model: args
                .seg_model
                .clone()
                .ok_or_else(|| "--diarize needs --seg-model FILE (try --help)".to_string())?,
            embedding_model: args.model.clone(),
            threads: args.threads,
            num_speakers: args.num_speakers,
            threshold: args.cluster_threshold,
            compute_confidence: true,
            min_duration_on: args.min_duration_on,
            min_duration_off: args.min_duration_off,
        };
        let diarizer = Diarizer::new(&options)?;
        let segments = diarizer.segments(&samples, rate)?;
        let ranges = segment_ranges(&segments);
        let clusters = cluster_samples(&samples, rate, &ranges);
        let extractor = Extractor::new(&args.model, args.threads)?;
        let mut counts: BTreeMap<i32, usize> = BTreeMap::new();
        let mut confidence: BTreeMap<i32, (f64, usize)> = BTreeMap::new();
        for segment in &segments {
            *counts.entry(segment.speaker).or_insert(0) += 1;
            if segment.confidence.is_finite() && segment.confidence > -1.5 {
                let entry = confidence.entry(segment.speaker).or_insert((0.0, 0));
                entry.0 += f64::from(segment.confidence);
                entry.1 += 1;
            }
        }
        let mut line = String::with_capacity(1024 + segments.len() * 64);
        line.push_str("{\"rate\":");
        line.push_str(&rate.to_string());
        line.push_str(",\"seconds\":");
        line.push_str(&format!("{seconds:.3}"));
        line.push_str(",\"num_speakers\":");
        line.push_str(&clusters.len().to_string());
        line.push_str(",\"segments\":[");
        for (index, segment) in segments.iter().enumerate() {
            if index > 0 {
                line.push(',');
            }
            line.push_str(&format!(
                "{{\"start\":{:.3},\"end\":{:.3},\"speaker\":{},\"confidence\":{:.3}}}",
                segment.start, segment.end, segment.speaker, segment.confidence
            ));
        }
        line.push_str("],\"speakers\":[");
        for (index, cluster) in clusters.iter().enumerate() {
            if index > 0 {
                line.push(',');
            }
            let count = counts.get(&cluster.speaker).copied().unwrap_or(0);
            let mean = confidence
                .get(&cluster.speaker)
                .filter(|(_, n)| *n > 0)
                .map(|(sum, n)| sum / *n as f64)
                .unwrap_or(-2.0);
            line.push_str(&format!(
                "{{\"speaker\":{},\"seconds\":{:.3},\"segments\":{},\"confidence\":{:.3}",
                cluster.speaker, cluster.seconds, count, mean
            ));
            match extractor.embedding(&cluster.samples, rate) {
                Ok(embedding) => {
                    line.push_str(",\"embedded\":true,\"embedding\":[");
                    for (value_index, value) in embedding.iter().enumerate() {
                        if value_index > 0 {
                            line.push(',');
                        }
                        line.push_str(&format!("{value:.7}"));
                    }
                    line.push(']');
                }
                Err(message) => {
                    line.push_str(",\"embedded\":false,\"error\":\"");
                    line.push_str(&json_escape(&message));
                    line.push('"');
                }
            }
            line.push('}');
        }
        line.push_str("]}");
        println!("{line}");
        return Ok(());
    }
    let extractor = Extractor::new(&args.model, args.threads)?;
    let embedding = extractor.embedding(&samples, rate)?;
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

fn json_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 8);
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if (ch as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", ch as u32)),
            ch => out.push(ch),
        }
    }
    out
}

fn next_value<I: Iterator<Item = String>>(args: &mut I, flag: &str) -> Result<String, String> {
    args.next()
        .ok_or_else(|| format!("{flag} wants a value (try --help)"))
}
