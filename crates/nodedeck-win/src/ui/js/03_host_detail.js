function renderMain() {
  const pane = document.getElementById('mainPane');
  if (!S) return;
  lastMainFingerprint = computeMainFingerprint();

  if (activeView === 'rooms') {
    const isZh = lang() === 'zh';
    pane.innerHTML = `<div class="detail-wrap">
      <div class="view-header">
        <h1 class="view-title"><span style="color:var(--accent);display:inline-flex;">${ICO.gamepad}</span>${isZh ? '游戏联机' : 'Co-op Rooms'}</h1>
        <button class="btn" onclick="runBtnAction(this, () => refreshCoopRoomsModal())">${ICO.refresh} ${isZh ? '刷新' : 'Refresh'}</button>
      </div>
      <div id="coopModalBody"><div class="muted" style="padding:20px;text-align:center;">${isZh ? '正在加载…' : 'Loading…'}</div></div>
    </div>`;
    renderCoopRoomsBody(_coopLoggedIn);
    return;
  }

  if (activeView === 'assist') {
    const isZh = lang() === 'zh';
    pane.innerHTML = `<div class="detail-wrap">
      <div class="view-header">
        <h1 class="view-title"><span style="color:var(--accent);display:inline-flex;">${ICO.assist}</span>${isZh ? '远程协助' : 'Remote Assistance'}</h1>
        <button class="btn" onclick="runBtnAction(this, () => refreshCoopRoomsModal())">${ICO.refresh} ${isZh ? '刷新' : 'Refresh'}</button>
      </div>
      <div id="assistModalBody"><div class="muted" style="padding:20px;text-align:center;">${isZh ? '正在加载…' : 'Loading…'}</div></div>
    </div>`;
    renderRemoteAssistBody(_coopLoggedIn);
    return;
  }

  if (activeView === 'settings') {
    renderSettingsInlineView(pane);
    return;
  }

  const host = S.hosts.find(h => h.id === selectedHostId);
  if (!host) {
    pane.innerHTML = `<div class="empty-state">
      <div style="color:var(--tertiary);transform:scale(2.2);margin-bottom:8px;">${ICO.terminal}</div>
      <div style="font-size:17px;font-weight:600;color:var(--text)">${t('noHostTitle')}</div>
      <div style="max-width:400px;font-size:12.5px;line-height:1.55">${t('noHostSub')}</div>
      <div style="display:flex;gap:8px;margin-top:6px;">
        <button class="btn prominent" onclick="openHostEditor(null)">${ICO.plus} ${t('addHost')}</button>
        <button class="btn" onclick="navigateView('settings', 'account')">${ICO.user} ${t('signInAccount')}</button>
      </div>
    </div>`;
    return;
  }

  const p = S.probes[host.id] || {};
  const m = p.metrics;
  const caps = getHostCaps(host, p);
  const isOnline = caps.isSelf || !!p.online;
  const fwds = S.port_forwards.filter(f => f.host_id === host.id);
  const activeFwdCnt = fwds.filter(f => S.active_forward_ids.includes(f.id)).length;
  const netBadge = (caps.supportsSSH ? activeFwdCnt : 0) + (p.sunshine_paired ? 1 : 0);
  const rb = caps.isSelf ? 'Local' : (p.route_badge || (host.virtual_ip ? 'Mesh' : 'Direct'));
  const activeAddr = p.active_address || host.virtual_ip || host.hostname || host.lan_ip || '';
  const loginTarget = (caps.isSelf || !caps.supportsSSH)
    ? activeAddr
    : `${host.ssh_user ? host.ssh_user + '@' : ''}${activeAddr}${host.ssh_port && host.ssh_port !== 22 ? ':' + host.ssh_port : ''}`;

  if (!caps.supportsSSH && activeTab === 'ops') {
    activeTab = 'remote';
  }

  const showHeroWake = !!(host.device_id && (!p?.online || !p?.sunshine_reachable));
  let primaryBtns = '';
  if (caps.isSelf) {
    primaryBtns = `<button class="btn prominent" onclick="navigateView('settings', 'host')">${ICO.sliders} ${lang()==='zh'?'本机被控设置':'Local Host Settings'}</button>`;
  } else if (caps.isMobile) {
    primaryBtns = '';
  } else if (!caps.supportsSSH) {
    primaryBtns = `<button class="btn prominent ${busyActions['stream']?'is-busy':''}" ${busyActions['stream']?'disabled':''} onclick="launchStreamNow('${esc(host.id)}')">${busyActions['stream']?'<span class="btn-spin"></span>':ICO.playDisplay} ${busyActions['stream'] ? (lang()==='zh'?'连接中…':'Connecting…') : t('remoteDesktop')}</button>
      ${busyActions['stream'] ? `<button class="btn danger" onclick="cancelStreamConnect()">${lang()==='zh'?'取消连接':'Cancel'}</button>` : ''}
      ${caps.supportsFileTransfer ? `<button class="btn" onclick="openFileTransferWindow('${esc(host.id)}')">${ICO.transfer} ${lang()==='zh'?'文件传输':'File Transfer'}</button>` : ''}
      ${showHeroWake ? `<button class="btn ${busyActions['wake']?'is-busy':''}" ${busyActions['wake']?'disabled':''} onclick="wakeHostNow('${esc(host.id)}')" title="${lang()==='zh'?'唤醒远端主机（WoL / 启动被控服务）':'Wake remote host (WoL / activate host service)'}">${busyActions['wake']?'<span class="btn-spin"></span>':ICO.bolt} ${busyActions['wake'] ? (lang()==='zh'?'唤醒中…':'Waking…') : t('wake')}</button>` : ''}`;
  } else {
    primaryBtns = `<button class="btn prominent" onclick="runBtnAction(this, () => openTerminalNow('${esc(host.id)}'))">${ICO.terminal} ${t('openTerminal')}</button>
      <button class="btn ${busyActions['stream']?'is-busy':''}" ${busyActions['stream']?'disabled':''} onclick="launchStreamNow('${esc(host.id)}')">${busyActions['stream']?'<span class="btn-spin"></span>':ICO.playDisplay} ${busyActions['stream'] ? (lang()==='zh'?'连接中…':'Connecting…') : t('remoteDesktop')}</button>
      ${busyActions['stream'] ? `<button class="btn danger" onclick="cancelStreamConnect()">${lang()==='zh'?'取消连接':'Cancel'}</button>` : ''}
      <button class="btn" onclick="openFileTransferWindow('${esc(host.id)}')">${ICO.transfer} ${lang()==='zh'?'文件传输':'File Transfer'}</button>
      ${showHeroWake ? `<button class="btn ${busyActions['wake']?'is-busy':''}" ${busyActions['wake']?'disabled':''} onclick="wakeHostNow('${esc(host.id)}')" title="${lang()==='zh'?'唤醒远端主机（WoL / 启动被控服务）':'Wake remote host (WoL / activate host service)'}">${busyActions['wake']?'<span class="btn-spin"></span>':ICO.bolt} ${busyActions['wake'] ? (lang()==='zh'?'唤醒中…':'Waking…') : t('wake')}</button>` : ''}`;
  }

  let html = `<div class="detail-wrap">
    <!-- Hero Header (1:1 HostDetailView.swift) -->
    <div class="host-header">
      <div class="host-id-block">
        ${hostAvatarHtml(host, 'lg')}
        <div class="host-id-meta">
          <div class="host-alias-row">
            <h1 class="host-alias-h1">${esc(host.alias)}</h1>
            ${caps.isSelf ? `<span class="capsule online" style="font-size:11px;">${lang()==='zh'?'本设备':'This Device'}</span>` : (caps.platformLabel ? `<span class="capsule" style="font-size:11px;">${esc(caps.platformLabel)}</span>` : '')}
          </div>
          <div class="host-target-row">${ICO.network} <span>${esc(loginTarget)}</span></div>
          <div class="host-pills-row">
            <span class="capsule ${isOnline ? 'online' : 'offline'}">
              <span class="dot md ${isOnline ? 'on' : 'off'}"></span>
              ${isOnline ? 'Online' : 'Offline'}
            </span>
            <span class="capsule mono ${routeCapsuleClass(rb)}">${esc(rb)}</span>
            ${!caps.isSelf && p.latency_ms != null && isOnline ? `<span class="rtt-chip">${ICO.bolt} ${Math.round(p.latency_ms)} ms</span>` : ''}
            ${!caps.isSelf && !caps.isMobile && p.sunshine_reachable
              ? `<span class="capsule ${p.sunshine_paired ? 'online' : 'relay'}">${p.sunshine_paired ? t('paired') : t('unpaired')}</span>`
              : ''}
            ${p.sunshine_busy
              ? `<span class="capsule relay" style="background:rgba(245,158,11,0.16);color:#d97706;border-color:rgba(245,158,11,0.35);" title="${lang()==='zh'?'该主机当前正在被其他设备控制，同一主机仅支持单端控制':'Host currently in remote session (single-controller limit)'}">${lang()==='zh'?'远控中':'In Remote Session'}</span>`
              : ''}
          </div>
        </div>
      </div>

      <div class="action-bar">
        ${primaryBtns}
        <button class="btn icon-only ${host.pinned ? 'pinned' : ''}" onclick="togglePinHost('${esc(host.id)}')" title="Pin">${ICO.pin}</button>
        <button class="btn icon-only" onclick="openHostEditor('${esc(host.id)}')" title="Edit">${ICO.edit}</button>
      </div>
    </div>`;

  if (!caps.isSelf && !caps.isMobile) {
    html += `
    <!-- Capability-Aware Segmented Pill Bar (1:1 HostDetailView.swift) -->
    <div class="tab-bar">
      <button class="tab-pill ${activeTab === 'overview' ? 'active' : ''}" onclick="switchTab('overview')">
        ${ICO.gauge} ${t('tabOverview')}
      </button>
      <button class="tab-pill ${activeTab === 'remote' ? 'active' : ''}" onclick="switchTab('remote')">
        ${ICO.playDisplay} ${caps.supportsSSH ? t('tabRemote') : t('remoteDesktop')}
        ${netBadge > 0 ? `<span class="tab-badge">${netBadge}</span>` : ''}
      </button>
      ${caps.supportsSSH ? `<button class="tab-pill ${activeTab === 'ops' ? 'active' : ''}" onclick="switchTab('ops')">
        ${ICO.folder} ${t('tabOps')}
      </button>` : ''}
    </div>`;
  }

  if (caps.isSelf) {
    const lh = S.local_host || {};
    const osLbl = hostOsLabel();
    html += `<div class="card card-pad">
      <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;margin-bottom:10px;">
        <div>
          <div style="font-size:15px;font-weight:600;margin-bottom:4px;">${lang()==='zh'?`当前设备（${osLbl}）`:`This Device (${osLbl})`}</div>
          <div class="muted" style="font-size:12.5px;line-height:1.5;">${lh.full_ready
            ? (lang()==='zh'?'远程桌面与被控服务已就绪。':'Remote desktop host is ready.')
            : (lang()==='zh'?'一键开启本机远程桌面与网络放行。':'Enable remote desktop host & network rules.')}</div>
        </div>
        <div style="display:flex;gap:8px;flex-wrap:wrap;">
          <button class="btn prominent ${busyActions['activate_full']?'is-busy':''}" ${busyActions['activate_full']?'disabled':''} onclick="activateFullWindowsNow(false)">${busyActions['activate_full']?'<span class="btn-spin"></span>':ICO.bolt} ${busyActions['activate_full'] ? (lang()==='zh'?'配置中…':'Applying…') : (lh.full_ready ? (lang()==='zh'?'重新同步服务':'Re-sync Host') : (lang()==='zh'?'开启被控服务':'Enable Host'))}</button>
          <button class="btn" onclick="navigateView('settings', 'host')">${lang()==='zh'?'密码与设置':'Password & Settings'}</button>
        </div>
      </div>
      <div style="display:flex;gap:22px;flex-wrap:wrap;border-top:1px solid var(--border);padding-top:10px;">
        <div><div class="muted" style="font-size:11px;">${lang()==='zh'?'组网 IP':'Mesh IP'}</div><div class="mono" style="font-size:13px;margin-top:2px;">${esc(activeAddr || '—')}</div></div>
        <div><div class="muted" style="font-size:11px;">${lang()==='zh'?'远程桌面主机':'Remote Desktop'}</div><div style="font-size:13px;font-weight:600;margin-top:2px;color:${lh.running?'var(--online)':'var(--warning)'}">${lh.running ? (lang()==='zh'?'运行中':'Running') : (lang()==='zh'?'未启动':'Stopped')}</div></div>
        <div><div class="muted" style="font-size:11px;">${lang()==='zh'?'虚拟组网':'Mesh Network'}</div><div style="font-size:13px;font-weight:600;margin-top:2px;color:${lh.mesh_running?'var(--online)':'var(--warning)'}">${lh.mesh_running ? (lang()==='zh'?'已连接':'Connected') : (lang()==='zh'?'未启动':'Stopped')}</div></div>
      </div>
    </div>`;
  } else if (caps.isMobile) {
    html += `<div class="card card-pad">
      <div style="font-size:15px;font-weight:600;margin-bottom:6px;">${lang()==='zh'?`移动客户端设备（${caps.platformLabel}）`:`Mobile Client Peer (${caps.platformLabel})`}</div>
      <div class="muted" style="font-size:12.5px;line-height:1.55;margin-bottom:12px;">${lang()==='zh'?'该设备仅作为移动控制端加入组网，不提供远程桌面被控端或 SSH 服务。':'This mobile device joins your mesh as a client only and does not expose Remote Desktop host or SSH services.'}</div>
      <div style="display:flex;gap:24px;flex-wrap:wrap;">
        <div><div class="muted" style="font-size:11px;">${lang()==='zh'?'网络地址':'Address'}</div><div class="mono" style="font-size:13px;margin-top:2px;">${esc(activeAddr || '—')}</div></div>
        <div><div class="muted" style="font-size:11px;">${lang()==='zh'?'连通状态':'Reachability'}</div><div style="font-size:13px;font-weight:600;margin-top:2px;color:${isOnline?'var(--online)':'var(--muted)'}">${isOnline ? (lang()==='zh'?'组网可达':'Reachable on Mesh') : (lang()==='zh'?'离线':'Offline')}</div></div>
      </div>
    </div>`;
  } else if (activeTab === 'overview') {
    html += renderOverviewTab(host, p, m, caps);
  } else if (activeTab === 'remote') {
    html += renderRemoteTab(host, p, fwds, caps);
  } else {
    html += renderWorkspaceTab(host, p);
  }

  html += `</div>`;
  pane.innerHTML = html;
}

function renderOverviewTab(host, p, m, caps) {
  caps = caps || getHostCaps(host, p);
  if (!m) {
    if (p.online) {
      const via = p.sunshine_reachable
        ? (lang()==='zh' ? '远程桌面端口可达' : 'Desktop Port OK')
        : (p.mesh_reachable ? (lang()==='zh' ? 'EasyTier 组网在线' : 'Mesh Peer Online') : (lang()==='zh' ? 'ICMP Ping 可达' : 'Ping Reachable'));
      return `<div class="card card-pad">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;margin-bottom:10px;">
          <div>
            <div style="font-size:14.5px;font-weight:600;color:var(--online);margin-bottom:3px;">${lang()==='zh'?'设备在线 · 已识别可用能力':'Device Online · Available Capabilities'}</div>
            <div class="muted" style="font-size:12.5px;line-height:1.5;">${caps.platform==='windows'
              ? (lang()==='zh'?'Windows 设备未开启 SSH 服务不影响使用，可直接连接远程桌面。':'Windows SSH is optional; Remote Desktop works directly over LAN or Mesh.')
              : (lang()==='zh'?'网络已连通，当前未采集到 SSH 系统指标，但远程桌面仍可直接使用。':'Host is reachable on the network; Remote Desktop can be used directly without SSH.')}</div>
          </div>
          <button class="btn prominent" onclick="switchTab('remote')">${ICO.playDisplay} ${lang()==='zh'?'打开远程桌面':'Open Remote Desktop'}</button>
        </div>
        <div style="display:flex;gap:24px;flex-wrap:wrap;border-top:1px solid var(--border);padding-top:10px;font-size:12.5px;">
          <div><span class="muted">${lang()==='zh'?'目标系统':'Platform'}: </span><strong>${esc(caps.platformLabel || 'Desktop')}</strong></div>
          <div><span class="muted">${lang()==='zh'?'网络连通':'Network'}: </span><strong style="color:var(--online)">${esc(via)}</strong></div>
          <div><span class="muted">${lang()==='zh'?'远程桌面':'Remote Desktop'}: </span><strong>${p.sunshine_reachable ? (lang()==='zh'?'就绪':'Ready') : (lang()==='zh'?'可唤醒/配对':'Wake / Pair')}</strong></div>
          <div><span class="muted">SSH: </span><span class="muted">${lang()==='zh'?'未开启':'Unavailable'}</span></div>
        </div>
      </div>` + renderInfoPanels(host, p, null);
    }
    return `<div class="card card-pad">
      <div style="font-weight:600;margin-bottom:6px;">${t('resUsage')}</div>
      <div class="muted" style="font-size:12.5px;line-height:1.55;">${t('noMetrics')}</div>
      ${p.last_error ? `<div class="mono" style="margin-top:8px;color:var(--warning);font-size:11.5px;">${esc(p.last_error)}</div>` : ''}
    </div>` + renderInfoPanels(host, p, null);
  }

  const cpuFrac = (m.cpu_pct || 0) / 100;
  const memFrac = m.mem_total_mb > 0 ? (m.mem_used_mb / m.mem_total_mb) : 0;
  const diskFrac = (m.disk_pct || 0) / 100;
  const load1 = parseFloat(m.load_1m) || 0;
  const loadFrac = m.cpu_cores > 0 ? Math.min(1, load1 / m.cpu_cores) : 0;

  let out = `
    <div class="section-block">
      <div class="section-hdr">
        <div class="section-title-group">
          <span class="section-title">${t('resUsage')}</span>
          <span class="section-detail">${esc(m.os_name || '')}</span>
        </div>
      </div>
      <div class="metric-grid">
        <div class="metric-tile">
          <div class="metric-tile-top"><span>CPU</span><span style="color:var(--cpu)">${ICO.cpu}</span></div>
          <div class="metric-tile-val">${Math.round(m.cpu_pct || 0)}%</div>
          ${meterBarHtml(cpuFrac, '#1a8a7a')}
          <div class="metric-tile-sub">${m.cpu_cores} cores · load ${esc(m.load_1m)}</div>
        </div>
        <div class="metric-tile">
          <div class="metric-tile-top"><span>Memory</span><span style="color:var(--memory)">${ICO.memory}</span></div>
          <div class="metric-tile-val">${Math.round(memFrac * 100)}%</div>
          ${meterBarHtml(memFrac, '#c77326')}
          <div class="metric-tile-sub">${(m.mem_used_mb/1024).toFixed(1)} / ${(m.mem_total_mb/1024).toFixed(1)} GB</div>
        </div>
        <div class="metric-tile">
          <div class="metric-tile-top"><span>Disk (/)</span><span style="color:var(--disk)">${ICO.drive}</span></div>
          <div class="metric-tile-val">${Math.round(m.disk_pct || 0)}%</div>
          ${meterBarHtml(diskFrac, '#2e6bb3')}
          <div class="metric-tile-sub">${Math.max(0, m.disk_total_gb - m.disk_used_gb).toFixed(1)} GB free of ${m.disk_total_gb.toFixed(1)} GB</div>
        </div>
        <div class="metric-tile">
          <div class="metric-tile-top"><span>Load</span><span style="color:var(--load)">${ICO.wave}</span></div>
          <div class="metric-tile-val">${esc(m.load_1m)}</div>
          ${meterBarHtml(loadFrac, '#ab4a4f')}
          <div class="metric-tile-sub">5m ${esc(m.load_5m)} · 15m ${esc(m.load_15m)}</div>
        </div>
      </div>
    </div>`;

  // GPU Accelerators (1:1 GPURow)
  if (m.gpus && m.gpus.length > 0) {
    out += `<div class="section-block">
      <div class="section-hdr">
        <div class="section-title-group">
          <span class="section-title">${t('gpuSection')}</span>
          <span class="section-detail">${m.gpus.length} ${lang()==='zh'?'张设备':'device(s)'}</span>
        </div>
      </div>
      <div class="card">
        ${m.gpus.map(g => {
          const vp = g.memory_total_mb > 0 ? (g.memory_used_mb / g.memory_total_mb) : 0;
          const isAmd = (g.name || '').toLowerCase().includes('amd') || (g.name || '').toLowerCase().includes('radeon');
          const barCol = isAmd ? '#c7473d' : '#1a8a7a';
          return `<div class="gpu-row">
            <div class="gpu-row-top">
              <div class="gpu-name">
                <span style="color:${barCol}">${ICO.cpu}</span>
                <span>GPU ${g.index} · ${esc(g.name)}</span>
                ${g.state === 'suspended' ? '<span class="capsule compact">Suspended</span>' : ''}
              </div>
              <div class="gpu-stats">
                <span>${Math.round(g.utilization_pct || 0)}%</span>
                <span>${(g.memory_used_mb/1024).toFixed(1)} / ${(g.memory_total_mb/1024).toFixed(1)} GB</span>
                ${g.temperature_c != null ? `<span>${Math.round(g.temperature_c)}°C</span>` : ''}
                ${g.power_watts != null ? `<span>${Math.round(g.power_watts)}W</span>` : ''}
              </div>
            </div>
            ${meterBarHtml(vp, barCol)}
          </div>`;
        }).join('')}
      </div>
    </div>`;
  }

  // Slurm Cluster
  if (m.slurm_nodes && m.slurm_nodes.length > 0) {
    const idleCnt = m.slurm_nodes.filter(n => n.state.toLowerCase().includes('idle')).length;
    const allocCnt = m.slurm_nodes.filter(n => n.state.toLowerCase().includes('alloc')).length;
    const mixCnt = m.slurm_nodes.filter(n => n.state.toLowerCase().includes('mix')).length;
    const filtered = m.slurm_nodes.filter(n => {
      const st = n.state.toLowerCase();
      if (slurmFilter === 'idle') return st.includes('idle');
      if (slurmFilter === 'partial') return st.includes('mix');
      if (slurmFilter === 'full') return st.includes('alloc');
      return true;
    });
    out += `<div class="section-block">
      <div class="section-hdr">
        <div class="section-title-group">
          <span class="section-title">${t('slurmSection')}</span>
          <span class="section-detail">${m.slurm_nodes.length} nodes · ${idleCnt} idle · ${allocCnt + mixCnt} occupied</span>
        </div>
        <div class="seg-picker">
          ${[['idle',`Idle ${idleCnt}`],['partial',`Mix ${mixCnt}`],['full',`Alloc ${allocCnt}`],['all',`All ${m.slurm_nodes.length}`]].map(([k,lbl]) =>
            `<button class="${slurmFilter===k?'active':''}" onclick="slurmFilter='${k}';renderMain();">${lbl}</button>`
          ).join('')}
        </div>
      </div>
      <div class="card" style="overflow-x:auto;">
        <table class="nd-table">
          <thead><tr><th>Node</th><th>State</th><th class="num">CPUs</th><th>GRES</th><th>Partition</th></tr></thead>
          <tbody>
            ${filtered.slice(0, 24).map(n => {
              const st = n.state.toLowerCase();
              const cls = st.includes('idle') ? 'online' : (st.includes('mix') ? 'relay' : 'offline');
              return `<tr>
                <td class="mono">${esc(n.name)}</td>
                <td><span class="capsule compact ${cls}">${esc(n.state)}</span></td>
                <td class="num">${n.cpus_alloc}/${n.cpus_total}</td>
                <td class="mono muted">${esc(n.gres || '—')}</td>
                <td class="muted">${esc(n.partition)}</td>
              </tr>`;
            }).join('') || `<tr><td colspan="5" class="muted" style="text-align:center;padding:18px;">No nodes match filter</td></tr>`}
          </tbody>
        </table>
      </div>
    </div>`;
  }

  // Top Processes (1:1 HostDetailView.swift line 667)
  if (m.top_processes && m.top_processes.length > 0) {
    out += `<div class="section-block">
      <div class="section-hdr">
        <div class="section-title-group">
          <span class="section-title">${t('procSection')}</span>
          <span class="section-detail">${t('sortedByCpu')}</span>
        </div>
      </div>
      <div class="card">
        <table class="nd-table">
          <thead><tr><th>${lang()==='zh'?'进程与参数':'Command & Arguments'}</th><th class="num" style="width:72px;">CPU</th><th class="num" style="width:72px;">${lang()==='zh'?'内存':'Memory'}</th></tr></thead>
          <tbody>
            ${m.top_processes.map(pr => `<tr>
              <td class="cmd-cell" title="${esc(pr.command)}">${esc(pr.command)}</td>
              <td class="num" style="color:${pr.cpu_pct > 50 ? 'var(--load)' : 'var(--text)'}">${pr.cpu_pct.toFixed(1)}%</td>
              <td class="num muted">${pr.mem_pct.toFixed(1)}%</td>
            </tr>`).join('')}
          </tbody>
        </table>
      </div>
    </div>`;
  }

  out += renderInfoPanels(host, p, m);
  return out;
}

function renderInfoPanels(host, p, m) {
  const addr = p.active_address || host.virtual_ip || host.hostname || '—';
  return `<div class="info-grid">
    <div class="card">
      <div class="info-panel-title">${t('connInfo')}</div>
      <div class="info-kv"><span class="info-k">Alias</span><span class="info-v mono">${esc(host.alias)}</span></div>
      <div class="info-kv"><span class="info-k">Host</span><span class="info-v mono">${esc(addr)}</span></div>
      <div class="info-kv"><span class="info-k">Mesh IP</span><span class="info-v mono">${esc(host.virtual_ip || '—')}</span></div>
      <div class="info-kv"><span class="info-k">User</span><span class="info-v mono">${esc(host.ssh_user || 'Default')}</span></div>
      <div class="info-kv"><span class="info-k">SSH Port</span><span class="info-v mono">${host.ssh_port || 22}</span></div>
      <div class="info-kv"><span class="info-k">Identity</span><span class="info-v mono">${esc(host.identity_file || 'Default key')}</span></div>
      <div class="info-kv"><span class="info-k">Sunshine</span><span class="info-v mono">${host.http_port} / ${host.https_port}</span></div>
    </div>
    <div class="card">
      <div class="info-panel-title">${t('sysInfo')}</div>
      <div class="info-kv"><span class="info-k">OS</span><span class="info-v">${esc(m?.os_name || host.platform || '—')}</span></div>
      <div class="info-kv"><span class="info-k">Kernel</span><span class="info-v mono">${esc(m?.kernel || '—')}</span></div>
      <div class="info-kv"><span class="info-k">Arch</span><span class="info-v mono">${esc(m?.arch || '—')}</span></div>
      <div class="info-kv"><span class="info-k">Uptime</span><span class="info-v">${esc(m?.uptime_text || '—')}</span></div>
      <div class="info-kv"><span class="info-k">Swap</span><span class="info-v">${m && m.swap_total_mb > 0 ? `${(m.swap_used_mb/1024).toFixed(1)} / ${(m.swap_total_mb/1024).toFixed(1)} GB` : 'Disabled'}</span></div>
      <div class="info-kv"><span class="info-k">RTT</span><span class="info-v mono">${p.latency_ms != null ? Math.round(p.latency_ms) + ' ms' : '--'}</span></div>
    </div>
  </div>`;
}

// Tab 2: Desktop & Network (1:1 RemoteDesktopSectionView.swift + PortForwardSectionView.swift)
function renderRemoteTab(host, p, fwds, caps) {
  caps = caps || getHostCaps(host, p);
  const addr = p.active_address || host.virtual_ip || host.hostname;
  const estMbps = host.auto_bitrate ? recommendedMbps(host.resolution, host.fps) : Math.round((host.custom_bitrate_kbps || 20000) / 1000);

  return `
    <div class="section-block">
      <div class="section-hdr">
        <div class="section-title-group">
          <span class="section-title">${t('remoteDesktop')}</span>
          <span class="section-detail">${p.sunshine_paired ? t('readyConnect') : (lang()==='zh' ? '同账号设备默认免密一键直连；若对方开启二次密码验证则首次输入配对码' : 'Same-account devices connect in 1 click; if host requires a secondary password, enter its pairing code once')}</span>
        </div>
        <div style="display:flex;gap:6px;">
          ${caps.platform === 'linux' && caps.supportsSSH ? `<button class="btn sm" onclick="openEncoderModal('${esc(host.id)}')">${ICO.sliders} ${t('hostSettings')}</button>` : ''}
        </div>
      </div>

      <div class="card">
        <div class="rd-top">
          <div class="rd-sun-badge">${ICO.sun}</div>
          <div style="flex:1;min-width:140px;">
            <div style="display:flex;align-items:center;gap:7px;">
              <span style="font-size:13.5px;font-weight:600;">${esc(host.alias)}</span>
              ${p.sunshine_paired
                ? `<span class="capsule compact online">${t('readyPill')}</span>`
                : `<span class="capsule compact ${p.sunshine_reachable?'relay':'offline'}">${p.sunshine_reachable ? (lang()==='zh'?'需密码验证':'Password Required') : t('sunshineOffline')}</span>`}
            </div>
            <div class="mono muted" style="font-size:11.5px;margin-top:2px;">${esc(addr)}:${host.http_port}</div>
          </div>
          <div style="display:flex;gap:7px;">
            <button class="btn ${busyActions['stream']?'is-busy':''}" ${busyActions['stream']?'disabled':''} onclick="launchSecondaryDisplayNow('${esc(host.id)}')" title="${lang()==='zh'?'将本机作为远端主机的无线扩展副屏（自动匹配本屏分辨率与全屏）':'Use this device as a wireless extended secondary display'}">${lang()==='zh'?'无线副屏':'Side Display'}</button>
            <button class="btn prominent ${busyActions['stream']?'is-busy':''}" ${busyActions['stream']?'disabled':''} onclick="launchStreamNow('${esc(host.id)}')">${busyActions['stream']?'<span class="btn-spin"></span>':ICO.playDisplay} ${busyActions['stream'] ? (lang()==='zh'?'连接中…':'Connecting…') : t('streamDesktop')}</button>
            ${busyActions['stream'] ? `<button class="btn danger" onclick="cancelStreamConnect()">${lang()==='zh'?'取消连接':'Cancel'}</button>` : ''}
          </div>
        </div>

        <div class="divider"></div>

        <!-- 1:1 macOS Segmented Resolution & FPS Pickers + Mbps -->
        <div class="rd-controls">
          <div class="rd-seg-group">
            <span class="rd-seg-label">${t('resolution')}</span>
            <div class="seg-picker">
              ${[['720p','720p'],['1080p','1080p'],['1440p','1440p'],['4k','4K'],['native','Native']].map(([v,lbl]) =>
                `<button class="${host.resolution===v?'active':''}" onclick="updateHostPref('${esc(host.id)}',{resolution:'${v}'})">${lbl}</button>`
              ).join('')}
            </div>
          </div>

          <div class="rd-seg-group">
            <span class="rd-seg-label">${t('refreshRate')}</span>
            <div class="seg-picker">
              ${[30,60,120,144,165].map(v =>
                `<button class="${host.fps===v?'active':''}" onclick="updateHostPref('${esc(host.id)}',{fps:${v}})">${v}Hz</button>`
              ).join('')}
            </div>
          </div>

          <div style="flex:1"></div>
          <span class="mono muted" style="font-size:11px;">${estMbps} Mbps</span>
        </div>

        <div class="rd-extra">
          <label style="display:inline-flex;align-items:center;gap:6px;">
            <span class="muted">${t('codec')}</span>
            <select onchange="updateHostPref('${esc(host.id)}',{codec:this.value})">
              ${[['auto','Auto'],['hevc','HEVC'],['h264','H.264'],['av1','AV1']].map(([v,l]) => `<option value="${v}" ${host.codec===v?'selected':''}>${l}</option>`).join('')}
            </select>
          </label>
          <label style="display:inline-flex;align-items:center;gap:6px;">
            <span class="muted">${t('hwaccel')}</span>
            <select onchange="updateHostPref('${esc(host.id)}',{hwaccel:this.value})">
              ${(isLinuxHost()
                ? [['auto','Auto (VAAPI/NVDEC)'],['vaapi','VAAPI (Intel/AMD)'],['cuda','NVDEC (CUDA)'],['none','Software']]
                : [['auto','Auto (D3D11VA/DXVA2/CUDA)'],['d3d11va','D3D11VA'],['dxva2','DXVA2'],['cuda','CUDA'],['none','Software']]
              ).map(([v,l]) => `<option value="${v}" ${host.hwaccel===v?'selected':''}>${l}</option>`).join('')}
            </select>
          </label>
          <label style="display:inline-flex;align-items:center;gap:5px;cursor:pointer;">
            <input type="checkbox" ${host.auto_bitrate?'checked':''} onchange="updateHostPref('${esc(host.id)}',{auto_bitrate:this.checked})" />
            <span>${t('auto')} ${t('bitrate')}</span>
          </label>
          ${!host.auto_bitrate ? `<input type="number" class="input mono" style="width:68px" min="2" max="100" value="${Math.round(host.custom_bitrate_kbps/1000)}" onchange="updateHostPref('${esc(host.id)}',{custom_bitrate_kbps:Number(this.value)*1000})" />` : ''}
          <label style="display:inline-flex;align-items:center;gap:5px;cursor:pointer;">
            <input type="checkbox" ${host.clipboard_sync?'checked':''} onchange="updateHostPref('${esc(host.id)}',{clipboard_sync:this.checked})" />
            <span>${t('clipboardSync')}</span>
          </label>
          <label style="display:inline-flex;align-items:center;gap:5px;cursor:pointer;">
            <input type="checkbox" ${host.privacy_screen?'checked':''} onchange="updateHostPref('${esc(host.id)}',{privacy_screen:this.checked})" />
            <span>${t('privacyScreen')}</span>
          </label>
          <label style="display:inline-flex;align-items:center;gap:5px;cursor:pointer;">
            <input type="checkbox" ${host.virtual_display?'checked':''} onchange="updateHostPref('${esc(host.id)}',{virtual_display:this.checked})" />
            <span>${t('virtualDisplay')}</span>
          </label>
          <label style="display:inline-flex;align-items:center;gap:5px;cursor:pointer;" title="${lang()==='zh'?'连接 Mac 或异形屏主机时自动按本机 16:9 等屏幕比例创建虚拟屏，全屏无黑边，断开自动还原':'Automatically match local monitor aspect ratio (e.g. 16:9 on macOS via virtual display) with zero black bars; auto-restores on disconnect'}">
            <input type="checkbox" ${host.match_client_aspect !== false ? 'checked' : ''} onchange="updateHostPref('${esc(host.id)}',{match_client_aspect:this.checked})" />
            <span>${t('matchClientAspect')}</span>
          </label>
          <div class="rd-seg-group" style="margin-left:auto;">
            <span class="rd-seg-label">${lang()==='zh'?'副屏方位':'Side'}</span>
            <div class="seg-picker">
              ${[['left',lang()==='zh'?'左':'L'],['right',lang()==='zh'?'右':'R'],['top',lang()==='zh'?'上':'T'],['bottom',lang()==='zh'?'下':'B']].map(([v,lbl]) =>
                `<button class="${(host.extend_placement||'right')===v?'active':''}" onclick="updateHostPref('${esc(host.id)}',{extend_placement:'${v}'})">${lbl}</button>`
              ).join('')}
            </div>
          </div>
        </div>
      </div>
    </div>

    ${caps.supportsSSH ? `<!-- Port Forwards Section (1:1 PortForwardSectionView.swift) -->
    <div class="section-block">
      <div class="section-hdr">
        <div class="section-title-group">
          <span class="section-title">${t('portForwardsTitle')}</span>
          <span class="section-detail">${fwds.length} rules</span>
        </div>
        <button class="btn sm prominent" onclick="openForwardModal('${esc(host.id)}')">${ICO.plus} ${t('addForward')}</button>
      </div>
      <div class="card">
        ${fwds.length === 0
          ? `<div class="muted" style="padding:14px 16px;font-size:12px;">Jupyter (8888), TensorBoard (6006), WebUI (7860), SOCKS5 (1080)...</div>`
          : fwds.map(f => {
              const on = S.active_forward_ids.includes(f.id);
              const desc = f.direction === 'socks' ? `-D 127.0.0.1:${f.local_port}`
                : (f.direction === 'remote' ? `-R :${f.remote_port} -> :${f.local_port}` : `-L 127.0.0.1:${f.local_port} -> ${f.remote_host}:${f.remote_port}`);
              return `<div class="row-item">
                <div>
                  <div style="font-weight:600;display:flex;align-items:center;gap:6px;">
                    <span>${esc(f.name)}</span>
                    ${on ? '<span class="capsule compact online">Active</span>' : ''}
                  </div>
                  <div class="mono muted" style="font-size:11.5px;margin-top:2px;">${esc(desc)}</div>
                </div>
                <div style="display:flex;gap:6px;">
                  ${on && f.direction === 'local' ? `<button class="btn sm" onclick="openUrl('http://127.0.0.1:${f.local_port}')">Open</button>` : ''}
                  <button class="btn sm ${on?'danger':'prominent'}" onclick="runBtnAction(this, () => toggleForward('${esc(f.id)}'))">${on ? 'Stop' : 'Start'}</button>
                  <button class="btn sm" onclick="runBtnAction(this, () => deleteForward('${esc(f.id)}'))">×</button>
                </div>
              </div>`;
            }).join('')}
      </div>
    </div>` : ''}`;
}

// Tab 3: Workspace (VS Code + SMB + SFTP)
function renderWorkspaceTab(host, p) {
  const defaultPath = (host.recent_vscode_paths && host.recent_vscode_paths[0]) || '/home';
  const addr = p.active_address || host.virtual_ip || host.hostname;
  return `
    <div class="section-block">
      <div class="section-hdr">
        <div class="section-title-group">
          <span class="section-title">${t('vscodeTitle')}</span>
        </div>
        <div style="display:flex;gap:6px;">
          <button class="btn sm" onclick="openTerminalNow('${esc(host.id)}')">${ICO.terminal} ${t('openTerminal')}</button>
          <button class="btn sm" onclick="openSmbNow('${esc(addr)}','${esc(host.ssh_user||'')}')">${ICO.folder} ${isLinuxHost() ? `SFTP (${esc(addr)})` : `SMB (\\\\${esc(addr)})`}</button>
        </div>
      </div>
      <div class="card card-pad">
        <div style="display:flex;gap:8px;">
          <input class="input mono" id="vscodePathInput" style="flex:1" value="${esc(defaultPath)}" placeholder="/home/user/project" />
          <button class="btn prominent" onclick="runBtnAction(this, () => openVscodeNow('${esc(host.id)}'))">${t('openVscode')}</button>
        </div>
        ${(host.recent_vscode_paths||[]).length ? `<div style="display:flex;gap:6px;flex-wrap:wrap;margin-top:10px;">
          ${host.recent_vscode_paths.map(rp => `<button class="btn sm mono" onclick="runBtnAction(this, () => openVscodeNow('${esc(host.id)}','${esc(rp)}'))">${esc(rp)}</button>`).join('')}
        </div>` : ''}
      </div>
    </div>

    <div class="section-block">
      <div class="section-hdr">
        <div class="section-title-group">
          <span class="section-title">${lang()==='zh' ? '双栏文件互传' : 'Dual-Pane File Transfer'}</span>
        </div>
      </div>
      <div class="card card-pad" style="display:flex;align-items:center;justify-content:space-between;gap:14px;">
        <div style="display:flex;align-items:center;gap:12px;min-width:0;">
          <div style="width:36px;height:36px;border-radius:9px;background:rgba(20,133,117,0.16);color:var(--accent);display:inline-flex;align-items:center;justify-content:center;flex-shrink:0;">
            ${ICO.transfer}
          </div>
          <div style="min-width:0;">
            <div style="font-size:13.5px;font-weight:600;color:var(--text);">${lang()==='zh' ? `本地 ↔ ${esc(host.alias)} 文件传输` : `Local ↔ ${esc(host.alias)} File Transfer`}</div>
            <div style="font-size:11.5px;color:var(--secondary);margin-top:2px;">
              ${lang()==='zh' ? '左右双栏浏览本地与远程目录，支持双向直传、文件夹递归传输、多选与实时传输列表' : 'Side-by-side local & remote browser with bidirectional recursive transfers, multi-select, and live queue'}
            </div>
          </div>
        </div>
        <button class="btn prominent" onclick="openFileTransferWindow('${esc(host.id)}')" style="flex-shrink:0;">
          ${ICO.transfer} ${lang()==='zh' ? '打开文件传输' : 'Open Transfer'}
        </button>
      </div>
    </div>`;
}

// ---- Actions ----
function switchTab(tab) {
  activeTab = tab;
  renderMain();
}
let isProbingAll = false;
let busyActions = {};

function setBtnBusy(key, busy) {
  busyActions[key] = busy;
}

async function probeSelected() {
  if (!selectedHostId || busyActions['probe']) return;
  busyActions['probe'] = true;
  try { await api('/api/probe', { host_id: selectedHostId }); }
  catch {}
  finally {
    busyActions['probe'] = false;
    renderSidebar();
    syncMainIfChanged();
  }
}
async function probeAll() {
  if (isProbingAll) return;
  isProbingAll = true;
  try { await api('/api/probe_all', {}); }
  catch {}
  finally {
    isProbingAll = false;
    renderSidebar();
    syncMainIfChanged();
  }
}
async function updateHostPref(hostId, patch) {
  try { await api('/api/hosts/prefs', { host_id: hostId, ...patch }); renderMain(); }
  catch (e) { showBanner(e.message, 'err'); }
}
async function togglePinHost(hostId) {
  await api('/api/hosts/pin', { host_id: hostId });
  renderSidebar(); renderMain();
}
let _pendingHostAuthCallback = null;
let _hostAccessCache = { password: '', authorized_count: 0, revealed: false, require_same_account_password: false };

function openHostAccessPromptModal(hostId, onAuthorized) {
  const host = (S.hosts || []).find(x => x.id === hostId);
  const name = host ? (host.alias || host.hostname || hostId) : hostId;
  const isZh = lang() === 'zh';
  _pendingHostAuthCallback = onAuthorized;
  openModal(`
    <div class="modal-hdr"><span>${isZh ? '输入配对码（主机访问密码）' : 'Host Pairing Code (Access Password)'}</span><button onclick="closeModal()">×</button></div>
    <div class="muted" style="font-size:12.5px;margin-bottom:12px;">
      ${isZh
        ? `请输入 <b>${esc(name)}</b> 的本机访问密码 / 配对码（可在对方「本机与设置」中查看）。`
        : `Enter the local pairing code / access password for <b>${esc(name)}</b> (shown in Host & Settings).`}
    </div>
    <div class="field">
      <label>${isZh ? '配对码（访问密码）' : 'Pairing Code'}</label>
      <input class="input mono" id="hostAccessPwdInput" type="password" placeholder="${isZh ? '例如：7K4M-9P2X' : 'e.g. 7K4M-9P2X'}" onkeydown="if(event.key==='Enter')runBtnAction(document.getElementById('btnSubmitHostPwd'), () => submitHostAccessPwd('${esc(hostId)}'))" />
    </div>
    <label class="chk" style="margin:6px 0 8px;"><input type="checkbox" id="hostAccessRememberChk" checked /> ${isZh ? '记住此设备（更新或重启后依然无感直连）' : 'Remember this device (persists across host updates)'}</label>
    <div id="hostAccessErr" style="color:var(--critical);font-size:12px;min-height:16px;"></div>
    <div class="modal-footer">
      <button class="btn" onclick="closeModal()">${isZh ? '取消' : 'Cancel'}</button>
      <button class="btn prominent" id="btnSubmitHostPwd" onclick="runBtnAction(this, () => submitHostAccessPwd('${esc(hostId)}'))">${isZh ? '验证并连接' : 'Verify & Connect'}</button>
    </div>
  `);
  setTimeout(() => document.getElementById('hostAccessPwdInput')?.focus(), 40);
}

async function submitHostAccessPwd(hostId) {
  const inp = document.getElementById('hostAccessPwdInput');
  const errEl = document.getElementById('hostAccessErr');
  const pwd = (inp?.value || '').trim();
  if (!pwd) return;
  if (errEl) errEl.textContent = '';
  try {
    const remember = document.getElementById('hostAccessRememberChk')?.checked !== false;
    await api('/api/hosts/authorize', { host_id: hostId, password: pwd, remember });
    const cb = _pendingHostAuthCallback;
    _pendingHostAuthCallback = null;
    closeModal();
    if (typeof cb === 'function') cb();
  } catch (e) {
    if (errEl) errEl.textContent = e.message || (lang() === 'zh' ? '访问密码错误' : 'Invalid access password');
    inp?.select();
  }
}

function openRememberPasswordModal(hostId) {
  const host = (S.hosts || []).find(x => x.id === hostId);
  const name = host ? (host.alias || host.hostname || hostId) : hostId;
  const isZh = lang() === 'zh';
  openModal(`
    <div class="modal-hdr"><span>${isZh ? '记住此主机密码？' : 'Remember This Host?'}</span><button onclick="closeModal()">×</button></div>
    <div style="font-size:13px;margin-bottom:14px;">
      ${isZh
        ? `已连通 <b>${esc(name)}</b>。记住后下次将直接连接，选「仅本次」则在断开后失效。`
        : `Connected to <b>${esc(name)}</b>. Remember for seamless future access, or choose One-Time.`}
    </div>
    <div class="modal-footer">
      <button class="btn" onclick="closeModal()">${isZh ? '仅本次' : 'One-Time'}</button>
      <button class="btn prominent" onclick="runBtnAction(this, () => confirmRememberHostAuth('${esc(hostId)}'))">${isZh ? '记住密码' : 'Remember'}</button>
    </div>
  `);
}

async function confirmRememberHostAuth(hostId) {
  try {
    await api('/api/hosts/remember-auth', { host_id: hostId });
    closeModal();
    showBanner(lang() === 'zh' ? '已记住此主机访问密码' : 'Host password remembered', 'ok');
  } catch (e) {
    showBanner(e.message, 'err');
  }
}

function openStreamBusyModal(hostId, appTitle, secondaryDisplay = false) {
  const host = S?.hosts?.find(h => h.id === hostId);
  const name = host?.alias || hostId;
  const isZh = lang() === 'zh';
  window._pendingStreamTakeover = () => {
    closeModal();
    if (secondaryDisplay) {
      launchSecondaryDisplayNow(hostId, true);
    } else {
      launchStreamNow(hostId, appTitle, true);
    }
  };
  openModal(`
    <div class="modal-hdr"><span>${isZh ? `「${esc(name)}」正在被远控中` : `"${esc(name)}" Is Already in Use`}</span><button onclick="closeModal()">×</button></div>
    <div style="font-size:13px;line-height:1.65;color:var(--text);margin-bottom:14px;">
      <p style="margin:0 0 10px;">${isZh
        ? `<strong>${esc(name)}</strong> 当前已有其他设备正在远程控制。为保证键鼠焦点与桌面安全，同一主机不支持多人同时控制（不同设备间如 1→2、3→4 可并行互不干扰）。`
        : `<strong>${esc(name)}</strong> is currently controlled by another device. A single host cannot be controlled by two clients simultaneously (independent pairs like 1→2 and 3→4 run in parallel).`}</p>
      <p style="margin:0;color:var(--secondary);font-size:12px;">${isZh
        ? '继续连接将接管当前会话并断开原控制端。'
        : 'Continuing will take over the session and disconnect the previous controller.'}</p>
    </div>
    <div class="modal-footer">
      <button class="btn" onclick="closeModal()">${isZh ? '取消' : 'Cancel'}</button>
      <button class="btn danger" onclick="window._pendingStreamTakeover && window._pendingStreamTakeover()">${isZh ? '接管并连接' : 'Take Over & Connect'}</button>
    </div>
  `);
}

let _streamCancelRequested = false;

async function cancelStreamConnect() {
  _streamCancelRequested = true;
  showBanner(lang() === 'zh' ? '正在取消连接并恢复远端状态…' : 'Cancelling connection…', 'info');
  try {
    await api('/api/stream/stop', {});
  } catch (_) {}
  setBtnBusy('stream', false);
  renderMain();
}

async function launchSecondaryDisplayNow(hostId, forceTakeover = false) {
  if (busyActions['stream']) return;
  const h = (S?.hosts || []).find(x => x.id === hostId);
  const placement = h?.extend_placement || 'right';
  _streamCancelRequested = false;
  setBtnBusy('stream', true);
  renderMain();
  showBanner(lang() === 'zh' ? '正在启动无线扩展副屏…' : 'Launching wireless secondary display…', 'info');
  try {
    const res = await api('/api/stream/start', {
      host_id: hostId,
      app_title: 'Desktop',
      force_takeover: !!forceTakeover,
      secondary_display: true,
      placement,
    });
    showBanner(res.message || (lang() === 'zh' ? '无线副屏已启动' : 'Wireless secondary display started'), 'ok');
    if (res.prompt_remember) {
      openRememberPasswordModal(hostId);
    }
  } catch (e) {
    if (e.code === 'HOST_AUTH_REQUIRED') {
      setBtnBusy('stream', false);
      renderMain();
      openHostAccessPromptModal(hostId, () => launchSecondaryDisplayNow(hostId, forceTakeover));
      return;
    }
    if (e.code === 'HOST_STREAM_BUSY') {
      setBtnBusy('stream', false);
      renderMain();
      openStreamBusyModal(hostId, 'Desktop', true);
      return;
    }
    if (_streamCancelRequested || (e.message && e.message.includes('已取消连接'))) {
      showBanner(lang() === 'zh' ? '已取消连接' : 'Connection cancelled', 'info');
    } else {
      showBanner(e.message, 'err');
    }
  }
  finally { _streamCancelRequested = false; setBtnBusy('stream', false); renderMain(); }
}

async function launchStreamNow(hostId, appTitle = null, forceTakeover = false) {
  if (busyActions['stream']) return;
  _streamCancelRequested = false;
  setBtnBusy('stream', true);
  renderMain();
  showBanner(lang() === 'zh' ? '正在启动远程桌面…' : 'Launching remote desktop…', 'info');
  try {
    const res = await api('/api/stream/start', { host_id: hostId, app_title: appTitle, force_takeover: !!forceTakeover });
    showBanner(res.message || (lang() === 'zh' ? '远程桌面已启动' : 'Remote desktop started'), 'ok');
    if (res.prompt_remember) {
      openRememberPasswordModal(hostId);
    }
  } catch (e) {
    if (e.code === 'HOST_AUTH_REQUIRED') {
      setBtnBusy('stream', false);
      renderMain();
      openHostAccessPromptModal(hostId, () => launchStreamNow(hostId, appTitle, forceTakeover));
      return;
    }
    if (e.code === 'HOST_STREAM_BUSY') {
      setBtnBusy('stream', false);
      renderMain();
      openStreamBusyModal(hostId, appTitle);
      return;
    }
    if (_streamCancelRequested || (e.message && e.message.includes('已取消连接'))) {
      showBanner(lang() === 'zh' ? '已取消连接' : 'Connection cancelled', 'info');
    } else {
      showBanner(e.message, 'err');
    }
  }
  finally { _streamCancelRequested = false; setBtnBusy('stream', false); renderMain(); }
}
async function wakeHostNow(hostId) {
  if (busyActions['wake']) return;
  setBtnBusy('wake', true);
  renderMain();
  showBanner(lang() === 'zh' ? '正在发送唤醒信号…' : 'Sending wake signal…', 'info');
  try {
    const res = await api('/api/host/wake', { host_id: hostId });
    showBanner(res.message || (lang() === 'zh' ? '已发送唤醒信号' : 'Wake signal sent'), 'ok');
    setTimeout(probeSelected, 1500);
  } catch (e) { showBanner(e.message, 'err'); }
  finally { setBtnBusy('wake', false); renderMain(); }
}
async function openTerminalNow(hostId) {
  try { await api('/api/ops/terminal', { host_id: hostId }); }
  catch (e) { showBanner(e.message, 'err'); }
}
async function openVscodeNow(hostId, pathOverride = null) {
  const rp = pathOverride ?? (document.getElementById('vscodePathInput')?.value || '/home');
  try { await api('/api/ops/vscode', { host_id: hostId, remote_path: rp }); renderMain(); }
  catch (e) { showBanner(e.message, 'err'); }
}
function openUrl(url) { api('/api/ops/open_url', { url }).catch(()=>{}); }
function openSmbNow(addr, sshUser = '') {
  const target = isLinuxHost()
    ? `sftp://${sshUser ? sshUser + '@' : ''}${addr}`
    : `\\\\${addr}`;
  api('/api/ops/explorer', { path: target }).catch(()=>{});
}
async function toggleForward(id) {
  try { await api('/api/forwards/toggle', { id }); renderMain(); }
  catch (e) { showBanner(e.message, 'err'); }
}
async function deleteForward(id) {
  await api('/api/forwards/delete', { id });
  renderMain();
}

