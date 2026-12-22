use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SshHost {
    pub alias: String,
    pub alternate_aliases: Vec<String>,
    pub hostname: String,
    pub user: String,
    pub port: u16,
    pub identity_file: String,
    pub proxy_jump: String,
}

/// Parses OpenSSH `~/.ssh/config` into structured `SshHost` entries, skipping wildcard patterns.
pub fn parse_ssh_config(text: &str) -> Vec<SshHost> {
    let mut hosts: Vec<SshHost> = Vec::new();
    let mut current: Option<SshHost> = None;

    for raw in text.lines() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let mut parts = line.splitn(2, |c: char| c.is_whitespace() || c == '=');
        let key = parts.next().unwrap_or("").trim().to_lowercase();
        let val = parts.next().unwrap_or("").trim().trim_start_matches('=').trim();
        if val.is_empty() {
            continue;
        }
        if key == "host" {
            if let Some(h) = current.take() {
                hosts.push(h);
            }
            let aliases: Vec<String> = val
                .split_whitespace()
                .filter(|a| !a.contains('*') && !a.contains('?') && !a.starts_with('!'))
                .map(ToString::to_string)
                .collect();
            if let Some((first, rest)) = aliases.split_first() {
                current = Some(SshHost {
                    alias: first.clone(),
                    alternate_aliases: rest.to_vec(),
                    hostname: first.clone(),
                    user: String::new(),
                    port: 22,
                    identity_file: String::new(),
                    proxy_jump: String::new(),
                });
            }
        } else if let Some(ref mut h) = current {
            match key.as_str() {
                "hostname" => h.hostname = val.to_string(),
                "user" => h.user = val.to_string(),
                "port" => {
                    if let Ok(p) = val.parse::<u16>() {
                        h.port = p;
                    }
                }
                "identityfile" => h.identity_file = val.to_string(),
                "proxyjump" => h.proxy_jump = val.to_string(),
                _ => {}
            }
        }
    }
    if let Some(h) = current {
        hosts.push(h);
    }
    hosts
}

/// Upserts a host block into `~/.ssh/config` if neither alias nor hostname exists yet.
/// Returns `true` if a new entry was appended.
pub fn upsert_ssh_host(config_path: &Path, host: &SshHost) -> std::io::Result<bool> {
    let existing = fs::read_to_string(config_path).unwrap_or_default();
    let parsed = parse_ssh_config(&existing);
    let exists = parsed.iter().any(|h| {
        h.alias.eq_ignore_ascii_case(&host.alias)
            || h.alternate_aliases
                .iter()
                .any(|a| a.eq_ignore_ascii_case(&host.alias))
            || h.hostname.eq_ignore_ascii_case(&host.hostname)
    });
    if exists {
        return Ok(false);
    }
    if let Some(parent) = config_path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut block = String::new();
    if !existing.is_empty() && !existing.ends_with('\n') {
        block.push('\n');
    }
    if !existing.is_empty() {
        block.push('\n');
    }
    block.push_str(&format!("Host {}\n", host.alias));
    block.push_str(&format!("  HostName {}\n", host.hostname));
    if !host.user.is_empty() {
        block.push_str(&format!("  User {}\n", host.user));
    }
    if host.port != 22 && host.port > 0 {
        block.push_str(&format!("  Port {}\n", host.port));
    }
    if !host.identity_file.is_empty() {
        block.push_str(&format!("  IdentityFile {}\n", host.identity_file));
    }
    if !host.proxy_jump.is_empty() {
        block.push_str(&format!("  ProxyJump {}\n", host.proxy_jump));
    }
    let mut full = existing;
    full.push_str(&block);
    fs::write(config_path, full)?;
    Ok(true)
}

/// Removes matching concrete `Host` block(s) from `~/.ssh/config` cleanly.
///
/// Matches any non-wildcard `Host` block whose concrete alias matches `alias` (or `hostname`)
/// case-insensitively, OR whose explicit `HostName` matches `hostname` (or `alias`)
/// case-insensitively. Never touches wildcard blocks (e.g. `Host *`), `Match` blocks,
/// standalone comments, or unrelated hosts, and collapses double blank lines.
///
/// Returns `Ok(true)` if at least one block was removed and the file was rewritten.
pub fn delete_ssh_host(config_path: &Path, alias: &str, hostname: &str) -> std::io::Result<bool> {
    let target_alias = alias.trim();
    let target_host = hostname.trim();
    if (target_alias.is_empty() && target_host.is_empty()) || !config_path.exists() {
        return Ok(false);
    }
    let existing = fs::read_to_string(config_path)?;
    if existing.is_empty() {
        return Ok(false);
    }

    enum SectionKind {
        Preamble,
        Match,
        Host {
            has_wildcard: bool,
            aliases: Vec<String>,
            hostname: String,
        },
    }

    struct Section {
        kind: SectionKind,
        lines: Vec<String>,
    }

    let mut sections: Vec<Section> = Vec::new();
    let mut current = Section {
        kind: SectionKind::Preamble,
        lines: Vec::new(),
    };

    for raw in existing.lines() {
        let trimmed = raw.trim();
        let is_directive = !trimmed.is_empty() && !trimmed.starts_with('#');
        let mut started_new = false;
        if is_directive {
            let mut parts = trimmed.splitn(2, |c: char| c.is_whitespace() || c == '=');
            let key = parts.next().unwrap_or("").trim().to_ascii_lowercase();
            let val = parts.next().unwrap_or("").trim().trim_start_matches('=').trim();
            if key == "host" && !val.is_empty() {
                if !current.lines.is_empty() {
                    sections.push(current);
                }
                let tokens: Vec<String> = val.split_whitespace().map(ToString::to_string).collect();
                let has_wildcard = tokens
                    .iter()
                    .any(|a| a.contains('*') || a.contains('?') || a.starts_with('!'));
                let aliases: Vec<String> = tokens
                    .into_iter()
                    .filter(|a| !a.contains('*') && !a.contains('?') && !a.starts_with('!'))
                    .collect();
                current = Section {
                    kind: SectionKind::Host {
                        has_wildcard,
                        aliases,
                        hostname: String::new(),
                    },
                    lines: vec![raw.to_string()],
                };
                started_new = true;
            } else if key == "match" && !val.is_empty() {
                if !current.lines.is_empty() {
                    sections.push(current);
                }
                current = Section {
                    kind: SectionKind::Match,
                    lines: vec![raw.to_string()],
                };
                started_new = true;
            } else if key == "hostname" && !val.is_empty() {
                if let SectionKind::Host {
                    ref mut hostname, ..
                } = current.kind
                {
                    *hostname = val.to_string();
                }
            }
        }
        if !started_new {
            current.lines.push(raw.to_string());
        }
    }
    if !current.lines.is_empty() {
        sections.push(current);
    }

    let mut removed_any = false;
    let mut kept_lines: Vec<String> = Vec::new();

    for mut sec in sections {
        let should_remove = match &sec.kind {
            SectionKind::Host {
                has_wildcard,
                aliases,
                hostname: block_host,
            } => {
                if *has_wildcard || aliases.is_empty() {
                    false
                } else {
                    let alias_hit = !target_alias.is_empty()
                        && (aliases.iter().any(|a| a.eq_ignore_ascii_case(target_alias))
                            || (!block_host.is_empty()
                                && block_host.eq_ignore_ascii_case(target_alias)));
                    let host_hit = !target_host.is_empty()
                        && ((!block_host.is_empty()
                            && block_host.eq_ignore_ascii_case(target_host))
                            || aliases.iter().any(|a| a.eq_ignore_ascii_case(target_host)));
                    alias_hit || host_hit
                }
            }
            SectionKind::Preamble | SectionKind::Match => false,
        };

        if should_remove {
            removed_any = true;
            // Preserve any trailing comment / blank lines that belong to the next Host block.
            let mut trailing: Vec<String> = Vec::new();
            while let Some(last) = sec.lines.last() {
                let t = last.trim();
                if t.is_empty() || t.starts_with('#') {
                    trailing.push(sec.lines.pop().unwrap());
                } else {
                    break;
                }
            }
            trailing.reverse();
            let has_trailing_comment = trailing.iter().any(|l| l.trim().starts_with('#'));
            if has_trailing_comment {
                kept_lines.extend(trailing);
            }
        } else {
            kept_lines.extend(sec.lines);
        }
    }

    if !removed_any {
        return Ok(false);
    }

    // Collapse consecutive blank lines and trim leading/trailing blank lines.
    let mut cleaned: Vec<String> = Vec::with_capacity(kept_lines.len());
    let mut prev_blank = true;
    for line in kept_lines {
        let is_blank = line.trim().is_empty();
        if is_blank {
            if !prev_blank {
                cleaned.push(String::new());
                prev_blank = true;
            }
        } else {
            cleaned.push(line);
            prev_blank = false;
        }
    }
    while cleaned.last().map(|l| l.trim().is_empty()).unwrap_or(false) {
        cleaned.pop();
    }

    let out = if cleaned.is_empty() {
        String::new()
    } else {
        format!("{}\n", cleaned.join("\n"))
    };
    fs::write(config_path, out)?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_ssh_config_and_ignores_wildcards() {
        let cfg = "\
Host *\n  ServerAliveInterval 30\n\n\
Host 5090 workstation-5090\n  HostName 10.99.0.1\n  User sunnypea\n  Port 22\n";
        let hosts = parse_ssh_config(cfg);
        assert_eq!(hosts.len(), 1);
        assert_eq!(hosts[0].alias, "5090");
        assert_eq!(hosts[0].alternate_aliases, vec!["workstation-5090"]);
        assert_eq!(hosts[0].hostname, "10.99.0.1");
        assert_eq!(hosts[0].user, "sunnypea");
    }

    #[test]
    fn delete_ssh_host_removes_matching_blocks_and_preserves_wildcards_and_comments() {
        let tmp = std::env::temp_dir().join(format!(
            "nd-ssh-del-test-{}-{}.cfg",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        let initial = "\
# Global defaults
Host *
  ServerAliveInterval 30

Host 203.0.113.42
  HostName 203.0.113.42
  User testuser
  Port 6051

Host gpu-node
  HostName 203.0.113.42
  Port 6031
  User devuser

# Keep this lab comment
Host lab-box
  HostName 192.168.10.20
  User dev
";
        fs::write(&tmp, initial).unwrap();

        let removed = delete_ssh_host(&tmp, "203.0.113.42", "203.0.113.42").unwrap();
        assert!(removed);
        let after = fs::read_to_string(&tmp).unwrap();
        assert!(after.contains("# Global defaults"));
        assert!(after.contains("Host *\n  ServerAliveInterval 30"));
        assert!(after.contains("# Keep this lab comment\nHost lab-box"));
        assert!(!after.contains("203.0.113.42"));
        assert!(!after.contains("gpu-node"));
        assert!(!after.contains("\n\n\n"), "must collapse double blank lines: {after:?}");

        let parsed = parse_ssh_config(&after);
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].alias, "lab-box");

        // Deleting a non-existent host returns Ok(false)
        assert!(!delete_ssh_host(&tmp, "nonexistent", "").unwrap());
        // Case-insensitive alias deletion works
        assert!(delete_ssh_host(&tmp, "LAB-BOX", "").unwrap());
        let final_cfg = fs::read_to_string(&tmp).unwrap();
        assert!(final_cfg.contains("Host *"));
        assert!(!final_cfg.contains("lab-box"));

        let _ = fs::remove_file(&tmp);
    }
}
