use anyhow::{anyhow, bail, Context, Result};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;

#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SshTarget {
    pub host: String,
    pub port: u16,
    pub user: String,
    pub password: String,
    pub identity_file: String,
    pub proxy_jump: String,
    pub alias: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct GpuTelemetry {
    pub index: i32,
    pub vendor: String,
    pub name: String,
    pub utilization_pct: f64,
    pub memory_used_mb: f64,
    pub memory_total_mb: f64,
    pub temperature_c: Option<f64>,
    pub power_watts: Option<f64>,
    pub state: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SlurmNodeTelemetry {
    pub name: String,
    pub partition: String,
    pub state: String,
    pub cpus_alloc: i32,
    pub cpus_total: i32,
    pub memory_mb: i32,
    pub gres: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TopProcessTelemetry {
    pub pid: i32,
    pub user: String,
    pub cpu_pct: f64,
    pub mem_pct: f64,
    pub command: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct FullHostMetrics {
    pub os_name: String,
    pub kernel: String,
    pub arch: String,
    pub uptime_text: String,
    pub cpu_model: String,
    pub cpu_cores: i32,
    pub cpu_pct: f64,
    pub load_1m: f64,
    pub load_5m: f64,
    pub load_15m: f64,
    pub mem_used_mb: f64,
    pub mem_total_mb: f64,
    pub swap_used_mb: f64,
    pub swap_total_mb: f64,
    pub disk_used_gb: f64,
    pub disk_total_gb: f64,
    pub disk_pct: f64,
    pub gpus: Vec<GpuTelemetry>,
    pub slurm_nodes: Vec<SlurmNodeTelemetry>,
    pub top_processes: Vec<TopProcessTelemetry>,
    pub sunshine_running: bool,
    pub sunshine_port: u16,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RemoteEncoderStatus {
    pub conf_path: String,
    pub encoder: String,
    pub capture: String,
    pub adapter_name: String,
    pub port: u16,
    pub session_type: String,
    pub active_encoder: String,
    pub encoder_warning: String,
    pub render_nodes: Vec<String>,
    pub virtual_mode: bool,
    pub display: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteEncoderProfile {
    pub encoder: String,
    pub capture: String,
    pub adapter_name: String,
    pub port: u16,
    pub virtual_mode: bool,
    pub display: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SftpEntry {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PortForwardRule {
    pub id: String,
    pub host_id: String,
    pub name: String,
    pub direction: String, // "local" (-L), "remote" (-R), "socks" (-D)
    pub local_port: u16,
    pub remote_host: String,
    pub remote_port: u16,
}

fn ssh_binary() -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        let sys = PathBuf::from(r"C:\Windows\System32\OpenSSH\ssh.exe");
        if sys.is_file() {
            return sys;
        }
        PathBuf::from("ssh.exe")
    }
    #[cfg(not(target_os = "windows"))]
    {
        PathBuf::from("ssh")
    }
}

fn scp_binary() -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        let sys = PathBuf::from(r"C:\Windows\System32\OpenSSH\scp.exe");
        if sys.is_file() {
            return sys;
        }
        PathBuf::from("scp.exe")
    }
    #[cfg(not(target_os = "windows"))]
    {
        PathBuf::from("scp")
    }
}

fn configure_ssh_cmd(cmd: &mut Command, target: &SshTarget, connect_timeout: u64) {
    #[cfg(target_os = "windows")]
    cmd.creation_flags(CREATE_NO_WINDOW);

    cmd.args([
        "-o",
        "StrictHostKeyChecking=accept-new",
        "-o",
        "UserKnownHostsFile=/dev/null",
        "-o",
        "IPQoS=none",
        "-o",
        "ServerAliveInterval=10",
        "-o",
        "ServerAliveCountMax=2",
        "-o",
        "LogLevel=ERROR",
        "-o",
        &format!("ConnectTimeout={connect_timeout}"),
    ]);

    #[cfg(not(target_os = "windows"))]
    {
        let mux_dir = format!("/tmp/ndmux-{}", std::env::var("USER").unwrap_or_else(|_| "u".into()));
        let _ = std::fs::create_dir_all(&mux_dir);
        cmd.args([
            "-o",
            "ControlMaster=auto",
            "-o",
            &format!("ControlPath={mux_dir}/%C"),
            "-o",
            "ControlPersist=90",
        ]);
    }

    if !target.password.is_empty() {
        if let Ok(exe) = std::env::current_exe() {
            cmd.env("SSH_ASKPASS", exe);
            cmd.env("SSH_ASKPASS_REQUIRE", "force");
            cmd.env("DISPLAY", "nodedeck:0");
            cmd.env("NODEDECK_ASKPASS_SECRET", &target.password);
        }
        cmd.args(["-o", "BatchMode=no", "-o", "NumberOfPasswordPrompts=1"]);
    } else {
        cmd.args(["-o", "BatchMode=yes"]);
    }

    if target.port > 0 && target.port != 22 {
        cmd.args(["-p", &target.port.to_string()]);
    }
    if !target.identity_file.is_empty() {
        let expanded = expand_tilde(&target.identity_file);
        cmd.args(["-i", &expanded]);
    }
    if !target.proxy_jump.is_empty() {
        cmd.args(["-J", &target.proxy_jump]);
    }
}

pub(crate) fn expand_tilde(p: &str) -> String {
    if let Some(rest) = p.strip_prefix("~/").or_else(|| p.strip_prefix("~\\")) {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest).to_string_lossy().into_owned();
        }
    }
    p.to_string()
}

fn ssh_destination(target: &SshTarget) -> String {
    let host = if target.host.is_empty() {
        &target.alias
    } else {
        &target.host
    };
    if target.user.is_empty() {
        host.to_string()
    } else {
        format!("{}@{host}", target.user)
    }
}

pub async fn run_ssh_command(
    target: &SshTarget,
    remote_cmd: &str,
    stdin_bytes: Option<&[u8]>,
    timeout_secs: u64,
) -> Result<(i32, String, String)> {
    if cfg!(any(target_os = "android", target_os = "ios")) {
        bail!("移动端不支持本地 OpenSSH 回退：请确认目标主机 NodeDeck PeerFS (48025) 可达，或在「设置 → 账号与组网」中开启组网 VPN。");
    }
    let mut cmd = Command::new(ssh_binary());
    cmd.kill_on_drop(true);
    configure_ssh_cmd(&mut cmd, target, timeout_secs.min(10));
    cmd.arg("-T");
    if stdin_bytes.is_none() {
        cmd.arg("-n");
    }
    cmd.arg(ssh_destination(target))
        .arg(remote_cmd)
        .stdin(if stdin_bytes.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd.spawn().context("spawn OpenSSH ssh.exe")?;
    if let Some(data) = stdin_bytes {
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(data).await;
            let _ = stdin.shutdown().await;
        }
    }

    let output = tokio::time::timeout(Duration::from_secs(timeout_secs), child.wait_with_output())
        .await
        .map_err(|_| anyhow!("SSH command timed out after {timeout_secs}s"))??;

    let code = output.status.code().unwrap_or(-1);
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    Ok((code, stdout, stderr))
}

const FULL_METRICS_PY: &str = r#"
import json, os, platform, re, shutil, subprocess, time

out = {
    "os_name": platform.system(),
    "kernel": platform.release(),
    "arch": platform.machine(),
    "uptime_text": "",
    "cpu_model": "",
    "cpu_cores": os.cpu_count() or 1,
    "cpu_pct": 0.0,
    "load_1m": 0.0, "load_5m": 0.0, "load_15m": 0.0,
    "mem_used_mb": 0.0, "mem_total_mb": 0.0,
    "swap_used_mb": 0.0, "swap_total_mb": 0.0,
    "disk_used_gb": 0.0, "disk_total_gb": 0.0, "disk_pct": 0.0,
    "gpus": [],
    "slurm_nodes": [],
    "top_processes": [],
    "sunshine_running": False,
    "sunshine_port": 47989
}

def run_cmd(cmd, timeout=2.5):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout if r.returncode == 0 else ""
    except Exception:
        return ""

sys_name = platform.system()
if sys_name == "Linux":
    try:
        with open("/etc/os-release") as f:
            for ln in f:
                if ln.startswith("PRETTY_NAME="):
                    out["os_name"] = ln.split("=", 1)[1].strip().strip('"')
                    break
    except Exception:
        pass
    try:
        with open("/proc/cpuinfo") as f:
            for ln in f:
                if "model name" in ln:
                    out["cpu_model"] = ln.split(":", 1)[1].strip()
                    break
    except Exception:
        pass
    try:
        def read_stat():
            with open("/proc/stat") as f:
                parts = list(map(int, f.readline().split()[1:]))
            idle = parts[3] + (parts[4] if len(parts) > 4 else 0)
            return sum(parts), idle
        t1, i1 = read_stat()
        time.sleep(0.22)
        t2, i2 = read_stat()
        dt = max(1, t2 - t1)
        out["cpu_pct"] = round(max(0.0, min(100.0, (1.0 - (i2 - i1) / dt) * 100.0)), 1)
    except Exception:
        pass
    try:
        l1, l5, l15 = os.getloadavg()
        out["load_1m"], out["load_5m"], out["load_15m"] = round(l1, 2), round(l5, 2), round(l15, 2)
    except Exception:
        pass
    try:
        with open("/proc/uptime") as f:
            sec = int(float(f.read().split()[0]))
        d, rem = divmod(sec, 86400)
        h, rem = divmod(rem, 3600)
        m, _ = divmod(rem, 60)
        out["uptime_text"] = f"{d}d {h}h {m}m" if d else f"{h}h {m}m"
    except Exception:
        pass
    try:
        mi = {}
        with open("/proc/meminfo") as f:
            for ln in f:
                k, v = ln.split(":", 1)
                mi[k.strip()] = int(v.strip().split()[0])
        mt = mi.get("MemTotal", 0)
        ma = mi.get("MemAvailable", mi.get("MemFree", 0))
        st = mi.get("SwapTotal", 0)
        sf = mi.get("SwapFree", 0)
        out["mem_total_mb"] = round(mt / 1024.0, 1)
        out["mem_used_mb"] = round(max(0, mt - ma) / 1024.0, 1)
        out["swap_total_mb"] = round(st / 1024.0, 1)
        out["swap_used_mb"] = round(max(0, st - sf) / 1024.0, 1)
    except Exception:
        pass
elif sys_name == "Darwin":
    out["os_name"] = "macOS " + platform.mac_ver()[0]
    out["cpu_model"] = run_cmd(["sysctl", "-n", "machdep.cpu.brand_string"]).strip()
    try:
        l1, l5, l15 = os.getloadavg()
        out["load_1m"], out["load_5m"], out["load_15m"] = round(l1, 2), round(l5, 2), round(l15, 2)
    except Exception:
        pass
    try:
        mem_b = int(run_cmd(["sysctl", "-n", "hw.memsize"]).strip() or "0")
        out["mem_total_mb"] = round(mem_b / (1024 * 1024), 1)
        vm = run_cmd(["vm_stat"])
        pg = 16384
        m_pg = re.search(r"page size of (\d+) bytes", vm)
        if m_pg:
            pg = int(m_pg.group(1))
        def vm_pages(key):
            mm = re.search(rf"{re.escape(key)}:\s+(\d+)", vm)
            return int(mm.group(1)) if mm else 0
        used_p = vm_pages("Pages active") + vm_pages("Pages wired down") + vm_pages("Pages occupied by compressor")
        out["mem_used_mb"] = round((used_p * pg) / (1024 * 1024), 1)
    except Exception:
        pass
    try:
        top_out = run_cmd(["top", "-l", "1", "-n", "0"])
        mc = re.search(r"CPU usage:\s+([\d.]+)%\s+user,\s+([\d.]+)%\s+sys", top_out)
        if mc:
            out["cpu_pct"] = round(float(mc.group(1)) + float(mc.group(2)), 1)
    except Exception:
        pass
    try:
        bt = run_cmd(["sysctl", "-n", "kern.boottime"])
        mb = re.search(r"sec\s*=\s*(\d+)", bt)
        if mb:
            sec = max(0, int(time.time()) - int(mb.group(1)))
            d, rem = divmod(sec, 86400)
            h, rem = divmod(rem, 3600)
            m, _ = divmod(rem, 60)
            out["uptime_text"] = f"{d}d {h}h {m}m" if d else f"{h}h {m}m"
        else:
            out["uptime_text"] = run_cmd(["uptime"]).strip()
    except Exception:
        out["uptime_text"] = run_cmd(["uptime"]).strip()

try:
    st = os.statvfs("/")
    total = st.f_blocks * st.f_frsize
    free = st.f_bavail * st.f_frsize
    used = max(0, total - free)
    out["disk_total_gb"] = round(total / (1024**3), 1)
    out["disk_used_gb"] = round(used / (1024**3), 1)
    out["disk_pct"] = round((used / total) * 100.0, 1) if total > 0 else 0.0
except Exception:
    pass

# NVIDIA multi-GPU
if shutil.which("nvidia-smi"):
    nv = run_cmd(["nvidia-smi", "--query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw", "--format=csv,noheader,nounits"])
    for ln in nv.splitlines():
        cols = [c.strip() for c in ln.split(",")]
        if len(cols) >= 5:
            def pf(s):
                try: return float(s)
                except: return None
            out["gpus"].append({
                "index": int(cols[0]) if cols[0].isdigit() else len(out["gpus"]),
                "vendor": "NVIDIA",
                "name": cols[1],
                "utilization_pct": pf(cols[2]) or 0.0,
                "memory_used_mb": pf(cols[3]) or 0.0,
                "memory_total_mb": pf(cols[4]) or 0.0,
                "temperature_c": pf(cols[5]) if len(cols) > 5 else None,
                "power_watts": pf(cols[6]) if len(cols) > 6 else None,
                "state": "active"
            })

# AMD Radeon DRM GPUs
if sys_name == "Linux" and os.path.isdir("/sys/class/drm"):
    for card in sorted(os.listdir("/sys/class/drm")):
        if not re.match(r"^card\d+$", card): continue
        dev = f"/sys/class/drm/{card}/device"
        try:
            vendor = open(f"{dev}/vendor").read().strip().lower()
            if vendor != "0x1002": continue
            st_pwr = open(f"{dev}/power/runtime_status").read().strip() if os.path.exists(f"{dev}/power/runtime_status") else "active"
            util = 0.0
            if st_pwr != "suspended" and os.path.exists(f"{dev}/gpu_busy_percent"):
                util = float(open(f"{dev}/gpu_busy_percent").read().strip())
            vused = float(open(f"{dev}/mem_info_vram_used").read().strip()) / (1024*1024) if os.path.exists(f"{dev}/mem_info_vram_used") else 0.0
            vtot = float(open(f"{dev}/mem_info_vram_total").read().strip()) / (1024*1024) if os.path.exists(f"{dev}/mem_info_vram_total") else 0.0
            out["gpus"].append({
                "index": len(out["gpus"]),
                "vendor": "AMD",
                "name": f"AMD Radeon ({card})",
                "utilization_pct": util,
                "memory_used_mb": round(vused, 1),
                "memory_total_mb": round(vtot, 1),
                "temperature_c": None,
                "power_watts": None,
                "state": st_pwr
            })
        except Exception:
            pass

# Slurm sinfo
if shutil.which("sinfo"):
    si = run_cmd(["sinfo", "-N", "-h", "-o", "%N|%P|%T|%C|%m|%G"], timeout=3.0)
    for ln in si.splitlines():
        cols = ln.split("|")
        if len(cols) >= 6:
            cparts = cols[3].split("/")
            alloc = int(cparts[0]) if len(cparts) >= 4 and cparts[0].isdigit() else 0
            total = int(cparts[3]) if len(cparts) >= 4 and cparts[3].isdigit() else 0
            mem_m = int(re.sub(r"\D", "", cols[4]) or "0")
            out["slurm_nodes"].append({
                "name": cols[0].strip(),
                "partition": cols[1].strip().rstrip("*"),
                "state": cols[2].strip(),
                "cpus_alloc": alloc,
                "cpus_total": total,
                "memory_mb": mem_m,
                "gres": cols[5].strip()
            })

# Top 5 CPU processes
ps_out = run_cmd(["ps", "-eo", "pid,user,pcpu,pmem,args", "--sort=-pcpu"]) if sys_name == "Linux" else run_cmd(["ps", "-axro", "pid,user,%cpu,%mem,command"])
for ln in ps_out.splitlines()[1:6]:
    parts = ln.strip().split(None, 4)
    if len(parts) >= 5:
        try:
            out["top_processes"].append({
                "pid": int(parts[0]),
                "user": parts[1],
                "cpu_pct": float(parts[2]),
                "mem_pct": float(parts[3]),
                "command": parts[4][:180]
            })
        except Exception:
            pass

# Active Sunshine / nodedeck-host detection
ps_all = run_cmd(["ps", "-eo", "pid,args"])
for ln in ps_all.splitlines():
    low = ln.lower()
    if ("nodedeck-host" in low or "/sunshine" in low or " sunshine" in low) and "python" not in low and "grep" not in low:
        out["sunshine_running"] = True
        m = re.search(r"(\S+\.conf)", ln)
        if m and os.path.isfile(m.group(1)):
            try:
                for cl in open(m.group(1)):
                    if cl.strip().startswith("port"):
                        p = int(cl.split("=", 1)[1].strip())
                        if p > 0: out["sunshine_port"] = p
            except Exception:
                pass
        break

print(json.dumps(out))
"#;

pub async fn collect_full_metrics(target: &SshTarget) -> Result<FullHostMetrics> {
    let encoded = base64::engine::general_purpose::STANDARD.encode(FULL_METRICS_PY.as_bytes());
    let cmd = format!(
        "python3 -c \"import base64; exec(base64.b64decode('{encoded}').decode())\""
    );
    let (code, stdout, stderr) = run_ssh_command(target, &cmd, None, 10).await?;
    if code == 0 && !stdout.trim().is_empty() {
        let last_line = stdout.lines().rev().find(|l| l.trim().starts_with('{')).unwrap_or(&stdout);
        if let Ok(metrics) = serde_json::from_str::<FullHostMetrics>(last_line) {
            return Ok(metrics);
        }
    }
    // Self-contained UTF-8 Base64 Windows PowerShell metrics probe (~4.8 KB, safely under cmd.exe's 8,191-char limit).
    // Supports NVIDIA (`nvidia-smi`) AND AMD/Intel via 64-bit Registry `qwMemorySize` + live WDDM GPU Performance Counters.
    // NEVER uses `[Console]::In.ReadToEnd()` (prevents zombie powershell.exe/conhost.exe leaks on Windows OpenSSH).
    const COMPACT_WIN_METRICS_PS: &str = r#"$ErrorActionPreference='SilentlyContinue';$ProgressPreference='SilentlyContinue';[Console]::OutputEncoding=[Text.Encoding]::UTF8;$os=gcim Win32_OperatingSystem;$cpu=gcim Win32_Processor|select -First 1;$d=gcim Win32_LogicalDisk -Filter "DeviceID='C:'";$u=if($os.LastBootUpTime){[int]((Get-Date)-$os.LastBootUpTime).TotalSeconds}else{0};$ut=if([int]($u/86400)-gt 0){"$([int]($u/86400))d $([int](($u%86400)/3600))h $([int](($u%3600)/60))m"}else{"$([int](($u%86400)/3600))h $([int](($u%3600)/60))m"};$mt=[math]::Round([double]$os.TotalVisibleMemorySize/1024,1);$mf=[math]::Round([double]$os.FreePhysicalMemory/1024,1);$mu=[math]::Max(0.0,[math]::Round($mt-$mf,1));$dt=if($d -and $d.Size -gt 0){[math]::Round([double]$d.Size/1GB,1)}else{0.0};$df=if($d){[math]::Round([double]$d.FreeSpace/1GB,1)}else{0.0};$du=[math]::Max(0.0,[math]::Round($dt-$df,1));$dp=if($dt -gt 0){[math]::Round($du*100/$dt,1)}else{0.0};$lp=[double]$cpu.LoadPercentage;$g=@();if(gcm nvidia-smi){& nvidia-smi --query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw --format=csv,noheader,nounits 2>$null|%{$p=$_.Split(',');if($p.Count -ge 6){$g+=@{name=$p[0].Trim();utilization_pct=[double]($p[1].Trim()-replace'[^0-9.]','');vram_used_mb=[double]($p[2].Trim()-replace'[^0-9.]','');vram_total_mb=[double]($p[3].Trim()-replace'[^0-9.]','');temperature_c=if($p[4].Trim()-match'^[0-9.]+$'){[double]$p[4].Trim()}else{$null};power_w=if($p[5].Trim()-match'^[0-9.]+$'){[double]$p[5].Trim()}else{$null};sleeping=$false}}}}else{$rg=@{};gp 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*'|?{$_.DriverDesc}|%{$q=$_.'HardwareInformation.qwMemorySize';if($q -gt 0){$rg[$_.DriverDesc.Trim()]=[math]::Round([double]$q/1MB,1)}};$cs=(Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage','\GPU Adapter Memory(*)\Shared Usage','\GPU Engine(*)\Utilization Percentage').CounterSamples|?{$_.CookedValue -gt 0};$dm=@($cs|?{$_.Path-like'*\dedicated usage'}|Sort CookedValue -Desc);$sm=@($cs|?{$_.Path-like'*\shared usage'}|Sort CookedValue -Desc);$um=@{};$cs|?{$_.Path-like'*\utilization percentage'}|%{if($_.InstanceName-match'luid_[^_]+_[^_]+'){$um[$matches[0]]+=$_.CookedValue}};$vs=@(gcim Win32_VideoController|?{$_.PNPDeviceID-like'PCI\*'});if(!$vs.Count){$vs=@(gcim Win32_VideoController|?{$_.Name})};$i=0;foreach($v in $vs){$n=$v.Name.Trim();$t=if($rg[$n]){$rg[$n]}elseif($v.AdapterRAM -gt 0){[math]::Round([double]$v.AdapterRAM/1MB,1)}else{0.0};$uv=0.0;$l='';if($i -lt $dm.Count){$uv=[math]::Round($dm[$i].CookedValue/1MB,1);if($dm[$i].InstanceName-match'luid_[^_]+_[^_]+'){$l=$matches[0]}}elseif($i -lt $sm.Count){$uv=[math]::Round($sm[$i].CookedValue/1MB,1);if($sm[$i].InstanceName-match'luid_[^_]+_[^_]+'){$l=$matches[0]}};if(!$l -and $um.Count){$l=($um.GetEnumerator()|Sort Value -Desc|select -First 1).Key};$gu=if($l -and $um[$l]){[math]::Min(100.0,[math]::Round($um[$l],1))}else{0.0};$g+=@{name=$n;utilization_pct=$gu;vram_used_mb=$uv;vram_total_mb=$t;temperature_c=$null;power_w=$null;sleeping=$false};$i++}};$mb=[math]::Max(1.0,[double]$os.TotalVisibleMemorySize*1024);$pr=@();gps|Sort WorkingSet64 -Desc|select -First 6|%{$pr+=@{command=$_.ProcessName;cpu_pct=0.0;mem_pct=[math]::Round([double]$_.WorkingSet64*100/$mb,1)}};@{os_name=(($os.Caption-replace'Microsoft ','').Trim());kernel="Windows $($os.Version)";arch=$env:PROCESSOR_ARCHITECTURE;uptime_text=$ut;cpu_model=$cpu.Name.Trim();cpu_cores=[Environment]::ProcessorCount;cpu_pct=[math]::Round($lp,1);load_1m=[math]::Round($lp/100*[Environment]::ProcessorCount,2);load_5m=0.0;load_15m=0.0;mem_used_mb=$mu;mem_total_mb=$mt;swap_used_mb=0.0;swap_total_mb=0.0;disk_used_gb=$du;disk_total_gb=$dt;disk_pct=$dp;gpus=$g;slurm_nodes=@();top_processes=$pr;sunshine_running=($null -ne (gps -Name sunshine));sunshine_port=47989}|ConvertTo-Json -Compress -Depth 5"#;
    let ps_b64 = base64::engine::general_purpose::STANDARD.encode(COMPACT_WIN_METRICS_PS.as_bytes());
    let ps_cmd = format!(
        "powershell -NoProfile -NonInteractive -InputFormat None -Command \"iex([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{ps_b64}')))\""
    );
    let (ps_code, ps_out, ps_err) = run_ssh_command(target, &ps_cmd, None, 12).await?;
    if ps_code == 0 && !ps_out.trim().is_empty() {
        let last_line = ps_out.lines().rev().find(|l| l.trim().starts_with('{')).unwrap_or(&ps_out);
        if let Ok(metrics) = serde_json::from_str::<FullHostMetrics>(last_line) {
            return Ok(metrics);
        }
    }
    bail!(
        "SSH metrics failed (code {code}): {}",
        if !stderr.trim().is_empty() { stderr.trim() } else { ps_err.trim() }
    );
}

pub async fn fetch_remote_encoder_status(target: &SshTarget) -> Result<RemoteEncoderStatus> {
    let py = r#"
import glob, json, os, platform, re, shutil, subprocess

home = os.path.expanduser('~')
sys_name = platform.system()
uid_num = os.getuid() if hasattr(os, 'getuid') else 1000
env = os.environ.copy()
env.setdefault('XDG_RUNTIME_DIR', f'/run/user/{uid_num}')
if os.path.exists(f'/run/user/{uid_num}/bus'):
    env.setdefault('DBUS_SESSION_BUS_ADDRESS', f'unix:path=/run/user/{uid_num}/bus')

active_conf = None
try:
    ps = subprocess.run(['ps', '-eo', 'args'], capture_output=True, text=True, timeout=3).stdout
    for ln in ps.splitlines():
        low = ln.lower()
        if ('nodedeck-host' in low or '/sunshine' in low or ' sunshine' in low) and 'python' not in low and 'grep' not in low:
            # Support paths with spaces such as ".../Application Support/NodeDeck/host/host.conf"
            m = re.search(r'(?:nodedeck-host|sunshine)\s+((?:/|~)[^\r\n]+?\.conf)(?:\s|$)', ln)
            if not m:
                m = re.search(r'(\S+\.conf)', ln)
            if m:
                cand = os.path.expanduser(m.group(1).strip().strip('"').strip("'"))
                if os.path.isfile(cand):
                    active_conf = cand
            break
except Exception:
    pass

macos_conf = os.path.join(home, 'Library/Application Support/NodeDeck/host/host.conf')
default_conf = macos_conf if sys_name == 'Darwin' else os.path.join(home, '.config/nodedeck/host.conf')
conf_path = next((p for p in [
    active_conf,
    macos_conf if sys_name == 'Darwin' else None,
    os.path.join(home, '.config/nodedeck/host.conf'),
    os.path.join(home, '.config/nodedeck/host/host.conf'),
    os.path.join(home, '.config/sunshine/sunshine.conf'),
] if p and os.path.isfile(p)), default_conf)

cfg = {}
if os.path.isfile(conf_path):
    for ln in open(conf_path):
        s = ln.strip()
        if not s or s.startswith('#') or '=' not in s: continue
        k, v = [x.strip() for x in s.split('=', 1)]
        cfg[k] = v

session_type = 'quartz' if sys_name == 'Darwin' else os.environ.get('XDG_SESSION_TYPE', '')
if not session_type and shutil.which('loginctl'):
    try:
        out = subprocess.run(['loginctl', 'show-user', os.environ.get('USER', ''), '-p', 'Display', '--value'], capture_output=True, text=True, timeout=2).stdout.strip()
        if out:
            session_type = subprocess.run(['loginctl', 'show-session', out, '-p', 'Type', '--value'], capture_output=True, text=True, timeout=2).stdout.strip()
    except Exception:
        pass
if not session_type:
    session_type = 'wayland' if glob.glob(f'/run/user/{uid_num}/wayland-*') else ('x11' if os.path.exists('/tmp/.X11-unix/X0') else '')

active_enc = ''
enc_warn = ''
if sys_name == 'Darwin':
    host_log = os.path.join(os.path.dirname(conf_path), 'host.log')
    if os.path.isfile(host_log):
        try:
            with open(host_log, errors='ignore') as f:
                lines = f.readlines()[-120:]
            for ln in reversed(lines):
                m = re.search(r'Creating encoder \[([^\]]+)\]', ln) or re.search(r'Found (?:H\.264|HEVC|AV1) encoder:\s*(.+)$', ln)
                if m and not active_enc:
                    active_enc = m.group(1).strip()
                if ('Unable to find display or encoder' in ln or 'No working encoder found' in ln) and not enc_warn:
                    enc_warn = ln.strip()
        except Exception:
            pass
elif shutil.which('journalctl'):
    try:
        j = subprocess.run(['journalctl', '--user', '-u', 'nodedeck-host.service', '-n', '80', '--no-pager'], env=env, capture_output=True, text=True, timeout=3).stdout
        for ln in reversed(j.splitlines()):
            m = re.search(r'Found (?:H\.264|HEVC|AV1) encoder:\s*(.+)$', ln)
            if m and not active_enc:
                active_enc = m.group(1).strip()
            if ('Unable to find display or encoder' in ln or 'No working encoder found' in ln) and not enc_warn:
                enc_warn = ln.strip()
    except Exception:
        pass

render_nodes = sorted(glob.glob('/dev/dri/renderD*'))
vd_flag_path = os.path.join(home, '.config/nodedeck/virtual_desktop_enabled')
vd_disp_path = os.path.join(home, '.config/nodedeck/virtual_display')
virtual_mode = os.path.exists(vd_flag_path)
saved_display = ''
if os.path.isfile(vd_disp_path):
    try:
        saved_display = open(vd_disp_path).read().strip()
    except Exception:
        pass
resolved_display = 'main' if sys_name == 'Darwin' else (saved_display or (':99' if virtual_mode else ':0'))

print(json.dumps({
    'conf_path': conf_path,
    'encoder': cfg.get('encoder', 'auto') or 'auto',
    'capture': cfg.get('capture', 'auto') or 'auto',
    'adapter_name': cfg.get('adapter_name', 'auto') or 'auto',
    'port': int(cfg['port']) if cfg.get('port', '').isdigit() else 47989,
    'session_type': session_type,
    'active_encoder': active_enc,
    'encoder_warning': enc_warn,
    'render_nodes': render_nodes,
    'virtual_mode': virtual_mode,
    'display': resolved_display
}))
"#;
    let b64 = base64::engine::general_purpose::STANDARD.encode(py.as_bytes());
    let cmd = format!("python3 -c \"import base64; exec(base64.b64decode('{b64}').decode())\"");
    let (code, stdout, stderr) = run_ssh_command(target, &cmd, None, 12).await?;
    if code != 0 {
        let detail = if !stderr.trim().is_empty() {
            stderr.trim().to_string()
        } else if !stdout.trim().is_empty() {
            stdout.trim().to_string()
        } else {
            format!("SSH command exited with code {code} (remote host may not have python3 or SSH configured)")
        };
        bail!("Read remote encoder config failed: {detail}");
    }
    let last = stdout.lines().rev().find(|l| l.trim().starts_with('{')).unwrap_or("{}");
    let status: RemoteEncoderStatus = serde_json::from_str(last)?;
    Ok(status)
}

pub async fn reconcile_remote_encoder_profile(
    target: &SshTarget,
    profile: &RemoteEncoderProfile,
) -> Result<RemoteEncoderStatus> {
    let payload = serde_json::json!({
        "encoder": profile.encoder,
        "capture": profile.capture,
        "adapter_name": profile.adapter_name,
        "port": profile.port,
        "virtual_mode": profile.virtual_mode,
        "display": profile.display,
        "password": target.password,
    });
    let payload_b64 = base64::engine::general_purpose::STANDARD.encode(payload.to_string().as_bytes());

    let py = format!(r#"
import base64, glob, json, os, platform, re, shutil, subprocess, time

req = json.loads(base64.b64decode('{payload_b64}').decode())
home = os.path.expanduser('~')
sys_name = platform.system()
uid_num = os.getuid() if hasattr(os, 'getuid') else 1000
env = os.environ.copy()
env.setdefault('XDG_RUNTIME_DIR', f'/run/user/{{uid_num}}')
if os.path.exists(f'/run/user/{{uid_num}}/bus'):
    env.setdefault('DBUS_SESSION_BUS_ADDRESS', f'unix:path=/run/user/{{uid_num}}/bus')

active_conf = None
try:
    ps = subprocess.run(['ps', '-eo', 'args'], capture_output=True, text=True, timeout=3).stdout
    for ln in ps.splitlines():
        low = ln.lower()
        if ('nodedeck-host' in low or '/sunshine' in low or ' sunshine' in low) and 'python' not in low and 'grep' not in low:
            m = re.search(r'(?:nodedeck-host|sunshine)\s+((?:/|~)[^\r\n]+?\.conf)(?:\s|$)', ln)
            if not m:
                m = re.search(r'(\S+\.conf)', ln)
            if m:
                cand = os.path.expanduser(m.group(1).strip().strip('"').strip("'"))
                if os.path.isfile(cand):
                    active_conf = cand
            break
except Exception:
    pass

macos_conf = os.path.join(home, 'Library/Application Support/NodeDeck/host/host.conf')
default_conf = macos_conf if sys_name == 'Darwin' else os.path.join(home, '.config/nodedeck/host.conf')
conf_path = next((p for p in [
    active_conf,
    macos_conf if sys_name == 'Darwin' else None,
    os.path.join(home, '.config/nodedeck/host.conf'),
    os.path.join(home, '.config/nodedeck/host/host.conf'),
    os.path.join(home, '.config/sunshine/sunshine.conf'),
] if p and os.path.isfile(p)), default_conf)

os.makedirs(os.path.dirname(conf_path), exist_ok=True)
cfg = {{}}
if os.path.isfile(conf_path):
    for ln in open(conf_path):
        s = ln.strip()
        if not s or s.startswith('#') or '=' not in s: continue
        k, v = [x.strip() for x in s.split('=', 1)]
        cfg[k] = v

def set_or_pop(k, v):
    if not v or v.lower() == 'auto':
        cfg.pop(k, None)
    else:
        cfg[k] = v

set_or_pop('encoder', req.get('encoder', 'auto'))
set_or_pop('capture', req.get('capture', 'auto'))
set_or_pop('adapter_name', req.get('adapter_name', 'auto'))
if req.get('port'):
    cfg['port'] = str(int(req['port']))

with open(conf_path + '.tmp', 'w') as f:
    for k in sorted(cfg.keys()):
        f.write(f'{{k}} = {{cfg[k]}}\n')
os.replace(conf_path + '.tmp', conf_path)

nd_cfg_dir = os.path.join(home, '.config/nodedeck')
os.makedirs(nd_cfg_dir, exist_ok=True)
vd_flag_path = os.path.join(nd_cfg_dir, 'virtual_desktop_enabled')
vd_disp_path = os.path.join(nd_cfg_dir, 'virtual_display')
want_vm = bool(req.get('virtual_mode', False))
want_disp = str(req.get('display') or (':99' if want_vm else ':0')).strip()
if want_vm:
    with open(vd_flag_path, 'w') as f:
        f.write('1\n')
    with open(vd_disp_path, 'w') as f:
        f.write(want_disp + '\n')
else:
    for p in (vd_flag_path, vd_disp_path):
        try:
            if os.path.exists(p):
                os.remove(p)
        except Exception:
            pass

if shutil.which('systemctl'):
    for svc in ['nodedeck-host.service', 'sunshine.service']:
        r = subprocess.run(['systemctl', '--user', 'restart', svc], env=env, capture_output=True, timeout=10)
        if r.returncode == 0:
            break
    time.sleep(1.2)

active_enc = ''
enc_warn = ''
if shutil.which('journalctl'):
    try:
        j = subprocess.run(['journalctl', '--user', '-u', 'nodedeck-host.service', '-n', '50', '--no-pager'], env=env, capture_output=True, text=True, timeout=3).stdout
        for ln in reversed(j.splitlines()):
            m = re.search(r'Found (?:H\.264|HEVC|AV1) encoder:\s*(.+)$', ln)
            if m and not active_enc:
                active_enc = m.group(1).strip()
            if ('Unable to find display or encoder' in ln or 'No working encoder found' in ln) and not enc_warn:
                enc_warn = ln.strip()
    except Exception:
        pass

print(json.dumps({{
    'conf_path': conf_path,
    'encoder': cfg.get('encoder', 'auto'),
    'capture': cfg.get('capture', 'auto'),
    'adapter_name': cfg.get('adapter_name', 'auto'),
    'port': int(cfg.get('port', '47989')),
    'session_type': '',
    'active_encoder': active_enc,
    'encoder_warning': enc_warn,
    'render_nodes': sorted(glob.glob('/dev/dri/renderD*')),
    'virtual_mode': bool(req.get('virtual_mode', False)),
    'display': req.get('display', ':0')
}}))
"#);
    let b64 = base64::engine::general_purpose::STANDARD.encode(py.as_bytes());
    let cmd = format!("python3 -c \"import base64; exec(base64.b64decode('{b64}').decode())\"");
    let (code, stdout, stderr) = run_ssh_command(target, &cmd, None, 20).await?;
    if code != 0 {
        bail!("Sync remote encoder failed: {}", stderr.trim());
    }
    let last = stdout.lines().rev().find(|l| l.trim().starts_with('{')).unwrap_or("{}");
    Ok(serde_json::from_str(last)?)
}

pub async fn set_privacy_screen(target: &SshTarget, enabled: bool) -> bool {
    let remote_cmd = if enabled {
        "if [ \"$(uname -s 2>/dev/null)\" = \"Linux\" ] && command -v brightnessctl >/dev/null 2>&1; then brightnessctl -s >/dev/null 2>&1 && brightnessctl set 0 >/dev/null 2>&1; else exit 2; fi"
    } else {
        "if [ \"$(uname -s 2>/dev/null)\" = \"Linux\" ] && command -v brightnessctl >/dev/null 2>&1; then brightnessctl -r >/dev/null 2>&1; else exit 2; fi"
    };
    run_ssh_command(target, remote_cmd, None, 6)
        .await
        .map(|(c, _, _)| c == 0)
        .unwrap_or(false)
}

const POSIX_CLIPBOARD_ENV_PREFIX: &str = r#"
export LC_CTYPE=UTF-8 LANG=en_US.UTF-8
if [ "$(uname -s 2>/dev/null)" = "Linux" ]; then
  UID_NUM="$(id -u 2>/dev/null || echo 1000)"
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$UID_NUM}"
  if [ -z "$DISPLAY" ] && [ -z "$WAYLAND_DISPLAY" ]; then
    SYS_ENV="$(systemctl --user show-environment 2>/dev/null || true)"
    if [ -n "$SYS_ENV" ]; then
      D_VAL="$(printf '%s\n' "$SYS_ENV" | sed -n 's/^DISPLAY=//p' | head -n1)"
      W_VAL="$(printf '%s\n' "$SYS_ENV" | sed -n 's/^WAYLAND_DISPLAY=//p' | head -n1)"
      X_VAL="$(printf '%s\n' "$SYS_ENV" | sed -n 's/^XAUTHORITY=//p' | head -n1)"
      [ -n "$D_VAL" ] && export DISPLAY="$D_VAL"
      [ -n "$W_VAL" ] && export WAYLAND_DISPLAY="$W_VAL"
      [ -n "$X_VAL" ] && export XAUTHORITY="$X_VAL"
    fi
  fi
  if [ -z "$WAYLAND_DISPLAY" ] && [ -d "$XDG_RUNTIME_DIR" ]; then
    for ws in "$XDG_RUNTIME_DIR"/wayland-*; do
      case "$ws" in *.lock) continue ;; esac
      if [ -S "$ws" ]; then export WAYLAND_DISPLAY="$(basename "$ws")"; break; fi
    done
  fi
  if [ -z "$DISPLAY" ] && [ -d /tmp/.X11-unix ]; then
    for xs in /tmp/.X11-unix/X99 /tmp/.X11-unix/X0 /tmp/.X11-unix/X*; do
      if [ -S "$xs" ]; then export DISPLAY=":$(basename "$xs" | sed 's/^X//')"; break; fi
    done
  fi
  if [ -z "$XAUTHORITY" ] || [ ! -r "$XAUTHORITY" ]; then
    for xa in "$HOME/.Xauthority" "/run/user/$UID_NUM/gdm/Xauthority" "/run/user/$UID_NUM/xauth_"*; do
      if [ -r "$xa" ]; then export XAUTHORITY="$xa"; break; fi
    done
  fi
fi
"#;

pub async fn push_remote_clipboard(target: &SshTarget, text: &str) -> Result<()> {
    let b64 = base64::engine::general_purpose::STANDARD.encode(text.as_bytes());
    let posix_cmd = format!(
        "{POSIX_CLIPBOARD_ENV_PREFIX}
printf '%s' '{b64}' | base64 -d 2>/dev/null | {{
  if command -v pbcopy >/dev/null 2>&1; then pbcopy
  elif [ -n \"$WAYLAND_DISPLAY\" ] && command -v wl-copy >/dev/null 2>&1; then wl-copy >/dev/null 2>&1
  elif [ -n \"$DISPLAY\" ] && command -v xclip >/dev/null 2>&1; then xclip -i -selection clipboard >/dev/null 2>&1
  elif [ -n \"$DISPLAY\" ] && command -v xsel >/dev/null 2>&1; then xsel --clipboard --input >/dev/null 2>&1
  else exit 127; fi
}}
"
    );
    let (code, _, stderr) = run_ssh_command(target, &posix_cmd, None, 6).await?;
    if code == 0 {
        return Ok(());
    }
    // Fallback for Windows OpenSSH remote host (cmd.exe / PowerShell)
    let ps = format!(
        "$t=[System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('{b64}')); Set-Clipboard -Value $t"
    );
    let win_cmd = format!(
        "powershell -NoProfile -NonInteractive -InputFormat None -EncodedCommand {}",
        encode_ps_utf16le_b64(&ps)
    );
    let (wcode, _, werr) = run_ssh_command(target, &win_cmd, None, 8).await?;
    if wcode == 0 {
        return Ok(());
    }
    bail!(
        "Push clipboard failed: {}",
        if !werr.trim().is_empty() { werr.trim() } else { stderr.trim() }
    );
}

pub async fn pull_remote_clipboard(target: &SshTarget) -> Result<String> {
    let posix_cmd = format!(
        "{POSIX_CLIPBOARD_ENV_PREFIX}
if command -v pbpaste >/dev/null 2>&1; then pbpaste | base64 | tr -d '\\n'
elif [ -n \"$WAYLAND_DISPLAY\" ] && command -v wl-paste >/dev/null 2>&1; then wl-paste --no-newline 2>/dev/null | base64 | tr -d '\\n'
elif [ -n \"$DISPLAY\" ] && command -v xclip >/dev/null 2>&1; then xclip -o -selection clipboard 2>/dev/null | base64 | tr -d '\\n'
elif [ -n \"$DISPLAY\" ] && command -v xsel >/dev/null 2>&1; then xsel --clipboard --output 2>/dev/null | base64 | tr -d '\\n'
else exit 127; fi
"
    );
    let (code, stdout, _) = run_ssh_command(target, &posix_cmd, None, 6).await?;
    if code == 0 {
        let trimmed = stdout.trim();
        if trimmed.is_empty() {
            return Ok(String::new());
        }
        if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(trimmed) {
            return Ok(String::from_utf8_lossy(&bytes).into_owned());
        }
        return Ok(stdout);
    }
    // Fallback for Windows OpenSSH remote host
    let ps = "$t=Get-Clipboard -Raw; if($null -ne $t){[System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([string]$t))}";
    let win_cmd = format!(
        "powershell -NoProfile -NonInteractive -InputFormat None -EncodedCommand {}",
        encode_ps_utf16le_b64(ps)
    );
    let (wcode, wout, _) = run_ssh_command(target, &win_cmd, None, 8).await?;
    if wcode == 0 {
        let trimmed = wout.trim();
        if trimmed.is_empty() {
            return Ok(String::new());
        }
        if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(trimmed) {
            return Ok(String::from_utf8_lossy(&bytes).into_owned());
        }
    }
    Ok(String::new())
}

// ---- Local Filesystem + Cross-OS SFTP/SCP File Transfer (POSIX & Windows OpenSSH) ----

fn is_windows_remote_path(p: &str) -> bool {
    let b = p.trim().as_bytes();
    (b.len() >= 2 && b[0].is_ascii_alphabetic() && b[1] == b':') || p.contains('\\')
}

fn encode_ps_utf16le_b64(script: &str) -> String {
    let mut bytes = Vec::with_capacity(script.len() * 2);
    for unit in script.encode_utf16() {
        bytes.extend_from_slice(&unit.to_le_bytes());
    }
    base64::engine::general_purpose::STANDARD.encode(bytes)
}

fn join_remote_path(dir: &str, name: &str) -> String {
    let d = dir.trim();
    if is_windows_remote_path(d) {
        let sep = if d.contains('\\') { '\\' } else { '/' };
        if d.ends_with('\\') || d.ends_with('/') {
            format!("{d}{name}")
        } else {
            format!("{d}{sep}{name}")
        }
    } else if d.is_empty() || d == "/" {
        format!("/{name}")
    } else if d.ends_with('/') {
        format!("{d}{name}")
    } else {
        format!("{d}/{name}")
    }
}

fn normalize_scp_remote_path(path: &str) -> String {
    if is_windows_remote_path(path) {
        path.replace('\\', "/")
    } else {
        path.to_string()
    }
}

fn build_scp_command(target: &SshTarget) -> Command {
    let mut cmd = Command::new(scp_binary());
    #[cfg(target_os = "windows")]
    cmd.creation_flags(CREATE_NO_WINDOW);
    cmd.args([
        "-r",
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", "UserKnownHostsFile=/dev/null",
        "-o", "LogLevel=ERROR",
        "-o", "ConnectTimeout=10",
    ]);
    #[cfg(not(target_os = "windows"))]
    {
        let mux_dir = format!("/tmp/ndmux-{}", std::env::var("USER").unwrap_or_else(|_| "u".into()));
        let _ = std::fs::create_dir_all(&mux_dir);
        cmd.args([
            "-o",
            "ControlMaster=auto",
            "-o",
            &format!("ControlPath={mux_dir}/%C"),
            "-o",
            "ControlPersist=90",
        ]);
    }

    if !target.password.is_empty() {
        if let Ok(exe) = std::env::current_exe() {
            cmd.env("SSH_ASKPASS", exe);
            cmd.env("SSH_ASKPASS_REQUIRE", "force");
            cmd.env("DISPLAY", "nodedeck:0");
            cmd.env("NODEDECK_ASKPASS_SECRET", &target.password);
        }
    } else {
        cmd.args(["-o", "BatchMode=yes"]);
    }
    if target.port > 0 && target.port != 22 {
        cmd.args(["-P", &target.port.to_string()]);
    }
    if !target.identity_file.is_empty() {
        cmd.args(["-i", &expand_tilde(&target.identity_file)]);
    }
    if !target.proxy_jump.is_empty() {
        cmd.args(["-J", &target.proxy_jump]);
    }
    cmd
}

pub fn local_list_dir(req_path: &str) -> Result<(String, String, Vec<SftpEntry>)> {
    let home_pb = std::env::var_os("NODEDECK_LOCAL_FILES_DIR")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(dirs::home_dir)
        .unwrap_or_else(|| PathBuf::from("."));
    let home_str = home_pb.to_string_lossy().into_owned();
    let trimmed = req_path.trim();

    #[cfg(target_os = "windows")]
    if trimmed == "__DRIVES__" {
        let mut drives = Vec::new();
        for ch in b'A'..=b'Z' {
            let root = format!("{}:\\", ch as char);
            if Path::new(&root).exists() {
                drives.push(SftpEntry {
                    name: root.clone(),
                    path: root,
                    is_dir: true,
                    size: 0,
                    modified: 0,
                });
            }
        }
        return Ok(("__DRIVES__".to_string(), home_str, drives));
    }

    let target_pb = if trimmed.is_empty() || trimmed == "~" {
        home_pb.clone()
    } else if let Some(rest) = trimmed.strip_prefix("~/").or_else(|| trimmed.strip_prefix("~\\")) {
        home_pb.join(rest)
    } else {
        PathBuf::from(trimmed)
    };

    let canonical = std::fs::canonicalize(&target_pb).unwrap_or(target_pb);
    let mut cwd_str = canonical.to_string_lossy().into_owned();
    // Strip Windows extended-length prefix \\?\ for clean UI display & scp compatibility
    if let Some(stripped) = cwd_str.strip_prefix(r"\\?\") {
        cwd_str = stripped.to_string();
    }

    let mut entries = Vec::new();
    let read_dir = std::fs::read_dir(&cwd_str)
        .with_context(|| format!("读取本地目录失败: {cwd_str}"))?;
    for item in read_dir.flatten() {
        let name = item.file_name().to_string_lossy().into_owned();
        if name == ".DS_Store" || name == "desktop.ini" || name == "NTUSER.DAT" {
            continue;
        }
        let Ok(meta) = item.metadata() else {
            continue;
        };
        let is_dir = meta.is_dir();
        let size = if is_dir { 0 } else { meta.len() };
        let modified = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        let mut full = item.path().to_string_lossy().into_owned();
        if let Some(stripped) = full.strip_prefix(r"\\?\") {
            full = stripped.to_string();
        }
        entries.push(SftpEntry {
            name,
            path: full,
            is_dir,
            size,
            modified,
        });
    }
    entries.sort_by(|a, b| {
        b.is_dir
            .cmp(&a.is_dir)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    Ok((cwd_str, home_str, entries))
}

pub fn local_mkdir(path: &str) -> Result<()> {
    let p = path.trim();
    if p.is_empty() {
        bail!("目录路径不能为空");
    }
    std::fs::create_dir_all(p).with_context(|| format!("创建本地文件夹失败: {p}"))?;
    Ok(())
}

pub fn local_delete(path: &str) -> Result<()> {
    let p = Path::new(path.trim());
    if !p.exists() {
        return Ok(());
    }
    if p.is_dir() {
        std::fs::remove_dir_all(p).with_context(|| format!("删除本地文件夹失败: {}", p.display()))?;
    } else {
        std::fs::remove_file(p).with_context(|| format!("删除本地文件失败: {}", p.display()))?;
    }
    Ok(())
}

pub async fn sftp_list_dir(target: &SshTarget, remote_path: &str) -> Result<(String, Vec<SftpEntry>)> {
    let req = if remote_path.trim().is_empty() { "~" } else { remote_path.trim() };
    let p_b64 = base64::engine::general_purpose::STANDARD.encode(req.as_bytes());

    if !is_windows_remote_path(req) {
        let py = format!(r#"
import base64, json, os, stat
req = base64.b64decode('{p_b64}').decode('utf-8')
target = os.path.abspath(os.path.expanduser(req or '~'))
items = []
for name in sorted(os.listdir(target), key=lambda x: x.lower()):
    full = os.path.join(target, name)
    try:
        st = os.stat(full)
        is_d = stat.S_ISDIR(st.st_mode)
        items.append({{
            'name': name,
            'path': full,
            'is_dir': is_d,
            'size': 0 if is_d else int(st.st_size),
            'modified': int(st.st_mtime)
        }})
    except Exception:
        pass
items.sort(key=lambda x: (not x['is_dir'], x['name'].lower()))
print(json.dumps({{'cwd': target, 'entries': items}}, ensure_ascii=False))
"#);
        let b64 = base64::engine::general_purpose::STANDARD.encode(py.as_bytes());
        let cmd = format!("python3 -c \"import base64; exec(base64.b64decode('{b64}').decode())\"");
        let (code, stdout, _) = run_ssh_command(target, &cmd, None, 12).await?;
        if code == 0 {
            if let Some(last) = stdout.lines().rev().find(|l| l.trim().starts_with('{')) {
                if let Ok(v) = serde_json::from_str::<serde_json::Value>(last) {
                    let cwd = v.get("cwd").and_then(|x| x.as_str()).unwrap_or(req).to_string();
                    let entries: Vec<SftpEntry> =
                        serde_json::from_value(v.get("entries").cloned().unwrap_or_default())
                            .unwrap_or_default();
                    return Ok((cwd, entries));
                }
            }
        }
    }

    // PowerShell fallback for Windows OpenSSH remote hosts (e.g. Windows without python3)
    let ps = format!(
        "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8\n\
         $req = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{p_b64}'))\n\
         if ([string]::IsNullOrWhiteSpace($req) -or $req -eq '~') {{ $target = $HOME }} else {{ $target = $req }}\n\
         $resolved = (Resolve-Path -LiteralPath $target -ErrorAction Stop).Path\n\
         $items = @()\n\
         Get-ChildItem -LiteralPath $resolved -Force -ErrorAction SilentlyContinue | ForEach-Object {{\n\
           $isDir = $_.PSIsContainer\n\
           $epoch = [int64]($_.LastWriteTimeUtc - [datetime]'1970-01-01T00:00:00Z').TotalSeconds\n\
           $sz = if ($isDir) {{ 0 }} else {{ [int64]$_.Length }}\n\
           $items += [ordered]@{{ name=$_.Name; path=$_.FullName; is_dir=$isDir; size=$sz; modified=$epoch }}\n\
         }}\n\
         $items = @($items | Sort-Object @{{Expression={{-not $_.is_dir}}}}, @{{Expression={{$_.name.ToLower()}}}})\n\
         @{{ cwd=$resolved; entries=$items }} | ConvertTo-Json -Depth 4 -Compress"
    );
    let enc = encode_ps_utf16le_b64(&ps);
    let cmd = format!("powershell -NoProfile -NonInteractive -EncodedCommand {enc}");
    let (code, stdout, stderr) = run_ssh_command(target, &cmd, None, 15).await?;
    if code != 0 {
        bail!("读取远端目录失败: {}", stderr.trim());
    }
    let last = stdout.lines().rev().find(|l| l.trim().starts_with('{')).unwrap_or("{}");
    let v: serde_json::Value = serde_json::from_str(last)?;
    let cwd = v.get("cwd").and_then(|x| x.as_str()).unwrap_or(req).to_string();
    let entries: Vec<SftpEntry> = serde_json::from_value(v.get("entries").cloned().unwrap_or_default())?;
    Ok((cwd, entries))
}

pub async fn sftp_mkdir(target: &SshTarget, remote_path: &str) -> Result<()> {
    let p_b64 = base64::engine::general_purpose::STANDARD.encode(remote_path.as_bytes());
    if !is_windows_remote_path(remote_path) {
        let cmd = format!("python3 -c \"import base64,os; os.makedirs(os.path.expanduser(base64.b64decode('{p_b64}').decode()), exist_ok=True)\"");
        let (code, _, _) = run_ssh_command(target, &cmd, None, 10).await?;
        if code == 0 {
            return Ok(());
        }
    }
    let ps = format!("$p = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{p_b64}')); New-Item -ItemType Directory -Force -Path $p | Out-Null");
    let enc = encode_ps_utf16le_b64(&ps);
    let (code, _, stderr) = run_ssh_command(target, &format!("powershell -NoProfile -NonInteractive -EncodedCommand {enc}"), None, 12).await?;
    if code != 0 {
        bail!("mkdir failed: {}", stderr.trim());
    }
    Ok(())
}

pub async fn sftp_delete(target: &SshTarget, remote_path: &str) -> Result<()> {
    let p_b64 = base64::engine::general_purpose::STANDARD.encode(remote_path.as_bytes());
    if !is_windows_remote_path(remote_path) {
        let cmd = format!("python3 -c \"import base64,os,shutil; p=os.path.expanduser(base64.b64decode('{p_b64}').decode()); shutil.rmtree(p) if os.path.isdir(p) else os.remove(p)\"");
        let (code, _, _) = run_ssh_command(target, &cmd, None, 12).await?;
        if code == 0 {
            return Ok(());
        }
    }
    let ps = format!("$p = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{p_b64}')); Remove-Item -LiteralPath $p -Recurse -Force");
    let enc = encode_ps_utf16le_b64(&ps);
    let (code, _, stderr) = run_ssh_command(target, &format!("powershell -NoProfile -NonInteractive -EncodedCommand {enc}"), None, 15).await?;
    if code != 0 {
        bail!("delete failed: {}", stderr.trim());
    }
    Ok(())
}

fn posix_shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

pub async fn stream_upload_single_file<F>(
    target: &SshTarget,
    local_file: &Path,
    remote_dest_path: &str,
    is_windows_remote: bool,
    cancel_flag: &std::sync::Arc<std::sync::atomic::AtomicBool>,
    child_pid: &std::sync::Arc<std::sync::Mutex<Option<u32>>>,
    mut on_bytes: F,
) -> Result<u64>
where
    F: FnMut(u64),
{
    use std::io::Read;
    use std::sync::atomic::Ordering;
    use tokio::io::AsyncWriteExt;

    if cancel_flag.load(Ordering::SeqCst) {
        bail!("Cancelled");
    }
    let file_size = std::fs::metadata(local_file)?.len();
    let mut file = std::fs::File::open(local_file)?;

    let mut cmd = Command::new(ssh_binary());
    configure_ssh_cmd(&mut cmd, target, 10);
    cmd.arg("-T");
    cmd.arg(ssh_destination(target));

    if is_windows_remote {
        let p_b64 = base64::engine::general_purpose::STANDARD.encode(remote_dest_path.as_bytes());
        let ps = format!(
            "$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';\
             $dst=[System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{p_b64}'));\
             $tmp=$dst+'.ndpart';$rem=[int64]{file_size};\
             $fs=[System.IO.File]::Create($tmp);\
             try {{ $inp=[Console]::OpenStandardInput();[Console]::Out.WriteLine('ND_READY');[Console]::Out.Flush();$buf=New-Object byte[] 65536;\
               while ($rem -gt 0) {{ $want=[int][Math]::Min([int64]$buf.Length,$rem);$n=$inp.Read($buf,0,$want);if ($n -le 0) {{ break }};$fs.Write($buf,0,$n);$rem-=$n }} \
             }} finally {{ $fs.Dispose() }};\
             if ($rem -ne 0) {{ Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; throw 'Incomplete upload' }};\
             if (Test-Path -LiteralPath $dst) {{ Remove-Item -LiteralPath $dst -Force }};\
             Move-Item -LiteralPath $tmp -Destination $dst -Force"
        );
        let enc = encode_ps_utf16le_b64(&ps);
        cmd.arg(format!("powershell -NoProfile -NonInteractive -EncodedCommand {enc}"));
    } else {
        let tmp_remote = format!("{remote_dest_path}.ndpart");
        cmd.arg(format!(
            "printf 'ND_READY\\n' && cat > {} && mv -f {} {}",
            posix_shell_quote(&tmp_remote),
            posix_shell_quote(&tmp_remote),
            posix_shell_quote(remote_dest_path)
        ));
    }

    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd.spawn()?;
    if let Ok(mut g) = child_pid.lock() {
        *g = child.id();
    }

    if let Some(mut stdout) = child.stdout.take() {
        use tokio::io::AsyncReadExt;
        let mut ready_buf = Vec::new();
        let mut tmp = [0u8; 256];
        while !ready_buf.windows(8).any(|w| w == b"ND_READY") {
            if cancel_flag.load(Ordering::SeqCst) {
                let _ = child.kill().await;
                if let Ok(mut g) = child_pid.lock() { *g = None; }
                bail!("Cancelled");
            }
            let n = tokio::time::timeout(Duration::from_secs(15), stdout.read(&mut tmp))
                .await
                .map_err(|_| anyhow::anyhow!("等待远端传输就绪超时"))??;
            if n == 0 {
                break;
            }
            ready_buf.extend_from_slice(&tmp[..n]);
            if ready_buf.len() > 4096 {
                break;
            }
        }
    }

    let mut stdin = child
        .stdin
        .take()
        .ok_or_else(|| anyhow::anyhow!("Failed to open SSH stdin pipe"))?;

    let mut sent: u64 = 0;
    let mut buf = vec![0u8; 32 * 1024];
    let mut last_report = std::time::Instant::now() - Duration::from_secs(1);
    while sent < file_size {
        if cancel_flag.load(Ordering::SeqCst) {
            let _ = child.kill().await;
            if let Ok(mut g) = child_pid.lock() { *g = None; }
            bail!("Cancelled");
        }
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        stdin.write_all(&buf[..n]).await?;
        sent += n as u64;
        if last_report.elapsed() >= Duration::from_millis(80) || sent >= file_size {
            last_report = std::time::Instant::now();
            on_bytes(sent);
        }
    }
    let _ = stdin.shutdown().await;
    drop(stdin);

    let out = child.wait_with_output().await?;
    if let Ok(mut g) = child_pid.lock() {
        *g = None;
    }
    if cancel_flag.load(Ordering::SeqCst) {
        bail!("Cancelled");
    }
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        bail!("{}", if err.is_empty() { "SSH 上传失败".into() } else { err });
    }
    on_bytes(file_size);
    Ok(file_size)
}

pub async fn stream_download_single_file<F>(
    target: &SshTarget,
    remote_file_path: &str,
    local_dest: &Path,
    is_windows_remote: bool,
    cancel_flag: &std::sync::Arc<std::sync::atomic::AtomicBool>,
    child_pid: &std::sync::Arc<std::sync::Mutex<Option<u32>>>,
    mut on_bytes: F,
) -> Result<u64>
where
    F: FnMut(u64),
{
    use std::io::Write;
    use std::sync::atomic::Ordering;
    use tokio::io::AsyncReadExt;

    if cancel_flag.load(Ordering::SeqCst) {
        bail!("Cancelled");
    }
    let part_path = local_dest.with_extension(format!("ndpart-{}", rand::random::<u32>()));
    let mut out_file = std::fs::File::create(&part_path)?;

    let mut cmd = Command::new(ssh_binary());
    configure_ssh_cmd(&mut cmd, target, 10);
    cmd.arg("-T");
    cmd.arg(ssh_destination(target));

    if is_windows_remote {
        let p_b64 = base64::engine::general_purpose::STANDARD.encode(remote_file_path.as_bytes());
        let ps = format!(
            "$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';\
             $src=[System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('{p_b64}'));\
             $fs=[System.IO.File]::OpenRead($src);\
             try {{ $fs.CopyTo([Console]::OpenStandardOutput()) }} finally {{ $fs.Dispose() }}"
        );
        let enc = encode_ps_utf16le_b64(&ps);
        cmd.arg(format!("powershell -NoProfile -NonInteractive -EncodedCommand {enc}"));
    } else {
        cmd.arg(format!("cat {}", posix_shell_quote(remote_file_path)));
    }

    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd.spawn()?;
    if let Ok(mut g) = child_pid.lock() {
        *g = child.id();
    }

    let mut stdout = child
        .stdout
        .take()
        .ok_or_else(|| anyhow::anyhow!("Failed to open SSH stdout pipe"))?;

    let mut received: u64 = 0;
    let mut buf = vec![0u8; 64 * 1024];
    let mut last_report = std::time::Instant::now() - Duration::from_secs(1);
    loop {
        if cancel_flag.load(Ordering::SeqCst) {
            let _ = child.kill().await;
            drop(out_file);
            let _ = std::fs::remove_file(&part_path);
            if let Ok(mut g) = child_pid.lock() { *g = None; }
            bail!("Cancelled");
        }
        let n = stdout.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        out_file.write_all(&buf[..n])?;
        received += n as u64;
        if last_report.elapsed() >= Duration::from_millis(80) {
            last_report = std::time::Instant::now();
            on_bytes(received);
        }
    }
    drop(out_file);

    let out = child.wait_with_output().await?;
    if let Ok(mut g) = child_pid.lock() {
        *g = None;
    }
    if cancel_flag.load(Ordering::SeqCst) {
        let _ = std::fs::remove_file(&part_path);
        bail!("Cancelled");
    }
    if !out.status.success() {
        let _ = std::fs::remove_file(&part_path);
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        bail!("{}", if err.is_empty() { "SSH 下载失败".into() } else { err });
    }
    if local_dest.exists() {
        let _ = std::fs::remove_file(local_dest);
    }
    std::fs::rename(&part_path, local_dest)?;
    on_bytes(received);
    Ok(received)
}

pub async fn scp_upload_cancellable(
    target: &SshTarget,
    local_path: &str,
    remote_dir: &str,
    final_name: &str,
    cancel_flag: &std::sync::Arc<std::sync::atomic::AtomicBool>,
    child_pid: &std::sync::Arc<std::sync::Mutex<Option<u32>>>,
) -> Result<String> {
    use std::sync::atomic::Ordering;
    let src = Path::new(local_path.trim());
    let orig_name = src.file_name().and_then(|s| s.to_str()).unwrap_or(final_name);
    let remote_target = if final_name == orig_name {
        normalize_scp_remote_path(remote_dir)
    } else {
        normalize_scp_remote_path(&join_remote_path(remote_dir, final_name))
    };
    let mut cmd = build_scp_command(target);
    cmd.arg(src);
    cmd.arg(format!("{}:{remote_target}", ssh_destination(target)));
    cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::piped());
    let child = cmd.spawn()?;
    if let Ok(mut g) = child_pid.lock() { *g = child.id(); }
    let out = child.wait_with_output().await?;
    if let Ok(mut g) = child_pid.lock() { *g = None; }
    if cancel_flag.load(Ordering::SeqCst) {
        bail!("Cancelled");
    }
    if !out.status.success() {
        bail!("上传失败: {}", String::from_utf8_lossy(&out.stderr).trim());
    }
    Ok(join_remote_path(remote_dir, final_name))
}

pub async fn scp_download_cancellable(
    target: &SshTarget,
    remote_path: &str,
    local_dir: &Path,
    final_name: &str,
    cancel_flag: &std::sync::Arc<std::sync::atomic::AtomicBool>,
    child_pid: &std::sync::Arc<std::sync::Mutex<Option<u32>>>,
) -> Result<PathBuf> {
    use std::sync::atomic::Ordering;
    let orig_name = remote_path
        .trim()
        .trim_end_matches(|c| c == '/' || c == '\\')
        .rsplit(|c| c == '/' || c == '\\')
        .next()
        .unwrap_or(final_name);
    let local_dst = local_dir.join(final_name);
    let scp_target = if final_name == orig_name {
        local_dir.to_path_buf()
    } else {
        local_dst.clone()
    };
    let mut cmd = build_scp_command(target);
    cmd.arg(format!("{}:{}", ssh_destination(target), normalize_scp_remote_path(remote_path)));
    cmd.arg(&scp_target);
    cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::piped());
    let child = cmd.spawn()?;
    if let Ok(mut g) = child_pid.lock() { *g = child.id(); }
    let out = child.wait_with_output().await?;
    if let Ok(mut g) = child_pid.lock() { *g = None; }
    if cancel_flag.load(Ordering::SeqCst) {
        let _ = std::fs::remove_dir_all(&local_dst);
        bail!("Cancelled");
    }
    if !out.status.success() {
        bail!("下载失败: {}", String::from_utf8_lossy(&out.stderr).trim());
    }
    Ok(local_dst)
}

// ---- Desktop Launchers (Terminal, VS Code Remote-SSH, File Manager / Explorer) ----

pub fn open_ssh_terminal(target: &SshTarget) -> Result<()> {
    let dest = ssh_destination(target);
    let mut ssh_args = vec!["ssh".to_string()];
    if target.port > 0 && target.port != 22 {
        ssh_args.push("-p".into());
        ssh_args.push(target.port.to_string());
    }
    if !target.identity_file.is_empty() {
        ssh_args.push("-i".into());
        ssh_args.push(expand_tilde(&target.identity_file));
    }
    if !target.proxy_jump.is_empty() {
        ssh_args.push("-J".into());
        ssh_args.push(target.proxy_jump.clone());
    }
    ssh_args.push(dest);

    #[cfg(target_os = "windows")]
    {
        // Prefer Windows Terminal (`wt.exe`), fall back to PowerShell / cmd
        if std::process::Command::new("wt.exe")
            .arg("new-tab")
            .args(&ssh_args)
            .spawn()
            .is_ok()
        {
            return Ok(());
        }
        let joined = ssh_args.join(" ");
        std::process::Command::new("cmd.exe")
            .args(["/C", "start", "NodeDeck SSH", "cmd.exe", "/K", &joined])
            .spawn()
            .context("launch Windows terminal")?;
        return Ok(());
    }

    #[cfg(target_os = "macos")]
    {
        let shell_quote = |s: &str| format!("'{}'", s.replace('\'', "'\\''"));
        let cmd_str = ssh_args
            .iter()
            .map(|a| shell_quote(a))
            .collect::<Vec<_>>()
            .join(" ");
        let apple_escaped = cmd_str.replace('\\', "\\\\").replace('"', "\\\"");
        let script = format!(
            "tell application \"Terminal\"\n  activate\n  do script \"{apple_escaped}\"\nend tell"
        );
        std::process::Command::new("/usr/bin/osascript")
            .args(["-e", &script])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .context("launch macOS Terminal.app via osascript")?;
        return Ok(());
    }

    #[cfg(target_os = "linux")]
    {
        // Note: on Ubuntu 25.04+ / GNOME 47+, `/usr/bin/x-terminal-emulator` points to `ptyxis`,
        // which rejects `-e` and requires `--new-window -- <cmd...>`. Check ptyxis & modern terminals first.
        let xte_is_ptyxis = std::fs::canonicalize("/usr/bin/x-terminal-emulator")
            .ok()
            .and_then(|p| p.file_name().map(|n| n.to_string_lossy().to_lowercase()))
            .map(|n| n.contains("ptyxis"))
            .unwrap_or(false);

        let mut candidates: Vec<(&str, &[&str])> = vec![
            ("ptyxis", &["--new-window", "--"]),
            ("gnome-terminal", &["--"]),
            ("konsole", &["-e"]),
            ("xfce4-terminal", &["-e"]),
            ("alacritty", &["-e"]),
            ("kitty", &[]),
        ];
        if !xte_is_ptyxis {
            candidates.push(("x-terminal-emulator", &["-e"]));
        }
        candidates.push(("xterm", &["-e"]));

        for (term, prefix) in candidates {
            let mut cmd = std::process::Command::new(term);
            cmd.args(prefix)
                .args(&ssh_args)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            if cmd.spawn().is_ok() {
                return Ok(());
            }
        }
        bail!("No supported terminal emulator found (tried ptyxis, gnome-terminal, konsole, xfce4-terminal, alacritty, kitty, x-terminal-emulator, xterm)")
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        let _ = ssh_args;
        bail!("Launching a local system terminal is not supported on mobile devices")
    }
}

pub fn open_vscode_remote(alias: &str, remote_path: &str) -> Result<()> {
    let target_arg = format!("ssh-remote+{alias}");
    let path = if remote_path.trim().is_empty() {
        "/home"
    } else {
        remote_path.trim()
    };
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        let mut cmd = std::process::Command::new("cmd.exe");
        cmd.creation_flags(CREATE_NO_WINDOW);
        cmd.args(["/C", "code", "--remote", &target_arg, path])
            .spawn()
            .context("launch VS Code Remote-SSH (ensure `code` is in PATH)")?;
        return Ok(());
    }
    #[cfg(target_os = "macos")]
    {
        let mut cands = vec![
            PathBuf::from("/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"),
            PathBuf::from("/opt/homebrew/bin/code"),
            PathBuf::from("/usr/local/bin/code"),
        ];
        if let Some(home) = dirs::home_dir() {
            cands.insert(
                1,
                home.join("Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"),
            );
        }
        if let Some(code_bin) = cands.into_iter().find(|p| p.is_file()) {
            std::process::Command::new(code_bin)
                .args(["--remote", &target_arg, path])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .context("launch VS Code CLI")?;
            return Ok(());
        }
        if std::process::Command::new("code")
            .args(["--remote", &target_arg, path])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .is_ok()
        {
            return Ok(());
        }
        std::process::Command::new("/usr/bin/open")
            .args(["-b", "com.microsoft.VSCode", "--args", "--remote", &target_arg, path])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .context("launch VS Code via open -b com.microsoft.VSCode")?;
        return Ok(());
    }
    #[cfg(target_os = "linux")]
    {
        std::process::Command::new("code")
            .args(["--remote", &target_arg, path])
            .spawn()
            .context("launch VS Code Remote-SSH (ensure `code` is in PATH)")?;
        Ok(())
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        let _ = (target_arg, path);
        bail!("Launching VS Code Remote-SSH is not supported on mobile devices")
    }
}

pub fn open_url_in_browser(url: &str) -> Result<()> {
    let trimmed = url.trim();
    if trimmed.is_empty() {
        bail!("URL cannot be empty");
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        let mut cmd = std::process::Command::new("cmd.exe");
        cmd.creation_flags(CREATE_NO_WINDOW);
        cmd.args(["/C", "start", "", trimmed])
            .spawn()
            .context("open URL in browser")?;
        return Ok(());
    }
    #[cfg(target_os = "macos")]
    {
        let status = std::process::Command::new("/usr/bin/open")
            .arg(trimmed)
            .status()
            .context("open URL on macOS")?;
        if !status.success() {
            bail!("No system handler registered for URL: {trimmed}");
        }
        return Ok(());
    }
    #[cfg(target_os = "linux")]
    {
        std::process::Command::new("xdg-open")
            .arg(trimmed)
            .spawn()
            .context("open URL via xdg-open")?;
        Ok(())
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        bail!("Opening URLs via engine is not supported on mobile devices; use the native app launcher")
    }
}

pub fn open_explorer_path(path: &str) -> Result<()> {
    let expanded = expand_tilde(path.trim());
    if expanded.is_empty() {
        bail!("Folder path cannot be empty");
    }
    if !std::path::Path::new(&expanded).exists() {
        bail!("Path does not exist: {expanded}");
    }
    #[cfg(target_os = "windows")]
    {
        std::process::Command::new("explorer.exe")
            .arg(&expanded)
            .spawn()
            .context("open path in Windows Explorer")?;
        return Ok(());
    }
    #[cfg(target_os = "macos")]
    {
        let status = std::process::Command::new("/usr/bin/open")
            .arg(&expanded)
            .status()
            .context("open path in Finder")?;
        if !status.success() {
            bail!("Failed to open path in Finder: {expanded}");
        }
        return Ok(());
    }
    #[cfg(target_os = "linux")]
    {
        std::process::Command::new("xdg-open")
            .arg(&expanded)
            .spawn()
            .context("open path via xdg-open")?;
        Ok(())
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        bail!("Opening system file explorer is not supported on mobile devices")
    }
}

pub fn open_ssh_config_in_editor() -> Result<String> {
    let home = dirs::home_dir().ok_or_else(|| anyhow!("Unable to resolve home directory"))?;
    let ssh_dir = home.join(".ssh");
    std::fs::create_dir_all(&ssh_dir).context("create ~/.ssh directory")?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&ssh_dir, std::fs::Permissions::from_mode(0o700));
    }
    let cfg_path = ssh_dir.join("config");
    if !cfg_path.exists() {
        std::fs::write(&cfg_path, "# Managed by NodeDeck\n").context("create ~/.ssh/config")?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&cfg_path, std::fs::Permissions::from_mode(0o600));
        }
    }
    let cfg_str = cfg_path.to_string_lossy().into_owned();
    #[cfg(target_os = "macos")]
    {
        std::process::Command::new("/usr/bin/open")
            .args(["-t", &cfg_str])
            .spawn()
            .context("open ~/.ssh/config in macOS text editor")?;
    }
    #[cfg(target_os = "windows")]
    {
        std::process::Command::new("notepad.exe")
            .arg(&cfg_str)
            .spawn()
            .context("open ~/.ssh/config in notepad.exe")?;
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        std::process::Command::new("xdg-open")
            .arg(&cfg_str)
            .spawn()
            .context("open ~/.ssh/config via xdg-open")?;
    }
    Ok(cfg_str)
}

// ---- SSH Port Forward Supervisor (-L / -R / -D) ----

#[derive(Default, Clone)]
pub struct PortForwardSupervisor {
    children: Arc<Mutex<HashMap<String, std::process::Child>>>,
}

impl PortForwardSupervisor {
    pub fn active_ids(&self) -> Vec<String> {
        let mut guard = self.children.lock().unwrap();
        guard.retain(|_, child| matches!(child.try_wait(), Ok(None)));
        guard.keys().cloned().collect()
    }

    pub fn is_active(&self, id: &str) -> bool {
        let mut guard = self.children.lock().unwrap();
        if let Some(child) = guard.get_mut(id) {
            if matches!(child.try_wait(), Ok(None)) {
                return true;
            }
            guard.remove(id);
        }
        false
    }

    pub fn start(&self, rule: &PortForwardRule, target: &SshTarget) -> Result<()> {
        self.stop(&rule.id);
        let mut cmd = std::process::Command::new(ssh_binary());
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }
        cmd.args([
            "-N",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ControlMaster=no",
            "-o", "ServerAliveInterval=20",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "UserKnownHostsFile=/dev/null",
        ]);
        if !target.password.is_empty() {
            if let Ok(exe) = std::env::current_exe() {
                cmd.env("SSH_ASKPASS", exe);
                cmd.env("SSH_ASKPASS_REQUIRE", "force");
                cmd.env("DISPLAY", "nodedeck:0");
                cmd.env("NODEDECK_ASKPASS_SECRET", &target.password);
            }
        } else {
            cmd.args(["-o", "BatchMode=yes"]);
        }
        if target.port > 0 && target.port != 22 {
            cmd.args(["-p", &target.port.to_string()]);
        }
        if !target.identity_file.is_empty() {
            cmd.args(["-i", &expand_tilde(&target.identity_file)]);
        }
        if !target.proxy_jump.is_empty() {
            cmd.args(["-J", &target.proxy_jump]);
        }

        let rhost = if rule.remote_host.is_empty() { "127.0.0.1" } else { &rule.remote_host };
        match rule.direction.as_str() {
            "remote" => {
                cmd.args(["-R", &format!("{rhost}:{}:127.0.0.1:{}", rule.remote_port, rule.local_port)]);
            }
            "socks" => {
                cmd.args(["-D", &format!("127.0.0.1:{}", rule.local_port)]);
            }
            _ => {
                cmd.args(["-L", &format!("127.0.0.1:{}:{rhost}:{}", rule.local_port, rule.remote_port)]);
            }
        }
        cmd.arg(ssh_destination(target))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());

        let child = cmd.spawn().context("start SSH port forward")?;
        self.children.lock().unwrap().insert(rule.id.clone(), child);
        Ok(())
    }

    pub fn stop(&self, id: &str) {
        if let Some(child) = self.children.lock().unwrap().remove(id) {
            stop_forward_child(child);
        }
    }

    pub fn stop_all(&self) {
        let kids: Vec<std::process::Child> = self
            .children
            .lock()
            .unwrap()
            .drain()
            .map(|(_, c)| c)
            .collect();
        for child in kids {
            stop_forward_child(child);
        }
    }
}

fn stop_forward_child(mut child: std::process::Child) {
    let pid = child.id();
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        let _ = std::process::Command::new("taskkill")
            .args(["/F", "/T", "/PID", &pid.to_string()])
            .creation_flags(CREATE_NO_WINDOW)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        let _ = child.kill();
        let _ = child.wait();
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = std::process::Command::new("kill")
            .args(["-TERM", &pid.to_string()])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        for _ in 0..6 {
            if !matches!(child.try_wait(), Ok(None)) {
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        let _ = child.kill();
        let _ = child.wait();
    }
}

// ---- Native Local OS Clipboard Helpers (Windows Win32 / Linux X11+Wayland / macOS) ----

#[cfg(target_os = "windows")]
pub fn clipboard_sequence_number() -> Option<u32> {
    use windows_sys::Win32::System::DataExchange::GetClipboardSequenceNumber;
    Some(unsafe { GetClipboardSequenceNumber() })
}

#[cfg(not(target_os = "windows"))]
pub fn clipboard_sequence_number() -> Option<u32> {
    None
}

#[cfg(target_os = "windows")]
pub fn get_windows_clipboard_text() -> Option<String> {
    use windows_sys::Win32::System::DataExchange::{CloseClipboard, GetClipboardData, OpenClipboard};
    use windows_sys::Win32::System::Memory::{GlobalLock, GlobalUnlock};
    const CF_UNICODETEXT: u32 = 13;
    const MAX_UTF16_UNITS: usize = 262_144;
    unsafe {
        let mut opened = false;
        for _ in 0..3 {
            if OpenClipboard(std::ptr::null_mut()) != 0 {
                opened = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(8));
        }
        if !opened {
            return None;
        }
        let h = GetClipboardData(CF_UNICODETEXT);
        if h.is_null() {
            CloseClipboard();
            return None;
        }
        let ptr = GlobalLock(h) as *const u16;
        let res = if !ptr.is_null() {
            let mut len = 0usize;
            while len < MAX_UTF16_UNITS && *ptr.add(len) != 0 {
                len += 1;
            }
            let slice = std::slice::from_raw_parts(ptr, len);
            let s = String::from_utf16_lossy(slice);
            GlobalUnlock(h);
            Some(s)
        } else {
            None
        };
        CloseClipboard();
        res
    }
}

#[cfg(target_os = "windows")]
pub fn set_local_clipboard_text_checked(text: &str) -> bool {
    use windows_sys::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData};
    use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
    const CF_UNICODETEXT: u32 = 13;
    let wide: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let bytes = wide.len() * 2;
    unsafe {
        let mut opened = false;
        for _ in 0..3 {
            if OpenClipboard(std::ptr::null_mut()) != 0 {
                opened = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(8));
        }
        if !opened {
            return false;
        }
        EmptyClipboard();
        let h = GlobalAlloc(GMEM_MOVEABLE, bytes);
        let mut ok = false;
        if !h.is_null() {
            let ptr = GlobalLock(h) as *mut u16;
            if !ptr.is_null() {
                std::ptr::copy_nonoverlapping(wide.as_ptr(), ptr, wide.len());
                GlobalUnlock(h);
                ok = !SetClipboardData(CF_UNICODETEXT, h).is_null();
            }
        }
        CloseClipboard();
        ok
    }
}

#[cfg(target_os = "linux")]
fn detect_linux_clipboard_env() -> Vec<(String, String)> {
    let mut env_pairs: Vec<(String, String)> = vec![
        ("LC_CTYPE".into(), "UTF-8".into()),
        ("LANG".into(), "en_US.UTF-8".into()),
    ];
    let mut display = std::env::var("DISPLAY").unwrap_or_default();
    let mut xauthority = std::env::var("XAUTHORITY").unwrap_or_default();
    let mut wayland = std::env::var("WAYLAND_DISPLAY").unwrap_or_default();
    let uid = std::fs::metadata("/proc/self")
        .ok()
        .map(|m| {
            use std::os::unix::fs::MetadataExt;
            m.uid()
        })
        .unwrap_or(1000);
    let runtime_dir = std::env::var("XDG_RUNTIME_DIR")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| format!("/run/user/{uid}"));

    if display.is_empty() && wayland.is_empty() {
        if let Ok(out) = std::process::Command::new("systemctl")
            .args(["--user", "show-environment"])
            .output()
        {
            if out.status.success() {
                for line in String::from_utf8_lossy(&out.stdout).lines() {
                    if let Some(v) = line.strip_prefix("DISPLAY=") {
                        if display.is_empty() && !v.is_empty() {
                            display = v.to_string();
                        }
                    } else if let Some(v) = line.strip_prefix("WAYLAND_DISPLAY=") {
                        if wayland.is_empty() && !v.is_empty() {
                            wayland = v.to_string();
                        }
                    } else if let Some(v) = line.strip_prefix("XAUTHORITY=") {
                        if xauthority.is_empty() && !v.is_empty() {
                            xauthority = v.to_string();
                        }
                    }
                }
            }
        }
    }

    if wayland.is_empty() {
        if let Ok(rd) = std::fs::read_dir(&runtime_dir) {
            for ent in rd.flatten() {
                let name = ent.file_name().to_string_lossy().into_owned();
                if name.starts_with("wayland-") && !name.ends_with(".lock") {
                    wayland = name;
                    break;
                }
            }
        }
    }

    if display.is_empty() {
        for preferred in ["X99", "X0", "X1"] {
            let p = PathBuf::from("/tmp/.X11-unix").join(preferred);
            if p.exists() {
                display = format!(":{}", &preferred[1..]);
                break;
            }
        }
        if display.is_empty() {
            if let Ok(rd) = std::fs::read_dir("/tmp/.X11-unix") {
                for ent in rd.flatten() {
                    let name = ent.file_name().to_string_lossy().into_owned();
                    if let Some(num) = name.strip_prefix('X') {
                        display = format!(":{num}");
                        break;
                    }
                }
            }
        }
    }

    if xauthority.is_empty() || !Path::new(&xauthority).exists() {
        let home = std::env::var("HOME").unwrap_or_default();
        let mut candidates = vec![
            PathBuf::from(&home).join(".Xauthority"),
            PathBuf::from(format!("/run/user/{uid}/gdm/Xauthority")),
        ];
        if let Ok(rd) = std::fs::read_dir(&runtime_dir) {
            for ent in rd.flatten() {
                let name = ent.file_name().to_string_lossy().into_owned();
                if name.starts_with("xauth_") {
                    candidates.push(ent.path());
                }
            }
        }
        for c in candidates {
            if c.is_file() {
                xauthority = c.to_string_lossy().into_owned();
                break;
            }
        }
    }

    env_pairs.push(("XDG_RUNTIME_DIR".into(), runtime_dir));
    if !wayland.is_empty() {
        env_pairs.push(("WAYLAND_DISPLAY".into(), wayland));
    }
    if !display.is_empty() {
        env_pairs.push(("DISPLAY".into(), display));
    }
    if !xauthority.is_empty() {
        env_pairs.push(("XAUTHORITY".into(), xauthority));
    }
    env_pairs
}

#[cfg(not(target_os = "windows"))]
pub fn get_windows_clipboard_text() -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        if let Ok(out) = std::process::Command::new("/usr/bin/pbpaste")
            .env("LC_CTYPE", "UTF-8")
            .env("LANG", "en_US.UTF-8")
            .output()
        {
            if out.status.success() {
                if let Ok(s) = String::from_utf8(out.stdout) {
                    return Some(s);
                }
            }
        }
        return None;
    }

    #[cfg(target_os = "linux")]
    {
        let env_pairs = detect_linux_clipboard_env();
        let has_wayland = env_pairs.iter().any(|(k, v)| k == "WAYLAND_DISPLAY" && !v.is_empty());
        let has_display = env_pairs.iter().any(|(k, v)| k == "DISPLAY" && !v.is_empty());
        let mut candidates: Vec<(&str, &[&str])> = Vec::new();
        if has_wayland {
            candidates.push(("wl-paste", &["--no-newline"]));
        }
        if has_display {
            candidates.push(("xclip", &["-o", "-selection", "clipboard"]));
            candidates.push(("xsel", &["-ob"]));
        }
        for (bin, args) in candidates {
            let mut cmd = std::process::Command::new(bin);
            cmd.args(args);
            for (k, v) in &env_pairs {
                cmd.env(k, v);
            }
            if let Ok(out) = cmd.output() {
                if out.status.success() {
                    if let Ok(s) = String::from_utf8(out.stdout) {
                        return Some(s);
                    }
                }
            }
        }
        None
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        None
    }
}

#[cfg(not(target_os = "windows"))]
pub fn set_local_clipboard_text_checked(text: &str) -> bool {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    use std::io::Write;
    #[cfg(target_os = "macos")]
    {
        if let Ok(mut child) = std::process::Command::new("/usr/bin/pbcopy")
            .env("LC_CTYPE", "UTF-8")
            .env("LANG", "en_US.UTF-8")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            if let Some(mut stdin) = child.stdin.take() {
                let _ = stdin.write_all(text.as_bytes());
            }
            return child.wait().map(|s| s.success()).unwrap_or(false);
        }
        return false;
    }

    #[cfg(target_os = "linux")]
    {
        let env_pairs = detect_linux_clipboard_env();
        let has_wayland = env_pairs.iter().any(|(k, v)| k == "WAYLAND_DISPLAY" && !v.is_empty());
        let has_display = env_pairs.iter().any(|(k, v)| k == "DISPLAY" && !v.is_empty());
        let mut candidates: Vec<(&str, &[&str])> = Vec::new();
        if has_wayland {
            candidates.push(("wl-copy", &[]));
        }
        if has_display {
            candidates.push(("xclip", &["-i", "-selection", "clipboard"]));
            candidates.push(("xsel", &["-ib"]));
        }
        for (bin, args) in candidates {
            let mut cmd = std::process::Command::new(bin);
            cmd.args(args)
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            for (k, v) in &env_pairs {
                cmd.env(k, v);
            }
            if let Ok(mut child) = cmd.spawn() {
                if let Some(mut stdin) = child.stdin.take() {
                    let _ = stdin.write_all(text.as_bytes());
                }
                if child.wait().map(|s| s.success()).unwrap_or(false) {
                    return true;
                }
            }
        }
        false
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = text;
        false
    }
}
