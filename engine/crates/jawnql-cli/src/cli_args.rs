//! Minimal option parser for the `jawnql` admin CLI (no external crates).
//!
//! Supports `--name value`, `--name=value`, boolean switches, `-h`/`--help`
//! and positional words. Unknown options are an error so a typo never silently
//! runs a maintenance command with a default path.

use std::collections::BTreeMap;

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Parsed {
    pub positional: Vec<String>,
    pub flags: BTreeMap<String, String>,
    pub switches: BTreeMap<String, bool>,
}

impl Parsed {
    pub fn flag(&self, name: &str) -> Option<&str> {
        self.flags.get(name).map(|s| s.as_str())
    }

    pub fn switch(&self, name: &str) -> bool {
        self.switches.get(name).copied().unwrap_or(false)
    }

    pub fn require_flag(&self, name: &str) -> Result<&str, String> {
        self.flag(name)
            .ok_or_else(|| format!("missing required option --{name}"))
    }
}

/// Parse `args` knowing which long options take a value and which are switches.
pub fn parse(args: &[String], value_flags: &[&str], switch_flags: &[&str]) -> Result<Parsed, String> {
    let mut out = Parsed::default();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        if arg == "--" {
            out.positional.extend(args[i + 1..].iter().cloned());
            break;
        }
        if arg == "-h" {
            out.switches.insert("help".to_string(), true);
        } else if let Some(rest) = arg.strip_prefix("--") {
            if let Some((name, value)) = rest.split_once('=') {
                if value_flags.contains(&name) {
                    out.flags.insert(name.to_string(), value.to_string());
                } else if switch_flags.contains(&name) {
                    let on = !(value == "0" || value.eq_ignore_ascii_case("false"));
                    out.switches.insert(name.to_string(), on);
                } else {
                    return Err(format!("unknown option --{name}"));
                }
            } else if value_flags.contains(&rest) {
                i += 1;
                if i >= args.len() {
                    return Err(format!("option --{rest} needs a value"));
                }
                out.flags.insert(rest.to_string(), args[i].clone());
            } else if switch_flags.contains(&rest) {
                out.switches.insert(rest.to_string(), true);
            } else {
                return Err(format!("unknown option --{rest}"));
            }
        } else if arg.starts_with('-') && arg.len() > 1 {
            return Err(format!("unknown option {arg}"));
        } else {
            out.positional.push(arg.clone());
        }
        i += 1;
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(items: &[&str]) -> Vec<String> {
        items.iter().map(|x| x.to_string()).collect()
    }

    #[test]
    fn parses_values_switches_and_positionals() {
        let p = parse(
            &s(&["check", "--db", "/tmp/a.db", "--json", "--quick", "--new-epoch=2"]),
            &["db", "new-epoch"],
            &["json", "quick"],
        )
        .unwrap();
        assert_eq!(p.positional, vec!["check"]);
        assert_eq!(p.flag("db"), Some("/tmp/a.db"));
        assert_eq!(p.flag("new-epoch"), Some("2"));
        assert!(p.switch("json"));
        assert!(p.switch("quick"));
        assert!(!p.switch("help"));
    }

    #[test]
    fn equals_form_and_bare_help() {
        let p = parse(&s(&["-h", "--db=x"]), &["db"], &[]).unwrap();
        assert!(p.switch("help"));
        assert_eq!(p.flag("db"), Some("x"));
    }

    #[test]
    fn unknown_and_missing_values_are_errors() {
        assert!(parse(&s(&["--nope"]), &["db"], &[]).is_err());
        assert!(parse(&s(&["--db"]), &["db"], &[]).is_err());
        assert!(parse(&s(&["-x"]), &["db"], &[]).is_err());
        assert!(parse(&s(&["--db=x"]), &["db"], &[]).is_ok());
        assert!(parse(&s(&["--json=maybe"]), &[], &["json"]).is_ok());
    }

    #[test]
    fn require_flag_names_the_missing_option() {
        let p = parse(&s(&["--json"]), &["db"], &["json"]).unwrap();
        let err = p.require_flag("db").unwrap_err();
        assert!(err.contains("--db"));
    }
}
