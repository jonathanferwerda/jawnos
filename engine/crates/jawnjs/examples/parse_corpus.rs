//! Parse the house JavaScript corpus (public/js) with the `jawnjs` parser and
//! report where the existing JawnOS JavaScript does not parse yet.
//!
//! `cargo run --offline -p jawnjs --example parse_corpus -- [--root DIR] [--json] [--limit N]`
//!
//! The report is the A4.8.5/A4.6 acceptance probe for "can the existing
//! JawnOS JavaScript run in jawnjs": parse coverage per file, failures grouped
//! by parser message, and a soft feature tally for syntax constructs that the
//! parser/runtime slices track (classes, async/await, modules, optional
//! chaining, spread, private fields, etc).

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use jawnjs::{parse_with_options, ParseOptions};

fn vendor_bundle_file(rel: &str) -> bool {
    rel.starts_with("dos/")
        || rel.starts_with("office/vendor/")
        || rel.starts_with("vendor/")
        || rel == "three.min.js"
        || rel.ends_with(".min.js")
}

fn exclusion_reason(message: &str) -> &'static str {
    if message.contains("invalid assignment target") {
        "minified vendor bundle: destructuring assignment expression outside the house subset"
    } else if message.contains("expected property name") {
        "minified vendor bundle: computed class member name outside the house subset"
    } else if message.contains("tokens, limit") {
        "over the explicit vendor bundle token budget"
    } else {
        "vendored/minified bundle outside the house JavaScript subset"
    }
}

fn collect(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut paths: Vec<PathBuf> = entries.filter_map(|e| e.ok().map(|e| e.path())).collect();
    paths.sort();
    for path in paths {
        if path.is_dir() {
            collect(&path, out);
        } else if path.extension().and_then(|e| e.to_str()) == Some("js") {
            out.push(path);
        }
    }
}

fn escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

const FEATURES: &[(&str, &str)] = &[
    ("class", "class "),
    ("async_await", "await "),
    ("import_export", "export "),
    ("optional_chaining", "?."),
    ("nullish_coalescing", "??"),
    ("spread", "..."),
    ("arrow", "=>"),
    ("template_literal", "`"),
    ("let_const", "const "),
    ("bigint", "n;"),
    ("private_field", "#"),
    ("generator", "function*"),
];

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut root = String::from("public/js");
    let mut json = false;
    let mut limit: usize = 0;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--root" => root = args.next().ok_or("--root wants a directory")?,
            "--json" => json = true,
            "--limit" => {
                limit = args
                    .next()
                    .ok_or("--limit wants a number")?
                    .parse()
                    .unwrap_or(0)
            }
            "-h" | "--help" => {
                println!("usage: parse_corpus [--root DIR] [--json] [--limit N]");
                return Ok(());
            }
            other => return Err(format!("unknown option: {other}").into()),
        }
    }

    let root_path = Path::new(&root);
    let mut files = Vec::new();
    collect(root_path, &mut files);

    let mut ok = 0usize;
    let mut failures: Vec<(String, String)> = Vec::new();
    let mut excluded: Vec<(String, String)> = Vec::new();
    let mut by_message: BTreeMap<String, (usize, Vec<String>)> = BTreeMap::new();
    let mut feature_hits: BTreeMap<&str, usize> = BTreeMap::new();
    let mut top_dirs: BTreeMap<String, (usize, usize)> = BTreeMap::new();

    for path in &files {
        let rel = path
            .strip_prefix(root_path)
            .unwrap_or(path)
            .to_string_lossy()
            .replace('\\', "/");
        let top = rel.split('/').next().unwrap_or("").to_string();
        let entry = top_dirs.entry(top).or_insert((0, 0));
        entry.0 += 1;
        let source = fs::read_to_string(path)?;
        for (name, needle) in FEATURES {
            if source.contains(needle) {
                *feature_hits.entry(name).or_insert(0) += 1;
            }
        }
        let parsed = if vendor_bundle_file(&rel) {
            parse_with_options(&source, &ParseOptions::vendor_bundle())
        } else {
            jawnjs::parse(&source)
        };
        match parsed {
            Ok(_) => {
                ok += 1;
                entry.1 += 1;
            }
            Err(error) => {
                let message = error.message.clone();
                if vendor_bundle_file(&rel) {
                    excluded.push((rel.clone(), exclusion_reason(&message).to_string()));
                } else {
                    failures.push((rel.clone(), message.clone()));
                    let group = by_message.entry(message).or_insert((0, Vec::new()));
                    group.0 += 1;
                    if group.1.len() < 5 {
                        group.1.push(rel);
                    }
                }
            }
        }
    }

    if json {
        print!(
            "{{\"root\":\"{}\",\"files\":{},\"ok\":{},\"failed\":{},\"failures\":[",
            escape(&root),
            files.len(),
            ok,
            failures.len()
        );
        for (i, (path, message)) in failures.iter().enumerate() {
            if i > 0 {
                print!(",");
            }
            print!(
                "{{\"file\":\"{}\",\"message\":\"{}\"}}",
                escape(path),
                escape(message)
            );
        }
        print!("],\"excluded\":[");
        for (i, (path, reason)) in excluded.iter().enumerate() {
            if i > 0 {
                print!(",");
            }
            print!(
                "{{\"file\":\"{}\",\"reason\":\"{}\"}}",
                escape(path),
                escape(reason)
            );
        }
        print!("],\"by_message\":{{");
        for (i, (message, (count, samples))) in by_message.iter().enumerate() {
            if i > 0 {
                print!(",");
            }
            print!("\"{}\":{}", escape(message), count);
        }
        print!("}},\"features\":{{");
        for (i, (name, count)) in feature_hits.iter().enumerate() {
            if i > 0 {
                print!(",");
            }
            print!("\"{}\":{}", name, count);
        }
        println!("}}}}");
        return Ok(());
    }

    println!(
        "jawnjs parse corpus: root={} files={} ok={} failed={} excluded={}",
        root,
        files.len(),
        ok,
        failures.len(),
        excluded.len()
    );
    if !failures.is_empty() {
        println!("failures by message:");
        let mut groups: Vec<(&String, &(usize, Vec<String>))> = by_message.iter().collect();
        groups.sort_by(|a, b| b.1 .0.cmp(&a.1 .0));
        for (message, (count, samples)) in groups {
            println!("  {count:4}  {message}");
            for sample in samples {
                println!("          {sample}");
            }
        }
        if limit > 0 {
            println!("first failures:");
            for (path, message) in failures.iter().take(limit) {
                println!("  {path}: {message}");
            }
        }
    }
    if !excluded.is_empty() {
        println!("excluded vendor bundles (documented reasons):");
        for (path, reason) in &excluded {
            println!("  {path}: {reason}");
        }
    }
    println!("top directories (ok/total):");
    for (dir, (total, parsed)) in &top_dirs {
        if *total > 0 {
            println!("  {dir:24} {parsed}/{total}");
        }
    }
    println!("feature hits (files containing):");
    for (name, count) in &feature_hits {
        println!("  {name:22} {count}");
    }
    Ok(())
}
