// ---- Dual-Pane File Transfer Window Controller (1:1 macOS/Windows/Linux) ----
let FT = {
  open: false,
  hostId: null,
  transport: 'ssh',
  conflictPolicy: 'overwrite',
  localCwd: '~',
  localHome: '~',
  localEntries: [],
  localSelection: new Set(),
  localHistory: [],
  localLoading: false,
  localError: null,
  remoteCwd: '~',
  remoteEntries: [],
  remoteSelection: new Set(),
  remoteHistory: [],
  remoteLoading: false,
  remoteError: null,
  tasks: [],
  pollTimer: null,
  lastDoneCount: 0,
};

function ftIsWinPath(p) {
  const s = String(p || '').trim();
  return /^[a-zA-Z]:/.test(s) || s.includes('\\');
}
function ftParentPath(p, allowDrives = false) {
  const s = String(p || '').trim();
  if (!s || s === '~') return '~';
  if (s === '__DRIVES__') return '__DRIVES__';
  if (ftIsWinPath(s)) {
    const norm = s.replace(/\//g, '\\').replace(/\\+$/, '');
    if (/^[a-zA-Z]:$/.test(norm)) return allowDrives ? '__DRIVES__' : norm + '\\';
    const idx = norm.lastIndexOf('\\');
    if (idx < 0) return norm;
    const head = norm.slice(0, idx);
    return /^[a-zA-Z]:$/.test(head) ? head + '\\' : head;
  }
  const stripped = s.replace(/\/+$/, '');
  if (!stripped || stripped === '/') return '/';
  const idx = stripped.lastIndexOf('/');
  return idx <= 0 ? '/' : stripped.slice(0, idx);
}
function ftJoinPath(dir, name) {
  const d = String(dir || '').trim();
  if (ftIsWinPath(d)) {
    const sep = d.includes('\\') ? '\\' : '/';
    return (d.endsWith('\\') || d.endsWith('/')) ? d + name : d + sep + name;
  }
  if (!d || d === '/') return '/' + name;
  return d.endsWith('/') ? d + name : d + '/' + name;
}
function ftFormatDate(epoch) {
  if (!epoch || epoch <= 0) return '';
  const d = new Date(epoch * 1000);
  const pad = n => String(n).padStart(2, '0');
  return `${d.getFullYear()}/${pad(d.getMonth()+1)}/${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
}
function ftFormatBytes(n) {
  if (n < 1024) return `${n} B`;
  if (n < 1048576) return `${(n/1024).toFixed(2)} KB`;
  if (n < 1073741824) return `${(n/1048576).toFixed(2)} MB`;
  return `${(n/1073741824).toFixed(2)} GB`;
}

function openFileTransferWindow(hostId) {
  const switching = FT.hostId !== hostId;
  FT.open = true;
  FT.hostId = hostId;
  if (switching) {
    FT.localHistory = [];
    FT.localSelection = new Set();
    FT.remoteCwd = '~';
    FT.remoteEntries = [];
    FT.remoteSelection = new Set();
    FT.remoteHistory = [];
    FT.remoteError = null;
    FT.transport = 'ssh';
  }
  document.getElementById('ftBackdrop').classList.add('open');
  renderFileTransferWindow();
  ftLoadLocal(FT.localCwd || '~', false);
  ftLoadRemote(FT.remoteCwd || '~', false);
  ftPollTasks(true);
}

function closeFileTransferWindow() {
  const closedHostId = FT.hostId;
  FT.open = false;
  if (FT.pollTimer) { clearTimeout(FT.pollTimer); FT.pollTimer = null; }
  document.getElementById('ftBackdrop').classList.remove('open');
  if (closedHostId) {
    api('/api/hosts/revoke-session', { host_id: closedHostId }).catch(() => {});
  }
}

async function ftLoadLocal(path, pushHistory = true) {
  const prev = FT.localCwd;
  FT.localLoading = true;
  FT.localError = null;
  renderFileTransferWindow();
  try {
    const res = await api('/api/fs/list', { path: path || '~' });
    if (pushHistory && res.cwd !== prev && prev) FT.localHistory.push(prev);
    FT.localCwd = res.cwd;
    if (res.home) FT.localHome = res.home;
    FT.localEntries = res.entries || [];
    const valid = new Set(FT.localEntries.map(e => e.path));
    FT.localSelection = new Set([...FT.localSelection].filter(p => valid.has(p)));
  } catch (e) {
    FT.localError = e.message;
  } finally {
    FT.localLoading = false;
    renderFileTransferWindow();
  }
}

async function ftLoadRemote(path, pushHistory = true) {
  const prev = FT.remoteCwd;
  FT.remoteLoading = true;
  FT.remoteError = null;
  renderFileTransferWindow();
  try {
    const res = await api('/api/sftp/list', { host_id: FT.hostId, path: path || '~' });
    if (pushHistory && res.cwd !== prev && prev) FT.remoteHistory.push(prev);
    FT.remoteCwd = res.cwd;
    if (res.transport) FT.transport = res.transport;
    FT.remoteEntries = res.entries || [];
    const valid = new Set(FT.remoteEntries.map(e => e.path));
    FT.remoteSelection = new Set([...FT.remoteSelection].filter(p => valid.has(p)));
    if (res.prompt_remember) {
      openRememberPasswordModal(FT.hostId);
    }
  } catch (e) {
    if (e.code === 'HOST_AUTH_REQUIRED') {
      FT.remoteError = e.message;
      const targetHost = FT.hostId;
      openHostAccessPromptModal(targetHost, () => ftLoadRemote(path || '~', pushHistory));
    } else {
      FT.remoteError = e.message;
    }
  } finally {
    FT.remoteLoading = false;
    renderFileTransferWindow();
  }
}

function ftLocalBack() { if (FT.localHistory.length) ftLoadLocal(FT.localHistory.pop(), false); }
function ftLocalUp() {
  const p = ftParentPath(FT.localCwd, !isLinuxHost());
  if (p !== FT.localCwd) ftLoadLocal(p, true);
}
function ftLocalHome() { ftLoadLocal(FT.localHome || '~', true); }

function ftRemoteBack() { if (FT.remoteHistory.length) ftLoadRemote(FT.remoteHistory.pop(), false); }
function ftRemoteUp() {
  const p = ftParentPath(FT.remoteCwd, false);
  if (p !== FT.remoteCwd) ftLoadRemote(p, true);
}
function ftRemoteHome() { ftLoadRemote('~', true); }

function ftSelectRow(side, idx, evt) {
  const list = side === 'local' ? FT.localEntries : FT.remoteEntries;
  const entry = list[idx];
  if (!entry) return;
  const sel = side === 'local' ? FT.localSelection : FT.remoteSelection;
  const additive = !!(evt && (evt.ctrlKey || evt.metaKey));
  if (additive) {
    if (sel.has(entry.path)) sel.delete(entry.path);
    else sel.add(entry.path);
  } else {
    sel.clear();
    sel.add(entry.path);
  }
  renderFileTransferWindow();
}

function ftDoubleClickRow(side, idx) {
  const list = side === 'local' ? FT.localEntries : FT.remoteEntries;
  const entry = list[idx];
  if (!entry) return;
  if (entry.is_dir) {
    if (side === 'local') ftLoadLocal(entry.path, true);
    else ftLoadRemote(entry.path, true);
  } else {
    if (side === 'local') ftEnqueueTransfers('upload', [entry]);
    else ftEnqueueTransfers('download', [entry]);
  }
}

function ftSendSelected(direction) {
  if (direction === 'upload') {
    const items = FT.localEntries.filter(e => FT.localSelection.has(e.path));
    if (items.length) ftEnqueueTransfers('upload', items);
  } else {
    const items = FT.remoteEntries.filter(e => FT.remoteSelection.has(e.path));
    if (items.length) ftEnqueueTransfers('download', items);
  }
}

async function ftEnqueueTransfers(direction, entries) {
  for (const e of entries) {
    if (FT.localCwd === '__DRIVES__') continue;
    const localPath = direction === 'upload' ? e.path : ftJoinPath(FT.localCwd, e.name);
    const remotePath = direction === 'upload' ? ftJoinPath(FT.remoteCwd, e.name) : e.path;
    const targetDir = direction === 'upload' ? FT.remoteCwd : FT.localCwd;
    try {
      const res = await api('/api/transfer/start', {
        host_id: FT.hostId,
        direction,
        local_path: localPath,
        remote_path: remotePath,
        target_dir: targetDir,
        is_dir: !!e.is_dir,
        size: e.size || 0,
        conflict_policy: FT.conflictPolicy || 'overwrite',
      });
      if (res.tasks) FT.tasks = res.tasks;
    } catch (err) {
      showBanner(err.message || 'Transfer failed', 'err');
    }
  }
  renderFileTransferWindow();
  ftPollTasks(true);
}

async function ftPollTasks(force = false) {
  if (FT.pollTimer) { clearTimeout(FT.pollTimer); FT.pollTimer = null; }
  if (!FT.open && !force) return;
  try {
    const r = await fetch('/api/transfer/tasks');
    const data = await r.json();
    if (data && Array.isArray(data.tasks)) {
      const prevDone = FT.lastDoneCount;
      const curDone = data.tasks.filter(x => x.status === 'completed').length;
      FT.tasks = data.tasks;
      FT.lastDoneCount = curDone;
      if (curDone > prevDone && FT.open) {
        ftLoadLocal(FT.localCwd, false);
        ftLoadRemote(FT.remoteCwd, false);
      }
      renderFileTransferWindow();
      const hasActive = data.tasks.some(x => x.status === 'queued' || x.status === 'transferring');
      if (hasActive && FT.open) {
        FT.pollTimer = setTimeout(() => ftPollTasks(false), 260);
      }
    }
  } catch (_) {}
}

async function ftCancelTask(taskId) {
  try {
    const res = await api('/api/transfer/cancel', { task_id: taskId });
    if (res.tasks) FT.tasks = res.tasks;
    renderFileTransferWindow();
  } catch (_) {}
}

function ftSetConflictPolicy(val) {
  FT.conflictPolicy = val;
}

function ftFormatSpeed(bps) {
  if (!bps || bps < 1) return '';
  if (bps >= 1048576) return `${(bps / 1048576).toFixed(1)} MB/s`;
  return `${(bps / 1024).toFixed(0)} KB/s`;
}

async function ftNewFolder(side) {
  const isZh = lang() === 'zh';
  const name = prompt(isZh ? (side === 'remote' ? '在远程设备新建文件夹' : '在本地设备新建文件夹') : 'New Folder Name');
  if (!name || !name.trim()) return;
  const clean = name.trim();
  try {
    if (side === 'local') {
      await api('/api/fs/mkdir', { path: ftJoinPath(FT.localCwd, clean) });
      ftLoadLocal(FT.localCwd, false);
    } else {
      await api('/api/sftp/mkdir', { host_id: FT.hostId, path: ftJoinPath(FT.remoteCwd, clean) });
      ftLoadRemote(FT.remoteCwd, false);
    }
  } catch (e) {
    if (side === 'local') FT.localError = e.message; else FT.remoteError = e.message;
    renderFileTransferWindow();
  }
}

async function ftDeleteSelected(side) {
  const isZh = lang() === 'zh';
  const list = side === 'local' ? FT.localEntries : FT.remoteEntries;
  const sel = side === 'local' ? FT.localSelection : FT.remoteSelection;
  const items = list.filter(e => sel.has(e.path));
  if (!items.length) return;
  const msg = isZh
    ? `确认删除选中的 ${items.length} 个${side === 'remote' ? '远程' : '本地'}项目？`
    : `Delete ${items.length} selected ${side} item(s)?`;
  if (!confirm(msg)) return;
  try {
    for (const item of items) {
      if (side === 'local') await api('/api/fs/delete', { path: item.path });
      else await api('/api/sftp/delete', { host_id: FT.hostId, path: item.path });
      sel.delete(item.path);
    }
    if (side === 'local') ftLoadLocal(FT.localCwd, false);
    else ftLoadRemote(FT.remoteCwd, false);
  } catch (e) {
    if (side === 'local') FT.localError = e.message; else FT.remoteError = e.message;
    renderFileTransferWindow();
  }
}

async function ftClearFinished() {
  try {
    const res = await api('/api/transfer/clear', {});
    if (res.tasks) FT.tasks = res.tasks;
  } catch (_) {
    FT.tasks = FT.tasks.filter(t => t.status === 'queued' || t.status === 'transferring');
  }
  renderFileTransferWindow();
}

function renderFileTransferWindow() {
  if (!FT.open || !S) return;
  const win = document.getElementById('ftWindow');
  const host = S.hosts.find(h => h.id === FT.hostId);
  if (!host) return;
  const isZh = lang() === 'zh';
  const p = S.probes[host.id] || {};
  const localName = S.mesh?.device_name || (isLinuxHost() ? 'Linux' : 'Windows');
  const localIp = S.mesh?.virtual_ip || '';
  const remoteIp = p.active_address || host.virtual_ip || host.hostname || '';

  const lSelCnt = FT.localSelection.size;
  const rSelCnt = FT.remoteSelection.size;
  const canSendRight = lSelCnt > 0 && FT.localCwd !== '__DRIVES__' && !FT.remoteLoading;
  const canSendLeft = rSelCnt > 0 && FT.localCwd !== '__DRIVES__' && !FT.localLoading;

  const activeCnt = FT.tasks.filter(x => x.status === 'queued' || x.status === 'transferring').length;
  const doneCnt = FT.tasks.filter(x => x.status === 'completed').length;
  const hasFinished = FT.tasks.some(x => ['completed', 'failed', 'skipped', 'cancelled'].includes(x.status));

  const renderPaneBody = (side, entries, sel, loading, err) => {
    if (loading && entries.length === 0) {
      return `<div class="ft-empty">${isZh ? '正在加载目录…' : 'Loading directory…'}</div>`;
    }
    if (err) {
      const cleanErr = String(err).replace(/^\[(MACOS_PERMISSION_DENIED|PROTECTED_PATH)\]\s*/, '');
      const isMacPerm = /MACOS_PERMISSION_DENIED|完全磁盘访问权限|隐私保护/.test(String(err));
      if (isMacPerm) {
        return `<div class="ft-empty" style="gap:8px;padding:18px;max-width:420px;margin:auto;">
          <div style="color:var(--amber,#d97706);font-weight:600;font-size:13px;">${isZh ? '目标 Mac 受保护文件夹权限不足' : 'Remote Mac Protected Folder'}</div>
          <div style="color:var(--secondary);font-size:12px;line-height:1.5;text-align:center;">${esc(cleanErr)}</div>
          <button class="btn sm" onclick="${side==='local' ? `ftLoadLocal(FT.localCwd, false)` : `ftLoadRemote(FT.remoteCwd, false)`}">${isZh ? '重试' : 'Retry'}</button>
        </div>`;
      }
      return `<div class="ft-empty">
        <div style="color:var(--red);font-weight:500;">${esc(cleanErr)}</div>
        <button class="btn sm" onclick="${side==='local' ? `ftLoadLocal(FT.localCwd, false)` : `ftLoadRemote(FT.remoteCwd, false)`}">${isZh ? '重试' : 'Retry'}</button>
      </div>`;
    }
    if (!entries.length) {
      return `<div class="ft-empty">${isZh ? '此文件夹为空' : 'Folder is empty'}</div>`;
    }
    return entries.map((e, i) => {
      const isSel = sel.has(e.path);
      return `<div class="ft-row ${isSel ? 'selected' : ''}" onclick="ftSelectRow('${side}', ${i}, event)" ondblclick="ftDoubleClickRow('${side}', ${i})">
        <div class="ft-row-name" title="${esc(e.name)}">
          <span class="ft-row-ico" style="color:${e.is_dir ? 'var(--accent)' : 'var(--secondary)'}">${e.is_dir ? ICO.folder : ICO.file}</span>
          <span class="ft-row-text">${esc(e.name)}</span>
        </div>
        <div class="ft-row-size">${e.is_dir ? '' : ftFormatBytes(e.size)}</div>
        <div class="ft-row-date">${ftFormatDate(e.modified)}</div>
      </div>`;
    }).join('');
  };

  win.innerHTML = `
    <div class="ft-titlebar">
      <div class="ft-title-left">
        <span class="ft-title-badge">${ICO.transfer}</span>
        <span>${isZh ? '文件传输' : 'File Transfer'}</span>
        <span class="muted" style="font-weight:400;">— ${esc(host.alias)}</span>
      </div>
      <button class="ft-close-btn" onclick="closeFileTransferWindow()" title="${t('close')}">×</button>
    </div>

    <div class="ft-device-bar">
      <div class="ft-dev-side">
        <span class="ft-dev-label">${isZh ? '本地设备' : 'Local Device'}</span>
        <span class="ft-dev-name">${esc(localName)}</span>
        ${localIp ? `<span class="ft-dev-ip">(${esc(localIp)})</span>` : ''}
      </div>

      <div class="ft-transfer-pills">
        <button class="ft-send-pill ${canSendRight ? 'active' : ''}" ${canSendRight ? '' : 'disabled'} onclick="ftSendSelected('upload')" title="${isZh ? '传输选中文件到远程设备' : 'Upload selected item(s) to remote'}">
          ${ICO.sendRight}${lSelCnt > 1 ? `<span>${lSelCnt}</span>` : ''}
        </button>
        <button class="ft-send-pill ${canSendLeft ? 'active' : ''}" ${canSendLeft ? '' : 'disabled'} onclick="ftSendSelected('download')" title="${isZh ? '下载选中文件到本地设备' : 'Download selected item(s) to local'}">
          ${ICO.sendLeft}${rSelCnt > 1 ? `<span>${rSelCnt}</span>` : ''}
        </button>
      </div>

      <div class="ft-dev-side remote">
        <span class="ft-dev-name">${esc(host.alias)}</span>
        ${remoteIp ? `<span class="ft-dev-ip">(${esc(remoteIp)})</span>` : ''}
        <span class="ft-dev-label">${isZh ? '远程设备' : 'Remote Device'}</span>
      </div>
    </div>

    <div class="ft-nav-row">
      <div class="ft-nav-bar">
        <button class="ft-nav-btn" ${FT.localHistory.length ? '' : 'disabled'} onclick="ftLocalBack()" title="${isZh ? '后退' : 'Back'}">${ICO.arrowLeft}</button>
        <button class="ft-nav-btn" onclick="ftLocalUp()" title="${isZh ? '上级目录' : 'Up'}">${ICO.arrowUp}</button>
        <button class="ft-nav-btn" onclick="ftLocalHome()" title="${isZh ? '主目录' : 'Home'}">${ICO.home}</button>
        <button class="ft-nav-btn" onclick="ftLoadLocal(FT.localCwd, false)" title="${isZh ? '刷新' : 'Refresh'}">${ICO.refresh}</button>
        <input class="ft-path-input" id="ftLocalPathInput" value="${esc(FT.localCwd === '__DRIVES__' ? (isZh ? '此电脑' : 'Drives') : FT.localCwd)}" onkeydown="if(event.key==='Enter') ftLoadLocal(this.value, true)" />
        <button class="ft-nav-btn" onclick="ftNewFolder('local')" title="${isZh ? '新建文件夹' : 'New Folder'}">${ICO.folderPlus}</button>
      </div>
      <div class="ft-nav-sep"></div>
      <div class="ft-nav-bar">
        <button class="ft-nav-btn" ${FT.remoteHistory.length ? '' : 'disabled'} onclick="ftRemoteBack()" title="${isZh ? '后退' : 'Back'}">${ICO.arrowLeft}</button>
        <button class="ft-nav-btn" onclick="ftRemoteUp()" title="${isZh ? '上级目录' : 'Up'}">${ICO.arrowUp}</button>
        <button class="ft-nav-btn" onclick="ftRemoteHome()" title="${isZh ? '主目录' : 'Home'}">${ICO.home}</button>
        <button class="ft-nav-btn" onclick="ftLoadRemote(FT.remoteCwd, false)" title="${isZh ? '刷新' : 'Refresh'}">${ICO.refresh}</button>
        <input class="ft-path-input" id="ftRemotePathInput" value="${esc(FT.remoteCwd)}" onkeydown="if(event.key==='Enter') ftLoadRemote(this.value, true)" />
        <button class="ft-nav-btn" onclick="ftNewFolder('remote')" title="${isZh ? '新建文件夹' : 'New Folder'}">${ICO.folderPlus}</button>
      </div>
    </div>

    <div class="ft-panes">
      <div class="ft-pane">
        <div class="ft-pane-hdr">
          <span>${isZh ? '名称' : 'Name'}</span>
          <span class="num">${isZh ? '大小' : 'Size'}</span>
          <span class="num">${isZh ? '修改日期' : 'Modified'}</span>
        </div>
        <div class="ft-pane-body">${renderPaneBody('local', FT.localEntries, FT.localSelection, FT.localLoading, FT.localError)}</div>
        ${lSelCnt > 0 ? `<div class="ft-ctx-bar">
          <span>${isZh ? `已选 ${lSelCnt} 项` : `${lSelCnt} selected`}</span>
          <div style="flex:1"></div>
          <button class="btn sm danger" style="height:20px;padding:0 7px;font-size:11px;" onclick="ftDeleteSelected('local')">${ICO.trash} ${isZh ? '删除' : 'Delete'}</button>
        </div>` : ''}
      </div>
      <div class="ft-nav-sep"></div>
      <div class="ft-pane">
        <div class="ft-pane-hdr">
          <span>${isZh ? '名称' : 'Name'}</span>
          <span class="num">${isZh ? '大小' : 'Size'}</span>
          <span class="num">${isZh ? '修改日期' : 'Modified'}</span>
        </div>
        <div class="ft-pane-body">${renderPaneBody('remote', FT.remoteEntries, FT.remoteSelection, FT.remoteLoading, FT.remoteError)}</div>
        ${rSelCnt > 0 ? `<div class="ft-ctx-bar">
          <span>${isZh ? `已选 ${rSelCnt} 项` : `${rSelCnt} selected`}</span>
          <div style="flex:1"></div>
          <button class="btn sm danger" style="height:20px;padding:0 7px;font-size:11px;" onclick="ftDeleteSelected('remote')">${ICO.trash} ${isZh ? '删除' : 'Delete'}</button>
        </div>` : ''}
      </div>
    </div>

    ${(() => {
      const permTask = FT.tasks.find(x => x.status === 'failed' && /MACOS_PERMISSION_DENIED|完全磁盘访问权限|隐私保护/.test(String(x.error || '')));
      if (!permTask) return '';
      const clean = String(permTask.error || '').replace(/^\[(MACOS_PERMISSION_DENIED|PROTECTED_PATH)\]\s*/, '');
      return `<div style="padding:8px 14px;background:rgba(217,119,6,0.12);border-top:1px solid rgba(217,119,6,0.28);font-size:11.5px;display:flex;align-items:center;gap:8px;">
        <span style="color:var(--amber,#d97706);font-weight:600;white-space:nowrap;">${isZh ? 'macOS 权限提示' : 'macOS Permission'}</span>
        <span style="color:var(--text);flex:1;">${esc(clean)}</span>
      </div>`;
    })()}
    <div class="ft-queue-section">
      <div class="ft-queue-bar">
        <div style="display:flex;align-items:center;gap:8px;">
          <span>${isZh ? '文件传输列表' : 'Transfer List'}</span>
          <span class="capsule compact ${FT.transport === 'peer_agent' ? 'online' : ''}" style="font-size:10.5px;">
            ${FT.transport === 'peer_agent' ? (isZh ? 'Mesh 直传 (免 SSH)' : 'Mesh Direct (Zero-SSH)') : (isZh ? 'SSH 复用流' : 'SSH Multiplexed')}
          </span>
          ${FT.tasks.length ? `<span class="capsule compact">${isZh ? `进行中 ${activeCnt} · 已完成 ${doneCnt}` : `Active ${activeCnt} · Done ${doneCnt}`}</span>` : ''}
        </div>
        <div style="display:flex;align-items:center;gap:8px;">
          <label style="font-size:11px;font-weight:400;color:var(--secondary);display:flex;align-items:center;gap:4px;">
            ${isZh ? '同名冲突' : 'Conflict'}
            <select class="ft-policy-sel" onchange="ftSetConflictPolicy(this.value)">
              <option value="overwrite" ${FT.conflictPolicy==='overwrite'?'selected':''}>${isZh ? '覆盖' : 'Overwrite'}</option>
              <option value="skip" ${FT.conflictPolicy==='skip'?'selected':''}>${isZh ? '跳过' : 'Skip'}</option>
              <option value="rename" ${FT.conflictPolicy==='rename'?'selected':''}>${isZh ? '重命名' : 'Rename'}</option>
            </select>
          </label>
          ${hasFinished ? `<button class="btn sm" style="height:21px;font-size:11px;" onclick="ftClearFinished()">${isZh ? '清空记录' : 'Clear Finished'}</button>` : ''}
        </div>
      </div>
      <div class="ft-queue-hdr">
        <span>${isZh ? '文件名称' : 'File Name'}</span>
        <span style="text-align:right;">${isZh ? '大小' : 'Size'}</span>
        <span>${isZh ? '本地路径' : 'Local Path'}</span>
        <span>${isZh ? '远程路径' : 'Remote Path'}</span>
        <span>${isZh ? '状态 / 进度' : 'Status / Progress'}</span>
      </div>
      <div class="ft-queue-body">
        ${!FT.tasks.length
          ? `<div class="ft-empty" style="min-height:80px;font-size:11.5px;color:var(--tertiary);">${isZh ? '选中文件后点击上方传输箭头，或双击文件即可开始互传（按住 Ctrl/Cmd 可多选）' : 'Select files and click a transfer arrow above, or double-click a file to transfer (Ctrl/Cmd to multi-select)'}</div>`
          : FT.tasks.map(tk => {
              const lpath = tk.local_path || tk.localPath || '';
              const rpath = tk.remote_path || tk.remotePath || '';
              const total = tk.total_bytes || tk.size || 0;
              const done = tk.bytes_transferred || 0;
              const pct = total > 0 ? Math.min(100, Math.round((done * 100) / total)) : 0;
              const spd = ftFormatSpeed(tk.speed_bps || 0);
              let stHtml = `<div class="ft-prog-wrap"><span class="muted">${isZh ? '等待中' : 'Queued'}</span><button class="ft-cancel-btn" onclick="ftCancelTask('${esc(tk.id)}')" title="${isZh ? '取消' : 'Cancel'}">✕</button></div>`;
              if (tk.status === 'transferring') {
                stHtml = `<div class="ft-prog-wrap">
                  <div class="ft-prog-col">
                    <div class="ft-prog-track"><div class="ft-prog-fill" style="width:${total > 0 ? pct : 35}%"></div></div>
                    <div class="ft-prog-meta"><span>${total > 0 ? pct + '%' : (isZh ? '传输中…' : 'Sending…')}</span>${spd ? `<span>${spd}</span>` : ''}</div>
                  </div>
                  <button class="ft-cancel-btn" onclick="ftCancelTask('${esc(tk.id)}')" title="${isZh ? '取消传输' : 'Cancel transfer'}">✕</button>
                </div>`;
              } else if (tk.status === 'completed') stHtml = `<span class="ft-status-done">✓ ${isZh ? '已完成' : 'Completed'}</span>`;
              else if (tk.status === 'skipped') stHtml = `<span class="ft-status-skip">↷ ${isZh ? '已跳过（同名）' : 'Skipped'}</span>`;
              else if (tk.status === 'cancelled') stHtml = `<span class="muted">⊘ ${isZh ? '已取消' : 'Cancelled'}</span>`;
              else if (tk.status === 'failed') stHtml = `<span class="ft-status-err" title="${esc(tk.error)}">✕ ${esc(tk.error)}</span>`;
              const arrow = tk.direction === 'upload' ? '→' : '←';
              return `<div class="ft-q-row">
                <div class="ft-q-cell" title="${esc(tk.name)}"><span style="color:var(--accent);font-weight:700;margin-right:4px;">${arrow}</span>${esc(tk.name)}</div>
                <div class="ft-q-cell mono muted" style="text-align:right;">${tk.is_dir && total === 0 ? (isZh ? '文件夹' : 'Folder') : ftFormatBytes(total)}</div>
                <div class="ft-q-cell ft-q-path" title="${esc(lpath)}">${esc(lpath)}</div>
                <div class="ft-q-cell ft-q-path" title="${esc(rpath)}">${esc(rpath)}</div>
                <div class="ft-q-cell">${stHtml}</div>
              </div>`;
            }).join('')}
      </div>
    </div>
  `;
}

document.addEventListener('keydown', e => {
  if (e.key === 'Escape' && FT.open && document.activeElement?.tagName !== 'INPUT') {
    closeFileTransferWindow();
  }
});

// Make floating File Transfer window freely draggable by its titlebar
(function initFtDrag() {
  let drag = null;
  document.addEventListener('mousedown', e => {
    const bar = e.target?.closest?.('.ft-titlebar');
    if (!bar || e.target.closest('button')) return;
    const win = document.getElementById('ftWindow');
    if (!win) return;
    const r = win.getBoundingClientRect();
    win.style.left = r.left + 'px';
    win.style.top = r.top + 'px';
    win.style.margin = '0';
    drag = { win, dx: e.clientX - r.left, dy: e.clientY - r.top };
    e.preventDefault();
  });
  document.addEventListener('mousemove', e => {
    if (!drag) return;
    const x = Math.max(8, Math.min(window.innerWidth - 180, e.clientX - drag.dx));
    const y = Math.max(8, Math.min(window.innerHeight - 80, e.clientY - drag.dy));
    drag.win.style.left = x + 'px';
    drag.win.style.top = y + 'px';
  });
  document.addEventListener('mouseup', () => { drag = null; });
})();

