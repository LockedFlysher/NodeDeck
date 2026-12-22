function openUserAgreementModal(requireAcceptance = false) {
  const isZh = lang() === 'zh';
  openModal(`
    <div class="modal-hdr">
      <span>${isZh ? 'NodeDeck 用户须知、用户协议与开源致谢' : 'NodeDeck User Notice, Terms & Open-Source Credits'}</span>
      ${requireAcceptance ? '' : '<button onclick="closeModal(true)">×</button>'}
    </div>
    <div style="max-height:420px;overflow:auto;padding-right:4px;font-size:12.5px;line-height:1.6;">
      <div class="card card-pad" style="margin-bottom:10px;border-color:rgba(16,185,129,0.35);">
        <div style="font-weight:700;margin-bottom:6px;">💚 ${isZh ? '一、开源软件借用与合规致谢' : '1. Open-Source Acknowledgments & License Compliance'}</div>
        <div class="muted" style="font-size:12px;margin-bottom:8px;">
          ${isZh
            ? 'NodeDeck 怀着诚挚的敬意借用并集成了以下优秀开源项目（完整源码与许可声明详见 GitHub 仓库 LICENSE 与 THIRD_PARTY_LICENSES.md）：'
            : 'NodeDeck respectfully builds upon and integrates the following open-source projects (see LICENSE and THIRD_PARTY_LICENSES.md):'}
        </div>
        <div style="display:grid;gap:6px;font-size:12px;">
          <div><strong>• Sunshine（日 · 远程桌面被控端引擎）</strong> <span class="capsule compact online">GPL-3.0</span><br/><span class="muted">${isZh ? '内置无头被控端 nodedeck-host 基于开源 LizardByte/Sunshine 编译与适配。' : 'Embedded headless remote desktop host engine built from LizardByte/Sunshine.'}</span></div>
          <div><strong>• Moonlight / moonlight-common-c（月 · 串流客户端协议）</strong> <span class="capsule compact online">GPL-3.0</span><br/><span class="muted">${isZh ? '五端低延迟硬件加速串流客户端借用并集成开源 moonlight-stream 协议库。' : 'Low-latency streaming client protocol powered by moonlight-stream/moonlight-common-c.'}</span></div>
          <div><strong>• EasyTier（去中心化 P2P 虚拟局域网组网）</strong> <span class="capsule compact online">LGPL-3.0</span><br/><span class="muted">${isZh ? '跨网 UDP 打洞与朋友开黑虚拟局域网组网能力由纯 Rust 开源项目 EasyTier 驱动。' : 'Pure-Rust P2P virtual LAN mesh networking powered by EasyTier.'}</span></div>
          <div><strong>• FFmpeg / SDL2 / libopus / OpenSSL</strong> <span class="capsule compact">GPL/LGPL · zlib · BSD · Apache-2.0</span><br/><span class="muted">${isZh ? '用于硬件视频解码渲染、低延迟 Opus 音频编解码与 TLS 加密。' : 'Hardware video decoding/rendering, Opus audio, and TLS encryption.'}</span></div>
        </div>
      </div>

      <div class="card card-pad" style="margin-bottom:10px;">
        <div style="font-weight:700;margin-bottom:6px;">🔒 ${isZh ? '二、安全与隐私须知（同账号联机零越权）' : '2. Security & Privacy Notice (Zero Auto-Trust)'}</div>
        <ul style="margin:0;padding-left:18px;color:var(--secondary);font-size:12px;display:grid;gap:5px;">
          <li>${isZh ? '<strong>合法授权使用</strong>：仅限在本人拥有或已获设备所有者明确许可的设备上使用远程控制、文件传输、剪贴板同步与 SSH 功能，严禁任何未授权远程访问或违规用途。' : '<strong>Authorized Use Only</strong>: Use remote desktop, file transfer, clipboard sync, and SSH strictly on devices you own or are explicitly authorized to access.'}</li>
          <li>${isZh ? '<strong>同账号联机安全隔离</strong>：与好友共用账号玩 MC / 僵尸毁灭工程等局域网游戏时，仅共享 P2P 虚拟局域网通道。每台主机均有仅存本地的独立访问密码（永不上传服务器），请妥善保管，可随时在「本机被控端设置」中重置密码或撤销全部已授权设备。' : '<strong>LAN Co-op Isolation</strong>: Sharing a mesh account for LAN games does NOT grant remote control. Each host enforces a strictly local Access Password (never uploaded).'}</li>
          <li>${isZh ? '<strong>本地隐私归属</strong>：访问密码、已记住令牌与 SSH 私钥仅存于你本地设备，NodeDeck 不收集画面、文件或剪贴板数据。' : '<strong>Local-First Privacy</strong>: Access passwords, remembered tokens, and SSH keys remain strictly on your device.'}</li>
        </ul>
      </div>

      <div class="card card-pad">
        <div style="font-weight:700;margin-bottom:6px;">⚖️ ${isZh ? '三、用户协议与免责条款' : '3. Terms of Use & Disclaimer'}</div>
        <div class="muted" style="font-size:12px;">
          ${isZh
            ? '本软件按「现状（AS IS）」免费提供，不对因网络波动、系统/驱动差异或误操作造成的损失承担责任。点击同意即表示你已阅读并接受本用户须知、用户协议及上述开源软件许可证条款。'
            : 'Provided "AS IS" without warranty of any kind. Clicking Agree confirms you accept these terms and acknowledge all upstream open-source licenses.'}
        </div>
      </div>
    </div>
    <div class="modal-footer" style="margin-top:12px;justify-content:space-between;">
      <button class="btn" onclick="openUrl('https://github.com/LockedFlysher/NodeDeck/blob/main/THIRD_PARTY_LICENSES.md')">${isZh ? '查看开源许可' : 'View Licenses'}</button>
      <div style="display:flex;gap:8px;">
        ${requireAcceptance
          ? `<button class="btn danger" onclick="runBtnAction(this, () => quitAppNow())">${isZh ? '不同意并退出' : 'Decline & Quit'}</button>
             <button class="btn prominent" onclick="runBtnAction(this, () => acceptUserAgreementNow())">${isZh ? '我已阅读并同意' : 'I Agree & Continue'}</button>`
          : `<button class="btn prominent" onclick="closeModal(true)">${t('close')}</button>`}
      </div>
    </div>
  `, requireAcceptance);
}

async function acceptUserAgreementNow() {
  try {
    await api('/api/settings', { accepted_terms_version: TERMS_VERSION });
    closeModal(true);
    showBanner(lang() === 'zh' ? '✓ 已确认用户须知与开源合规声明，欢迎使用 NodeDeck' : '✓ Terms accepted. Welcome to NodeDeck!', 'ok');
  } catch (e) {
    showBanner(e.message, 'err');
  }
}

function renderSettingsInlineView(pane) {
  const isZh = lang() === 'zh';
  const isLin = isLinuxHost();
  const osLbl = hostOsLabel();
  const m = S.mesh || {};
  const lh = S.local_host || {};
  const s = S.settings || {};
  const curTheme = (s.theme || 'system').toLowerCase();
  const busyAct = !!busyActions['activate_full'];
  const encList = isLin
    ? [['auto','自动'],['nvenc','NVIDIA NVENC'],['vaapi','VAAPI'],['software','CPU 软编']]
    : [['auto','自动'],['nvenc','NVIDIA NVENC'],['amdvce','AMD AMF'],['quicksync','Intel QuickSync'],['software','CPU 软编']];

  let bodyHtml = '';
  if (settingsSubTab === 'host') {
    bodyHtml = `
      <div class="card card-pad">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;margin-bottom:12px;">
          <div>
            <div style="font-weight:600;font-size:14.5px;">${lh.full_ready ? (isZh ? `本机被控已就绪` : `Local Host Ready`) : (isZh ? `本机被控服务` : `Local Host Service`)}</div>
            <div class="muted" style="font-size:12px;margin-top:2px;">${isZh ? '开启远程桌面与网络放行，使其他设备可以连接本机。' : 'Enable remote desktop host and firewall rules for this device.'}</div>
          </div>
          <div style="display:flex;gap:8px;flex-wrap:wrap;">
            <button class="btn prominent ${busyAct ? 'is-busy' : ''}" ${busyAct ? 'disabled' : ''} onclick="activateFullWindowsNow(false)">
              ${busyAct ? '<span class="btn-spin"></span>' : ICO.bolt} ${busyAct ? (isZh ? '配置中…' : 'Applying…') : (lh.full_ready ? (isZh ? '重新同步服务' : 'Re-sync') : (isZh ? '开启被控服务' : 'Enable Host'))}
            </button>
            ${!isLin ? `<button class="btn ${busyAct ? 'is-busy' : ''}" ${busyAct ? 'disabled' : ''} onclick="activateFullWindowsNow(true)">${isZh ? '安装 OpenSSH' : 'Install OpenSSH'}</button>` : ''}
            ${lh.running
              ? `<button class="btn danger" onclick="runBtnAction(this, () => localHostAction('stop'))">${t('stopHost')}</button>`
              : `<button class="btn" onclick="runBtnAction(this, () => localHostAction('start'))">${t('startHost')}</button>`}
          </div>
        </div>
        <div style="border-top:1px solid var(--border);padding-top:8px;">
          <div class="form-row"><span>${isZh ? '远程桌面主机' : 'Remote Desktop Host'}</span><span class="capsule compact ${lh.running?'online':'offline'}">${lh.running ? t('running') : t('stopped')} · ${lh.paired_clients_count || 0} ${isZh?'台已配对':'paired'}</span></div>
          <div class="form-row"><span>${isZh ? '虚拟组网服务' : 'Mesh Service'}</span><span class="capsule compact ${lh.mesh_running?'online':'relay'}">${lh.mesh_running ? (isZh?'运行中':'Running') : (isZh?'未启动':'Stopped')}</span></div>
          <div class="form-row"><span>OpenSSH</span><span class="capsule compact ${lh.ssh_running?'online':'relay'}">${lh.ssh_running ? (isZh?'运行中':'Running') : (lh.ssh_installed ? (isZh?'未启动':'Stopped') : (isZh?'未安装':'Not Installed'))}</span></div>
        </div>
      </div>

      <div class="card card-pad">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;margin-bottom:4px;">
          <div style="font-weight:600;font-size:14px;">${isZh ? '本机安全与访问密码（配对码）' : 'Local Security & Access Password'}</div>
          <span class="muted" id="lhAuthCount" style="font-size:11.5px;">${isZh ? `已记住设备: ${_hostAccessCache.authorized_count}` : `Trusted: ${_hostAccessCache.authorized_count}`}</span>
        </div>
        <div class="form-row" style="margin:6px 0 10px;padding:8px 0;border-top:1px solid var(--border);border-bottom:1px solid var(--border);">
          <div class="switch-row-meta">
            <div class="switch-row-title">${isZh ? '同账号设备需二次密码验证' : 'Require Secondary Password for Same-Account Devices'}</div>
            <div class="switch-row-sub" id="lhSameAcctSub">${_hostAccessCache.require_same_account_password
              ? (isZh ? '已开启二次密码：同账号设备首次远控或文件传输需输入下方配对码（适合与好友共用账号联机）。' : 'Secondary password enabled: same-account peers must enter the pairing code below on first connect.')
              : (isZh ? '当前已开启「同账号设备免密直连」：同账号名下设备一键直连；开启此开关可启用二次密码保护。' : 'Same-account passwordless direct connect is ON: your devices connect in 1 click. Enable to require the pairing code.')}</div>
          </div>
          <label class="nd-switch">
            <input type="checkbox" id="chkRequireSameAcctPwd" ${_hostAccessCache.require_same_account_password ? 'checked' : ''} onchange="toggleRequireSameAccountPassword(this.checked)" />
            <span class="nd-switch-track"></span>
          </label>
        </div>
        <div class="muted" style="font-size:12px;margin-bottom:10px;">${isZh ? '本机配对码仅存于本机（永不上传服务器）；开启二次密码后远控与文件传输均需验证。' : 'Stored strictly locally (never uploaded); verified when secondary password is enabled.'}</div>
        <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap;">
          <code id="lhAccessPwdDisplay" class="mono" style="padding:5px 10px;border-radius:7px;background:var(--bg);border:1px solid var(--border);font-size:14px;font-weight:700;letter-spacing:0.06em;user-select:text;">${_hostAccessCache.revealed ? esc(_hostAccessCache.password || '...') : '•••••••••'}</code>
          <button class="btn sm" onclick="toggleRevealLocalAccessPwd()">${_hostAccessCache.revealed ? (isZh?'隐藏':'Hide') : (isZh?'显示':'Show')}</button>
          <button class="btn sm" onclick="runBtnAction(this, () => copyLocalAccessPwd())">${isZh?'复制':'Copy'}</button>
          <button class="btn sm" onclick="editLocalAccessPwd()">${isZh?'修改':'Edit'}</button>
          <button class="btn sm" onclick="runBtnAction(this, () => resetLocalAccessPwd())">${isZh?'重置':'Reset'}</button>
          <button class="btn sm danger" id="btnRevokeAllClients" style="${_hostAccessCache.authorized_count > 0 ? '' : 'display:none;'}" onclick="runBtnAction(this, () => revokeAllLocalClients())">${isZh?'撤销全部':'Revoke All'}</button>
        </div>
        <div id="lhAccessFb" style="font-size:11.5px;color:var(--accent);margin-top:6px;"></div>
      </div>

      <div class="card card-pad">
        <div style="font-weight:600;font-size:14px;margin-bottom:10px;">${isZh ? '编码器与端口' : 'Encoder & Port'}</div>
        <div class="grid-2">
          <div class="field"><label>${isZh?'硬件编码器':'Hardware Encoder'}</label>
            <select id="lhEnc">${encList.map(([v,l]) => `<option value="${v}" ${lh.encoder===v?'selected':''}>${l}</option>`).join('')}</select>
          </div>
          <div class="field"><label>${isZh?'监听端口':'Host Port'}</label><input class="input mono" id="lhPort" type="number" value="${lh.port || 47989}" /></div>
        </div>
        <div id="lhErr" style="color:var(--critical);font-size:12px;"></div>
        <div style="display:flex;justify-content:flex-end;margin-top:8px;">
          <button class="btn prominent" onclick="runBtnAction(this, () => localHostSave())">${t('saveAndApply')}</button>
        </div>
      </div>
    `;
  } else if (settingsSubTab === 'account') {
    if (m.logged_in) {
      bodyHtml = `
        <div class="card card-pad">
          <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap;margin-bottom:8px;">
            <div style="font-weight:600;font-size:14.5px;">${isZh ? '当前账号与组网' : 'Account & Mesh'}</div>
            <div style="display:flex;gap:8px;">
              <button class="btn sm" onclick="runBtnAction(this, () => syncAccountModal())">${ICO.refresh} ${isZh ? '同步设备' : 'Sync'}</button>
              <button class="btn sm danger" onclick="runBtnAction(this, () => logoutNow())">${isZh ? '退出登录' : 'Sign Out'}</button>
            </div>
          </div>
          <div class="form-row"><span class="muted">${isZh ? '账号' : 'Account'}</span><strong>${esc(m.username)}</strong></div>
          <div class="form-row"><span class="muted">${isZh ? '本机名称' : 'Device'}</span><span class="mono">${esc(m.device_name)}</span></div>
          <div class="form-row"><span class="muted">${isZh ? '组网 IP' : 'Mesh IP'}</span><span class="mono" style="user-select:text;">${esc(m.virtual_cidr || m.virtual_ip)}</span></div>
          <div class="form-row">
            <span>${t('routingMode')}</span>
            <select onchange="saveRoutingMode(this.value)">
              <option value="latency" ${m.routing_mode==='latency'?'selected':''}>${t('latencyFirst')}</option>
              <option value="quality" ${m.routing_mode==='quality'?'selected':''}>${t('qualityFirst')}</option>
            </select>
          </div>
        </div>
        <div class="card">
          <div style="padding:10px 14px;font-weight:600;font-size:13px;border-bottom:1px solid var(--divider);">${isZh ? `活跃组网节点 (${(m.peers || []).length})` : `Active Mesh Peers (${(m.peers || []).length})`}</div>
          ${(m.peers || []).map(p => `<div class="row-item">
            <div><strong>${esc(p.hostname)}</strong> <span class="mono muted" style="font-size:11px;">${esc(p.ipv4)}</span></div>
            <span class="capsule compact mono ${routeCapsuleClass(p.tunnel_proto + (p.is_p2p?' p2p':' relay'))}">${p.is_p2p?'P2P':'Relay'} · ${esc(p.tunnel_proto||'udp')}${p.latency_ms?` · ${Math.round(p.latency_ms)}ms`:''}</span>
          </div>`).join('') || `<div class="muted" style="padding:14px;font-size:12px;">${isZh ? '正在发现节点…' : 'Discovering peers…'}</div>`}
        </div>
      `;
    } else {
      bodyHtml = `
        <div class="card card-pad" style="max-width:480px;">
          <div style="font-weight:600;font-size:15px;margin-bottom:12px;">${isZh ? '登录或注册账号' : 'Sign In or Register'}</div>
          <div class="field"><label>${isZh ? '服务器地址' : 'Server URL'}</label><input class="input mono" id="acServer" value="${esc(m.server_url || '')}" /></div>
          <div class="field"><label>${isZh ? '用户名' : 'Username'}</label><input class="input" id="acUser" /></div>
          <div class="field"><label>${isZh ? '密码' : 'Password'}</label><input class="input" type="password" id="acPass" /></div>
          <div class="field"><label>${isZh ? '本机设备名' : 'Device Name'}</label><input class="input" id="acDev" value="${esc(m.device_name || '')}" /></div>
          <div class="field"><label>${isZh ? '邀请码（注册时填写）' : 'Invite Code (Register only)'}</label><input class="input" id="acInvite" /></div>
          <div id="acErr" style="color:var(--critical);font-size:12px;margin-bottom:8px;"></div>
          <div style="display:flex;justify-content:flex-end;gap:8px;margin-top:8px;">
            <button class="btn" onclick="runBtnAction(this, () => submitAccount(true))">${isZh ? '注册' : 'Register'}</button>
            <button class="btn prominent" onclick="runBtnAction(this, () => submitAccount(false))">${isZh ? '登录' : 'Sign In'}</button>
          </div>
        </div>
      `;
    }
  } else {
    bodyHtml = `
      <div class="card card-pad">
        <div class="form-row">
          <div class="switch-row-meta">
            <div class="switch-row-title">${isZh ? '开机自启动' : 'Launch at Login'}</div>
            <div class="switch-row-sub">${isZh ? '登录系统时自动启动 NodeDeck' : 'Start NodeDeck automatically on login'}</div>
          </div>
          <label class="nd-switch">
            <input type="checkbox" id="chkLaunchAtLogin" ${s.launch_at_login ? 'checked' : ''} onchange="toggleStartupSetting('launch_at_login', this.checked)" />
            <span class="nd-switch-track"></span>
          </label>
        </div>
        <div class="form-row">
          <div class="switch-row-meta">
            <div class="switch-row-title">${isZh ? '静默启动' : 'Silent Start'}</div>
            <div class="switch-row-sub">${isZh ? '启动后最小化到系统托盘并在后台保活' : 'Start minimized to system tray'}</div>
          </div>
          <label class="nd-switch">
            <input type="checkbox" id="chkSilentStart" ${s.silent_start ? 'checked' : ''} onchange="toggleStartupSetting('silent_start', this.checked)" />
            <span class="nd-switch-track"></span>
          </label>
        </div>
        <div class="form-row">
          <span style="font-weight:500;">${isZh ? '外观模式' : 'Appearance'}</span>
          <div class="seg-picker">
            <button class="${curTheme === 'system' ? 'active' : ''}" onclick="setThemeFromModal('system')">${isZh ? '跟随系统' : 'System'}</button>
            <button class="${curTheme === 'light' ? 'active' : ''}" onclick="setThemeFromModal('light')">${isZh ? '浅色' : 'Light'}</button>
            <button class="${curTheme === 'dark' ? 'active' : ''}" onclick="setThemeFromModal('dark')">${isZh ? '深色' : 'Dark'}</button>
          </div>
        </div>
        <div class="form-row">
          <span style="font-weight:500;">${isZh ? '界面语言' : 'Language'}</span>
          <div class="seg-picker">
            <button class="${isZh ? 'active' : ''}" onclick="setLangFromModal('zh')">简体中文</button>
            <button class="${!isZh ? 'active' : ''}" onclick="setLangFromModal('en')">English</button>
          </div>
        </div>
      </div>

      <div class="card card-pad">
        <div class="form-row">
          <div class="switch-row-meta">
            <div class="switch-row-title">${isZh ? '软件更新' : 'Software Update'}</div>
            <div class="switch-row-sub mono">v${esc(S?.update?.current_version || '3.5.0')}${S?.update?.has_update ? ` → <strong style="color:var(--accent)">v${esc(S.update.latest_version)}</strong>` : ''}</div>
          </div>
          <button class="btn ${S?.update?.has_update ? 'prominent' : ''}" onclick="openUpdateModal(${S?.update?.has_update ? 'false' : 'true'})">
            ${ICO.downloadCircle} ${S?.update?.has_update ? (isZh ? '立即更新' : 'Update Now') : (isZh ? '检查更新' : 'Check Updates')}
          </button>
        </div>
        <div class="form-row">
          <div class="switch-row-meta">
            <div class="switch-row-title">${isZh ? '安全声明与开源协议' : 'Security & Open-Source Licenses'}</div>
            <div class="switch-row-sub">Sunshine · Moonlight · EasyTier</div>
          </div>
          <button class="btn" onclick="openUserAgreementModal(false)">${isZh ? '查看' : 'View'}</button>
        </div>
        <div class="form-row">
          <div class="switch-row-meta">
            <div class="switch-row-title">${isZh ? '退出应用' : 'Quit Application'}</div>
          </div>
          <button class="btn danger" onclick="runBtnAction(this, () => quitAppNow())">${isZh ? '退出 NodeDeck' : 'Quit NodeDeck'}</button>
        </div>
      </div>
    `;
  }

  pane.innerHTML = `<div class="detail-wrap">
    <div class="view-header">
      <h1 class="view-title"><span style="color:var(--accent);display:inline-flex;">${ICO.gear}</span>${isZh ? `本机与设置 (${osLbl})` : `Host & Settings (${osLbl})`}</h1>
    </div>
    <div class="tab-bar">
      <button class="tab-pill ${settingsSubTab === 'host' ? 'active' : ''}" onclick="settingsSubTab='host';renderMain();refreshLocalAccessPasswordUI();">${ICO.desktop} ${isZh ? '本机被控' : 'Local Host'}</button>
      <button class="tab-pill ${settingsSubTab === 'account' ? 'active' : ''}" onclick="settingsSubTab='account';renderMain();">${ICO.user} ${isZh ? '账号与组网' : 'Account'}</button>
      <button class="tab-pill ${settingsSubTab === 'general' ? 'active' : ''}" onclick="settingsSubTab='general';renderMain();">${ICO.gear} ${isZh ? '通用与关于' : 'General'}</button>
    </div>
    ${bodyHtml}
  </div>`;
}

async function submitAccount(isReg) {
  const errEl = document.getElementById('acErr');
  if (errEl) errEl.textContent = '';
  try {
    const r = await api(isReg ? '/api/account/register' : '/api/account/login', {
      server_url: document.getElementById('acServer').value,
      username: document.getElementById('acUser').value,
      password: document.getElementById('acPass').value,
      device_name: document.getElementById('acDev').value,
      invite_code: document.getElementById('acInvite').value,
    });
    if (r && r.state) S = r.state;
    if (!S.hosts.some(h => h.id === selectedHostId)) {
      selectedHostId = S.hosts[0]?.id || null;
    }
    _coopRoomsCache = [];
    _coopPeersCache = [];
    _coopLoggedIn = !!(S && S.mesh && S.mesh.logged_in);
    renderSidebar(); renderMain();
    showBanner(lang() === 'zh' ? '登录成功，正在同步设备…' : 'Signed in, syncing devices…', 'ok');
    setTimeout(probeAll, 1500);
  } catch (e) { if (errEl) errEl.textContent = e.message; showBanner(e.message, 'err'); }
}
async function syncAccountModal() {
  try {
    await api('/api/account/sync', {});
    renderSidebar(); renderMain();
    showBanner(lang() === 'zh' ? '设备列表已同步' : 'Devices synced', 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}
async function saveRoutingMode(mode) {
  try {
    await api('/api/settings', { mesh_routing_mode: mode });
    renderSidebar();
    showBanner(lang() === 'zh' ? '路由策略已更新' : 'Routing mode updated', 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}
async function logoutNow() {
  try {
    const r = await api('/api/account/logout', {});
    if (r && r.state) S = r.state;
    selectedHostId = S.hosts[0]?.id || null;
    _coopRoomsCache = [];
    _coopPeersCache = [];
    _coopLoggedIn = false;
    renderSidebar(); renderMain();
    showBanner(lang() === 'zh' ? '已退出登录' : 'Signed out', 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}

async function openEncoderModal(hostId) {
  const h = S.hosts.find(x => x.id === hostId);
  if (!h) return;
  openModal(`
    <div class="modal-hdr"><span>远端编码器与采集 · ${esc(h.alias)}</span><button onclick="closeModal()">×</button></div>
    <div class="muted" id="encLoading">正在通过 SSH 读取远端配置与编码器状态...</div>
    <div id="encBody" style="display:none;"></div>
  `);
  try {
    const res = await api('/api/encoder/read', { host_id: hostId });
    const st = res.status;
    document.getElementById('encLoading').style.display = 'none';
    const nodes = ['auto', ...(st.render_nodes || [])];
    if (st.adapter_name && !nodes.includes(st.adapter_name)) nodes.push(st.adapter_name);
    const body = document.getElementById('encBody');
    body.style.display = 'block';
    body.innerHTML = `
      <div class="card card-pad" style="margin-bottom:12px;">
        <div class="form-row"><span class="muted">桌面会话</span><span class="mono">${esc((st.session_type||'—').toUpperCase())}</span></div>
        <div class="form-row"><span class="muted">当前生效编码器</span><span class="mono" style="color:${st.active_encoder?'var(--online)':'var(--warning)'}">${esc(st.active_encoder || '未检测到')}</span></div>
        <div class="form-row"><span class="muted">配置文件</span><span class="mono muted" style="font-size:11px;">${esc(st.conf_path)}</span></div>
        ${st.encoder_warning ? `<div style="color:var(--warning);font-size:11.5px;margin-top:6px;">上次启动编码器初始化异常，建议切换为软编或 VA-API。</div>` : ''}
      </div>
      <div class="field"><label>视频编码器</label>
        <select id="encSel">
          ${[['auto','自动 (auto)'],['nvenc','NVIDIA NVENC'],['vaapi','VA-API (Intel/AMD)'],['vulkan','Vulkan Video'],['software','CPU 软编 (libx264)']].map(([v,l]) => `<option value="${v}" ${st.encoder===v?'selected':''}>${l}</option>`).join('')}
        </select>
      </div>
      <div class="field"><label>画面采集方式</label>
        <select id="capSel">
          ${[['auto','自动 (auto)'],['kms','KMS (Wayland)'],['x11','X11 (Xorg)']].map(([v,l]) => `<option value="${v}" ${st.capture===v?'selected':''}>${l}</option>`).join('')}
        </select>
      </div>
      <div class="field"><label>DRM 渲染节点</label>
        <select id="driSel">
          ${nodes.map(n => `<option value="${esc(n)}" ${st.adapter_name===n?'selected':''}>${n==='auto'?'自动':esc(n)}</option>`).join('')}
        </select>
      </div>
      <div class="field"><label>监听端口</label><input class="input mono" id="encPort" type="number" value="${st.port || 47989}" /></div>
      <div id="encErr" style="color:var(--critical);font-size:12px;"></div>
      <div class="modal-footer">
        <button class="btn" onclick="closeModal()">${t('cancel')}</button>
        <button class="btn prominent" onclick="runBtnAction(this, () => saveEncoderNow('${esc(hostId)}'))">${t('saveAndApply')}</button>
      </div>
    `;
  } catch (e) {
    document.getElementById('encLoading').innerHTML = `<span style="color:var(--critical)">${esc(e.message)}</span>`;
  }
}
async function saveEncoderNow(hostId) {
  const errEl = document.getElementById('encErr');
  errEl.style.color = 'var(--secondary)'; errEl.textContent = '正在写入配置并重启远端服务...';
  try {
    const res = await api('/api/encoder/save', {
      host_id: hostId,
      profile: {
        encoder: document.getElementById('encSel').value,
        capture: document.getElementById('capSel').value,
        adapter_name: document.getElementById('driSel').value,
        port: Number(document.getElementById('encPort').value) || 47989,
        virtual_mode: false, display: ':0',
      }
    });
    closeModal(); renderSidebar(); renderMain();
    const ae = res.status?.active_encoder;
    showBanner(ae ? `已生效 · 当前编码器：${ae}` : '远端编码器配置已保存并重启。', 'ok');
  } catch (e) { errEl.style.color = 'var(--critical)'; errEl.textContent = e.message; }
}

function refreshLocalAccessPasswordUI() {
  api('/api/local-host/access-password').then(res => {
    _hostAccessCache.password = res.password || '';
    _hostAccessCache.authorized_count = res.authorized_count || 0;
    _hostAccessCache.require_same_account_password = !!res.require_same_account_password;
    const disp = document.getElementById('lhAccessPwdDisplay');
    if (disp) disp.textContent = _hostAccessCache.revealed ? _hostAccessCache.password : '•••••••••';
    const cnt = document.getElementById('lhAuthCount');
    if (cnt) cnt.textContent = lang() === 'zh' ? `已记住设备: ${_hostAccessCache.authorized_count}` : `Trusted: ${_hostAccessCache.authorized_count}`;
    const btnRev = document.getElementById('btnRevokeAllClients');
    if (btnRev) btnRev.style.display = _hostAccessCache.authorized_count > 0 ? '' : 'none';
    const chk = document.getElementById('chkRequireSameAcctPwd');
    if (chk) chk.checked = _hostAccessCache.require_same_account_password;
    const sub = document.getElementById('lhSameAcctSub');
    if (sub) {
      const isZh = lang() === 'zh';
      sub.textContent = _hostAccessCache.require_same_account_password
        ? (isZh ? '已开启二次密码：同账号设备首次远控或文件传输需输入下方配对码（适合与好友共用账号联机）。' : 'Secondary password enabled: same-account peers must enter the pairing code below on first connect.')
        : (isZh ? '当前已开启「同账号设备免密直连」：同账号名下设备一键直连；开启此开关可启用二次密码保护。' : 'Same-account passwordless direct connect is ON: your devices connect in 1 click. Enable to require the pairing code.');
    }
  }).catch(() => {});
}
async function toggleRequireSameAccountPassword(required) {
  const isZh = lang() === 'zh';
  try {
    const res = await api('/api/local-host/access-password', {
      action: 'set_policy',
      require_same_account_password: !!required,
    });
    _hostAccessCache.require_same_account_password = !!res.require_same_account_password;
    renderMain();
    showBanner(
      _hostAccessCache.require_same_account_password
        ? (isZh ? '已开启同账号二次密码验证' : 'Secondary password enabled for same-account devices')
        : (isZh ? '已开启同账号设备免密直连' : 'Same-account passwordless direct connect enabled'),
      'ok'
    );
  } catch (e) {
    showBanner(e.message, 'err');
    refreshLocalAccessPasswordUI();
  }
}
function toggleRevealLocalAccessPwd() {
  _hostAccessCache.revealed = !_hostAccessCache.revealed;
  renderMain();
}
async function copyLocalAccessPwd() {
  if (!_hostAccessCache.password) await refreshLocalAccessPasswordUI();
  try {
    await navigator.clipboard.writeText(_hostAccessCache.password);
    showBanner(lang() === 'zh' ? '已复制本机访问密码' : 'Access password copied', 'ok');
  } catch (_) {}
}
async function editLocalAccessPwd() {
  const isZh = lang() === 'zh';
  openModal(`
    <div class="modal-hdr"><span>${isZh ? '修改本机访问密码' : 'Change Local Password'}</span><button onclick="closeModal()">×</button></div>
    <div class="field"><label>${isZh ? '新密码（4–64 位，修改后旧设备需重新验证）' : 'New password (4–64 chars)'}</label>
      <input class="input mono" id="editLocalPwdInput" value="${esc(_hostAccessCache.password || '')}" />
    </div>
    <div id="editLocalPwdErr" style="color:var(--critical);font-size:12px;"></div>
    <div class="modal-footer">
      <button class="btn" onclick="closeModal()">${isZh ? '取消' : 'Cancel'}</button>
      <button class="btn prominent" id="btnSaveLocalPwd">${isZh ? '保存' : 'Save'}</button>
    </div>
  `);
  document.getElementById('btnSaveLocalPwd').onclick = function() {
    runBtnAction(this, async () => {
      const next = (document.getElementById('editLocalPwdInput')?.value || '').trim();
      const errEl = document.getElementById('editLocalPwdErr');
      if (!next) return;
      try {
        const res = await api('/api/local-host/access-password', { action: 'set', password: next });
        _hostAccessCache.password = res.password;
        _hostAccessCache.authorized_count = 0;
        _hostAccessCache.revealed = true;
        closeModal();
        renderMain();
        showBanner(isZh ? '访问密码已更新' : 'Password updated', 'ok');
      } catch (e) { if (errEl) errEl.textContent = e.message; }
    });
  };
}
async function resetLocalAccessPwd() {
  const isZh = lang() === 'zh';
  try {
    const res = await api('/api/local-host/access-password', { action: 'regenerate' });
    _hostAccessCache.password = res.password;
    _hostAccessCache.authorized_count = 0;
    _hostAccessCache.revealed = true;
    renderMain();
    showBanner(isZh ? '已重置访问密码' : 'Password regenerated', 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}
async function revokeAllLocalClients() {
  const isZh = lang() === 'zh';
  try {
    await api('/api/local-host/access-password', { action: 'revoke_all' });
    _hostAccessCache.authorized_count = 0;
    renderMain();
    showBanner(isZh ? '已撤销全部已授权设备' : 'All trusted devices revoked', 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}
async function activateFullWindowsNow(includeOpenssh = false) {
  if (busyActions['activate_full']) return;
  busyActions['activate_full'] = true;
  renderMain();
  try {
    const res = await api('/api/local_host/activate_full', { include_openssh: !!includeOpenssh });
    busyActions['activate_full'] = false;
    renderSidebar();
    renderMain();
    const lh = S.local_host || {};
    const errs = res?.detail?.script?.errors || [];
    if (lh.full_ready) {
      showBanner(lang()==='zh' ? '本机被控服务已就绪' : 'Local host is ready', 'ok');
    } else if (errs.length > 0) {
      showBanner((lang()==='zh' ? '部分步骤需处理：' : 'Partial setup: ') + errs.join('; '), 'err');
    } else {
      showBanner(lang()==='zh' ? '已完成配置' : 'Configuration completed', 'info');
    }
  } catch (e) {
    busyActions['activate_full'] = false;
    renderSidebar();
    renderMain();
    showBanner((lang()==='zh' ? '配置失败：' : 'Setup failed: ') + e.message, 'err');
  }
}
async function localHostAction(act) {
  try {
    await api(act === 'start' ? '/api/local_host/start' : '/api/local_host/stop', { restart: false });
    renderSidebar(); renderMain();
    showBanner(act === 'start' ? (lang()==='zh'?'本机被控已启动':'Local host started') : (lang()==='zh'?'本机被控已停止':'Local host stopped'), 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}
async function localHostSave() {
  try {
    await api('/api/local_host/config', {
      encoder: document.getElementById('lhEnc').value,
      port: Number(document.getElementById('lhPort').value) || 47989,
    });
    renderSidebar(); renderMain();
    showBanner(lang()==='zh' ? '本机配置已保存' : 'Host settings saved', 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}

function openHostEditor(hostId) {
  const ex = hostId ? S.hosts.find(x => x.id === hostId) : null;
  openModal(`
    <div class="modal-hdr"><span>${ex ? '编辑设备' : '添加设备'}</span><button onclick="closeModal()">×</button></div>
    <div class="field"><label>别名</label><input class="input" id="heAlias" value="${esc(ex?.alias||'')}" placeholder="5090" /></div>
    <div class="field"><label>主机地址 / IP</label><input class="input mono" id="heHost" value="${esc(ex?.hostname||ex?.virtual_ip||'')}" placeholder="10.99.0.1" /></div>
    <div class="grid-2">
      <div class="field"><label>局域网直连 IP（可选）</label><input class="input mono" id="heLan" value="${esc(ex?.lan_ip||'')}" /></div>
      <div class="field"><label>系统平台</label>
        <select id="hePlat">
          ${[['linux','Linux'],['macos','macOS'],['windows','Windows']].map(([v,l]) => `<option value="${v}" ${(ex?.platform||'linux')===v?'selected':''}>${l}</option>`).join('')}
        </select>
      </div>
    </div>
    <div class="grid-2">
      <div class="field"><label>SSH 用户名</label><input class="input" id="heUser" value="${esc(ex?.ssh_user||'')}" /></div>
      <div class="field"><label>SSH 端口</label><input class="input mono" id="hePort" type="number" value="${ex?.ssh_port||22}" /></div>
    </div>
    <div class="field"><label>SSH 密码（可选，留空走公钥）</label><input class="input" type="password" id="hePass" value="${esc(ex?.ssh_password||'')}" /></div>
    <div class="grid-2">
      <div class="field"><label>IdentityFile（可选）</label><input class="input mono" id="heKey" value="${esc(ex?.identity_file||'')}" placeholder="~/.ssh/id_ed25519" /></div>
      <div class="field"><label>ProxyJump（可选）</label><input class="input mono" id="heJump" value="${esc(ex?.proxy_jump||'')}" /></div>
    </div>
    <div class="field"><label>Sunshine HTTP 端口</label><input class="input mono" id="heSunPort" type="number" value="${ex?.http_port||47989}" /></div>
    <div class="modal-footer">
      ${ex ? `<button class="btn danger" onclick="runBtnAction(this, () => deleteHostNow('${esc(ex.id)}'))">删除</button>` : ''}
      <button class="btn" onclick="closeModal()">${t('cancel')}</button>
      <button class="btn prominent" onclick="runBtnAction(this, () => saveHostEditor('${esc(ex?.id||'')}') )">${t('save')}</button>
    </div>
  `);
}
async function saveHostEditor(existingId) {
  const ex = existingId ? S.hosts.find(x => x.id === existingId) : null;
  const alias = document.getElementById('heAlias').value.trim();
  const hostname = document.getElementById('heHost').value.trim();
  if (!alias || !hostname) return;
  const httpPort = Number(document.getElementById('heSunPort').value) || 47989;
  const rec = {
    ...(ex || {
      virtual_ip: '', pinned: false, source: 'manual', device_id: '',
      resolution: '1080p', fps: 60, codec: 'auto', hwaccel: 'auto', auto_bitrate: true,
      custom_bitrate_kbps: 25000, clipboard_sync: true, privacy_screen: false, virtual_display: false, match_client_aspect: true, recent_vscode_paths: []
    }),
    id: ex ? ex.id : `manual-${Date.now()}`,
    alias, hostname,
    lan_ip: document.getElementById('heLan').value.trim(),
    platform: document.getElementById('hePlat').value,
    ssh_user: document.getElementById('heUser').value.trim(),
    ssh_port: Number(document.getElementById('hePort').value) || 22,
    ssh_password: document.getElementById('hePass').value,
    identity_file: document.getElementById('heKey').value.trim(),
    proxy_jump: document.getElementById('heJump').value.trim(),
    http_port: httpPort, https_port: Math.max(1, httpPort - 5), has_custom_port: httpPort !== 47989,
  };
  await api('/api/hosts/upsert', { host: rec, write_ssh_config: true });
  selectedHostId = rec.id;
  closeModal(); renderSidebar(); renderMain(); probeSelected();
}
async function deleteHostNow(hostId) {
  const h = S?.hosts?.find(x => x.id === hostId);
  const isCloud = h && (h.source === 'account' || (h.device_id && h.device_id.length > 0));
  const msg = isCloud
    ? (lang()==='zh' ? `确定永久删除云端设备「${h.alias}」？这将同时从云端账号设备列表中移除它，不会再次同步回来。` : `Delete cloud device "${h.alias}" from your account?`)
    : (lang()==='zh' ? `确定删除本地设备「${h?.alias || hostId}」？` : `Delete local host "${h?.alias || hostId}"?`);
  if (!confirm(msg)) return;
  try {
    const res = await api('/api/hosts/delete', { host_id: hostId });
    selectedHostId = null; closeModal(); renderSidebar(); renderMain();
    showBanner(res.cloud_deleted
      ? (lang()==='zh' ? '已删除设备并同步至云端账号' : 'Device deleted and synced to cloud')
      : (lang()==='zh' ? '已删除本地设备' : 'Local host deleted'), 'ok');
  } catch (e) {
    showBanner((lang()==='zh' ? '删除失败：' : 'Delete failed: ') + e.message, 'err');
  }
}

function openForwardModal(hostId) {
  openModal(`
    <div class="modal-hdr"><span>新增 SSH 端口转发</span><button onclick="closeModal()">×</button></div>
    <div style="display:flex;gap:6px;margin-bottom:10px;flex-wrap:wrap;">
      <button class="btn sm" onclick="fillFwd('Jupyter',8888,8888)">Jupyter 8888</button>
      <button class="btn sm" onclick="fillFwd('TensorBoard',6006,6006)">TensorBoard 6006</button>
      <button class="btn sm" onclick="fillFwd('WebUI',7860,7860)">WebUI 7860</button>
    </div>
    <div class="field"><label>名称</label><input class="input" id="fwName" value="Jupyter" /></div>
    <div class="field"><label>方向</label>
      <select id="fwDir">
        <option value="local">本地转发 (-L)</option>
        <option value="remote">远端转发 (-R)</option>
        <option value="socks">SOCKS5 动态代理 (-D)</option>
      </select>
    </div>
    <div class="grid-2">
      <div class="field"><label>本地端口</label><input class="input mono" id="fwLocal" type="number" value="8888" /></div>
      <div class="field"><label>远端端口</label><input class="input mono" id="fwRemote" type="number" value="8888" /></div>
    </div>
    <div class="field"><label>远端目标地址</label><input class="input mono" id="fwRHost" value="127.0.0.1" /></div>
    <div class="modal-footer">
      <button class="btn" onclick="closeModal()">${t('cancel')}</button>
      <button class="btn prominent" onclick="runBtnAction(this, () => saveForwardNow('${esc(hostId)}'))">${t('save')}</button>
    </div>
  `);
}
function fillFwd(n, l, r) {
  document.getElementById('fwName').value = n;
  document.getElementById('fwLocal').value = l;
  document.getElementById('fwRemote').value = r;
}
async function saveForwardNow(hostId) {
  await api('/api/forwards/upsert', {
    rule: {
      id: `fwd-${Date.now()}`, host_id: hostId,
      name: document.getElementById('fwName').value.trim() || 'Forward',
      direction: document.getElementById('fwDir').value,
      local_port: Number(document.getElementById('fwLocal').value) || 8888,
      remote_host: document.getElementById('fwRHost').value.trim() || '127.0.0.1',
      remote_port: Number(document.getElementById('fwRemote').value) || 8888,
    }
  });
  closeModal(); renderMain();
}

let updateModalPollTimer = null;
function stopUpdateModalPoll() {
  if (updateModalPollTimer) { clearInterval(updateModalPollTimer); updateModalPollTimer = null; }
}
function fmtFileBytes(n) {
  n = Number(n || 0);
  if (n >= 1048576) return (n / 1048576).toFixed(1) + ' MB';
  if (n >= 1024) return Math.round(n / 1024) + ' KB';
  return n + ' B';
}
function renderUpdateModalBody() {
  const box = document.getElementById('updateModalBody');
  if (!box) { stopUpdateModalPoll(); return; }
  const u = S?.update || {};
  const isZh = lang() === 'zh';
  let html = '';
  if (u.state === 'checking') {
    html = `<div class="muted" style="padding:10px 0;">${isZh ? '正在检查 GitHub 最新 Release…' : 'Checking GitHub Releases…'}</div>`;
  } else if (u.state === 'error') {
    html = `<div style="color:var(--critical);font-weight:600;margin-bottom:6px;">${isZh ? '更新失败' : 'Update Failed'}</div>
      <div class="muted mono" style="font-size:12px;word-break:break-word;">${esc(u.message || 'Unknown error')}</div>`;
  } else if (!u.has_update) {
    html = `<div style="color:var(--online);font-weight:600;margin-bottom:6px;">✓ ${isZh ? `已是最新版本 (v${esc(u.current_version)})` : `You're up to date (v${esc(u.current_version)})`}</div>
      <div class="muted" style="font-size:12px;line-height:1.5;">${isZh ? 'NodeDeck 会在后台自动检测 GitHub 最新 Release，发布后直接提示一键更新。' : 'NodeDeck checks GitHub Releases automatically and notifies you when a new release is ready.'}</div>`;
  } else {
    const pct = u.total_bytes > 0 ? Math.min(100, Math.round((u.bytes_received / u.total_bytes) * 100)) : 0;
    html = `
      <div style="display:flex;align-items:center;gap:8px;margin-bottom:10px;">
        <strong>${esc(u.release_title || ('NodeDeck v' + u.latest_version))}</strong>
        <span class="capsule compact online">v${esc(u.current_version)} → v${esc(u.latest_version)}</span>
        <span style="flex:1"></span>
        ${u.total_bytes > 0 ? `<span class="mono muted" style="font-size:11.5px;">${fmtFileBytes(u.total_bytes)}</span>` : ''}
      </div>
      ${u.release_notes ? `<pre style="max-height:150px;overflow:auto;white-space:pre-wrap;font-family:inherit;font-size:12px;color:var(--secondary);background:var(--bg);border:1px solid var(--border);border-radius:8px;padding:10px;margin:0 0 10px 0;">${esc(u.release_notes)}</pre>` : ''}
      ${u.state === 'downloading' ? `
        <div style="margin:10px 0;">
          <div style="height:7px;background:var(--border);border-radius:4px;overflow:hidden;">
            <div style="height:100%;width:${pct}%;background:var(--accent);transition:width .2s;"></div>
          </div>
          <div style="display:flex;justify-content:space-between;font-size:11.5px;margin-top:5px;" class="muted mono">
            <span>${isZh ? '正在下载' : 'Downloading'} ${esc(u.asset_name)}…</span>
            <span>${fmtFileBytes(u.bytes_received)} / ${fmtFileBytes(u.total_bytes)} (${pct}%)</span>
          </div>
        </div>
      ` : ''}
      ${u.state === 'verifying' ? `<div style="color:var(--accent);font-size:12.5px;margin:8px 0;">${isZh ? '正在校验 SHA-256 签名…' : 'Verifying SHA-256 checksum…'}</div>` : ''}
      ${u.state === 'installing' ? `<div style="color:var(--online);font-size:12.5px;margin:8px 0;">${isZh ? (isLinuxHost() ? '正在拉起系统授权安装 .deb 并重启…' : '正在启动 MSI 安装程序并自动重启 NodeDeck…') : 'Launching installer & restarting NodeDeck…'}</div>` : ''}
      <div class="muted" style="font-size:11.5px;margin-top:4px;">
        ${u.expected_sha256 ? (isZh ? '✓ 自动 SHA-256 完整性校验 · ' : '✓ Automatic SHA-256 verification · ') : ''}${esc(u.asset_name)}
      </div>
    `;
  }

  let footerBtns = `<a href="${esc(u.release_url || 'https://github.com/LockedFlysher/NodeDeck/releases/latest')}" target="_blank" style="font-size:12px;color:var(--accent);text-decoration:none;">${isZh ? '查看 GitHub Release' : 'View on GitHub'}</a><span style="flex:1"></span>`;
  if (u.state === 'downloading') {
    footerBtns += `<button class="btn" onclick="cancelUpdateNow()">${isZh ? '取消下载' : 'Cancel'}</button>`;
  } else if (u.state === 'verifying' || u.state === 'installing') {
    footerBtns += `<button class="btn" disabled>${isZh ? '安装中…' : 'Installing…'}</button>`;
  } else if (u.has_update) {
    footerBtns += `<button class="btn" onclick="closeUpdateModal()">${isZh ? '稍后' : 'Later'}</button>
      <button class="btn prominent" onclick="runBtnAction(this, () => installUpdateNow())">${ICO.downloadCircle} ${isZh ? '一键更新并重启' : 'Update & Restart'}</button>`;
  } else {
    footerBtns += `<button class="btn" onclick="runBtnAction(this, () => checkUpdateNow())">${isZh ? '重新检查' : 'Check Again'}</button>
      <button class="btn prominent" onclick="closeUpdateModal()">${t('close')}</button>`;
  }
  box.innerHTML = `${html}<div class="modal-footer" style="margin-top:14px;">${footerBtns}</div>`;
}

function closeUpdateModal() {
  stopUpdateModalPoll();
  closeModal();
}

function openUpdateModal(triggerCheck = false) {
  const isZh = lang() === 'zh';
  openModal(`
    <div class="modal-hdr"><span>${isZh ? '软件更新' : 'Software Update'}</span><button onclick="closeUpdateModal()">×</button></div>
    <div id="updateModalBody"></div>
  `);
  renderUpdateModalBody();
  stopUpdateModalPoll();
  updateModalPollTimer = setInterval(async () => {
    if (!document.getElementById('updateModalBody')) { stopUpdateModalPoll(); return; }
    const st = S?.update?.state;
    if (st === 'downloading' || st === 'verifying' || st === 'installing' || st === 'checking') {
      try {
        const res = await fetch('/api/state', { cache: 'no-store' });
        if (res.ok) { S = await res.json(); renderSidebar(); renderUpdateModalBody(); }
      } catch {}
    }
  }, 500);
  if (triggerCheck) checkUpdateNow();
}

async function checkUpdateNow() {
  if (S && S.update) S.update.state = 'checking';
  renderUpdateModalBody();
  try {
    await api('/api/update/check', {});
  } catch (e) {
    if (S && S.update) { S.update.state = 'error'; S.update.message = e.message; }
  }
  renderSidebar();
  renderUpdateModalBody();
}

async function installUpdateNow() {
  try {
    await api('/api/update/install', {});
  } catch (e) {
    if (S && S.update) { S.update.state = 'error'; S.update.message = e.message; }
  }
  renderSidebar();
  renderUpdateModalBody();
}

async function cancelUpdateNow() {
  try { await api('/api/update/cancel', {}); } catch {}
  renderSidebar();
  renderUpdateModalBody();
}

async function toggleStartupSetting(key, checked) {
  const isZh = lang() === 'zh';
  try {
    await api('/api/settings', { [key]: !!checked });
    if (key === 'launch_at_login') {
      showBanner(checked ? (isZh ? '已开启开机自启动' : 'Launch at Login enabled') : (isZh ? '已关闭开机自启动' : 'Launch at Login disabled'), 'ok');
    } else {
      showBanner(checked ? (isZh ? '已开启静默启动' : 'Silent Start enabled') : (isZh ? '已关闭静默启动' : 'Silent Start disabled'), 'ok');
    }
    renderMain();
  } catch (e) {
    showBanner(e.message, 'err');
    renderMain();
  }
}

async function setThemeFromModal(mode) {
  try {
    await api('/api/settings', { theme: mode });
    applyTheme();
    renderMain();
  } catch (e) { showBanner(e.message, 'err'); }
}

async function setLangFromModal(code) {
  try {
    await api('/api/settings', { language: code });
    applyTheme();
    renderSidebar();
    renderMain();
  } catch (e) { showBanner(e.message, 'err'); }
}

async function quitAppNow() {
  try {
    await api('/api/app/quit', {});
  } catch {}
}

