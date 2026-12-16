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
}
