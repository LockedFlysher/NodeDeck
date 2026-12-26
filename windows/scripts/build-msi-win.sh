#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
STAGE_DIR="${1:-$ROOT/dist/NodeDeck-windows-x86_64}"
VERSION="${2:-3.0.0}"
OUT_MSI="${3:-$ROOT/artifacts/NodeDeck-windows-x86_64-v${VERSION}.msi}"
ICON_PATH="$ROOT/windows/assets/nodedeck.ico"

if [[ ! -d "$STAGE_DIR" ]]; then
  echo "ERROR: Staging directory not found: $STAGE_DIR" >&2
  exit 1
fi
if [[ ! -f "$ICON_PATH" ]]; then
  echo "ERROR: Icon file not found: $ICON_PATH" >&2
  exit 1
fi
if ! command -v wixl >/dev/null 2>&1; then
  echo "ERROR: wixl (msitools) is required. Install via: brew install msitools" >&2
  exit 1
fi

# Normalize version to MSI 3-part numeric format (Major.Minor.Build)
MSI_VERSION="$(echo "$VERSION" | sed -E 's/^v//' | awk -F. '{printf "%d.%d.%d", ($1+0), ($2+0), ($3+0)}')"

WORK_DIR="$ROOT/.build/win-msi"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR" "$(dirname "$OUT_MSI")"

WXS_FILE="$WORK_DIR/nodedeck.wxs"

python3 - "$STAGE_DIR" "$MSI_VERSION" "$ICON_PATH" "$WXS_FILE" << 'PYEOF'
import base64
import hashlib
import os
import sys
import uuid
import xml.sax.saxutils as sax

stage_dir, version, icon_path, wxs_path = sys.argv[1:5]

# Fixed permanent UpgradeCode across ALL NodeDeck Windows releases (never change!)
UPGRADE_CODE = "6A9C5F40-7B12-4E8D-9C31-0F7A4D5B2E91"
# Fresh ProductCode per build so every rebuild/release performs a clean MajorUpgrade overwrite
PRODUCT_CODE = str(uuid.uuid4()).upper()

# Deterministic Component GUIDs keyed by relative install path so Windows Installer
# tracks files accurately across in-place upgrades and uninstalls.
NAMESPACE_UUID = uuid.UUID("6A9C5F40-7B12-4E8D-9C31-0F7A4D5B2E91")

def stable_guid(rel_path: str) -> str:
    return str(uuid.uuid5(NAMESPACE_UUID, "nodedeck-win:" + rel_path.replace("\\", "/").lower())).upper()

def safe_id(prefix: str, rel_path: str) -> str:
    h = hashlib.sha1(rel_path.replace("\\", "/").lower().encode("utf-8")).hexdigest()[:16]
    return f"{prefix}_{h}"

def esc(s: str) -> str:
    return sax.escape(s, {'"': '&quot;', "'": '&apos;'})

component_ids = []
nodedeck_file_id = None

def emit_dir(abs_dir: str, rel_dir: str, indent: int) -> str:
    global nodedeck_file_id
    pad = " " * indent
    out = []
    entries = sorted(os.listdir(abs_dir))
    files = [e for e in entries if os.path.isfile(os.path.join(abs_dir, e))]
    dirs = [e for e in entries if os.path.isdir(os.path.join(abs_dir, e))]

    for fname in files:
        fpath = os.path.join(abs_dir, fname)
        rpath = os.path.join(rel_dir, fname) if rel_dir else fname
        cid = safe_id("Cmp", rpath)
        fid = safe_id("Fil", rpath)
        guid = stable_guid(rpath)
        component_ids.append(cid)
        if not rel_dir and fname.lower() == "nodedeck.exe":
            nodedeck_file_id = fid
        out.append(f'{pad}<Component Id="{cid}" Guid="{guid}" Win64="yes">')
        out.append(f'{pad}  <File Id="{fid}" Name="{esc(fname)}" Source="{esc(fpath)}" KeyPath="yes" />')
        out.append(f'{pad}</Component>')

    for dname in dirs:
        dpath = os.path.join(abs_dir, dname)
        rdir = os.path.join(rel_dir, dname) if rel_dir else dname
        inner = emit_dir(dpath, rdir, indent + 2)
        if not inner.strip():
            continue
        did = safe_id("Dir", rdir)
        out.append(f'{pad}<Directory Id="{did}" Name="{esc(dname)}">')
        out.append(inner)
        out.append(f'{pad}</Directory>')

    return "\n".join(out)

install_tree_xml = emit_dir(stage_dir, "", 10)
if not nodedeck_file_id:
    raise RuntimeError("NodeDeck.exe not found in staging directory!")

comp_refs_xml = "\n".join(f'      <ComponentRef Id="{cid}" />' for cid in component_ids)

setup_mesh_ps = r"""
$d = 'C:\ProgramData\NodeDeck'
New-Item -ItemType Directory -Force -Path $d | Out-Null
icacls $d /grant '*S-1-5-32-545:(OI)(CI)M' /grant '*S-1-5-18:(OI)(CI)F' | Out-Null
$exe = 'C:\Program Files\NodeDeck\nodedeck-engine.exe'
$act = New-ScheduledTaskAction -Execute $exe -Argument 'mesh --state-dir-file C:\ProgramData\NodeDeck\active-state-dir.txt daemon'
$trg = New-ScheduledTaskTrigger -AtStartup
$prn = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName 'NodeDeckMeshDaemon' -Action $act -Trigger $trg -Principal $prn -Settings $set -Force | Out-Null
Start-ScheduledTask -TaskName 'NodeDeckMeshDaemon'
""".strip()
setup_mesh_b64 = base64.b64encode(setup_mesh_ps.encode("utf-16le")).decode("ascii")

remove_mesh_ps = r"""
Stop-ScheduledTask -TaskName 'NodeDeckMeshDaemon' -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName 'NodeDeckMeshDaemon' -Confirm:$false -ErrorAction SilentlyContinue
""".strip()
remove_mesh_b64 = base64.b64encode(remove_mesh_ps.encode("utf-16le")).decode("ascii")

wxs = f'''<?xml version="1.0" encoding="utf-8"?>
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
  <Product
    Id="{PRODUCT_CODE}"
    Name="NodeDeck"
    Language="1033"
    Codepage="1252"
    Version="{version}"
    Manufacturer="NodeDeck"
    UpgradeCode="{UPGRADE_CODE}">

    <Package
      Id="*"
      Keywords="NodeDeck,Remote Desktop,Mesh,Streaming"
      Description="NodeDeck Remote Desktop &amp; Mesh Client/Host for Windows (x64)"
      Manufacturer="NodeDeck"
      InstallerVersion="200"
      Compressed="yes"
      InstallScope="perMachine" />

    <!-- Allow seamless in-place overwrite for newer, same-version, or rollback installers -->
    <Upgrade Id="{UPGRADE_CODE}">
      <UpgradeVersion
        Minimum="0.0.0"
        Maximum="99.99.99"
        IncludeMinimum="yes"
        IncludeMaximum="yes"
        MigrateFeatures="yes"
        Property="PREVIOUSVERSIONSINSTALLED" />
    </Upgrade>

    <Media Id="1" Cabinet="nodedeck.cab" EmbedCab="yes" />

    <Icon Id="NodeDeckIcon.ico" SourceFile="{esc(icon_path)}" />
    <Property Id="ARPPRODUCTICON" Value="NodeDeckIcon.ico" />
    <Property Id="ARPURLINFOABOUT" Value="https://github.com/LockedFlysher/NodeDeck" />
    <Property Id="ARPNOMODIFY" Value="1" />
    <Property Id="MSIRESTARTMANAGERCONTROL" Value="Disable" />
    <Property Id="REINSTALLMODE" Value="amus" />

    <!-- Gracefully terminate running NodeDeck processes prior to overwrite / uninstall -->
    <CustomAction
      Id="SetTaskkillExe"
      Property="TASKKILL_EXE"
      Value="[System64Folder]taskkill.exe" />
    <CustomAction
      Id="SetPowershellExe"
      Property="POWERSHELL_EXE"
      Value="[System64Folder]WindowsPowerShell\\v1.0\\powershell.exe" />
    <CustomAction
      Id="StopRunningNodeDeckImmediate"
      Property="TASKKILL_EXE"
      ExeCommand="/F /IM NodeDeck.exe /IM nodedeck-engine.exe /IM nodedeck-stream.exe /IM nodedeck-mesh-daemon.exe /IM easytier-core.exe /IM sunshine.exe /IM nodedeck-host.exe"
      Execute="immediate"
      Return="ignore" />
    <CustomAction
      Id="StopRunningNodeDeckDeferred"
      Property="TASKKILL_EXE"
      ExeCommand="/F /IM NodeDeck.exe /IM nodedeck-engine.exe /IM nodedeck-stream.exe /IM nodedeck-mesh-daemon.exe /IM easytier-core.exe /IM sunshine.exe /IM nodedeck-host.exe"
      Execute="deferred"
      Impersonate="no"
      Return="ignore" />
    <!-- Register & immediately start SYSTEM MeshDaemon task during MSI install so users NEVER see UAC prompts on app launch -->
    <CustomAction
      Id="SetupWindowsMeshDaemon"
      Property="POWERSHELL_EXE"
      ExeCommand="-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -EncodedCommand {setup_mesh_b64}"
      Execute="deferred"
      Impersonate="no"
      Return="ignore" />
    <CustomAction
      Id="RemoveWindowsMeshDaemon"
      Property="POWERSHELL_EXE"
      ExeCommand="-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -EncodedCommand {remove_mesh_b64}"
      Execute="deferred"
      Impersonate="no"
      Return="ignore" />

    <InstallExecuteSequence>
      <Custom Action="SetTaskkillExe" After="CostFinalize" />
      <Custom Action="SetPowershellExe" After="SetTaskkillExe" />
      <Custom Action="StopRunningNodeDeckImmediate" After="SetPowershellExe" />
      <Custom Action="StopRunningNodeDeckDeferred" After="InstallInitialize" />
      <Custom Action="RemoveWindowsMeshDaemon" Before="RemoveFiles">REMOVE="ALL" AND NOT UPGRADINGPRODUCTCODE</Custom>
      <Custom Action="SetupWindowsMeshDaemon" After="InstallFiles">NOT (REMOVE="ALL")</Custom>
      <RemoveExistingProducts After="InstallFinalize" />
    </InstallExecuteSequence>

    <Directory Id="TARGETDIR" Name="SourceDir">
      <Directory Id="System64Folder" />
      <Directory Id="ProgramFiles64Folder">
        <Directory Id="INSTALLDIR" Name="NodeDeck">
{install_tree_xml}
        </Directory>
      </Directory>

      <Directory Id="ProgramMenuFolder">
        <Directory Id="ApplicationProgramsFolder" Name="NodeDeck">
          <Component Id="CmpStartMenuShortcut" Guid="A93F1C22-4B7E-4D10-9F52-8C2E6B1A7E11" Win64="yes">
            <Shortcut
              Id="StartMenuNodeDeckShortcut"
              Name="NodeDeck"
              Description="NodeDeck Remote Desktop &amp; Mesh"
              Target="[INSTALLDIR]NodeDeck.exe"
              WorkingDirectory="INSTALLDIR"
              Icon="NodeDeckIcon.ico" />
            <RemoveFolder Id="RemoveApplicationProgramsFolder" On="uninstall" />
            <RegistryValue Root="HKLM" Key="Software\\NodeDeck" Name="StartMenuShortcut" Type="integer" Value="1" KeyPath="yes" />
          </Component>
        </Directory>
      </Directory>

      <Directory Id="DesktopFolder" Name="Desktop">
        <Component Id="CmpDesktopShortcut" Guid="B84E2D33-5C8F-4E21-AF63-9D3F7C2B8F22" Win64="yes">
          <Shortcut
            Id="DesktopNodeDeckShortcut"
            Name="NodeDeck"
            Description="NodeDeck Remote Desktop &amp; Mesh"
            Target="[INSTALLDIR]NodeDeck.exe"
            WorkingDirectory="INSTALLDIR"
            Icon="NodeDeckIcon.ico" />
          <RegistryValue Root="HKLM" Key="Software\\NodeDeck" Name="DesktopShortcut" Type="integer" Value="1" KeyPath="yes" />
        </Component>
      </Directory>
    </Directory>

    <Feature Id="ProductFeature" Title="NodeDeck" Level="1">
{comp_refs_xml}
      <ComponentRef Id="CmpStartMenuShortcut" />
      <ComponentRef Id="CmpDesktopShortcut" />
    </Feature>
  </Product>
</Wix>
'''

with open(wxs_path, "w", encoding="utf-8") as f:
    f.write(wxs)

print(f"Generated {wxs_path}: version={version}, product={PRODUCT_CODE}, files={len(component_ids)}")
PYEOF

echo "==> Building MSI installer with wixl (x64): $OUT_MSI"
rm -f "$OUT_MSI"
wixl --arch x64 -o "$OUT_MSI" "$WXS_FILE"

ls -lh "$OUT_MSI"
echo "==> Verifying MSI summary info & CustomActions:"
msiinfo suminfo "$OUT_MSI"
CA_TABLE="$(msiinfo export "$OUT_MSI" CustomAction)"
echo "$CA_TABLE"
for req_ca in StopRunningNodeDeckDeferred SetupWindowsMeshDaemon RemoveWindowsMeshDaemon; do
  if ! printf '%s\n' "$CA_TABLE" | grep -q "^${req_ca}[[:space:]]"; then
    echo "ERROR: Missing required CustomAction '$req_ca' in built MSI!" >&2
    exit 1
  fi
done
