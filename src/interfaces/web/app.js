(() => {
  const $ = (id) => document.getElementById(id);
  const frameEl = $('frame');
  const stageEl = $('frame-stage');
  const tintEl = $('tint');
  const reticleEl = $('kbd-reticle');
  const coordEl = $('coord-readout');
  const controlsRoot = $('controls-root');
  const telEl = $('telemetry');
  const sdListEl = $('sd-list');
  const activityEl = $('activity-log');
  const errorToastEl = $('error-toast');
  const connPillEl = $('conn-status');
  const offlineBanner = $('offline-banner');
  const offlineText = $('offline-text');
  const authModal = $('auth-modal');
  const helpModal = $('help-modal');

  let panelW = 480;
  let panelH = 272;
  let lastGen = -1;
  let lastBootGen = -1;
  let paused = false;
  let frameBusy = false;
  let framePending = false;
  let connState = 'connecting';
  let activePane = 'display';
  let schemaKey = '';
  const controlInputs = new Map();

  let sse = null;
  let sseHealthy = false;
  let sseAttempt = 0;
  let sseRetryTimer = null;

  let audioOn = false;
  let audioBusy = false;
  let audioSeq = 0;
  let latestAudioSeq = 0;
  let audioCtx = null;
  let nextPlayTime = 0;
  let audioAbort = null;
  const activeAudioNodes = new Set();

  let serialSeq = 0;
  let serialBusy = false;
  let serialFilter = 'all';
  let prevRegs = {};
  let currentBps = new Map();
  let mmioBlocks = [];
  let selectedMmioBlock = '';

  let sdUploadXhr = null;
  let reticleX = 240;
  let reticleY = 136;

  function logActivity(msg) {
    activityEl.textContent = msg;
    errorToastEl.hidden = true;
  }

  function showError(msg) {
    errorToastEl.textContent = msg;
    errorToastEl.hidden = false;
  }

  async function extractError(resp, fallback) {
    try {
      const data = await resp.json();
      if (data && data.error) return data.error + ' (HTTP ' + resp.status + ')';
    } catch (_) {}
    return fallback + ' (HTTP ' + resp.status + ')';
  }

  function setConnState(next, detail) {
    connState = next;
    connPillEl.textContent = next;
    connPillEl.className = 'conn-pill ' + next;
    const offline = next === 'offline' || next === 'reconnecting';
    offlineBanner.hidden = !offline;
    if (detail) offlineText.textContent = detail;
    const disableMut = next === 'offline' || next === 'unauthorized';
    for (const id of ['btn-pause', 'btn-step', 'btn-reboot', 'btn-elf', 'btn-sd', 'btn-serial-send']) {
      const el = $(id);
      if (el) el.disabled = disableMut;
    }
    const dot = $('state-dot');
    const stText = $('state-text');
    if (next === 'offline' || next === 'reconnecting') {
      dot.className = 'sig-dot offline';
      stText.textContent = next;
    } else if (next === 'unauthorized') {
      dot.className = 'sig-dot offline';
      stText.textContent = 'unauthorized';
      openAuthModal();
    } else if (next === 'connected') {
      dot.className = paused ? 'sig-dot paused' : 'sig-dot running';
      stText.textContent = paused ? 'paused' : 'running';
    }
  }

  function openAuthModal() {
    authModal.hidden = false;
    $('reauth-token').focus();
  }

  function closeAuthModal() {
    authModal.hidden = true;
    $('reauth-error').hidden = true;
  }

  async function apiFetch(path, opts) {
    let resp;
    try {
      resp = await fetch(path, opts);
    } catch (e) {
      setConnState('offline', 'Network unreachable: ' + String(e));
      throw e;
    }
    if (resp.status === 401) {
      setConnState('unauthorized');
      throw new Error('Unauthorized (HTTP 401)');
    }
    return resp;
  }

  async function apiJson(path, opts) {
    const r = await apiFetch(path, opts);
    if (!r.ok) {
      throw new Error(await extractError(r, path + ' failed'));
    }
    return r.json();
  }

  function formatBytes(n) {
    if (!Number.isFinite(n) || n <= 0) return '0 B';
    const units = ['B', 'KiB', 'MiB', 'GiB'];
    let idx = 0;
    let v = n;
    while (v >= 1024 && idx < units.length - 1) {
      v /= 1024;
      idx++;
    }
    return (idx === 0 ? String(Math.round(v)) : v.toFixed(1)) + ' ' + units[idx];
  }

  function hex32(v) {
    return '0x' + ((v >>> 0).toString(16).padStart(8, '0'));
  }

  function applyTint(cool, warm, enabled) {
    const c = Math.max(0, Number(cool) || 0);
    const w = Math.max(0, Number(warm) || 0);
    const sum = c + w;
    if (!enabled || sum <= 0) {
      tintEl.style.opacity = '0';
      return;
    }
    const level = Math.min(1, sum / 2000);
    const wr = w / sum;
    const cr = c / sum;
    const r = Math.round(205 * cr + 255 * wr);
    const g = Math.round(232 * cr + 210 * wr);
    const b = Math.round(255 * cr + 138 * wr);
    tintEl.style.background = 'rgb(' + r + ',' + g + ',' + b + ')';
    tintEl.style.opacity = String(level * 0.28);
  }

  function renderLedBezel(leds) {
    const bezel = $('led-bezel');
    const gpioLeds = $('gpio-leds');
    if (!Array.isArray(leds) || !leds.length) {
      bezel.textContent = '';
      if (gpioLeds) gpioLeds.textContent = '';
      return;
    }
    bezel.textContent = '';
    if (gpioLeds) gpioLeds.textContent = '';
    for (const led of leds) {
      const pill = document.createElement('span');
      pill.className = 'led-pill mono' + (led.on ? ' on' : '');
      const dot = document.createElement('span');
      dot.className = 'led-dot';
      dot.style.background = led.on ? (led.color || '#dce0ec') : '';
      const txt = document.createElement('span');
      txt.textContent = (led.id || 'led').toUpperCase() + ' ' + (led.on ? 'ON' : 'OFF');
      pill.append(dot, txt);
      bezel.appendChild(pill);
      if (gpioLeds) {
        const clone = pill.cloneNode(true);
        const edgeSpan = document.createElement('span');
        edgeSpan.className = 'muted';
        edgeSpan.textContent = ' (' + (led.edges || 0) + ' edges)';
        clone.appendChild(edgeSpan);
        gpioLeds.appendChild(clone);
      }
    }
  }

  function syncControlValues(list) {
    if (!Array.isArray(list)) return;
    for (const c of list) {
      const entry = controlInputs.get(c.cmd);
      if (!entry) continue;
      const val = c.current_arg !== undefined ? String(c.current_arg) : String(c.default_arg ?? '');
      if (document.activeElement === entry.el) continue;
      if (c.kind === 'toggle') {
        entry.el.checked = val === '1' || val === 'true';
      } else if (c.kind === 'slider') {
        entry.el.value = val || String(c.min);
        if (entry.valEl) entry.valEl.textContent = entry.el.value + (c.unit || '');
      } else if (c.kind === 'select') {
        entry.el.value = val;
      }
    }
  }

  function renderControls(list) {
    const structKey = JSON.stringify((list || []).map((c) => ({
      cmd: c.cmd, label: c.label, kind: c.kind, group: c.group,
      min: c.min, max: c.max, step: c.step, unit: c.unit, options: c.options,
    })));
    if (structKey === schemaKey) {
      syncControlValues(list);
      return;
    }
    schemaKey = structKey;
    controlInputs.clear();
    controlsRoot.textContent = '';
    if (!list || !list.length) {
      controlsRoot.textContent = 'No controls advertised.';
      return;
    }
    const groups = new Map();
    for (const c of list) {
      const g = c.group || 'General';
      if (!groups.has(g)) groups.set(g, []);
      groups.get(g).push(c);
    }
    let idx = 0;
    for (const [gname, items] of groups) {
      const sec = document.createElement('div');
      sec.className = 'ctl-group';
      const h = document.createElement('h3');
      h.textContent = gname;
      sec.appendChild(h);
      let btnRun = null;
      for (const c of items) {
        idx++;
        const ctlId = 'ctl-' + idx + '-' + c.cmd.replace(/[^a-zA-Z0-9_-]/g, '_');
        if (c.kind === 'button') {
          if (!btnRun) {
            btnRun = document.createElement('div');
            btnRun.className = 'ctl-btns';
            sec.appendChild(btnRun);
          }
          const b = document.createElement('button');
          b.type = 'button';
          b.id = ctlId;
          b.className = 'btn-tonal';
          b.textContent = c.label;
          b.addEventListener('click', () => postControl(c.cmd, c.default_arg || 'tap', b));
          btnRun.appendChild(b);
          continue;
        }
        btnRun = null;
        const row = document.createElement('div');
        row.className = 'ctl-row';
        const lbl = document.createElement('label');
        lbl.className = 'field-label';
        lbl.htmlFor = ctlId;
        lbl.textContent = c.label;
        row.appendChild(lbl);
        const curVal = c.current_arg !== undefined ? String(c.current_arg) : String(c.default_arg ?? '');
        if (c.kind === 'toggle') {
          const cb = document.createElement('input');
          cb.id = ctlId;
          cb.type = 'checkbox';
          cb.checked = curVal === '1' || curVal === 'true';
          cb.addEventListener('change', () => postControl(c.cmd, cb.checked ? '1' : '0', cb));
          controlInputs.set(c.cmd, { el: cb });
          row.appendChild(cb);
        } else if (c.kind === 'slider') {
          const sl = document.createElement('input');
          sl.id = ctlId;
          sl.type = 'range';
          sl.min = c.min;
          sl.max = c.max;
          sl.step = c.step || 1;
          sl.value = curVal || String(c.min);
          const valSpan = document.createElement('span');
          valSpan.className = 'mono muted';
          valSpan.textContent = sl.value + (c.unit || '');
          sl.addEventListener('input', () => { valSpan.textContent = sl.value + (c.unit || ''); });
          sl.addEventListener('change', () => postControl(c.cmd, sl.value, sl));
          controlInputs.set(c.cmd, { el: sl, valEl: valSpan });
          row.append(sl, valSpan);
        } else if (c.kind === 'select') {
          const sel = document.createElement('select');
          sel.id = ctlId;
          for (const opt of (c.options || [])) {
            const o = document.createElement('option');
            o.value = opt;
            o.textContent = opt;
            if (opt === curVal) o.selected = true;
            sel.appendChild(o);
          }
          sel.addEventListener('change', () => postControl(c.cmd, sel.value, sel));
          controlInputs.set(c.cmd, { el: sel });
          row.appendChild(sel);
        }
        sec.appendChild(row);
      }
      controlsRoot.appendChild(sec);
    }
  }

  async function postControl(cmd, arg, el) {
    if (el) el.disabled = true;
    try {
      const res = await apiJson('/api/control', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ cmd, arg: String(arg ?? '') }),
      });
      logActivity(cmd + ' -> ' + (res.result ?? 'ok'));
      refreshStatus();
    } catch (e) {
      showError(String(e));
    } finally {
      if (el) el.disabled = false;
    }
  }

  async function pullFrame(force) {
    if (frameBusy) {
      framePending = true;
      return;
    }
    frameBusy = true;
    framePending = false;
    try {
      const url = force || lastGen < 0 ? '/api/frame' : ('/api/frame?after=' + lastGen);
      const r = await apiFetch(url);
      if (r.status === 200) {
        const w = Number(r.headers.get('X-Frame-Width')) || panelW;
        const h = Number(r.headers.get('X-Frame-Height')) || panelH;
        const g = Number(r.headers.get('X-Frame-Gen'));
        panelW = w;
        panelH = h;
        if (!Number.isNaN(g)) lastGen = g;
        const flEn = r.headers.get('X-Frontlight-Enabled');
        applyTint(
          Number(r.headers.get('X-Frontlight-Cool')),
          Number(r.headers.get('X-Frontlight-Warm')),
          flEn === null ? true : flEn === '1',
        );
        const blob = await r.blob();
        const prev = frameEl.dataset.blobUrl;
        const nextUrl = URL.createObjectURL(blob);
        frameEl.src = nextUrl;
        frameEl.dataset.blobUrl = nextUrl;
        if (prev) URL.revokeObjectURL(prev);
        applyZoom();
      } else if (r.status !== 304) {
        showError(await extractError(r, 'Frame fetch failed'));
      }
    } catch (_) {
      // Connection state already transitioned in apiFetch.
    } finally {
      frameBusy = false;
      if (framePending) {
        framePending = false;
        pullFrame(false);
      }
    }
  }

  function applyZoom() {
    const mode = $('zoom-select').value;
    stageEl.classList.remove('zoom-1', 'zoom-2');
    frameEl.style.width = '';
    frameEl.style.height = '';
    if (mode === '1') {
      stageEl.classList.add('zoom-1');
      frameEl.style.width = panelW + 'px';
      frameEl.style.height = panelH + 'px';
    } else if (mode === '2') {
      stageEl.classList.add('zoom-2');
      frameEl.style.width = (panelW * 2) + 'px';
      frameEl.style.height = (panelH * 2) + 'px';
    }
  }

  async function refreshSdList() {
    try {
      const d = await apiJson('/api/sd/list');
      sdListEl.textContent = '';
      if (!d.files || !d.files.length) {
        sdListEl.textContent = 'SD empty';
        return;
      }
      for (const f of d.files) {
        const row = document.createElement('div');
        row.className = 'list-row' + (f.is_dir ? ' clickable' : '');
        const left = document.createElement('span');
        left.textContent = (f.is_dir ? '[DIR] ' : '') + f.path;
        const right = document.createElement('span');
        right.className = 'muted';
        right.textContent = f.is_dir ? 'prefill' : formatBytes(f.size);
        row.append(left, right);
        if (f.is_dir) {
          row.tabIndex = 0;
          row.title = 'Click to prefill upload directory';
          const prefill = () => {
            const p = f.path.endsWith('/') ? f.path : (f.path + '/');
            $('sd-path').value = p;
            $('sd-path').focus();
          };
          row.addEventListener('click', prefill);
          row.addEventListener('keydown', (ev) => {
            if (ev.key === 'Enter' || ev.key === ' ') {
              ev.preventDefault();
              prefill();
            }
          });
        }
        sdListEl.appendChild(row);
      }
    } catch (e) {
      showError(String(e));
    }
  }

  function renderElfBadges(elfs) {
    const root = $('elf-badges');
    root.textContent = '';
    if (!elfs) return;
    for (const slot of ['cpu0', 'cpu1']) {
      const info = elfs[slot];
      if (!info) continue;
      const row = document.createElement('div');
      row.className = 'elf-badge-row';
      const label = document.createElement('span');
      label.textContent = slot.toUpperCase() + ': ' + (info.loaded ? (info.name || 'loaded') : 'empty');
      const meta = document.createElement('span');
      meta.className = 'muted';
      meta.textContent = info.fallback ? 'idle-stub' : (info.loaded ? formatBytes(info.size) : '--');
      row.append(label, meta);
      root.appendChild(row);
    }
  }

  function updatePauseUi(isPaused) {
    paused = !!isPaused;
    const btn = $('btn-pause');
    btn.textContent = paused ? 'Resume' : 'Pause';
    btn.setAttribute('aria-pressed', paused ? 'true' : 'false');
    if (connState === 'connected') {
      $('state-dot').className = paused ? 'sig-dot paused' : 'sig-dot running';
      $('state-text').textContent = paused ? 'paused' : 'running';
    }
    if (paused) stopQueuedAudio();
  }

  function updateFaultUi(count, critical) {
    const fb = $('fault-badge');
    fb.hidden = !count;
    fb.textContent = (critical ? '! CRIT ' : '! ') + count + ' fault(s)';
  }

  async function refreshStatus() {
    try {
      const s = await apiJson('/api/status');
      setConnState('connected');
      $('board-title').textContent = s.label || s.board || 'Session';
      panelW = s.panel?.width || panelW;
      panelH = s.panel?.height || panelH;
      $('panel-badge').textContent = panelW + '×' + panelH + ' ' + (s.panel?.format || '');
      updatePauseUi(s.paused);
      updateFaultUi(s.faults ? s.faults.length : 0, !!s.has_critical_fault);
      latestAudioSeq = Number(s.audio_seq) || latestAudioSeq;
      $('sim-time').textContent = 't=' + ((Number(s.sim_time_ns) || 0) / 1e9).toFixed(3) + 's';
      $('boot-gen').textContent = 'boot #' + (s.boot_generation || 0);
      if (s.frontlight) {
        applyTint(s.frontlight.cool_permille, s.frontlight.warm_permille, !!s.frontlight.enabled);
      }
      renderElfBadges(s.elfs);
      renderLedBezel(s.leds);
      if (s.sd) {
        const badge = $('sd-mode-badge');
        badge.textContent = s.sd.disk_backed ? 'Disk-backed' : 'RAM-only (ephemeral)';
        badge.className = 'mode-tag' + (s.sd.disk_backed ? '' : ' ephemeral');
        $('sd-capacity').textContent =
          formatBytes(s.sd.total_bytes || 0) + ' / ' + formatBytes(s.sd.capacity_bytes || 0) +
          ' · ' + (s.sd.file_count || 0) + ' files · max ' + formatBytes(s.sd.max_upload_bytes || 0);
      }
      renderControls(s.controls);
      telEl.textContent = '';
      for (const t of (s.telemetry || [])) {
        const k = document.createElement('div');
        k.textContent = t.subsystem + '.' + t.key;
        const v = document.createElement('div');
        v.textContent = String(t.value) + (t.unit ? ' ' + t.unit : '');
        telEl.append(k, v);
      }
      for (const f of (s.faults || [])) {
        const k = document.createElement('div');
        k.className = 'kv-fault';
        k.textContent = 'FAULT ' + f.code + ' (' + f.severity + ')';
        const v = document.createElement('div');
        v.textContent = f.message;
        telEl.append(k, v);
      }
      if (lastBootGen >= 0 && s.boot_generation !== lastBootGen) {
        lastGen = -1;
        pullFrame(true);
        refreshSdList();
      }
      lastBootGen = s.boot_generation || 0;
    } catch (e) {
      showError(String(e));
    }
  }

  /* Touch Input: rAF-throttled + single in-flight queue + pointercancel + keyboard reticle */
  function mapPoint(ev) {
    const rect = frameEl.getBoundingClientRect();
    if (!rect.width || !rect.height) return null;
    const x = Math.max(0, Math.min(panelW - 1, Math.floor((ev.clientX - rect.left) * panelW / rect.width)));
    const y = Math.max(0, Math.min(panelH - 1, Math.floor((ev.clientY - rect.top) * panelH / rect.height)));
    return { x, y };
  }

  let pointerDown = false;
  let touchInFlight = false;
  let pendingMove = null;
  let moveRaf = 0;

  async function sendTouch(payload) {
    try {
      await apiFetch('/api/touch', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload),
      });
    } catch (_) {}
  }

  function flushPendingMove() {
    moveRaf = 0;
    if (touchInFlight || !pendingMove) return;
    const pt = pendingMove;
    pendingMove = null;
    touchInFlight = true;
    sendTouch({ action: 'move', x: pt.x, y: pt.y }).finally(() => {
      touchInFlight = false;
      if (pendingMove && !moveRaf) {
        moveRaf = requestAnimationFrame(flushPendingMove);
      }
    });
  }

  function releasePointer(ev) {
    if (!pointerDown) return;
    pointerDown = false;
    pendingMove = null;
    const pt = ev ? mapPoint(ev) : { x: reticleX, y: reticleY };
    if (pt) sendTouch({ action: 'up', x: pt.x, y: pt.y });
  }

  frameEl.addEventListener('pointerdown', (ev) => {
    const pt = mapPoint(ev);
    if (!pt) return;
    pointerDown = true;
    coordEl.textContent = 'x:' + pt.x + ' y:' + pt.y;
    try { frameEl.setPointerCapture(ev.pointerId); } catch (_) {}
    sendTouch({ action: 'down', x: pt.x, y: pt.y });
  });

  frameEl.addEventListener('pointermove', (ev) => {
    const pt = mapPoint(ev);
    if (!pt) return;
    coordEl.textContent = 'x:' + pt.x + ' y:' + pt.y;
    if (!pointerDown) return;
    pendingMove = pt;
    if (!moveRaf) moveRaf = requestAnimationFrame(flushPendingMove);
  });

  frameEl.addEventListener('pointerup', (ev) => releasePointer(ev));
  frameEl.addEventListener('pointercancel', (ev) => releasePointer(ev));
  frameEl.addEventListener('lostpointercapture', () => releasePointer(null));

  function updateReticlePos() {
    reticleX = Math.max(0, Math.min(panelW - 1, reticleX));
    reticleY = Math.max(0, Math.min(panelH - 1, reticleY));
    const rect = frameEl.getBoundingClientRect();
    const wrapRect = stageEl.getBoundingClientRect();
    if (!rect.width || !rect.height) return;
    const px = (rect.left - wrapRect.left) + (reticleX + 0.5) * rect.width / panelW;
    const py = (rect.top - wrapRect.top) + (reticleY + 0.5) * rect.height / panelH;
    reticleEl.style.left = px + 'px';
    reticleEl.style.top = py + 'px';
    coordEl.textContent = 'x:' + reticleX + ' y:' + reticleY;
  }

  stageEl.addEventListener('focus', () => {
    reticleEl.hidden = false;
    updateReticlePos();
  });
  stageEl.addEventListener('blur', () => { reticleEl.hidden = true; });
  stageEl.addEventListener('keydown', (ev) => {
    const step = ev.shiftKey ? 24 : 6;
    if (ev.key === 'ArrowLeft') { reticleX -= step; }
    else if (ev.key === 'ArrowRight') { reticleX += step; }
    else if (ev.key === 'ArrowUp') { reticleY -= step; }
    else if (ev.key === 'ArrowDown') { reticleY += step; }
    else if (ev.key === 'Enter' || ev.key === ' ') {
      ev.preventDefault();
      sendTouch({ action: 'tap', x: reticleX, y: reticleY, ms: 60 });
      logActivity('Keyboard tap at (' + reticleX + ', ' + reticleY + ')');
      return;
    } else {
      return;
    }
    ev.preventDefault();
    updateReticlePos();
  });

  /* Audio: single-flight lock, AbortController, fast-forward seq, suspend/resume, drift clamp */
  function stopQueuedAudio() {
    if (audioAbort) {
      audioAbort.abort();
      audioAbort = null;
    }
    for (const node of activeAudioNodes) {
      try { node.stop(); } catch (_) {}
      try { node.disconnect(); } catch (_) {}
    }
    activeAudioNodes.clear();
    nextPlayTime = 0;
  }

  async function toggleAudio() {
    audioOn = !audioOn;
    const btn = $('btn-audio');
    btn.textContent = audioOn ? 'Audio: On' : 'Audio: Off';
    btn.setAttribute('aria-pressed', audioOn ? 'true' : 'false');
    if (audioOn) {
      if (!audioCtx) audioCtx = new (window.AudioContext || window.webkitAudioContext)();
      audioSeq = latestAudioSeq;
      nextPlayTime = 0;
      try { await audioCtx.resume(); } catch (_) {}
      logActivity('Audio stream enabled');
    } else {
      stopQueuedAudio();
      if (audioCtx) {
        try { await audioCtx.suspend(); } catch (_) {}
      }
      logActivity('Audio muted');
    }
  }

  async function pollAudio() {
    if (!audioOn || !audioCtx || audioBusy || paused) return;
    audioBusy = true;
    const ac = new AbortController();
    audioAbort = ac;
    try {
      const r = await apiFetch('/api/audio?since=' + audioSeq, { signal: ac.signal });
      if (!r.ok || !audioOn) return;
      const nextSeq = Number(r.headers.get('X-Audio-Seq'));
      if (!Number.isNaN(nextSeq)) {
        audioSeq = nextSeq;
        latestAudioSeq = Math.max(latestAudioSeq, nextSeq);
      }
      const rate = Number(r.headers.get('X-Audio-Rate')) || 48000;
      const buf = await r.arrayBuffer();
      if (!audioOn) return;
      const samples = new Int16Array(buf);
      const frames = Math.floor(samples.length / 2);
      if (!frames) return;
      const ab = audioCtx.createBuffer(2, frames, rate);
      const ch0 = ab.getChannelData(0);
      const ch1 = ab.getChannelData(1);
      for (let i = 0; i < frames; i++) {
        ch0[i] = samples[i * 2] / 32768;
        ch1[i] = samples[i * 2 + 1] / 32768;
      }
      const src = audioCtx.createBufferSource();
      src.buffer = ab;
      src.connect(audioCtx.destination);
      const now = audioCtx.currentTime;
      if (nextPlayTime < now + 0.01 || nextPlayTime > now + 0.45) {
        nextPlayTime = now + 0.02;
      }
      activeAudioNodes.add(src);
      src.onended = () => activeAudioNodes.delete(src);
      src.start(nextPlayTime);
      nextPlayTime += ab.duration;
    } catch (_) {
    } finally {
      if (audioAbort === ac) audioAbort = null;
      audioBusy = false;
    }
  }

  /* ELF Flash (direct File streaming, reboot toggle, drag-and-drop, busy guard) */
  async function flashElf(file) {
    if (!file) return showError('Select an ELF file first');
    const btn = $('btn-elf');
    btn.disabled = true;
    try {
      const slot = $('elf-slot').value;
      const reboot = $('elf-reboot').checked ? '1' : '0';
      const url = '/api/elf?slot=' + encodeURIComponent(slot) +
        '&name=' + encodeURIComponent(file.name) + '&reboot=' + reboot;
      const r = await apiFetch(url, {
        method: 'POST',
        headers: { 'Content-Type': 'application/octet-stream' },
        body: file,
      });
      if (!r.ok) {
        showError(await extractError(r, 'ELF upload failed'));
        return;
      }
      lastGen = -1;
      stopQueuedAudio();
      logActivity((reboot === '1' ? 'Flashed ' : 'Staged ') + file.name + ' (' + slot + ')');
      await refreshStatus();
      pullFrame(true);
      if (activePane === 'debug') refreshDebugger();
    } catch (e) {
      showError(String(e));
    } finally {
      btn.disabled = false;
    }
  }

  /* Streaming SD Upload via XMLHttpRequest (no full-file heap buffering) */
  function startSdUpload(file) {
    if (!file) return showError('Select a file to upload to microSD');
    if (sdUploadXhr) return;
    let targetPath = $('sd-path').value.trim();
    if (!targetPath) targetPath = file.name;
    else if (targetPath.endsWith('/')) targetPath += file.name;

    const btn = $('btn-sd');
    const cancelBtn = $('btn-sd-cancel');
    const progWrap = $('sd-progress-wrap');
    const progEl = $('sd-progress');
    const progText = $('sd-progress-text');

    btn.disabled = true;
    cancelBtn.hidden = false;
    progWrap.hidden = false;
    progEl.value = 0;
    progText.textContent = '0%';

    const xhr = new XMLHttpRequest();
    sdUploadXhr = xhr;
    const t0 = performance.now();
    xhr.open('POST', '/api/sd/upload?path=' + encodeURIComponent(targetPath));
    xhr.setRequestHeader('Content-Type', 'application/octet-stream');

    xhr.upload.onprogress = (ev) => {
      if (!ev.lengthComputable || ev.total <= 0) return;
      const pct = Math.min(100, Math.round((ev.loaded * 100) / ev.total));
      const dt = Math.max(0.05, (performance.now() - t0) / 1000);
      progEl.value = pct;
      progText.textContent = pct + '% (' + formatBytes(ev.loaded / dt) + '/s)';
    };

    const finish = () => {
      sdUploadXhr = null;
      btn.disabled = false;
      cancelBtn.hidden = true;
      progWrap.hidden = true;
    };

    xhr.onload = () => {
      const status = xhr.status;
      const text = xhr.responseText;
      finish();
      if (status === 401) {
        setConnState('unauthorized');
        return;
      }
      if (status >= 200 && status < 300) {
        logActivity('Uploaded ' + targetPath + ' (' + formatBytes(file.size) + ')');
        refreshStatus();
        refreshSdList();
      } else {
        let msg = 'SD upload failed (HTTP ' + status + ')';
        try {
          const parsed = JSON.parse(text);
          if (parsed && parsed.error) msg = parsed.error + ' (HTTP ' + status + ')';
        } catch (_) {}
        showError(msg);
      }
    };
    xhr.onerror = () => { finish(); showError('SD upload network error'); };
    xhr.onabort = () => { finish(); logActivity('SD upload canceled'); };
    xhr.send(file);
  }

  /* Debugger, Serial, Memory, MMIO, GPIO */
  async function refreshDebugger() {
    const core = $('dbg-core').value;
    try {
      const [st, dis] = await Promise.all([
        apiJson('/api/debug/state?core=' + encodeURIComponent(core)),
        apiJson('/api/debug/disasm?core=' + encodeURIComponent(core) + '&count=28'),
      ]);
      $('dbg-pc').textContent = 'PC: ' + hex32(st.pc) + ' · SP: ' + hex32(st.sp);
      currentBps = new Map((st.breakpoints || []).map((b) => [b.address >>> 0, b.id]));

      const regsEl = $('dbg-regs');
      regsEl.textContent = '';
      for (const [k, v] of Object.entries(st.regs || {})) {
        const cell = document.createElement('div');
        const changed = prevRegs[k] !== undefined && prevRegs[k] !== v;
        cell.className = 'reg-cell' + (changed ? ' changed' : '');
        const kn = document.createElement('span');
        kn.className = 'muted';
        kn.textContent = k;
        const vn = document.createElement('span');
        vn.textContent = hex32(v);
        cell.append(kn, vn);
        regsEl.appendChild(cell);
      }
      prevRegs = Object.assign({}, st.regs || {});

      const disEl = $('dbg-disasm');
      disEl.textContent = '';
      const pcAligned = (dis.pc >>> 0) & ~1;
      for (const row of (dis.rows || [])) {
        const line = document.createElement('div');
        const isPc = ((row.addr >>> 0) & ~1) === pcAligned;
        const bpId = currentBps.get(row.addr >>> 0);
        line.className = 'disasm-row' + (isPc ? ' current-pc' : '');
        const bpCell = document.createElement('span');
        bpCell.className = 'bp-mark';
        bpCell.textContent = bpId !== undefined ? '●' : '';
        const addrCell = document.createElement('span');
        addrCell.className = 'muted';
        addrCell.textContent = hex32(row.addr);
        const bytesCell = document.createElement('span');
        bytesCell.className = 'muted';
        bytesCell.textContent = row.bytes;
        const txtCell = document.createElement('span');
        txtCell.textContent = row.text;
        line.append(bpCell, addrCell, bytesCell, txtCell);
        line.addEventListener('click', () => toggleBreakpoint(row.addr >>> 0));
        disEl.appendChild(line);
      }

      const bpsEl = $('dbg-bps');
      bpsEl.textContent = '';
      if (!st.breakpoints || !st.breakpoints.length) {
        bpsEl.textContent = 'No breakpoints set.';
      } else {
        for (const bp of st.breakpoints) {
          const r = document.createElement('div');
          r.className = 'list-row';
          const lbl = document.createElement('span');
          lbl.textContent = '#' + bp.id + ' ' + hex32(bp.address) + ' (hits: ' + bp.hits + ')';
          const rm = document.createElement('button');
          rm.type = 'button';
          rm.className = 'btn-ghost';
          rm.textContent = 'Remove';
          rm.addEventListener('click', () => removeBreakpoint(bp.id));
          r.append(lbl, rm);
          bpsEl.appendChild(r);
        }
      }

      const stackEl = $('dbg-stack');
      stackEl.textContent = '';
      for (const sw of (st.stack || [])) {
        const r = document.createElement('div');
        r.className = 'list-row';
        r.textContent = hex32(sw.addr) + '  ' + hex32(sw.val);
        stackEl.appendChild(r);
      }

      const histEl = $('dbg-history');
      histEl.textContent = '';
      const frames = st.history?.frames || [];
      if (!frames.length) {
        histEl.textContent = 'No history frames captured yet (step or click Snapshot).';
      } else {
        for (const hf of frames) {
          const r = document.createElement('div');
          r.className = 'list-row clickable';
          r.textContent = (hf.back === st.history.cursor ? '▸ ' : '  ') +
            '-' + hf.back + '  PC=' + hex32(hf.pc) + '  t=' + (hf.at_ns / 1e6).toFixed(2) + 'ms';
          r.addEventListener('click', () => rewindAction('goto', hf.back));
          histEl.appendChild(r);
        }
      }
    } catch (e) {
      showError(String(e));
    }
  }

  async function stepCore(count) {
    const core = $('dbg-core').value;
    try {
      const res = await apiJson('/api/debug/step', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ core, count }),
      });
      updatePauseUi(true);
      logActivity('Stepped ' + res.steps + ' (' + core + ') -> ' + hex32(res.pc));
      refreshDebugger();
      refreshStatus();
    } catch (e) {
      showError(String(e));
    }
  }

  async function toggleBreakpoint(addr) {
    const existing = currentBps.get(addr >>> 0);
    if (existing !== undefined) return removeBreakpoint(existing);
    const core = $('dbg-core').value;
    try {
      await apiJson('/api/debug/breakpoint', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action: 'add', core, address: addr >>> 0 }),
      });
      logActivity('Breakpoint set at ' + hex32(addr));
      refreshDebugger();
    } catch (e) {
      showError(String(e));
    }
  }

  async function removeBreakpoint(id) {
    const core = $('dbg-core').value;
    try {
      await apiJson('/api/debug/breakpoint', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action: 'remove', core, id }),
      });
      logActivity('Removed breakpoint #' + id);
      refreshDebugger();
    } catch (e) {
      showError(String(e));
    }
  }

  async function rewindAction(action, back) {
    try {
      const res = await apiJson('/api/debug/rewind', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ action, back: back || 0 }),
      });
      lastGen = -1;
      logActivity('History ' + action + ' -> PC ' + hex32(res.pc));
      refreshDebugger();
      refreshStatus();
      pullFrame(true);
    } catch (e) {
      showError(String(e));
    }
  }

  const ansiColors = {
    30: '#6c7280', 31: '#d9776c', 32: '#6eb88d', 33: '#c9a66b',
    34: '#7fa4d9', 35: '#b58cc9', 36: '#6db5bd', 37: '#dce0ec',
    90: '#80848d', 91: '#e68f85', 92: '#89cfa5', 93: '#dbbe86',
    94: '#9bbbe8', 95: '#cba8db', 96: '#89ced6', 97: '#f2f5fc',
  };

  function appendAnsiText(container, text) {
    const re = /\x1b\[([0-9;]*)m/g;
    let last = 0;
    let color = '';
    let bold = false;
    let m;
    while ((m = re.exec(text)) !== null) {
      if (m.index > last) {
        const sp = document.createElement('span');
        sp.textContent = text.slice(last, m.index);
        if (color) sp.style.color = color;
        if (bold) sp.style.fontWeight = '600';
        container.appendChild(sp);
      }
      const codes = (m[1] || '0').split(';').map((x) => Number(x) || 0);
      for (const c of codes) {
        if (c === 0) { color = ''; bold = false; }
        else if (c === 1) bold = true;
        else if (ansiColors[c]) color = ansiColors[c];
      }
      last = re.lastIndex;
    }
    if (last < text.length) {
      const sp = document.createElement('span');
      sp.textContent = text.slice(last);
      if (color) sp.style.color = color;
      if (bold) sp.style.fontWeight = '600';
      container.appendChild(sp);
    }
  }

  async function pollSerial() {
    if (serialBusy) return;
    serialBusy = true;
    try {
      const d = await apiJson('/api/serial?since=' + serialSeq + '&channel=' + encodeURIComponent(serialFilter));
      if (typeof d.seq === 'number') serialSeq = d.seq;
      const out = $('serial-out');
      if (d.chunks && d.chunks.length) {
        for (const ch of d.chunks) {
          const line = document.createElement('span');
          const tag = document.createElement('span');
          tag.className = 'term-tag';
          tag.textContent = '[' + ch.ch + (ch.ch === 'uart' ? ch.sci : '') + ']';
          line.appendChild(tag);
          appendAnsiText(line, ch.text || '');
          out.appendChild(line);
        }
        while (out.childNodes.length > 600) out.removeChild(out.firstChild);
        if ($('serial-autoscroll').checked) out.scrollTop = out.scrollHeight;
      }
    } catch (_) {
    } finally {
      serialBusy = false;
    }
  }

  async function readMemory() {
    const core = $('mem-core').value;
    const addr = $('mem-addr').value.trim() || '0x22000000';
    const len = $('mem-len').value;
    try {
      const d = await apiJson(
        '/api/debug/memory?core=' + encodeURIComponent(core) +
        '&addr=' + encodeURIComponent(addr) + '&len=' + encodeURIComponent(len),
      );
      const hex = d.hex || '';
      const bytes = [];
      for (let i = 0; i + 1 < hex.length; i += 2) {
        bytes.push(parseInt(hex.slice(i, i + 2), 16));
      }
      const lines = [];
      for (let off = 0; off < bytes.length; off += 16) {
        const slice = bytes.slice(off, off + 16);
        const hcol = slice.map((b) => b.toString(16).padStart(2, '0')).join(' ').padEnd(47, ' ');
        const acol = slice.map((b) => (b >= 32 && b < 127 ? String.fromCharCode(b) : '.')).join('');
        lines.push(hex32((d.addr >>> 0) + off) + '  ' + hcol + '  |' + acol + '|');
      }
      $('mem-dump').textContent = lines.join('\n') || '(unreadable / 0 bytes)';
    } catch (e) {
      showError(String(e));
    }
  }

  async function refreshMmio() {
    try {
      const d = await apiJson('/api/debug/mmio');
      mmioBlocks = d.blocks || [];
      renderMmioBlocks();
      if (selectedMmioBlock) loadMmioBlock(selectedMmioBlock);
    } catch (e) {
      showError(String(e));
    }
  }

  function renderMmioBlocks() {
    const filter = ($('mmio-filter').value || '').trim().toLowerCase();
    const root = $('mmio-blocks');
    root.textContent = '';
    for (const b of mmioBlocks) {
      if (filter && !b.name.toLowerCase().includes(filter)) continue;
      const row = document.createElement('div');
      row.className = 'list-row clickable';
      row.role = 'option';
      row.ariaSelected = b.name === selectedMmioBlock ? 'true' : 'false';
      const n = document.createElement('span');
      n.textContent = b.name;
      const a = document.createElement('span');
      a.className = 'muted';
      a.textContent = hex32(b.base);
      row.append(n, a);
      row.addEventListener('click', () => loadMmioBlock(b.name));
      root.appendChild(row);
    }
  }

  async function loadMmioBlock(name) {
    selectedMmioBlock = name;
    try {
      const d = await apiJson('/api/debug/mmio?block=' + encodeURIComponent(name));
      const root = $('mmio-regs');
      root.textContent = '';
      const hdr = document.createElement('div');
      hdr.className = 'list-row';
      hdr.textContent = d.block + ' @ ' + hex32(d.base) + ' (' + formatBytes(d.size) + ')';
      root.appendChild(hdr);
      for (const r of (d.registers || [])) {
        const row = document.createElement('div');
        row.className = 'list-row';
        const left = document.createElement('span');
        left.textContent = r.name + ' (+0x' + r.offset.toString(16).padStart(2, '0') + ')';
        const right = document.createElement('span');
        right.textContent = hex32(r.value);
        row.append(left, right);
        root.appendChild(row);
      }
    } catch (e) {
      showError(String(e));
    }
  }

  async function refreshGpio() {
    try {
      const d = await apiJson('/api/debug/gpio?since=0');
      renderLedBezel(d.leds);
      const portsEl = $('gpio-ports');
      portsEl.textContent = '';
      for (const p of (d.ports || [])) {
        const card = document.createElement('div');
        card.className = 'port-card';
        const bits = (p.level >>> 0).toString(2).padStart(16, '0');
        card.textContent = 'P' + p.port.toString(16).toUpperCase() + ': 0x' +
          p.level.toString(16).padStart(4, '0') + ' (' + bits + ')';
        portsEl.appendChild(card);
      }
      renderGpioWaveforms(d.events || []);
    } catch (e) {
      showError(String(e));
    }
  }

  function renderGpioWaveforms(events) {
    const wrap = $('gpio-wave-wrap');
    wrap.textContent = '';
    if (!events.length) {
      wrap.textContent = 'No GPIO pin transitions recorded yet.';
      return;
    }
    const recent = events.slice(-64);
    const ports = Array.from(new Set(recent.map((e) => e.port))).slice(0, 6);
    const ns = 'http://www.w3.org/2000/svg';
    const w = Math.max(420, recent.length * 14 + 70);
    const h = ports.length * 28 + 20;
    const svg = document.createElementNS(ns, 'svg');
    svg.setAttribute('width', String(w));
    svg.setAttribute('height', String(h));
    svg.setAttribute('viewBox', '0 0 ' + w + ' ' + h);
    ports.forEach((port, rowIdx) => {
      const yBase = 18 + rowIdx * 28;
      const lbl = document.createElementNS(ns, 'text');
      lbl.setAttribute('x', '6');
      lbl.setAttribute('y', String(yBase + 6));
      lbl.setAttribute('fill', '#989ca7');
      lbl.setAttribute('font-size', '11');
      lbl.textContent = 'P' + port.toString(16).toUpperCase();
      svg.appendChild(lbl);

      let pathD = '';
      let prevY = yBase + 8;
      recent.forEach((ev, i) => {
        const x = 48 + i * 14;
        const high = ev.port === port ? (ev.levels !== 0) : (prevY === yBase - 6);
        const y = high ? (yBase - 6) : (yBase + 8);
        pathD += (i === 0 ? 'M' : 'L') + x + ' ' + prevY + ' L' + x + ' ' + y + ' ';
        prevY = y;
      });
      const path = document.createElementNS(ns, 'path');
      path.setAttribute('d', pathD);
      path.setAttribute('fill', 'none');
      path.setAttribute('stroke', '#b8c4d9');
      path.setAttribute('stroke-width', '1.5');
      svg.appendChild(path);
    });
    wrap.appendChild(svg);
  }

  /* SSE Connection Lifecycle with Exponential Backoff + pagehide close */
  function closeEvents() {
    if (sseRetryTimer) {
      clearTimeout(sseRetryTimer);
      sseRetryTimer = null;
    }
    if (sse) {
      try { sse.close(); } catch (_) {}
      sse = null;
    }
    sseHealthy = false;
  }

  function startEvents() {
    closeEvents();
    try {
      const es = new EventSource('/api/events');
      sse = es;
      es.onopen = () => {
        sseHealthy = true;
        sseAttempt = 0;
        setConnState('connected');
        lastGen = -1;
        refreshStatus();
        refreshSdList();
        pullFrame(true);
      };
      es.onmessage = (ev) => {
        try {
          const st = JSON.parse(ev.data);
          updatePauseUi(st.paused);
          updateFaultUi(st.fault_count || 0, !!st.has_critical_fault);
          $('sim-time').textContent = 't=' + ((Number(st.sim_time_ns) || 0) / 1e9).toFixed(3) + 's';
          $('boot-gen').textContent = 'boot #' + (st.boot_generation || 0);
          applyTint(st.frontlight_cool, st.frontlight_warm, !!st.frontlight_enabled);
          if (st.boot_generation !== lastBootGen && lastBootGen >= 0) {
            lastBootGen = st.boot_generation;
            lastGen = -1;
            refreshStatus();
            refreshSdList();
            pullFrame(true);
          }
          if (st.refresh_count !== lastGen) pullFrame(false);
          if (typeof st.audio_seq === 'number') {
            latestAudioSeq = st.audio_seq;
            if (audioOn && st.audio_seq > audioSeq) pollAudio();
          }
          if (typeof st.serial_seq === 'number' && st.serial_seq > serialSeq) {
            pollSerial();
          }
        } catch (_) {}
      };
      es.onerror = () => {
        sseHealthy = false;
        try { es.close(); } catch (_) {}
        sse = null;
        if (connState === 'unauthorized') return;
        sseAttempt = Math.min(sseAttempt + 1, 6);
        const base = Math.min(15000, 500 * Math.pow(2, sseAttempt - 1));
        const jitter = Math.floor(Math.random() * 400);
        const delay = base + jitter;
        setConnState('reconnecting', 'Stream disconnected. Retrying in ' + (delay / 1000).toFixed(1) + 's...');
        sseRetryTimer = setTimeout(startEvents, delay);
      };
    } catch (_) {
      setConnState('offline', 'EventSource unavailable');
    }
  }

  /* Tabs & Workspace Navigation */
  function selectPane(name) {
    activePane = name;
    for (const btn of document.querySelectorAll('.tab-btn')) {
      const on = btn.dataset.pane === name;
      btn.classList.toggle('active', on);
      btn.setAttribute('aria-selected', on ? 'true' : 'false');
    }
    for (const pane of document.querySelectorAll('.pane-panel')) {
      pane.hidden = pane.id !== ('pane-' + name);
    }
    if (name === 'debug') refreshDebugger();
    else if (name === 'serial') pollSerial();
    else if (name === 'memory') readMemory();
    else if (name === 'mmio') refreshMmio();
    else if (name === 'gpio') refreshGpio();
  }

  for (const btn of document.querySelectorAll('.tab-btn')) {
    btn.addEventListener('click', () => selectPane(btn.dataset.pane));
  }

  /* Toolbar Actions with Busy Guards & try/catch */
  async function togglePause() {
    const btn = $('btn-pause');
    btn.disabled = true;
    try {
      const target = paused ? '/api/resume' : '/api/pause';
      const res = await apiJson(target, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: '{}',
      });
      updatePauseUi(res.paused);
      logActivity(res.paused ? 'Simulation paused' : 'Simulation resumed');
      refreshStatus();
    } catch (e) {
      showError(String(e));
    } finally {
      btn.disabled = false;
    }
  }

  async function doReboot() {
    const btn = $('btn-reboot');
    btn.disabled = true;
    try {
      await apiJson('/api/reboot', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: '{}',
      });
      lastGen = -1;
      stopQueuedAudio();
      logActivity('Target rebooted');
      await refreshStatus();
      pullFrame(true);
      if (activePane === 'debug') refreshDebugger();
    } catch (e) {
      showError(String(e));
    } finally {
      btn.disabled = false;
    }
  }

  $('btn-pause').addEventListener('click', togglePause);
  $('btn-step').addEventListener('click', () => stepCore(1));
  $('btn-reboot').addEventListener('click', doReboot);
  $('btn-audio').addEventListener('click', toggleAudio);
  $('btn-refresh').addEventListener('click', () => {
    refreshStatus();
    refreshSdList();
    pullFrame(true);
    if (activePane === 'debug') refreshDebugger();
    else if (activePane === 'gpio') refreshGpio();
    logActivity('Refreshed session');
  });
  $('btn-reconnect').addEventListener('click', () => { sseAttempt = 0; startEvents(); });
  $('zoom-select').addEventListener('change', applyZoom);
  $('btn-save-png').addEventListener('click', () => {
    const a = document.createElement('a');
    a.href = frameEl.src || '/api/frame';
    a.download = 'workbench-frame.png';
    a.click();
  });

  $('btn-theme').addEventListener('click', () => {
    const root = document.documentElement;
    const isLight = root.getAttribute('data-theme') === 'light';
    root.setAttribute('data-theme', isLight ? 'dark' : 'light');
    $('btn-theme').setAttribute('aria-pressed', isLight ? 'false' : 'true');
  });

  $('btn-help').addEventListener('click', () => { helpModal.hidden = !helpModal.hidden; });
  $('btn-help-close').addEventListener('click', () => { helpModal.hidden = true; });
  $('btn-elf').addEventListener('click', () => flashElf($('elf-file').files[0]));
  $('btn-sd').addEventListener('click', () => startSdUpload($('sd-file').files[0]));
  $('btn-sd-cancel').addEventListener('click', () => { if (sdUploadXhr) sdUploadXhr.abort(); });

  function wireDropZone(el, onFile) {
    el.addEventListener('dragover', (ev) => { ev.preventDefault(); el.classList.add('drag-over'); });
    el.addEventListener('dragleave', () => el.classList.remove('drag-over'));
    el.addEventListener('drop', (ev) => {
      ev.preventDefault();
      el.classList.remove('drag-over');
      const f = ev.dataTransfer?.files?.[0];
      if (f) onFile(f);
    });
  }
  wireDropZone($('elf-drop-zone'), flashElf);
  wireDropZone($('sd-drop-zone'), startSdUpload);

  /* Debugger & Inspector Form Handlers */
  $('dbg-core').addEventListener('change', refreshDebugger);
  $('btn-dbg-step1').addEventListener('click', () => stepCore(1));
  $('btn-dbg-step10').addEventListener('click', () => stepCore(10));
  $('btn-dbg-capture').addEventListener('click', () => rewindAction('capture', 0));
  $('btn-dbg-back').addEventListener('click', () => rewindAction('back', 0));
  $('btn-dbg-refresh').addEventListener('click', refreshDebugger);
  $('bp-form').addEventListener('submit', (ev) => {
    ev.preventDefault();
    const raw = $('bp-addr').value.trim();
    const val = raw.startsWith('0x') || raw.startsWith('0X') ? parseInt(raw.slice(2), 16) : parseInt(raw, 10);
    if (Number.isNaN(val)) return showError('Invalid breakpoint address');
    toggleBreakpoint(val >>> 0);
    $('bp-addr').value = '';
  });

  $('serial-filter').addEventListener('change', () => {
    serialFilter = $('serial-filter').value;
    $('serial-out').textContent = '';
    serialSeq = 0;
    pollSerial();
  });
  $('btn-serial-clear').addEventListener('click', () => { $('serial-out').textContent = ''; });
  $('serial-tx-form').addEventListener('submit', async (ev) => {
    ev.preventDefault();
    const inp = $('serial-tx-input');
    const eol = $('serial-eol').value;
    const suffix = eol === 'crlf' ? '\r\n' : (eol === 'lf' ? '\n' : '');
    const text = inp.value + suffix;
    if (!text) return;
    try {
      await apiJson('/api/serial/tx', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ channel: Number($('serial-sci').value) || 8, text }),
      });
      inp.value = '';
      logActivity('Sent UART TX (' + text.length + ' B)');
    } catch (e) {
      showError(String(e));
    }
  });

  $('btn-mem-read').addEventListener('click', readMemory);
  $('mem-core').addEventListener('change', readMemory);
  $('mem-len').addEventListener('change', readMemory);
  for (const btn of document.querySelectorAll('.mem-preset')) {
    btn.addEventListener('click', () => {
      $('mem-addr').value = btn.dataset.addr;
      readMemory();
    });
  }
  function shiftMemAddr(delta) {
    const raw = $('mem-addr').value.trim();
    const cur = raw.startsWith('0x') || raw.startsWith('0X') ? parseInt(raw.slice(2), 16) : parseInt(raw, 10);
    if (Number.isNaN(cur)) return;
    const next = Math.max(0, (cur + delta) >>> 0);
    $('mem-addr').value = hex32(next);
    readMemory();
  }
  $('btn-mem-prev').addEventListener('click', () => shiftMemAddr(-(Number($('mem-len').value) || 256)));
  $('btn-mem-next').addEventListener('click', () => shiftMemAddr(Number($('mem-len').value) || 256));
  $('mem-write-form').addEventListener('submit', async (ev) => {
    ev.preventDefault();
    const addr = $('mem-write-addr').value.trim() || $('mem-addr').value.trim();
    const hex = $('mem-write-hex').value.trim();
    if (!hex) return;
    try {
      await apiJson('/api/debug/memory/write', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ core: $('mem-core').value, addr, hex }),
      });
      logActivity('Wrote memory at ' + addr);
      readMemory();
    } catch (e) {
      showError(String(e));
    }
  });

  $('mmio-filter').addEventListener('input', renderMmioBlocks);
  $('btn-mmio-refresh').addEventListener('click', refreshMmio);
  $('btn-gpio-refresh').addEventListener('click', refreshGpio);

  $('reauth-form').addEventListener('submit', async (ev) => {
    ev.preventDefault();
    const tok = $('reauth-token').value.trim();
    const errEl = $('reauth-error');
    const sub = $('reauth-submit');
    sub.disabled = true;
    errEl.hidden = true;
    try {
      const r = await fetch('/api/auth/login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ token: tok }),
      });
      if (!r.ok) {
        errEl.textContent = await extractError(r, 'Authentication failed');
        errEl.hidden = false;
        return;
      }
      $('reauth-token').value = '';
      closeAuthModal();
      setConnState('connected');
      startEvents();
      refreshStatus();
      refreshSdList();
      pullFrame(true);
    } catch (e) {
      errEl.textContent = String(e);
      errEl.hidden = false;
    } finally {
      sub.disabled = false;
    }
  });

  /* Keyboard Shortcuts (guarded when typing in inputs/textareas/selects or display reticle) */
  window.addEventListener('keydown', (ev) => {
    const t = ev.target;
    const tag = t && t.tagName ? t.tagName.toLowerCase() : '';
    if (tag === 'input' || tag === 'textarea' || tag === 'select' || (t && t.isContentEditable)) return;
    if (ev.key === 'Escape') {
      helpModal.hidden = true;
      return;
    }
    if (ev.key === '?') {
      ev.preventDefault();
      helpModal.hidden = !helpModal.hidden;
      return;
    }
    if (t === stageEl) return;
    if (ev.code === 'Space' && !ev.ctrlKey && !ev.metaKey && !ev.altKey) {
      ev.preventDefault();
      togglePause();
    } else if (ev.key === 'F10') {
      ev.preventDefault();
      stepCore(1);
    } else if (ev.shiftKey && (ev.key === 'R' || ev.key === 'r')) {
      ev.preventDefault();
      doReboot();
    } else if (!ev.shiftKey && (ev.key === 'm' || ev.key === 'M')) {
      ev.preventDefault();
      toggleAudio();
    } else if (!ev.shiftKey && (ev.key === 'r' || ev.key === 'R')) {
      ev.preventDefault();
      refreshStatus();
      refreshSdList();
      pullFrame(true);
    }
  });

  window.addEventListener('pagehide', closeEvents);
  window.addEventListener('beforeunload', closeEvents);

  if ('serviceWorker' in navigator) {
    navigator.serviceWorker.register('/sw.js').catch(() => {});
  }

  refreshStatus();
  refreshSdList();
  pullFrame(true);
  startEvents();

  // Fallback poll runs ONLY when SSE is unhealthy (RA8EMU-1742).
  setInterval(() => {
    if (!sseHealthy && connState !== 'unauthorized') pullFrame(false);
  }, 1000);
  setInterval(() => {
    if (audioOn && !paused) pollAudio();
  }, 150);
})();
