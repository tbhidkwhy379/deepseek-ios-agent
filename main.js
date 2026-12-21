// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
//  main.js  -  the agent: UI panel, response watcher, command loop, compaction
// ----------------------------------------------------------------------------
//  Loaded AFTER config.js, parser.js and deepseek.js (the iOS app injects them
//  in that order), so DA, DAParse and DAProvider already exist here.
//
//  What happens, in plain words:
//   1. You tap "Start" to start the runtime and session. Tap "Send Prompt" to
//      send the system prompt to DeepSeek.
//   2. You type a task. The agent watches DeepSeek's reply.
//   3. When the reply contains a ###DA### block (e.g. /linux ls -la) the agent
//      sends it to da_bridge.py, gets [EXIT_CODE]/[STDOUT]/[STDERR] back and
//      sends that to DeepSeek as the next message. Repeat.
//   4. After CONFIG.COMPACT_AFTER_TURNS tool runs it asks DeepSeek for a
//      /compact summary, opens a New Chat, re-enables DeepThink, pastes the
//      system prompt + summary and carries on. Files stay in /workspace.
//   5. Between automated messages it waits a random 3-5 seconds.
//
//  Derived from DeepSeek Agent v1.9.2 (core/main.js, GPL-3.0). The response
//  watcher (waitForResponse), the tab-visibility parking, the "executed turn"
//  memory and the truncation/continue handling are ported from there.
//  Removed: Roblox/MCP tools, chips/camouflage, skills, Ko-fi, extension APIs.
// ============================================================================
(() => {
  "use strict";
  // Never load twice (the app may inject on every page load).
  if (window.__daAgentLoaded) return;
  if (!/(^|\.)deepseek\.com$/.test(location.hostname)) return;
  window.__daAgentLoaded = true;

  const P = DAProvider;
  const T = P.timings;
  const CFG = DA.CONFIG;
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  // ── Diagnostics: a small ring buffer, readable as window.__daDiag ─────────
  const _diag = [];
  function diag(event, data) {
    let snap = {};
    try { snap = { ...P.snapshot(), gen: P.isGenerating() }; } catch {}
    const e = { iso: new Date().toISOString().slice(11, 23), event, data: data || null, snap };
    _diag.push(e);
    if (_diag.length > 300) _diag.shift();
    try { console.log("[da-diag]", e.iso, event, JSON.stringify({ ...data, ...snap })); } catch {}
    try { window.__daDiag = _diag; } catch {}
  }
  P.init({ diag });

  // ── Agent state ───────────────────────────────────────────────────────────
  const A = {
    started: false,      // the agent session is active in this chat
    promptSent: false,   // the system prompt was sent to DeepSeek in this chat
    starting: false,     // starting the session or sending the prompt
    running: false,      // the command loop is active
    stop: false,         // user pressed Stop
    stopping: false,
    injecting: false,    // we are typing/sending a message right now
    compacting: false,   // opening a new chat
    compactPending: false, // we asked DeepSeek for /compact and await it
    sendToken: undefined,  // identity of the last assistant turn BEFORE a send
    lastSendOk: false,
    turns: 0,            // tool runs since the last compaction
    compactCount: 0,     // how many compactions so far
    ledger: [],          // recent commands (fallback summary)
    tasks: [],           // the user's own messages (kept verbatim, clipped)
    lastKey: P.conversationKey(),
    status: "Idle",
  };

  // ── Small persistent storage (survives a page reload) ─────────────────────
  const LS_STARTED = "daAgent.startedKeys";
  const LS_PENDING = "daAgent.pendingBoot";
  const lsGet = (k, d) => { try { const v = localStorage.getItem(k); return v ? JSON.parse(v) : d; } catch { return d; } };
  const lsSet = (k, v) => { try { localStorage.setItem(k, JSON.stringify(v)); } catch {} };
  const lsDel = (k) => { try { localStorage.removeItem(k); } catch {} };

  // ── User settings (saved in localStorage; change them in the ⚙ panel) ────
  const LS_SETTINGS = "daAgent.settings";
  const SET_DEFAULTS = {
    enabled: true,
    autoCompact: CFG.COMPACT_AFTER_TURNS,
    delayMinS: CFG.TURN_DELAY_MIN_MS / 1000,
    delayMaxS: CFG.TURN_DELAY_MAX_MS / 1000,
    commandTimeoutS: CFG.COMMAND_TIMEOUT_S,
    maxResultChars: CFG.MAX_RESULT_CHARS,
    customInstructions: "",
    backgroundMode: "off",
    keepScreenAwake: true,
  };
  const SET = sanitizeSettings({ ...SET_DEFAULTS, ...lsGet(LS_SETTINGS, {}) });
  function sanitizeSettings(s) {
    const num = (v, min, max, d) => {
      const n = Number(v);
      if (!Number.isFinite(n)) return d;
      return Math.min(max, Math.max(min, Math.round(n * 10) / 10));
    };
    const min = num(s.delayMinS, 0, 120, SET_DEFAULTS.delayMinS);
    const max = Math.max(min, num(s.delayMaxS, 0, 120, SET_DEFAULTS.delayMaxS));
    const backgroundMode = ["off", "location"].includes(s.backgroundMode) ? s.backgroundMode : "off";
    const keepScreenAwake = s.keepScreenAwake !== false;
    return {
      enabled: s.enabled !== false,
      autoCompact: num(s.autoCompact, 1, 200, SET_DEFAULTS.autoCompact),
      delayMinS: min,
      delayMaxS: max,
      commandTimeoutS: num(s.commandTimeoutS, 5, 3600, SET_DEFAULTS.commandTimeoutS),
      maxResultChars: num(s.maxResultChars, 1000, 150000, SET_DEFAULTS.maxResultChars),
      customInstructions: String(s.customInstructions == null ? "" : s.customInstructions).slice(0, 4000),
      backgroundMode,
      keepScreenAwake,
    };
  }
  function applySettings() {
    CFG.COMPACT_AFTER_TURNS = SET.autoCompact;
    CFG.TURN_DELAY_MIN_MS = SET.delayMinS * 1000;
    CFG.TURN_DELAY_MAX_MS = SET.delayMaxS * 1000;
    CFG.COMMAND_TIMEOUT_S = SET.commandTimeoutS;
    CFG.MAX_RESULT_CHARS = SET.maxResultChars;
  }
  function saveSettings() {
    Object.assign(SET, sanitizeSettings(SET));
    applySettings();
    lsSet(LS_SETTINGS, SET);
  }
  applySettings();

  // True when the app was told to stay awake in the background. The agent then
  // keeps working while the app is hidden instead of pausing.
  function keepAwake() {
    return SET.backgroundMode === "location";
  }

  // ── Reply end marker ──────────────────────────────────────────────────────
  // The prompt tells the model to write |~| on its own line after a command
  // block. When the reply ends with it, we click DeepSeek's Stop button so the
  // reply ends at once, and use the text before the marker.
  const END_MARKER = DA.END_MARKER || "|~|";
  function hasEndMarker(text) {
    const t = String(text || "").replace(/\r/g, "").trimEnd();
    if (!t.endsWith(END_MARKER)) return false;
    const before = t.slice(0, -END_MARKER.length);
    if (!DAParse.hasToolSignature(before)) return true;   // no block: plain answer
    // With a command block, the marker must come after the block's END marker.
    const starts = [...before.matchAll(/###\s*DA\s*###/gi)].map((m) => m.index);
    const ends = [...before.matchAll(/###\s*END[_\-\s]?DA\s*###/gi)].map((m) => m.index);
    return starts.length > 0 && ends.length > 0 && ends[ends.length - 1] > starts[starts.length - 1];
  }
  function stripEndMarker(text) {
    const t = String(text || "").replace(/\r/g, "").trimEnd();
    if (!t.endsWith(END_MARKER)) return t;
    return t.slice(0, -END_MARKER.length).trimEnd();
  }

  // ── Native app settings (background mode) ───────────────────────────────
  const BG_LABELS = { off: "Off", location: "Location" };
  function nativeHandler() {
    return window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.daNative;
  }
  async function nativeCall(payload) {
    const h = nativeHandler();
    if (!h) return null;
    try { return await h.postMessage(payload); } catch { return null; }
  }

  // ════════════════════════════════════════════════════════════════════════
  //  BRIDGE ACCESS  (iOS app: through Swift;  desktop browser: direct fetch)
  // ════════════════════════════════════════════════════════════════════════
  // In the iOS app the page cannot call http://127.0.0.1 itself (WebKit blocks
  // it from an https page), so the request goes through the Swift app, which
  // talks to da_bridge.py and returns the text.
  async function bridgeCall(path, body) {
    const native = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.daBridge;
    if (native) return String(await native.postMessage({ path, body: body || {} }));
    // Fallback for desktop testing (da_bridge.py allows chat.deepseek.com as origin).
    const isGet = path === "/health";
    const res = await fetch(CFG.BRIDGE_URL + path, {
      method: isGet ? "GET" : "POST",
      headers: { "Content-Type": "application/json", "X-DA-Agent": "1" },
      body: isGet ? undefined : JSON.stringify(body || {}),
    });
    return await res.text();
  }

  async function bridgeHealth() {
    try {
      const j = JSON.parse(await bridgeCall("/health"));
      return { ok: !!j.ok, info: j };
    } catch (e) {
      return { ok: false, error: String((e && e.message) || e) };
    }
  }

  // ════════════════════════════════════════════════════════════════════════
  //  UI PANEL  (small floating box, top-right)
  // ════════════════════════════════════════════════════════════════════════
  const ui = (() => {
    let root, pill, box, statusEl, countEl, msgEl, btnStart, btnPrompt, btnStop, btnCompact, msgTimer = null;
    let clampPos = () => {}, savePos = () => {};

    function css() {
      const s = document.createElement("style");
      s.textContent = `
      #da-root{position:fixed;top:calc(env(safe-area-inset-top,0px) + 6px);right:6px;z-index:2147483647;
        width:min(94vw,340px);pointer-events:none;
        font:13px/1.35 -apple-system,system-ui,sans-serif;color:#f2f2f7;}
      #da-pill{float:right;background:#1c1c1ee6;border:1px solid #ffffff30;border-radius:18px;padding:6px 11px;
        font-weight:600;backdrop-filter:blur(8px);-webkit-backdrop-filter:blur(8px);
        pointer-events:auto;cursor:grab;touch-action:none;user-select:none;-webkit-user-select:none;}
      #da-pill:active{cursor:grabbing}
      #da-box{clear:both;margin-top:6px;background:#1c1c1ef2;border:1px solid #ffffff30;border-radius:14px;padding:10px;
        backdrop-filter:blur(10px);-webkit-backdrop-filter:blur(10px);box-shadow:0 6px 24px #0007;pointer-events:auto;position:relative;
        max-height:calc(100vh - env(safe-area-inset-top,0px) - 24px);overflow-y:auto;-webkit-overflow-scrolling:touch;}
      #da-resize{position:absolute;right:6px;bottom:6px;width:16px;height:16px;cursor:nwse-resize;pointer-events:auto;touch-action:none;opacity:.55;
        background:linear-gradient(135deg,transparent 50%,#ffffff66 50%);border-radius:3px;}
      #da-box[hidden]{display:none}
      #da-status{font-weight:600;margin-bottom:2px;word-break:break-word}
      #da-count{opacity:.7;font-size:12px;margin-bottom:8px}
      #da-btns,#da-set-actions{display:flex;gap:6px;flex-wrap:wrap}
      #da-btns button,#da-set-actions button{flex:1 1 auto;background:#3a3a3c;color:#fff;border:0;border-radius:9px;padding:8px 10px;font:600 13px -apple-system,system-ui,sans-serif}
      #da-btns button.da-go,#da-set-actions button.da-go{background:#0a84ff}
      #da-btns button.da-stop{background:#ff453a}
      #da-btns button:disabled,#da-set-actions button:disabled{opacity:.35}
      #da-set-btn{flex:0 0 auto;min-width:38px}
      #da-settings{margin-top:8px;padding-top:8px;border-top:1px solid #ffffff26;display:flex;flex-direction:column;gap:6px}
      #da-settings[hidden]{display:none}
      #da-settings label{display:flex;flex-direction:column;gap:2px;font-size:12px;opacity:.95}
      #da-settings label.da-check{flex-direction:row;align-items:center;gap:6px;font-size:13px;font-weight:600}
      #da-settings input[type=number],#da-settings input[type=password],#da-settings input[type=text],#da-settings textarea,#da-settings select{background:#2c2c2e;color:#fff;border:1px solid #ffffff30;
        border-radius:7px;padding:6px 8px;font:13px -apple-system,system-ui,sans-serif;width:100%;box-sizing:border-box}
      #da-settings textarea{resize:vertical;min-height:54px}
      #da-token-note{font-size:11px;opacity:.65;line-height:1.3}
      #da-log{position:fixed;left:4vw;right:4vw;top:10vh;max-height:78vh;z-index:2147483647;pointer-events:auto;background:#1c1c1ef7;border:1px solid #ffffff40;border-radius:14px;padding:10px;display:flex;flex-direction:column;gap:6px;box-shadow:0 8px 30px #000a;font:13px/1.35 -apple-system,system-ui,sans-serif;color:#f2f2f7}
      #da-log[hidden]{display:none}
      #da-log-top{display:flex;justify-content:space-between;align-items:center;gap:8px}
      #da-log-close{background:#3a3a3c;color:#fff;border:0;border-radius:8px;padding:5px 10px;font:600 12px -apple-system,system-ui,sans-serif}
      #da-log-copy{background:#3a3a3c;color:#fff;border:0;border-radius:8px;padding:5px 10px;font:600 12px -apple-system,system-ui,sans-serif}
      #da-log{resize:both;overflow:auto;}
      #da-log-state{font-size:11px;opacity:.75;word-break:break-word}
      #da-log-text{margin:0;white-space:pre-wrap;word-break:break-word;overflow:auto;font:11px/1.35 ui-monospace,Menlo,monospace;flex:1 1 auto;min-height:120px;max-height:60vh;-webkit-user-select:text;user-select:text}
      #da-settings input[type=checkbox]{width:18px;height:18px;accent-color:#0a84ff}
      #da-settings .da-two{display:flex;gap:6px}
      #da-settings .da-two label{flex:1 1 0}
      #da-bg-note{font-size:11px;opacity:.65;line-height:1.3}
      #da-clear-files{background:#ff453a;color:#fff;border:0;border-radius:9px;padding:8px 10px;font:600 13px -apple-system,system-ui,sans-serif}
      #da-clear-files:disabled{opacity:.4}
      #da-msg{margin-top:8px;padding:8px;border-radius:9px;background:#2c2c2e;white-space:pre-wrap;word-break:break-word}
      #da-msg[hidden]{display:none} #da-msg.warn{background:#4a3410} #da-msg.err{background:#4a1a18}
      #da-msg b{display:block;margin-bottom:2px}`;
      (document.head || document.documentElement).appendChild(s);
    }

    function build() {
      if (document.getElementById("da-root")) return;
      css();
      root = document.createElement("div"); root.id = "da-root";
      root.innerHTML = `
        <div id="da-pill">🤖 Agent</div>
        <div id="da-box" hidden>
          <div id="da-status">Idle</div>
          <div id="da-count"></div>
          <div id="da-btns">
            <button id="da-start" class="da-go">Start</button>
            <button id="da-send-prompt">Send Prompt</button>
            <button id="da-stop" class="da-stop" disabled>Stop</button>
            <button id="da-compact">Compact</button>
            <button id="da-health">Bridge?</button>
            <button id="da-set-btn" title="Settings">⚙</button>
            <button id="da-updates-btn" title="Check for updates">Update</button>
          </div>
          <div id="da-settings" hidden>
            <label class="da-check"><input type="checkbox" id="da-set-enabled"> Agent enabled</label>
            <label class="da-check"><input type="checkbox" id="da-set-antidim"> Keep screen awake</label>
            <label>Auto-compact after (tool runs)<input type="number" id="da-set-compact" min="1" max="200" step="1"></label>
            <label>Command timeout (seconds)<input type="number" id="da-set-timeout" min="5" max="3600" step="5"></label>
            <label>Max result characters<input type="number" id="da-set-maxchars" min="1000" max="150000" step="1000"></label>
            <div class="da-two">
              <label>Pause min (s)<input type="number" id="da-set-dmin" min="0" max="120" step="0.5"></label>
              <label>Pause max (s)<input type="number" id="da-set-dmax" min="0" max="120" step="0.5"></label>
            </div>
            <label>Run in background
              <select id="da-set-background">
                <option value="off">Off</option>
                <option value="location">Location</option>
              </select>
            </label>
            <div id="da-bg-note">Location uses the phone's location and shows a blue arrow. It keeps the whole app and bridge running when you leave the app.</div>
            <label>GitHub access token (optional)
              <input type="password" id="da-set-token" placeholder="ghp_… or github_pat_…" autocomplete="off" autocapitalize="off" autocorrect="off" spellcheck="false">
            </label>
            <div id="da-token-note">GitHub token: checking…</div>
            <div id="da-set-actions">
              <button id="da-runtime-log" type="button">Runtime log</button>
              <button id="da-copy-diagnostics" type="button">Copy diagnostics</button>
              <button id="da-token-clear" type="button">Clear token</button>
            </div>
            <label>Extra instructions (optional)<textarea id="da-set-custom" rows="3" placeholder="Extra rules for the agent"></textarea></label>
            <div id="da-set-actions">
              <button id="da-set-save" class="da-go">Save</button>
              <button id="da-set-reset">Reset</button>
            </div>
            <div id="da-update-panel" hidden style="margin-top:8px;padding-top:8px;border-top:1px solid #ffffff26;display:flex;flex-direction:column;gap:6px">
              <div id="da-update-status" style="font-size:12px;opacity:.9">No update checked yet.</div>
              <pre id="da-update-notes" style="max-height:120px;overflow:auto;font-size:11px;white-space:pre-wrap;margin:0"></pre>
              <div id="da-update-progress" style="height:6px;background:#2c2c2e;border-radius:4px;overflow:hidden;display:none"><div id="da-update-bar" style="height:100%;width:0%;background:#0a84ff"></div></div>
              <div style="display:flex;gap:6px;flex-wrap:wrap">
                <button id="da-check-updates" type="button">Check for updates</button>
                <button id="da-download-update" type="button" disabled>Download update</button>
                <button id="da-open-installer" type="button" disabled>Open installer</button>
              </div>
            </div>
            <button id="da-clear-files">Clear all files</button>
          </div>
                    <div id="da-msg" hidden></div>
          <div id="da-resize" title="Drag to resize"></div>
        </div>
        <div id="da-log" hidden>
          <div id="da-log-top"><b>Alpine Linux runtime (embedded iSH)</b><button id="da-log-copy" type="button">Copy</button><button id="da-log-close" type="button">Close</button></div>
          <div id="da-log-state">Loading…</div>
          <pre id="da-log-text"></pre>
        </div>`;
      document.body.appendChild(root);
      pill = root.querySelector("#da-pill"); box = root.querySelector("#da-box");
      pill.title = "Drag to move. Tap to open.";
      statusEl = root.querySelector("#da-status"); countEl = root.querySelector("#da-count");
      msgEl = root.querySelector("#da-msg");
      btnStart = root.querySelector("#da-start"); btnStop = root.querySelector("#da-stop");
      btnPrompt = root.querySelector("#da-send-prompt");
      btnCompact = root.querySelector("#da-compact");
      const setBtn = root.querySelector("#da-set-btn");
      const setPanel = root.querySelector("#da-settings");
      const fEnabled = root.querySelector("#da-set-enabled");
      const fCompact = root.querySelector("#da-set-compact");
      const fTimeout = root.querySelector("#da-set-timeout");
      const fMaxChars = root.querySelector("#da-set-maxchars");
      const fMin = root.querySelector("#da-set-dmin");
      const fMax = root.querySelector("#da-set-dmax");
      const fCustom = root.querySelector("#da-set-custom");
      const fBackground = root.querySelector("#da-set-background");
      const fAntiDim = root.querySelector("#da-set-antidim");
      const bgNote = root.querySelector("#da-bg-note");
      const fToken = root.querySelector("#da-set-token");
      const tokenNote = root.querySelector("#da-token-note");
      const logEl = root.querySelector("#da-log");
      const logState = root.querySelector("#da-log-state");
      const logText = root.querySelector("#da-log-text");
      let tokenSaved = false;
      let logTimer = null;
      const refreshTokenStatus = async () => {
        if (!nativeHandler()) {
          fToken.disabled = true;
          tokenNote.textContent = "GitHub token works in the iOS app only.";
          return;
        }
        const res = await nativeCall({ action: "getTokenStatus" });
        if (res && typeof res.saved === "boolean") tokenSaved = res.saved;
        fToken.placeholder = tokenSaved ? "Saved in Keychain — leave empty to keep it" : "ghp_… or github_pat_…";
        tokenNote.textContent = tokenSaved
          ? "GitHub token: saved in the iOS Keychain. It is used by /github only and hidden from AI output."
          : "GitHub token: none. Paste a token to let /github push, pull and open GitHub.";
      };
      const refreshRuntimeLog = async () => {
        if (!nativeHandler()) {
          logState.textContent = "Runtime log works in the iOS app only.";
          logText.textContent = "";
          return;
        }
        const res = await nativeCall({ action: "runtimeStatus" });
        if (!res) return;
        logState.textContent = (res.state || "Unknown") + (res.running ? " · kernel running" : "") +
          (res.tokenSaved ? " · token saved" : " · no token");
        const txt = String(res.log || "");
        const atBottom = logText.scrollHeight - logText.scrollTop - logText.clientHeight < 30;
        logText.textContent = txt || "(no output yet)";
        if (atBottom) logText.scrollTop = logText.scrollHeight;
      };
      const openRuntimeLog = async () => {
        logEl.hidden = false;
        await refreshRuntimeLog();
        clearInterval(logTimer);
        logTimer = setInterval(refreshRuntimeLog, 1000);
      };
      const closeRuntimeLog = () => {
        logEl.hidden = true;
        clearInterval(logTimer);
        logTimer = null;
      };
      const copyText = async (text, okMsg) => {
        try {
          await navigator.clipboard.writeText(text);
          toast(okMsg);
          return;
        } catch (e) {}
        const ta = document.createElement("textarea");
        ta.value = text; ta.style.position = "fixed"; ta.style.opacity = "0";
        document.body.appendChild(ta); ta.select();
        try { document.execCommand("copy"); toast(okMsg); } catch { toast("Copy failed."); }
        document.body.removeChild(ta);
      };
      root.querySelector("#da-runtime-log").addEventListener("click", openRuntimeLog);
      root.querySelector("#da-log-close").addEventListener("click", closeRuntimeLog);
      root.querySelector("#da-log-copy").addEventListener("click", async () => {
        await copyText(logText.textContent || "", "Runtime log copied.");
      });
      root.querySelector("#da-copy-diagnostics").addEventListener("click", async () => {
        const lines = [];
        lines.push("DeepSeek Agent diagnostics");
        lines.push("time: " + new Date().toISOString());
        let rt = null;
        if (nativeHandler()) {
          const [runtime, bg, antiDim] = await Promise.all([
            nativeCall({ action: "runtimeStatus" }),
            nativeCall({ action: "getBackground" }),
            nativeCall({ action: "getAntiDim" }),
          ]);
          rt = runtime;
          if (rt) {
            lines.push("app: " + (rt.appVersion || "?") + " (" + (rt.build || "?") + ")");
            lines.push("runtime: " + (rt.state || "?"));
            lines.push("kernelRunning: " + !!rt.running);
            lines.push("bridge: " + (rt.bridge || "?"));
            lines.push("tokenSaved: " + !!rt.tokenSaved);
            lines.push("backgroundMode: " + (rt.backgroundMode || "?"));
            lines.push("inBackground: " + !!rt.inBackground);
            lines.push("socketsSaved: " + !!rt.socketsSaved);
            lines.push("watchdogActive: " + !!rt.watchdogActive);
            lines.push("recoveryInFlight: " + !!rt.recoveryInFlight);
          }
          if (bg) lines.push("background: " + JSON.stringify(bg));
          if (antiDim) lines.push("keepScreenAwake: " + !!antiDim.enabled);
        } else {
          lines.push("runtime: not in the iOS app");
        }
        try {
          const h = await bridgeHealth();
          lines.push("bridgeHealth: " + (h.ok ? "ok" : "fail") + (h.error ? " (" + h.error + ")" : ""));
        } catch (e) {
          lines.push("bridgeHealth: fail (" + String((e && e.message) || e) + ")");
        }
        lines.push("agent: " + JSON.stringify({
          started: A.started, promptSent: A.promptSent, running: A.running,
          status: A.status, turns: A.turns, compactCount: A.compactCount, stop: A.stop,
        }));
        lines.push("nativeEvents:");
        ((rt && rt.events) || []).forEach((e) => lines.push("  " + e));
        lines.push("agentEvents:");
        _diag.slice(-60).forEach((e) => lines.push("  " + e.iso + " " + e.event + (e.data ? " " + JSON.stringify(e.data) : "")));
        lines.push("runtimeLogTail:");
        lines.push(((rt && rt.log) ? String(rt.log) : "").split("\n").slice(-80).join("\n") || "(empty)");
        await copyText(lines.join("\n"), "Diagnostics copied.");
      });
      const fillSettings = () => {
        fEnabled.checked = SET.enabled;
        fCompact.value = SET.autoCompact;
        fTimeout.value = SET.commandTimeoutS;
        fMaxChars.value = SET.maxResultChars;
        fMin.value = SET.delayMinS;
        fMax.value = SET.delayMaxS;
        fCustom.value = SET.customInstructions;
        fBackground.value = SET.backgroundMode;
        fAntiDim.checked = SET.keepScreenAwake;
      };
      // The background mode lives in the native app. Read it once at start.
      if (!nativeHandler()) {
        fBackground.disabled = true;
        bgNote.textContent = "Background mode works in the iOS app only.";
        fAntiDim.disabled = true;
      } else {
        nativeCall({ action: "getBackground" }).then((res) => {
          if (res && res.mode && BG_LABELS[res.mode]) {
            SET.backgroundMode = res.mode;
            lsSet(LS_SETTINGS, SET);
            fBackground.value = SET.backgroundMode;
          }
        });
        nativeCall({ action: "getAntiDim" }).then((res) => {
          if (res && typeof res.enabled === "boolean") {
            SET.keepScreenAwake = res.enabled;
            lsSet(LS_SETTINGS, SET);
            fAntiDim.checked = SET.keepScreenAwake;
          }
        });
      }
      fAntiDim.addEventListener("change", async () => {
        SET.keepScreenAwake = fAntiDim.checked;
        saveSettings();
        if (nativeHandler()) {
          const res = await nativeCall({ action: "setAntiDim", enabled: SET.keepScreenAwake });
          if (res && typeof res.enabled === "boolean") {
            SET.keepScreenAwake = res.enabled;
            saveSettings();
            fAntiDim.checked = SET.keepScreenAwake;
          }
        }
      });
      setBtn.addEventListener("click", () => {
        setPanel.hidden = !setPanel.hidden;
        if (!setPanel.hidden) { fillSettings(); refreshTokenStatus(); }
      });
      refreshTokenStatus();
      fEnabled.addEventListener("change", () => {
        SET.enabled = fEnabled.checked;
        saveSettings();
        if (!SET.enabled) disableAgent();
        refresh();
        syncSession();
        toast(SET.enabled ? "Agent turned on." : "Agent turned off.");
      });
      root.querySelector("#da-set-save").addEventListener("click", async () => {
        SET.autoCompact = fCompact.value;
        SET.commandTimeoutS = fTimeout.value;
        SET.maxResultChars = fMaxChars.value;
        SET.delayMinS = fMin.value;
        SET.delayMaxS = fMax.value;
        SET.customInstructions = fCustom.value;
        SET.backgroundMode = fBackground.value;
        saveSettings();
        fillSettings();
        refresh();
        let tokenMsg = "";
        const rawToken = fToken.value.trim();
        if (rawToken && nativeHandler()) {
          const tr = await nativeCall({ action: "setToken", token: rawToken });
          tokenMsg = (tr && tr.message) || "GitHub token saved.";
          fToken.value = "";
          refreshTokenStatus();
        }
        const res = await nativeCall({ action: "setBackground", mode: SET.backgroundMode });
        if (res) {
          if (res.mode && BG_LABELS[res.mode]) {
            SET.backgroundMode = res.mode;
            saveSettings();
            fillSettings();
          }
          const bgMsg = res.message || ("Background: " + BG_LABELS[SET.backgroundMode]);
          toast(tokenMsg ? tokenMsg + " " + bgMsg : bgMsg);
        } else {
          toast(tokenMsg || "Settings saved.");
        }
      });
      root.querySelector("#da-token-clear").addEventListener("click", async () => {
        if (!nativeHandler()) return;
        const tr = await nativeCall({ action: "setToken", token: "" });
        fToken.value = "";
        refreshTokenStatus();
        toast((tr && tr.message) || "GitHub token cleared.");
      });
      root.querySelector("#da-set-reset").addEventListener("click", async () => {
        Object.assign(SET, SET_DEFAULTS, { enabled: SET.enabled });
        saveSettings();
        fillSettings();
        refresh();
        const res = await nativeCall({ action: "setBackground", mode: "off" });
        if (res && res.mode) {
          SET.backgroundMode = res.mode;
          saveSettings();
          fillSettings();
        }
        toast("Settings reset to defaults.");
      });
      // Clear all files: first tap arms it, second tap deletes (no JS confirm,
      // because WKWebView does not show confirm() without extra delegate code).
      const clearBtn = root.querySelector("#da-clear-files");
      let clearArmed = 0;
      clearBtn.addEventListener("click", async () => {
        if (A.running || A.starting || A.compacting) {
          toast("Stop the agent before clearing files.");
          return;
        }
        if (Date.now() - clearArmed > 4000) {
          clearArmed = Date.now();
          clearBtn.textContent = "Tap again to delete all files";
          setTimeout(() => { if (Date.now() - clearArmed >= 3900) clearBtn.textContent = "Clear all files"; }, 4000);
          return;
        }
        clearArmed = 0;
        clearBtn.disabled = true;
        clearBtn.textContent = "Clearing…";
        try {
          const out = await bridgeCall("/clear", {});
          toast(String(out || "Files cleared."));
        } catch (e) {
          toast("Could not clear files: " + String((e && e.message) || e));
        } finally {
          clearBtn.disabled = false;
          clearBtn.textContent = "Clear all files";
        }
      });
      const updatePanel = root.querySelector("#da-update-panel");
      const updateStatus = root.querySelector("#da-update-status");
      const updateNotes = root.querySelector("#da-update-notes");
      const updateProgress = root.querySelector("#da-update-progress");
      const updateBar = root.querySelector("#da-update-bar");
      const checkUpdatesBtn = root.querySelector("#da-check-updates");
      const downloadUpdateBtn = root.querySelector("#da-download-update");
      const openInstallerBtn = root.querySelector("#da-open-installer");
      const updatesBtn = root.querySelector("#da-updates-btn");
      let lastUpdate = null;
      window.__daUpdateProgress = (pct) => {
        updateProgress.style.display = "block";
        updateBar.style.width = Math.max(0, Math.min(100, Number(pct) || 0)) + "%";
      };
      window.__daUpdateAvailable = (result) => {
        try { lastUpdate = result; } catch {}
        updateStatus.textContent = `Update available: ${result.latest} (current ${result.current})`;
        updateNotes.textContent = result.notes || "";
        updatePanel.hidden = false;
        downloadUpdateBtn.disabled = false;
      };
      const toggleUpdatePanel = () => { updatePanel.hidden = !updatePanel.hidden; };
      const checkUpdates = async () => {
        if (!nativeHandler()) { toast("Updates work in the iOS app only."); return; }
        updateStatus.textContent = "Checking for updates…";
        updatePanel.hidden = false;
        const res = await nativeCall({ action: "checkUpdates" });
        if (!res || !res.ok) {
          updateStatus.textContent = "Could not check updates: " + ((res && res.error) || "unknown error");
          return;
        }
        lastUpdate = res;
        if (res.hotUpdated && res.hotUpdated > 0) {
          updateStatus.textContent = `Updated ${res.hotUpdated} file(s)${res.restartRequired ? " — restart the app to apply." : ""}`;
        }
        if (res.hasUpdate && res.binaryUpdate) {
          updateStatus.textContent = `Update available: ${res.latest} (current ${res.current})`;
          updateNotes.textContent = res.notes || "";
          downloadUpdateBtn.disabled = false;
        } else if (res.hasUpdate && !res.binaryUpdate) {
          updateStatus.textContent = `Up to date after hot update (${res.current})`;
          downloadUpdateBtn.disabled = true;
          openInstallerBtn.disabled = true;
        } else {
          updateStatus.textContent = `Up to date (${res.current})`;
          updateNotes.textContent = "";
          downloadUpdateBtn.disabled = true;
          openInstallerBtn.disabled = true;
        }
      };
      const downloadUpdate = async () => {
        if (!nativeHandler() || !lastUpdate) return;
        downloadUpdateBtn.disabled = true;
        openInstallerBtn.disabled = true;
        updateProgress.style.display = "block";
        updateBar.style.width = "0%";
        updateStatus.textContent = "Downloading update…";
        const res = await nativeCall({ action: "downloadUpdate" });
        if (!res || !res.ok) {
          updateStatus.textContent = "Download failed: " + ((res && res.error) || "unknown error");
          downloadUpdateBtn.disabled = false;
          return;
        }
        updateStatus.textContent = `Downloaded ${res.version || lastUpdate.latest}`;
        openInstallerBtn.disabled = false;
        openInstallerBtn.onclick = async () => {
          await nativeCall({ action: "openInstaller", filePath: res.filePath, ipaURL: res.ipaURL || lastUpdate.ipaURL });
        };
      };
      updatesBtn.addEventListener("click", toggleUpdatePanel);
      checkUpdatesBtn.addEventListener("click", checkUpdates);
      downloadUpdateBtn.addEventListener("click", downloadUpdate);

      // Drag the panel by its pill. A tap still opens and closes the box.
      clampPos = () => {
        if (!root.style.left) return;
        const r = root.getBoundingClientRect();
        const maxX = Math.max(0, window.innerWidth - r.width);
        const maxY = Math.max(0, window.innerHeight - r.height);
        const left = Math.min(maxX, Math.max(0, parseFloat(root.style.left) || 0));
        const top = Math.min(maxY, Math.max(0, parseFloat(root.style.top) || 0));
        root.style.left = left + "px";
        root.style.top = top + "px";
      };
      savePos = () => {
        if (!root.style.left) return;
        lsSet("daAgent.uiPos", { left: parseFloat(root.style.left) || 0, top: parseFloat(root.style.top) || 0 });
      };
      const savedPos = lsGet("daAgent.uiPos", null);
      if (savedPos && Number.isFinite(savedPos.left) && Number.isFinite(savedPos.top)) {
        root.style.left = savedPos.left + "px";
        root.style.top = savedPos.top + "px";
        root.style.right = "auto";
        clampPos();
      }
      let drag = null, dragMoved = false, dragClearTimer = null;
      pill.addEventListener("pointerdown", (e) => {
        if (e.button !== undefined && e.button !== 0) return;
        const r = root.getBoundingClientRect();
        drag = { id: e.pointerId, sx: e.clientX, sy: e.clientY, left: r.left, top: r.top, moved: false };
        root.style.left = r.left + "px";
        root.style.top = r.top + "px";
        root.style.right = "auto";
        try { pill.setPointerCapture(e.pointerId); } catch {}
      });
      pill.addEventListener("pointermove", (e) => {
        if (!drag || e.pointerId !== drag.id) return;
        const dx = e.clientX - drag.sx, dy = e.clientY - drag.sy;
        if (!drag.moved && Math.hypot(dx, dy) < 6) return;
        drag.moved = true;
        const r = root.getBoundingClientRect();
        const maxX = Math.max(0, window.innerWidth - r.width);
        const maxY = Math.max(0, window.innerHeight - r.height);
        root.style.left = Math.min(maxX, Math.max(0, drag.left + dx)) + "px";
        root.style.top = Math.min(maxY, Math.max(0, drag.top + dy)) + "px";
      });
      const endDrag = (e) => {
        if (!drag || (e && e.pointerId !== drag.id)) return;
        const wasMoved = drag.moved;
        drag = null;
        if (wasMoved) {
          dragMoved = true;
          clearTimeout(dragClearTimer);
          dragClearTimer = setTimeout(() => { dragMoved = false; }, 120);
          clampPos();
          savePos();
        }
        try { pill.releasePointerCapture(e.pointerId); } catch {}
      };
      pill.addEventListener("pointerup", endDrag);
      pill.addEventListener("pointercancel", endDrag);

      // Drag the runtime log panel by its top bar.
      const logTop = root.querySelector("#da-log-top");
      let logDrag = null;
      logTop.style.cursor = "move";
      logTop.addEventListener("pointerdown", (e) => {
        if (e.button !== undefined && e.button !== 0) return;
        if (e.target && (e.target.id === "da-log-close" || e.target.id === "da-log-copy")) return;
        const r = logEl.getBoundingClientRect();
        logDrag = { id: e.pointerId, sx: e.clientX, sy: e.clientY, left: r.left, top: r.top };
        logEl.style.left = r.left + "px";
        logEl.style.top = r.top + "px";
        logEl.style.right = "auto";
        logEl.style.width = r.width + "px";
        logEl.style.height = r.height + "px";
        try { logTop.setPointerCapture(e.pointerId); } catch {}
      });
      logTop.addEventListener("pointermove", (e) => {
        if (!logDrag || e.pointerId !== logDrag.id) return;
        const dx = e.clientX - logDrag.sx, dy = e.clientY - logDrag.sy;
        logEl.style.left = Math.max(0, logDrag.left + dx) + "px";
        logEl.style.top = Math.max(0, logDrag.top + dy) + "px";
      });
      const endLogDrag = (e) => {
        if (!logDrag || (e && e.pointerId !== logDrag.id)) return;
        logDrag = null;
        try { logTop.releasePointerCapture(e.pointerId); } catch {}
      };
      logTop.addEventListener("pointerup", endLogDrag);
      logTop.addEventListener("pointercancel", endLogDrag);

      // Resize the agent panel from its bottom-right grip.
      const resizeGrip = root.querySelector("#da-resize");
      let resizeDrag = null;
      resizeGrip.addEventListener("pointerdown", (e) => {
        if (e.button !== undefined && e.button !== 0) return;
        const r = root.getBoundingClientRect();
        resizeDrag = { id: e.pointerId, sx: e.clientX, sy: e.clientY, w: r.width, h: r.height };
        try { resizeGrip.setPointerCapture(e.pointerId); } catch {}
      });
      resizeGrip.addEventListener("pointermove", (e) => {
        if (!resizeDrag || e.pointerId !== resizeDrag.id) return;
        const dx = e.clientX - resizeDrag.sx, dy = e.clientY - resizeDrag.sy;
        const newW = Math.min(Math.max(240, resizeDrag.w + dx), window.innerWidth * 0.95);
        root.style.width = newW + "px";
        const newH = Math.min(Math.max(120, resizeDrag.h + dy), window.innerHeight * 0.9);
        box.style.maxHeight = newH + "px";
      });
      const endResize = (e) => {
        if (!resizeDrag || (e && e.pointerId !== resizeDrag.id)) return;
        resizeDrag = null;
        try { resizeGrip.releasePointerCapture(e.pointerId); } catch {}
        savePos();
        lsSet("daAgent.uiSize", { width: root.style.width, height: box.style.maxHeight });
      };
      resizeGrip.addEventListener("pointerup", endResize);
      resizeGrip.addEventListener("pointercancel", endResize);

      // Restore saved size.
      const savedSize = lsGet("daAgent.uiSize", null);
      if (savedSize) {
        if (savedSize.width) root.style.width = savedSize.width;
        if (savedSize.height) box.style.maxHeight = savedSize.height;
      }

      pill.addEventListener("click", (e) => {
        if (dragMoved) { e.preventDefault(); e.stopPropagation(); return; }
        box.hidden = !box.hidden;
        if (!box.hidden) { clampPos(); savePos(); }
      });
      window.addEventListener("resize", clampPos);
      window.addEventListener("orientationchange", () => setTimeout(clampPos, 250));
      btnStart.addEventListener("click", () => initSession());
      btnPrompt.addEventListener("click", () => sendPrompt());
      btnStop.addEventListener("click", () => stopLoop());
      btnCompact.addEventListener("click", () => manualCompact());
      root.querySelector("#da-health").addEventListener("click", async () => {
        const h = await bridgeHealth();
        if (!h.ok) return banner("err", "Bridge not reachable",
          "The Linux runtime may still be starting, or the in-app Python bridge did not start: " + (h.error || "unknown error") +
          "\nOpen ⚙ Settings and tap Runtime log to see the Linux boot messages.");
        const inApp = h.info.mode === "in-app";
        const t = h.info.tools || {};
        const where = inApp ? "in-app Python (only /py)" : (h.info.runtime === "embedded" ? "embedded Alpine Linux (iSH)" : "iSH shell (all commands)");
        toast(`Bridge OK · ${where} · workspace ${h.info.workspace}\npython ${t.python3 ? "✓" : "✗"}  node ${t.node ? "✓" : "✗"}  git ${t.git ? "✓" : "✗"}  gh ${t.gh ? "✓" : "–"}\nGitHub token: ${h.info.github_token ? "found" : "none"}`);
      });
      msgEl.addEventListener("click", () => { msgEl.hidden = true; });
      refresh();
    }

    function show(kind, title, text, ms) {
      if (!msgEl) return;
      msgEl.className = kind || "";
      msgEl.innerHTML = "";
      if (title) { const b = document.createElement("b"); b.textContent = title; msgEl.appendChild(b); }
      msgEl.appendChild(document.createTextNode(text || ""));
      msgEl.hidden = false;
      box.hidden = false;
      clampPos();
      clearTimeout(msgTimer);
      if (ms) msgTimer = setTimeout(() => { msgEl.hidden = true; }, ms);
    }
    const toast = (text) => show("", "", text, 7000);
    const banner = (kind, title, text) => { diag("banner", { title }); show(kind === "limit" ? "err" : kind, title, text, 0); };

    function refresh() {
      if (!statusEl) return;
      statusEl.textContent = A.status;
      countEl.textContent = `Tool runs: ${A.turns}/${CFG.COMPACT_AFTER_TURNS} · New chats: ${A.compactCount}`;
      const busy = A.running || A.starting || A.compacting;
      btnStart.disabled = busy || !SET.enabled;
      btnPrompt.disabled = busy || !SET.enabled;
      btnStop.disabled = !(A.running || A.starting) || A.stopping;
      btnCompact.disabled = !A.started || A.starting || A.compacting || !SET.enabled;
      pill.textContent = !SET.enabled ? "🤖 Off" : (A.running ? "🤖 Working…" : (A.started ? "🤖 Ready" : "🤖 Agent"));
    }
    return { build, toast, banner, refresh };
  })();

  function setStatus(text) { A.status = text; ui.refresh(); }

  // Switch the whole agent off: stop any work and let the user chat normally.
  function disableAgent() {
    if (A.running || A.starting || A.compacting) stopLoop();
    try { P.setInputLock(false); } catch {}
  }

  // ════════════════════════════════════════════════════════════════════════
  //  WAITING HELPERS
  // ════════════════════════════════════════════════════════════════════════
  async function waitFor(pred, timeout) {
    const t0 = Date.now();
    while (Date.now() - t0 < timeout) {
      if (pred()) return true;
      await sleep(120);
    }
    return false;
  }

  // Park while the app/tab is hidden (iOS: app in background). No time limit:
  // resuming after an hour must work. Returns false only if the user stopped.
  // Event-driven (visibilitychange) because timers are throttled when hidden.
  async function waitVisible() {
    if (!document.hidden || A.stop || keepAwake()) return !A.stop;
    setStatus("Paused (app in background)…");
    await new Promise((resolve) => {
      const done = () => { document.removeEventListener("visibilitychange", onVis); clearInterval(iv); resolve(); };
      const onVis = () => { if (!document.hidden) done(); };
      document.addEventListener("visibilitychange", onVis);
      const iv = setInterval(() => { if (A.stop || !document.hidden) done(); }, 1000);
    });
    return !A.stop;
  }
  // Same, but reports how long we were parked so deadlines can slide forward.
  async function parkHidden() {
    if (!document.hidden || A.stop) return 0;
    const t0 = Date.now();
    await waitVisible();
    const parked = Date.now() - t0;
    diag("park.resumed", { parkedMs: parked });
    if (!A.stop) await sleep(400);          // let the site repaint after unhide
    return parked;
  }

  // ── The 3-5 second human-like pause between AUTOMATED turns ───────────────
  // Returns false if the user pressed Stop meanwhile.
  async function humanPause(label) {
    const ms = CFG.TURN_DELAY_MIN_MS + Math.random() * (CFG.TURN_DELAY_MAX_MS - CFG.TURN_DELAY_MIN_MS);
    const end = Date.now() + ms;
    while (Date.now() < end) {
      if (A.stop) return false;
      if (document.hidden && !keepAwake()) { if (!(await waitVisible())) return false; continue; }
      setStatus(`${label} in ${Math.max(1, Math.ceil((end - Date.now()) / 1000))}s…`);
      await sleep(250);
    }
    return !A.stop;
  }

  // ════════════════════════════════════════════════════════════════════════
  //  SENDING A MESSAGE TO DEEPSEEK
  // ════════════════════════════════════════════════════════════════════════
  // Remember which assistant turn existed BEFORE we send, so "a new reply
  // exists" can be tested by identity (DeepSeek virtualizes its message list,
  // so a plain count can stay flat).
  function captureSendToken() {
    A.sendToken = P.lastAssistantId ? P.lastAssistantId() : undefined;
  }

  // Types `text` into the composer and clicks send (with retries). Returns the
  // assistant-turn count BEFORE the reply; waitForResponse waits beyond it.
  async function submitAndGetBase(text) {
    A.lastSendOk = false;
    captureSendToken();
    diag("send", { text: String(text).slice(0, 60), busy: P.isBusyNow() });
    A.injecting = true;
    try {
      // Quick 2-point settle: if the previous reply is still growing, wait for it.
      const settleItem = P.lastAssistant();
      const len0 = settleItem ? P.streamLen(settleItem) : 0;
      await sleep(200);
      if (settleItem && settleItem === P.lastAssistant() && P.streamLen(settleItem) > len0) {
        await waitFor(() => !P.isGenerating(), 4000);
      }
      const base = P.assistantCount();
      const preUser = P.userCount();
      const landed = () => P.userCount() > preUser || P.assistantCount() > base;
      let tries = 0, messageSent = false;
      while (!messageSent && !landed() && tries < 4 && !A.stop) {
        // NEVER type while the app is hidden: background rendering is unreliable
        // and caused duplicate sends in the original project. Skip this when a
        // background mode keeps the app awake.
        if (document.hidden && !keepAwake()) { if (!(await waitVisible()) || A.stop) break; }
        await P.typeAndSend(text);
        // The site clears the textarea once the send is accepted (fast signal).
        await waitFor(() => {
          if (P.editorText().trim() === "") messageSent = true;
          return messageSent || landed();
        }, 3500);
        tries++;
      }
      A.lastSendOk = !!(messageSent || landed());
      if (!A.lastSendOk && !A.stop) {
        diag("send.failed", { tries });
        ui.banner("warn", "Message could not be sent",
          `DeepSeek did not accept the message after ${tries} tries. Send a short message yourself (e.g. "continue") to resume.`);
      }
      return base;
    } finally {
      setTimeout(() => (A.injecting = false), 400);
    }
  }

  // Wait the human-like pause, then send. Returns null if the user stopped.
  async function autoSubmit(text, label) {
    if (!(await humanPause(label || "Next step"))) return null;
    return await submitAndGetBase(text);
  }

  // ════════════════════════════════════════════════════════════════════════
  //  RESPONSE WATCHER  (decides when DeepSeek is really DONE)
  // ════════════════════════════════════════════════════════════════════════
  // Ported from DeepSeek Agent. It combines: the stop-button glyph, the
  // text-growth meter, reasoning-phase patience, "stuck generating flag"
  // fallback, blank-read fallback, open-command-block patience and
  // tab-hidden parking. Returns one of:
  //   {kind:"tool", calls, errors, item}   a complete command block
  //   {kind:"parse_error", reason, item}   a block that cannot run
  //   {kind:"text", text, item}            a normal answer (no command)
  //   {kind:"truncated"|"empty"|"timeout"|"stopped"|"context_limit"|"too_long"|"no_editor"}
  function classifyReply(r, item) {
    if (DAParse.hasToolSignature(r)) {
      const parsed = DAParse.parseBlocks(r);
      if (parsed.open) {
        // Block never closed. A site "Continue" button => it was truncated.
        if (P.findContinueBtn()) return { kind: "truncated", text: r, item };
        return { kind: "parse_error", reason: "unclosed", item };
      }
      if (parsed.calls.length) return { kind: "tool", calls: parsed.calls, errors: parsed.errors, item };
      if (parsed.errors.length) return { kind: "parse_error", reason: parsed.errors[0], item };
    }
    // DeepSeek's own tool-call markup instead of our block.
    if (DAParse.DSML_RE.test(r)) { diag("cmd.dsml", { len: r.length }); return { kind: "parse_error", reason: "dsml", item }; }
    // The site's native "Continue" button => reply cut off by a length limit.
    if (P.findContinueBtn()) return { kind: "truncated", text: r, item };
    if (r === "") { diag("empty.why", { branch: "finalBlank" }); return { kind: "empty" }; }
    return { kind: "text", text: r, item };
  }

  async function waitForResponse(base) {
    const TIMEOUT = T.RESPONSE_TIMEOUT_MS;
    const STABLE_MS = T.STABLE_MS;
    const WARMUP_MS = T.WARMUP_MS;
    const REASON_NOREPLY_MS = T.REASON_NOREPLY_MS;
    const GEN_STOP_GRACE_MS = 2500;   // gen flag off this long => stop honouring "open block"
    let lastActiveAt = Date.now();    // INACTIVITY timeout, not total elapsed
    let started = false, doneSince = 0, lastLimitScan = 0;
    let lastText = null, lastChangeAt = Date.now(), genFalseSince = 0;
    let preStartSilent = 0, curItem = null, sawContent = false, warmSince = 0;
    let lastGoodReply = "", reasonSince = 0, noEditorSince = 0;
    let markerAt = 0, markerText = "";

    while (Date.now() - lastActiveAt < TIMEOUT) {
      if (A.stop) return { kind: "stopped" };

      // Never let a deadline expire while the app is in the background,
      // unless a background mode keeps the app running.
      if (document.hidden && !keepAwake()) {
        const parked = await parkHidden();
        if (A.stop) return { kind: "stopped" };
        if (parked) {
          lastActiveAt += parked; lastChangeAt += parked;
          if (doneSince) doneSince += parked;
          if (genFalseSince) genFalseSince += parked;
          if (preStartSilent) preStartSilent += parked;
          if (warmSince) warmSince += parked;
          if (reasonSince) reasonSince += parked;
        }
        continue;
      }

      const gen = P.isGenerating();
      if (gen) lastActiveAt = Date.now();         // generating => never time out
      const d = P.readAssistant();
      // A new reply turn exists: prefer node IDENTITY (virtualization-proof),
      // fall back to the count when the identity is unreadable.
      const curTok = P.lastAssistantId ? P.lastAssistantId() : undefined;
      const newReply = (curTok !== undefined && curTok !== null)
        ? (curTok !== A.sendToken)
        : P.assistantCount() > base;

      // Per-turn tracking: reset when the turn node changes.
      if (d.item !== curItem) { curItem = d.item; sawContent = false; warmSince = 0; lastGoodReply = ""; }
      if ((d.reply && d.reply.length) || (d.thinking && d.thinking.length)) sawContent = true;
      if (d.reply && d.reply.length) lastGoodReply = d.reply;

      // End marker |~| at the end of the reply: click DeepSeek's Stop button
      // once, wait a moment, then use the text before the marker.
      if (hasEndMarker(d.reply)) {
        if (!markerAt) {
          markerAt = Date.now();
          try { P.stopGeneration(); } catch {}
          diag("marker.stop", {});
        }
        markerText = stripEndMarker(d.reply);
      }
      if (markerAt) {
        if (Date.now() - markerAt < 350) { await sleep(100); continue; }
        const clean = markerText || stripEndMarker(d.reply);
        if (clean.length < 400 && P.isTooLongMsg(clean)) return { kind: "too_long" };
        return classifyReply(clean, d.item || curItem);
      }

      if (!started) {
        // An empty turn CONTAINER can appear seconds before the first token:
        // require real content (or the generating flag).
        const hasText = !!((d.reply && d.reply.length) || (d.thinking && d.thinking.length));
        if (gen || (newReply && hasText)) started = true;
        else {
          if (!preStartSilent) preStartSilent = Date.now();
          if (Date.now() - preStartSilent > 60000) { diag("empty.why", { branch: "preStart" }); return { kind: "empty" }; }
          await sleep(200);
          continue;
        }
      }

      // Text stability, on whitespace-normalised text so cosmetic re-renders
      // (syntax highlight, copy-bar churn) never count as "changes".
      const replyNorm = (d.reply || "").replace(/\s+/g, " ").trim();
      if (replyNorm !== lastText) { lastText = replyNorm; lastChangeAt = Date.now(); lastActiveAt = Date.now(); }
      if (gen) genFalseSince = 0; else if (!genFalseSince) genFalseSince = Date.now();

      // Site errors / limits (looks at the site's own chrome, never model text).
      if (Date.now() - lastLimitScan > 1000) {
        lastLimitScan = Date.now();
        const ctx = P.scanError();
        if (ctx) {
          if (/^The input box disappeared/.test(ctx)) {
            if (!noEditorSince) noEditorSince = Date.now();
            else if (Date.now() - noEditorSince > 10000) return { kind: "no_editor", detail: ctx };
          } else return { kind: "context_limit", detail: ctx };
        } else noEditorSince = 0;
      }

      // Keep waiting while a command block is still being streamed...
      const blockActive = DAParse.hasOpenToolBlock(d.reply) && Date.now() - lastChangeAt < 6000;
      // ...but once generation clearly stopped, an "open block" is DOM churn.
      const genStopped = !gen && genFalseSince && Date.now() - genFalseSince > GEN_STOP_GRACE_MS;
      const effectiveBlock = blockActive && !genStopped;

      // Generating flag stuck ON but text frozen for STABLE_MS => treat as done
      // (never while a command block is still open and the site is generating).
      const stuckDone = started && d.reply && Date.now() - lastChangeAt > STABLE_MS &&
        !(gen && DAParse.hasOpenToolBlock(d.reply));
      if ((gen || effectiveBlock) && !stuckDone) {
        doneSince = 0;
        await sleep(160);
        continue;
      }

      if (!doneSince) doneSince = Date.now();
      if (Date.now() - doneSince < 500) { await sleep(120); continue; }   // 500 ms settle

      // A turn that has produced NOTHING yet is still warming up.
      if (!sawContent) {
        if (!warmSince) warmSince = Date.now();
        if (Date.now() - warmSince < WARMUP_MS) { await sleep(200); continue; }
        diag("empty.why", { branch: "warmup" });
        return { kind: "empty" };
      }

      // Still REASONING (thinking written, no answer yet): keep waiting, bounded.
      if (d.thinking && d.thinking.length && !(d.reply && d.reply.length) && !P.turnHalted(d.item)) {
        if (!reasonSince) reasonSince = Date.now();
        if (Date.now() - reasonSince < REASON_NOREPLY_MS) { await sleep(200); continue; }
      } else reasonSince = 0;

      // Blank-read guard: this read was empty but the turn had text a moment ago.
      let r = d.reply;
      if (!r && lastGoodReply) { r = lastGoodReply; diag("reply.blankReadFallback", { len: r.length }); }

      // "Conversation too long" notices are always SHORT system messages.
      if (r.length < 400 && P.isTooLongMsg(r)) return { kind: "too_long" };

      return classifyReply(r, d.item);
    }
    return { kind: "timeout" };
  }

  // ════════════════════════════════════════════════════════════════════════
  //  "ALREADY RAN THIS TURN" MEMORY  (idempotent execution)
  // ════════════════════════════════════════════════════════════════════════
  // DeepSeek recycles DOM nodes of long chats, so we remember executed turns
  // by the site's stable per-turn key (not by the node) + a text prefix.
  const executed = new Map();
  const turnId = (item) => {
    const k = P.itemKey(item);
    return `${P.conversationKey()}|${k != null ? "k" + k : "?"}`;
  };
  function rememberExecuted(item) {
    try { const pref = (P.itemText(item) || "").slice(0, 80); if (pref.trim().length >= 12) executed.set(turnId(item), pref); } catch {}
  }
  function wasExecuted(item) {
    try { const pref = executed.get(turnId(item)); return pref != null && (P.itemText(item) || "").startsWith(pref); } catch { return false; }
  }

  // ════════════════════════════════════════════════════════════════════════
  //  RUNNING A COMMAND ON THE BRIDGE
  // ════════════════════════════════════════════════════════════════════════
  // Returns the text to send to DeepSeek.
  async function runCall(call) {
    const timeout = CFG.COMMAND_TIMEOUT_S;
    // /download uses the native URLSession helper when the app is available.
    if (call.cmd === "download" && nativeHandler()) {
      const parts = String(call.arg || "").trim().split(/\s+/);
      const url = parts[0] || "";
      const destination = parts.length > 1 ? parts.slice(1).join(" ") : undefined;
      try {
        const res = await nativeCall({ action: "downloadFile", url, destination });
        if (!res) throw new Error("native download failed");
        if (res.ok) {
          return { text: DA.formatResult(call, `[EXIT_CODE]\n0\n[STDOUT]\nDownloaded ${url} -> ${res.path} (${res.bytes} bytes)\n[STDERR]\n`), exit: 0 };
        }
        return { text: DA.formatResult(call, `[EXIT_CODE]\n1\n[STDOUT]\n\n[STDERR]\n${res.error}\n`), exit: 1 };
      } catch (e) {
        return { text: DA.FEEDBACK.bridgeOffline(String((e && e.message) || e)), exit: -1 };
      }
    }
    let out;
    try {
      out = await bridgeCall("/run", { cmd: call.cmd, arg: call.arg, timeout });
    } catch (e) {
      diag("bridge.error", { msg: String((e && e.message) || e) });
      return { text: DA.FEEDBACK.bridgeOffline(String((e && e.message) || e)), exit: -1 };
    }
    const m = /^\[EXIT_CODE\]\s*\n(-?\d+)/.exec(out);
    const exit = m ? parseInt(m[1], 10) : -1;
    return { text: DA.formatResult(call, out), exit };
  }

  function pushLedger(call, exit) {
    const first = (call.arg || "").split("\n")[0].slice(0, 90);
    A.ledger.push(`/${call.cmd} ${first}${(call.arg || "").includes("\n") ? " ..." : ""}  -> exit ${exit}`);
    while (A.ledger.length > CFG.LEDGER_SIZE) A.ledger.shift();
  }

  function parseFilePaths(arg) {
    const paths = [];
    for (const rawLine of String(arg || "").split(/\r?\n/)) {
      const line = rawLine.trim();
      if (!line) continue;
      const parts = line.match(/"[^"]+"|'[^']+'|\S+/g) || [];
      for (let part of parts) {
        if ((part.startsWith('"') && part.endsWith('"')) || (part.startsWith("'") && part.endsWith("'"))) {
          part = part.slice(1, -1);
        }
        if (part) paths.push(part);
      }
    }
    return paths;
  }

  // /file <path> ... : read files from the bridge and attach them to DeepSeek
  // as real files (not pasted text). Returns { text, exit } like runCall.
  async function runFileCall(call) {
    const paths = parseFilePaths(call.arg);
    if (!paths.length) {
      return { text: "Result:\nERROR: /file needs at least one file path in /workspace.", exit: 2 };
    }
    const files = [];
    for (const rel of paths) {
      let out;
      try {
        out = await bridgeCall("/file", { path: rel });
      } catch (e) {
        diag("file.error", { path: rel, msg: String((e && e.message) || e) });
        return { text: `Result:\nERROR: could not read file "${rel}": ${String((e && e.message) || e)}`, exit: -1 };
      }
      let info = null;
      try { info = JSON.parse(out); } catch {}
      if (!info || !info.ok) {
        return { text: `Result:\nERROR: ${(info && info.error) || ("could not read " + rel)}`, exit: 2 };
      }
      files.push({ name: info.name || rel.split("/").pop(), mime: info.mime || "application/octet-stream", data: info.data });
    }
    let att = null;
    try { att = await P.attachFiles(files); } catch (e) { att = { ok: false, error: String((e && e.message) || e) }; }
    if (!att || !att.ok) {
      diag("file.attachFailed", { error: att && att.error });
      return { text: `Result:\nERROR: could not attach the file(s) to the chat: ${(att && att.error) || "unknown error"}`, exit: 1 };
    }
    diag("file.attached", { names: files.map((f) => f.name) });
    return { text: `Result:\nAttached ${files.length} file(s) to this chat as file attachments: ${files.map((f) => f.name).join(", ")}`, exit: 0 };
  }

  // ════════════════════════════════════════════════════════════════════════
  //  COMPACTION  (summary -> New Chat -> DeepThink -> system prompt + summary)
  // ════════════════════════════════════════════════════════════════════════
  const clip = (s, n) => { s = String(s || ""); return s.length > n ? s.slice(0, n) + "…" : s; };

  // What gets pasted into the new chat after the system prompt.
  function buildCarry(summary) {
    let c = String(summary || "").trim();
    if (A.tasks.length) {
      c += "\n\nThe user's own messages so far (verbatim, oldest first, clipped):\n" +
        A.tasks.map((t, i) => `${i + 1}. ${t}`).join("\n");
    }
    if (A.ledger.length) c += "\n\nMost recent commands run (oldest first):\n" + A.ledger.map((l) => "- " + l).join("\n");
    return c;
  }

  // Used when DeepSeek could not write a summary (chat already full / errors).
  function fallbackSummary(lastText, why) {
    return `(Automatic summary: ${why || "the previous chat ended before a summary could be written"}.)\n` +
      "The goal is in the user's messages below. All work so far is saved as files in /workspace and in git history.\n" +
      "First action: run /linux ls -la && git log --oneline -5 2>/dev/null to see the current state, then continue." +
      (lastText ? `\n\nLast thing the assistant wrote:\n${clip(lastText, 1200)}` : "");
  }

  // After the new chat is open and empty: pick the model mode, make sure
  // DeepThink is ON, then send system prompt + carry. Returns base or null.
  async function bootNewChat(carry) {
    const mode = await P.ensureComposerReady("compact");
    const dt = await P.ensureDeepThinkOn();
    diag("compact.mode", { ready: mode && mode.ready, deepThinkFound: dt.found, deepThinkOn: dt.on });
    if (!mode || !mode.ready) {
      ui.banner("warn", "DeepSeek mode not ready", (mode && mode.detail) || "Could not prepare the new chat. Reload the page and tap Start.");
      return null;
    }
    if (dt.found && !dt.on) ui.toast("Could not switch DeepThink on automatically - please enable it by hand.");
    if (!(await humanPause("Sending context"))) return null;
    const base = await submitAndGetBase(DA.buildSystemPrompt({ carry, custom: SET.customInstructions }));
    return A.lastSendOk ? base : null;
  }

  // Opens a new chat and continues there. Returns the new `base`, or null on failure.
  async function compactAndContinue(summary, why) {
    if (A.compacting) return null;
    A.compacting = true;
    setStatus("Compacting: opening a new chat…");
    const carry = buildCarry(summary);
    lsSet(LS_PENDING, { carry, ts: Date.now() });        // survives a page reload
    diag("compact.begin", { len: carry.length, why });
    let ok = false;
    try {
      if (!(await humanPause("Opening new chat"))) return null;
      await P.openNewChat();                              // may reload the page (then resumeAfterReload takes over)
      const fresh = await waitFor(() => P.isFreshChat(), 20000);
      if (!fresh) {
        ui.banner("warn", "New chat did not open", "Open a new chat by hand, then tap Start. Your summary is saved and will be used (for 15 minutes).");
        return null;
      }
      if (A.stop) return null;
      const base = await bootNewChat(carry);
      if (base === null) return null;
      lsDel(LS_PENDING);
      A.turns = 0; A.compactCount++; A.ledger = []; A.compactPending = false;
      A.started = true;
      setStatus("Continuing in the new chat…");
      diag("compact.done", { count: A.compactCount });
      ok = true;
      return base;
    } catch (e) {
      diag("compact.error", { msg: String((e && e.message) || e) });
      ui.banner("warn", "Compaction failed", String((e && e.message) || e));
      return null;
    } finally {
      A.compacting = false;
      if (!ok && A.stop) lsDel(LS_PENDING);   // user cancelled: forget the saved summary
    }
  }

  // "Compact" button: ask for a summary now.
  async function manualCompact() {
    if (!A.started || A.compacting || A.starting) return;
    if (!SET.enabled) { ui.toast("Agent is off. Turn it on in ⚙ Settings."); return; }
    if (A.running) { A.turns = CFG.COMPACT_AFTER_TURNS; ui.toast("Will compact after the current step."); ui.refresh(); return; }
    A.compactPending = true;
    A.stop = false;
    const base = await submitAndGetBase(DA.FEEDBACK.compactRequest);
    if (A.lastSendOk) agentLoop(base); else A.compactPending = false;
  }

  // ════════════════════════════════════════════════════════════════════════
  //  THE AGENT LOOP
  // ════════════════════════════════════════════════════════════════════════
  async function agentLoop(base) {
    if (A.running || !SET.enabled) return;
    A.running = true; A.stop = false; A.stopping = false;
    let truncCount = 0; const MAX_TRUNC = 6;
    let parseErrors = 0; const MAX_PARSE_ERRORS = 4;
    let compactTries = 0, emergency = 0, dupSkips = 0;
    P.setInputLock(true);
    setStatus("Waiting for DeepSeek…");
    diag("loop.start", { base });
    try {
      while (!A.stop) {
        if (document.hidden && !keepAwake() && !A.stop) { if (!(await waitVisible()) || A.stop) break; }
        setStatus(A.compactPending ? "Waiting for the summary…" : "Waiting for DeepSeek…");
        const res = await waitForResponse(base);
        diag("response", { kind: res.kind });
        if (A.stop || res.kind === "stopped") break;

        // ── site limits: carry on in a fresh chat instead of dying ──
        if (res.kind === "context_limit" || res.kind === "too_long") {
          if (emergency < 2) {
            emergency++;
            ui.toast("DeepSeek's chat is full - continuing in a new chat.");
            const nb = await compactAndContinue(fallbackSummary("", "DeepSeek reported the chat was too long"), "limit");
            if (nb === null) break;
            base = nb; continue;
          }
          ui.banner("limit", "Conversation too long", "DeepSeek keeps reporting a length limit. Start a new chat and tap Start.");
          break;
        }
        if (res.kind === "no_editor") { ui.banner("warn", "Input box missing", res.detail || "The DeepSeek input box disappeared. Reload the page."); break; }
        if (res.kind === "timeout") { ui.banner("warn", "No response from DeepSeek", "DeepSeek did not respond in time. The loop stopped."); break; }
        if (res.kind === "empty") { ui.banner("warn", "DeepSeek returned an empty reply", "Nothing was run. Send \"continue\" or tap Start in a new chat."); break; }

        // ── reply cut off by a length limit: continue the SAME turn ──
        if (res.kind === "truncated") {
          if (P.turnHalted(res.item)) { diag("truncated.halted"); break; }
          if (truncCount < MAX_TRUNC) {
            truncCount++;
            if (P.clickContinueBtn() && await waitFor(() => P.isGenerating(), 2500)) { diag("truncated.continued"); continue; }
            ui.toast("Reply was cut off - asking DeepSeek to continue…");
            base = await autoSubmit(DA.FEEDBACK.truncated, "Resuming");
            if (base === null) break;
            continue;
          }
          ui.banner("warn", "Reply kept getting cut off", "Try a smaller task or tap Compact.");
          break;
        }
        truncCount = 0;

        // ── we asked for /compact: expect exactly that ──
        if (A.compactPending) {
          const c = res.kind === "tool" && res.calls.length === 1 ? res.calls[0] : null;
          let summary = null;
          if (c && c.cmd === "compact" && c.arg.trim()) summary = c.arg.trim();
          else if (compactTries < 2) {
            compactTries++;
            base = await autoSubmit(c && c.cmd === "compact" ? DA.FEEDBACK.compactEmpty : DA.FEEDBACK.compactRetry, "Retrying summary");
            if (base === null) break;
            continue;
          } else {
            // Give up asking; use any prose the model wrote, else the local ledger.
            const prose = res.kind === "text" ? res.text : "";
            summary = prose.length > 120 ? prose : fallbackSummary(prose, "the model did not produce a /compact block");
          }
          compactTries = 0;
          const nb = await compactAndContinue(summary, "auto");
          if (nb === null) break;
          base = nb; continue;
        }

        // ── malformed command: tell the model exactly what to fix ──
        if (res.kind === "parse_error") {
          if (++parseErrors > MAX_PARSE_ERRORS) {
            ui.banner("warn", "Command keeps failing to parse", "DeepSeek could not produce a readable command block. Send a hint yourself.");
            break;
          }
          ui.toast("Command could not be read - asking DeepSeek to rewrite it.");
          base = await autoSubmit(DA.FEEDBACK.parseError(res.reason), "Retrying");
          if (base === null) break;
          continue;
        }

        // ── a plain answer: the task is finished ──
        if (res.kind === "text") break;

        // ── a command ──
        if (res.kind === "tool") {
          parseErrors = 0;
          if (res.calls.length > 1) {
            base = await autoSubmit(DA.FEEDBACK.multiTool(res.calls.length), "Retrying");
            if (base === null) break;
            continue;
          }
          const call = res.calls[0];
          if (!DA.COMMANDS.includes(call.cmd)) {
            base = await autoSubmit(DA.FEEDBACK.unknownCommand(call.cmd), "Retrying");
            if (base === null) break;
            continue;
          }
          // /compact written by the model on its own initiative.
          if (call.cmd === "compact") {
            if (!call.arg.trim()) { base = await autoSubmit(DA.FEEDBACK.compactEmpty, "Retrying"); if (base === null) break; continue; }
            const nb = await compactAndContinue(call.arg.trim(), "model");
            if (nb === null) break;
            base = nb; continue;
          }
          // Idempotency: never run the same turn twice.
          if (wasExecuted(res.item)) {
            diag("tool.duplicateSkipped", { cmd: call.cmd });
            if (++dupSkips > 5) { ui.banner("warn", "Loop stuck", "The same command was seen again and again. Tap Stop and send a message."); break; }
            await sleep(2000); continue;
          }
          dupSkips = 0;
          rememberExecuted(res.item);

          setStatus("Running " + DAParse.describe(call));
          diag("tool.start", { cmd: call.cmd });
          const out = call.cmd === "file" ? await runFileCall(call) : await runCall(call);
          if (A.stop) break;
          A.turns++; pushLedger(call, out.exit); ui.refresh();
          diag("tool.done", { cmd: call.cmd, exit: out.exit });

          let toSend = out.text;
          // Time to compact? Piggy-back the request on this result (saves a turn).
          if (A.turns >= CFG.COMPACT_AFTER_TURNS) {
            A.compactPending = true; compactTries = 0;
            toSend += "\n\n" + DA.FEEDBACK.compactRequest;
            diag("compact.requested", { turns: A.turns });
          }
          base = await autoSubmit(toSend, "Sending result");
          if (base === null) break;
          continue;
        }
        break; // unknown kind: stop safely
      }
    } catch (e) {
      diag("loop.error", { msg: String((e && e.message) || e) });
      ui.banner("warn", "Internal loop error", String((e && e.message) || e));
    } finally {
      A.running = false; A.stop = false; A.stopping = false;
      A.compactPending = false;
      P.setInputLock(false);                 // always unlock the input box
      setStatus(!SET.enabled ? "Idle - agent off" : (A.started ? "Ready - type your task" : "Idle"));
      diag("loop.end");
    }
  }

  function stopLoop() {
    if (A.stopping) return;
    diag("stopLoop");
    A.stop = true; A.stopping = true;
    setStatus("Stopping…");
    try { P.stopGeneration(); } catch {}
    bridgeCall("/cancel", {}).catch(() => {});   // kill a running command
    ui.refresh();
  }

  // ════════════════════════════════════════════════════════════════════════
  //  STARTING A SESSION (no prompt) AND SENDING THE PROMPT
  // ════════════════════════════════════════════════════════════════════════
  // Checks the embedded Linux bridge and DeepSeek composer, then marks the
  // session active. It does NOT send the system prompt to DeepSeek.
  async function ensureBridge() {
    let h = await bridgeHealth();
    if (!h.ok && nativeHandler()) {
      // Ask the app to reopen the iSH sockets and probe the bridge again.
      const rec = await nativeCall({ action: "recoverRuntime" });
      if (rec && rec.ok) h = { ok: true, info: { mode: "ish" } };
      else h = await bridgeHealth();
    }
    return h;
  }

  async function initSession() {
    if (A.running || A.starting || A.compacting) return;
    if (!SET.enabled) { ui.toast("Agent is off. Turn it on in ⚙ Settings."); return; }
    A.starting = true; A.stop = false;
    setStatus("Starting the runtime…");
    try {
      const h = await ensureBridge();
      if (!h.ok) {
        ui.banner("err", "Bridge not reachable",
          "The embedded Alpine Linux runtime is not ready, and the in-app Python bridge did not start: " + (h.error || "unknown error") +
          "\nOpen ⚙ Settings and tap Runtime log to see the Linux boot messages, then tap Start again.");
        return;
      }
      if (h.info.mode === "in-app") {
        ui.toast("Using the in-app Python fallback (only /py). The embedded Alpine Linux runtime is still starting. Open ⚙ → Runtime log to see its progress.");
      }
      setStatus("Checking DeepSeek mode…");
      const mode = await P.ensureComposerReady("startup");
      if (!mode || !mode.ready) {
        ui.banner("warn", "DeepSeek mode not ready", (mode && mode.detail) || "Open a new chat or reload the page, then tap Start.");
        return;
      }
      A.started = true;
      rememberStartedKey();
      setStatus("Ready - type your task");
      ui.toast("Agent started. Type your task, or tap Send Prompt to give DeepSeek its instructions.");
    } catch (e) {
      ui.banner("warn", "Start failed", String((e && e.message) || e));
    } finally {
      A.starting = false;
      ui.refresh();
    }
  }

  // Sends the system prompt (and carried-over summary, if any) to DeepSeek.
  // Use it from the Send Prompt button at any time when idle.
  async function sendPrompt(carry) {
    if (A.running || A.starting || A.compacting) return;
    if (!SET.enabled) { ui.toast("Agent is off. Turn it on in ⚙ Settings."); return; }
    A.starting = true; A.stop = false;
    setStatus("Checking the bridge…");
    try {
      // A compaction that could not open a new chat leaves its summary behind:
      // use it (for 15 minutes) so the work carries over.
      if (carry === undefined) {
        const pend = lsGet(LS_PENDING, null);
        if (pend && Date.now() - (pend.ts || 0) < 15 * 60 * 1000 && P.chatIsEmpty()) {
          carry = pend.carry;
          ui.toast("Using the saved summary from your previous chat.");
        }
      }
      const h = await ensureBridge();
      if (!h.ok) {
        ui.banner("err", "Bridge not reachable",
          "The embedded Alpine Linux runtime is not ready, and the in-app Python bridge did not start: " + (h.error || "unknown error") +
          "\nOpen ⚙ Settings and tap Runtime log to see the Linux boot messages, then tap Send Prompt again.");
        return;
      }
      if (h.info.mode === "in-app") {
        ui.toast("Using the in-app Python fallback (only /py). The embedded Alpine Linux runtime is still starting. Open ⚙ → Runtime log to see its progress.");
      }
      const mode = await P.ensureComposerReady("startup");
      if (!mode || !mode.ready) {
        ui.banner("warn", "DeepSeek mode not ready", (mode && mode.detail) || "Open a new chat or reload the page, then tap Send Prompt.");
        return;
      }
      setStatus("Sending instructions…");
      const base = await submitAndGetBase(DA.buildSystemPrompt({ carry: carry || "", custom: SET.customInstructions }));
      if (!A.lastSendOk) return;
      lsDel(LS_PENDING);
      A.started = true;
      A.promptSent = true;
      rememberStartedKey();
      A.starting = false;
      agentLoop(base);                    // waits for the "Ready." reply (or first command)
    } catch (e) {
      ui.banner("warn", "Send Prompt failed", String((e && e.message) || e));
    } finally {
      A.starting = false;
      ui.refresh();
    }
  }

  // After a page reload in the middle of a compaction: finish the job.
  async function resumeAfterReload() {
    const pend = lsGet(LS_PENDING, null);
    if (!pend) return;
    if (Date.now() - (pend.ts || 0) > 10 * 60 * 1000) { lsDel(LS_PENDING); return; }
    setStatus("Resuming after new chat…");
    if (!(await waitFor(() => P.isFreshChat(), 30000))) {
      ui.banner("warn", "Could not resume", "Open a new empty chat and tap Start - your carried-over summary will be used.");
      return;
    }
    A.compacting = true;
    let base = null;
    try { base = await bootNewChat(pend.carry); } finally { A.compacting = false; }
    if (base === null) return;
    lsDel(LS_PENDING);
    A.started = true; A.turns = 0; A.compactCount++;
    rememberStartedKey();
    agentLoop(base);
  }

  // ── Remember which conversations have an active session (reload-proof) ────
  function rememberStartedKey() {
    const key = P.conversationKey();
    if (!key) return;
    const keys = new Set(lsGet(LS_STARTED, []));
    if (!keys.has(key)) { keys.add(key); lsSet(LS_STARTED, [...keys].slice(-50)); }
  }
  // Runs every 1.5 s: keeps A.started correct when you switch conversations.
  function syncSession() {
    try {
      const key = P.conversationKey();
      const busy = A.running || A.starting || A.compacting;
      if (key !== A.lastKey) {
        const prev = A.lastKey; A.lastKey = key;
        if (!busy) {
          // A brand-new chat just received its id: it is the SAME chat, keep going.
          if (!(prev === "" && key !== "" && A.started)) {
            A.started = key ? new Set(lsGet(LS_STARTED, [])).has(key) : false;
            A.promptSent = A.started;
          }
        }
      }
      if (A.started && key) rememberStartedKey();
      if (!busy) setStatus(!SET.enabled ? "Idle - agent off" : (A.started ? (A.promptSent ? "Ready - type your task" : "Ready - tap Send Prompt") : "Idle - tap Start"));
    } catch {}
  }

  // ════════════════════════════════════════════════════════════════════════
  //  YOUR OWN MESSAGES  (typed in DeepSeek's normal box)
  // ════════════════════════════════════════════════════════════════════════
  P.installSendHooks({
    isBlocked: () => A.running || A.starting || A.injecting || A.compacting,
    isStarted: () => A.started && SET.enabled,
    onBlockedAttempt: () => ui.toast("Tap Start or Send Prompt in the 🤖 panel first to switch the agent on in this chat."),
    onUserMessage: (base) => {
      // Keep the user's own words for the carry-over summary.
      const txt = (P.editorText() || "").trim();
      if (txt) { A.tasks.push(clip(txt, 500)); while (A.tasks.length > 3) A.tasks.shift(); }
      captureSendToken();
      if (SET.enabled && A.started && !A.running) agentLoop(base);
    },
    onNativeStop: () => { if (A.running) stopLoop(); },
    onNativeContinue: () => {},
  });

  // ════════════════════════════════════════════════════════════════════════
  //  GO
  // ════════════════════════════════════════════════════════════════════════
  function boot() {
    if (!document.body) { setTimeout(boot, 200); return; }
    ui.build();
    syncSession();
    setInterval(syncSession, 1500);
    setTimeout(resumeAfterReload, 1500);
    // Handy for debugging from a desktop console.
    window.__daAgent = { A, initSession, sendPrompt, stopLoop, manualCompact, bridgeCall, diag: () => _diag };
    diag("agent.loaded", { compactAfter: CFG.COMPACT_AFTER_TURNS });
  }
  boot();
})();
