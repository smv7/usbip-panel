let profiles = ['daily', 'reports', 'cold'];
let tokens = [];
let activeProfile = 'daily';
let latestState = {};
let boundBusids = new Set();
let forceWizardOpen = false;
let dirty = false;
let syncingBusid = null;

const $ = (id) => document.getElementById(id);

function fmtTime(ts) {
  if (!ts) return 'никогда';
  return new Date(ts * 1000).toLocaleTimeString();
}

function applyDiffMsg(prevBound, newBound) {
  const bind = Math.max(0, newBound - prevBound);
  const unbind = Math.max(0, prevBound - newBound);
  const keep = Math.min(prevBound, newBound);
  const parts = [];
  if (bind > 0) parts.push(`+bind ${bind}`);
  if (unbind > 0) parts.push(`-unbind ${unbind}`);
  if (keep > 0) parts.push(`keep ${keep}`);
  return parts.length ? parts.join(' ') : 'keep 0';
}

function getPveCmd() {
  const key = $('pve-pubkey').value.trim();
  const q = key ? `&pubkey=${encodeURIComponent(key)}` : '';
  return `curl -fsSL "${location.origin}/api.php?action=setup-pve${q}" | bash`;
}

function getWinCmd() {
  return `irm ${location.origin}/api.php?action=install-client | iex`;
}

function syncCmdPreviews() {
  $('pve-cmd-preview').textContent = getPveCmd();
  $('win-cmd-preview').textContent = getWinCmd();
}

// Waits for Windows to ack the resync, then compares both counts.
async function waitForResync(seq) {
  const msg = $('action-msg');
  msg.textContent = 'Синхронизация…';
  await syncBound();
  let acked = false;
  for (let i = 0; i < 15 && !acked; i++) {
    await new Promise((resolve) => setTimeout(resolve, 2000));
    await pollState();
    acked = (latestState.client?.resync_ack || 0) >= seq;
  }
  syncingBusid = null;
  renderTable();
  const win = latestState.client?.attached_count;
  const pve = latestState.server?.match_count;
  if (!acked) msg.textContent = 'Внимание: Windows не подтвердил сверку';
  else if (win !== pve) msg.textContent = `Внимание: Windows ${win}, Proxmox ${pve}`;
  else msg.textContent = 'Синхронизировано';
}

async function resyncPorts() {
  const msg = $('action-msg');
  msg.textContent = 'Запрос сверки…';
  try {
    const r = await fetch('api.php?action=resync', { method: 'POST' });
    const d = await r.json();
    if (r.ok) await waitForResync(d.resync_seq);
    else msg.textContent = d.error || 'Ошибка сверки';
  } catch {
    msg.textContent = 'Сеть: сверка недоступна';
  }
}

async function unbindToken(tokenId, busid) {
  if (!confirm(`Отвязать токен ${tokenId} от busid ${busid}?`)) return;
  const msg = $('action-msg');
  msg.textContent = `Отвязка ${tokenId}…`;
  let d = null;
  let httpOk = false;
  try {
    const r = await fetch('api.php?action=unbind', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ busid }),
    });
    httpOk = r.ok;
    const ct = r.headers.get('Content-Type') || '';
    if (ct.includes('application/json')) {
      try { d = await r.json(); } catch {}
    }
  } catch {
    msg.textContent = 'Сеть: отвязка недоступна';
    return;
  }
  if (httpOk && d && d.unbind_ok === true) {
    if (d.resync_seq) {
      syncingBusid = busid;
      renderTable();
      await waitForResync(d.resync_seq);
    } else {
      await syncBound();
      msg.textContent = 'Отвязано, но сверка не запрошена: нажмите «Сверить порты»';
    }
    return;
  }
  if (d && d.error && /not bound/i.test(d.error)) {
    await resyncPorts();
    return;
  }
  msg.textContent = (d && d.error) || (httpOk ? 'Не удалось отвязать' : 'Ошибка сети');
}

function renderStatus(state) {
  const incoming = state || {};
  const s = incoming.server || {};
  const prev = (latestState && latestState.server) || {};
  if (s.status === 'unknown' && prev.status === 'ok' && (prev.match_count || 0) > 0) {
    return;
  }
  latestState = incoming;
  const c = latestState.client || {};
  const now = Math.floor(Date.now() / 1000);

  const pveOk = s.status === 'ok';
  const pveDot = $('pve-status').querySelector('.dot');
  pveDot.className = 'dot ' + (pveOk ? 'ok' : s.status === 'error' ? 'err' : '');
  $('pve-meta').textContent = pveOk
    ? `Подключён · ${fmtTime(s.last_ok_at)} · слотов: ${s.match_count}/16`
    : `Нет связи · последний ОК: ${fmtTime(s.last_ok_at)}${s.last_error ? ' · ' + s.last_error : ''}`;

  const age = c.last_seen_at ? now - c.last_seen_at : 9999;
  const winOnline = age <= 15;
  const winDot = $('win-status').querySelector('.dot');
  if (!winOnline) {
    winDot.className = 'dot err';
    $('win-meta').textContent = `Офлайн · последний пульс: ${fmtTime(c.last_seen_at)}`;
  } else if (c.last_error) {
    winDot.className = 'dot err';
    $('win-meta').textContent = `Ошибка клиента: ${c.last_error}`;
  } else if (latestState.resync_requested) {
    winDot.className = 'dot warn';
    $('win-meta').textContent = 'Синхронизация…';
  } else if ((c.last_ack_generation || 0) !== (latestState.generation || 0)) {
    winDot.className = 'dot warn';
    $('win-meta').textContent = `Синхронизация gen ${latestState.generation}…`;
  } else if (pveOk && c.attached_count !== s.match_count) {
    winDot.className = 'dot warn';
    $('win-meta').textContent = `Расхождение: Windows ${c.attached_count}, Proxmox ${s.match_count}`;
  } else {
    winDot.className = 'dot ok';
    $('win-meta').textContent = `Онлайн · пульс ${age}с назад · прицеплено: ${c.attached_count}`;
  }

  const ready = pveOk && winOnline;
  $('main-app').classList.toggle('locked', !ready);

  $('step-pve').className = 'step ' + (pveOk ? 'done' : 'active');
  $('step-win').className = 'step ' + (!pveOk ? '' : winOnline ? 'done' : 'active');
  $('step-done').className = 'step ' + (ready ? 'active' : '');

  const showWizard = forceWizardOpen || !ready;
  $('setup-wizard').classList.toggle('hidden', !showWizard);
  $('wizard-pve').classList.toggle('hidden', pveOk && !forceWizardOpen);
  $('wizard-win').classList.toggle('hidden', !pveOk);
}

function renderProfiles() {
  const bar = $('profiles-bar');
  bar.innerHTML = '';
  profiles.forEach((p) => {
    const count = tokens.filter((t) => t.profile === p).length;
    const btn = document.createElement('button');
    btn.className = 'btn' + (p === activeProfile ? ' active' : '');
    btn.innerHTML = `${p}<span class="badge${count > 16 ? ' over' : ''}">${count}/16</span>`;
    btn.onclick = () => { activeProfile = p; renderProfiles(); renderTable(); };
    bar.appendChild(btn);
  });
  const activeCount = tokens.filter((t) => t.profile === activeProfile).length;
  $('btn-apply').disabled = activeCount > 16;
  $('btn-apply').textContent = `Применить «${activeProfile}» (${activeCount}/16)`;
  const isDirty = dirty;
  const saveBtn = $('btn-save');
  saveBtn.textContent = isDirty ? 'Сохранить и применить' : 'Сохранить';
  saveBtn.className = 'btn' + (isDirty ? ' accent' : '');
}

function renderTable() {
  const tbody = $('tokens-body');
  tbody.innerHTML = '';
  const visible = tokens.filter((t) => t.profile === activeProfile);
  visible.forEach((t) => {
    const opts = profiles.map((p) => `<option value="${p}"${p === t.profile ? ' selected' : ''}>${p}</option>`).join('');
    const tr = document.createElement('tr');
    if (!t.online) tr.className = 'offline';
    const alreadyBound = typeof t.busid === 'string' && boundBusids.has(t.busid);
    const statusBadge = t.busid && t.busid === syncingBusid ? `<span class="badge warn">синхронизация…</span>` : alreadyBound ? `<span class="badge ok">bound</span>` : (t.online ? `<span class="badge warn">stale</span>` : `<span class="badge err">offline</span>`);
    const unbindHtml = alreadyBound ? `<br><button class="btn-xs" onclick="unbindToken('${t.id}', '${t.busid}')">отвязать</button>` : '';
    tr.innerHTML = `
      <td><input type="text" value="${t.label.replace(/"/g, '&quot;')}" data-id="${t.id}" class="inp-label" title="${t.label_source === 'manual' ? 'Вручную' : t.label_source ? 'Авто' : ''}"></td>
      <td>${t.serial} <span class="meta">(${t.vid_pid})</span></td>
      <td>${statusBadge} ${t.busid || '—'}${unbindHtml}</td>
      <td><select data-id="${t.id}" class="sel-profile">${opts}</select></td>
    `;
    tbody.appendChild(tr);
  });

  tbody.querySelectorAll('.inp-label').forEach((el) => {
    el.oninput = () => {
      const t = tokens.find((x) => x.id === el.dataset.id);
      if (t) { t.label = el.value; t.label_source = 'manual'; dirty = true; renderProfiles(); }
    };
  });
  tbody.querySelectorAll('.sel-profile').forEach((el) => {
    el.onchange = () => {
      const t = tokens.find((x) => x.id === el.dataset.id);
      if (t) { t.profile = el.value; dirty = true; }
      renderProfiles();
      renderTable();
    };
  });
}

async function loadSnapshot() {
  $('action-msg').textContent = 'Опрос Proxmox…';
  $('wizard-pve-msg').textContent = 'Проверяю SSH-подключение…';
  try {
    const r = await fetch('api.php?action=snapshot');
    const d = await r.json();
    profiles = d.profiles || profiles;
    tokens = d.tokens || [];
    boundBusids = new Set((d.bound_busids || []).map(String));
    renderStatus(d.state || {});
    renderProfiles();
    renderTable();
    const ok = d.state?.server?.status === 'ok';
    $('wizard-pve-msg').textContent = ok
      ? (d.persist_error ? `Proxmox подключён, но состояние не сохраняется: ${d.persist_error}` : 'Proxmox подключён!')
      : (d.state?.server?.last_error || 'Нет связи с Proxmox.');
  } catch (e) {
    $('wizard-pve-msg').textContent = 'Ошибка запроса snapshot.';
  } finally {
    $('action-msg').textContent = '';
  }
}

// Refreshes bound badges and slot counter without overwriting unsaved token edits.
async function syncBound() {
  try {
    const r = await fetch('api.php?action=snapshot');
    const d = await r.json();
    boundBusids = new Set((d.bound_busids || []).map(String));
    renderStatus(d.state || {});
    renderTable();
  } catch {}
}

async function pollState() {
  try {
    const r = await fetch('api.php?action=state');
    if (!r.ok) return;
    const d = await r.json();
    if (d && d.server && d.server.status) renderStatus(d);
  } catch {}
}

async function copyWithFeedback(btn, text) {
  let ok = false;
  if (navigator.clipboard && window.isSecureContext) {
    try {
      await navigator.clipboard.writeText(text);
      ok = true;
    } catch {}
  }
  if (!ok) {
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.setAttribute('readonly', '');
    ta.style.position = 'fixed';
    ta.style.left = '-9999px';
    document.body.appendChild(ta);
    ta.select();
    try {
      ok = document.execCommand('copy');
    } catch {
      ok = false;
    }
    document.body.removeChild(ta);
  }
  const old = btn.textContent;
  btn.textContent = ok ? 'Скопировано!' : 'Выделите команду ниже';
  setTimeout(() => { btn.textContent = old; }, 2000);
}

$('pve-pubkey').oninput = syncCmdPreviews;
$('btn-open-wizard').onclick = () => {
  forceWizardOpen = !forceWizardOpen;
  renderStatus(latestState);
};
$('btn-check-pve').onclick = loadSnapshot;
$('btn-check-win').onclick = pollState;
$('btn-refresh').onclick = loadSnapshot;
$('btn-resync').onclick = resyncPorts;

$('btn-save').onclick = async () => {
  if (dirty) {
    // Sequential: save then apply
    $('action-msg').textContent = 'Сохранение…';
    const r = await fetch('api.php?action=save', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ tokens }),
    });
    $('action-msg').textContent = r.ok ? 'Сохранено.' : 'Ошибка сохранения.';
    if (r.ok) {
      const prevBound = boundBusids.size;
      $('action-msg').textContent = `Применяю ${activeProfile}…`;
      const vis = (tokens || []).filter((t) => t.profile === activeProfile && t.online && typeof t.busid === 'string' && /^[0-9]+-[0-9]+(\.[0-9]+)*$/.test(t.busid));
      const r2 = await fetch('api.php?action=apply', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ profile: activeProfile, tokens: vis }),
      });
      const d2 = await r2.json();
      dirty = false;
      const saveBtn = $('btn-save');
      saveBtn.textContent = 'Сохранить';
      saveBtn.className = 'btn';
      if (r2.ok) {
        renderStatus(d2.state);
        const msg = applyDiffMsg(prevBound, d2.bound_count ?? 0);
        $('action-msg').textContent = `Готово: ${msg}, изменений сохранено`;
        renderProfiles();
      } else {
        $('action-msg').textContent = d2.error || 'Ошибка apply';
        renderProfiles();
      }
      await syncBound();
    } else {
      renderProfiles();
    }
  } else {
    $('action-msg').textContent = 'Сохранение…';
    const r = await fetch('api.php?action=save', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ tokens }),
    });
    $('action-msg').textContent = r.ok ? 'Сохранено.' : 'Ошибка сохранения.';
    if (!r.ok) renderProfiles();
  }
};

$('btn-apply').onclick = async () => {
  $('btn-apply').disabled = true;
  $('action-msg').textContent = `Применяю ${activeProfile}…`;
  const visibleTokens = (tokens || []).filter((t) => t.profile === activeProfile && t.online && typeof t.busid === 'string' && /^[0-9]+-[0-9]+(\.[0-9]+)*$/.test(t.busid));
  const prevBound = boundBusids.size;
  const r = await fetch('api.php?action=apply', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ profile: activeProfile, tokens: visibleTokens }),
  });
  const d = await r.json();
  if (r.ok) {
    renderStatus(d.state);
    const msg = applyDiffMsg(prevBound, d.bound_count ?? 0);
    $('action-msg').textContent = `Готово: ${msg}`;
  } else {
    $('action-msg').textContent = d.error || 'Ошибка apply';
  }
  await syncBound();
  renderProfiles();
};

$('btn-copy-install').onclick = () => copyWithFeedback($('btn-copy-install'), getWinCmd());
$('btn-copy-pve').onclick = () => copyWithFeedback($('btn-copy-pve'), getPveCmd());

syncCmdPreviews();
loadSnapshot();
setInterval(pollState, 3000);

document.getElementById('btn-update-pve')?.addEventListener('click', async () => {
    const btn = document.getElementById('btn-update-pve');
    btn.disabled = true;
    btn.textContent = 'Обновление...';

    try {
        const res = await fetch('api.php?action=update-pve');
        const data = await res.json();

        if (data.success) {
            btn.textContent = '✓ Обновлено';
            btn.style.color = '#4caf50';
        } else {
            btn.textContent = '✗ Ошибка';
            btn.style.color = '#f44336';
            console.error(data.output);
        }
    } catch (e) {
        btn.textContent = '✗ Ошибка';
        btn.style.color = '#f44336';
    }

    setTimeout(() => {
        btn.disabled = false;
        btn.textContent = 'Обновить Proxmox';
        btn.style.color = '';
    }, 3000);
});

fetch('api.php?action=version')
    .then(r => r.json())
    .then(data => {
        const el = document.getElementById('app-version');
        if (el) {
            let text = `v${data.current_version}`;
            let title = `Commit: ${data.current_commit}`;

            if (data.update_available) {
                text += ` → v${data.available_version}`;
                title += `\nДоступна версия: v${data.available_version}`;
                el.style.color = '#ff9800';
                el.style.cursor = 'pointer';
                el.onclick = () => window.open('https://github.com/smv7/usbip-panel/releases', '_blank');
            } else if (data.available_version !== 'unknown') {
                title += '\nВерсия актуальна';
                el.style.color = '#4caf50';
            }

            el.textContent = text;
            el.title = title;
        }
    })
    .catch(() => {});
