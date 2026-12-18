@R"HTML(<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8" />
<meta name="viewport" content="width=device-width, initial-scale=1.0" />
<style>
  :root {
    --win-bg: #111312;
    --sidebar-bg: #0c0e0d;
    --card-bg: #161917;
    --card-border: rgba(255, 255, 255, 0.08);
    --divider: rgba(255, 255, 255, 0.07);
    --text: #eef2ef;
    --muted: #8b948d;
    --accent: #2ee636;
    --accent-dim: rgba(46, 230, 54, 0.45);
    --accent-soft: rgba(46, 230, 54, 0.10);
    --warn: #f59e0b;
    --err: #ef4444;
    --radius: 10px;
    --font-ui: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
    --font-head: -apple-system, BlinkMacSystemFont, "SF Pro Display", sans-serif;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; user-select: none; -webkit-user-select: none; }
  html, body {
    width: 100%; height: 100%; overflow: hidden;
    font-family: var(--font-ui);
    background: var(--win-bg);
    color: var(--text);
    -webkit-font-smoothing: antialiased;
  }
  button { font: inherit; color: inherit; background: none; border: none; }
  button:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
  .app { display: flex; width: 100%; height: 100%; }

  /* Full-height macOS Sidebar */
  .sidebar {
    width: 224px; flex-shrink: 0; position: relative;
    background: var(--sidebar-bg);
    border-right: 1px solid var(--divider);
    padding: 46px 14px 16px;
    display: flex; flex-direction: column;
  }
  .sidebar-drag {
    position: absolute; top: 0; left: 0; right: 0; height: 40px;
    -webkit-app-region: drag;
  }
  .brand-box {
    display: flex; align-items: center; gap: 11px;
    padding: 4px 6px 18px;
    border-bottom: 1px solid var(--divider);
    margin-bottom: 14px;
  }
  .omni-badge { width: 38px; height: 38px; flex-shrink: 0; }
  .brand-name {
    font-family: var(--font-head);
    font-size: 17px; font-weight: 700; letter-spacing: 0.06em; text-transform: uppercase;
    color: var(--text); line-height: 1.1;
  }
  .brand-sub {
    font-size: 10px; font-weight: 600; letter-spacing: 0.10em; text-transform: uppercase;
    color: var(--accent); margin-top: 3px;
  }

  .nav-list { display: flex; flex-direction: column; gap: 4px; }
  .nav-btn {
    position: relative; width: 100%; text-align: left;
    padding: 9px 11px 9px 14px;
    border-radius: var(--radius);
    font-size: 12px; font-weight: 600; letter-spacing: 0.03em;
    color: var(--muted); cursor: pointer;
    border: 1px solid transparent;
    display: flex; align-items: center; justify-content: space-between;
    transition: background 0.14s, color 0.14s;
  }
  .nav-btn:hover { background: rgba(255,255,255,0.04); color: var(--text); }
  .nav-btn.active {
    background: var(--accent-soft);
    border-color: rgba(46,230,54,0.22);
    color: var(--accent);
  }
  .nav-btn.active::before {
    content: ""; position: absolute; left: 0; top: 8px; bottom: 8px; width: 3px;
    background: var(--accent); border-radius: 0 2px 2px 0;
  }

  .status-card {
    margin-top: auto;
    background: var(--card-bg);
    border: 1px solid var(--card-border);
    border-radius: var(--radius);
    padding: 12px;
  }
  .status-head {
    display: flex; align-items: center; gap: 7px;
    font-size: 11px; font-weight: 600; letter-spacing: 0.06em; text-transform: uppercase;
  }
  .status-led { width: 7px; height: 7px; border-radius: 50%; flex-shrink: 0; }
  .led-ok { background: var(--accent); }
  .led-warn { background: var(--warn); }
  .led-err { background: var(--err); }
  .status-meta { font-size: 11px; color: var(--muted); margin-top: 6px; line-height: 1.5; font-variant-numeric: tabular-nums; }

  /* Right Main Pane */
  .main { flex: 1; display: flex; flex-direction: column; min-width: 0; }
  .main-topbar {
    height: 38px; flex-shrink: 0;
    border-bottom: 1px solid var(--divider);
    display: flex; align-items: center; justify-content: space-between;
    padding: 0 24px;
    -webkit-app-region: drag;
  }
  .tb-title {
    font-size: 11px; font-weight: 600; letter-spacing: 0.08em;
    text-transform: uppercase; color: var(--muted);
  }
  .content { padding: 18px 24px 20px; flex: 1; overflow-y: auto; }
  .pane-header { display: flex; align-items: center; justify-content: space-between; margin-bottom: 9px; }
  .pane-title {
    font-size: 11px; font-weight: 600; letter-spacing: 0.08em; text-transform: uppercase;
    color: var(--muted);
  }

  /* Presets */
  .presets { display: flex; gap: 10px; margin-bottom: 18px; }
  .preset {
    flex: 1; text-align: left;
    background: var(--card-bg);
    border: 1px solid var(--card-border);
    border-radius: var(--radius);
    padding: 11px 13px;
    cursor: pointer;
    transition: border-color 0.14s, background 0.14s;
  }
  .preset:hover { border-color: rgba(255,255,255,0.18); }
  .preset.active {
    background: linear-gradient(180deg, var(--accent-soft), var(--card-bg));
    border-color: var(--accent);
  }
  .preset-name {
    display: inline-flex; align-items: center; gap: 6px;
    font-size: 12px; font-weight: 600; letter-spacing: 0.02em;
    color: var(--text); font-variant-numeric: tabular-nums;
  }
  .preset.active .preset-name { color: var(--accent); }
  .preset-desc { font-size: 11px; color: var(--muted); margin-top: 4px; line-height: 1.35; }

  /* Cards */
  .card {
    background: var(--card-bg);
    border: 1px solid var(--card-border);
    border-radius: var(--radius);
    padding: 10px 16px;
    margin-bottom: 14px;
  }
  .row {
    display: flex; align-items: center; justify-content: space-between;
    padding: 9px 0; border-bottom: 1px solid rgba(255,255,255,0.05); gap: 16px;
  }
  .row:first-child { padding-top: 2px; }
  .row:last-child { border-bottom: none; padding-bottom: 2px; }
  .row-title { font-size: 13px; font-weight: 500; color: var(--text); }
  .row-sub { font-size: 11px; color: var(--muted); margin-top: 2px; }
  .path-text {
    font-size: 12px; color: var(--text); word-break: break-all;
    background: #0d100e; border: 1px solid var(--card-border); border-radius: 7px;
    padding: 8px 10px; margin-top: 8px; font-family: ui-monospace, Menlo, monospace;
    user-select: text; -webkit-user-select: text; cursor: text;
  }

  /* Concentric Segmented Control (outer 8px = inner 5px + padding 3px) */
  .seg {
    display: inline-flex; background: #0c0e0d; padding: 3px;
    border-radius: 8px; border: 1px solid var(--card-border); gap: 2px; flex-shrink: 0;
  }
  .seg-opt {
    padding: 5px 11px; border-radius: 5px; font-size: 11px; font-weight: 600;
    color: var(--muted); cursor: pointer; font-variant-numeric: tabular-nums;
    transition: background 0.12s, color 0.12s;
  }
  .seg-opt:hover { color: var(--text); }
  .seg-opt.active { background: var(--accent); color: #051406; }
  .seg-opt.disabled { opacity: 0.30; pointer-events: none; }
  .seg.disabled { opacity: 0.45; pointer-events: none; }

  /* Switch */
  .switch {
    width: 38px; height: 22px; border-radius: 999px; background: #262b28;
    border: 1px solid rgba(255,255,255,0.10); position: relative; cursor: pointer; flex-shrink: 0;
    transition: background 0.15s, border-color 0.15s;
  }
  .switch.on { background: var(--accent); border-color: var(--accent); }
  .switch::after {
    content: ""; position: absolute; top: 2px; left: 2px; width: 16px; height: 16px;
    border-radius: 50%; background: #f2f5f3; transition: transform 0.15s;
  }
  .switch.on::after { transform: translateX(16px); background: #051406; }
  .switch.disabled { opacity: 0.45; pointer-events: none; }

  /* Footer */
  .footer {
    padding: 13px 24px; flex-shrink: 0;
    background: var(--sidebar-bg);
    border-top: 1px solid var(--divider);
    display: flex; align-items: center; justify-content: space-between; gap: 14px;
  }
  .footer-meta {
    font-size: 11px; color: var(--muted); font-variant-numeric: tabular-nums;
    min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
  }
  .footer-meta span { color: var(--text); font-weight: 600; }
  .footer-meta.err { color: var(--err); user-select: text; -webkit-user-select: text; cursor: text; }
  .footer-btns { display: flex; gap: 8px; flex-shrink: 0; }
  .btn-sec {
    background: transparent; border: 1px solid var(--card-border); color: var(--muted);
    padding: 8px 13px; border-radius: 7px; font-size: 11px; font-weight: 600;
    letter-spacing: 0.04em; cursor: pointer; transition: color 0.12s, border-color 0.12s;
  }
  .btn-sec:hover:not(:disabled) { color: var(--text); border-color: rgba(255,255,255,0.22); }
  .btn-sec:disabled { opacity: 0.38; cursor: default; }
  .btn-play {
    display: inline-flex; align-items: center; gap: 7px;
    background: var(--accent); color: #051406; border: none;
    padding: 8px 20px; border-radius: 7px; font-family: var(--font-head);
    font-size: 12px; font-weight: 700; letter-spacing: 0.05em; text-transform: uppercase;
    cursor: pointer;
    box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.35), 0 1px 3px rgba(0, 0, 0, 0.45);
    transition: filter 0.12s;
  }
  .btn-play:hover:not(:disabled) { filter: brightness(1.07); }
  .btn-play:disabled { opacity: 0.38; box-shadow: none; cursor: default; }
  .btn-accent-sec {
    background: var(--accent-soft); border: 1px solid rgba(46, 230, 54, 0.35); color: var(--accent);
    padding: 7px 12px; border-radius: 7px; font-size: 11px; font-weight: 600;
    letter-spacing: 0.03em; cursor: pointer; transition: background 0.12s, border-color 0.12s;
  }
  .btn-accent-sec:hover:not(:disabled) { background: rgba(46, 230, 54, 0.18); border-color: var(--accent); }
  .btn-accent-sec:disabled { opacity: 0.38; cursor: default; }
  .hd-actions { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin-top: 8px; }
  .hd-prog-wrap { margin-top: 10px; }
  .hd-prog-bar {
    width: 100%; height: 6px; border-radius: 999px; background: #0c0e0d;
    border: 1px solid var(--card-border); overflow: hidden;
  }
  .hd-prog-fill {
    height: 100%; background: var(--accent); border-radius: 999px;
    transition: width 0.18s ease-out;
  }
  .hd-prog-text {
    font-size: 11px; color: var(--muted); margin-top: 5px; font-variant-numeric: tabular-nums;
    overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
  }
  .slider-wrap { display: flex; align-items: center; gap: 10px; flex-shrink: 0; }
  .slider-wrap.disabled { opacity: 0.45; pointer-events: none; }
  .slider {
    width: 140px; height: 4px; -webkit-appearance: none; appearance: none;
    background: #1d2420; border-radius: 999px; outline: none;
    border: 1px solid var(--card-border); cursor: pointer;
  }
  .slider::-webkit-slider-thumb {
    -webkit-appearance: none; appearance: none; width: 14px; height: 14px;
    border-radius: 50%; background: var(--accent); cursor: pointer;
    border: 1px solid #051406;
  }
  .slider-val {
    min-width: 36px; text-align: right; font-size: 11px; font-weight: 600;
    color: var(--text); font-variant-numeric: tabular-nums;
  }
  .keymap-grid {
    display: grid; grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 8px 18px; padding: 4px 0;
  }
  .keymap-item {
    display: flex; align-items: center; justify-content: space-between;
    gap: 10px; padding: 5px 0; border-bottom: 1px solid rgba(255,255,255,0.04);
  }
  .keymap-label { font-size: 12px; color: var(--muted); }
  .kbd {
    font-family: ui-monospace, Menlo, monospace; font-size: 11px; font-weight: 600;
    color: var(--text); background: #0c0e0d; border: 1px solid var(--card-border);
    border-radius: 5px; padding: 2px 7px; white-space: nowrap;
  }
  .game-switcher { display: flex; flex-direction: column; gap: 5px; margin-bottom: 14px; }
  .game-switcher-label {
    font-size: 10px; font-weight: 700; letter-spacing: 0.9px; text-transform: uppercase;
    color: var(--muted); padding: 0 4px 2px;
  }
  .game-pill {
    display: flex; flex-direction: column; align-items: flex-start; gap: 2px;
    width: 100%; padding: 8px 10px; border-radius: 9px; text-align: left;
    background: rgba(255,255,255,0.03); border: 1px solid var(--card-border);
    color: var(--text); cursor: pointer; transition: 120ms ease;
  }
  .game-pill:hover { background: rgba(255,255,255,0.06); }
  .game-pill.active {
    background: var(--accent-soft); border-color: var(--accent-dim);
  }
  .game-pill-title { font-size: 12.5px; font-weight: 650; }
  .game-pill.active .game-pill-title { color: var(--accent); }
  .game-pill-sub { font-size: 10.5px; color: var(--muted); }
</style>
</head>
<body>
<div class="app">
  <aside class="sidebar">
    <div class="sidebar-drag" onmousedown="if(event.button===0)send({action:'drag'})"></div>
    <div class="brand-box" onmousedown="if(event.button===0)send({action:'drag'})">
      <div id="brandBadge">
        <svg class="omni-badge" viewBox="0 0 64 64" fill="none">
          <defs>
            <clipPath id="omniDialClip">
              <circle cx="32" cy="32" r="19.2"/>
            </clipPath>
          </defs>
          <circle cx="32" cy="32" r="29.2" fill="#0c0e0d" stroke="var(--accent)" stroke-opacity="0.72" stroke-width="1.5"/>
          <circle cx="32" cy="32" r="23" fill="#0c0e0d" stroke="var(--accent)" stroke-width="2.8"/>
          <g clip-path="url(#omniDialClip)">
            <path d="M 12 10 L 52 10 L 36.2 30.8 Q 35.5 32 36.2 33.2 L 52 54 L 12 54 L 27.8 33.2 Q 28.5 32 27.8 30.8 Z" fill="var(--accent)"/>
          </g>
        </svg>
      </div>
      <div>
        <div class="brand-name" id="brandName">PAPAYA</div>
        <div class="brand-sub" id="brandSub" style="display:none"></div>
      </div>
    </div>

    <div id="gameSwitcher"></div>

    <nav class="nav-list">
      <button type="button" class="nav-btn active" id="nav-video" onclick="setTab('video')">
        <span>Video</span>
        <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
      </button>
      <button type="button" class="nav-btn" id="nav-controls" onclick="setTab('controls')">
        <span>Controls</span>
        <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
      </button>
      <button type="button" class="nav-btn" id="nav-textures" onclick="setTab('textures')">
        <span>HD Textures</span>
        <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
      </button>
      <button type="button" class="nav-btn" id="nav-files" onclick="setTab('files')">
        <span>Game Files</span>
        <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
      </button>
    </nav>
  </aside>

  <div class="main">
    <div style="height:14px;flex-shrink:0;-webkit-app-region:drag" onmousedown="if(event.button===0)send({action:'drag'})"></div>
    <div class="content" id="content"></div>
    <div class="footer">
      <div class="footer-meta" id="footerMeta"></div>
      <div class="footer-btns">
        <button type="button" class="btn-sec" id="btnReset" onclick="send({action:'reset'})">Reset</button>
        <button type="button" class="btn-play" id="btnPlay" onclick="send({action:'play'})">
          <svg width="10" height="10" viewBox="0 0 12 12" fill="currentColor"><path d="M2.5 1.8v8.4l7.5-4.2z"/></svg>
          <span id="btnPlayLabel">Launch Game</span>
        </button>
      </div>
    </div>
  </div>
</div>

<script>
const ICONS = {
  bolt: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M9 1.5L3.5 9H8l-1 5.5L12.5 7H8l1-5.5z"/></svg>',
  spark: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M8 1.5l1.6 4.9L14.5 8l-4.9 1.6L8 14.5l-1.6-4.9L1.5 8l4.9-1.6z"/></svg>',
  diamond: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"><path d="M8 1.5L14 8l-6 6.5L2 8z"/></svg>',
  moon: '<svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M13.5 9.8A5.5 5.5 0 016.2 2.5a5.5 5.5 0 107.3 7.3z"/></svg>',
  check: '<svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 8.5l3.2 3.2L13 4.8"/></svg>'
};

let tab = 'video';
let st = {
  backend: 'Metal', res: '1440p', fps: '180', msaa: 'Auto', metalAa: '2x MSAA', metalFxaa: false, shadowScale: 'Auto', anisotropy: 16, casSharpness: 0, metalfx: false, metalfxTemporal: false, metalHalfResLights: true, metalStandalone: true, aa: 'FXAA',
  fullscreen: true, vsync: false, hud: false, mute: false,
  hdTextures: false, hdTextureDump: false, hdPackDir: '',
  keyboardMouse: false, mouseCamera: true, mouseSensitivity: 100,
  hdInstalledCount: 0, hdReadyToUpscaleCount: 0,
  hdGenRunning: false, hdGenDone: 0, hdGenTotal: 0, hdGenMessage: '',
  gameRoot: '', verified: false, busy: false, canPlay: false, unsaved: false,
  message: 'Loading preferences...', error: '', locked: {}
};

function send(msg) {
  if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.cosmic) {
    window.webkit.messageHandlers.cosmic.postMessage(msg);
  }
}
function setTab(t) {
  tab = t;
  document.getElementById('nav-video').classList.toggle('active', t === 'video');
  document.getElementById('nav-controls').classList.toggle('active', t === 'controls');
  document.getElementById('nav-textures').classList.toggle('active', t === 'textures');
  document.getElementById('nav-files').classList.toggle('active', t === 'files');
  render();
}
function setField(field, value) { send({ action: 'set', field, value }); }
function seg(field, current, opts, locked, disabledOpts = []) {
  return `<div class="seg ${locked?'disabled':''}">${opts.map(o => {
    const dis = disabledOpts.includes(o);
    return `<button type="button" class="seg-opt ${current===o?'active':''} ${dis?'disabled':''}" ${dis?'disabled':''} onclick="setField('${field}','${o}')">${o}</button>`;
  }).join('')}</div>`;
}
function sw(field, on, locked) {
  return `<button type="button" role="switch" aria-checked="${on}" class="switch ${on?'on':''} ${locked?'disabled':''}" onclick="setField('${field}',${!on})"></button>`;
}
function esc(s) { return String(s||'').replace(/[&<>"']/g, m => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[m])); }

function applyAccent(hex) {
  const m = /^#?([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i.exec(hex || '');
  const r = m ? parseInt(m[1], 16) : 52;
  const g = m ? parseInt(m[2], 16) : 211;
  const b = m ? parseInt(m[3], 16) : 153;
  const root = document.documentElement.style;
  root.setProperty('--accent', m ? `#${m[1]}${m[2]}${m[3]}` : '#34d399');
  root.setProperty('--accent-dim', `rgba(${r}, ${g}, ${b}, 0.45)`);
  root.setProperty('--accent-soft', `rgba(${r}, ${g}, ${b}, 0.12)`);
}

function render() {
  const isMetal = true;
  const lk = st.locked || {};
  applyAccent(st.selectedAccent || '#34d399');
  const brand = st.brandName || 'PAPAYA';
  document.getElementById('brandName').textContent = brand;
  const brandSubEl = document.getElementById('brandSub');
  if (st.brandSub) {
    brandSubEl.textContent = st.brandSub;
    brandSubEl.style.display = '';
  } else {
    brandSubEl.style.display = 'none';
  }

  const gs = document.getElementById('gameSwitcher');
  if (Array.isArray(st.games) && st.games.length > 0) {
    const bb = document.getElementById('brandBadge');
    if (bb && !bb.dataset.papaya) {
      bb.dataset.papaya = '1';
      bb.innerHTML = `<svg class="omni-badge" viewBox="0 0 64 64" fill="none">
        <rect x="2" y="2" width="60" height="60" rx="15" fill="#0c110e" stroke="var(--accent)" stroke-opacity="0.55" stroke-width="1.5"/>
        <g transform="translate(33 33) rotate(26)">
          <path d="M0 -21 C9 -20 14 -8 13 4 C12 16 7 22 0 22 C-7 22 -12 16 -13 4 C-14 -8 -9 -20 0 -21 Z" fill="#2ee636"/>
          <path d="M0 -18 C7.5 -17 11.5 -7 10.5 3.5 C9.8 13.5 5.5 18.5 0 18.5 C-5.5 18.5 -9.8 13.5 -10.5 3.5 C-11.5 -7 -7.5 -17 0 -18 Z" fill="#ff8c1a"/>
          <ellipse cx="0" cy="2" rx="5.5" ry="9.5" fill="#5c1709"/>
          <circle cx="-2" cy="-2" r="1.4" fill="#140c0a"/><circle cx="2" cy="-1" r="1.4" fill="#140c0a"/>
          <circle cx="0" cy="2" r="1.5" fill="#140c0a"/><circle cx="-2.2" cy="5.5" r="1.4" fill="#140c0a"/>
          <circle cx="2.2" cy="5.5" r="1.4" fill="#140c0a"/><circle cx="0" cy="8.5" r="1.3" fill="#140c0a"/>
          <path d="M0 -21 C3 -26 9 -27 12 -24 C8 -21 4 -20 0 -21 Z" fill="#34eb49"/>
        </g>
      </svg>`;
    }
    gs.innerHTML = `<div class="game-switcher"><div class="game-switcher-label">Game</div>${st.games.map(g => {
      const act = g.id === st.selectedGameId;
      const dot = g.accentHex || '#34d399';
      const isBeta = /\(beta\)/i.test(g.title || '');
      const label = (g.title || '').replace(/\s*\(beta\)/i, '');
      const badge = isBeta ? `<span style="margin-left:auto;font-size:9px;font-weight:700;letter-spacing:0.6px;padding:1px 5px;border-radius:4px;border:1px solid ${esc(dot)}88;color:${esc(dot)};background:${esc(dot)}18;flex-shrink:0;">BETA</span>` : '';
      return `<button type="button" class="game-pill ${act?'active':''}" onclick="send({action:'switchGame',id:'${esc(g.id)}'})">
        <div class="game-pill-title" style="display:flex;align-items:center;gap:7px;width:100%;"><span style="width:7px;height:7px;border-radius:50%;background:${esc(dot)};flex-shrink:0;box-shadow:0 0 6px ${esc(dot)}88"></span><span>${esc(label)}</span>${badge}</div>
      </button>`;
    }).join('')}</div>`;
  } else {
    gs.innerHTML = '';
  }

  const ledColor = st.verified ? 'var(--accent)' : (st.gameRoot ? 'var(--warn)' : 'var(--err)');

  const c = document.getElementById('content');
  const prevScroll = c.scrollTop;
  if (tab === 'controls') {
    const kbmOn = !!st.keyboardMouse;
    const mouseCamOn = !!st.mouseCamera;
    const sensPct = Number(st.mouseSensitivity || 100);
    const sensDisabled = !!lk.mouseSensitivity || !kbmOn || !mouseCamOn;
    c.innerHTML = `
      <div class="pane-header"><div class="pane-title">Keyboard &amp; Mouse</div></div>
      <div class="card">
        <div class="row">
          <div>
            <div class="row-title">Enable Keyboard &amp; Mouse</div>
            <div class="row-sub">Play without a controller using WASD + Mouse (works alongside any gamepad on Player 1)</div>
          </div>
          ${sw('keyboardMouse', kbmOn, lk.keyboardMouse)}
        </div>
        <div class="row">
          <div>
            <div class="row-title">Mouse Camera Look</div>
            <div class="row-sub">Moves camera with the mouse and locks cursor in-game (Cmd+Tab or unfocus to release)</div>
          </div>
          ${sw('mouseCamera', mouseCamOn, lk.mouseCamera || !kbmOn)}
        </div>
        <div class="row">
          <div>
            <div class="row-title">Mouse Sensitivity</div>
            <div class="row-sub">Camera speed multiplier when Mouse Camera Look is enabled</div>
          </div>
          <div class="slider-wrap ${sensDisabled?'disabled':''}"><input type="range" class="slider" min="10" max="300" step="5" value="${sensPct}" ${sensDisabled?'disabled':''} oninput="document.getElementById('sensVal').textContent=this.value+'%'" onchange="setField('mouseSensitivity',Number(this.value))" /><span class="slider-val" id="sensVal">${sensPct}%</span></div>
        </div>
      </div>

      <div class="pane-header"><div class="pane-title">Default Keymap</div></div>
      <div class="card" style="margin-bottom:0">
        <div class="keymap-grid">
          <div class="keymap-item"><span class="keymap-label">Move</span><span class="kbd">W A S D</span></div>
          <div class="keymap-item"><span class="keymap-label">Camera</span><span class="kbd">Mouse / Arrows</span></div>
          <div class="keymap-item"><span class="keymap-label">Jump (A)</span><span class="kbd">Space</span></div>
          <div class="keymap-item"><span class="keymap-label">Grab / Cancel (B)</span><span class="kbd">F / Backspace</span></div>
          <div class="keymap-item"><span class="keymap-label">Light Attack (X)</span><span class="kbd">Left Click</span></div>
          <div class="keymap-item"><span class="keymap-label">Heavy Attack (Y)</span><span class="kbd">Right Click</span></div>
          <div class="keymap-item"><span class="keymap-label">Shoulders (LB / RB)</span><span class="kbd">Q / E</span></div>
          <div class="keymap-item"><span class="keymap-label">Triggers (LT / RT)</span><span class="kbd">R / C · Mouse4</span></div>
          <div class="keymap-item"><span class="keymap-label">Quick-Select (D-Pad)</span><span class="kbd">1 2 3 4</span></div>
          <div class="keymap-item"><span class="keymap-label">Pause / Back</span><span class="kbd">Esc, Enter / Tab</span></div>
        </div>
      </div>`;
  } else if (tab === 'textures') {
    c.innerHTML = `
      <div class="pane-header"><div class="pane-title">HD Texture Pack</div></div>
      <div class="card" style="margin-bottom:0">
        <div class="row">
          <div>
            <div class="row-title">Enable HD Texture Pack (4× BC7)</div>
            <div class="row-sub">${st.hdInstalledCount} installed${st.hdReadyToUpscaleCount > 0 ? ` · ${st.hdReadyToUpscaleCount} ready to upscale` : ''}</div>
          </div>
          ${sw('hdTextures', !!st.hdTextures, lk.hdTextures)}
        </div>
        <div class="row" style="flex-direction:column;align-items:stretch;">
          <div style="display:flex;justify-content:space-between;align-items:center;gap:12px;flex-wrap:wrap;">
            <div>
              <div class="row-title">Texture Pack Folder</div>
              <div class="row-sub">${st.hdPackDir ? esc(st.hdPackDir) : 'Default Application Support folder'}</div>
            </div>
            <div class="hd-actions" style="margin-top:0;">
              <button type="button" class="btn-sec" ${lk.hdPackDir||st.hdGenRunning?'disabled':''} onclick="send({action:'chooseHdFolder'})">Choose Folder…</button>
              <button type="button" class="btn-sec" onclick="send({action:'openHdFolder'})">Open Folder</button>
              ${st.hdGenRunning
                ? `<button type="button" class="btn-sec" onclick="send({action:'cancelHd'})">Cancel</button>`
                : `<button type="button" class="btn-accent-sec" onclick="send({action:'generateHd'})">Generate HD Textures</button>`}
            </div>
          </div>
          ${(st.hdGenRunning || st.hdGenMessage) ? `
          <div class="hd-prog-wrap">
            ${st.hdGenRunning ? `
            <div class="hd-prog-bar">
              <div class="hd-prog-fill" style="width:${st.hdGenTotal > 0 ? Math.min(100, Math.round((st.hdGenDone * 100) / st.hdGenTotal)) : 12}%"></div>
            </div>` : ''}
            <div class="hd-prog-text">${st.hdGenRunning && st.hdGenTotal > 0 ? `${st.hdGenDone}/${st.hdGenTotal} · ` : ''}${esc(st.hdGenMessage)}</div>
          </div>` : ''}
        </div>
      </div>`;
  } else if (tab === 'files') {
    c.innerHTML = `
      <div class="pane-header"><div class="pane-title">Xbox 360 Game Files</div></div>
      <div class="card">
        <div class="row" style="flex-direction:column;align-items:stretch;">
          <div style="display:flex;justify-content:space-between;align-items:center;gap:12px;">
            <div>
              <div class="row-title">Game Folder</div>
              <div class="row-sub">Must contain default.xex and complete Xbox 360 asset folders</div>
            </div>
            <div style="display:flex;gap:8px;">
              <button type="button" class="btn-sec" ${lk.gameRoot||st.busy?'disabled':''} onclick="send({action:'chooseFolder'})">Choose Folder…</button>
              <button type="button" class="btn-sec" ${!st.gameRoot||st.busy?'disabled':''} onclick="send({action:'verify'})">Verify</button>
            </div>
          </div>
          <div class="path-text">${st.gameRoot ? esc(st.gameRoot) : 'No folder selected'}</div>
        </div>
        <div class="row">
          <div><div class="row-title">Verification Status</div><div class="row-sub">${st.verified ? `Title ID ${esc(st.titleId || '445007F7')} · ` : ''}${esc(st.error || st.message)}</div></div>
          <span style="display:inline-flex;align-items:center;gap:4px;color:${ledColor};font-size:11px;font-weight:600;letter-spacing:0.04em;">${st.verified ? ICONS.check + ' XEX VERIFIED' : (st.gameRoot ? 'PENDING' : 'MISSING')}</span>
        </div>
      </div>`;
  } else {
    const is4k = st.res === '4K';
    const is720 = st.res === '720p';
    const mfxActive = !is720 && !!st.metalfx;
    const p1 = st.res==='720p' && !st.metalfx && st.fps==='Uncapped';
    const p2 = st.res==='1080p' && !st.metalfx && st.fps==='180';
    const p3 = st.res==='1440p' && !st.metalfx && st.fps==='120';
    const p4 = st.res==='4K' && !st.metalfx && st.fps==='60';
    const fpsOpts = ['30', '60', '120', '180', '240', 'Uncapped'];
    const fpsDisabled = [];
    const fpsSub = st.fps === 'Uncapped' ? 'Disables VSync and frame cap' : '';
    const mfxSub = is720
      ? 'Requires 1080p or higher'
      : (mfxActive ? (is4k ? '1080p → 4K' : `720p → ${st.res}`) : 'Spatial upscaling from lower internal resolution');
    const anisoLabel = st.anisotropy === 0 ? 'Off' : `${st.anisotropy}x`;
    const lightMode = st.metalHalfResLights ? 'Balanced' : 'Full';
    const lightSub = st.metalHalfResLights
      ? 'Bilinear 720p deferred lights · Best frame rate, smooth edges'
      : 'Full native-res deferred lights · Sharpest micro-detail, higher GPU load';
    const activeMetalAa = st.metalAa || '2x MSAA';
    const aaDisabled = mfxActive ? ['2x MSAA', '4x MSAA'] : [];
    const aaSub = activeMetalAa === 'Off'
      ? (mfxActive ? 'Upscaling handled by MetalFX' : 'No anti-aliasing · Sharpest native pixels')
      : activeMetalAa === 'FXAA'
        ? 'Post-process FXAA 3.11 · Smooths all edges & lighting rims'
        : activeMetalAa === '4x MSAA'
          ? 'Hardware 4× MSAA on 3D geometry · Best hardware edge quality'
          : 'Hardware 2× MSAA on 3D geometry · Full texture sharpness';
    c.innerHTML = `
      <div class="pane-header"><div class="pane-title">Performance Presets</div></div>
      <div class="presets">
        <button type="button" class="preset ${p1?'active':''}" onclick="send({action:'preset',name:'720pUncapped'})">
          <div class="preset-name">${ICONS.bolt} 720p · Uncapped</div>
          <div class="preset-desc">Native 1× · Max FPS</div>
        </button>
        <button type="button" class="preset ${p2?'active':''}" onclick="send({action:'preset',name:'1080p180'})">
          <div class="preset-name">${ICONS.bolt} 1080p · 180 Hz</div>
          <div class="preset-desc">Native 1.5× · FXAA</div>
        </button>
        <button type="button" class="preset ${p3?'active':''}" onclick="send({action:'preset',name:'1440p120'})">
          <div class="preset-name">${ICONS.spark} 1440p · 120 Hz</div>
          <div class="preset-desc">Native 2× · Balanced</div>
        </button>
        <button type="button" class="preset ${p4?'active':''}" onclick="send({action:'preset',name:'4k60Native'})">
          <div class="preset-name">${ICONS.diamond} 4K · 60 Hz</div>
          <div class="preset-desc">Native 3× · Ultra Sharp</div>
        </button>
      </div>

      <div class="pane-header"><div class="pane-title">Graphics &amp; Engine</div></div>
      <div class="card">
        <div class="row">
          <div class="row-title">Resolution</div>
          ${seg('res', st.res, ['720p', '1080p', '1440p', '4K'], lk.res)}
        </div>
        <div class="row">
          <div><div class="row-title">Apple MetalFX <span style="font-size:10px;font-weight:600;color:var(--warn);margin-left:4px;text-transform:uppercase;letter-spacing:0.05em;">Experimental</span></div><div class="row-sub">${mfxSub}</div></div>
          ${sw('metalfx', mfxActive, lk.metalfx || is720)}
        </div>
        <div class="row">
          <div><div class="row-title">Frame Rate Target</div>${fpsSub ? `<div class="row-sub">${fpsSub}</div>` : ''}</div>
          ${seg('fps', st.fps, fpsOpts, lk.fps, fpsDisabled)}
        </div>
        <div class="row">
          <div><div class="row-title">Anti-Aliasing</div><div class="row-sub">${aaSub}</div></div>
          ${seg('metalAa', activeMetalAa, ['Off', 'FXAA', '2x MSAA', '4x MSAA'], lk.msaa || lk.metalFxaa, aaDisabled)}
        </div>
        <div class="row">
          <div class="row-title">Shadow Scale</div>
          ${seg('shadowScale', st.shadowScale, ['Auto', '1x', '2x', '3x'], lk.shadowScale)}
        </div>
        <div class="row">
          <div><div class="row-title">Lighting Quality</div><div class="row-sub">${lightSub}</div></div>
          ${seg('lightingQuality', lightMode, ['Balanced', 'Full'], lk.metalHalfResLights)}
        </div>
        <div class="row">
          <div class="row-title">Anisotropic Filtering</div>
          ${seg('anisotropy', anisoLabel, ['Off', '2x', '4x', '8x', '16x'], lk.anisotropy)}
        </div>
        <div class="row">
          <div><div class="row-title">CAS Sharpening</div><div class="row-sub">Contrast Adaptive Sharpening (0% = Off)</div></div>
          <div class="slider-wrap ${lk.casSharpness?'disabled':''}"><input type="range" class="slider" min="0" max="100" step="5" value="${st.casSharpness}" oninput="document.getElementById('casVal').textContent=this.value==0?'Off':this.value+'%'" onchange="setField('casSharpness',Number(this.value))" /><span class="slider-val" id="casVal">${st.casSharpness===0?'Off':st.casSharpness+'%'}</span></div>
        </div>
      </div>

      <div class="pane-header"><div class="pane-title">Display &amp; Audio</div></div>
      <div class="card" style="margin-bottom:0">
        <div class="row">
          <div class="row-title">Fullscreen</div>
          ${sw('fullscreen', st.fullscreen, lk.fullscreen)}
        </div>
        <div class="row">
          <div class="row-title">VSync</div>
          ${sw('vsync', st.vsync, lk.vsync)}
        </div>
        <div class="row">
          <div class="row-title">Metal Performance HUD</div>
          ${sw('hud', st.hud, lk.hud)}
        </div>
        <div class="row">
          <div class="row-title">Mute Audio</div>
          ${sw('mute', st.mute, lk.mute)}
        </div>
      </div>`;
  }
  c.scrollTop = prevScroll;

  const fm = document.getElementById('footerMeta');
  if (st.error) {
    fm.className = 'footer-meta err';
    fm.textContent = st.error;
  } else if (st.warmingCache) {
    fm.className = 'footer-meta';
    fm.innerHTML = `<span>Warming shader cache…</span> · Preparing Metal pipelines for smooth gameplay`;
  } else {
    fm.className = 'footer-meta';
    const resTag = st.metalfx && st.res !== '720p' ? `${esc(st.res)} MetalFX` : esc(st.res);
    const fpsTag = st.fps === 'Uncapped' ? 'Uncapped' : `${esc(st.fps)} Hz`;
    fm.innerHTML = `<span>${resTag}</span> · ${fpsTag} · ${esc(st.metalAa || '2x MSAA')} · HUD ${st.hud?'On':'Off'}`;
  }
  document.getElementById('btnReset').disabled = st.busy;
  document.getElementById('btnPlay').disabled = !st.canPlay;
  document.getElementById('btnPlayLabel').textContent = st.warmingCache ? 'Warming Cache…' : (st.busy ? 'Checking...' : 'Launch Game');
}

window.__updateState = function(next) {
  st = next;
  render();
};

render();
send({ action: 'ready' });
</script>
</body>
</html>)HTML"
