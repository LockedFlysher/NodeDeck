function updateCoopSidebarBadge(rooms, guestRoom) {
  const all = [...(rooms || [])];
  if (guestRoom) all.push(guestRoom);
  const activeGame = all.find(r => r.room_type !== 'collab' && (r.is_active_on_this_device || r.is_guest_viewer));
  const activeCollab = all.find(r => r.room_type === 'collab' && r.status !== 'ended');

  const dot = document.getElementById('coopRoomsDot');
  const lbl = document.getElementById('coopRoomsLabel');
  if (dot && lbl) {
    if (activeGame) {
      window._coopActiveSummary = activeGame.name;
      dot.className = 'dot on lg';
      lbl.textContent = (lang() === 'zh' ? '联机中 · ' : 'Co-op · ') + activeGame.name;
    } else {
      window._coopActiveSummary = '';
      dot.className = 'dot idle lg';
      lbl.textContent = lang() === 'zh' ? '游戏联机' : 'Co-op Rooms';
    }
  }

  const adot = document.getElementById('remoteAssistDot');
  const albl = document.getElementById('remoteAssistLabel');
  if (adot && albl) {
    if (activeCollab) {
      adot.className = 'dot on lg';
      albl.textContent = (lang() === 'zh' ? '协助中 · ' : 'Assisting · ') + (activeCollab.owner_username || activeCollab.room_code);
    } else {
      adot.className = 'dot idle lg';
      albl.textContent = lang() === 'zh' ? '远程协助' : 'Remote Assistance';
    }
  }
}

async function openCoopRoomsModal(initialTab = 'rooms') {
  navigateView('rooms', initialTab);
}

async function openRemoteAssistModal() {
  navigateView('assist');
}

async function refreshCoopRoomsModal(silent = false) {
  try {
    const r = await api('/api/rooms');
    _coopLoggedIn = r.logged_in !== false;
    _coopRoomsCache = r.rooms || [];
    _coopGuestRoomCache = r.guest_room || null;
    _coopPeersCache = r.room_peers || [];
    updateCoopSidebarBadge(_coopRoomsCache, _coopGuestRoomCache);
    if (document.getElementById('coopModalBody')) renderCoopRoomsBody(_coopLoggedIn);
    if (document.getElementById('assistModalBody')) renderRemoteAssistBody(_coopLoggedIn);
  } catch (e) {
    if (!silent) {
      const el = document.getElementById('coopModalBody') || document.getElementById('assistModalBody');
      if (el) el.innerHTML = `<div class="card card-pad" style="color:var(--err);">${esc(e.message)}</div>`;
      showBanner(e.message, 'err');
    }
  }
}

function coopFindPeerTransport(vip, deviceName) {
  if (!vip && !deviceName) return null;
  return _coopPeersCache.find(p => (vip && p.ipv4 === vip) || (deviceName && (p.hostname || '').toLowerCase() === deviceName.toLowerCase())) || null;
}

function getAllVisibleGameRooms() {
  const list = (_coopRoomsCache || []).filter(r => r.room_type !== 'collab');
  if (_coopGuestRoomCache && _coopGuestRoomCache.room_type !== 'collab') {
    if (!list.some(r => r.id === _coopGuestRoomCache.id)) list.push(_coopGuestRoomCache);
  }
  return list;
}

function getActiveCollabRoom() {
  const own = (_coopRoomsCache || []).find(r => r.room_type === 'collab' && r.status !== 'ended');
  if (own) return own;
  if (_coopGuestRoomCache && _coopGuestRoomCache.room_type === 'collab' && _coopGuestRoomCache.status !== 'ended') {
    return _coopGuestRoomCache;
  }
  return null;
}

let _assistMaskCode = false;

function formatAssistCodeDisplay(code) {
  const c = String(code || '').trim();
  if (c.startsWith('C-') && c.length > 6) {
    const body = c.slice(2);
    const mid = Math.floor(body.length / 2);
    return `C-${body.slice(0, mid)} ${body.slice(mid)}`;
  }
  return c;
}

async function assistToggleHost(checked) {
  const active = getActiveCollabRoom();
  if (checked) {
    if (!active || active.my_role !== 'host') {
      await collabSubmitCreate();
    }
  } else if (active && active.my_role === 'host') {
    await collabEndNow(active.id);
  }
}

async function assistRotateCode(roomId) {
  await collabEndNow(roomId);
  await collabSubmitCreate();
}

function renderRemoteAssistBody(loggedIn) {
  const el = document.getElementById('assistModalBody');
  if (!el) return;
  const isZh = lang() === 'zh';
  const activeCollab = getActiveCollabRoom();
  const hostCollab = (activeCollab && activeCollab.my_role === 'host') ? activeCollab : null;
  const assistCollab = (activeCollab && activeCollab.my_role !== 'host') ? activeCollab : null;
  const selfProf = getSelfProfileSummary();
  const acct = S.account || {};
  const deviceAddr = acct.virtual_ip || acct.device_name || (S.local_host?.hostname) || 'This PC';
  const deviceLabel = acct.device_name || (S.local_host?.hostname) || 'This PC';
  const who = selfProf.displayName || hostCollab?.owner_username || acct.username || '好友';
  const shareText = hostCollab
    ? ((_collabLastInvite && _collabLastInvite.invite_code === hostCollab.room_code)
        ? _collabLastInvite.share_text
        : (hostCollab.share_text || `嘿，我是 ${who}，邀请你通过 NodeDeck 临时远程协助我的电脑。\n协作口令：${hostCollab.room_code}`))
    : '';
  const peer = hostCollab?.collab_peer;

  const thisDeviceHtml = `
    <div class="card card-pad" style="padding:20px;margin-bottom:16px;max-width:760px;${hostCollab ? 'border-color:rgba(13,148,136,0.48);' : ''}">
      <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;padding-bottom:14px;border-bottom:1px solid var(--border);margin-bottom:16px;">
        <div>
          <div style="font-size:16px;font-weight:700;">${isZh ? '本设备' : 'This Device'}</div>
          <div class="muted" style="font-size:12px;margin-top:2px;">${esc(deviceLabel)}</div>
        </div>
        ${loggedIn ? `
          <label style="display:inline-flex;align-items:center;gap:10px;cursor:pointer;font-size:13px;color:var(--text-sec);">
            <span>${isZh ? '允许他人远程协助' : 'Allow Remote Assistance'}</span>
            <input type="checkbox" ${hostCollab ? 'checked' : ''} onchange="assistToggleHost(this.checked)" style="width:18px;height:18px;accent-color:var(--accent);cursor:pointer;" />
          </label>
        ` : `<button class="btn sm" onclick="navigateView('settings', 'account')">${isZh ? '登录后可发起被协助' : 'Sign in to Host'}</button>`}
      </div>

      <div style="display:grid;grid-template-columns:minmax(180px, 0.9fr) minmax(280px, 1.4fr);gap:24px;align-items:start;">
        <div>
          <div class="muted" style="font-size:12px;margin-bottom:6px;">${isZh ? '本设备标识' : 'Device Address'}</div>
          <div class="mono" style="font-size:24px;font-weight:700;letter-spacing:0.5px;user-select:text;">${esc(deviceAddr)}</div>
          <div class="muted" style="font-size:11.5px;margin-top:6px;">${isZh ? '独立加密临时通道' : 'Isolated temporary channel'}</div>
        </div>
        <div>
          <div class="muted" style="font-size:12px;margin-bottom:6px;">${isZh ? '临时协助口令 · 断开后自动失效' : 'Temporary Code · Auto-revokes on disconnect'}</div>
          <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
            ${hostCollab ? `
              <span class="mono" style="font-size:24px;font-weight:700;color:var(--accent);letter-spacing:0.5px;user-select:text;">${esc(_assistMaskCode ? 'C-•••• ••••' : formatAssistCodeDisplay(hostCollab.room_code))}</span>
              <button class="btn sm" title="${isZh ? '显示/隐藏' : 'Show/Hide'}" onclick="_assistMaskCode=!_assistMaskCode;renderRemoteAssistBody(${loggedIn})">${_assistMaskCode ? '显示' : '隐藏'}</button>
              <button class="btn sm" title="${isZh ? '刷新口令' : 'Regenerate'}" onclick="runBtnAction(this, () => assistRotateCode('${esc(hostCollab.id)}'))">${ICO.refresh}</button>
              <button class="btn prominent" style="margin-left:auto;" onclick="coopCopy(${JSON.stringify(shareText)})">${ICO.copy} ${isZh ? '复制并分享' : 'Copy & Share'}</button>
            ` : `
              <span class="mono muted" style="font-size:22px;font-weight:600;">${isZh ? '未开启' : 'Disabled'}</span>
              ${loggedIn ? `<button class="btn" style="margin-left:auto;" onclick="runBtnAction(this, () => collabSubmitCreate())">${ICO.link} ${isZh ? '生成临时口令' : 'Generate Code'}</button>` : ''}
            `}
          </div>
          <div class="muted" style="font-size:11.5px;margin-top:6px;">
            ${hostCollab
              ? (isZh ? '将口令或邀请链接发给好友，对方免账号即可协助本机' : 'Share the code or link; friends can connect even without an account')
              : (isZh ? '开启右上角开关后即刻生成一次性协助口令' : 'Enable the switch above to generate a one-time code')}
          </div>
          <div id="ccErr" style="color:var(--err);font-size:12px;margin-top:6px;"></div>
        </div>
      </div>

      ${hostCollab ? `
        <div style="margin-top:16px;padding:10px 12px;border-radius:8px;background:rgba(16,185,129,0.08);border:1px solid rgba(16,185,129,0.28);display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap;">
          <div style="font-size:12.5px;display:flex;align-items:center;gap:8px;">
            ${peer
              ? `<span class="dot on"></span><strong>${isZh ? '已接入：' : 'Connected: '}</strong>${esc(peer.display_name || peer.device_name)} (${esc(peer.platform || '')})`
              : `<span class="dot idle"></span><span class="muted">${isZh ? '等待好友通过口令或链接接入…' : 'Waiting for partner to connect…'}</span>`}
          </div>
          <button class="btn sm danger" onclick="runBtnAction(this, () => collabEndNow('${esc(hostCollab.id)}'))">${isZh ? '断开并回收权限' : 'Disconnect & Revoke'}</button>
        </div>
      ` : ''}
    </div>`;

  const assistActiveStrip = assistCollab ? `
    <div style="margin-bottom:14px;padding:12px;border-radius:10px;background:rgba(16,185,129,0.08);border:1px solid rgba(16,185,129,0.32);display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap;">
      <div>
        <div style="font-weight:600;font-size:13.5px;display:flex;align-items:center;gap:6px;"><span class="dot on"></span>${isZh ? '已连接到 ' : 'Connected to '}${esc(assistCollab.owner_username)} · ${esc(assistCollab.host?.device_name || assistCollab.room_code)}</div>
        <div class="mono muted" style="font-size:11.5px;margin-top:2px;">${esc(assistCollab.room_code)}</div>
      </div>
      <div style="display:flex;gap:8px;">
        <button class="btn prominent" onclick="runBtnAction(this, () => collabLaunchStream())">${ICO.playDisplay} ${isZh ? '打开远程桌面' : 'Open Desktop'}</button>
        <button class="btn danger" onclick="runBtnAction(this, () => collabEndNow('${esc(assistCollab.id)}'))">${isZh ? '断开' : 'Disconnect'}</button>
      </div>
    </div>` : '';

  const inspectCard = _collabInspectResult ? `
    <div style="margin-top:12px;padding:12px 14px;border-radius:10px;border:1px solid rgba(13,148,136,0.34);background:rgba(13,148,136,0.07);">
      <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap;">
        <div>
          <div style="font-weight:600;font-size:13.5px;">${esc(_collabInspectResult.info.inviter_username)} · ${esc(_collabInspectResult.info.host_device_name)} (${esc(_collabInspectResult.info.host_platform)})</div>
          <div class="muted" style="font-size:12px;margin-top:2px;">${isZh ? '口令' : 'Code'} <span class="mono">${esc(_collabInspectResult.info.invite_code)}</span> · ${isZh ? '断开后权限立即收回' : 'Auto-revokes on disconnect'}</div>
        </div>
        <div style="display:flex;gap:8px;align-items:center;">
          ${!loggedIn ? `<input class="input" id="caGuestName" value="协作者" style="width:110px;" placeholder="${isZh ? '你的称呼' : 'Name'}" />` : ''}
          ${_collabInspectResult.info.has_password ? `<input class="input" id="caPwd" type="password" style="width:120px;" placeholder="${isZh ? '附加密码' : 'Password'}" />` : ''}
          <button class="btn" onclick="_collabInspectResult=null;renderRemoteAssistBody(${loggedIn})">${isZh ? '取消' : 'Cancel'}</button>
          <button class="btn prominent" onclick="runBtnAction(this, () => collabSubmitAcceptAndStream())">${ICO.playDisplay} ${isZh ? '立即连接' : 'Connect Now'}</button>
        </div>
      </div>
      <div id="caErr" style="color:var(--err);font-size:12px;margin-top:6px;"></div>
    </div>` : '';

  const partnerCardHtml = `
    <div class="card card-pad" style="padding:20px;max-width:760px;">
      <div style="font-size:16px;font-weight:700;margin-bottom:4px;">${isZh ? '远控伙伴设备' : 'Connect to Partner Device'}</div>
      <div class="muted" style="font-size:12px;margin-bottom:14px;">${isZh ? '输入伙伴的协助口令或粘贴分享链接即可发起临时协助（免账号可用）' : 'Enter a partner temporary code or invite link (no account required)'}</div>
      ${assistActiveStrip}
      <div class="muted" style="font-size:12px;margin-bottom:6px;">${isZh ? '伙伴的协助口令或邀请链接' : 'Partner Code or Invite Link'}</div>
      <div style="display:flex;gap:10px;align-items:center;">
        <input class="input mono" id="caInput" style="flex:1;font-size:14px;" value="${esc(_collabPrefillInput)}" placeholder="${isZh ? '例如：C-XXXXXXXX 或粘贴完整邀请消息' : 'e.g. C-XXXXXXXX or paste invite link'}" onkeydown="if(event.key==='Enter')runBtnAction(document.getElementById('btnAssistConnect'), () => collabInspectInput())" />
        <button class="btn prominent" id="btnAssistConnect" style="min-width:86px;justify-content:center;" onclick="runBtnAction(this, () => collabInspectInput())">${isZh ? '连接' : 'Connect'}</button>
      </div>
      <div id="caInspectErr" style="color:var(--err);font-size:12px;margin-top:6px;"></div>
      ${inspectCard}
    </div>`;

  el.innerHTML = thisDeviceHtml + partnerCardHtml;
}

function renderCoopRoomsBody(loggedIn) {
  const el = document.getElementById('coopModalBody');
  if (!el) return;
  const isZh = lang() === 'zh';
  const gameRooms = getAllVisibleGameRooms();

  const selfProf = getSelfProfileSummary();
  const hasActiveGameRoom = gameRooms.some(r => r.is_active_on_this_device || r.is_guest_viewer);
  const profileBarHtml = `
    <div class="card card-pad" style="margin-bottom:12px;padding:10px 14px;">
      <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap;">
        <div style="display:flex;align-items:center;gap:8px;">
          ${renderAvatarChipHtml(selfProf.avatar, selfProf.displayName, _voiceState.localSpeaking)}
          <div>
            <div style="font-size:13px;font-weight:600;">${esc(selfProf.displayName)} ${selfProf.username && selfProf.username !== selfProf.displayName ? `<span class="muted" style="font-weight:400;font-size:11.5px;">(@${esc(selfProf.username)})</span>` : ''}</div>
            <div class="muted" style="font-size:11px;">${isZh ? '房间昵称与头像' : 'Room profile'}</div>
          </div>
        </div>
        <button class="btn sm" onclick="openProfileEditorInline()">${ICO.edit} ${isZh ? (_profileEditorOpen ? '收起' : '编辑资料') : (_profileEditorOpen ? 'Close' : 'Edit Profile')}</button>
      </div>
      ${_profileEditorOpen ? `
        <div style="margin-top:10px;padding-top:10px;border-top:1px solid var(--border);">
          <div style="display:flex;gap:10px;align-items:center;flex-wrap:wrap;margin-bottom:8px;">
            <span id="profAvatarPreview">${renderAvatarChipHtml(_profileAvatarDraft || selfProf.avatar, selfProf.displayName, false)}</span>
            <input class="input" id="profNickInput" value="${esc(selfProf.displayName)}" maxlength="32" placeholder="${isZh ? '昵称' : 'Display name'}" style="flex:1;min-width:150px;" />
            <label class="btn sm" style="cursor:pointer;">
              ${ICO.image} ${isZh ? '上传头像' : 'Upload Photo'}
              <input type="file" accept="image/png,image/jpeg,image/webp" style="display:none;" onchange="handleProfileAvatarFile(this)" />
            </label>
          </div>
          <div style="display:flex;gap:6px;flex-wrap:wrap;margin-bottom:8px;align-items:center;">
            ${PROFILE_AVATAR_PRESETS.map(p => `<button class="btn sm" style="padding:4px 7px;color:${p.color};border-color:${_profileAvatarDraft===p.code ? p.color : 'var(--border)'};background:${p.color}18;" onclick="selectProfileAvatarPreset('${p.code}')">${ICO[p.icon] || ICO.user}</button>`).join('')}
          </div>
          <div style="display:flex;justify-content:flex-end;gap:6px;">
            <button class="btn sm" onclick="_profileEditorOpen=false;renderCoopRoomsBody(${loggedIn})">${isZh ? '取消' : 'Cancel'}</button>
            <button class="btn sm prominent" onclick="runBtnAction(this, () => saveProfileInline())">${isZh ? '保存' : 'Save'}</button>
          </div>
        </div>` : ''}
    </div>
  `;

  const micOptionsHtml = `<option value="">${isZh ? '系统默认麦克风' : 'System Default Mic'}</option>` +
    _voiceState.mics.map((d, i) => `<option value="${esc(d.deviceId)}" ${d.deviceId === _voiceState.micDeviceId ? 'selected' : ''}>${esc(d.label || ((isZh ? '麦克风 ' : 'Microphone ') + (i + 1)))}</option>`).join('');
  const voiceBarHtml = hasActiveGameRoom ? `
    <div class="card card-pad" style="margin-bottom:12px;border-color:${_voiceState.joined ? 'rgba(16,185,129,0.5)' : 'var(--border)'};padding:10px 14px;">
      <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap;">
        <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
          <strong style="font-size:13px;display:inline-flex;align-items:center;gap:6px;"><span style="color:var(--accent);display:inline-flex;">${_voiceState.muted ? ICO.micOff : ICO.mic}</span>${isZh ? '房间语音' : 'Room Voice'}</strong>
          <span id="voiceActiveSpeakersPill" class="speaking-pill" style="display:none;"><span class="voice-eq"><i></i><i></i><i></i><i></i></span><span class="voice-speakers-text"></span></span>
          <select id="voiceMicSelect" onchange="selectVoiceMic(this.value)" style="max-width:210px;padding:4px 8px;font-size:12px;">${micOptionsHtml}</select>
          <button class="btn sm" onclick="runBtnAction(this, () => refreshVoiceMicList())" title="${isZh ? '刷新麦克风' : 'Refresh Mics'}">${ICO.refresh}</button>
        </div>
        <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap;">
          ${_voiceState.joined
            ? `<button class="btn sm ${_voiceState.muted ? 'prominent' : ''}" style="${_voiceState.muted ? 'background:#d97706;border-color:#d97706;' : ''}" onclick="toggleVoiceMute()">${_voiceState.muted ? ICO.micOff + ' ' + (isZh ? '已静音' : 'Muted') : ICO.mic + ' ' + (isZh ? '开麦中' : 'Live Mic')}</button>
               <button class="btn sm danger" onclick="runBtnAction(this, () => stopRoomVoice())">${isZh ? '退出语音' : 'Leave'}</button>`
            : `<button class="btn sm prominent" onclick="runBtnAction(this, () => startRoomVoice())">${ICO.mic} ${isZh ? '加入语音' : 'Join Voice'}</button>`}
        </div>
      </div>
      ${_voiceState.joined ? `
        <div style="display:flex;align-items:center;gap:10px;margin-top:8px;font-size:11.5px;">
          <span class="muted">${isZh ? '音量' : 'Level'}</span>
          <div style="flex:1;height:6px;background:rgba(128,128,128,0.18);border-radius:999px;overflow:hidden;">
            <div id="voiceLocalMeter" style="height:100%;width:${Math.min(100, Math.round((_voiceState.localLevel / 255) * 100))}%;background:${_voiceState.localSpeaking ? '#10b981' : '#64748b'};transition:width 60ms;"></div>
          </div>
          <span class="muted">${isZh ? '灵敏度' : 'Gate'}</span>
          <input type="range" min="5" max="80" value="${_voiceState.vadThreshold}" onchange="setVoiceVadThreshold(this.value)" style="width:76px;" />
        </div>` : ''}
      ${_voiceState.error ? `<div style="color:var(--err);font-size:11.5px;margin-top:5px;">${esc(_voiceState.error)}</div>` : ''}
    </div>
  ` : '';

  const tabsHtml = `
    <div class="tab-bar" style="margin-bottom:14px;">
      <button class="tab-pill ${_coopTab === 'rooms' ? 'active' : ''}" onclick="_coopTab='rooms';renderCoopRoomsBody(${loggedIn})">${ICO.gamepad} ${isZh ? `我的房间` : `Rooms`}${gameRooms.length ? `<span class="tab-badge">${gameRooms.length}</span>` : ''}</button>
      <button class="tab-pill ${_coopTab === 'create' ? 'active' : ''}" onclick="_coopTab='create';renderCoopRoomsBody(${loggedIn})">${ICO.plus} ${isZh ? '创建房间' : 'Create Room'}</button>
      <button class="tab-pill ${_coopTab === 'join' ? 'active' : ''}" onclick="_coopTab='join';renderCoopRoomsBody(${loggedIn})">${ICO.key} ${isZh ? '加入房间' : 'Join Room'}</button>
    </div>
    ${profileBarHtml}
    ${voiceBarHtml}
  `;

  if (_coopTab === 'create') {
    if (!loggedIn) {
      el.innerHTML = tabsHtml + `
        <div class="card card-pad" style="text-align:center;padding:24px;">
          <div style="font-weight:600;margin-bottom:8px;">${isZh ? '创建房间需先登录账号' : 'Sign in to create a room'}</div>
          <button class="btn prominent" onclick="navigateView('settings', 'account')">${isZh ? '去登录' : 'Sign In'}</button>
        </div>`;
      return;
    }
    const presetOpts = Object.keys(COOP_GAME_PRESETS).map(g => `<option value="${esc(g)}">${esc(g)}</option>`).join('');
    el.innerHTML = tabsHtml + `
      <div class="card card-pad" style="max-width:560px;">
        <div style="font-weight:600;font-size:14px;margin-bottom:12px;">${isZh ? '创建联机房间' : 'Create Co-op Room'}</div>
        <div class="field"><label>${isZh ? '房间名称' : 'Room Name'}</label><input class="input" id="crName" placeholder="${isZh ? '例如：周末 MC 联机' : 'e.g. Weekend Minecraft'}" /></div>
        <div class="field"><label>${isZh ? '游戏预设' : 'Game Preset'}</label>
          <select id="crGame" onchange="coopApplyPreset(this.value)">${presetOpts}</select>
        </div>
        <div class="field"><label>${isZh ? '开放游戏端口（端口/协议/名称）' : 'Game Ports (port/proto/label)'}</label>
          <input class="input mono" id="crPorts" value="25565/tcp/Minecraft" />
        </div>
        <div class="field"><label>${isZh ? '入房密码（可选）' : 'Room Password (optional)'}</label>
          <input class="input" id="crPwd" type="password" placeholder="${isZh ? '留空则凭房间码加入' : 'Optional'}" />
        </div>
        <div id="crErr" style="color:var(--err);font-size:12px;margin-top:6px;"></div>
        <div style="display:flex;justify-content:flex-end;gap:8px;margin-top:12px;">
          <button class="btn" onclick="_coopTab='rooms';renderCoopRoomsBody(${loggedIn})">${isZh ? '取消' : 'Cancel'}</button>
          <button class="btn prominent" onclick="runBtnAction(this, () => coopSubmitCreate())">${isZh ? '创建房间' : 'Create Room'}</button>
        </div>
      </div>`;
    return;
  }

  if (_coopTab === 'join') {
    el.innerHTML = tabsHtml + `
      <div class="card card-pad" style="max-width:520px;">
        <div style="font-weight:600;font-size:14px;margin-bottom:12px;">${isZh ? '加入联机房间' : 'Join Co-op Room'}</div>
        <div class="field"><label>${isZh ? '房间码或链接' : 'Room Code or Link'}</label>
          <input class="input mono" id="jrCode" value="${esc(_roomPrefillCode)}" placeholder="K7M9P2" style="text-transform:uppercase;letter-spacing:2px;font-size:15px;" />
        </div>
        ${!loggedIn ? `<div class="field"><label>${isZh ? '你的昵称' : 'Nickname'}</label><input class="input" id="jrGuestName" placeholder="${isZh ? '例如：小王' : 'e.g. Alex'}" /></div>` : ''}
        <div class="field"><label>${isZh ? '密码（可选）' : 'Password (if any)'}</label>
          <input class="input" id="jrPwd" type="password" placeholder="${isZh ? '无密码留空' : 'Optional'}" />
        </div>
        <div id="jrErr" style="color:var(--err);font-size:12px;margin-top:6px;"></div>
        <div style="display:flex;justify-content:flex-end;gap:8px;margin-top:12px;">
          <button class="btn" onclick="_coopTab='rooms';renderCoopRoomsBody(${loggedIn})">${isZh ? '取消' : 'Cancel'}</button>
          <button class="btn prominent" onclick="runBtnAction(this, () => coopSubmitJoin())">${isZh ? '加入房间' : 'Join Room'}</button>
        </div>
      </div>`;
    return;
  }

  if (!gameRooms.length) {
    el.innerHTML = tabsHtml + `
      <div class="card card-pad" style="text-align:center;padding:28px;">
        <div style="color:var(--secondary);margin-bottom:10px;display:inline-flex;transform:scale(1.6);">${ICO.gamepad}</div>
        <div style="font-weight:600;margin-bottom:6px;">${isZh ? '暂无联机房间' : 'No co-op rooms yet'}</div>
        <div class="muted" style="font-size:12px;margin-bottom:14px;">${isZh ? '创建房间或输入好友房间码即可联机开黑。' : 'Create a room or join with a friend’s code.'}</div>
        <div style="display:flex;gap:8px;justify-content:center;flex-wrap:wrap;">
          ${loggedIn ? `<button class="btn prominent" onclick="_coopTab='create';renderCoopRoomsBody(true)">${ICO.plus} ${isZh ? '创建房间' : 'Create Room'}</button>` : ''}
          <button class="btn ${loggedIn ? '' : 'prominent'}" onclick="_coopTab='join';renderCoopRoomsBody(${loggedIn})">${ICO.key} ${isZh ? '房间码加入' : 'Join by Code'}</button>
        </div>
      </div>`;
    return;
  }

  const cardsHtml = gameRooms.map(rm => {
    const host = rm.host || {};
    const canManage = (rm.is_host || rm.is_owner) && !rm.is_guest_viewer;
    const portsHtml = (rm.exposed_ports || []).length
      ? rm.exposed_ports.map((p, idx) => `
          <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;padding:7px 10px;border-radius:8px;background:rgba(128,128,128,0.08);margin-top:6px;">
            <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
              <span class="capsule compact online mono">${esc((p.protocol || 'tcp').toUpperCase())} :${p.port}</span>
              <strong>${esc(p.label || rm.game_name || 'Game')}</strong>
              ${p.connect_address ? `<span class="mono" style="color:var(--accent);font-weight:600;user-select:text;">${esc(p.connect_address)}</span>` : ''}
            </div>
            <div style="display:flex;gap:6px;align-items:center;">
              ${p.connect_address ? `<button class="btn sm" onclick="coopCopy('${esc(p.connect_address)}')">${isZh ? '复制地址' : 'Copy'}</button>` : ''}
              ${canManage ? `<button class="btn sm danger" onclick="runBtnAction(this, () => coopRemovePort('${esc(rm.id)}', ${idx}))">×</button>` : ''}
            </div>
          </div>`).join('')
      : `<div class="muted" style="font-size:12px;margin-top:6px;">${isZh ? '暂未开放端口' : 'No open ports'}</div>`;

    const membersHtml = (rm.members || []).map(m => {
      const tp = coopFindPeerTransport(m.virtual_ip, m.device_name);
      const shownName = m.display_name || m.username || 'Player';
      const isSpk = m.is_self ? _voiceState.localSpeaking : _voiceState.speakingIps.has(m.virtual_ip);
      const tpBadge = m.is_self
        ? `<span class="capsule compact">${isZh ? '本机' : 'This Device'}</span>`
        : (tp ? `<span class="capsule compact ${tp.is_p2p ? 'online' : ''}">${esc(tp.is_p2p ? 'P2P' : 'Relay')}${tp.latency_ms != null ? ' · ' + Math.round(tp.latency_ms) + 'ms' : ''}</span>` : '');
      return `
        <div class="voice-member-row ${isSpk ? 'speaking' : ''}" data-voice-ip="${esc(m.virtual_ip || '')}" data-voice-self="${m.is_self ? '1' : '0'}" data-voice-name="${esc(shownName)}" style="display:flex;align-items:center;justify-content:space-between;gap:8px;padding:7px 10px;border-top:1px solid var(--border);font-size:12.5px;">
          <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
            ${renderAvatarChipHtml(m.avatar, shownName, isSpk)}
            <span class="dot ${m.online ? 'on' : 'idle'}"></span>
            <strong>${esc(shownName)}</strong>
            <span class="speaking-pill voice-speaking-badge" style="display:${isSpk ? 'inline-flex' : 'none'};"><span class="voice-eq"><i></i><i></i><i></i><i></i></span> ${isZh ? '发言中' : 'Speaking'}</span>
            ${m.is_guest ? `<span class="capsule compact">${isZh ? '访客' : 'Guest'}</span>` : ''}
            <span class="muted">· ${esc(m.device_name)}</span>
            <span class="mono muted">${esc(m.virtual_ip)}</span>
            ${m.role === 'host' ? `<span class="capsule compact" style="background:rgba(245,158,11,0.16);color:#d97706;border-color:rgba(245,158,11,0.36);display:inline-flex;align-items:center;gap:3px;">${ICO.crown} ${isZh ? '房主' : 'Host'}</span>` : ''}
            ${tpBadge}
          </div>
          <div style="display:flex;gap:6px;">
            ${canManage && m.role !== 'host' && !m.is_guest ? `<button class="btn sm" onclick="runBtnAction(this, () => coopTransferHost('${esc(rm.id)}', ${m.user_id}, '${esc(m.device_id)}'))">${isZh ? '设为房主' : 'Make Host'}</button>` : ''}
            ${canManage && !m.is_self ? `<button class="btn sm danger" onclick="runBtnAction(this, () => coopKickMember('${esc(rm.id)}', ${m.user_id || 0}, '${esc(m.device_id || '')}', ${m.guest_id || 0}, '${esc(shownName)}'))">${isZh ? '踢出' : 'Kick'}</button>` : ''}
          </div>
        </div>`;
    }).join('');

    return `
      <div class="card card-pad" style="margin-bottom:12px;${(rm.is_active_on_this_device || rm.is_guest_viewer) ? 'border-color:rgba(16,185,129,0.55);' : ''}">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap;margin-bottom:10px;">
          <div>
            <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
              <strong style="font-size:15px;">${esc(rm.name)}</strong>
              <span class="capsule compact">${esc(rm.game_name || 'Co-op')}</span>
              ${rm.is_guest_viewer ? `<span class="capsule compact online">${isZh ? '访客已连入' : 'Guest'}</span>` : ''}
              ${rm.has_password ? `<span class="capsule compact" style="display:inline-flex;align-items:center;gap:3px;">${ICO.lock}</span>` : ''}
              <button class="capsule compact mono" style="cursor:pointer;display:inline-flex;align-items:center;gap:4px;" title="Copy Room Invite" onclick="coopCopy(${JSON.stringify((selfProf.displayName || '好友') + ' 邀请你一起玩「' + (rm.game_name || '联机游戏') + '」，房间「' + rm.name + '」已就绪！\\n房间码：' + rm.room_code)})">${isZh ? '房间码' : 'Code'}: <strong>${esc(rm.room_code)}</strong> ${ICO.copy}</button>
            </div>
            <div class="muted mono" style="font-size:11.5px;margin-top:3px;">
              ${isZh ? '房间 IP' : 'Room IP'}: ${esc(rm.my_virtual_ip)} · ${rm.is_host ? (isZh ? '房主' : 'Host') : (rm.is_guest_viewer ? (isZh ? '访客' : 'Guest') : (isZh ? '成员' : 'Member'))}
            </div>
          </div>
          <div style="display:flex;gap:6px;flex-wrap:wrap;">
            ${rm.is_guest_viewer
              ? `<button class="btn sm danger" onclick="runBtnAction(this, () => coopGuestLeave())">${isZh ? '退出房间' : 'Leave'}</button>`
              : `${rm.is_active_on_this_device
                  ? `<button class="btn sm" onclick="runBtnAction(this, () => coopDeactivate('${esc(rm.id)}'))">${isZh ? '断开连接' : 'Disconnect'}</button>`
                  : `<button class="btn sm prominent" onclick="runBtnAction(this, () => coopActivate('${esc(rm.id)}'))">${isZh ? '连入房间' : 'Connect'}</button>`}
                 <button class="btn sm" onclick="runBtnAction(this, () => coopLeave('${esc(rm.id)}'))">${isZh ? '退出' : 'Leave'}</button>
                 ${rm.is_owner ? `<button class="btn sm danger" onclick="requestCoopDelete('${esc(rm.id)}','${esc(rm.name)}')">${isZh ? '解散' : 'Disband'}</button>` : ''}`}
          </div>
        </div>

        <div style="padding:10px 12px;border-radius:10px;background:rgba(10,132,255,0.06);border:1px solid rgba(10,132,255,0.22);margin-bottom:10px;">
          <div style="font-size:13px;display:inline-flex;align-items:center;gap:6px;flex-wrap:wrap;">
            <span style="color:#d97706;display:inline-flex;">${ICO.crown}</span>
            <strong>${isZh ? '房主' : 'Host'}：</strong>
            <span>${esc(host.display_name || host.username || '-')} · ${esc(host.device_name || '-')}</span>
            <span class="mono" style="color:var(--accent);font-weight:700;user-select:text;">${esc(host.virtual_ip || '')}</span>
            <span class="capsule compact ${host.online ? 'online' : ''}">${host.online ? (isZh ? '在线' : 'Online') : (isZh ? '离线' : 'Offline')}</span>
          </div>
          <div style="font-size:12px;font-weight:600;margin-top:8px;display:flex;align-items:center;gap:5px;">${ICO.network} ${isZh ? '开放的联机端口' : 'Open Game Ports'}</div>
          ${portsHtml}
          ${canManage ? `
            <div style="display:flex;gap:6px;margin-top:8px;align-items:center;flex-wrap:wrap;">
              <input class="input" id="addPortNum_${esc(rm.id)}" type="number" min="1" max="65535" placeholder="${isZh ? '端口 (如 25565)' : 'Port'}" style="width:120px;" />
              <select id="addPortProto_${esc(rm.id)}" style="width:92px;">
                <option value="tcp">TCP</option>
                <option value="udp">UDP</option>
                <option value="both">TCP+UDP</option>
              </select>
              <input class="input" id="addPortLbl_${esc(rm.id)}" placeholder="${isZh ? '名称' : 'Label'}" style="flex:1;min-width:100px;" />
              <button class="btn sm prominent" onclick="runBtnAction(this, () => coopAddPort('${esc(rm.id)}'))">+ ${isZh ? '开放端口' : 'Add Port'}</button>
            </div>` : ''}
        </div>

        <div style="border:1px solid var(--border);border-radius:10px;overflow:hidden;">
          <div style="padding:7px 10px;font-size:12px;font-weight:600;background:rgba(128,128,128,0.06);display:flex;align-items:center;gap:6px;">
            <span style="color:var(--secondary);display:inline-flex;">${ICO.users}</span>
            ${isZh ? `房间成员 (${(rm.members || []).length}/${rm.max_members || 16})` : `Members (${(rm.members || []).length}/${rm.max_members || 16})`}
          </div>
          ${membersHtml}
        </div>
      </div>`;
  }).join('');

  el.innerHTML = tabsHtml + cardsHtml;
}

function coopApplyPreset(gameName) {
  const list = COOP_GAME_PRESETS[gameName] || [];
  const inp = document.getElementById('crPorts');
  if (inp) inp.value = list.map(p => `${p.port}/${p.protocol}/${p.label}`).join(', ');
}

function parsePortsSpec(raw) {
  return String(raw || '').split(',').map(s => s.trim()).filter(Boolean).map(tok => {
    const parts = tok.split('/').map(x => x.trim());
    const port = parseInt(parts[0], 10);
    const protocol = (parts[1] || 'tcp').toLowerCase();
    const label = parts[2] || '';
    return { port, protocol, label };
  }).filter(p => Number.isFinite(p.port) && p.port >= 1 && p.port <= 65535);
}

function coopCopy(text) {
  navigator.clipboard?.writeText(text).catch(() => {});
  showBanner((lang() === 'zh' ? '已复制：' : 'Copied: ') + text, 'ok');
}

async function coopSubmitCreate() {
  const name = document.getElementById('crName')?.value.trim() || '';
  const game_name = document.getElementById('crGame')?.value || 'Custom';
  const password = document.getElementById('crPwd')?.value || '';
  const exposed_ports = parsePortsSpec(document.getElementById('crPorts')?.value || '');
  const errEl = document.getElementById('crErr');
  try {
    await api('/api/rooms/create', { name, game_name, password, exposed_ports });
    _coopTab = 'rooms';
    await refreshCoopRoomsModal();
    refreshVoiceMicList();
    showBanner(lang() === 'zh' ? '联机房间已创建' : 'Room created', 'ok');
  } catch (e) { if (errEl) errEl.textContent = e.message; showBanner(e.message, 'err'); }
}

async function coopSubmitJoin() {
  const room_code = (document.getElementById('jrCode')?.value || '').trim();
  const password = document.getElementById('jrPwd')?.value || '';
  const guest_name = (document.getElementById('jrGuestName')?.value || '').trim() || '访客';
  const errEl = document.getElementById('jrErr');
  try {
    if (_coopLoggedIn) {
      await api('/api/rooms/join', { room_code: room_code.toUpperCase(), password });
    } else {
      await api('/api/rooms/guest-join', { room_code, password, guest_name });
    }
    _roomPrefillCode = '';
    _coopTab = 'rooms';
    await refreshCoopRoomsModal();
    refreshVoiceMicList();
    showBanner(lang() === 'zh' ? '已加入房间' : 'Joined room', 'ok');
  } catch (e) { if (errEl) errEl.textContent = e.message; showBanner(e.message, 'err'); }
}

async function coopGuestLeave() {
  await api('/api/guest/room/leave', {});
  await refreshCoopRoomsModal();
  refreshVoiceMicList();
  showBanner(lang() === 'zh' ? '已退出房间' : 'Left room', 'ok');
}

async function collabSubmitCreate() {
  const title = (document.getElementById('ccTitle')?.value || '').trim();
  const password = document.getElementById('ccPwd')?.value || '';
  const errEl = document.getElementById('ccErr');
  try {
    const res = await api('/api/collab/create', { title, password, expires_minutes: 60 });
    _collabLastInvite = res;
    if (res.share_text) {
      navigator.clipboard?.writeText(res.share_text).catch(() => {});
    }
    await refreshCoopRoomsModal();
    showBanner(lang() === 'zh' ? '协助邀请已生成并复制' : 'Invite copied', 'ok');
  } catch (e) { if (errEl) errEl.textContent = e.message; showBanner(e.message, 'err'); }
}

async function collabInspectInput(overrideRaw) {
  const raw = (overrideRaw !== undefined ? overrideRaw : (document.getElementById('caInput')?.value || '')).trim();
  _collabPrefillInput = raw;
  const errEl = document.getElementById('caInspectErr');
  if (!raw) {
    if (errEl) errEl.textContent = lang() === 'zh' ? '请粘贴协助邀请链接或口令' : 'Paste an invite link or code';
    return;
  }
  try {
    const res = await api('/api/collab/inspect', { input: raw });
    _collabInspectResult = res;
    renderRemoteAssistBody(_coopLoggedIn);
  } catch (e) {
    _collabInspectResult = null;
    if (errEl) errEl.textContent = e.message;
    showBanner(e.message, 'err');
  }
}

async function collabSubmitAcceptAndStream() {
  if (!_collabInspectResult) return;
  const errEl = document.getElementById('caErr');
  const guest_name = (document.getElementById('caGuestName')?.value || '').trim() || '协作者';
  const password = document.getElementById('caPwd')?.value || '';
  try {
    await api('/api/collab/accept', {
      input: _collabInspectResult.info.invite_code,
      server_url: _collabInspectResult.server_url,
      guest_name,
      password,
    });
    _collabInspectResult = null;
    _collabPrefillInput = '';
    await refreshCoopRoomsModal();
    showBanner(lang() === 'zh' ? '正在打开对方远程桌面…' : 'Opening remote desktop…', 'info');
    const st = await api('/api/collab/stream', {});
    showBanner(st.message || (lang() === 'zh' ? '远程协助已连接' : 'Remote desktop connected'), 'ok');
  } catch (e) {
    if (errEl) errEl.textContent = e.message;
    showBanner(e.message, 'err');
  }
}

async function collabLaunchStream() {
  try {
    showBanner(lang() === 'zh' ? '正在连接远程桌面…' : 'Connecting remote desktop…', 'info');
    const st = await api('/api/collab/stream', {});
    showBanner(st.message || (lang() === 'zh' ? '远程协助已连接' : 'Connected'), 'ok');
  } catch (e) {
    showBanner(e.message, 'err');
  }
}

async function collabEndNow(room_id) {
  try {
    await api('/api/collab/end', { room_id: room_id || '' });
    _collabLastInvite = null;
    await refreshCoopRoomsModal();
    showBanner(lang() === 'zh' ? '已断开远程协助' : 'Assistance ended', 'ok');
  } catch (e) {
    showBanner(e.message, 'err');
  }
}

async function pollIncomingDeepLink() {
  try {
    const r = await api('/api/deeplink/pending');
    if (r && r.invite && r.invite.code) {
      const inv = r.invite;
      if (inv.kind === 'collab') {
        _collabPrefillInput = inv.code;
        navigateView('assist');
        await collabInspectInput(inv.server_url ? `nodedeck://collab?code=${encodeURIComponent(inv.code)}&server=${encodeURIComponent(inv.server_url)}` : inv.code);
      } else {
        _roomPrefillCode = inv.code;
        navigateView('rooms', 'join');
      }
    }
  } catch (_) {}
}
// Deep links are triggered reactively via `S.has_pending_deeplink` on `/api/state` ticks
setTimeout(pollIncomingDeepLink, 800);

async function coopActivate(room_id) {
  try {
    await api('/api/rooms/activate', { room_id });
    await refreshCoopRoomsModal();
    refreshVoiceMicList();
    showBanner(lang() === 'zh' ? '已连入房间' : 'Connected to room', 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}
async function coopDeactivate(room_id) {
  try {
    await api('/api/rooms/deactivate', { room_id });
    await refreshCoopRoomsModal();
    refreshVoiceMicList();
    showBanner(lang() === 'zh' ? '已断开房间连接' : 'Disconnected from room', 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}
async function coopAddPort(room_id) {
  const rm = _coopRoomsCache.find(r => r.id === room_id);
  if (!rm) return;
  const port = parseInt(document.getElementById('addPortNum_' + room_id)?.value || '', 10);
  const protocol = document.getElementById('addPortProto_' + room_id)?.value || 'tcp';
  const label = (document.getElementById('addPortLbl_' + room_id)?.value || '').trim();
  if (!Number.isFinite(port) || port < 1 || port > 65535) return;
  const next = [...(rm.exposed_ports || []).map(p => ({ port: p.port, protocol: p.protocol, label: p.label })), { port, protocol, label }];
  try {
    await api('/api/rooms/ports', { room_id, exposed_ports: next });
    await refreshCoopRoomsModal();
    showBanner(lang() === 'zh' ? `已开放端口 :${port}` : `Opened port :${port}`, 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}
async function coopRemovePort(room_id, idx) {
  const rm = _coopRoomsCache.find(r => r.id === room_id);
  if (!rm) return;
  const next = (rm.exposed_ports || []).filter((_, i) => i !== idx).map(p => ({ port: p.port, protocol: p.protocol, label: p.label }));
  try {
    await api('/api/rooms/ports', { room_id, exposed_ports: next });
    await refreshCoopRoomsModal();
  } catch (e) { showBanner(e.message, 'err'); }
}
async function coopTransferHost(room_id, user_id, device_id) {
  try {
    await api('/api/rooms/transfer-host', { room_id, user_id, device_id });
    await refreshCoopRoomsModal();
    showBanner(lang() === 'zh' ? '已移交房主' : 'Host transferred', 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}
async function coopKickMember(room_id, user_id, device_id, guest_id, uname) {
  const isZh = lang() === 'zh';
  openModal(`
    <div class="modal-hdr"><span>${isZh ? '移出成员' : 'Remove Member'}</span><button onclick="closeModal()">×</button></div>
    <div style="font-size:13px;line-height:1.55;margin-bottom:14px;">${isZh ? `确定将「<strong>${esc(uname)}</strong>」移出房间吗？` : `Remove "<strong>${esc(uname)}</strong>" from this room?`}</div>
    <div class="modal-footer">
      <button class="btn" onclick="closeModal()">${isZh ? '取消' : 'Cancel'}</button>
      <button class="btn danger" id="btnConfirmKick">${isZh ? '确认移出' : 'Remove'}</button>
    </div>
  `);
  document.getElementById('btnConfirmKick').onclick = function() {
    runBtnAction(this, async () => {
      try {
        await api('/api/rooms/kick', { room_id, user_id, device_id, guest_id });
        closeModal();
        await refreshCoopRoomsModal();
        showBanner(isZh ? `已移出 ${uname}` : `Removed ${uname}`, 'ok');
      } catch (e) { closeModal(); showBanner(e.message, 'err'); }
    });
  };
}
async function coopLeave(room_id) {
  try {
    await api('/api/rooms/leave', { room_id });
    await refreshCoopRoomsModal();
    refreshVoiceMicList();
    showBanner(lang() === 'zh' ? '已退出房间' : 'Left room', 'ok');
  } catch (e) { showBanner(e.message, 'err'); }
}
function requestCoopDelete(room_id, room_name) {
  const isZh = lang() === 'zh';
  openModal(`
    <div class="modal-hdr"><span style="color:var(--critical);">${isZh ? '解散房间' : 'Disband Room'}</span><button onclick="closeModal()">×</button></div>
    <div style="font-size:13px;line-height:1.6;color:var(--secondary);margin-bottom:16px;">
      ${isZh
        ? `确定解散房间「<strong>${esc(room_name || '')}</strong>」？所有成员将立即断开，操作不可撤销。`
        : `Disband "<strong>${esc(room_name || '')}</strong>"? All members will disconnect immediately.`}
    </div>
    <div class="modal-footer">
      <button class="btn" onclick="closeModal()">${isZh ? '取消' : 'Cancel'}</button>
      <button class="btn danger" id="btnConfirmDisband">${isZh ? '确认解散' : 'Disband'}</button>
    </div>
  `);
  document.getElementById('btnConfirmDisband').onclick = function() {
    runBtnAction(this, async () => {
      try {
        await api('/api/rooms/delete', { room_id });
        closeModal();
        await refreshCoopRoomsModal();
        refreshVoiceMicList();
        showBanner(isZh ? '房间已解散' : 'Room disbanded', 'ok');
      } catch (e) {
        closeModal();
        showBanner(e.message, 'err');
      }
    });
  };
}
async function coopDelete(room_id, room_name) {
  requestCoopDelete(room_id, room_name || '');
}

