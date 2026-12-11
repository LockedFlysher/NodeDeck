// ---- Wire toolbar & boot ----
document.getElementById('btnAccount').onclick = () => navigateView('settings', 'account');
document.getElementById('meshCard').onclick = () => navigateView('settings', 'account');
document.getElementById('btnAddHost').onclick = () => openHostEditor(null);
document.getElementById('btnLocalHost').onclick = () => navigateView('settings', 'host');
document.getElementById('btnUpdateQuick').onclick = () => openUpdateModal(false);
document.getElementById('btnSettings').onclick = () => navigateView('settings', 'general');
const _mqlLight = window.matchMedia && window.matchMedia('(prefers-color-scheme: light)');
function applyTheme() {
  const pref = (S?.settings?.theme || 'system').toLowerCase();
  const sysLight = !!(_mqlLight && _mqlLight.matches);
  const effective = pref === 'light' ? 'light' : (pref === 'dark' ? 'dark' : (sysLight ? 'light' : 'dark'));
  document.documentElement.dataset.theme = effective;
  const btn = document.getElementById('btnTheme');
  if (btn) {
    btn.innerHTML = pref === 'light' ? ICO.sun : (pref === 'dark' ? ICO.moon : ICO.themeAuto);
    const lbl = lang() === 'zh'
      ? (pref === 'light' ? '外观：浅色（点击切换）' : (pref === 'dark' ? '外观：深色（点击切换）' : '外观：跟随系统（点击切换）'))
      : (pref === 'light' ? 'Appearance: Light' : (pref === 'dark' ? 'Appearance: Dark' : 'Appearance: System'));
    btn.title = lbl;
  }
  try {
    window.webkit?.messageHandlers?.theme?.postMessage(effective);
  } catch {}
}
if (_mqlLight && _mqlLight.addEventListener) {
  _mqlLight.addEventListener('change', () => applyTheme());
}
applyTheme();

document.getElementById('btnTheme').onclick = async () => {
  const order = ['system', 'light', 'dark'];
  const cur = (S?.settings?.theme || 'system').toLowerCase();
  const next = order[(order.indexOf(cur) + 1) % order.length];
  try {
    await api('/api/settings', { theme: next });
    applyTheme();
  } catch (e) { showBanner(e.message, 'err'); }
};
document.getElementById('btnLang').onclick = async () => {
  await api('/api/settings', { language: lang() === 'zh' ? 'en' : 'zh' });
  applyTheme();
  renderSidebar(); renderMain();
};
document.getElementById('searchInput').oninput = e => { searchText = e.target.value; renderSidebar(); };
document.getElementById('btnSearchClear').onclick = () => {
  searchText = ''; document.getElementById('searchInput').value = ''; renderSidebar();
};
document.querySelectorAll('#filterSeg button').forEach(b => {
  b.onclick = () => { hostFilter = b.dataset.filter; renderSidebar(); };
});

let lastSeenStreamNoticeId = 0;
function checkStreamExitNotice() {
  const n = S?.last_stream_notice;
  if (n && n.id && n.id > lastSeenStreamNoticeId) {
    lastSeenStreamNoticeId = n.id;
    const msg = lang() === 'zh' ? n.message_zh : n.message_en;
    if (msg) showBanner(msg, 'err');
  }
}

let lastMainFingerprint = '';
let lastSidebarFingerprint = '';
let _statePollInFlight = false;
function computeSidebarFingerprint() {
  if (!S) return '';
  const hosts = (S.hosts || []).map(h => {
    const p = (S.probes || {})[h.id] || {};
    return [h.id, h.alias, h.pinned, h.source, h.platform, h.virtual_ip, !!p.online, p.latency_ms != null ? Math.round(p.latency_ms) : -1, p.route_badge || '', !!p.sunshine_paired, p.metrics?.gpu_util ?? -1];
  });
  return JSON.stringify({
    view: activeView,
    sel: selectedHostId,
    filter: hostFilter,
    q: searchText,
    hosts,
    mesh: S.mesh ? [S.mesh.logged_in, S.mesh.username, S.mesh.display_name, S.mesh.avatar, S.mesh.virtual_ip, S.mesh.daemon_running] : null,
    lh: S.local_host ? [S.local_host.full_ready, S.local_host.running] : null,
    upd: S.update ? [S.update.has_update, S.update.latest_version, S.update.state] : null,
    lang: lang(),
  });
}
function syncSidebarIfChanged() {
  const fp = computeSidebarFingerprint();
  if (fp !== lastSidebarFingerprint) {
    lastSidebarFingerprint = fp;
    renderSidebar();
  }
}
function computeMainFingerprint() {
  if (!S) return '';
  if (activeView === 'rooms' || activeView === 'assist') {
    return JSON.stringify({ view: activeView, lang: lang() });
  }
  if (activeView === 'settings') {
    return JSON.stringify({ view: 'settings', sub: settingsSubTab, lh: S.local_host, mesh: S.mesh, settings: S.settings, upd: S.update, lang: lang() });
  }
  if (!selectedHostId) return '';
  const h = S.hosts.find(x => x.id === selectedHostId);
  const p = S.probes[selectedHostId] || null;
  const fwds = (S.port_forwards || []).filter(f => f.host_id === selectedHostId);
  return JSON.stringify({
    view: 'host',
    tab: activeTab,
    h,
    p: p ? { ...p, last_checked_epoch: 0 } : null,
    lh: S.local_host,
    fwds,
    af: S.active_forward_ids,
    lang: lang(),
  });
}
function isUserEditingMain() {
  const active = document.activeElement;
  if (!active) return false;
  const pane = document.getElementById('mainPane');
  if (!pane || !pane.contains(active)) return false;
  const tag = (active.tagName || '').toUpperCase();
  return tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT';
}
function syncMainIfChanged() {
  const fp = computeMainFingerprint();
  if (fp !== lastMainFingerprint && !isUserEditingMain()) {
    lastMainFingerprint = fp;
    renderMain();
  }
}

async function pollStateTick() {
  if (_statePollInFlight || document.hidden) return;
  _statePollInFlight = true;
  try {
    S = await api('/api/state');
    checkStreamExitNotice();
    syncSidebarIfChanged();
    syncMainIfChanged();
    if (S && S.has_pending_deeplink) {
      pollIncomingDeepLink();
    }
  } catch {}
  finally {
    _statePollInFlight = false;
  }
}

async function boot() {
  try {
    S = await api('/api/state');
    if (S?.last_stream_notice?.id) lastSeenStreamNoticeId = S.last_stream_notice.id;
    applyTheme();
    lastSidebarFingerprint = computeSidebarFingerprint();
    renderSidebar();
    lastMainFingerprint = computeMainFingerprint();
    renderMain();
    if ((S?.settings?.accepted_terms_version || '') !== TERMS_VERSION) {
      openUserAgreementModal(true);
    }
    setInterval(pollStateTick, 4000);
    document.addEventListener('visibilitychange', () => {
      if (!document.hidden) pollStateTick();
    });
  } catch (e) {
    document.getElementById('mainPane').innerHTML = `<div class="empty-state">${esc(e.message)}</div>`;
  }
}
boot();
