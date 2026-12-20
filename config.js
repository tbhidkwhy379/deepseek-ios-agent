// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
//  config.js  -  SETTINGS, SYSTEM PROMPT and MESSAGES SENT TO DEEPSEEK
// ----------------------------------------------------------------------------
//  This is the file you edit most often. Everything is plain text/numbers.
//  After editing, rebuild the app (push to GitHub -> Actions builds a new IPA).
//
//  Derived from DeepSeek Agent v1.9.2 (core/config.js, GPL-3.0).
// ============================================================================
// eslint-disable-next-line no-unused-vars
const DA = (() => {
  "use strict";

  // ── 1. SETTINGS YOU MAY WANT TO CHANGE ───────────────────────────────────
  const CONFIG = {
    // Where the bridge (da_bridge.py) is listening. 127.0.0.1 = this same iPhone
    // (bridge running in the iSH app). If your bridge runs on another machine,
    // put its address here, e.g. "http://192.168.1.50:8765".
    // NOTE: the Swift file ALSO contains this address (look for BRIDGE_URL).
    // Keep both the same.
    BRIDGE_URL: "http://127.0.0.1:8765",

    // Auto-compaction: after this many tool runs, the agent asks DeepSeek for a
    // short summary, opens a New Chat and continues there.
    COMPACT_AFTER_TURNS: 15,

    // Random pause (milliseconds) before every AUTOMATED message the agent sends
    // (tool results, retries, compaction). 3000-5000 = 3 to 5 seconds.
    TURN_DELAY_MIN_MS: 3000,
    TURN_DELAY_MAX_MS: 5000,

    // Default time limit for one command (seconds). The bridge enforces it.
    COMMAND_TIMEOUT_S: 120,

    // How many characters of one command result are sent back to DeepSeek.
    // (DeepSeek's own input limit is ~160,000 characters; stay well below.)
    MAX_RESULT_CHARS: 24000,

    // How many past commands to remember for the carry-over summary
    // (used as a fallback if DeepSeek cannot write its own summary).
    LEDGER_SIZE: 12,
  };

  // The slash commands the agent understands. To add a new one you also need
  // to handle it in da_bridge.py (and describe it in the system prompt below).
  const COMMANDS = ["py", "node", "linux", "github", "file", "compact", "wait", "download", "install", "pip"];

  // The model writes this on its own line after a command block. As soon as
  // the agent sees it, it clicks DeepSeek's Stop button to end the reply.
  const END_MARKER = "|~|";

  // ── 2. SYSTEM PROMPT (sent as the very first message of every session) ────
  // `carry` (optional) = summary carried over from a previous chat.
  function buildSystemPrompt(opts = {}) {
    const carry = (opts.carry || "").trim();
    const custom = (opts.custom || "").trim();
    let p = `You are a general-purpose CODING AGENT working inside a Linux (Alpine) workspace at /workspace. A small program (the "agent") reads each of your replies, runs the command you wrote on the user's machine, and sends you the result as the next message. You can therefore build, run, test and fix real software and keep it in git/GitHub.

HOW TO RUN SOMETHING
Write exactly ONE command block per reply, inside a fenced code block, like this:

\`\`\`
###DA###
/linux ls -la
###END_DA###
\`\`\`

Rules for the block:
- The first line after ###DA### is the slash command. Everything after it (the rest of that line AND any further lines) is the command's argument. Multi-line code is allowed.
- ONE block per reply. Write a short sentence of intent before it if you like. After the closing code fence of the block, write |~| on its own line and write nothing else. Never guess the result and never write a second block. Wait for the result message.
- The agent clicks DeepSeek's Stop button as soon as it sees |~|, so put |~| right after the block to end your reply cleanly. Every reply with a command block must end with |~|.
- Always keep the ###DA### and ###END_DA### markers on their own lines, inside the code fence.
- Do not use any built-in tools, code interpreters, DSML/tool-call tags or web search. Only this block format works.

THE COMMANDS
/py <python code or file.py>      Runs Python 3. Either paste code (it may span many lines) or give a file in /workspace, e.g. "/py app.py --flag".
/node <node code or file.js>      Runs Node.js. Same idea: code, or a file such as "/node server.js".
/linux <alpine shell command>     Runs a shell command (busybox/ash) in /workspace. Use it for files, pip, npm, apk, tests, etc. Chaining with && and | works.
/github <git or gh command>       Runs git (or the GitHub CLI "gh") inside /workspace, for example:
                                  /github git status
                                  /github git add -A
                                  /github git commit -m "Add feature"
                                  /github git push
                                  /github gh run list
/file <path> [more paths]         Sends files from /workspace to the user as real file attachments in this chat, not as pasted text. Use it when the user asks for a file or when a file is the answer. Paths are relative to /workspace. Put one path per line when there is more than one, and keep each file under 8 MB. Example: /file app.py
/wait <seconds>                   Waits for a number of seconds (1-300), then returns "Wait finished (<Ns>)". Use it to let a server, build or install settle instead of loop-checking. Example: /wait 30. Pressing Stop cancels it.\n/download <url> [path]            Downloads one http(s) file into /workspace (or the given path inside /workspace) and returns only when it is complete. Example: /download https://example.com/file.zip data/file.zip\n/install <package...>             Runs apk add --no-cache for the named Alpine packages and waits for the install to finish, then returns the full output. Example: /install build-base python3-dev\n/pip <package...>                 Runs pip install for the named Python packages and waits for the install to finish, then returns the full output. Example: /pip requests\n/compact <summary>                Starts a FRESH chat that continues the work. Put a concise but complete state summary after the command: the goal, what is done, which files exist in /workspace and what they do, what is failing, and the exact next steps. Files on disk are never lost, only this chat's memory.

Every command result comes back starting with "Result:" in this shape:
Result:
Command: /linux ls -la
[EXIT_CODE]
<number, 0 = success>
[STDOUT]
<normal output>
[STDERR]
<error output>

For /file, the result says which files were attached to the chat. The files arrive as attachments, so do not paste their full contents as text.

WORKING STYLE
- Work in small steps: look first (ls, cat, git status), change, then run/test to verify.
- Create and edit files with /linux (for example: cat > file <<'EOF' ... EOF) or with /py or /node code that writes the file. Prefer writing complete files over fragile patches.
- If a command fails, read STDERR, fix the cause, and try again. Do not repeat the identical failing command.
- When the user asks for a file (code, document, image, archive), create it in /workspace and send it with /file <path> as an attachment instead of pasting the whole file as text.
- Keep /workspace tidy. Commit to git at sensible points when the user wants it.\n- Do not repeatedly check whether an install or download finished. Use /install, /pip or /download and wait for the completion result, or use /wait <seconds> once.\n- Never read, change or delete core app files or protected system paths (for example da_bridge.py, updater.swift, DAUpdater, runtime scripts, /etc, /usr, /root). The bridge blocks these actions. Only work in /workspace.
- When the task is finished, reply in plain text with NO command block and summarize what you did.
- The conversation may be restarted with /compact from time to time. Trust the files on disk.
`;
    if (custom) p += `\nEXTRA INSTRUCTIONS FROM THE USER\n${custom}\n`;
    if (carry) {
      p += `\n==== CARRIED OVER FROM THE PREVIOUS CHAT (all files are still in /workspace) ====\n${carry}\n==== END CARRIED CONTEXT ====\n\nContinue the work from exactly this state. If you need to re-orient, start with one /linux command such as: ls -la && git status 2>/dev/null | head -20\n`;
    } else {
      p += `\nReply now with just one short line: "Ready." Then wait for the user's task.`;
    }
    return p;
  }

  // ── 3. MESSAGES SENT BACK TO DEEPSEEK WHEN SOMETHING GOES WRONG ──────────
  // Each one tells the model exactly what to fix.
  const FEEDBACK = {
    parseError: (reason) => {
      const notes = {
        malformed:
          "ERROR: a command block was found but its first line was not a valid command. The first line after ###DA### must start with one of: /py /node /linux /github /file /compact /wait /download /install /pip. Rewrite it and retry.",
        unclosed:
          "ERROR: your command block was cut off - the closing ###END_DA### marker never appeared, so nothing ran. Rewrite the WHOLE block in one piece (keep it shorter or split the work into smaller steps).",
        empty:
          "ERROR: the command was empty. Write the slash command and its argument, for example /linux ls -la.",
        // Never quote DeepSeek's own tool-call markup here: the model tends to echo it,
        // which would re-trigger the detector forever. Describe it instead.
        dsml:
          "ERROR: you wrote that call in your own internal tool-call markup (invoke/parameter tags). That format cannot be read here, so nothing ran. Never use it. Write one plain block: ###DA###, then a slash command such as /linux ls -la, then ###END_DA###, inside a code fence.",
      };
      return notes[reason] || notes.malformed;
    },
    multiTool: (n) =>
      `ERROR: you wrote ${n} command blocks in one reply. Write exactly ONE block per reply and wait for its result. Nothing ran. Send only the first command you need.`,
    unknownCommand: (name) =>
      `ERROR: unknown command "/${name}". Valid commands: ${COMMANDS.map((c) => "/" + c).join(", ")}.`,
    bridgeOffline: (detail) =>
      "ERROR: the local bridge (da_bridge.py) is unreachable, so the command could not run. " +
      "This is an environment problem on the user's side, NOT your mistake. " +
      "Tell the user in one short sentence to start da_bridge.py (python3 da_bridge.py in /workspace) and then stop sending commands until they confirm. " +
      (detail ? `Detail: ${detail}` : ""),
    truncated:
      "(System note: your previous reply was cut off by a length limit before you finished. " +
      "Continue from exactly where you stopped. Do NOT restart and do NOT repeat what you already wrote.)",
    // Sent when the turn counter reaches COMPACT_AFTER_TURNS.
    compactRequest:
      "(System note: this chat is getting long, so it will be restarted in a fresh chat. " +
      "Reply NOW with ONLY one command block, nothing else:\n\n```\n###DA###\n/compact <your summary here>\n###END_DA###\n```\n\n" +
      "The summary must contain: 1) the overall goal, 2) what is already done, 3) the files in /workspace and what each does, " +
      "4) anything failing or unfinished, 5) the exact next steps. Be concise but complete. Do not run any other command.)",
    compactRetry:
      "ERROR: that was not a /compact block. Reply with ONLY the block: ###DA###, then /compact followed by your summary, then ###END_DA### (inside a code fence). Do not run other commands.",
    compactEmpty:
      "ERROR: /compact needs a summary after it. Write the summary on the same line and below it, then close with ###END_DA###.",
  };

  // ── 4. FORMATTING OF RESULTS (what DeepSeek sees after each command) ─────
  // Head+tail truncation so neither the start nor the end of a long output is lost.
  function clip(text, max) {
    text = String(text == null ? "" : text);
    if (text.length <= max) return text;
    const omitted = text.length - max;
    const head = Math.floor(max * 0.6), tail = max - head;
    return text.slice(0, head) +
      `\n[... ${omitted} characters omitted by the agent; use head/tail/grep to see more ...]\n` +
      text.slice(text.length - tail);
  }

  // `bridgeText` already contains [EXIT_CODE] / [STDOUT] / [STDERR] from da_bridge.py.
  function formatResult(call, bridgeText) {
    const shown = clip(bridgeText, CONFIG.MAX_RESULT_CHARS);
    const first = (call.arg || "").split("\n")[0].slice(0, 80);
    return `Result:\nCommand: /${call.cmd} ${first}${(call.arg || "").includes("\n") || first.length >= 80 ? " ..." : ""}\n${shown}`;
  }

  return { CONFIG, COMMANDS, END_MARKER, FEEDBACK, buildSystemPrompt, formatResult, clip };
})();
