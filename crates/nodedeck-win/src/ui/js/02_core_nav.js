let S = null;
let selectedHostId = null;
let activeView = 'host'; // host | rooms | assist | settings
let settingsSubTab = 'host'; // host | account | general
let activeTab = 'overview'; // overview | remote | ops
let hostFilter = 'all';
let searchText = '';
let slurmFilter = 'idle';

async function runBtnAction(btnOrEvt, fn, busyText = null) {
  let el = null;
  if (btnOrEvt && btnOrEvt.nodeType === 1) el = btnOrEvt;
  else if (btnOrEvt && btnOrEvt.currentTarget && btnOrEvt.currentTarget.nodeType === 1) el = btnOrEvt.currentTarget;
  else if (typeof window.event !== 'undefined' && window.event && window.event.target) {
    el = window.event.target.closest ? window.event.target.closest('button') : null;
  }
  if (el) {
    if (el.dataset.busy === '1') return;
    el.dataset.busy = '1';
    el.disabled = true;
    el.classList.add('is-busy');
    el.dataset.origHtml = el.innerHTML;
    if (busyText) el.innerHTML = `<span class="btn-spin"></span><span>${esc(busyText)}</span>`;
    else el.insertAdjacentHTML('afterbegin', '<span class="btn-spin"></span>');
  }
  try {
    return await fn();
  } finally {
    if (el && document.body.contains(el)) {
      delete el.dataset.busy;
      el.disabled = false;
      el.classList.remove('is-busy');
      if (el.dataset.origHtml != null) el.innerHTML = el.dataset.origHtml;
      delete el.dataset.origHtml;
    }
  }
}

function navigateView(view, subTab = null) {
  activeView = view;
  if (view === 'rooms' && subTab) _coopTab = subTab === 'collab' ? 'rooms' : subTab;
  if (view === 'settings' && subTab) settingsSubTab = subTab;
  if (_coopPollTimer) { clearInterval(_coopPollTimer); _coopPollTimer = null; }
  renderSidebar();
  renderMain();
  if (view === 'rooms') {
    refreshCoopRoomsModal();
    refreshVoiceMicList();
    _coopPollTimer = setInterval(() => {
      if (activeView === 'rooms' && _coopTab === 'rooms') refreshCoopRoomsModal(true);
    }, 4000);
  } else if (view === 'assist') {
    refreshCoopRoomsModal();
    _coopPollTimer = setInterval(() => {
      if (activeView === 'assist') refreshCoopRoomsModal(true);
    }, 4000);
  } else if (view === 'settings' && settingsSubTab === 'host') {
    refreshLocalAccessPasswordUI();
  }
}

const I18N = {
  zh: {
    notSignedIn: '登录账号与自动组网',
    searchPlaceholder: '搜索主机名或 IP',
    all: '全部', online: '在线', gpu: 'GPU',
    onlineCount: (a, b) => `${a}/${b} 在线`,
    localHostOn: '本机被控 · 运行中', localHostOff: '打开本机被控',
    tabOverview: '概览', tabRemote: '远程与网络', tabOps: '工作区',
    openTerminal: '打开终端', remoteDesktop: '远程桌面', streamDesktop: '连接桌面',
    hostSettings: '主机配置', pair: '配对', wake: '唤醒',
    noHostTitle: '尚未配置设备',
    noHostSub: '自动兼容本机 ~/.ssh/config，也可登录账号自动同步名下所有组网节点。',
    addHost: '添加设备', signInAccount: '登录账号',
    resUsage: '资源占用', gpuSection: 'GPU 加速卡', slurmSection: 'Slurm 集群',
    procSection: '高负载进程', sortedByCpu: '按 CPU 排序',
    noMetrics: '后台将自动采集 SSH 实时监控数据；如持续无数据请检查 SSH 用户名/密钥。',
    readyConnect: '已就绪，点击即可直连', notPairedYet: '尚未配对', readyPill: '已就绪',
    resolution: '分辨率', refreshRate: '帧率', codec: '视频编码', hwaccel: '硬解',
    bitrate: '码率', auto: '自动', clipboardSync: '剪贴板无感同步', privacyScreen: '隐私屏模式', virtualDisplay: '独立虚拟屏',
    remoteApps: '远端应用', paired: '已配对', unpaired: '未配对',
    sunshineOffline: '被控端未响应',
    vscodeTitle: 'VS Code Remote-SSH', openVscode: '打开 VS Code',
    portForwardsTitle: '端口转发', addForward: '新增转发',
    sftpTitle: 'SFTP 文件浏览', upload: '上传', mkdir: '新建文件夹', upDir: '上级',
    localHostTitle: '本机 Windows 被控端', startHost: '启动被控端', stopHost: '停止被控端',
    saveAndApply: '保存并生效', close: '关闭', cancel: '取消', save: '保存',
    running: '运行中', stopped: '已停止',
    routingMode: '组网路由策略', latencyFirst: '延迟优先', qualityFirst: '清晰度优先',
    connInfo: '连接信息', sysInfo: '系统信息',
  },
  en: {
    notSignedIn: 'Sign In & Built-in Mesh',
    searchPlaceholder: 'Search hosts or IPs',
    all: 'All', online: 'Online', gpu: 'GPU',
    onlineCount: (a, b) => `${a}/${b} online`,
    localHostOn: 'Local Host · On', localHostOff: 'Enable Local Host',
    tabOverview: 'Overview', tabRemote: 'Desktop & Network', tabOps: 'Workspace',
    openTerminal: 'Terminal', remoteDesktop: 'Remote Desktop', streamDesktop: 'Stream Desktop',
    hostSettings: 'Host Settings', pair: 'Pair', wake: 'Wake',
    noHostTitle: 'No Devices Configured',
    noHostSub: 'Reads ~/.ssh/config automatically, or sign in to sync all mesh nodes.',
    addHost: 'Add Device', signInAccount: 'Sign In',
    resUsage: 'Resource Usage', gpuSection: 'GPU Accelerators', slurmSection: 'Slurm Cluster',
    procSection: 'Top Processes', sortedByCpu: 'Sorted by CPU',
    noMetrics: 'SSH metrics are collected automatically in the background; check SSH user/key if unavailable.',
    readyConnect: 'Ready to connect', notPairedYet: 'Not paired yet', readyPill: 'Ready',
    resolution: 'Res', refreshRate: 'FPS', codec: 'Codec', hwaccel: 'Decode',
    bitrate: 'Bitrate', auto: 'Auto', clipboardSync: 'Clipboard Sync', privacyScreen: 'Privacy Screen', virtualDisplay: 'Isolated Virtual Display',
    remoteApps: 'Remote Apps', paired: 'Paired', unpaired: 'Not Paired',
    sunshineOffline: 'Host Unreachable',
    vscodeTitle: 'VS Code Remote-SSH', openVscode: 'Open VS Code',
    portForwardsTitle: 'Port Forwards', addForward: 'Add Forward',
    sftpTitle: 'SFTP Browser', upload: 'Upload', mkdir: 'New Folder', upDir: 'Up',
    localHostTitle: 'Local Windows Host', startHost: 'Start Host', stopHost: 'Stop Host',
    saveAndApply: 'Save & Apply', close: 'Close', cancel: 'Cancel', save: 'Save',
    running: 'Running', stopped: 'Stopped',
    routingMode: 'Mesh Routing', latencyFirst: 'Latency First', qualityFirst: 'Quality First',
    connInfo: 'Connection', sysInfo: 'System',
  }
};

function lang() { return (S && S.settings && S.settings.language === 'en') ? 'en' : 'zh'; }
function t(key) { return I18N[lang()][key] ?? key; }
function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}

// 1:1 macOS AppTheme.avatarColor + HostAvatar symbolName
const AVATAR_PALETTE = [
  [31, 120, 115], // Teal
  [51, 97, 158],  // Cobalt
  [145, 97, 48],  // Ochre
  [112, 87, 140], // Plum
];
function hostAvatarHtml(host, sizeClass = 'sm') {
  const s = (host.alias || '') + ' ' + (host.platform || '');
  let sum = 0;
  for (let i = 0; i < (host.alias || '').length; i++) sum += host.alias.charCodeAt(i);
  const [r, g, b] = AVATAR_PALETTE[sum % AVATAR_PALETTE.length];
  const low = s.toLowerCase();
  let ico = ICO.server;
  if (/phone|ipad|iphone|android|termux/.test(low)) ico = ICO.phone;
  else if (/cluster|slurm|hpc/.test(low)) ico = ICO.cluster;
  else if (/gpu|rtx|a100|h100|4090|5090/.test(low)) ico = ICO.cpu;
  else if (/workstation|desktop|laptop|studio|mac|win/.test(low)) ico = ICO.desktop;
  else if (/cloud|vps|vm/.test(low)) ico = ICO.cloud;
  return `<div class="host-avatar ${sizeClass}" style="background:rgba(${r},${g},${b},0.18);border-color:rgba(${r},${g},${b},0.32);color:rgb(${Math.min(255,r+58)},${Math.min(255,g+58)},${Math.min(255,b+58)})">${ico}</div>`;
}

function severityColor(frac, baseHex) {
  if (frac >= 0.92) return '#c73b40';
  if (frac >= 0.80) return '#d6851f';
  return baseHex;
}

function meterBarHtml(frac, baseHex) {
  const f = Math.max(0, Math.min(1, frac || 0));
  const c = severityColor(f, baseHex);
  const w = f > 0 ? Math.max(2, f * 100) : 0;
  return `<div class="meter-track" style="background:${c}24"><div class="meter-fill" style="width:${w.toFixed(1)}%;background:${c}"></div></div>`;
}

function recommendedMbps(res, fps) {
  let dims = { '720p':[1280,720], '1080p':[1920,1080], '1440p':[2560,1440], '4k':[3840,2160] }[res];
  if (!dims && res === 'native') {
    const dpr = window.devicePixelRatio || 1;
    const sw = Math.min(3840, Math.max(1280, Math.round((window.screen?.width || 1920) * dpr)));
    const sh = Math.min(2160, Math.max(720, Math.round((window.screen?.height || 1080) * dpr)));
    dims = [sw, sh];
  }
  if (!dims) dims = [1920, 1080];
  // Match nodedeck_core::stream_math::recommended_bitrate_kbps exactly (2 Mbps steps, 4..120 Mbps)
  const pxScale = (dims[0] * dims[1]) / (1920 * 1080);
  const fpsScale = Math.max(fps || 60, 30) / 60;
  const rawKbps = 20000 * Math.pow(pxScale, 0.72) * Math.pow(fpsScale, 0.75);
  const roundedMbps = Math.round(rawKbps / 2000) * 2;
  return Math.max(4, Math.min(120, roundedMbps));
}

async function api(path, payload = null) {
  const opts = payload !== null
    ? { method: 'POST', headers: {'Content-Type':'application/json'}, body: JSON.stringify(payload) }
    : { method: 'GET' };
  const r = await fetch(path, opts);
  const data = await r.json();
  if (!r.ok || data.ok === false) {
    const err = new Error(data.error || `HTTP ${r.status}`);
    if (data.code) err.code = data.code;
    throw err;
  }
  if (data.state) S = data.state;
  return data;
}

function showBanner(msg, kind = 'ok') {
  // Defensive normalization in case any caller passes (kind, msg)
  if ((msg === 'ok' || msg === 'err' || msg === 'info') && typeof kind === 'string' && kind !== 'ok' && kind !== 'err' && kind !== 'info') {
    const tmp = msg;
    msg = kind;
    kind = tmp;
  }
  const text = String(msg || '').trim();
  if (!text) return;
  const k = (kind === 'err' || kind === 'info') ? kind : 'ok';
  const stack = document.getElementById('toastContainer');
  if (!stack) return;
  const item = document.createElement('div');
  item.className = `toast-item ${k}`;
  item.innerHTML = `<span style="line-height:1.45;word-break:break-word;">${esc(text)}</span><button style="color:inherit;font-weight:700;padding:0 4px;flex-shrink:0;" aria-label="Close">×</button>`;
  item.querySelector('button').onclick = () => item.remove();
  stack.appendChild(item);
  while (stack.children.length > 4) stack.firstElementChild.remove();
  setTimeout(() => { if (item.parentNode) item.remove(); }, k === 'err' ? 6500 : 4200);
}

function sortedFilteredHosts() {
  if (!S) return [];
  return [...S.hosts].filter(h => {
    const p = S.probes[h.id];
    if (hostFilter === 'online' && !(p && p.online)) return false;
    if (hostFilter === 'paired' && !(p && p.sunshine_paired)) return false;
    if (hostFilter === 'gpu' && !(p && p.metrics && p.metrics.gpus && p.metrics.gpus.length > 0)) return false;
    if (searchText) {
      const q = searchText.toLowerCase();
      const hay = `${h.alias} ${h.hostname} ${h.virtual_ip} ${h.lan_ip}`.toLowerCase();
      if (!hay.includes(q)) return false;
    }
    return true;
  }).sort((a, b) => {
    const ao = (getHostCaps(a, S.probes[a.id]).isSelf || S.probes[a.id]?.online) ? 1 : 0;
    const bo = (getHostCaps(b, S.probes[b.id]).isSelf || S.probes[b.id]?.online) ? 1 : 0;
    if (ao !== bo) return bo - ao;
    if (a.pinned !== b.pinned) return a.pinned ? -1 : 1;
    return a.alias.localeCompare(b.alias);
  });
}

function routeCapsuleClass(badge) {
  const l = (badge || '').toLowerCase();
  if (l.includes('p2p')) return 'p2p';
  if (l.includes('tcp') && l.includes('relay')) return 'tcp-relay';
  if (l.includes('relay')) return 'relay';
  return 'lan';
}

function renderSidebar() {
  if (!S) return;
  document.getElementById('btnLang').textContent = lang() === 'zh' ? 'EN' : '中';
  document.getElementById('btnSettings').title = lang() === 'zh' ? '本机与设置' : 'Host & Settings';
  const coopLbl = document.getElementById('coopRoomsLabel');
  if (coopLbl && !window._coopActiveSummary) {
    coopLbl.textContent = lang() === 'zh' ? '游戏联机' : 'Co-op Rooms';
  }
  const btnCoop = document.getElementById('btnCoopRooms');
  const btnAssist = document.getElementById('btnRemoteAssist');
  const btnLh = document.getElementById('btnLocalHost');
  if (btnCoop) btnCoop.classList.toggle('active', activeView === 'rooms');
  if (btnAssist) btnAssist.classList.toggle('active', activeView === 'assist');
  if (btnLh) btnLh.classList.toggle('active', activeView === 'settings');
  document.getElementById('searchInput').placeholder = t('searchPlaceholder');
  document.getElementById('btnSearchClear').classList.toggle('show', !!searchText);

  // Online, Paired & GPU counts
  let onCnt = 0, pairedCnt = 0, gpuCnt = 0;
  S.hosts.forEach(h => {
    const p = S.probes[h.id];
    if (p?.online) onCnt++;
    if (p?.sunshine_paired) pairedCnt++;
    if (p?.metrics?.gpus?.length > 0) gpuCnt++;
  });
  document.getElementById('onlineSummary').textContent = t('onlineCount')(onCnt, S.hosts.length);
  document.getElementById('sbOnlineDot').className = `dot ${onCnt > 0 ? 'on' : 'idle'}`;

  // Filter counts (1:1 macOS SidebarView & iPadOS HostListView)
  const counts = { all: S.hosts.length, online: onCnt, paired: pairedCnt, gpu: gpuCnt };
  document.querySelectorAll('#filterSeg button').forEach(b => {
    const f = b.dataset.filter;
    b.textContent = `${t(f)} ${counts[f]}`;
    b.classList.toggle('active', hostFilter === f);
  });

  // Account icon & compact mesh strip
  const m = S.mesh;
  document.getElementById('btnAccount').classList.toggle('signed-in', !!m.logged_in);
  const md = document.getElementById('meshDot');
  const mt = document.getElementById('meshTitle');
  const ms = document.getElementById('meshSub');
  const mb = document.getElementById('meshBadge');
  if (m.logged_in) {
    md.className = `dot ${m.daemon_running ? 'on' : 'warn'}`;
    mt.textContent = m.username;
    ms.textContent = m.virtual_ip || '';
    mb.className = `capsule compact ${m.daemon_running ? 'online' : 'relay'}`;
    mb.textContent = m.routing_mode === 'quality' ? t('qualityFirst') : t('latencyFirst');
  } else {
    md.className = 'dot idle';
    mt.textContent = t('notSignedIn');
    ms.textContent = '';
    mb.className = 'capsule compact';
    mb.textContent = 'Local';
  }

  // Live Release Auto-Update Quick Bar
  const upd = S.update || {};
  const updWrap = document.getElementById('updateQuickWrap');
  const updLbl = document.getElementById('updateQuickLabel');
  if (updWrap && updLbl) {
    if (upd.has_update) {
      updWrap.style.display = 'block';
      if (upd.state === 'downloading' && upd.total_bytes > 0) {
        const pct = Math.min(100, Math.round((upd.bytes_received / upd.total_bytes) * 100));
        updLbl.textContent = lang() === 'zh' ? `正在更新 v${upd.latest_version} (${pct}%)` : `Updating v${upd.latest_version} (${pct}%)`;
      } else if (upd.state === 'verifying' || upd.state === 'installing') {
        updLbl.textContent = lang() === 'zh' ? `正在安装 v${upd.latest_version}…` : `Installing v${upd.latest_version}…`;
      } else {
        updLbl.textContent = lang() === 'zh' ? `发现新版本 v${upd.latest_version} · 一键更新` : `Update v${upd.latest_version} · 1-Click`;
      }
    } else {
      updWrap.style.display = 'none';
    }
  }

  // Local Host / Settings Quick Bar
  const lhObj = S.local_host || {};
  const lhFull = !!lhObj.full_ready;
  const lhRun = !!lhObj.running;
  document.getElementById('lhQuickDot').className = `dot lg ${lhFull ? 'on' : (lhRun ? 'warn' : 'idle')}`;
  document.getElementById('icoLocalHost').style.color = lhFull ? 'var(--online)' : 'var(--accent)';
  document.getElementById('lhQuickLabel').textContent = lhFull
    ? (lang()==='zh' ? '本机与设置 · 已就绪' : 'Host & Settings · Ready')
    : (lang()==='zh' ? '本机与设置' : 'Host & Settings');

  // Live background sync footer label
  const liveLbl = document.getElementById('liveSyncLabel');
  if (liveLbl) liveLbl.textContent = lang() === 'zh' ? '实时监测' : 'Live Sync';

  // Host list (1:1 HostRow — color-coded Cloud Blue vs Local SSH Amber!)
  const listEl = document.getElementById('hostList');
  const items = sortedFilteredHosts();
  if (!selectedHostId && items.length > 0) selectedHostId = items[0].id;

  listEl.innerHTML = items.map(h => {
    const p = S.probes[h.id];
    const caps = getHostCaps(h, p);
    const isCloud = h.source === 'account' || !!(h.device_id && h.device_id.length > 0);
    const online = caps.isSelf || !!(p && p.online);
    const addr = p?.active_address || h.virtual_ip || h.hostname || h.lan_ip || '';
    const rb = caps.isSelf ? 'Local' : (p?.route_badge || (h.virtual_ip ? 'Mesh' : 'Direct'));
    const lat = caps.isSelf
      ? (lang()==='zh' ? '本机' : 'Local')
      : (p?.latency_ms != null && online ? `${Math.round(p.latency_ms)} ms` : (p && !online ? 'Offline' : '--'));
    let utilHtml = '';
    if (p?.metrics) {
      if (p.metrics.gpus && p.metrics.gpus.length > 0) {
        const maxG = Math.round(Math.max(...p.metrics.gpus.map(g => g.utilization_pct || 0)));
        utilHtml = `<div class="host-row-util gpu">GPU ${maxG}%</div>`;
      } else {
        utilHtml = `<div class="host-row-util">CPU ${Math.round(p.metrics.cpu_pct || 0)}%</div>`;
      }
    } else if (online && !caps.isSelf) {
      if (p?.sunshine_reachable) {
        utilHtml = `<div class="host-row-util" style="color:var(--accent)">${lang()==='zh'?'桌面就绪':'Desktop'}</div>`;
      } else if (caps.platformLabel) {
        utilHtml = `<div class="host-row-util">${esc(caps.platformLabel)}</div>`;
      }
    }
    const srcBadge = isCloud
      ? `<span class="src-badge-cloud" style="display:inline-flex;align-items:center;gap:3px;"><span style="display:inline-flex;width:10px;height:10px;">${ICO.cloud}</span>${lang()==='zh' ? '云端' : 'Cloud'}</span>`
      : `<span class="src-badge-local" style="display:inline-flex;align-items:center;gap:3px;"><span style="display:inline-flex;width:10px;height:10px;">${ICO.terminal}</span>SSH</span>`;
    return `<div class="host-row ${isCloud ? 'src-cloud' : 'src-local'} ${!online ? 'is-offline' : ''} ${activeView === 'host' && h.id === selectedHostId ? 'active' : ''}" data-id="${esc(h.id)}">
      ${hostAvatarHtml(h, 'sm')}
      <div class="host-row-mid">
        <div class="host-row-top">
          ${h.pinned ? `<span style="color:var(--accent);display:inline-flex">${ICO.pin}</span>` : ''}
          <span class="host-row-alias">${esc(h.alias)}</span>
          ${srcBadge}
          ${caps.isSelf ? `<span class="capsule compact online" style="font-size:9px;padding:0 5px;">${lang()==='zh'?'本设备':'This Device'}</span>` : ''}
          ${p?.sunshine_busy ? `<span class="capsule compact relay" style="font-size:9px;padding:0 5px;background:rgba(245,158,11,0.18);color:#d97706;" title="${lang()==='zh'?'该主机正在被远控中（同一主机仅允许单端控制）':'Host is currently in an active remote session'}">${lang()==='zh'?'控制中':'In Use'}</span>` : ''}
          <span class="dot ${online ? 'on' : (p ? 'off' : 'idle')}"></span>
        </div>
        <div class="host-row-bot">
          <span class="capsule compact ${routeCapsuleClass(rb)}">${esc(rb)}</span>
          <span class="host-row-ip">${esc(addr)}</span>
        </div>
      </div>
      <div class="host-row-right">
        <div class="host-row-lat ${p && !online ? 'off' : ''}">${esc(lat)}</div>
        ${utilHtml}
      </div>
    </div>`;
  }).join('');

  listEl.querySelectorAll('.host-row').forEach(el => {
    el.onclick = () => {
      activeView = 'host';
      if (_coopPollTimer) { clearInterval(_coopPollTimer); _coopPollTimer = null; }
      selectedHostId = el.dataset.id;
      const hObj = S.hosts.find(x => x.id === selectedHostId);
      const pObj = S.probes[selectedHostId] || {};
      if (hObj) {
        const c = getHostCaps(hObj, pObj);
        if (c.platform === 'windows' && !c.sshReachable && !c.isSelf) activeTab = 'remote';
        else if (!c.supportsSSH && activeTab === 'ops') activeTab = 'remote';
      }
      renderSidebar();
      renderMain();
      if (!S.probes[selectedHostId]) probeSelected();
    };
    el.oncontextmenu = (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      showHostContextMenu(ev, el.dataset.id);
    };
  });
}

function hideHostContextMenu() {
  document.getElementById('hostCtxMenu')?.remove();
}

function showHostContextMenu(ev, hostId) {
  hideHostContextMenu();
  const h = (S?.hosts || []).find(x => x.id === hostId);
  if (!h) return;
  const p = S.probes[h.id] || {};
  const caps = getHostCaps(h, p);
  const isZh = lang() === 'zh';
  const addr = p.active_address || h.virtual_ip || h.hostname || h.lan_ip || '';
  const sshPort = h.ssh_port || 22;
  const sshCmd = h.ssh_user ? `ssh ${h.ssh_user}@${addr}${sshPort !== 22 ? ' -p ' + sshPort : ''}` : `ssh ${addr}`;
  const isCloud = h.source === 'account' || !!(h.device_id && h.device_id.length > 0);

  const items = [];
  if (caps.isSelf) {
    items.push({ label: isZh ? '本机与设置…' : 'Host & Settings…', fn: () => navigateView('settings', 'host') });
  } else {
    if (caps.supportsRemoteDesktop !== false) {
      items.push({ label: isZh ? '连接远程桌面' : 'Connect Remote Desktop', fn: () => launchStreamNow(h.id) });
    }
    if (caps.supportsSSH) {
      items.push({ label: isZh ? '在终端中打开' : 'Open in Terminal', fn: () => openTerminalNow(h.id) });
    }
    if (caps.supportsFiles !== false && !caps.isMobile) {
      items.push({ label: isZh ? '文件传输' : 'File Transfer', fn: () => openFileTransferWindow(h.id) });
    }
    if (caps.supportsSSH) {
      items.push({ label: isZh ? '在 VS Code 中打开…' : 'Open in VS Code…', fn: () => openVscodeNow(h.id) });
    }
    if (caps.supportsRemoteDesktop !== false) {
      items.push({
        label: isZh ? '配对码认证…' : 'Pair with Code…',
        fn: () => openHostAccessPromptModal(h.id, () => probeSelected())
      });
    }
    if (!caps.isMobile) {
      items.push({ label: isZh ? '唤醒主机' : 'Wake Host', fn: () => wakeHostNow(h.id) });
    }
    items.push({ sep: true });
    items.push({ label: h.pinned ? (isZh ? '取消置顶' : 'Unpin Host') : (isZh ? '置顶显示' : 'Pin to Top'), fn: () => togglePinHost(h.id) });
    items.push({ sep: true });
    if (caps.supportsSSH) {
      items.push({
        label: isZh ? '复制 SSH 命令' : 'Copy SSH Command',
        fn: () => { navigator.clipboard?.writeText(sshCmd).catch(()=>{}); showBanner((isZh ? '已复制 ' : 'Copied ') + sshCmd, 'info'); }
      });
    }
    items.push({
      label: isZh ? '复制主机地址' : 'Copy Host Address',
      fn: () => { navigator.clipboard?.writeText(addr).catch(()=>{}); showBanner((isZh ? '已复制 ' : 'Copied ') + addr, 'info'); }
    });
    items.push({ sep: true });
    items.push({ label: isZh ? '编辑设备…' : 'Edit Device…', fn: () => openHostEditor(h.id) });
    items.push({
      label: isCloud ? (isZh ? '删除设备（同步云端）' : 'Delete (Sync to Cloud)') : (isZh ? '删除设备…' : 'Delete Device…'),
      danger: true,
      fn: () => deleteHostNow(h.id)
    });
  }

  const menu = document.createElement('div');
  menu.id = 'hostCtxMenu';
  menu.className = 'ctx-menu';
  items.forEach(it => {
    if (it.sep) {
      const sep = document.createElement('div');
      sep.className = 'ctx-sep';
      menu.appendChild(sep);
      return;
    }
    const btn = document.createElement('button');
    btn.className = 'ctx-item' + (it.danger ? ' danger' : '');
    btn.textContent = it.label;
    btn.onclick = (e) => {
      e.stopPropagation();
      hideHostContextMenu();
      it.fn();
    };
    menu.appendChild(btn);
  });

  document.body.appendChild(menu);
  const rect = menu.getBoundingClientRect();
  const x = Math.min(ev.clientX, Math.max(8, window.innerWidth - rect.width - 8));
  const y = Math.min(ev.clientY, Math.max(8, window.innerHeight - rect.height - 8));
  menu.style.left = `${x}px`;
  menu.style.top = `${y}px`;
}

document.addEventListener('click', hideHostContextMenu);
document.addEventListener('keydown', e => { if (e.key === 'Escape') hideHostContextMenu(); });
window.addEventListener('resize', hideHostContextMenu);
window.addEventListener('scroll', hideHostContextMenu, true);

function isLinuxHost() {
  return (S?.host_platform || '').toLowerCase() === 'linux';
}
function hostOsLabel() {
  return isLinuxHost() ? 'Linux' : 'Windows';
}

function getHostCaps(host, p) {
  const myVip = (S?.mesh?.virtual_ip || '').toLowerCase();
  const hVip = (host.virtual_ip || '').toLowerCase();
  const hHost = (host.hostname || '').toLowerCase();
  const isSelf = !!(p?.is_current_device)
    || (!!myVip && (hVip === myVip || hHost === myVip));
  const rawPlat = (host.platform || p?.metrics?.os_name || '').toLowerCase();
  let platform = 'unknown';
  if (isSelf) platform = isLinuxHost() ? 'linux' : 'windows';
  else if (rawPlat.includes('win')) platform = 'windows';
  else if (rawPlat.includes('mac') || rawPlat.includes('darwin')) platform = 'macos';
  else if (rawPlat.includes('ios') || rawPlat.includes('ipad') || rawPlat.includes('iphone')) platform = 'ios';
  else if (rawPlat.includes('android')) platform = 'android';
  else if (rawPlat.includes('linux') || rawPlat.includes('ubuntu') || rawPlat.includes('debian')) platform = 'linux';
  const isMobile = platform === 'ios' || platform === 'android';
  const sshReachable = !!(p?.ssh_reachable || p?.metrics);
  const fileAgentReachable = !!(p?.file_agent_reachable);
  const supportsRemoteDesktop = !isSelf && !isMobile;
  const supportsSSH = !isSelf && !isMobile && (platform !== 'windows' || sshReachable);
  const supportsFileTransfer = !isSelf && !isMobile && (supportsSSH || fileAgentReachable);
  const platformLabel = {
    windows: 'Windows', macos: 'macOS', linux: 'Linux', ios: 'iOS / iPadOS', android: 'Android', unknown: ''
  }[platform] || '';
  return { isSelf, platform, platformLabel, isMobile, sshReachable, fileAgentReachable, supportsRemoteDesktop, supportsSSH, supportsFileTransfer };
}

