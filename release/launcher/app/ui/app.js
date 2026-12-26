// Launcher pages.
// The launcher (C#) does all detection, file reading and writing; this page asks for
// it through window.chrome.webview.postMessage and draws the result.
//
// URL hash keeps the page and tab across reloads:  #s=games|coop|settings|changelog|about&tab=...
// Preview only (screenshots of each layout): &only=kr1,krf shows just those games, &only=none none,
// &preview=launch shows the launch card mid-way without starting anything; &preview=rally the
// One Kingdom card from step L4, reading progress only (nothing is written or started).
(function () {
  "use strict";

  const L = window.LAUNCHER_DATA;
  const STAGE_W = 1280, STAGE_H = 720;
  // Set by fit(): the window's room beside / above the stage (stage pixels, each side) and the
  // background's scale over the stage's, so the background covers the whole window.
  let BX = 0, BY = 0, cov = 1;
  // A point on the background (stage pixels, as drawn at cov 1) where the background puts it now.
  const onBg = (x, y) => [STAGE_W / 2 + (x - STAGE_W / 2) * cov, STAGE_H / 2 + (y - STAGE_H / 2) * cov];
  const TOAST_MS = 3200;

  const S = {
    s: "games", tab: "display", modal: null,
    state: null,                      // last scan from the launcher
    scanning: true, error: null,
    settingsGame: null, settings: null, settingsInfo: null, dirty: new Set(),
    modes: null, howOpen: false, toast: null,
    mods: {}, modBusy: null, modStep: null, modError: null, modNote: null,   // co-op install state per game
    sel: null,                        // the game a launch preview shows
    home: null,                       // what Home shows: "rally" or a game (homePick)
    only: null,                       // preview filter from the hash, or null
    updates: null, changelog: null, checking: false,   // update check and changelog from the launcher
    updAsk: false, updBusy: false, updError: null,     // Update: confirm line, download running, last error
    updNote: null, suSeen: false, reapplying: false,   // what the last update did (from the launcher's flags)
    launch: null,                     // the launch card while Play runs its real steps
    preview: null,                    // "launch": show the card without running anything (screenshots)
    prog: null,                       // co-op progress per game, whole numbers only, or null
  };
  let drawnScreen = null;             // a screen slides in only when it changes, not on every redraw
  // Home's co-op progress (askProgress): when it was last asked, whether it is due, a wait.
  const PROGRESS_EVERY_MS = 2000, PROGRESS_GAMES = ["kr1", "krf", "kro"];
  let progressAt = -Infinity, progressWant = true, progressTimer = null;
  let toastTimer = null;

  // ---------- bridge to the launcher ----------
  const host = window.chrome && window.chrome.webview;
  let nextId = 1;
  const pending = new Map();
  if (host) {
    host.addEventListener("message", e => {
      const m = e.data;
      if (m && m.win) { document.body.classList.toggle("maxed", !!m.win.max); return; }   // the window's state
      if (m && m.world && m.id === undefined) { worldPush(m.world); return; }   // the world map build ended
      if (!m || !pending.has(m.id)) return;
      const p = pending.get(m.id);
      pending.delete(m.id);
      m.ok ? p.resolve(m.result) : p.reject(new Error(m.error || "failed"));
    });
  }
  function call(cmd, args) {
    if (!host) return Promise.reject(new Error("Open this page from the launcher."));
    const id = nextId++;
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      host.postMessage({ id, cmd, args: args || {} });
    });
  }

  // ---------- hash state ----------
  function readHash() {
    const p = new URLSearchParams(location.hash.replace(/^#/, ""));
    if (["games", "coop", "settings", "changelog", "about"].includes(p.get("s"))) S.s = p.get("s");
    if (p.has("tab")) S.tab = p.get("tab");
    if (p.has("only")) S.only = p.get("only").split(",");
    if (["launch", "loading"].includes(p.get("preview"))) S.preview = p.get("preview");
    if (p.get("discord") === "1") S.previewDiscord = true;   // screenshots: the link as if set (it still opens nothing unset)
  }
  function writeHash() {
    const p = new URLSearchParams();
    p.set("s", S.s);
    if (S.s === "settings") p.set("tab", S.tab);
    if (S.only) p.set("only", S.only.join(","));
    if (S.preview) p.set("preview", S.preview);
    if (S.previewDiscord) p.set("discord", "1");
    history.replaceState(null, "", "#" + p.toString());
  }
  function go(patch) { Object.assign(S, patch); writeHash(); render(); }

  // ---------- helpers ----------
  const esc = s => String(s).replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const order = () => (S.state ? S.state.order : []);
  const G = k => S.state.games[k];
  const installed = k => !!(S.state && G(k) && G(k).installed) && (!S.only || S.only.includes(k));
  const hasArt = k => installed(k) && !!G(k).art;
  const found = () => order().filter(installed);
  const withArt = () => order().filter(hasArt);
  const chrome = () => withArt()[0];      // game whose panels and buttons the launcher wears
  const sel = () => (installed(S.sel) ? S.sel : installed("kr1") ? "kr1" : found()[0]);
  const frame = (game, id) => hasArt(game) && G(game).art.frames[id] && Object.assign({}, G(game).art.frames[id]);
  // ok | none | outdated | gameupd | test: the injector's --status when read, else what detection saw.
  // test: out of date, but a whole dev or newer build is in the game; One Kingdom
  // may start over it and Update still offers this launcher's version.
  const MOD_STATE = { installed: "ok", not_installed: "none", out_of_date: "outdated", game_updated: "gameupd" };
  // Per game; every found game is co-op ready (Frontiers and Origins host their own co-op).
  const coop = (k = "kr1") => {
    if (!installed(k) || !G(k).coopReady) return null;
    const m = S.mods[k];
    return m ? (m.state === "out_of_date" && m.testBuild === true ? "test" : MOD_STATE[m.state]) : G(k).coop;
  };
  const updatable = c => c === "outdated" || c === "test";
  const coopGames = () => found().filter(k => G(k).coopReady);
  // The games one click of Install, Update or Remove changes: every found game that needs it.
  const modTargets = a => coopGames().filter(k => a === "install" ? coop(k) === "none" : a === "update" ? updatable(coop(k)) : coop(k) === "ok" || updatable(coop(k)));
  const gameNames = ks => ks.length === 1 ? G(ks[0]).title : andList(ks.map(k => k === "kr1" ? G(k).title : SHORT(k)));
  const inst = () => (S.state && S.state.installer) || { available: false, reason: "", removeReady: false };
  // Why co-op can't change right now (as of the last scan; the launcher checks again on click), or "".
  // k: that game only; none: every found co-op game (one click changes them all).
  function modBlocked(k) {
    const i = inst();
    if (!i.available) return i.reason || "No co-op installer in this launcher";
    if (S.modBusy || S.updBusy) return "Busy";
    for (const g of (k ? [k] : coopGames()).filter(installed)) {
      if (G(g).running) return `Close ${G(g).title} first`;
      if (G(g).steamBusy) return `Steam is updating ${G(g).title}`;
    }
    return "";
  }
  // The one button that changes co-op in the game right now (Install or Update), or "".
  function modBtn(scale, o) {
    o = o || {};
    const c = coop();
    if (c !== "none" && !updatable(c)) return "";
    const act = c === "none" ? "install" : "update", why = modBlocked();
    return btn(c === "none" ? "Install" : "Update", "modask", Object.assign({ arg: act, scale, disabled: !!why, title: why }, o));
  }
  function modLine() {
    if (S.modBusy) return `<div class="section-note ink">${esc({ install: "Installing", update: "Updating", remove: "Removing" }[S.modBusy])} co-op… keep the game closed.</div>`;
    if (S.modError) return `<div class="section-note ink warn-note">${esc(S.modError)}</div>`;
    if (S.modNote) return `<div class="section-note ink">${esc(S.modNote)}</div>`;
    return "";
  }

  // One frame of a game's atlas, drawn at `scale`, keeping the frame's untrimmed size.
  function spr(game, id, scale, cls, trimmed) {
    const f = frame(game, id);
    if (!f) return "";
    if (trimmed) f.tl = f.tt = 0, f.fw = f.w, f.fh = f.h;
    const st = `left:${f.tl * scale}px;top:${f.tt * scale}px;width:${f.w * scale}px;height:${f.h * scale}px;` +
      `background-image:url('${esc(f.img)}');background-size:${f.pw * scale}px ${f.ph * scale}px;` +
      `background-position:-${f.x * scale}px -${f.y * scale}px`;
    return `<span class="spr ${cls || ""}" style="width:${f.fw * scale}px;height:${f.fh * scale}px"><span style="${st}"></span></span>`;
  }
  const size = (game, id, scale) => { const f = frame(game, id); return f ? [f.fw * scale, f.fh * scale] : [0, 0]; };

  function btn(label, act, o) {
    o = o || {};
    const game = o.game && hasArt(o.game) ? o.game : chrome(), sc = o.scale || 0.8;
    const [w, h] = size(game, "button", sc);
    return `<button class="gbtn ${o.cls || ""} ${o.active ? "active" : ""}" style="width:${w}px;height:${h}px"` +
      ` data-act="${act}" data-arg="${esc(o.arg || "")}" ${o.disabled ? "disabled" : ""} title="${esc(o.title || "")}"${o.attrs ? " " + o.attrs : ""}>` +
      spr(game, "button", sc, "n") + spr(game, "button_hover", sc, "h") +
      `<span class="label"><span>${esc(label)}</span></span></button>`;
  }
  // A game button's art has a fixed width, so a label too long for it steps down in size
  // instead of running off the button.
  const LABEL_PAD = 0.14, LABEL_FS_MIN = 9;
  function fitLabels(root) {
    root.querySelectorAll(".gbtn .label > span").forEach(t => {
      const box = t.parentNode, room = box.clientWidth * (1 - 2 * LABEL_PAD);
      if (t.offsetWidth <= room) return;
      let fs = parseFloat(getComputedStyle(box).fontSize);
      while (fs > LABEL_FS_MIN && t.offsetWidth > room) { fs -= 0.5; box.style.fontSize = fs + "px"; }
    });
  }
  // Where content may go on the games' panels, in the frame's own pixels [left, top, right, bottom]
  // inside the border and below the title plaque's points, measured on the KR1,
  // Frontiers and Origins art (Origins has the biggest plaque and vine borders). The bottom
  // inset keeps a button row about 14 px above the inner edge of the bottom border (frame y
  // 537 on KR1, 540 on Origins, of 570; the dialog's 346 of 370).
  const PANEL_IN = [72, 128, 72, 56], PANEL_WIDE_IN = [64, 130, 64, 24];
  const inset = (r, sc) => `left:${r[0] * sc}px;top:${r[1] * sc}px;right:${r[2] * sc}px;bottom:${r[3] * sc}px`;
  function panel(id, scale, cls, inner, style, game) {
    game = game || chrome();
    const [w, h] = size(game, id, scale);
    return `<div class="panelbox ${cls || ""}" style="width:${w}px;height:${h}px;${style || ""}">` +
      spr(game, id, scale) + inner + `</div>`;
  }
  function combo(key, options, value, scale) {
    const g = chrome(), sc = scale || 1.25;
    const opts = options.map(([v, l]) => `<option value="${esc(v)}" ${String(v) === String(value) ? "selected" : ""}>${esc(l)}</option>`).join("");
    return `<span class="over">${spr(g, "combo", sc)}<select data-set="${key}" aria-label="${esc(key)}">${opts}</select></span>`;
  }
  function slider(key, value) {
    const g = chrome(), sc = 0.78;
    const [bw, bh] = size(g, "slider_bg", sc), [fw, fh] = size(g, "slider_fill", sc);
    const left = (bw - fw) / 2, top = (bh - fh) / 2;
    return `<span class="slider" style="width:${bw}px;height:${bh}px">${spr(g, "slider_bg", sc)}` +
      `<span class="fillclip" data-fill="${key}" style="left:${left}px;top:${top}px;width:${fw * value}px;height:${fh}px">${spr(g, "slider_fill", sc)}</span>` +
      `<input type="range" min="0" max="100" value="${Math.round(value * 100)}" data-range="${key}" data-full="${fw}" aria-label="${key}"></span>` +
      `<span class="pct ink" data-pct="${key}">${Math.round(value * 100)}%</span>`;
  }
  const onoff = () => [[true, "On"], [false, "Off"]];

  function toast(text) {
    S.toast = text;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { S.toast = null; render(); }, TOAST_MS);
    render();
  }
  const fail = e => toast(e && e.message ? e.message : String(e));

  // ---------- background: one world, the installed games' maps blended ----------
  // Overlapping panels whose edges fade into each other (CSS masks), so the maps read as one
  // land; the shading sits over them, under the UI. Built once per set of games, so picking a
  // single campaign only dims the other panels. [left, width, art anchor across] per panel.
  const WORLD = { 1: [[0, 1280, 0.5]], 2: [[0, 760, 0.5], [620, 660, 0.5]], 3: [[0, 790, 0.7], [640, 440, 0.5], [960, 320, 0.5]] };
  // Home is the in-game world map itself, the
  // 3396 x 3396 square the launcher composes from this PC's own games (world\home, never shipped):
  // world.overview (1440 x 1440) and world.full (1:1), never cropped, slid or added to. owned: the
  // games in that picture; the others are misted. Until it exists, the panels above.
  const worldInfo = () => S.state && S.state.world;
  const worldOwned = g => { const w = worldInfo(); return !!(w && w.owned && w.owned[g] === true) && installed(g); };
  const worldOv = () => {
    const w = worldInfo();
    return w && typeof w.overview === "string" && w.overview && !worldBad.has(w.overview) && order().some(worldOwned) ? w.overview : "";
  };
  const worldFull = () => { const w = worldInfo(); return w && typeof w.full === "string" ? w.full : ""; };
  // A picture that fails to load (missing, damaged, refused) is never shown again this session:
  // Home falls back to the panels, the status line as it is.
  const worldBad = new Set();
  function watchWorldImg() {
    const img = document.querySelector("#bgroot .w-ov");
    if (!img) return;
    const bad = () => { if (!worldBad.has(img.dataset.src)) { worldBad.add(img.dataset.src); render(); } };
    img.addEventListener("error", bad);
    if (img.complete && img.naturalWidth === 0) bad();
  }
  // The launcher's push when the world map build ends (the same object as the scan's world);
  // gen orders a push and a scan answer that cross, so the newest wins.
  let worldLatest = null;
  function worldPush(w) {
    if (!w || typeof w !== "object") return;
    if (!worldLatest || (w.gen | 0) >= (worldLatest.gen | 0)) worldLatest = w;
    if (S.state && (!S.state.world || (w.gen | 0) >= (S.state.world.gen | 0))) { S.state.world = w; render(); }
  }
  const worldBuilding = () => !!(S.state && S.state.world && S.state.world.building === true) && withArt().length === 3;
  // The square in canvas units (c, 0..3396; layout.json: KR1 (462, 0), Frontiers (1476, 660) over
  // KR1, Origins (0, 2316), each 1920 x 1080). .w-img is that square, placed on the stage by
  // matrix(s, 0, 0, s, tx, ty) (stage = t + s * c). The overview at 16:9: s = 1280 / 3396, the
  // square's width exactly spans the stage, c y 740..2650 shown (ty -278.916).
  const W_SIDE = 3396, W_S0 = 1280 / 3396, W_C0 = [1698, 740 + 955.125];
  // Each game's 1920 x 1080 rectangle's centre; at s 2/3 it fills a 16:9 stage exactly.
  const W_GAME = { kr1: [1422, 540], krf: [2436, 1200], kro: [960, 2856] }, W_GAME_S = 2 / 3;
  // Each pin's point on its land (its pill's middle), pixel-checked on the world-native map: KR1 on the
  // Linirea coast east of the farms, Frontiers in the jungle by the river, Origins on its north
  // coast (a side pin between the cards and the foot).
  const W_LAND = { kr1: [1247, 860], krf: [2891.9, 1429.4], kro: [902.1, 2498] };
  // The side pin's pill top: under the cards (bottom 624, gap 12), its bottom over the foot (694).
  const W_KRO_TOP = [636, 644];
  // The road's control points (c), so it follows the map.
  const W_ROAD = [[1698, 1004.9], [2547, 1111], [2944.9, 2145.7], [1698, 2421.7]];
  const W_FLY_IN = 900, W_FLY_OUT = 800, W_HOP = 1000, W_KEYS = 16;
  // The window's room past the stage on each side (fit(): BX, BY, one window pixel included).
  const wRoomX = () => STAGE_W + 2 * BX, wRoomY = () => STAGE_H + 2 * BY;
  const mOf = (s, c) => ({ s, tx: 640 - s * c[0], ty: 360 - s * c[1] });
  const cOf = m => [(640 - m.tx) / m.s, (360 - m.ty) / m.s];
  const onWorld = (m, c) => [m.tx + m.s * c[0], m.ty + m.s * c[1]];
  const mStr = m => `matrix(${m.s}, 0, 0, ${m.s}, ${m.tx}, ${m.ty})`;
  // The overview in any window: scaled up only as much as the width needs (a taller window shows
  // more of the square's own art above and below), the KR1 pin's top 16 or more under the window's
  // top and the Origins pin's bottom at 690 or less; a window too wide for both keeps KR1 (edge:
  // the Origins pin then sits over the bay with a chevron). Never a bare window pixel.
  function overviewM() {
    const s = W_S0 * Math.max(1, wRoomX() / STAGE_W), tx = 640 - s * W_C0[0];
    const lo = 39 - W_LAND.kr1[1] * s, hi = 667 - W_LAND.kro[1] * s, edge = lo > hi;
    let ty = edge ? lo : Math.min(hi, Math.max(lo, 360 - s * W_C0[1]));
    ty = Math.min(-BY, Math.max(STAGE_H + BY - W_SIDE * s, ty));
    return { s, tx, ty, edge };
  }
  // A centre kept where the square still covers the window at scale s.
  function clampC(s, c) {
    const hx = (640 + BX) / s, hy = (360 + BY) / s;
    return [hx * 2 >= W_SIDE ? W_SIDE / 2 : Math.min(W_SIDE - hx, Math.max(hx, c[0])), hy * 2 >= W_SIDE ? W_SIDE / 2 : Math.min(W_SIDE - hy, Math.max(hy, c[1]))];
  }
  // A game's view: its 1920 x 1080 rectangle cover-fit to the window, on the merged map (no
  // per-game picture swaps in, so Hammerhold keeps one size in every view).
  function gameM(g) {
    const s = W_GAME_S * Math.max(wRoomX() / STAGE_W, wRoomY() / STAGE_H);
    return mOf(s, clampC(s, W_GAME[g]));
  }
  const viewM = v => v === "overview" ? overviewM() : gameM(v);
  const easeIO = t => t < .5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;
  // 17 keyframes (16 steps), easeInOutCubic baked in, linear between: the scale is geometric, the
  // centre a straight line, clamped to the square. A hop from game to game pulls out to the
  // overview's scale at mid-flight. Linear steps between covering matrices still cover.
  function flight(a, b, hop) {
    const ca = cOf(a), cb = cOf(b), so = overviewM().s, out = [];
    for (let i = 0; i <= W_KEYS; i++) {
      const e = easeIO(i / W_KEYS);
      const s = a.s * Math.pow(b.s / a.s, e) * (hop ? Math.pow(so / Math.min(a.s, b.s), Math.sin(Math.PI * e)) : 1);
      out.push({ transform: mStr(mOf(s, clampC(s, [ca[0] + (cb[0] - ca[0]) * e, ca[1] + (cb[1] - ca[1]) * e]))) });
    }
    return out;
  }
  // The missing games' coast: opaque, self-painted (no game art, nothing
  // fetched). Each missing region (its games' rectangles, minus any owned one) is pushed outward by a seeded
  // offset (coast knots + value noise), 16 c or more past its rectangle, so no straight edge is left; where it
  // meets an owned game it bites 12-100 c into that game's border instead.
  const WC_KN = {
    K1R: [[0, 120], [180, 200], [400, 90], [560, 110], [660, 90]],
    // K1B from c x 1020 east only (K1N west of it), its bay bump at x 1180 hugs the open bay
    K1B: [[900, 110], [1020, 36], [1180, 48], [1290, 120], [1380, 80], [1476, 60]],
    FT: [[2382, 90], [2520, 130], [2700, 60], [2880, 40], [3050, 150], [3250, 90], [3396, 120]],
    // FB west of c x 1850 only (FS east of it); it and FL's south hug the open bay
    FB: [[1476, 48], [1600, 60], [1720, 34], [1850, 52]],
    FL: [[1080, 60], [1200, 70], [1290, 40], [1400, 56], [1500, 44], [1620, 60], [1740, 48]],
    // Origins' coast hugs its rectangle (16..72 c past it, sea-hug type "S")
    OT: [[0, 40], [160, 24], [330, 52], [520, 30], [700, 20], [880, 44], [1060, 26], [1240, 56], [1400, 30], [1560, 22], [1720, 48], [1840, 30], [1920, 44]],
    // Below c y ~2470 the world fill's own rocky land runs east of Origins (to c x ~2420);
    // the coast swings out over it there (knots past 72 c: base + 30 at most), the open sea north stays tight
    OR: [[2316, 44], [2380, 24], [2430, 26], [2470, 160], [2530, 175], [2590, 350], [2660, 490], [2760, 480], [2830, 520],
      [2900, 470], [2960, 500], [3020, 470], [3080, 530], [3180, 560], [3260, 490], [3340, 520], [3396, 520]],
    // The world fill's own land below KR1 (the west peninsula and the walled harbor, c x 0..~870,
    // to c y ~2005) and below Frontiers (mesa, beach, delta and the twin jungle temples, to c y ~2316 at the
    // east edge). Measured on world_fill_v5.png: per knot the land's furthest reach within 24 c, past the
    // edge, + 34 c (sea-hug type "S": its noise stays within 29.25 c), so the coast stops at the sea.
    // KR1: K1W its south coast and the harbor (an edge along y 1700, by x).
    // The bay cuts west under KR1's rectangle, so the coast follows it
    // in three edges (+ 30 c, within 12 c, 30 c or more so the noise never clamps flat): K1N the rectangle's fake edge
    // west to x 460 (KR1's corner is 462), K1C the cove's west side (down x 460 to y 1250, by y), K1H the headland's
    // north shore (along y 1250 east to x 760, by x), K1E its east coast, the notch at y ~1470 and the harbor (down
    // x 760 to y 1700, by y).
    K1N: [[460, 24], [530, 42], [590, 32], [650, 50], [720, 36], [790, 54], [880, 40], [960, 52], [1020, 36]],
    K1C: [[1080, 24], [1165, 40], [1250, 24]],
    K1H: [[460, 29], [480, 29], [500, 34], [520, 40], [540, 50], [560, 61], [580, 67], [600, 74], [620, 77], [640, 78], [660, 78],
      [680, 76], [700, 70], [720, 64], [740, 46], [760, 30]],
    // (K1E: the headland's and the harbor's straight shores swell into round capes, never under the land + 30 c)
    K1E: [[1250, 30], [1270, 34], [1290, 62], [1310, 92], [1335, 116], [1360, 134], [1385, 122], [1410, 98], [1430, 74], [1450, 44],
      [1470, 30], [1490, 68], [1510, 122], [1530, 146], [1560, 168], [1590, 152], [1610, 130], [1630, 116], [1650, 98], [1670, 112],
      [1690, 126], [1700, 124]],
    K1W: [[0, 338], [40, 340], [80, 340], [120, 324], [160, 319], [200, 286], [240, 290], [280, 294], [320, 299], [360, 299],
      [400, 298], [440, 287], [480, 260], [520, 247], [560, 247], [600, 177], [640, 126], [680, 170], [720, 174], [760, 127]],
    FS: [[1850, 178], [1890, 190], [1930, 199], [1970, 311], [2010, 313], [2050, 319], [2090, 351], [2130, 366], [2170, 366],
      [2210, 404], [2250, 413], [2290, 413], [2330, 402], [2370, 355], [2410, 325], [2450, 314], [2490, 333], [2530, 335],
      [2570, 354], [2610, 374], [2650, 375], [2690, 368], [2730, 333], [2770, 353], [2810, 412], [2850, 431], [2890, 458],
      [2930, 513], [2970, 533], [3010, 545], [3050, 540], [3090, 533], [3130, 502], [3170, 407], [3210, 459], [3250, 485],
      [3290, 501], [3330, 605], [3370, 610], [3396, 610]],
  };
  // Frontiers' two islets sit off its south coast, out in the open sea
  const WC_ISLE = { kr1: [[1080, 1380, 30]], krf: [[2560, 2260, 40], [1700, 1930, 30]], kro: [] };
  const WC_CLOUD = { kro: [[700, 2700, 520, 260], [1450, 3000, 420, 220]], kr1: [[900, 500, 500, 240], [1700, 300, 420, 200]],
    krf: [[2700, 1100, 520, 250], [3100, 1500, 420, 200]], u: [[900, 500, 500, 240], [2700, 1100, 520, 250]] };
  const WC_SEED = { kr1: 701, krf: 702, kro: 703 };
  function wcRegions(own) {
    const out = [];
    if (!own.kro) out.push(["kro", ["kro"], [[0, 2316, "S", "OT"], [1920, 2316, "S", "OR"], [1920, 3396, "W", ""], [0, 3396, "W", ""]]]);
    // KR1's region runs to the world's west edge and down its peninsula (K1N, K1C, K1H, K1E, K1W west of
    // c x 1020); Frontiers' bottom follows its south land (FS) east of c x 1850
    const k1w = [[1476, 1080, "F", "K1B"], [1020, 1080, "S", "K1N"], [460, 1080, "S", "K1C"], [460, 1250, "S", "K1H"], [760, 1250, "S", "K1E"],
      [760, 1700, "S", "K1W"], [0, 1700, "W", ""]];
    if (!own.kr1 && !own.krf) out.push(["kr1", ["kr1", "krf"], [[0, 0, "W", ""], [2382, 0, "F", "K1R"], [2382, 660, "F", "FT"], [3396, 660, "W", ""],
      [3396, 1740, "S", "FS"], [1850, 1740, "F", "FB"], [1476, 1740, "F", "FL"], ...k1w]]);
    else if (!own.kr1) out.push(["kr1", ["kr1"], [[0, 0, "W", ""], [2382, 0, "F", "K1R"], [2382, 660, "B", ""], [1476, 660, "B", ""], ...k1w]]);
    else if (!own.krf) out.push(["krf", ["krf"], [[2382, 660, "F", "FT"], [3396, 660, "W", ""], [3396, 1740, "S", "FS"], [1850, 1740, "F", "FB"],
      [1476, 1740, "F", "FL"], [1476, 1080, "B", ""], [2382, 1080, "B", ""]]]);
    return out;
  }
  function wcHash(i, k) {
    let x = (Math.imul(i, 374761393) + Math.imul(k, 668265263)) | 0;
    x = Math.imul(x ^ (x >>> 13), 1274126177);
    x ^= x >>> 16;
    return (x >>> 0) / 4294967296;
  }
  function wcNoise(s, lam, k) {
    const f0 = s / lam, i = Math.floor(f0), f = f0 - i, a = 2 * wcHash(i, k) - 1, b = 2 * wcHash(i + 1, k) - 1;
    return a + (b - a) * f * f * (3 - 2 * f);
  }
  // A coast edge's knot offset at coordinate c: cubic Hermite with Catmull-Rom tangents.
  function wcBase(type, kn, c) {
    if (type === "W") return 320;
    if (type === "B") return 48;
    const k = WC_KN[kn], n = k.length;
    if (c <= k[0][0]) return k[0][1];
    for (let i = 0; i < n - 1; i++) {
      const [c0, d0] = k[i], [c1, d1] = k[i + 1];
      if (c > c1) continue;
      const m0 = i > 0 ? (d1 - k[i - 1][1]) / (c1 - k[i - 1][0]) : (d1 - d0) / (c1 - c0);
      const m1 = i + 2 < n ? (k[i + 2][1] - d0) / (k[i + 2][0] - c0) : (d1 - d0) / (c1 - c0);
      const h = c1 - c0, t = (c - c0) / h, t2 = t * t, t3 = t2 * t;
      return (2 * t3 - 3 * t2 + 1) * d0 + (t3 - 2 * t2 + t) * h * m0 + (-2 * t3 + 3 * t2) * d1 + (t3 - t2) * h * m1;
    }
    return k[n - 1][1];
  }
  function wcD(type, base, s, K) {
    if (type === "W") return 320;
    if (type === "B") return Math.min(100, Math.max(12, 48 + 28 * wcNoise(s, 160, K + 4) + 14 * wcNoise(s, 60, K + 5) + 7 * wcNoise(s, 22, K + 6) + 4 * wcNoise(s, 9, K + 7)));
    if (type === "S") return Math.min(base > 72 ? base + 30 : 72, Math.max(16, base + .45 * (34 * wcNoise(s, 150, K + 1) + 18 * wcNoise(s, 55, K + 2) + 9 * wcNoise(s, 22, K + 3) + 4 * wcNoise(s, 9, K + 6))));
    const m = Math.min(1, Math.max(.45, base / 110));
    return Math.max(16, base + m * (34 * wcNoise(s, 150, K + 1) + 18 * wcNoise(s, 55, K + 2) + 9 * wcNoise(s, 22, K + 3) + 4 * wcNoise(s, 9, K + 6)));
  }
  function wcCoast(verts, seed) {
    const K = seed * 8, n = verts.length, pts = [], E = [];
    for (let i = 0; i < n; i++) {
      const [ax, ay, type, kn] = verts[i], [bx, by] = verts[(i + 1) % n], L = Math.hypot(bx - ax, by - ay), ux = (bx - ax) / L, uy = (by - ay) / L;
      E.push({ ax, ay, bx, by, type, kn, L, ux, uy, nx: uy, ny: -ux, h: Math.abs(uy) < 1e-9 });
    }
    // cav[i]: a left turn on screen (a concave corner) where edge i-1 ends and edge i starts
    const cav = E.map((q, i) => { const p = E[(i + n - 1) % n]; return p.ux * q.uy - p.uy * q.ux < 0; });
    // "S" has a tight fillet (KR1's bay cove, its only concave "S" corners: FS, OT and OR have none)
    const dc = t => t === "F" ? 90 : t === "S" ? 24 : 48, rr = t => t === "F" ? 90 : t === "S" ? 24 : 60;
    const win = t => t === "F" ? 120 : t === "S" ? 40 : 80;
    let s = 0;
    for (let i = 0; i < n; i++) {
      const e = E[i], q = E[(i + 1) % n], cEnd = cav[(i + 1) % n], trim = dc(e.type) + rr(e.type);
      const step = e.type === "F" || e.type === "S" ? 6 : e.type === "B" ? 12 : 200;
      const t0 = cav[i] ? trim : 0, t1 = cEnd ? e.L - trim : e.L, cnt = Math.max(1, Math.ceil((t1 - t0) / step));
      for (let j = 0; j <= cnt; j++) {
        const t = t0 + (t1 - t0) * j / cnt, px = e.ax + e.ux * t, py = e.ay + e.uy * t;
        let d = wcD(e.type, wcBase(e.type, e.kn, e.h ? px : py), s + t, K);
        for (const [end, dist] of [[cav[i], t], [cEnd, e.L - t]]) {
          if (!end) continue;
          const w = Math.min(1, Math.max(0, (dist - trim) / win(e.type)));
          d = dc(e.type) + (d - dc(e.type)) * w * w * (3 - 2 * w);
        }
        pts.push([px + e.nx * d, py + e.ny * d]);
      }
      s += e.L;
      if (e.ux === q.ux && e.uy === q.uy) {
        // A straight joint (one side split into two coasts, K1B | K1N, FS | FB): no corner, the next coast starts here
      } else if (cEnd) {   // concave corner: a fillet of radius R tangent to both offset lines
        const D = dc(e.type), R = rr(e.type), Qx = e.bx + (D + R) * (e.nx + q.nx), Qy = e.by + (D + R) * (e.ny + q.ny), a0 = Math.atan2(-e.ny, -e.nx);
        for (let k = 1; k < 15; k++) { const a = a0 - Math.PI / 2 * k / 15; pts.push([Qx + R * Math.cos(a), Qy + R * Math.sin(a)]); }
        s += R * Math.PI / 2;
      } else {      // convex corner: an arc whose radius eases between the two edges' knots (noisy between two coasts)
        const b0 = wcBase(e.type, e.kn, e.h ? e.bx : e.by), b1 = wcBase(q.type, q.kn, q.h ? q.ax : q.ay);
        const a0 = Math.atan2(e.ny, e.nx), arc = (b0 + b1) / 2 * Math.PI / 2;
        for (let k = 1; k < 15; k++) {
          const f = k / 15, b = b0 + (b1 - b0) * f, r = (e.type === "F" || e.type === "S") && q.type === e.type ? wcD(e.type, b, s + arc * f, K) : b, a = a0 + Math.PI / 2 * f;
          pts.push([e.bx + r * Math.cos(a), e.by + r * Math.sin(a)]);
        }
        s += arc;
      }
    }
    return pts;
  }
  function wcIsle(cx, cy, r, K) {
    const pts = [];
    for (let k = 0; k < 36; k++) {
      const a = 2 * Math.PI * k / 36, f = 1 + .22 * wcNoise(a * r, .9 * r, K) + .08 * wcNoise(a * r, .3 * r, K + 1);
      pts.push([cx + r * f * Math.cos(a), cy + r * f * Math.sin(a)]);
    }
    return pts;
  }
  const wcPath = pts => "M" + pts.map(p => p[0].toFixed(1) + " " + p[1].toFixed(1)).join("L") + "Z";
  // Each missing region's coast, computed once per render for the mist and the cloud layer.
  const wcShapes = own => wcRegions(own).map(([g, games, verts]) => { const pts = wcCoast(verts, WC_SEED[g]); return { g, games, pts, main: wcPath(pts) }; });
  // sky: the real clouds are drawn (skyHtml), so the old haze ellipses are left out (one cloud system).
  function mistSvg(regs, sky) {
    if (!regs.length) return "";
    const defs = [
      `<linearGradient id="wm-land" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="${W_SIDE}"><stop offset="0" stop-color="#626a7a"/><stop offset=".5" stop-color="#565e6e"/><stop offset="1" stop-color="#4a5160"/></linearGradient>`,
      `<pattern id="wm-h" width="16" height="16" patternUnits="userSpaceOnUse" patternTransform="rotate(45)"><rect width="8" height="16" fill="#fff" fill-opacity=".035"/></pattern>`,
      `<radialGradient id="wm-c"><stop offset="0" stop-color="#fff"/><stop offset="1" stop-color="#fff" stop-opacity="0"/></radialGradient>`];
    const ring = (d, wd, paint, op) => `<path d="${d}" fill="none" stroke="${paint}" stroke-width="${wd}" stroke-linejoin="round"${op ? ` stroke-opacity="${op}"` : ""}/>`;
    const body = regs.map(({ g, games, pts, main }) => {
      const seed = WC_SEED[g];
      const isles = games.flatMap(x => WC_ISLE[x]).map(([x, y, r], j) => wcPath(wcIsle(x, y, r, seed * 8 + 16 + 2 * j))).join("");
      const all = main + isles, xs = pts.map(p => p[0]), ys = pts.map(p => p[1]);
      const x0 = Math.min(...xs) - 220, y0 = Math.min(...ys) - 220, w = Math.max(...xs) + 220 - x0, h = Math.max(...ys) + 220 - y0;
      // Origins' fog rim is narrower, so the pale band doesn't undo the tight coast
      const fog = g === "kro" ? [48, 8] : [80, 12];
      defs.push(`<clipPath id="wm-k-${g}"><path d="${main}"/></clipPath><clipPath id="wm-a-${g}"><path d="${all}"/></clipPath><clipPath id="wm-i-${g}"><path d="${isles}"/></clipPath>`,
        `<filter id="wm-f-${g}" filterUnits="userSpaceOnUse" x="${x0}" y="${y0}" width="${w}" height="${h}"><feGaussianBlur stdDeviation="${fog[1]}"/></filter>`);
      const cl = sky ? ["", ""] : WC_CLOUD[games.length > 1 ? "u" : g].map(([cx, cy, rx, ry]) => `<ellipse cx="${cx}" cy="${cy}" rx="${rx}" ry="${ry}" fill="url(#wm-c)"/>`);
      return `<g class="wm wm-${g}" data-g="${games.join(" ")}">` +
        `<path d="${all}" fill="none" stroke="#ced3da" stroke-opacity=".55" stroke-width="${fog[0]}" stroke-linejoin="round" filter="url(#wm-f-${g})"/>` +
        `<path d="${all}" fill="url(#wm-land)"/>` +
        `<g clip-path="url(#wm-k-${g})">${ring(main, 195, "#3a404d", ".6")}${ring(main, 189, "url(#wm-land)")}${ring(main, 111, "#3a404d")}${ring(main, 105, "url(#wm-land)")}${ring(main, 47, "#7f8797")}${ring(main, 41, "url(#wm-land)")}</g>` +
        `<g clip-path="url(#wm-i-${g})">${ring(isles, 17, "#7f8797")}${ring(isles, 11, "url(#wm-land)")}</g>` +
        `<g clip-path="url(#wm-a-${g})"><path d="${all}" fill="url(#wm-h)"/>${sky ? "" : `<g class="wm-c1" opacity=".10">${cl[0]}</g><g class="wm-c2" opacity=".06">${cl[1]}</g>`}${ring(all, 6, "#1b1f27")}</g></g>`;
    }).join("");
    return `<svg class="w-mist" width="${W_SIDE}" height="${W_SIDE}" viewBox="0 0 ${W_SIDE} ${W_SIDE}" aria-hidden="true"><defs>${defs.join("")}</defs>${body}</svg>`;
  }
  // The square: the overview under it, the 1:1 merged picture (world_full) over it once loaded, the mist over both.
  // The player's own games' map clouds (cut by the launcher into
  // art\world\clouds, never shipped), drifting left to right over each missing region only: each
  // region's layer is clipped to its coast, under every control, pointer-events none. Lanes are
  // fixed per region, every value seeded by wcHash, so shots repeat.
  // Lanes blanket the whole region, top
  // to bottom, in two depths (big, faint, slow puffs behind; smaller, brighter, faster ones between them).
  // A lane runs the coast's width at its height; its clouds share one speed and are evenly spaced, so the
  // drift never bunches them or opens a gap (and under reduced motion they sit evenly spread).
  const SKY_ROW = 170, SKY_DEPTH = [
    { s0: 1.05, s1: 1.3, gap: .95, a0: .3, a1: .45, v0: 13, v1: 17, dy: .3 },
    { s0: .6, s1: .8, gap: 1.6, a0: .4, a1: .6, v0: 22, v1: 30, dy: .8 }];
  const SKY_IDS = ["kr1", "krf", "kro_11", "kro_12"], SKY_MAX = 240;
  // world.clouds, checked: known ids in priority order, sizes in bounds, on the art host's clouds folder.
  function worldClouds() {
    const w = worldInfo(), l = w && Array.isArray(w.clouds) ? w.clouds : [];
    return l.filter(c => c && SKY_IDS.includes(c.id) && c.w >= 64 && c.w <= 512 && c.h >= 64 && c.h <= 512 && c.k > 0 &&
      typeof c.url === "string" && /^https:\/\/[^/]+\/world\/clouds\/cloud_(kr1|krf|kro_11|kro_12)\.png(\?k=[0-9a-f]{16})?$/.test(c.url));
  }
  // The coast's x span at height y (its outermost crossings), inside the world.
  function skySpan(pts, y) {
    let lo = Infinity, hi = -Infinity;
    for (let i = 0; i < pts.length; i++) {
      const [ax, ay] = pts[i], [bx, by] = pts[(i + 1) % pts.length];
      if ((ay <= y) !== (by <= y)) { const x = ax + (bx - ax) * (y - ay) / (by - ay); lo = Math.min(lo, x); hi = Math.max(hi, x); }
    }
    lo = Math.max(0, lo); hi = Math.min(W_SIDE, hi);
    return lo < hi ? [lo, hi] : null;
  }
  // Every cloud of a region: [frame, x0, x1, y, sx, s, alpha, duration s, phase 0..1].
  function skyLanes(g, pts, frames) {
    const out = [], ys = pts.map(p => p[1]), top = Math.max(0, Math.min(...ys)), bot = Math.min(W_SIDE, Math.max(...ys));
    const fw = frames.reduce((m, f) => Math.max(m, f.w), 0), fa = frames.reduce((m, f) => m + f.w, 0) / frames.length;
    let j = 0, lane = 0;
    SKY_DEPTH.forEach(D => {
      for (let ly = top + SKY_ROW * D.dy; ly < bot; ly += SKY_ROW, lane++) {
        const span = skySpan(pts, ly);
        if (!span) continue;
        const hl = n => wcHash(WC_SEED[g] * 64 + lane, 90 + n), s = D.s0 + (D.s1 - D.s0) * hl(1), sp = D.v0 + (D.v1 - D.v0) * hl(2);
        const P = span[1] - span[0] + fw * s, N = Math.max(1, Math.ceil(P / (D.gap * fa * s))), off = hl(3);
        for (let i = 0; i < N; i++, j++) {
          const h = n => wcHash(WC_SEED[g] * 16 + j, 40 + n), f = frames[(j + Math.floor(4 * h(1))) % frames.length];
          const mir = h(3) < .3, sx = mir ? -s : s, add = mir ? f.w * s : 0;
          out.push({ f, x0: span[0] - fw * s + add, x1: span[1] + add, y: ly + 30 * (2 * h(6) - 1) - f.h * s / 2, sx, s,
            o: Math.min(1, (D.a0 + (D.a1 - D.a0) * h(4)) * f.k), dur: P / sp, ph: ((i + .3 * (h(7) - .5)) / N + off + 1) % 1 });
        }
      }
    });
    return out;
  }
  const skyT = (c, x) => `translate3d(${x.toFixed(1)}px, ${c.y.toFixed(1)}px, 0) scale(${c.sx.toFixed(4)}, ${c.s.toFixed(4)})`;
  function skyHtml(regs, frames) {
    if (!frames.length) return "";
    let n = 0;
    return regs.map(({ g, games, pts, main }) => {
      const cl = skyLanes(g, pts, frames).filter(() => n++ < SKY_MAX);
      return `<div class="wm-sky wm-sky-${g} pre" data-g="${games.join(" ")}" aria-hidden="true" style="clip-path: path('${main}')">` + cl.map(c =>
        `<img class="wm-cl" src="${esc(c.f.url)}" alt="" draggable="false" decoding="async" width="${c.f.w}" height="${c.f.h}"` +
        ` data-x0="${c.x0.toFixed(1)}" data-x1="${c.x1.toFixed(1)}" data-y="${c.y.toFixed(1)}" data-sx="${c.sx.toFixed(4)}" data-s="${c.s.toFixed(4)}" data-dur="${c.dur.toFixed(3)}" data-ph="${c.ph.toFixed(4)}"` +
        ` style="--o: ${c.o.toFixed(3)}; transform: ${skyT(c, c.x0 + (c.x1 - c.x0) * c.ph)}">`).join("") + `</div>`;
    }).join("");
  }
  // After a rebuild: fade the layers in, and drift each cloud (Web Animations, transform only); reduced
  // motion: no animation, each cloud stays at its seeded place.
  function skyStart() {
    const layers = document.querySelectorAll("#bgroot .wm-sky");
    if (!layers.length) return;
    const reduce = wReduced();
    layers.forEach(l => l.querySelectorAll(".wm-cl").forEach(el => {
      if (reduce || !el.animate) return;
      const d = el.dataset, c = { y: +d.y, sx: +d.sx, s: +d.s }, dur = +d.dur * 1000;
      el.animate([{ transform: skyT(c, +d.x0) }, { transform: skyT(c, +d.x1) }], { duration: dur, iterations: Infinity, delay: -(+d.ph) * dur, easing: "linear" });
    }));
    requestAnimationFrame(() => requestAnimationFrame(() => layers.forEach(l => l.classList.remove("pre"))));
    if (document.hidden) skyPause(true);
  }
  function skyPause(hidden) {
    document.querySelectorAll("#bgroot .wm-cl").forEach(el => el.getAnimations().forEach(a => { if (hidden) a.pause(); else a.play(); }));
  }
  document.addEventListener("visibilitychange", () => skyPause(document.hidden));
  function renderWorld(url) {
    const own = {};
    ["kr1", "krf", "kro"].forEach(g => { own[g] = worldOwned(g); });
    const regs = wcShapes(own), frames = worldClouds();
    return `<div class="bgset wmap"><div class="w-world"><div class="w-img" style="transform:${mStr(viewM(wView))}">` +
      `<img class="w-ov" src="${esc(url)}" data-src="${esc(url)}" alt="" draggable="false"><img class="w-full" alt="" draggable="false">${mistSvg(regs, frames.length > 0)}${skyHtml(regs, frames)}</div></div></div>`;
  }
  function renderBg() {
    if (worldOv()) return renderWorld(worldOv());
    const list = withArt().slice(0, 3), n = list.length;
    const panels = list.map((g, i) => {
      const [x, w, ax] = WORLD[n][i], f = frame(g, "map_bg");
      if (!f) return "";
      const sc = Math.max(STAGE_H / f.fh, w / f.fw) * 1.04;
      const off = (w - f.fw * sc) * ax, top = (STAGE_H - f.fh * sc) / 2;
      return `<div class="bgp n${n} p${i}" data-bg="${g}" style="left:${x}px;width:${w}px">` +
        `<div class="kb" style="left:${off}px;top:${top}px;animation-delay:${-i * 13}s">${spr(g, "map_bg", sc)}</div></div>`;
    }).join("");
    return `<div class="bgset n${n}">${panels}</div><div class="shade"></div>`;
  }
  function ensureBg() {
    const own = ["kr1", "krf", "kro"].filter(worldOwned).join(",");
    const sky = worldClouds().map(c => c.url).join(" ");
    const root = document.getElementById("bgroot"), key = withArt().join(",") + "|" + worldOv() + "|" + own + "|" + sky;
    if (root.dataset.key !== key) {
      // a new picture: any flight on the old one ends where it was going
      if (wAnim) { wAnim.cancel(); wAnim = null; }
      clearTimeout(wTimer); wTimer = 0; wToken++;
      root.dataset.key = key; root.innerHTML = withArt().length ? renderBg() : ""; watchWorldImg(); wPlace(); skyStart();
    }
    updateBg();
  }
  // A single campaign picked on Home: the other maps dim. On the world map the
  // view flies onto it instead (syncWorld, from fit()).
  function updateBg() {
    const p = homePick(), one = S.s === "games" && !!p && p !== "rally" && withArt().length > 1;
    document.querySelectorAll(".bgp").forEach(el => el.classList.toggle("dimmed", one && el.dataset.bg !== p));
    const st = document.getElementById("stage"), w = !!document.querySelector(".w-img");
    st.classList.toggle("dim", S.s !== "games");
    st.classList.toggle("w9", w);
    document.body.classList.toggle("w9", w && S.s === "games");
  }

  // ---------- the world map's view: the overview, or one game's own map ----------
  // wView: what the map shows or flies to; Home's pick sets it (homeView), Esc and Back undo it.
  let wView = "overview", wAnim = null, wTimer = 0, wToken = 0;
  const homeView = () => { const h = S.home; return worldOv() && h && h !== "rally" && worldOwned(h) ? h : "overview"; };
  const wReduced = () => !!(window.matchMedia && matchMedia("(prefers-reduced-motion: reduce)").matches);
  // The matrix drawn now, mid-flight too.
  function wNow(img) {
    const m = /matrix\(([^)]+)\)/.exec(getComputedStyle(img).transform || "");
    if (!m) return viewM(wView);
    const v = m[1].split(",").map(Number);
    return { s: v[0], tx: v[4], ty: v[5] };
  }
  const wLive = t => { const e = document.getElementById("wlive"); if (e && e.textContent !== t) e.textContent = t; };
  // The 1:1 picture (3396 px) goes over the overview (1440 px) once the overview would be drawn
  // past its own pixels (1080p and up, window and stage scale and DPI included) or a game is
  // zoomed. wPlace runs after every bg rebuild and resize, so a rebuilt square gets it back.
  const W_OV_PX = 1440;
  let wStageS = 1;
  function wFull(img, v) {
    const f = img.querySelector(".w-full"), u = worldFull();
    if (!f || !u || f.getAttribute("src") === u) return;
    if (v !== "overview" || overviewM().s * wStageS * (window.devicePixelRatio || 1) > W_OV_PX / W_SIDE) f.src = u;
  }
  // Without a flight: the view's matrix, as the window is now.
  function wPlace() {
    const img = document.querySelector(".w-img");
    if (!img) return;
    wFull(img, wView);
    if (wAnim || wTimer) return;
    img.style.transform = mStr(viewM(wView));
    document.getElementById("stage").classList.toggle("wz", wView !== "overview");
  }
  // Fly to v (900 ms in, 800 ms out, 1000 ms game to game) on the one merged map: no picture is
  // swapped in or out. A click mid-flight starts again from the matrix drawn now. Pins fade out at
  // once; back to the overview they return from 70% of the flight. Reduced motion: the end state in one frame.
  function flyTo(v) {
    const from = wView, img = document.querySelector(".w-img"), st = document.getElementById("stage");
    wView = v;
    wLive(v === "overview" ? (order().every(worldOwned) ? "Showing all three realms" : "Showing the world map") : `Showing ${SHORT(v)} map`);
    if (!img) return;
    const token = ++wToken, reduce = wReduced();
    clearTimeout(wTimer); wTimer = 0;
    if (v !== "overview") st.classList.add("wz");
    wFull(img, v);
    const done = () => {
      if (token !== wToken) return;
      wAnim = null; wTimer = 0;
      img.style.transform = mStr(viewM(v));
      st.classList.toggle("wz", v !== "overview");
    };
    const a = wNow(img), b = viewM(v);
    if (wAnim) { wAnim.cancel(); wAnim = null; }
    img.style.transform = mStr(b);
    const hop = from !== "overview" && v !== "overview", ms = hop ? W_HOP : v === "overview" ? W_FLY_OUT : W_FLY_IN;
    if (reduce || !img.animate || (Math.abs(a.s - b.s) < 1e-6 && Math.abs(a.tx - b.tx) < .01 && Math.abs(a.ty - b.ty) < .01)) { done(); return; }
    wAnim = img.animate(flight(a, b, hop), { duration: ms, easing: "linear" });
    wAnim.onfinish = done;
    if (v === "overview") wTimer = setTimeout(() => { wTimer = 0; if (token === wToken) st.classList.remove("wz"); }, ms * .7);
  }
  // From fit() (every draw and resize): fly when Home's pick changed the view, else place it.
  function syncWorld() {
    if (!document.querySelector(".w-img")) { wView = homeView(); return; }
    const v = homeView();
    if (v !== wView) flyTo(v); else wPlace();
  }
  // Esc, Back and One Kingdom: the overview again.
  function toOverview() {
    if (wView === "overview" && homeView() === "overview") return;
    S.home = rallyHome() ? "rally" : null;
    render();
  }

  // ---------- top bar: the same on every screen ----------
  // Our own line icons (UI chrome only; every picture of a game comes from the game).
  const ICONS = {
    coop: '<circle cx="9" cy="8.5" r="3.2"/><circle cx="17" cy="9.5" r="2.5"/><path d="M3 20c0-3.3 2.7-6 6-6s6 2.7 6 6M15.5 15c2.8-.5 5.5 1.3 5.5 5"/>',
    tag: '<path d="M4 12.5V4h8.5L20 11.5 11.5 20z"/><circle cx="8.3" cy="8.3" r="1.3"/>',
    spark: '<path d="M12 3v5M12 16v5M3 12h5M16 12h5M6 6l3 3M15 15l3 3M6 18l3-3M15 9l3-3"/>',
    fix: '<circle cx="12" cy="12" r="8.5"/><path d="M8.5 12.5l2.3 2.3 4.7-5"/>',
  };
  const icon = (k, cls) => `<svg viewBox="0 0 24 24" class="ico ${cls || ""}" aria-hidden="true">${ICONS[k]}</svg>`;
  // The logo goes Home; the nav is right-aligned, clear of the window buttons (--wb-clear).
  function topbar() {
    const rows = [["coop", "Co-op"], ["changelog", "What's new"], ["settings", "Settings"], ["about", "About"]];
    const u = S.updates, newer = u && u.state === "newer";
    const cur = k => S.s === k ? ` aria-current="page"` : "";
    // Off Home the logo pulses gold (the way back); the delay keeps the pulse's phase through redraws
    const glow = S.s !== "games" ? ` tb-home-glow" style="animation-delay: -${(performance.now() % 850 / 1000).toFixed(3)}s" title="Back to Home` : "";
    return `<header class="topbar"><button class="tb-logo${glow}" data-act="nav" data-arg="games" aria-label="Rally, home"${cur("games")}><span class="tb-mark"></span><b>Rally</b></button>` +
      `<nav class="tb-nav">${rows.map(([k, l]) => `<button class="tb-link ${S.s === k ? "on" : ""}" data-act="nav" data-arg="${k}"${cur(k)}` +
        `${k === "changelog" && newer ? ` title="v${esc(u.latest)} is out"` : ""}>${l}${k === "changelog" && newer ? `<i class="nav-dot"></i>` : ""}</button>`).join("")}</nav></header>`;
  }

  // ---------- Games ----------
  function coopStatus(k) {
    const c = coop(k);
    if (c === "ok") return [`<span class="dot ok"></span>Co-op installed`, "ok"];
    if (c === "gameupd") return [`<span class="dot warn"></span>Game updated · co-op waits for a new version`, "warn"];
    if (c === "outdated") return [`<span class="dot warn"></span>Co-op installed · an update is ready`, "warn"];
    if (c === "test") return [`<span class="dot warn"></span>Co-op test build installed`, "warn"];
    return [`<span class="dot off"></span>Co-op not installed`, "off"];
  }
  // ---------- Home ----------
  function pill(label, act, o) {
    o = o || {};
    return `<button class="${o.cls || "pillbtn"}" data-act="${act}" data-arg="${esc(o.arg || "")}" ${o.disabled ? "disabled" : ""} title="${esc(o.title || "")}">${esc(label)}</button>`;
  }
  // Home: the left menu (One Kingdom, or the picked game), the dock of campaigns, a marker on
  // each found game's part of the world, and the status line. The stars
  // plates, the markers' captions and the One Kingdom total come from the launcher's read-only
  // `progress` (each co-op save's stars, stars available and next co-op level).
  // Short names: Frontiers, Origins; a title without the prefix stays whole.
  const SHORT = k => G(k).title.replace(/^Kingdom Rush (?=\S)/, "");
  // One Kingdom is the headline from two games up, Kingdom Rush one of them (it runs in KR1's exe)
  const rallyHome = () => installed("kr1") && found().length >= 2;
  // What Home shows: "rally" or a found game's key.
  function homePick() {
    if (S.home === "rally" && rallyHome()) return "rally";
    if (S.home && S.home !== "rally" && installed(S.home)) return S.home;
    return rallyHome() ? "rally" : found()[0];
  }
  const NUM = { 2: "two", 3: "three" };
  // The two rulesets (classic_coop in rally-settings.txt; default One Kingdom Rebalanced).
  const RULES = { okr: "One Kingdom Rebalanced", classic: "Classic Co-op" };
  const RULES_NOTE = {
    okr: "Towers and heroes from every game, kept hero levels, the three-game Gnome Shop and split gold, with ReBBBorn's balance tuned for co-op.",
    classic: "Each game as it shipped: its own towers, heroes, upgrades and balance, plus co-op. No towers or heroes from the other games.",
  };
  const REBBB_AUTHORS = "the ReBBBorn team";
  const REBBB_CREDIT = `One Kingdom Rebalanced is built on ReBBBorn / ReBBBalanced, the community balance mod for Kingdom Rush, by ${REBBB_AUTHORS}. Thank you for the groundwork.`;
  const rulesId = () => S.state && S.state.classicCoop === true ? "classic" : "okr";
  // Home's one boxless rules line: only with Kingdom Rush found and no update card.
  const rulesLine = () => installed("kr1") ? `<button class="hm-rules" data-act="rules" title="Click to open Rules in Settings">Rules:<b>${esc(RULES[rulesId()])}</b><i aria-hidden="true">›</i></button>` : "";
  const PLAY_ICON = `<svg class="hm-tri" viewBox="0 0 10 12" aria-hidden="true"><path d="M0 0l10 6-10 6z"/></svg>`;
  const andList = xs => xs.length > 1 ? xs.slice(0, -1).join(", ") + " and " + xs[xs.length - 1] : xs.join("");
  // A found game's hero, cut round.
  function portrait(k, px) {
    const f = frame(k, "hero");
    return `<span class="port" style="width:${px}px;height:${px}px">${f ? spr(k, "hero", px / f.w, "", true) : ""}</span>`;
  }
  // The seal: a wedge of each found game's map with gold seams and ring, the Rally mark
  // in the middle. Seam angles in degrees, clockwise from 3 o'clock; two games make two halves.
  const SEAL_SEAMS = { 2: [-90, 90], 3: [-90, 30, 150] };
  function seal(px) {
    const list = withArt().slice(0, 3), n = list.length, seams = SEAL_SEAMS[n];
    if (!seams) return "";
    const at = (a, r) => [Math.cos(a * Math.PI / 180) * r, Math.sin(a * Math.PI / 180) * r];
    const wedges = list.map((k, i) => {
      const a0 = seams[(i + n - 1) % n], span = ((seams[i] - a0) % 360 + 360) % 360, pts = ["50% 50%"];
      for (let a = 0; a <= span; a += 60) { const [x, y] = at(a0 + a, 75); pts.push(`${(50 + x).toFixed(1)}% ${(50 + y).toFixed(1)}%`); }
      return `<span class="sl-w" style="clip-path:polygon(${pts.join(",")})">${mapFill(k, px, px)}</span>`;
    }).join("");
    const lines = seams.map(a => { const [x, y] = at(a, 34); return `<line x1="32" y1="32" x2="${(32 + x).toFixed(1)}" y2="${(32 + y).toFixed(1)}"/>`; }).join("");
    return `<span class="seal" style="width:${px}px;height:${px}px">${wedges}<svg viewBox="0 0 64 64" aria-hidden="true">${lines}</svg>` +
      `<span class="sl-mid"><span class="mark"></span></span></span>`;
  }
  // Install co-op when any found game has none (one click: all of them), else Update co-op when any
  // is out of date (in a game's own menu, shown when that game needs it). Tooltip: the games it changes.
  function coopPill(k) {
    const a = modTargets("install").length ? "install" : (k ? updatable(coop(k)) : modTargets("update").length) ? "update" : "";
    if (!a) return "";
    const why = modBlocked(), list = modTargets(a);
    const title = why || `${a === "install" ? "Adds co-op to" : "Updates co-op in"} ${gameNames(list)}`;
    return pill(a === "install" ? "Install co-op" : "Update co-op", "modask", { arg: a, disabled: !!why, title, cls: "ghostbtn" });
  }
  const homeBusy = () => !!(S.updBusy || S.modBusy);
  // Update in progress: no percentage comes back, so the bar only shows it is moving.
  function updCard() {
    const u = S.updates || {};
    const title = S.updBusy === "restarting" ? "Restarting with the new version…" : S.updBusy ? `Updating Rally to ${u.latest}`
      : { install: "Installing co-op", update: "Updating co-op", remove: "Removing co-op" }[S.modBusy] + (S.modStep ? ` (${S.modStep[0]} of ${S.modStep[1]})` : "");
    const sub = S.updBusy ? `Every player needs ${u.latest} for co-op. Solo still works while this finishes.` : "Keep the game closed until this finishes.";
    return `<div class="hm-upd" role="status"><b>${esc(title)}</b><div class="hm-bar"><i></i></div><small>${esc(sub)}</small></div>`;
  }
  function soloLink() {
    const k = installed("kr1") ? "kr1" : found()[0];
    return S.updBusy && k ? `<button class="hm-link" data-act="launch" data-arg="${k}" ${S.launch && !S.launch.done ? "disabled" : ""}>Play solo now</button>` : "";
  }
  // The reason Host is off (rallyWhy), the co-op button that fixes it, and co-op's last message.
  // When the button already names the step ("Install co-op first" + Install co-op), show only the
  // button, flush left; if it is disabled its reason is spelled out after it, not only in the tooltip.
  function whyLine(why) {
    const test = !why && coop() === "test";
    const fix = why || test ? coopPill() : "";
    const dup = !!fix && (why === "Install co-op first" || why === "Update co-op first");
    const say = dup ? modBlocked() : why || (test ? "Co-op test build in the game" : "");
    const span = say ? `<span>${esc(say)}</span>` : "";
    const note = S.modError || S.modNote ? modLine() : "";
    return fix || say || note ? `<div class="hm-why">${dup ? fix + span : span + fix}${note}</div>` : "";
  }
  function rallyMenu() {
    const why = rallyWhy(), busy = !!(S.launch && !S.launch.done), upd = homeBusy(), n = Math.min(found().length, 3);
    const pitch = `<p class="hm-pitch">${n === 3 ? "All three campaigns, one world." : "Two campaigns, one world."} ${rulesId() === "classic" ? "Each game plays as it shipped." : "Towers and heroes from every game, only in One Kingdom."}</p>`;
    return `<div class="hm-menu"><div class="hm-seal">${seal(64)}<span class="hm-rec">Recommended</span></div>` +
      `<h1 class="hm-title">One Kingdom</h1>${upd ? updCard() : pitch}` +
      `<div class="hm-btns"><button class="hm-host" data-act="rally" ${why || busy || upd ? "disabled" : ""}>${PLAY_ICON}<span>${upd ? "Host after update" : "Host One Kingdom"}</span></button></div>` +
      (upd ? soloLink() : whyLine(why) + rulesLine()) + `</div>`;
  }
  // A single campaign as it shipped, or the one game found.
  function gameMenu(k) {
    const info = G(k), c = coop(k), co = !!info.coopReady, fresh = neverRan(k), ready = co && (c === "ok" || c === "test") && !fresh;
    const upd = homeBusy(), busy = !!(S.launch && !S.launch.done), n = found().length;
    let status = coopStatus(k)[0];
    if (info.running) status += " · running";
    if (info.steamBusy) status += " · Steam is updating it";
    const main = `<button class="hm-play" data-act="launch" data-arg="${k}" ${busy || (ready && upd) ? "disabled" : ""}>${PLAY_ICON}<span>${ready ? (upd ? "Host after update" : "Host co-op") : "Play"}</span></button>`;
    const others = found().filter(x => x !== k).map(SHORT);
    const back = rallyHome() && !upd ? `<button class="hm-back" data-act="pick" data-arg="rally">${seal(44)}<span class="hm-back-t">` +
      `<b>${esc(andList(others))} ${others.length > 1 ? "join" : "joins"} in One Kingdom</b>` +
      `<small>Here, ${esc(SHORT(k))} plays as it shipped. Switch to One Kingdom for ${n === 2 ? "both" : "all " + NUM[Math.min(n, 3)]}.</small></span><i aria-hidden="true">›</i></button>` : "";
    // One game found and zoomed onto it: the way back to the world map.
    const backW = !rallyHome() && homeView() === k ? `<button class="hm-link" data-act="wback">Back to the world map</button>` : "";
    return `<div class="hm-menu game"><div class="hm-status">${status}</div><h1 class="hm-title">${esc(info.title)}</h1>${upd ? updCard() : ""}` +
      `<div class="hm-btns">${main}${co && !upd ? coopPill(k) : ""}</div>` +
      (upd ? soloLink() : (fresh || S.modError || S.modNote ? `<div class="hm-why">${fresh ? `<span>${esc(firstRunWhy(k))}</span>` : ""}${S.modError || S.modNote ? modLine() : ""}</div>` : "") + rulesLine()) + back + backW + `</div>`;
  }
  // The single-campaign cards, bottom left over the bay: each campaign
  // alone; the menu is One Kingdom's entry. One game found shows it alone; on the world map all
  // three show (a missing game's card is .gone), so the realms can be switched from here.
  function dock() {
    const pick = worldOv() ? homeView() : homePick();
    return `<div class="dock">${(rallyHome() || worldOv() ? order() : found()).map(k => dockTile(k, pick)).join("")}</div>`;
  }
  const PLATE_W = 140, PLATE_W_DOCK = 120, PLATE_W_SIDE = 110;
  // Co-op progress: asked when Home is drawn after another screen or a scan, and when
  // the window gets the focus back; at most once per 2 s (the launcher caches it 2 s as well).
  function askProgress() {
    if (!progressWant || S.s !== "games" || !S.state || progressTimer) return;
    const wait = progressAt + PROGRESS_EVERY_MS - Date.now();
    if (wait > 0) { progressTimer = setTimeout(() => { progressTimer = null; askProgress(); }, wait); return; }
    progressWant = false;
    progressAt = Date.now();
    call("progress").then(r => {
      // Numbers only, whatever comes back (B10): a field that isn't a whole number reads as 0.
      const out = {};
      (r && Array.isArray(r.games) ? r.games : []).forEach(e => {
        if (e && PROGRESS_GAMES.includes(e.game)) out[e.game] = { started: e.started === true, stars: Number(e.stars) | 0, max: Number(e.max) | 0, next: Number(e.next) | 0 };
      });
      // An empty list is a read still running in the launcher: keep what is shown.
      if (Object.keys(out).length) { S.prog = out; render(); }
    }, () => {});
  }
  const prog = k => (S.prog && installed(k) && S.prog[k]) || null;
  // The marker's caption from a game's progress.
  const progCaption = p => !p.started ? "Not started in co-op yet" : p.next > 0 ? `Next in co-op: level ${p.next | 0}` : "All unlocked levels won in co-op";
  // A game's own stars plate (140 px) with a count on it; nothing without art.
  function starPlate(k, text, cls, pw) {
    const f = frame(k, "stars");
    if (!f) return "";
    return `<span class="st-plate ${cls || ""}">${spr(k, "stars", (pw || PLATE_W) / f.fw)}<span class="st-count">${esc(text)}</span></span>`;
  }
  function dockTile(k, pick) {
    const info = G(k);
    if (!installed(k)) {
      const act = k === "kr1" ? pill("Locate…", "modal", { arg: "locate", cls: "ghostbtn" }) : pill("Steam store", "store", { arg: k, cls: "ghostbtn" });
      return `<div class="dk-tile gone"><span class="dk-name">${esc(SHORT(k))}</span>` +
        `<span class="dk-sub">${info.problem ? esc("Found, but " + info.problem) : k === "kr1" && found().length >= 2 ? "Needed for One Kingdom" : "Not on this PC"}</span>${act}</div>`;
    }
    const f = frame(k, "stars"), p = prog(k);
    return `<button class="dk-tile ${pick === k ? "on" : ""}" data-act="pick" data-arg="${k}" aria-pressed="${pick === k}">` +
      `<span class="dk-art">${mapFill(k, 158, 124)}</span><span class="dk-name">${esc(SHORT(k))}</span>` +
      `<span class="dk-plate">${p ? starPlate(k, `${p.stars | 0} / ${p.max | 0}`, "", PLATE_W_DOCK) : f ? spr(k, "stars", PLATE_W_DOCK / f.fw) : ""}</span><span class="dk-sub">Single campaign</span></button>`;
  }
  // Map markers: [x centre, y top] on the stage, by how many games have art. fitMarkers()
  // keeps each one clear of what the left menu draws and inside the window.
  const MARKS = { 1: [[930, 230]], 2: [[690, 300], [1010, 170]], 3: [[640, 300], [905, 150], [1125, 290]] };
  const MARK_GAP = 12, MARK_EDGE = 16, MARK_PILL_MID = 23;
  // A step the player must take (install or update co-op, or get Kingdom Rush) stays the caption;
  // otherwise the progress. The stars plate shows either way.
  function coopCaption(k) {
    const p = prog(k);
    // Every game is co-op ready, so each caption is its own game's co-op state.
    const c = coop(k);
    if (p && (c === "ok" || c === "test")) return progCaption(p);
    return c === "ok" ? "Co-op ready" : c === "test" ? "Co-op test build" : c === "none" ? "Install co-op" : c === "outdated" ? "Update co-op" : "Co-op waits for a game update";
  }
  // The road, tied to the markers (ks: each one's [centre, pill top] as fitMarkers placed it,
  // after a small window, a long name or the stage's edge moved it; null: where the background
  // puts them). Off the world map it runs through the pills' middles. On the world map (roadW) it runs from
  // under KR1's pill to the bottom of Frontiers' and the right middle of Origins' side pill, its
  // control points in c through the overview's matrix.
  const rp = v => +v.toFixed(1);
  function roadW(ends) {
    const m = overviewM(), P = c => onWorld(m, c).map(rp).join(" "), E = p => `${rp(p[0])} ${rp(p[1])}`;
    return `M${E(ends[0])} C ${P(W_ROAD[0])}, ${P(W_ROAD[1])}, ${E(ends[1])} C ${P(W_ROAD[2])}, ${P(W_ROAD[3])}, ${E(ends[2])}`;
  }
  function roadD(pos, ks) {
    const at = i => { if (ks) return ks[i]; const [x, m] = onBg(pos[i][0], pos[i][1] + MARK_PILL_MID); return [x, m - MARK_PILL_MID]; };
    const p = pos.map((_, i) => { const [x, t] = at(i); return [x, t + MARK_PILL_MID]; });
    let d = `M${rp(p[0][0])} ${rp(p[0][1])}`;
    for (let i = 1; i < p.length; i++) {
      const [x0, y0] = p[i - 1], [x1, y1] = p[i], dx = (x1 - x0) / 2;
      d += ` C${rp(x0 + dx)} ${rp(y0)} ${rp(x1 - dx)} ${rp(y1)} ${rp(x1)} ${rp(y1)}`;
    }
    return d;
  }
  const roadSvg = d => `<svg class="mk-road" viewBox="0 0 ${STAGE_W} ${STAGE_H}" aria-hidden="true"><path class="u" d="${d}"/><path class="t" d="${d}"/></svg>`;
  function markers() {
    if (worldOv()) return worldMarkers();
    const list = withArt().slice(0, 3), pos = MARKS[list.length], pick = homePick();
    if (!pos) return "";
    const d = roadD(pos, null);
    const road = pos.length > 1 ? roadSvg(d) : "";
    return road + list.map((k, i) => `<button class="mk ${pick === k ? "on" : ""}" data-act="pick" data-arg="${k}" data-x="${pos[i][0]}" data-y="${pos[i][1]}" style="left:${pos[i][0]}px;top:${pos[i][1]}px" aria-pressed="${pick === k}">` +
      `<span class="mk-pill">${portrait(k, 38)}<span class="mk-name">${esc(SHORT(k))}</span></span><i class="mk-ptr"></i>` +
      `${prog(k) ? starPlate(k, `${prog(k).stars | 0} / ${prog(k).max | 0}`, "mk-plate") : ""}<span class="mk-cap">${esc(coopCaption(k))}</span></button>`).join("");
  }
  // On the world map: a pin for each of the three games, on its land (data-cx,
  // data-cy: the pill's middle in c), owned or not, so the layout is the same on every PC. A game
  // not in the map: a dashed pin, "Not on this PC", focusable but aria-disabled; it shows a toast
  // and never zooms. Origins' is the side layout (its plate and caption left of the pill).
  function worldMarkers() {
    const m = overviewM(), view = homeView();
    const pin = k => {
      const own = worldOwned(k), [x, mid] = onWorld(m, W_LAND[k]), side = k === "kro" ? " side" : "";
      const at = `data-arg="${k}" data-cx="${W_LAND[k][0]}" data-cy="${W_LAND[k][1]}" style="left:${rp(x - 85)}px;top:${rp(mid - MARK_PILL_MID)}px"`;
      const chev = side ? `<i class="mk-chev" aria-hidden="true"></i>` : "";
      if (!own) {
        return `<button class="mk gone${side}" data-act="mkgone" ${at} aria-disabled="true">` +
          `<span class="mk-pill"><span class="port gone" style="width:38px;height:38px"></span><span class="mk-name">${esc(SHORT(k))}</span>${chev}</span><i class="mk-ptr"></i>` +
          `<span class="mk-cap">${installed(k) ? "Map not ready yet" : "Not on this PC"}</span></button>`;
      }
      const p = prog(k);
      return `<button class="mk${side} ${view === k ? "on" : ""}" data-act="pick" ${at} aria-pressed="${view === k}">` +
        `<span class="mk-pill">${portrait(k, 38)}<span class="mk-name">${esc(SHORT(k))}</span>${chev}</span><i class="mk-ptr"></i>` +
        `${p ? starPlate(k, `${p.stars | 0} / ${p.max | 0}`, "mk-plate", side ? PLATE_W_SIDE : PLATE_W) : ""}<span class="mk-cap">${esc(coopCaption(k))}</span></button>`;
    };
    const ends = ["kr1", "krf", "kro"].map((k, i) => { const [x, mid] = onWorld(m, W_LAND[k]); return i < 2 ? [x, mid + MARK_PILL_MID] : [x + 85, mid]; });
    return roadSvg(roadW(ends)) + ["kr1", "krf", "kro"].map(pin).join("");
  }
  // The menu's drawn boxes, in stage pixels: each line of text and each control or picture.
  function menuBoxes() {
    const menu = document.querySelector(".hm-menu");
    if (!menu) return [];
    // Measured from Home's own box, so its slide-in doesn't shift the numbers.
    const st = menu.parentNode.getBoundingClientRect(), s = st.width / STAGE_W, out = [];
    const add = r => { if (r.width && r.height) out.push([(r.left - st.left) / s, (r.top - st.top) / s, (r.right - st.left) / s, (r.bottom - st.top) / s]); };
    menu.querySelectorAll("button, .seal, .hm-rec, .hm-upd").forEach(e => add(e.getBoundingClientRect()));
    // Text lines are cut to their element's box: an ellipsis hides the rest of a long title.
    menu.querySelectorAll(".hm-title, .hm-pitch, .hm-status, .hm-why > span").forEach(e => {
      const r = document.createRange(), b = e.getBoundingClientRect();
      r.selectNodeContents(e);
      Array.from(r.getClientRects()).forEach(c => add(new DOMRect(Math.max(c.left, b.left), c.top, Math.max(0, Math.min(c.right, b.right) - Math.max(c.left, b.left)), c.height)));
    });
    return out;
  }
  function fitMarkers() {
    // Zoomed onto a game the pins are hidden: they keep their lands (the overview's menu comes back with them).
    const wm = worldOv() ? overviewM() : null, hidden = !!wm && homeView() !== "overview", boxes = hidden ? [] : menuBoxes(), bar = barBoxes();
    document.querySelectorAll(".mk").forEach(m => {
      // On its game's land where the background covering the window puts it (onBg, or on the
      // world map the overview's matrix; the pill's middle is the point on the land), and inside
      // the stage where the window crops that land. pt: the pill's top inside the marker.
      const w = m.offsetWidth, h = m.offsetHeight, pill = m.querySelector(".mk-pill"), pt = pill.offsetTop, side = !!wm && m.classList.contains("side");
      const [x, mid] = wm ? onWorld(wm, [Number(m.dataset.cx), Number(m.dataset.cy)]) : onBg(Number(m.dataset.x), Number(m.dataset.y) + MARK_PILL_MID);
      // A side marker centres its pill (not the whole marker) on x, its pill between the cards
      // and the foot; when the window is too wide to show Origins there (edge), a chevron points down.
      let pillTop = mid - MARK_PILL_MID;
      if (side) {
        pillTop = Math.max(W_KRO_TOP[0], Math.min(W_KRO_TOP[1], pillTop));
        m.classList.toggle("edge", (pillTop + MARK_PILL_MID - wm.ty) / wm.s < 2316 + MARK_PILL_MID / wm.s);
      }
      let left = Math.min(side ? x - (w - pill.offsetWidth / 2) : x - w / 2, STAGE_W - MARK_EDGE - w), top = Math.max(MARK_EDGE, Math.min(pillTop - pt, STAGE_H - MARK_EDGE - h));
      // KR1's marker sits in the top bar's empty middle; when the nav reaches it (a small
      // window moves the nav left, --wb-clear; or a long name) it steps down below the bar, still on KR1.
      const underBar = () => bar.forEach(b => { if (b[1] < top + h && b[3] > top && b[0] < left + w + MARK_GAP && b[2] + MARK_GAP > left) top = Math.max(top, b[3] + MARK_GAP); });
      underBar();
      // Step right past any menu box it would touch; the window's edge still wins.
      boxes.forEach(b => { if (b[1] < top + h && b[3] > top && b[0] < left + w + MARK_GAP && b[2] + MARK_GAP > left) left = Math.max(left, b[2] + MARK_GAP); });
      left = Math.max(MARK_EDGE, Math.min(left, STAGE_W - MARK_EDGE - w));
      // Stepped right (one game's title reaches the bar's middle), it may now reach the nav: below the bar then.
      if (wm) underBar();
      m.style.top = top + "px";
      m.style.left = left + "px";
    });
    // The road follows the background and meets each marker wherever it went (where fitMarkers
    // put it: offsetLeft rounds, which moved the road's ends half a pixel at 1280 x 720).
    const mks = Array.from(document.querySelectorAll(".mk")), road = document.querySelectorAll(".mk-road path");
    if (wm) {
      // KR1's and Frontiers' pill bottoms, Origins' side pill's right middle
      const ends = mks.map(m => {
        const p = m.querySelector(".mk-pill"), l = parseFloat(m.style.left), t = parseFloat(m.style.top) + p.offsetTop;
        return m.classList.contains("side") ? [l + m.offsetWidth, t + MARK_PILL_MID] : [l + p.offsetLeft + p.offsetWidth / 2, t + 2 * MARK_PILL_MID];
      });
      if (ends.length === 3) { const d = roadW(ends); road.forEach(p => p.setAttribute("d", d)); }
      return;
    }
    const ks = mks.map(m => [parseFloat(m.style.left) + m.offsetWidth / 2, parseFloat(m.style.top)]);
    const pos = MARKS[withArt().slice(0, 3).length];
    if (pos && ks.length === pos.length) { const d = roadD(pos, ks); road.forEach(p => p.setAttribute("d", d)); }
  }
  // The top bar's controls, in stage pixels.
  function barBoxes() {
    const home = document.querySelector(".home");
    if (!home) return [];
    const st = home.getBoundingClientRect(), s = st.width / STAGE_W;
    return Array.from(document.querySelectorAll(".topbar button")).map(e => e.getBoundingClientRect())
      .map(r => [(r.left - st.left) / s, (r.top - st.top) / s, (r.right - st.left) / s, (r.bottom - st.top) / s]);
  }
  // A title too long for the menu steps down in size, then ends in an ellipsis.
  const TITLE_FS_MIN = 36;
  function fitTitles() {
    document.querySelectorAll(".hm-title").forEach(t => {
      let fs = parseFloat(getComputedStyle(t).fontSize);
      while (fs > TITLE_FS_MIN && t.scrollWidth > t.clientWidth + 1) { fs -= 2; t.style.fontSize = fs + "px"; }
    });
  }
  function statusLine() {
    const u = S.updates, n = found().length, all = order().length;
    const upd = S.checking ? "checking for updates" : !u ? "" : u.state === "same" ? "up to date" : u.state === "newer" ? `v${u.latest} is out` : "";
    const parts = [n < all ? `${n} of ${all} games found` : "", `Rally ${S.state.launcherVersion}`, upd, worldBuilding() ? "Building the world map…" : ""].filter(Boolean);
    return `<div class="hm-foot"><span>${esc(parts.join(" · "))}</span>${discordLink()}</div>`;
  }
  function screenGames() {
    const pick = homePick();
    // DOM order is the Tab order: Host, Join, the links, then (on the world
    // map) the cards, the pins, the foot; else the markers, then the tiles.
    const menu = pick === "rally" ? rallyMenu() : pick ? gameMenu(pick) : "", mk = `<div class="mk-layer">${markers()}</div>`;
    return `<div class="home ${drawnScreen === "games" ? "" : "enter"}">${menu}${worldOv() ? dock() + mk : mk + dock()}${statusLine()}</div>`;
  }

  // ---------- launch card: each line is a real step the launcher takes ----------
  // Built once per launch into #lcroot, which render() leaves alone, then updated in
  // place: the card pops in once, each console line fades in once, and the bar slides.
  function syncLaunchCard() {
    const root = document.getElementById("lcroot");
    if (!root) return;
    const L = S.launch;
    if (!L) { if (root.firstChild) root.textContent = ""; root._launch = null; return; }
    if (root._launch !== L) {
      const g = L.game, f = frame(g, "map_bg"), W = 360, H = 400;
      const sc = f ? Math.max(W / f.fw, H / f.fh) : 1;
      const art = L.rally ? rallyCardArt() : f ? `<div class="lc-art-in" style="left:${(W - f.fw * sc) / 2}px;top:${(H - f.fh * sc) / 2}px">${spr(g, "map_bg", sc)}</div>` : "";
      root.innerHTML = `<div class="lc-backdrop"></div><div class="lc-card"><div class="lc-art">${art}<div class="lc-art-fade"></div><div class="lc-game">${esc(L.rally ? "One Kingdom" : G(g).title)}</div></div>` +
        `<div class="lc-body"><div class="lc-ring"></div><div class="lc-title"></div><div class="lc-sub"></div>` +
        `<div class="lc-bar"><i style="width:0%"></i></div><div class="lc-pct"></div><div class="lc-console"></div><div class="lc-actions"></div></div></div>`;
      root._launch = L;
      root._lines = 0;
    }
    const q = c => root.querySelector(c);
    const ring = q(".lc-ring"), cls = "lc-ring " + (L.fail ? "fail" : L.done ? "done" : "spin");
    if (ring.className !== cls) { ring.className = cls; ring.textContent = L.fail ? "!" : L.done ? "✓" : ""; }
    q(".lc-title").textContent = L.title;
    q(".lc-sub").textContent = L.sub;
    const pct = L.rally ? Math.floor(L.pct) : Math.round(100 * L.step / L.total), bar = q(".lc-bar i");
    if (L.rally) {
      // The three maps close up as the bar fills; at 100% the seams flash once.
      const stack = q(".lr-stack");
      stack.style.setProperty("--g", (24 * (1 - pct / 100)).toFixed(1) + "px");
      stack.classList.toggle("joined", L.done && !L.fail);
    }
    void bar.offsetWidth;   // the first width counts as a change, so the bar slides from 0
    bar.style.width = pct + "%";
    q(".lc-pct").textContent = pct + "%";
    const box = q(".lc-console");
    for (; root._lines < L.lines.length; root._lines++) {
      const [k, t] = L.lines[root._lines];
      box.appendChild(el("div", "lc-line" + (k === "+" ? " ok" : k === "!" ? " bad" : ""), `[${k}] ${t}`));
    }
    const actions = q(".lc-actions"), close = L.done ? pill("Close", "launchclose", { cls: "ghostbtn" }) : "";
    if (actions.innerHTML !== close) actions.innerHTML = close;
    // One Kingdom's 11 steps outgrow the box: keep the newest in view. After the actions,
    // because the Close button shrinks the box.
    box.scrollTop = box.scrollHeight;
  }
  const sleep = ms => new Promise(r => setTimeout(r, ms));
  const LAUNCH_WAIT_TRIES = 20, LAUNCH_WAIT_MS = 2000;   // up to 40 s for the game's process to appear
  async function launch(g) {
    if (S.launch && !S.launch.done) return;
    const L = S.launch = { game: g, lines: [], step: 0, total: 4, title: "Launching…", sub: G(g).title, done: false, fail: null };
    const line = (t, k) => { L.lines.push([k || "*", t]); render(); };
    try {
      line("Checking game");
      applyState(await call("scan"), true);
      if (!installed(g)) throw new Error(`${G(g).title} was not found on this PC`);
      L.step = 1;
      if (G(g).coopReady && inst().available) {
        line("Checking co-op files");
        try {
          const m = S.mods[g] = await call("mod_status", { game: g });
          line({ installed: "Co-op files match this version", not_installed: "Co-op is not installed; the game starts without it",
            game_updated: "The game was updated; co-op waits for a matching version, so it starts without it",
            out_of_date: m.testBuild === true ? "A co-op test build is in the game; it starts with it" : "Co-op needs an update (Settings, Rally)" }[m.state] || "Couldn't tell the co-op state; the game starts as it is");
        } catch (e) { line("Couldn't check co-op: " + e.message, "!"); }
      } else line("Co-op check skipped (no installer in this build)");
      L.step = 2;
      line("Starting through Steam");
      await call("play", { game: g });
      try { localStorage.setItem("lastPlayed", JSON.stringify({ game: g, t: Date.now() })); } catch (e) { /* storage off */ }
      L.step = 3;
      line("Waiting for the game to open");
      // settings_load reports whether the game's process is up, without a full rescan.
      let up = false;
      for (let i = 0; i < LAUNCH_WAIT_TRIES && !up; i++) {
        await sleep(LAUNCH_WAIT_MS);
        up = !!(await call("settings_load", { game: g })).running;
      }
      if (!up) throw new Error("The game hasn't opened yet. Steam may be updating it or showing a message.");
      applyState(await call("scan"), true);
      L.step = 4; L.title = "Running"; L.done = true;
      line("Running", "+");
      setTimeout(() => { if (S.launch === L) { S.launch = null; render(); } }, 2500);
    } catch (e) {
      L.done = true; L.fail = e.message; L.title = "Didn't start";
      line(e.message, "!");
    }
    render();
  }

  // ---------- One Kingdom ----------
  // One button opens Linirea with Frontiers and/or Origins joined in. The launcher writes the
  // request file and reads the mod's progress file (Fuse.cs); only numbers come back here, and
  // every word on screen is the page's own.
  const REALM = { kr1: "Linirea", krf: "Frontiers", kro: "Origins" };
  const rallySet = () => ["krf", "kro"].filter(installed);
  // The first failing check in the design's table order (2b), or "" when the button is on.
  function rallyWhy() {
    if (!installed("kr1")) return "Linirea isn't on this PC";
    const c = coop();
    if (c !== "ok" && c !== "test") return c === "none" ? "Install co-op first" : "Update co-op first";
    if (!rallySet().length) return "Needs Frontiers or Origins on this PC";
    if (neverRan("kr1")) return firstRunWhy("kr1");
    return "";
  }
  // A found game with no save folder yet has never run; co-op hosting waits for its first normal start.
  function neverRan(k) { return installed(k) && G(k).launched === false; }
  function firstRunWhy(k) { return `Launch ${G(k).title} once normally first, then close it before hosting ${k === "kr1" ? "One Kingdom or co-op" : "co-op"}.`; }
  function joinsLine(set) {
    const s = ["kr1"].concat(set).map(k => REALM[k]);
    return "Joins " + s.slice(0, -1).join(", ") + " and " + s[s.length - 1];
  }
  // A game's map, centred and covering a W x H box (the box crops it).
  function mapFill(k, W, H) {
    const f = frame(k, "map_bg");
    if (!f) return "";
    const sc = Math.max(W / f.fw, H / f.fh);
    return `<div class="rl-map" style="margin:${-f.fh * sc / 2}px 0 0 ${-f.fw * sc / 2}px">${spr(k, "map_bg", sc)}</div>`;
  }
  // The card's art: the three maps stacked, the gaps closing as the bar fills (--g).
  function rallyCardArt() {
    return `<div class="lr-stack">${["kr1", "krf", "kro"].map(k => installed(k) && frame(k, "map_bg")
      ? `<div class="lr-b">${mapFill(k, 360, 134)}</div>` : `<div class="lr-b gone"></div>`).join("")}</div>`;
  }
  // [bar from, bar to, card title, console line]: the launcher's L1-L4, then the mod's stages 1-7.
  const RALLY_STEPS = [
    [0, 4, "Gathering the campaigns", "Checking the three games"],
    [4, 8, "Sounding the horn", "Asking the game to open One Kingdom"],
    [8, 12, "Sounding the horn", "Starting Linirea through Steam"],
    [12, 16, "Opening the gates", "Waiting for the game to open"],
    [16, 22, "Opening the gates", "The game read the call"],
    [22, 30, "Finding the Frontiers", "Opening Frontiers' files"],
    [30, 38, "Finding the Origins", "Opening Origins' files"],
    [38, 60, "Mapping the Frontiers", "Loading the Frontiers map"],
    [60, 82, "Mapping the Origins", "Loading the Origins map"],
    [82, 94, "Raising the banners", "Reading your campaign saves"],
    [94, 100, "Joining the roads", "The world is ready"],
  ];
  const RALLY_OF = { 5: "krf", 6: "kro", 7: "krf", 8: "kro" };   // step -> the campaign it opens
  const RALLY_FAIL = { 1: "Frontiers isn't on this PC", 2: "Origins isn't on this PC", 3: "Frontiers' files couldn't be read",
    4: "Origins' files couldn't be read", 5: "Your campaign saves couldn't be read", 6: "Something went wrong while joining the maps" };
  const RALLY_POLL_MS = 250, RALLY_FIRST_MS = 30000, RALLY_STILL_MS = 60000;
  // #preview=rally (screenshots), read here before the first writeHash() drops it from the URL.
  const RALLY_PREVIEW = new URLSearchParams(location.hash.replace(/^#/, "")).get("preview") === "rally";
  // Moves the card to step i at p% inside it. Each step reached prints its line once; a campaign
  // not in the set jumps to its end. The bar never moves back.
  function rallyStep(L, i, p) {
    while (L.at < i) {
      L.at++;
      const k = RALLY_OF[L.at];
      L.title = RALLY_STEPS[L.at][2];
      L.lines.push(["*", k && !L.set.includes(k) ? `${REALM[k]} not on this PC, skipped` : RALLY_STEPS[L.at][3]]);
    }
    const [a, b] = RALLY_STEPS[i], k = RALLY_OF[i];
    L.pct = Math.max(L.pct, a + (b - a) * (k && !L.set.includes(k) ? 1 : p / 100));
  }
  // The launcher's answer, checked again: whole numbers in range and a known result, else nothing.
  function rallyProgress(r) {
    const n = (v, lo, hi) => Number.isInteger(v) && v >= lo && v <= hi;
    if (!r || typeof r !== "object" || !n(r.s, 1, 7) || !n(r.p, 0, 100) || !n(r.c, 0, 999) || !["run", "done", "fail"].includes(r.r)) return null;
    return { s: r.s, p: r.p, r: r.r, c: r.c };
  }
  function rallyEnd(L, title, lines) {
    L.done = true; L.title = title;
    lines.forEach(t => L.lines.push(t));
    render();
  }
  async function rally() {
    if (S.launch && !S.launch.done) return;
    const L = S.launch = { rally: true, game: "kr1", set: rallySet(), lines: [], at: -1, pct: 0, title: "", sub: "", done: false, fail: null };
    const step = (i, p) => { rallyStep(L, i, p || 0); render(); };
    try {
      step(0);
      applyState(await call("scan"), true);
      if (inst().available) {
        try { S.mods.kr1 = await call("mod_status", { game: "kr1" }); } catch (e) { /* the scan's co-op state stands */ }
      }
      const why = rallyWhy();
      if (why) throw new Error(why);
      L.set = rallySet(); L.sub = joinsLine(L.set);
      step(1);
      // H1: the launcher's own set (a folder picked by hand the mod can't see stays out of it).
      const fr = await call("fuse_request");
      if (fr && Number.isInteger(fr.set)) { L.set = ["krf", "kro"].filter((k, i) => fr.set & (1 << i)); L.sub = joinsLine(L.set); }
      step(2);
      await call("play", { game: "kr1" });
      try { localStorage.setItem("lastPlayed", JSON.stringify({ game: "kr1", t: Date.now() })); } catch (e) { /* storage off */ }
      step(3);
    } catch (e) {
      L.fail = e.message;
      rallyEnd(L, "One Kingdom didn't start", [["!", e.message]]);
      return;
    }
    rallyWatch(L, false);
  }
  // From step L4: polls the progress every 250 ms, and every 2 s whether the game is up.
  // preview: the screenshot card, which starts nothing and never times out.
  async function rallyWatch(L, preview) {
    const t0 = Date.now();
    let upAt = preview ? t0 : 0, nextUp = 0, last = "", changed = 0;
    try {
      while (S.launch === L && !L.done) {
        await sleep(RALLY_POLL_MS);
        const now = Date.now();
        if (!upAt && now >= nextUp) {
          nextUp = now + LAUNCH_WAIT_MS;
          if ((await call("settings_load", { game: "kr1" })).running) upAt = now;
          else if (now - t0 > LAUNCH_WAIT_TRIES * LAUNCH_WAIT_MS) throw new Error("The game hasn't opened yet. Steam may be updating it or showing a message.");
        }
        const p = rallyProgress(await call("fuse_progress"));
        if (p) {
          const key = [p.s, p.p, p.r, p.c].join(",");
          if (key !== last) { last = key; changed = now; }
          if (!upAt) upAt = now;
          rallyStep(L, 3 + p.s, p.p);
          if (p.r === "done") {
            rallyStep(L, 10, 100);
            rallyEnd(L, "Ready", []);
            setTimeout(() => { if (S.launch === L) { S.launch = null; render(); } }, 2500);
            return;
          }
          if (p.r === "fail") {
            L.fail = String(p.c);
            rallyEnd(L, "One Kingdom didn't fully load", [["!", RALLY_FAIL[p.c] || `One Kingdom stopped (code ${p.c})`], ["*", "The game is open as usual on your CO-OP save."]]);
            return;
          }
        }
        if (!preview && upAt && (last ? now - changed > RALLY_STILL_MS : now - upAt > RALLY_FIRST_MS)) {
          L.fail = "silent";
          rallyEnd(L, "One Kingdom didn't fully load", [["!", "The game opened but didn't report back. It may still be loading."]]);
          return;
        }
        render();
      }
    } catch (e) {
      L.fail = e.message;
      rallyEnd(L, "One Kingdom didn't fully load", [["!", e.message]]);
    }
  }

  // ---------- Co-op ----------
  // The Co-op page. The two wood panels are a how-to for the game's own co-op lobby
  // (it works now); the launcher's own lobby, join-with-a-code and co-op campaign are greyed with
  // the Add-ons tab's Coming soon badge until they exist.
  const COOP_SAMPLE_ID = "12345678901234567";   // an example lobby ID, never a real one
  const COOP_SC = 0.8;
  function guidePic(g, label, sc) {   // a picture of one of the game's lobby buttons, not a button
    return `<span class="cg-pic">${spr(g, "button", sc, "n")}<span class="label ink">${esc(label)}</span></span>`;
  }
  function guideStep(n, pic, text) {
    return `<li class="cg-step"><span class="cg-num" aria-hidden="true">${n}</span>` +
      `<span class="cg-art" aria-hidden="true">${pic}</span><span class="cg-txt ink">${text}</span></li>`;
  }
  function soonBtn(label, what) {
    return btn(label, "noop", { scale: 0.7, cls: "sm soon", disabled: true, title: "Coming soon: " + what })
      .replace(/<\/button>$/, SOON_BADGE + "</button>");
  }
  function screenCoop() {
    // Co-op in any found game; Host goes to One Kingdom when it can start, else to Home's
    // pick (or the first game whose co-op is ready), the same start as that game's Host co-op.
    const g = chrome(), coopOn = k => coop(k) === "ok" || coop(k) === "test", isReady = k => coopOn(k) && !neverRan(k);
    const pick = homePick(), solo = pick && pick !== "rally" && isReady(pick) ? pick : found().find(isReady);
    const ready = !!solo, first = pick && pick !== "rally" ? pick : installed("kr1") ? "kr1" : found()[0];
    const why = !found().length ? "No game found on this PC."
      : ready ? ""
      : coopOn(first) && neverRan(first) ? firstRunWhy(first)
      : coop(first) === "gameupd" ? "Co-op is off until a version matching your game is out."
      : coop(first) === "outdated" ? "Update co-op first (Settings, Rally), so all players run the same version."
      : "Co-op is not in your game yet. Install it from Home or Settings, Rally.";
    const ok = !rallyWhy(), busy = !!(S.launch && !S.launch.done);
    const act = ok || !ready ? "rally" : "launch", off = !(ok || ready) || busy;
    const how = `data-act="${act}" data-arg="${ok || !ready ? "" : solo}" ${off ? "disabled" : ""} title="${esc(why)}"`;
    const pin = inset(PANEL_IN, COOP_SC), kick = `<div class="cg-kick ink">In the game · works now</div>`;
    const save = `<span class="cg-save">${spr(g, "hero", 0.45, "", true)}<b>CO-OP</b></span>`;
    const mp = `<span class="cg-mp"><span class="cg-mp-art"></span><b>Multiplayer</b></span>`;
    const whyLine = why ? `<div class="cg-why ink">${esc(why)}</div>` : "";
    const host = panel("panel", COOP_SC, "cg-panel", `<div class="tab-title" style="top:29px;font-size:20px">Host a game</div>` +
      `<div class="content cg" style="${pin}">${kick}<ol class="cg-steps">` +
      guideStep(1, save, "Start the game and pick the <b>CO-OP</b> save.") +
      guideStep(2, mp, "On the map, click <b>MULTIPLAYER</b>, bottom right by the shop.") +
      guideStep(3, guidePic(g, "Host game", 0.46) + `<i class="cg-to">›</i>` + guidePic(g, "Copy lobby ID", 0.46),
        "Click <b>HOST GAME</b>, then <b>COPY LOBBY ID</b>. Send it to your friends in any chat.") +
      `</ol>${whyLine}<div class="cg-acts"><button class="hm-host cg-cta" ${how}>${PLAY_ICON}<span>${ok || !ready ? "Host One Kingdom" : "Host co-op"}</span></button>` +
      soonBtn("Open lobby", "open a co-op lobby from the launcher") + `</div></div>`);
    const join = panel("panel", COOP_SC, "cg-panel", `<div class="tab-title" style="top:29px;font-size:20px">Join a friend</div>` +
      `<div class="content cg" style="${pin}">${kick}<ol class="cg-steps">` +
      guideStep(1, save + mp, "Start the game, pick the <b>CO-OP</b> save and click <b>MULTIPLAYER</b>.") +
      guideStep(2, guidePic(g, "Join game", 0.55), "Click <b>JOIN GAME</b>.") +
      guideStep(3, `<span class="cg-code">${COOP_SAMPLE_ID}<i>_</i></span>` + guidePic(g, "Connect", 0.46),
        "Paste the host's lobby ID with <b>Ctrl+V</b>, then click <b>CONNECT</b>.") +
      `</ol>${whyLine}<div class="cg-acts">${btn("Start game", act, { arg: ok || !ready ? "" : "kr1", scale: 0.7, cls: "sm", disabled: off, title: why || "Starts the game; then follow the steps" })}` +
      soonBtn("Join with a code", "join a friend with a code from the launcher") + `</div></div>`);
    const [sw, sh] = size(g, "stars", 1.3);
    return `<div class="screen"><div class="coop-panels ${"chrome-" + g}">${host}${join}</div>` +
      `<div class="campaign soon"><div class="plate" style="width:${sw}px;height:${sh}px" title="Coming soon: the co-op campaign">${spr(g, "stars", 1.3)}` +
      `<div class="label ink">Co-op campaign</div>${SOON_BADGE}</div>` +
      `<div class="caption ink">Shared stars, upgrades and unlocks across the games</div></div></div>`;
  }

  // ---------- Settings ----------
  function srow(k, v, sub, cls) { return `<div class="srow${cls ? " " + cls : ""}"><div class="k ink">${k}${sub ? `<small>${sub}</small>` : ""}</div>${v}</div>`; }
  function resolutions(st) {
    const modes = (S.modes && S.modes.modes && S.modes.modes.length) ? S.modes.modes : L.fallbackResolutions;
    // The game's own filter (all-desktop/screen_settings.lua:538): at least 640 x 480,
    // and windowed only 4:3 to 16:9.
    const res = modes.filter(([w, h]) => w >= 640 && h >= 480 && (st.fullscreen || (w / h <= 16 / 9 + 1e-9 && w / h >= 4 / 3 - 1e-9)));
    if (!res.some(r => r[0] === st.width && r[1] === st.height)) res.push([st.width, st.height]);
    return res;
  }
  function settingsBody() {
    if (S.tab === "coop") return coopTab();
    if (S.tab === "addons") return ADDONS_SOON ? addonsSoon() : addonsTab();
    if (S.tab === "games") return gamesTab();
    if (S.tab === "launcher") return launcherTab();
    const g = S.settingsGame, info = G(g), st = S.settings;
    const gamePick = srow("Game", combo("settingsGame", found().map(k => [k, G(k).title]), g), "whose settings you are changing");
    if (!st && S.settingsInfo && S.settingsInfo.error)
      return gamePick + `<div class="section-note ink warn-note">Couldn't read ${esc(info.settingsFile)}: ${esc(S.settingsInfo.error)}</div>`;
    if (!st) return gamePick + `<div class="section-note ink">Reading ${esc(info.settingsFile)}…</div>`;
    const si = S.settingsInfo || {};
    let warn = "";
    if (si.error) warn = `<div class="section-note ink warn-note">This settings file isn't in the form the launcher knows, so it won't change it: ${esc(si.error)}</div>`;
    else if (si.running) warn = `<div class="section-note ink warn-note">${esc(info.title)} is running. Close it before saving.</div>`;
    else if (!si.exists) warn = `<div class="section-note ink">${esc(info.title)} has no settings file yet. Save makes one with the settings you change here; the game uses its own defaults for the rest.</div>`;
    const canSave = !si.error && S.dirty.size > 0;
    const fileNote = `<div class="section-note ink">Saved in the game's own settings file, <b>${esc(info.settingsFile)}</b>. The game uses them the next time it starts.</div>`;
    const save = `<div class="save-row">${btn("Save", "save", { scale: 0.6, cls: "sm", disabled: !canSave })}</div>`;
    if (S.tab === "sound") {
      return gamePick +
        srow("Music volume", slider("volume_music", st.volume_music)) +
        srow("Effects volume", slider("volume_fx", st.volume_fx)) + fileNote + warn + save;
    }
    if (S.tab === "language") {
      return gamePick + srow("Language", combo("locale", L.locales, st.locale)) +
        `<div class="section-note ink">The same languages as the game's own settings window.</div>` + fileNote + warn + save;
    }
    return gamePick +
      srow("Screen resolution", combo("res", resolutions(st).map(r => [r.join("x"), `${r[0]} x ${r[1]}`]), `${st.width}x${st.height}`, 1.1) + btn("Detect", "detect", { scale: 0.5, cls: "sm" })) +
      srow("Fullscreen", combo("fullscreen", onoff(), st.fullscreen, 0.9)) +
      srow("Image quality", combo("texture_size", [["fullhd", "Full HD"], ["ipad", "HD"]], st.texture_size, 0.9)) +
      srow("Frames per second", combo("fps", [[60, "60"], [30, "30"]], st.fps, 0.9), "applies the next time the game starts") +
      srow("V-sync", combo("vsync", onoff(), st.vsync, 0.9)) +
      srow("Large mouse pointer", combo("large_pointer", onoff(), st.large_pointer, 0.9)) + fileNote + warn + save;
  }
  function coopTab() {
    // One status row per found game; the buttons change every game that needs it (modTargets).
    const list = coopGames(), i = inst(), blocked = modBlocked(), has = list.length > 0;
    const off = (label, title) => btn(label, "noop", { disabled: true, title, scale: 0.6, cls: "sm" });
    const can = (label, act, ok, title) => ok && !blocked
      ? btn(label, "modask", { arg: act, scale: 0.6, cls: "sm" }) : off(label, blocked || title);
    const remove = can("Remove", "remove", modTargets("remove").length > 0, "Co-op is not installed");
    const buttons = !has ? "" : can("Install", "install", modTargets("install").length > 0, list.some(k => coop(k) === "gameupd") ? "Waits for a version made for this game update" : "Already installed") +
      can("Update", "update", modTargets("update").length > 0, "Nothing to update") + remove;
    const removeNote = `Remove puts back the original game file; saves stay.`;
    const why = !has ? "" : !i.available ? `<div class="section-note ink">Installing from this launcher: ${esc(i.reason)}.</div>`
      : blocked && !S.modBusy ? `<div class="section-note ink warn-note">${esc(blocked)}, then Rescan (Settings, Games).</div>` : "";
    const detail = k => S.mods[k] && S.mods[k].detail && !S.modError ? `<small>${esc(S.mods[k].detail)}</small>` : "";
    // One row whatever the count (three rows run over the frame): the status of the game that needs
    // the most (Install, then Update, then the rest), and under it the games in that state.
    const NEED = ["none", "outdated", "test", "gameupd", "ok"];
    const r = has ? list.slice().sort((x, y) => NEED.indexOf(coop(x)) - NEED.indexOf(coop(y)))[0] : null;
    const names = r ? `<small>${esc(gameNames(list.filter(k => coop(k) === coop(r))))}</small>` : "";
    const rows = !has ? srow("In Kingdom Rush", `<div class="ink st-val">Kingdom Rush not found</div>`)
      : list.length === 1 ? srow("In " + esc(SHORT(r)), `<div class="ink st-val">${coopStatus(r)[0]}${detail(r)}</div>`)
      : srow("In your games", `<div class="ink st-val">${coopStatus(r)[0]}${names}</div>`);
    return `<div class="rally-tab"><div class="mod-only">Rally · not game settings</div>` + rows +
      (has ? srow("Change it", buttons) : "") +
      (has ? srow("Ping in game", combo("showPing", onoff(), S.state.showPing !== false, 0.9), "the ms counter, top left") : "") +
      (has ? srow("Lock cursor to window", combo("lockCursor", onoff(), S.state.lockCursor !== false, 0.9), "for edge panning; Alt+Tab frees it") : "") +
      (installed("kr1") ? rulesRow() : "") +
      modLine() + why +
      `<div class="section-note ink">Close the game before changing co-op. ${removeNote}</div></div>`;
  }
  // The rules, classic_coop in rally-settings.txt (the launcher reads it back each
  // time). Two wood buttons as one radio group; the note for the pick, the credit always, then the saves note.
  // Home's rules line lands on the Rules row: centred in its scrolling page (never the stage
  // itself) and highlighted for a moment.
  const RULES_HL_MS = 2600;
  function rulesReveal(row) {
    if (!row) return;
    S.rulesHl = performance.now();
    row.classList.add("rs-hl");
    for (let p = row.parentElement; p && p.id !== "ui"; p = p.parentElement) {
      const o = getComputedStyle(p).overflowY;
      if ((o === "auto" || o === "scroll") && p.scrollHeight > p.clientHeight) {
        const r = row.getBoundingClientRect(), b = p.getBoundingClientRect();
        p.scrollTop += r.top - b.top - (b.height - r.height) / 2;
        break;
      }
    }
    setTimeout(() => { S.rulesHl = 0; document.querySelectorAll(".srow.rs-hl").forEach(e => e.classList.remove("rs-hl")); }, RULES_HL_MS);
  }
  function rulesRow() {
    const cur = rulesId(), running = !!G("kr1").running, off = running || !!S.rulesBusy;
    const radio = k => btn(RULES[k], "ruleset", { arg: k, scale: 0.9, cls: "sm rs-" + k, active: cur === k, disabled: off,
      attrs: `role="radio" aria-checked="${cur === k}" tabindex="${cur === k ? 0 : -1}"` });
    const note = running ? `<div class="section-note ink warn-note">Close the game before changing the rules.</div>`
      : S.rulesBusy ? `<div class="section-note ink">Saving…</div>`
      : S.rulesError ? `<div class="section-note ink warn-note">${esc(S.rulesError)}</div>` : "";
    // The row Home's rules line opened stays highlighted for RULES_HL_MS (through redraws)
    const hl = S.rulesHl && performance.now() - S.rulesHl < RULES_HL_MS ? " rs-hl" : "";
    return srow("Rules", `<div class="rs-pick" role="radiogroup" aria-label="Rules">${radio("okr")}${radio("classic")}</div>`, "the host's rules are everyone's rules", "rs-rules" + hl) + note +
      `<div class="section-note ink rs-note">${RULES_NOTE[cur]}</div>` +
      `<div class="section-note ink rs-credit">${esc(REBBB_CREDIT)}</div>` +
      `<div class="section-note ink">Switching never loses saves or kept hero levels. It applies the next time the game starts.</div>`;
  }
  function setRules(k) {
    if (!RULES[k] || S.rulesBusy || G("kr1").running || k === rulesId()) return;
    S.rulesBusy = true; S.rulesError = null; render();
    call("coop_options_set", { classicCoop: k === "classic" }).then(r => {
      S.rulesBusy = false; S.state.classicCoop = r.classicCoop === true; S.state.showPing = r.showPing; S.state.lockCursor = r.lockCursor; render();
      toast(`Rules: ${RULES[rulesId()]}. Takes effect the next time the game starts.`);
    }, e => { S.rulesBusy = false; S.rulesError = e && e.message ? e.message : String(e); render(); });
  }
  // Addons: what the game will load from rally-addons, read only. The kinds and
  // reasons come from the launcher's twin of the mod's own scan.
  const ADDON_KIND = {
    look: ["ok", "Look", "only on your screen; other players don't need it"],
    rules: ["warn", "Rules", "changes how the game plays: every player needs the same addon and version"],
    refused: ["off", "Refused", ""],
    unchecked: ["off", "Not checked", ""],
  };
  function loadAddons() {
    S.addonsBusy = true;
    call("addons_list", { game: "kr1" }).then(r => { S.addonsBusy = false; S.addons = r; render(); },
      e => { S.addonsBusy = false; S.addons = { error: e.message }; render(); });
  }
  // Turning a Rules addon on sends the pin shown on screen; Rally checks it against
  // the files on disk.
  function reask(a) { return a.reconsent ? Object.assign({}, a, { enabled: false, kind: a.rawKind, why: null }) : a; }
  function setAddon(a) {
    S.addonBusy = true; S.addonAsk = null; S.addonError = null; render();
    call("addons_set", { game: "kr1", id: a.id, on: !a.enabled, pin: a.enabled ? null : a.pin }).then(r => {
      S.addonBusy = false; S.addons = r; render();
      toast(`${a.name} is ${a.enabled ? "off" : "on"} the next time the game starts`);
    }, e => { S.addonBusy = false; S.addonError = e.message; render(); });
  }
  // "Add a mod": Rally opens its own file picker; the page never sends a path.
  function importAddon(mode) {
    S.addonBusy = true; S.addonError = null; S.addonImport = null; render();
    call("addons_import", { mode }).then(r => {
      S.addonBusy = false;
      if (r) { S.addonImport = r; S.addons = r.list; }
      render();
    }, e => { S.addonBusy = false; S.addonError = e.message; render(); });
  }
  const TESTED_NOTE = "Tested means it plays in co-op without desyncs. It is not a safety check.";
  function testedTag(a) {
    return a.tested ? `<span class="dot ok"></span>Tested in co-op` : `<span class="dot off"></span>Not tested in co-op`;
  }
  // Every name here came from a downloaded file: esc() inside <bdi> only (CM2.3).
  function importReport(r) {
    const list = (title, xs) => xs && xs.length ? `<div class="ink"><b>${title}</b> ${xs.slice(0, 12).map(x => `<bdi>${esc(x)}</bdi>`).join(", ")}${xs.length > 12 ? ` and ${xs.length - 12} more` : ""}</div>` : "";
    const script = r.customScriptLine ? `<div class="ink">settings.lua still starts the script itself: <bdi>${esc(r.customScriptLine)}</bdi>. Remove that line, or the script runs twice.` +
      `<div class="ask-row">${btn("Remove that line", "addonclearscript", { scale: 0.5, cls: "sm", disabled: !!S.addonBusy })}</div></div>` : "";
    return `<div class="section-note ink">Added <bdi>${esc(r.name)}</bdi> (${esc(r.id)}), switched off: ${r.copied.length} file${r.copied.length === 1 ? "" : "s"}` +
      `${r.unchanged ? `, ${r.unchanged} unchanged game files left out` : ""}. ${r.kind === "rules" ? testedTag(r) + ". " + TESTED_NOTE : ""} Only add mods from places you trust.</div>` +
      `<div class="section-note">${list("Not imported:", r.notImported)}${list("Program files Rally doesn't use:", r.programFiles)}${list("Files of a type the game doesn't use:", r.otherTypes)}${script}</div>`;
  }
  // Adding other mods and towers doesn't work yet, so the tab is greyed out with
  // a Coming soon badge and its controls are off. addonsTab and the C# handlers stay for later.
  const ADDONS_SOON = true;
  const SOON_BADGE = `<span class="soon-badge">Coming soon</span>`;
  function addonsSoon() {
    const off = { scale: 0.6, cls: "sm", disabled: true, title: "Coming in a future update" };
    return `<div class="addons-soon">${SOON_BADGE}` +
      `<div class="section-note ink">Adding other mods and towers to the game is coming in a future update. Until then it is switched off.</div>` +
      `<div class="save-row">${btn("Add a mod", "addonimport", Object.assign({ arg: "file" }, off))}${btn("Add a folder", "addonimport", Object.assign({ arg: "folder" }, off))}` +
      `${btn("Add scripts", "addonimport", Object.assign({ arg: "scripts" }, off))}${btn("Refresh", "addonsrefresh", off)}${btn("Open folder", "addonsopen", off)}</div></div>`;
  }
  function addonsTab() {
    const head = `<div class="mod-only">Rally · addons for Kingdom Rush</div>`;
    if (!installed("kr1")) return head + `<div class="section-note ink">Addons are for Kingdom Rush, which wasn't found on this PC.</div>`;
    const r = S.addons;
    if (!r) {
      if (!S.addonsBusy) setTimeout(loadAddons, 0);
      return head + `<div class="section-note ink">Reading your addons…</div>`;
    }
    const busy0 = !!S.addonBusy;
    const buttons = `<div class="save-row">${btn("Add a mod", "addonimport", { arg: "file", scale: 0.6, cls: "sm", disabled: busy0, title: "A mod you downloaded: its .exe, .zip or .love" })}` +
      `${btn("Add a folder", "addonimport", { arg: "folder", scale: 0.6, cls: "sm", disabled: busy0, title: "A mod you unpacked into a folder" })}` +
      `${btn("Add scripts", "addonimport", { arg: "scripts", scale: 0.6, cls: "sm", disabled: busy0, title: "Script files a mod put in the game's save folder" })}</div>` +
      `<div class="save-row">${btn("Refresh", "addonsrefresh", { scale: 0.6, cls: "sm" })}${btn("Open folder", "addonsopen", { scale: 0.6, cls: "sm", title: "Opens the addons folder" })}</div>`;
    if (r.error) return head + `<div class="section-note ink warn-note">Couldn't read the addons: ${esc(r.error)}</div>` + buttons;
    const where = `<div class="section-note ink">Addons go in <b>${esc(r.folder)}</b>, one folder each with an addon.json.</div>`;
    const note = r.note ? `<div class="section-note ink warn-note">${esc(r.note)}</div>` : "";
    if (!r.exists) return head + `<div class="section-note ink">No addons yet.</div>` + where + note + buttons;
    // Rule C1: past a cap every addon is off and nothing is listed, so the note alone says why.
    if (r.capped) return head + note + where + buttons;
    const rows = r.addons.map(a0 => {
      // An addon whose kind or files changed since approval is on in enabled.json but the
      // game refuses it. Asking again shows it as the off addon it now is, with its new kind.
      const a = a0.reconsent && S.addonAsk === a0.id ? reask(a0) : a0;
      const [dot, label, about] = ADDON_KIND[a.kind] || ADDON_KIND.unchecked;
      const why = a.why === "it changes the co-op mod" ? "This addon changes the co-op mod; it can't load." : a.why;
      const text = `${label} · ${a.kind === "look" || a.kind === "rules" ? about : why || ""}`;
      // A Rules addon past the list's hash budget has no pin yet, so there is nothing to say yes to.
      const unpinned = a.kind === "rules" && !a.pin;
      const canOn = (a.kind === "look" || a.kind === "rules") && !a.blocked && !unpinned, busy = !!S.addonBusy;
      const offWhy = unpinned ? "Too many add-on files to check at once; turn another off or refresh" : "Can't load: " + (a.blocked || why || "");
      const again = reask(a), canAgain = (again.kind === "look" || again.kind === "rules") && !a.blocked && !!a.pin;
      const sw = a.enabled ? btn("Turn off", "addontoggle", { arg: a.id, scale: 0.5, cls: "sm", disabled: busy }) +
          (a.reconsent ? btn("Ask again", "addonreask", { arg: a.id, scale: 0.5, cls: "sm", disabled: busy || !canAgain, title: canAgain ? "Turn it on again as it is now" : "Can't load: " + (a.blocked || "its files can't be checked now; refresh") }) : "")
        : btn("Turn on", "addontoggle", { arg: a.id, scale: 0.5, cls: "sm", disabled: busy || !canOn, title: canOn ? "" : offWhy });
      // A Rules addon runs code and changes gameplay. Turning one on shows the consent
      // warning (Look addons run no code) and notes that friends must match.
      const consent = a.enabled || a.kind !== "rules" ? "" : `<b>This add-on runs code on your PC with the same access you have, including your files and your Steam account while the game runs. Only turn it on if you trust where it came from.</b> `;
      const ask = S.addonAsk === a.id
        ? `<div class="ink kind ask">${consent}${a.enabled ? "Every player must turn it off too" : `Every player needs it on too, at v${esc(a.version)}`}, or the game refuses the join. ${testedTag(a)}. ${TESTED_NOTE}` +
          `<div class="ask-row">${btn(a.enabled ? "Turn off" : "Turn on", "addonset", { arg: a.id, scale: 0.5, cls: "sm", disabled: busy })}${btn("Cancel", "addoncancel", { scale: 0.5, cls: "sm" })}</div></div>`
        : `<div class="ink kind"><span class="dot ${dot}"></span>${esc(text)}${a.kind === "rules" ? " · " + testedTag(a) : ""}${a.blocked ? " · Can't turn on: " + esc(a.blocked) : unpinned && !a.enabled ? " · " + esc(offWhy) : ""}</div><div class="sw">${sw}</div>`;
      // <bdi>: a name's own direction marks can't reorder the rest of the line.
      return `<div class="srow"><div class="k ink"><bdi>${esc(a.name)}</bdi><small>v${esc(a.version)} · ${esc(a.id)} · ${a.enabled ? "On" : "Off"}</small></div>${ask}</div>`;
    }).concat(r.others.map(o =>
      `<div class="srow"><div class="k ink"><bdi>${esc(o.folder)}</bdi><small>folder</small></div><div class="ink kind"><span class="dot off"></span>${esc(o.why)}</div></div>`)).join("");
    const rules = r.addons.filter(a => a.enabled && a.kind === "rules").length;
    const summary = rules ? `<div class="section-note ink warn-note">${rules} Rules addon${rules > 1 ? "s" : ""} on: every player needs the same Rules addons at the same versions, or the game refuses the join.</div>` : "";
    const unread = r.enabledUnreadable ? `<div class="section-note ink warn-note">enabled.json isn't a list the game can read, so every addon is off. Delete it to start over.</div>` : "";
    // Show the tested disclaimer wherever a Tested tag appears.
    const testedNote = r.addons.some(a => a.kind === "rules") ? `<div class="section-note ink">${TESTED_NOTE}</div>` : "";
    // The list takes the room the notes leave above the buttons, and scrolls inside it.
    return `<div class="addons-tab">` + head + (S.addonImport ? importReport(S.addonImport) : "") + (rows ? `<div class="games-list addons-list">${rows}</div>` : `<div class="section-note ink">The folder has no addons.</div>`) +
      testedNote + summary + unread + note +
      // <bdi>: a refusal can name an entry from a downloaded file.
      (S.addonError ? `<div class="section-note ink warn-note"><bdi>${esc(S.addonError)}</bdi></div>` : "") +
      `<div class="section-note ink">New addons start off. Close the game before switching; changes count the next time it starts.</div></div>` +
      buttons;
  }
  function gamesTab() {
    const rows = order().map(k => {
      const info = G(k), has = installed(k);
      const where = has ? info.folder + (info.located ? " (picked by hand)" : "") : info.problem ? `Found, but ${info.problem}` : "Not found on this PC";
      return `<div class="srow"><div class="k ink">${esc(info.title)}<small class="path">${esc(where)}</small></div>` +
        `<div style="display:flex;gap:6px">${btn(has ? "Change…" : "Locate…", "modal", { arg: "locate", scale: 0.6, cls: "sm" })}</div></div>`;
    }).join("");
    return `<div class="games-list paths">${rows}</div><div class="section-note ink">Found through your Steam libraries. Saves are never touched.</div>` +
      `<div class="save-row">${btn("Rescan", "rescan", { scale: 0.6, cls: "sm" })}${btn("Open logs", "logs", { scale: 0.6, cls: "sm", disabled: !installed("kr1"), title: "Opens the Kingdom Rush folder, where the co-op log files are" })}</div>`;
  }
  // The launcher's own settings (launcher.json), saved as soon as they change.
  const PRIVACY = "With checks on, the launcher asks GitHub for the mod's latest release when it starts, at most every 6 hours. " +
    "That shows GitHub your IP address; nothing else is sent. With checks off it never asks, and Check now and Update are off too.";
  function launcherTab() {
    const on = S.state.checkUpdates !== false;
    return `<div class="mod-only">Launcher · not game settings</div>` +
      srow("Check for updates", combo("checkUpdates", onoff(), on, 0.9), "from the mod's release page") +
      srow("Version", `<span class="ink">v${esc(S.state.launcherVersion)} · ${esc(updateLine())}</span>`) +
      (updateControls("game") ? `<div class="upd-row ink">${updateControls("game")}</div>` : "") +
      `<div class="section-note ink">${esc(PRIVACY)}</div>` +
      (canCheck() ? `<div class="save-row">${btn("Check now", "checknow", { scale: 0.6, cls: "sm" })}</div>` : "") +
      `<div class="section-note ink">Uninstall removes the launcher, its settings and its shortcuts. Co-op stays in your games unless you remove it in Settings, Rally first.</div>` +
      `<div class="save-row">${btn("Uninstall Rally", "uninstall", { scale: 0.6, cls: "sm", disabled: !!S.uninstalling || !!uninstallBusy(), title: uninstallBusy() || "" })}</div>` +
      (uninstallBusy() ? `<div class="section-note ink">${esc(uninstallBusy())}</div>` : "");
  }
  // No uninstall while an update downloads or co-op is being changed.
  function uninstallBusy() {
    if (S.updBusy) return "Uninstall waits until the launcher update has finished.";
    if (S.modBusy) return "Uninstall waits until co-op has finished installing, updating or removing.";
    return null;
  }
  // The mod's in-game ms counter: rally-settings.txt in Kingdom Rush's save folder.
  function setShowPing(on) {
    call("coop_options_set", { showPing: on }).then(r => {
      S.state.showPing = r.showPing; render();
      toast(r.showPing ? "The ms counter shows in game" : "The ms counter is hidden in game");
    }, e => { render(); fail(e); });
  }
  // lock_cursor in the same file (default on; the mod keeps the cursor in the window for edge panning).
  function setLockCursor(on) {
    call("coop_options_set", { lockCursor: on }).then(r => {
      S.state.lockCursor = r.lockCursor; render();
      toast(r.lockCursor ? "The cursor stays in the game window" : "The cursor can leave the game window");
    }, e => { render(); fail(e); });
  }
  function setChecks(on) {
    call("update_settings", { checkUpdates: on }).then(r => {
      S.state.checkUpdates = r.checkUpdates;
      S.updAsk = false; S.updError = null;
      return call("update_check", { now: false }).then(u => { S.updates = u; render(); });
    }, fail);
  }
  function screenSettings() {
    const tabs = [["display", "Display"], ["sound", "Sound"], ["language", "Language"], ["coop", "Rally"], ["addons", "Add-ons"], ["games", "Games"], ["launcher", "Launcher"]];
    const titles = { display: "Display", sound: "Sound", language: "Language", coop: "Rally", addons: "Add-ons", games: "Games", launcher: "Launcher" };
    const tabBtn = (k, l) => k === "addons" && ADDONS_SOON
      ? btn(l, "tab", { arg: k, scale: 0.85, active: S.tab === k, cls: "soon", title: "Coming soon: adding other mods and towers comes in a future update" }).replace(/<\/button>$/, SOON_BADGE + "</button>")
      : btn(l, "tab", { arg: k, scale: 0.85, active: S.tab === k });
    return `<div class="screen chrome-${chrome()}"><div class="side">${tabs.map(([k, l]) => tabBtn(k, l)).join("")}</div>` +
      panel("panel", 1, "settings-panel", `<div class="tab-title" style="top:41px;font-size:26px">${titles[S.tab] || ""}</div><div class="content" style="${inset(PANEL_IN, 1)}">${settingsBody()}</div>`) + `</div>`;
  }
  function loadSettings(game) {
    S.settingsGame = game; S.settings = null; S.settingsInfo = null; S.dirty = new Set();
    render();
    call("settings_load", { game }).then(r => {
      if (S.settingsGame !== game) return;
      S.settings = r.values; S.settingsInfo = r; render();
    }, e => {
      if (S.settingsGame !== game) return;
      S.settings = null; S.settingsInfo = { error: e.message }; render();
    });
    if (!S.modes) call("display").then(r => { S.modes = r; render(); }, () => {});
  }
  function setSetting(k, v) { S.settings[k] = v; S.dirty.add(k); }

  // ---------- Changelog ----------
  // The list is built with textContent only (the file can come from a download).
  function updateLine() {
    const u = S.updates;
    if (S.checking) return "Checking for updates…";
    if (S.updNote) return S.updNote;
    if (!u) return "";
    const when = u.checked ? ` · checked ${u.checked}` : "";
    if (u.state === "newer") return `Update available: v${u.latest}. You have v${u.current}.`;
    if (u.state === "same") return `You're up to date (v${u.current})${when}.`;
    if (u.state === "older") return `You have v${u.current}${when}.`;
    return (u.message || "Couldn't check for updates.") + when;
  }
  // Update to a newer release: one click asks, the second downloads, checks and restarts.
  // The page passes nothing to the launcher: it picks the release, checks the signature,
  // the checksum and every file itself.
  // mode: "plain" (no-art page), "game" (inside a game panel: the game's own buttons), else the
  // launcher's own pill buttons (Changelog).
  function updateControls(mode) {
    const u = S.updates, plain = mode === "plain", game = mode === "game";
    const pri = plain ? "p" : "pillbtn sm", sec = plain ? "p" : "ghostbtn";
    const b = (cls, label, act, arg, disabled) => game
      ? btn(label, act, { arg, scale: 0.75, cls: "sm", disabled })
      : `<button class="${cls}" data-act="${act}"${arg ? ` data-arg="${arg}"` : ""} ${disabled ? "disabled" : ""}>${esc(label)}</button>`;
    if (S.updBusy) return `<span class="upd-note">${S.updBusy === "restarting" ? "Restarting with the new version…" : `Downloading and checking v${esc(u.latest)}… the launcher restarts when it's ready.`}</span>`;
    let h = "";
    if (u && u.state === "newer") {
      h = S.updAsk
        ? `<span class="upd-note">Download v${esc(u.latest)}, check it and restart the launcher? Co-op in your games is updated after the restart, so close them first.</span>` +
          b(pri, game ? "Update" : "Update and restart", "updgo") + b(sec, "Cancel", "updask", "no")
        // A game button holds a short word; the Version line beside it names the version.
        : b(pri, game ? "Update" : `Update to v${u.latest}`, "updask", "", !!S.modBusy);
    }
    // The last check failed, so the line above is from the check before it.
    if (u && u.message && /^(newer|same|older)$/.test(u.state)) h += `<span class="upd-note">${esc(u.message)}</span>`;
    if (S.updError) h += `<span class="upd-note warn">${esc(S.updError)}</span>` +
      (S.state && S.state.releasePage ? b(sec, "Release page", "relpage") : "");
    return h;
  }
  const canCheck = () => S.updates && S.updates.state !== "off" && S.updates.state !== "disabled" && !S.checking && !S.updBusy;
  function screenChangelog() {
    return `<div class="main changelog ${drawnScreen === "changelog" ? "" : "enter"}"><div class="clog-head"><h2>What's new</h2>` +
      `<div class="clog-status"><span id="clog-status"></span>${canCheck() ? `<button class="pillbtn sm" data-act="checknow">Check now</button>` : ""}${updateControls()}</div></div>` +
      `<div class="clog-list" id="clog"></div></div>`;
  }
  function el(tag, cls, text) {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }
  function fillChangelog() {
    const box = document.getElementById("clog"), status = document.getElementById("clog-status");
    if (status) status.textContent = updateLine();
    if (!box) return;
    box.textContent = "";
    const c = S.changelog;
    if (!c) { box.appendChild(el("div", "clog-empty", "Reading the changelog…")); return; }
    if (c.error) { box.appendChild(el("div", "clog-empty", c.error)); return; }
    const cur = String(c.current).split(".").map(Number);
    const cmp = v => { const a = v.split(".").map(Number); for (let i = 0; i < 3; i++) if (a[i] !== cur[i]) return a[i] - cur[i]; return 0; };
    const SECTIONS = [["new", "New"], ["fixed", "Fixed"], ["known", "Known issues"]];
    (c.entries || []).forEach(e => {
      const item = el("div", "clog-item" + (e.big ? " big" : ""));
      const ic = el("div", "clog-ico");
      ic.innerHTML = icon(e.big ? "spark" : (e.fixed && e.fixed.length && !(e.new && e.new.length)) ? "fix" : "tag");   // fixed markup, no entry text
      item.appendChild(ic);
      const body = el("div", "clog-body");
      const top = el("div", "clog-top");
      top.appendChild(el("span", "clog-ver", e.version ? "Version " + e.version : "Next version"));
      const tags = [];
      if (e.big) tags.push(["Big update", "accent"]);
      if (e.new && e.new.length) tags.push(["Update", ""]);
      if (e.fixed && e.fixed.length) tags.push(["Fix", ""]);
      if (!e.version) tags.push(["In the works", "off"]);
      else if (cmp(e.version) > 0) tags.push(["Available", "accent"]);
      else if (cmp(e.version) === 0) tags.push(["Installed", "ok"]);
      tags.forEach(([t, k]) => top.appendChild(el("span", "tag " + k, t)));
      body.appendChild(top);
      if (e.big && e.headline) body.appendChild(el("div", "clog-headline", e.headline));
      if (e.both) body.appendChild(el("div", "clog-both", "Every player needs this version."));
      SECTIONS.forEach(([k, label]) => {
        if (!e[k] || !e[k].length) return;
        const sec = el("div", "clog-sec");
        sec.appendChild(el("b", null, label));
        const ul = el("ul");
        e[k].forEach(b => ul.appendChild(el("li", null, b)));
        sec.appendChild(ul);
        body.appendChild(sec);
      });
      body.appendChild(el("div", "clog-meta", "Rally team" + (e.date ? " · " + e.date : " · not released yet")));
      item.appendChild(body);
      box.appendChild(item);
    });
  }
  // The game's own title lettering, if a found game has it (read from the install at run time).
  function gameFont() {
    if (document.getElementById("gamefont")) return;
    const k = order().find(g => installed(g) && G(g).font);
    const url = k && G(k).font;
    if (!url || !/^https:\/\/font\.launcher\.example\/[a-z0-9]+\/[A-Za-z0-9._-]+\/ObelixPro\.ttf$/.test(url)) return;
    const st = document.createElement("style");
    st.id = "gamefont";
    st.textContent = `@font-face { font-family: GameTitle; src: url("${url}") format("truetype"); }`;
    document.head.appendChild(st);
  }
  let extrasLoaded = false;
  function loadExtras() {
    if (extrasLoaded) return;
    extrasLoaded = true;
    call("update_check", { now: false }).then(r => { S.updates = r; render(); }, () => {});
    call("changelog").then(r => { S.changelog = r; render(); }, e => { S.changelog = { error: e.message }; render(); });
  }

  // ---------- About ----------
  // Where text may go on the book art, in the frame's own pixels. Measured on the
  // KR1, Frontiers and Origins books, which share this layout: inside the vine borders, clear
  // of the left page's corner flourish, above the name plate (left) and the ornament (right).
  const BOOK_LEFT = [250, 98, 340, 368], BOOK_RIGHT = [708, 98, 352, 360], BOOK_PLATE = [300, 478, 194, 46];
  const BOOK_FS = 15, BOOK_FS_MIN = 11;
  const box = (r, sc) => `left:${r[0] * sc}px;top:${r[1] * sc}px;width:${r[2] * sc}px;height:${r[3] * sc}px`;
  // The pages' text steps down in size until both fit their boxes, so no string runs onto the
  // art; both pages keep one size. The stage scales as a whole, so this holds at every window size.
  function fitBook() {
    const pages = Array.from(document.querySelectorAll(".book .page"));
    const over = p => p.scrollHeight > p.clientHeight + 1 || p.scrollWidth > p.clientWidth + 1;
    let fs = BOOK_FS;
    pages.forEach(p => { p.style.fontSize = fs + "px"; });
    while (fs > BOOK_FS_MIN && pages.some(over)) {
      fs -= 0.5;
      pages.forEach(p => { p.style.fontSize = fs + "px"; });
    }
  }
  // The About book's pitch and the version's feature list, also the plain About's pitch.
  const ABOUT_PITCH = "Play Kingdom Rush, Frontiers and Origins together on one world map, each on your own PC, over Steam.";
  const ABOUT_FEATURES = [
    "One world map for all three games",
    "45 heroes from every game",
    "KR1 heroes keep XP; 5 skill slots",
    "3-game Gnome Shop, 12 personal items",
    "Split gold; donate to teammates",
    "Rain of Fire / Lightning Bolt upgrade toggle",
    "One Kingdom Rebalanced or Classic Co-op",
    "Up to 6 players",
  ];
  function screenAbout() {
    const g = chrome(), sc = 1;
    const [w] = size(g, "book", sc);
    return `<div class="screen">` + panel("book", sc, "book", `
      <div class="page" style="${box(BOOK_LEFT, sc)}">
        <h2>Rally</h2>
        <p>${esc(ABOUT_PITCH)}</p>
        <h3>In this version</h3>
        <ul class="feats">${ABOUT_FEATURES.map(f => `<li>${esc(f)}</li>`).join("")}</ul>
        ${discordLink() ? `<p>${discordLink()}</p>` : ""}
      </div>
      <div class="plate" style="${box(BOOK_PLATE, sc)}">Launcher v${esc(S.state.launcherVersion)}</div>
      <div class="page" style="${box(BOOK_RIGHT, sc)}">
        <h3 class="first">Credits</h3>
        <p class="rs-credit">${esc(REBBB_CREDIT)}</p>
        <p class="fine">Fan-made; not made or endorsed by Ironhide Game Studio.</p>
        <h3>What this launcher changes</h3>
        <ul>
          <li>Writes only the settings you save into the game's settings file.</li>
          <li>Keeps copies of the game pictures it shows in its own folder.</li>
          <li>Install keeps a copy of the original game file, then puts co-op in.</li>
        </ul>
        <h3>Taking co-op out</h3>
        <p>Settings, Rally, Remove (or Steam's "Verify integrity of game files") puts back the original. Your saves are not touched.</p>
        <h3>Help</h3>
        <p>Something wrong? Settings → Games → Open logs, and send the two co-op log files with your report.</p>
      </div>`, `left:${(STAGE_W - w) / 2}px`) + `</div>`;
  }

  // ---------- modal (locate) ----------
  const MOD_ASK = {
    install: ["Install co-op", n => `Install co-op into ${n}? The launcher changes the game's own file and keeps a copy of the original next to it first. Close the game before you go on.`, "Install"],
    update: ["Update co-op", n => `Put the new co-op version into ${n}? Every player needs the same version to play together. Close the game before you go on.`, "Update"],
    remove: ["Remove co-op", n => `Take co-op out of ${n} and put back the original game file? Your saves are not touched. Close the game before you go on.`, "Remove"],
  };
  // The games the asked action changes (every found game that needs it), named for the modal.
  const modAskNames = a => { const l = modTargets(a); return l.length ? gameNames(l) : "Kingdom Rush"; };
  function modal() {
    const ask = S.modal && S.modal.indexOf("mod-") === 0 ? MOD_ASK[S.modal.slice(4)] : null;
    if (S.modal !== "locate" && !ask) return "";
    const g = chrome(), sc = 0.82;
    const [w, h] = size(g, "panel_wide", sc);
    const close = `<button class="close-x" data-act="modal" data-arg="" style="right:${44 * sc}px;top:${46 * sc}px" aria-label="Close">${spr(g, "close", 1)}<span class="h">${spr(g, "close_hover", 1)}</span></button>`;
    const title = ask ? ask[0] : "Locate a game";
    const body = ask ? `<div class="note ink" style="font-size:16px">${esc(ask[1](modAskNames(S.modal.slice(4))))}</div>`
      : `<div class="note ink" style="font-size:16px">Choose the game's folder, the one with its .exe in it. The launcher checks the file is a supported game before using it.</div>`;
    const actions = (ask ? btn(ask[2], "mod", { arg: S.modal.slice(4) }) : btn("Browse…", "browse")) + btn("Cancel", "modal", { arg: "" });
    return `<div class="backdrop" data-act="modal" data-arg=""></div>` +
      panel("panel_wide", sc, "modal", close + `<div class="tab-title" style="top:${13 * sc}px;font-size:19px">${esc(title)}</div>` +
        `<div class="content" style="${inset(PANEL_WIDE_IN, sc)}">${body}<div class="actions">${actions}</div></div>`, `margin-left:${-w / 2}px;margin-top:${-h / 2}px`);
  }

  // ---------- no game art: plain on purpose ----------
  function renderPlain() {
    const tabs = [["games", "Home"], ["settings", "Settings"], ["changelog", "What's new"], ["about", "About"]];
    const list = found();
    let body;
    if (S.s === "changelog") {
      body = `<h2>What's new</h2><div id="clog-status"></div><div class="upd-row">${updateControls("plain")}</div><div class="clog-list" id="clog"></div>`;
    } else if (S.s === "settings") {
      body = `<h2>Settings</h2><div>${list.length ? "Game settings show here once the launcher can read the game's own pictures." : "Game settings show here once a game is found."}</div>
        <div style="margin-top:14px"><button class="p" data-act="browse">Locate game folder…</button></div>
        <h2 style="margin-top:22px">Launcher</h2><label class="pcheck"><input type="checkbox" data-set="checkUpdates" ${S.state.checkUpdates !== false ? "checked" : ""}> Check for updates</label>
        <div class="how">${esc(PRIVACY)}</div>`;
    } else if (S.s === "about") {
      body = `<h2>Rally</h2><div>${esc(ABOUT_PITCH)}</div><ul>${ABOUT_FEATURES.map(f => `<li>${esc(f)}</li>`).join("")}</ul>` +
        `<div>Launcher ${esc(S.state.launcherVersion)}. A fan-made co-op mod, not made or endorsed by Ironhide Game Studio. You need your own copy of each game.</div>` +
        `<div class="how rs-credit">${esc(REBBB_CREDIT)}</div>`;
    } else {
      const head = list.length
        ? `<h2>Game pictures could not be read</h2><div>The launcher uses each game's own pictures and draws nothing in their place. Play still works.</div>`
        : `<h2>No supported game found</h2><div>The launcher looks for Kingdom Rush, Kingdom Rush Frontiers and Kingdom Rush Origins in your Steam libraries.</div>`;
      body = head + `
        <div style="margin-top:14px"><button class="p" data-act="browse">Locate game folder…</button>
        &nbsp; <button class="plink" data-act="how">How does detection work?</button></div>
        ${S.howOpen ? `<div class="how">The launcher reads Steam's list of library folders and looks in each one for the games' install folders and their .exe files. A game installed outside Steam, or in a library Steam no longer lists, is not found: use <b>Locate game folder…</b> and pick the folder that holds the game's .exe. Nothing is changed by looking.</div>` : ""}
        <div class="ptiles">${order().map(k => `<div class="ptile"><b>${esc(G(k).title)}</b><div class="pthumb">${installed(k) ? "FOUND" : "NOT FOUND"}</div>` +
          `<button class="p" data-act="play" data-arg="${k}" ${installed(k) ? "" : "disabled"}>Play</button></div>`).join("")}</div>`;
    }
    return `<div class="plain-ui"><div class="ptop"><b>Rally</b><span class="pnav">${tabs.map(([k, l]) =>
      `<button class="${S.s === k ? "active" : ""}" data-act="nav" data-arg="${k}">${l}</button>`).join("")}</span></div><div class="pbody">${body}</div></div>`;
  }

  // ---------- startup: the first scan ----------
  // No game art is read yet, so the launcher's own dark and gold, and a bar that moves while
  // the launcher looks (the scan reports no steps, so the bar doesn't claim a percentage).
  const BOOT_NOTE = "Fan-made co-op for the games on your PC. Not made or endorsed by Ironhide Game Studio.";
  function bootScreen() {
    const err = S.error && S.preview !== "loading";
    return `<div class="boot"><div class="boot-glow"></div><div class="boot-card">` +
      `<div class="boot-brand"><div class="boot-mark"></div><div class="boot-title">Rally <span>· Co-op Launcher</span></div></div>` +
      `<div class="boot-step ink">${err ? "Something went wrong" : esc(bootText()[0])}</div>` +
      (err ? `<div class="boot-sub warn">${esc(S.error)}</div>`
        : `<div class="boot-bar"><i></i></div><div class="boot-sub">${esc(bootText()[1])}</div>`) +
      `</div><div class="boot-foot">${esc(BOOT_NOTE)}</div></div>`;
  }
  // The world map is built while this screen shows (world_status, fixed texts and a
  // number only); updated in place so the bar's animation never restarts.
  function bootText() {
    const w = S.world;
    if (w && w.state === "building") return [`Building the world map… ${Math.round(100 * Math.max(0, w.step) / w.steps)}%`, "The first start builds the world map from your games. Later starts skip this."];
    if (w && w.state === "built") return ["World map ready", "The first start builds the world map from your games. Later starts skip this."];
    return ["Looking for your games…", "The first start also reads each game's pictures, which takes a few seconds."];
  }
  function syncBootWorld() {
    if (S.state || (S.error && S.preview !== "loading")) return;
    const step = document.querySelector(".boot .boot-step"), sub = document.querySelector(".boot .boot-sub");
    if (!step || !sub) return;
    const [a, b] = bootText();
    if (step.textContent !== a) step.textContent = a;
    if (sub.textContent !== b) sub.textContent = b;
  }
  function discordLink() {
    return S.state && (S.state.discord || S.previewDiscord) ? `<button class="dlink" data-act="discord">Join the Discord</button>` : "";
  }


  // ---------- render ----------
  function render() {
    const stage = document.getElementById("stage");
    const loading = !S.state || S.preview === "loading";
    const plain = !loading && withArt().length === 0;
    document.body.classList.toggle("plain", plain);
    if (loading) {
      stage.innerHTML = bootScreen();
    } else if (plain) {
      if (S.s === "coop") S.s = "games";
      stage.innerHTML = renderPlain() + (S.toast ? `<div class="toast" style="color:#fff">${esc(S.toast)}</div>` : "");
    } else {
      if (!document.getElementById("bgroot")) stage.innerHTML = `<div id="bgroot"></div><div id="ui"></div><div id="lcroot"></div><div id="wbroot"></div>`;
      const scr = { games: screenGames, coop: screenCoop, settings: screenSettings, changelog: screenChangelog, about: screenAbout }[S.s] || screenGames;
      // Home has no Friends column and keeps no room for one.
      let fafter = "";
      // A rules radio keeps the keyboard focus through a redraw (Settings' own reads answer after the rules line opened it).
      const fa = document.activeElement, rf = fa && fa.closest && fa.closest('.rs-pick [role="radio"]') ? fa.dataset.arg : "";
      document.getElementById("ui").innerHTML = topbar() + scr() + modal() + fafter +
        (S.toast ? `<div class="toast">${esc(S.toast)}</div>` : "");
      // Home's rules line asked for the focus on the picked rules: given at the first redraw that has them.
      const rk = rf ? document.querySelector(`.rs-pick [data-arg="${rf}"]`) : S.rulesFocus && S.s === "settings" ? document.querySelector('.rs-pick [aria-checked="true"]') : null;
      const fromLine = !rf && !!rk;
      if (rk || S.s !== "settings") S.rulesFocus = false;
      if (rk) rk.focus();
      if (fromLine) rulesReveal(rk.closest(".srow"));
      ensureBg();
      syncLaunchCard();
      syncWorldBar();
    }
    if (S.s === "changelog" && !loading) fillChangelog();
    if (S.s === "about" && !loading && !plain) fitBook();
    if (S.s === "games" && !loading && !plain) { fit(); fitTitles(); fitMarkers(); }   // fit first: the nav's place (--wb-clear)
    // Only Home with art shows progress; the plain page never asks.
    if (S.s === "games" && !loading && !plain && drawnScreen !== "games") progressWant = true;
    if (!loading && !plain) askProgress();
    if (!loading && !plain) fitLabels(stage);
    if (!loading && !plain) drawnScreen = S.s;
    fit();
  }
  function fit() {
    const s = Math.min(innerWidth / STAGE_W, innerHeight / STAGE_H);
    // A minimize can pass through a window 0 px on one side: keep the last fit, never Infinity or NaN.
    if (!(s > 0) || !isFinite(s)) return;
    wStageS = s;
    const st = document.getElementById("stage");
    st.style.transform = `scale(${s})`;
    st.style.left = `${(innerWidth - STAGE_W * s) / 2}px`;
    st.style.top = `${(innerHeight - STAGE_H * s) / 2}px`;
    // A window that isn't 16:9 (maximized over the taskbar, ultrawide, 16:10) leaves room beside or
    // above the stage: bx, by stage pixels on each side. The background covers the window (scaled
    // by cov about the stage's centre, style.css #bgroot) and full-window layers reach past the
    // stage by bx, by, so no bare window shows; the layout itself stays the stage's 1280 x 720.
    // That room starts at a fraction of a pixel, so one window pixel more on those sides keeps
    // the layers' smoothed edges outside the window (exact 16:9 needs none: cov 1, layout as is).
    const wide = innerWidth * STAGE_H > innerHeight * STAGE_W, tall = innerWidth * STAGE_H < innerHeight * STAGE_W;
    BX = wide ? (innerWidth / s - STAGE_W) / 2 + 1 / s : 0;
    BY = tall ? (innerHeight / s - STAGE_H) / 2 + 1 / s : 0;
    cov = wide ? (innerWidth + 2) / STAGE_W / s : tall ? (innerHeight + 2) / STAGE_H / s : 1;
    st.style.setProperty("--bx", `${BX}px`);
    st.style.setProperty("--by", `${BY}px`);
    st.style.setProperty("--cov", String(cov));
    // The window buttons keep their window size (3 x 46 px) while the stage scales: the stage
    // width they cover, plus a margin, for rows that must stay clear of them. The
    // buttons sit at the window's edge, BX past the stage's.
    st.style.setProperty("--wb-clear", `${Math.max(0, 3 * 46 + 16 - BX * s) / s}px`);
    syncWorld();
  }

  // Reads co-op's state from the injector (--status), for each found co-op game.
  function refreshMod() {
    const list = coopGames();
    Object.keys(S.mods).forEach(k => { if (!list.includes(k)) delete S.mods[k]; });
    if (!inst().available || S.modBusy) { S.mods = {}; return; }
    list.forEach(k => call("mod_status", { game: k }).then(r => { S.mods[k] = r; render(); },
      e => { delete S.mods[k]; S.modError = S.modError || e.message; render(); }));
  }
  function applyState(st, quiet) {
    if (st && worldLatest && (!st.world || (st.world.gen | 0) < (worldLatest.gen | 0))) st.world = worldLatest;
    S.state = st; S.scanning = false;
    progressWant = true;   // a scan can find or lose a game: progress again
    gameFont();
    afterUpdate(st);
    loadExtras();
    watchWorld();
    if (S.preview === "launch" && !S.launch && found().length) {
      // Screenshot preview: the card as it looks mid-way. Nothing is started.
      S.launch = { game: sel(), step: 2, total: 4, title: "Launching…", sub: G(sel()).title, done: false, fail: null,
        lines: [["*", "Checking game"], ["*", "Co-op files match this version"], ["*", "Starting through Steam"]] };
    }
    if (RALLY_PREVIEW && !S.rallyPreviewed && installed("kr1")) {
      S.rallyPreviewed = true;
      // Screenshot preview: the One Kingdom card from step L4, reading progress only. Nothing is
      // written or started.
      const R = S.launch = { rally: true, game: "kr1", set: rallySet(), lines: [], at: -1, pct: 0, title: "", sub: joinsLine(rallySet()), done: false, fail: null };
      rallyStep(R, 3, 0);
      rallyWatch(R, true);
    }
    if (quiet) { render(); return; }
    if (!st.mod) refreshMod();
    const list = found();
    if (!list.includes(S.settingsGame)) { S.settingsGame = null; S.settings = null; }
    if (S.s === "settings" && !S.settingsGame && list.length) { loadSettings(list[0]); return; }
    render();
  }
  // ---------- the world map build: a small bar while the launcher builds the sea ----------
  // between the three maps from the player's own games. world_status carries a state word and
  // step numbers only; the bar shows fixed texts, never a value from the launcher as HTML.
  const WORLD_POLL_MS = 400, WORLD_DONE_MS = 2500;
  function watchWorld() {
    if (S.worldWatch) return;
    S.worldWatch = true;
    const tick = async () => {
      let w;
      try { w = await call("world_status"); } catch (e) { return; }
      S.world = w;
      syncWorldBar();
      syncBootWorld();
      if (w.state === "building" || w.state === "idle") setTimeout(tick, WORLD_POLL_MS);
      else if (w.state === "built") setTimeout(() => { S.world = null; syncWorldBar(); }, WORLD_DONE_MS);
    };
    tick();
  }
  function syncWorldBar() {
    const root = document.getElementById("wbroot");
    if (!root) return;
    const w = S.world, show = w && (w.state === "building" || w.state === "built");
    if (!show) { if (root.firstChild) root.textContent = ""; return; }
    if (!root.firstChild) root.innerHTML = `<div class="wb"><div class="wb-t"></div><div class="wb-bar"><i style="width:0%"></i></div></div>`;
    const done = w.state === "built", pct = done ? 100 : Math.round(100 * Math.max(0, w.step) / w.steps);
    root.querySelector(".wb-t").textContent = done ? "World map ready" : `Building the world map… ${pct}%`;
    root.querySelector(".wb-bar i").style.width = pct + "%";
  }
  // Once per start: say what the last update did, and put co-op on the new version in each
  // game that had an older one (the launcher does it; the page only asks once).
  function afterUpdate(st) {
    const su = st.selfUpdate || {};
    if (!S.suSeen) {
      S.suSeen = true;
      if (su.failedTo) {
        S.updNote = su.failedTo === "unknown" ? `The last update didn't finish, so the launcher went back to v${st.launcherVersion}.`
          : `Update to v${su.failedTo} failed; you're still on v${st.launcherVersion}.`;
        S.toast = S.updNote;
      } else if (su.updatedFrom) {
        S.toast = `Updated to v${st.launcherVersion}`;
      }
      if (S.toast) { clearTimeout(toastTimer); toastTimer = setTimeout(() => { S.toast = null; render(); }, TOAST_MS * 2); }
    }
    if (su.reapplyDue && !S.reapplying) {
      S.reapplying = true; S.modBusy = "update";
      setTimeout(() => call("coop_reapply").then(r => {
        S.modBusy = null; S.mods = {};
        const res = r.reapply || [], bad = res.filter(x => x.result === "failed"), done = res.filter(x => x.result === "updated");
        if (bad.length) S.modError = bad.map(x => `Co-op wasn't updated in ${x.title}: ${x.message} Try Update in Settings, Rally.`).join(" ");
        else S.modNote = res.filter(x => x.message).map(x => x.message).join(" ") || null;
        applyState(r);
        if (done.length) toast(`Updated to v${st.launcherVersion}. Co-op in ${done.map(x => x.title).join(", ")} is on the new version too.`);
      }, e => { S.modBusy = null; S.modError = e.message; render(); }), 0);
    }
  }
  function scan(cmd) {
    return call(cmd || "scan").then(applyState, e => { S.error = e.message; render(); });
  }

  // ---------- actions ----------
  const ACT = {
    nav: a => {
      // Pick the settings game before drawing: Settings can't draw without one.
      if (a === "settings" && !S.settingsGame && found().length) {
        Object.assign(S, { s: a, modal: null }); writeHash(); loadSettings(found()[0]); return;
      }
      go({ s: a, modal: null });
    },
    tab: a => go({ tab: a }),
    modal: a => go({ modal: a || null }),
    noop: () => {},
    play: a => call("play", { game: a }).then(() => toast(`Starting ${G(a).title} through Steam…`), fail),
    detect: () => {
      const c = S.modes && S.modes.current;
      if (!c) return toast("Could not read your screen's resolution");
      setSetting("width", c[0]); setSetting("height", c[1]);
      toast(`Detected your screen: ${c[0]} x ${c[1]}`);
    },
    save: () => {
      const g = S.settingsGame, values = {};
      S.dirty.forEach(k => { values[k] = S.settings[k]; });
      call("settings_save", { game: g, values }).then(r => {
        S.dirty = new Set();
        if (S.settingsInfo) S.settingsInfo.exists = true;   // a missing file was just made
        toast(r.changed.length ? `Saved to ${G(g).title}'s settings` : "Nothing to change: the file already has these values");
      }, fail);
    },
    rescan: () => { S.modError = null; scan().then(() => toast("Looked through your Steam libraries again")); },
    modask: a => { if (MOD_ASK[a] && !S.modBusy) go({ modal: "mod-" + a }); },
    // One click changes every found game that needs it, one after another; the first
    // failure stops there (the games before it keep the change) and names the game.
    mod: async a => {
      if (!MOD_ASK[a] || S.modBusy || S.updBusy) return;
      const list = modTargets(a);
      if (!list.length) list.push("kr1");   // nothing to change: the launcher's own refusal says why
      S.modal = null; S.modBusy = a; S.modStep = null; S.modError = null; S.modNote = null; writeHash(); render();
      let last = null;
      const notes = [];
      for (let i = 0; i < list.length; i++) {
        if (list.length > 1) { S.modStep = [i + 1, list.length]; render(); }
        try {
          last = await call("mod_" + a, { game: list[i] });
          S.mods[list[i]] = last.mod;
          if (last.mod && last.mod.message) notes.push(last.mod.message);
        } catch (e) {
          S.modBusy = null; S.modStep = null; S.mods = {};
          S.modError = (list.length > 1 ? G(list[i]).title + ": " : "") + e.message;
          scan();
          return;
        }
      }
      S.modBusy = null; S.modStep = null; S.modNote = notes.join(" ") || null;
      applyState(last);
      toast({ install: "Co-op is installed", update: "Co-op is updated", remove: "Co-op is removed" }[a]);
    },
    logs: () => call("open_logs").catch(fail),
    addonsrefresh: () => { if (!S.addonsBusy) { S.addons = null; S.addonAsk = null; S.addonError = null; loadAddons(); render(); } },
    addontoggle: id => {
      const a = S.addons && S.addons.addons.find(x => x.id === id);
      if (!a || S.addonBusy) return;
      // Rules, and Not checked (the game follows its link and may well class it Rules), ask first.
      if (a.kind === "rules" || a.kind === "unchecked") { S.addonAsk = id; render(); return; }
      setAddon(a);
    },
    addonset: id => { const a = S.addons && S.addons.addons.find(x => x.id === id); if (a && !S.addonBusy) setAddon(S.addonAsk === id ? reask(a) : a); },
    addonreask: id => {
      const a = S.addons && S.addons.addons.find(x => x.id === id);
      if (!a || !a.reconsent || S.addonBusy) return;
      if (a.rawKind === "rules") { S.addonAsk = id; render(); return; }
      setAddon(reask(a));
    },
    addoncancel: () => { S.addonAsk = null; render(); },
    addonimport: mode => { if (!S.addonBusy) importAddon(mode); },
    addonclearscript: () => {
      if (S.addonBusy) return;
      S.addonBusy = true; render();
      call("addons_clear_script", { game: "kr1" }).then(r => {
        S.addonBusy = false; if (S.addonImport) S.addonImport.customScriptLine = null; render();
        toast(`Removed the line. The old settings.lua is kept as ${r.backup}`);
      }, e => { S.addonBusy = false; S.addonError = e.message; render(); });
    },
    addonsopen: () => call("addons_open", { game: "kr1" }).then(r =>
      toast(r.opened === "addons" ? "Opened your addons folder" : "No addons folder yet: opened the game's save folder. Make a folder named rally-addons there."), fail),
    browse: () => call("locate").then(r => {
      if (!r) return;
      S.modal = null; writeHash();
      applyState(r);
      toast("Found " + r.matched.map(k => G(k).title).join(", "));
    }, fail),
    how: () => { S.howOpen = !S.howOpen; render(); },
    launch: a => { if (installed(a)) { S.sel = a; launch(a); } },
    rally: () => { if (!rallyWhy()) rally(); },
    store: a => { if (a === "krf" || a === "kro") call("store_open", { game: a }).catch(fail); },
    launchclose: () => { if (S.launch && S.launch.done) { S.launch = null; render(); } },
    // Rally asks in its own window, then closes and removes itself.
    uninstall: () => {
      if (S.uninstalling || uninstallBusy()) return;
      S.uninstalling = true; render();
      call("launcher_uninstall", {}).then(() => { S.uninstalling = false; render(); },
        e => { S.uninstalling = false; render(); toast(e.message); });
    },
    checknow: () => {
      if (S.checking) return;
      S.checking = true; S.updError = null; render();
      call("update_check", { now: true }).then(r => { S.checking = false; S.updates = r; render(); },
        () => { S.checking = false; render(); });
    },
    updask: a => { if (!S.updBusy) { S.updAsk = a !== "no"; S.updError = null; render(); } },
    updgo: () => {
      if (S.updBusy || S.modBusy) return;
      S.updAsk = false; S.updBusy = true; S.updError = null; render();
      call("update_apply").then(() => { S.updBusy = "restarting"; render(); },
        e => { S.updBusy = false; S.updError = e.message; render(); });
    },
    relpage: () => call("update_page").catch(fail),
    discord: () => call("open_discord").catch(fail),
    // Home's dock tiles and markers: One Kingdom or one campaign.
    // On the world map a game's pin or card flies onto it (homeView); clicking the game shown does nothing.
    pick: a => {
      if (!(a === "rally" ? rallyHome() : installed(a))) return;
      if (a === homePick() && !(worldOv() && a !== "rally" && worldOwned(a) && homeView() !== a)) return;
      S.home = a;
      if (a !== "rally") S.sel = a;
      render();
    },
    // Back to the world map (one game found); a pin of a game not in the map.
    wback: () => toOverview(),
    // Home's rules line opens Settings, Rally, focus on the picked rules; the radios pick.
    rules: () => {
      S.tab = "coop"; S.rulesFocus = true; ACT.nav("settings");
    },
    ruleset: a => setRules(a),
    mkgone: a => {
      if (!["kr1", "krf", "kro"].includes(a)) return;
      toast(installed(a) ? `${SHORT(a)}'s map isn't ready yet.` : `${SHORT(a)} isn't on this PC. Its card has ${a === "kr1" ? "Locate…" : "the Steam store"}.`);
    },
  };

  const stage = document.getElementById("stage");
  stage.addEventListener("click", e => {
    const t = e.target.closest("[data-act]");
    if (!t || t.disabled) return;
    const f = ACT[t.dataset.act];
    if (f) f(t.dataset.arg);
  });
  stage.addEventListener("change", e => {
    const t = e.target, k = t.dataset.set;
    if (!k) return;
    const v = t.value;
    if (k === "settingsGame") { loadSettings(v); return; }
    if (k === "checkUpdates") { setChecks(t.type === "checkbox" ? t.checked : v === "true"); return; }
    if (k === "showPing") { setShowPing(v === "true"); return; }
    if (k === "lockCursor") { setLockCursor(v === "true"); return; }
    if (k === "res") { const [w, h] = v.split("x").map(Number); setSetting("width", w); setSetting("height", h); }
    else if (["fullscreen", "vsync", "large_pointer"].includes(k)) setSetting(k, v === "true");
    else if (k === "fps") setSetting("fps", Number(v));
    else if (["texture_size", "locale"].includes(k)) setSetting(k, v);
    render();
  });
  stage.addEventListener("input", e => {
    const t = e.target;
    if (t.dataset.range) {
      const k = t.dataset.range, v = Number(t.value) / 100;
      setSetting(k, v);
      stage.querySelector(`[data-fill="${k}"]`).style.width = `${Number(t.dataset.full) * v}px`;
      stage.querySelector(`[data-pct="${k}"]`).textContent = `${Math.round(v * 100)}%`;
      const save = stage.querySelector('[data-act="save"]');
      if (save && S.settingsInfo && S.settingsInfo.exists && !S.settingsInfo.error) save.disabled = false;
    }
  });
  // The top bar's nav moves with the window's size (--wb-clear), so Home's markers fit again.
  addEventListener("resize", () => { fit(); if (S.s === "games" && document.querySelector(".mk")) fitMarkers(); });
  // Esc on Home's zoomed world map: back to the overview (a dialog takes Esc first).
  addEventListener("keydown", e => { if (e.key === "Escape" && S.s === "games" && !S.modal && wView !== "overview") toOverview(); });
  // Left/Right move the focus between the two rules radios (Space/Enter picks, as any button).
  stage.addEventListener("keydown", e => {
    const t = e.target.closest && e.target.closest('.rs-pick [role="radio"]');
    if (!t || (e.key !== "ArrowLeft" && e.key !== "ArrowRight")) return;
    const all = Array.from(t.parentElement.querySelectorAll('[role="radio"]')), i = all.indexOf(t);
    const n = all[(i + (e.key === "ArrowRight" ? 1 : all.length - 1)) % all.length];
    if (n) { e.preventDefault(); n.focus(); }
  });
  // Back from the game: its co-op save may have changed.
  addEventListener("focus", () => { progressWant = true; askProgress(); });

  // ---------- the window's own title bar ----------
  // A press in the top 32 px where no control sits, or on the top edge, starts the system's own
  // move or size; the launcher checks the left button is still down, and tells a double-click
  // (maximize) from a drag itself. Controls under the bar keep their clicks.
  const WINBAR_H = 32;
  const NOT_DRAG = "button, a, input, select, textarea, label, [data-act], [data-set], [data-range], #winbar";
  const winCmd = op => call("win", { op }).catch(() => {});
  const winbar = document.getElementById("winbar");
  winbar.addEventListener("mousedown", e => {
    const edge = e.target.closest("[data-edge]");
    if (e.button === 0 && edge) { e.preventDefault(); winCmd(edge.dataset.edge); }
  });
  document.addEventListener("mousedown", e => {
    if (e.button !== 0 || e.clientY >= WINBAR_H || !(e.target instanceof Element) || e.target.closest(NOT_DRAG)) return;
    e.preventDefault();
    winCmd("drag");
  });
  winbar.addEventListener("click", e => {
    const b = e.target.closest("[data-win]");
    if (b) winCmd(b.dataset.win);
  });

  readHash();
  writeHash();
  render();
  watchWorld();   // the loading screen shows the world map's build (the scan waits for it)
  scan();
})();
