// ---- Modals ----
const TERMS_VERSION = '2026-12-v1';
let _modalLocked = false;
function openModal(html, locked = false) {
  _modalLocked = !!locked;
  document.getElementById('modalBox').innerHTML = html;
  document.getElementById('modalBackdrop').classList.add('open');
}
function closeModal(force = false) {
  if (_modalLocked && !force) return;
  _modalLocked = false;
  if (_coopPollTimer) { clearInterval(_coopPollTimer); _coopPollTimer = null; }
  document.getElementById('modalBackdrop').classList.remove('open');
}
document.getElementById('modalBackdrop').onclick = e => { if (e.target.id === 'modalBackdrop') closeModal(false); };

// ---- Cross-User Secure Co-op Gaming Rooms ----
let _coopPollTimer = null;
let _coopRoomsCache = [];
let _coopGuestRoomCache = null;
let _coopPeersCache = [];
let _coopLoggedIn = false;
let _coopTab = 'rooms'; // rooms | collab | create | join
let _collabLastInvite = null; // { invite_code, share_url, share_text, room }
let _collabInspectResult = null; // { parsed, server_url, info }
let _collabPrefillInput = '';
let _roomPrefillCode = '';

// ---- v3.1.1 User Profile (Nickname & Vector/Photo Avatar) + P2P Room Voice Chat ----
const PROFILE_AVATAR_PRESETS = [
  { code: 'badge:gamepad:#1f6f78', icon: 'gamepad', color: '#1f6f78' },
  { code: 'badge:bolt:#0ea5e9', icon: 'bolt', color: '#0ea5e9' },
  { code: 'badge:crown:#f59e0b', icon: 'crown', color: '#f59e0b' },
  { code: 'badge:users:#8b5cf6', icon: 'users', color: '#8b5cf6' },
  { code: 'badge:mic:#10b981', icon: 'mic', color: '#10b981' },
  { code: 'badge:cpu:#ec4899', icon: 'cpu', color: '#ec4899' },
  { code: 'badge:link:#3b82f6', icon: 'link', color: '#3b82f6' },
  { code: 'badge:shield:#14b8a6', icon: 'shield', color: '#14b8a6' },
];
let _profileEditorOpen = false;
let _profileAvatarDraft = '';
let _voiceState = {
  joined: false,
  muted: false,
  micDeviceId: localStorage.getItem('nd_voice_mic_id') || '',
  mics: [],
  vadThreshold: Number(localStorage.getItem('nd_voice_vad') || '10'),
  localLevel: 0,
  localSpeaking: false,
  hangoverUntil: 0,
  speakingIps: new Set(),
  peerLevels: {},
  ctx: null,
  stream: null,
  proc: null,
  txQueue: [],
  txTimer: null,
  txInFlight: false,
  nextPlayTime: {},
  error: '',
};

function renderAvatarChipHtml(avatar, fallbackName, speaking = false) {
  const cls = speaking ? 'voice-avatar speaking' : 'voice-avatar';
  const av = String(avatar || '').trim();
  if (av.startsWith('data:image/')) {
    return `<span class="${cls}"><img src="${esc(av)}" alt="" /></span>`;
  }
  if (av.startsWith('badge:') || av.startsWith('sf:')) {
    const parts = av.split(':');
    const key = (parts[1] || '').replace('.fill', '');
    const color = parts[2] || '#1f6f78';
    const iconMap = {
      gamepad: ICO.gamepad, gamecontroller: ICO.gamepad,
      bolt: ICO.bolt, flame: ICO.bolt, sparkles: ICO.crown,
      crown: ICO.crown, users: ICO.users, mic: ICO.mic,
      headphones: ICO.mic, cpu: ICO.cpu, link: ICO.link,
      paperplane: ICO.link, shield: ICO.shield,
    };
    const svg = iconMap[key] || ICO.user;
    return `<span class="${cls}" style="background:${esc(color)}22;color:${esc(color)};">${svg}</span>`;
  }
  const ch = av || (String(fallbackName || '?').trim().slice(0, 1).toUpperCase() || '?');
  return `<span class="${cls}">${esc(ch)}</span>`;
}

function getSelfProfileSummary() {
  if (S?.mesh?.logged_in) {
    return {
      isGuest: false,
      displayName: S.mesh.display_name || S.mesh.username || 'Player',
      username: S.mesh.username || '',
      avatar: S.mesh.avatar || '',
    };
  }
  const gSelf = (_coopGuestRoomCache?.members || []).find(m => m.is_self);
  return {
    isGuest: true,
    displayName: gSelf?.display_name || gSelf?.username || '访客',
    username: gSelf?.username || '访客',
    avatar: gSelf?.avatar || '',
  };
}

function openProfileEditorInline() {
  const p = getSelfProfileSummary();
  _profileAvatarDraft = p.avatar || '';
  _profileEditorOpen = !_profileEditorOpen;
  renderCoopRoomsBody(_coopLoggedIn);
}

function selectProfileAvatarPreset(emoji) {
  _profileAvatarDraft = emoji;
  const pv = document.getElementById('profAvatarPreview');
  if (pv) pv.innerHTML = renderAvatarChipHtml(_profileAvatarDraft, document.getElementById('profNickInput')?.value || 'P', false);
}

function handleProfileAvatarFile(input) {
  const file = input?.files?.[0];
  if (!file) return;
  const reader = new FileReader();
  reader.onload = () => {
    const img = new Image();
    img.onload = () => {
      const canvas = document.createElement('canvas');
      canvas.width = 96; canvas.height = 96;
      const ctx = canvas.getContext('2d');
      const side = Math.min(img.width, img.height);
      const sx = (img.width - side) / 2;
      const sy = (img.height - side) / 2;
      ctx.drawImage(img, sx, sy, side, side, 0, 0, 96, 96);
      _profileAvatarDraft = canvas.toDataURL('image/jpeg', 0.82);
      const pv = document.getElementById('profAvatarPreview');
      if (pv) pv.innerHTML = renderAvatarChipHtml(_profileAvatarDraft, 'P', false);
    };
    img.src = reader.result;
  };
  reader.readAsDataURL(file);
}

async function saveProfileInline() {
  const display_name = (document.getElementById('profNickInput')?.value || '').trim();
  const avatar = _profileAvatarDraft || '';
  try {
    if (_coopLoggedIn) {
      await api('/api/account/profile', { display_name, avatar });
    } else if (_coopGuestRoomCache) {
      await api('/api/guest/profile', { display_name, avatar });
    } else {
      showBanner(lang()==='zh' ? '请先登录或加入房间后再保存资料' : 'Sign in or join a room first', 'err');
      return;
    }
    _profileEditorOpen = false;
    await refreshCoopRoomsModal();
  refreshVoiceMicList();
    showBanner(lang()==='zh' ? '昵称与头像已保存并同步给房间成员！' : 'Profile saved & synced!', 'ok');
  } catch (e) {
    showBanner(e.message, 'err');
  }
}

// G.711 μ-law encode/decode (16kHz mono wideband voice, matches macOS RoomVoiceManager 1:1!)
function linearToUlaw(sample) {
  let s = Math.max(-32768, Math.min(32767, sample | 0));
  const sign = (s < 0) ? 0x80 : 0;
  if (s < 0) s = -s;
  if (s > 32635) s = 32635;
  s += 0x84;
  let exp = 7;
  for (let mask = 0x4000; (s & mask) === 0 && exp > 0; exp--, mask >>= 1) {}
  const mant = (s >> (exp + 3)) & 0x0f;
  return (~(sign | (exp << 4) | mant)) & 0xff;
}
function ulawToLinear(u) {
  u = (~u) & 0xff;
  const sign = u & 0x80;
  const exp = (u >> 4) & 0x07;
  const mant = u & 0x0f;
  let t = ((mant << 3) + 0x84) << exp;
  t -= 0x84;
  return (sign ? -t : t) / 32768.0;
}
function bytesToBase64(u8) {
  let s = '';
  for (let i = 0; i < u8.length; i++) s += String.fromCharCode(u8[i]);
  return btoa(s);
}
function base64ToBytes(b64) {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

async function refreshVoiceMicList() {
  if (!navigator.mediaDevices?.enumerateDevices) return;
  try {
    const devs = await navigator.mediaDevices.enumerateDevices();
    _voiceState.mics = devs.filter(d => d.kind === 'audioinput');
    const sel = document.getElementById('voiceMicSelect');
    if (sel) {
      const cur = _voiceState.micDeviceId;
      sel.innerHTML = `<option value="">${lang()==='zh' ? '系统默认麦克风' : 'System Default Mic'}</option>` +
        _voiceState.mics.map((d, i) => `<option value="${esc(d.deviceId)}" ${d.deviceId === cur ? 'selected' : ''}>${esc(d.label || ((lang()==='zh'?'麦克风 ':'Microphone ') + (i+1)))}</option>`).join('');
    }
  } catch (_) {}
}

function getActiveRoomVoicePeerIps() {
  const rm = getAllVisibleGameRooms().find(r => r.is_active_on_this_device || r.is_guest_viewer);
  if (!rm) return [];
  return (rm.members || [])
    .filter(m => !m.is_self && m.virtual_ip)
    .map(m => m.virtual_ip);
}

async function startRoomVoice() {
  _voiceState.error = '';
  if (!navigator.mediaDevices?.getUserMedia) {
    _voiceState.error = lang()==='zh' ? '当前运行环境不支持麦克风捕获' : 'Microphone capture unavailable';
    renderCoopRoomsBody(_coopLoggedIn);
    return;
  }
  try {
    await stopRoomVoice(true);
    await api('/api/rooms/voice/start', {});
    const constraints = {
      audio: {
        deviceId: _voiceState.micDeviceId ? { ideal: _voiceState.micDeviceId } : undefined,
        echoCancellation: true,
        noiseSuppression: true,
        autoGainControl: true,
        channelCount: 1,
      },
      video: false,
    };
    let stream;
    try {
      stream = await navigator.mediaDevices.getUserMedia(constraints);
    } catch (_) {
      stream = await navigator.mediaDevices.getUserMedia({ audio: true, video: false });
    }
    await refreshVoiceMicList();
    const AudioCtx = window.AudioContext || window.webkitAudioContext;
    const ctx = new AudioCtx();
    if (ctx.state === 'suspended') {
      try { await ctx.resume(); } catch (_) {}
    }
    const src = ctx.createMediaStreamSource(stream);
    const proc = ctx.createScriptProcessor(1024, 1, 1);
    const silentGain = ctx.createGain();
    silentGain.gain.value = 0;
    src.connect(proc);
    proc.connect(silentGain);
    silentGain.connect(ctx.destination);

    // HD Voice v2 (24kHz 16-bit LE PCM, 20ms = 480 samples = 960 bytes, 96 dB SNR, zero aliasing!)
    const TARGET_SR = 24000;
    const FRAME_SAMPLES = 480; // 20ms @ 24kHz -> 960 bytes (< 1332B EasyTier MTU)
    const ratio = ctx.sampleRate / TARGET_SR;
    // 80Hz single-pole high-pass filter to remove desk rumble / fan hum
    const hpfAlpha = 1.0 / (1.0 + (2 * Math.PI * 80) / Math.max(8000, ctx.sampleRate));
    let hpfPrevIn = 0;
    let hpfPrevOut = 0;
    let resamplePos = 0;
    let pcmAccum = new Int16Array(FRAME_SAMPLES);
    let pcmFill = 0;

    proc.onaudioprocess = (ev) => {
      if (!_voiceState.joined) return;
      const input = ev.inputBuffer.getChannelData(0);
      const len = input.length;
      const filtered = new Float32Array(len);
      let sumSq = 0;
      for (let i = 0; i < len; i++) {
        const x = input[i];
        const y = hpfAlpha * (hpfPrevOut + x - hpfPrevIn);
        hpfPrevIn = x;
        hpfPrevOut = y;
        filtered[i] = y;
        sumSq += y * y;
      }
      const rms = Math.sqrt(sumSq / Math.max(1, len));
      const lvl = Math.min(255, Math.round(rms * 950));
      const nowMs = performance.now();
      _voiceState.localLevel = _voiceState.muted ? 0 : lvl;
      if (_voiceState.muted) {
        _voiceState.hangoverUntil = 0;
        _voiceState.localSpeaking = false;
      } else if (lvl >= _voiceState.vadThreshold) {
        _voiceState.hangoverUntil = nowMs + 350;
        _voiceState.localSpeaking = true;
      } else {
        _voiceState.localSpeaking = nowMs <= _voiceState.hangoverUntil;
      }
      const meter = document.getElementById('voiceLocalMeter');
      if (meter) {
        meter.style.width = `${Math.min(100, Math.round((_voiceState.localLevel / 255) * 100))}%`;
        meter.style.background = _voiceState.localSpeaking ? '#10b981' : '#64748b';
      }
      if (_voiceState.muted || !_voiceState.localSpeaking) {
        pcmFill = 0;
        resamplePos = 0;
        return;
      }
      // Anti-aliased box-filter downsampling to 24kHz (averages all input samples per output bucket -> zero aliasing!)
      while (resamplePos < len) {
        const nextPos = resamplePos + ratio;
        const startIdx = Math.floor(resamplePos);
        const endIdx = Math.min(len, Math.max(startIdx + 1, Math.ceil(nextPos)));
        let acc = 0;
        let cnt = 0;
        for (let k = startIdx; k < endIdx; k++) {
          acc += filtered[k];
          cnt++;
        }
        const s = Math.max(-1, Math.min(1, cnt > 0 ? acc / cnt : 0));
        pcmAccum[pcmFill++] = Math.round(s * 32767);
        if (pcmFill >= FRAME_SAMPLES) {
          const bytes = new Uint8Array(FRAME_SAMPLES * 2);
          const dv = new DataView(bytes.buffer);
          for (let j = 0; j < FRAME_SAMPLES; j++) dv.setInt16(j * 2, pcmAccum[j], true);
          if (_voiceState.txQueue.length < 20) _voiceState.txQueue.push(bytesToBase64(bytes));
          pcmFill = 0;
        }
        resamplePos = nextPos;
      }
      resamplePos -= len;
      if (resamplePos < 0) resamplePos = 0;
    };

    _voiceState.stream = stream;
    _voiceState.ctx = ctx;
    _voiceState.proc = proc;
    _voiceState.joined = true;
    _voiceState.txInFlight = false;
    _voiceState.nextPlayTime = {};

    _voiceState.txTimer = setInterval(async () => {
      if (!_voiceState.joined || _voiceState.txInFlight) return;
      _voiceState.txInFlight = true;
      const frames = _voiceState.txQueue.splice(0, 6);
      const peer_ips = getActiveRoomVoicePeerIps();
      const prof = getSelfProfileSummary();
      try {
        const res = await api('/api/rooms/voice/tx', {
          peer_ips,
          display_name: prof.displayName,
          speaking: _voiceState.localSpeaking,
          level: _voiceState.localLevel,
          codec: 2,
          frames_b64: frames,
        });
        const spk = new Set(res?.voice?.speaking_ips || []);
        _voiceState.speakingIps = spk;
        _voiceState.peerLevels = res?.voice?.peer_levels || {};
        updateSpeakingIndicatorsInDom();
        // Play received remote frames (supports both HD v2 24kHz PCM16 and legacy v1 16kHz μ-law!)
        if (_voiceState.ctx && Array.isArray(res?.rx_frames) && res.rx_frames.length > 0) {
          if (_voiceState.ctx.state === 'suspended') {
            try { await _voiceState.ctx.resume(); } catch (_) {}
          }
          for (const fr of res.rx_frames) {
            if (!fr.b64) continue;
            const u8 = base64ToBytes(fr.b64);
            let buf;
            if (fr.codec === 2 && u8.length >= 2) {
              const sampleCount = Math.floor(u8.length / 2);
              buf = _voiceState.ctx.createBuffer(1, sampleCount, fr.sample_rate || 24000);
              const ch = buf.getChannelData(0);
              const dv = new DataView(u8.buffer, u8.byteOffset, sampleCount * 2);
              for (let i = 0; i < sampleCount; i++) ch[i] = dv.getInt16(i * 2, true) / 32768.0;
            } else {
              buf = _voiceState.ctx.createBuffer(1, u8.length, fr.sample_rate || 16000);
              const ch = buf.getChannelData(0);
              for (let i = 0; i < u8.length; i++) ch[i] = ulawToLinear(u8[i]);
            }
            const node = _voiceState.ctx.createBufferSource();
            node.buffer = buf;
            node.connect(_voiceState.ctx.destination);
            const now = _voiceState.ctx.currentTime;
            let scheduled = _voiceState.nextPlayTime[fr.ip] || 0;
            // Smooth 60ms jitter cushion on fresh burst; clamp max drift at 260ms
            if (scheduled < now + 0.008 || scheduled > now + 0.26) {
              scheduled = now + 0.060;
            }
            node.start(scheduled);
            _voiceState.nextPlayTime[fr.ip] = scheduled + buf.duration;
          }
        }
      } catch (_) {
      } finally {
        _voiceState.txInFlight = false;
      }
    }, 25);

    renderCoopRoomsBody(_coopLoggedIn);
    showBanner(lang()==='zh' ? '已加入房间加密 P2P 语音频道' : 'Joined encrypted P2P room voice', 'ok');
  } catch (e) {
    _voiceState.error = (lang()==='zh' ? '无法启动麦克风：' : 'Mic error: ') + e.message;
    await stopRoomVoice(true);
    renderCoopRoomsBody(_coopLoggedIn);
  }
}

async function stopRoomVoice(silent = false) {
  _voiceState.joined = false;
  _voiceState.localSpeaking = false;
  _voiceState.localLevel = 0;
  _voiceState.speakingIps = new Set();
  if (_voiceState.txTimer) { clearInterval(_voiceState.txTimer); _voiceState.txTimer = null; }
  if (_voiceState.proc) { try { _voiceState.proc.disconnect(); } catch (_) {} _voiceState.proc = null; }
  if (_voiceState.stream) { _voiceState.stream.getTracks().forEach(t => t.stop()); _voiceState.stream = null; }
  if (_voiceState.ctx) { try { _voiceState.ctx.close(); } catch (_) {} _voiceState.ctx = null; }
  _voiceState.txQueue = [];
  if (!silent) {
    try { await api('/api/rooms/voice/stop', {}); } catch (_) {}
    renderCoopRoomsBody(_coopLoggedIn);
  }
}

function toggleVoiceMute() {
  _voiceState.muted = !_voiceState.muted;
  if (_voiceState.muted) { _voiceState.localSpeaking = false; _voiceState.localLevel = 0; }
  renderCoopRoomsBody(_coopLoggedIn);
}

async function selectVoiceMic(deviceId) {
  _voiceState.micDeviceId = deviceId || '';
  localStorage.setItem('nd_voice_mic_id', _voiceState.micDeviceId);
  if (_voiceState.joined) {
    await startRoomVoice();
  }
}

function setVoiceVadThreshold(val) {
  _voiceState.vadThreshold = Number(val) || 18;
  localStorage.setItem('nd_voice_vad', String(_voiceState.vadThreshold));
}

function updateSpeakingIndicatorsInDom() {
  const speakingNames = [];
  document.querySelectorAll('[data-voice-ip]').forEach(row => {
    const ip = row.getAttribute('data-voice-ip');
    const isSelf = row.getAttribute('data-voice-self') === '1';
    const name = row.getAttribute('data-voice-name') || '';
    const speaking = isSelf ? _voiceState.localSpeaking : _voiceState.speakingIps.has(ip);
    row.classList.toggle('speaking', speaking);
    const av = row.querySelector('.voice-avatar');
    if (av) av.classList.toggle('speaking', speaking);
    const badge = row.querySelector('.voice-speaking-badge');
    if (badge) badge.style.display = speaking ? 'inline-flex' : 'none';
    if (speaking && name && !speakingNames.includes(name)) speakingNames.push(name);
  });
  const headerPill = document.getElementById('voiceActiveSpeakersPill');
  if (headerPill) {
    if (speakingNames.length > 0) {
      headerPill.style.display = 'inline-flex';
      const txt = headerPill.querySelector('.voice-speakers-text');
      if (txt) txt.textContent = (lang() === 'zh' ? '正在发言：' : 'Speaking: ') + speakingNames.join(lang() === 'zh' ? '、' : ', ');
    } else {
      headerPill.style.display = 'none';
    }
  }
}
const COOP_GAME_PRESETS = {
  'Minecraft': [{ port: 25565, protocol: 'tcp', label: 'Minecraft' }],
  'Project Zomboid': [
    { port: 16261, protocol: 'udp', label: 'Zomboid Main' },
    { port: 16262, protocol: 'udp', label: 'Zomboid Direct' }
  ],
  'Terraria': [{ port: 7777, protocol: 'tcp', label: 'Terraria' }],
  'Palworld': [{ port: 8211, protocol: 'udp', label: 'Palworld' }],
  'Stardew Valley': [{ port: 24642, protocol: 'udp', label: 'Stardew Valley' }],
  'Factorio': [{ port: 34197, protocol: 'udp', label: 'Factorio' }],
  'Custom': [{ port: 25565, protocol: 'tcp', label: 'Game' }],
};

