// SPDX-License-Identifier: GPL-3.0-or-later
// ============================================================================
//  parser.js  -  turns a DeepSeek reply into runnable commands.
// ----------------------------------------------------------------------------
//  PURE text logic (no web page access), so it is easy to read and test.
//
//  The agent looks for blocks written like this:
//
//      ###ZS###
//      /py
//      print("hello")
//      ###END_ZS###
//
//  - The first line after ###ZS### is a slash command: /py /node /linux /github
//    /compact (the list lives in config.js -> COMMANDS).
//  - The rest of that line plus all following lines = the command's argument.
//
//  The marker patterns are forgiving about spaces / dashes / upper-lower case
//  because DeepSeek's markdown renderer sometimes mangles them
//  (e.g. "### ZS ###" or "###END-ZS###").
//
//  Derived from ZeroScript-Free v1.9.2 (core/parser.js, GPL-3.0): the
//  "open block still streaming" check and the DeepSeek DSML detector come
//  from there.
// ============================================================================
// eslint-disable-next-line no-unused-vars
const ZSParse = (() => {
  "use strict";

  // Start / end markers (global flag: we scan the whole reply for several).
  const START_SRC = "###\\s*ZS\\s*###";
  const END_SRC = "###\\s*END[_\\- ]?ZS\\s*###";
  const START_RE = new RegExp(START_SRC, "i");

  // DeepSeek sometimes answers in its OWN tool-call markup ("DSML") instead of
  // our block. It carries none of our markers, so without this check the turn
  // would be treated as a normal answer and the loop would silently stop.
  // Accepts plain, doubled and full-width bars.
  const DSML_RE = /<[\s\/]*[|｜][\s|｜]*DSML[\s|｜]*[|｜]/i;

  // All start / end marker positions in `text`.
  function markers(text) {
    const find = (src) => {
      const re = new RegExp(src, "gi");
      const out = [];
      let m;
      while ((m = re.exec(text))) out.push({ pos: m.index, len: m[0].length });
      return out;
    };
    return { starts: find(START_SRC), ends: find(END_SRC) };
  }

  // Does the reply contain (the beginning of) a command block at all?
  function hasToolSignature(text) {
    return !!text && START_RE.test(text);
  }

  // True if a block has STARTED but not CLOSED yet (still being streamed).
  // The response watcher uses this so it never parses half a command.
  function hasOpenToolBlock(text) {
    if (!text) return false;
    const { starts, ends } = markers(text);
    if (!starts.length) return false;
    const lastStart = starts[starts.length - 1].pos;
    return !ends.some((e) => e.pos > lastStart);
  }

  // Remove ``` fence lines the model may have put INSIDE the markers.
  function stripFences(body) {
    return body
      .replace(/\s+$/, "")                                 // ignore trailing blank space first
      .replace(/^\s*```[A-Za-z0-9_-]*[ \t]*\n/, "")
      .replace(/\n[ \t]*```[ \t]*$/, "");
  }

  // Parse the text between the markers.
  // Returns { cmd, arg } or { error: "empty" | "malformed", cmd? }.
  function parseBody(rawBody) {
    let body = stripFences(String(rawBody || "").replace(/\r/g, ""));
    body = body.replace(/^\s*\n/, "");                   // drop leading blank lines
    body = body.replace(/^[ \t]*(?:copy|json)[ \t]*\n/i, ""); // site code-chrome leftovers
    if (!body.trim()) return { error: "empty" };
    const lines = body.split("\n");
    const m = /^\s*\/([A-Za-z][\w-]*)\b[ \t]*(.*)$/.exec(lines[0]);
    if (!m) return { error: "malformed" };
    const cmd = m[1].toLowerCase();
    const firstRest = m[2];
    const rest = lines.slice(1).join("\n");
    let arg = firstRest;
    if (rest.length) arg = firstRest ? firstRest + "\n" + rest : rest;
    arg = arg.replace(/\s+$/, "");                       // trim trailing whitespace only
    return { cmd, arg };
  }

  // Parse every CLOSED block in the reply.
  // Returns { calls: [{cmd, arg}], errors: ["empty"|"malformed", ...], open: bool }
  function parseBlocks(text) {
    const out = { calls: [], errors: [], open: false };
    if (!text) return out;
    const { starts, ends } = markers(text);
    for (let i = 0; i < starts.length; i++) {
      const bodyStart = starts[i].pos + starts[i].len;
      const nextStart = i + 1 < starts.length ? starts[i + 1].pos : Infinity;
      const end = ends.find((e) => e.pos >= bodyStart && e.pos < nextStart);
      if (!end) { if (i === starts.length - 1) out.open = true; continue; }
      const parsed = parseBody(text.slice(bodyStart, end.pos));
      if (parsed.error) out.errors.push(parsed.error);
      else out.calls.push({ cmd: parsed.cmd, arg: parsed.arg });
    }
    return out;
  }

  // Short label for the status line, e.g. "/linux ls -la".
  function describe(call) {
    const first = (call.arg || "").split("\n")[0].slice(0, 60);
    return `/${call.cmd} ${first}`.trim();
  }

  return { START_RE, DSML_RE, hasToolSignature, hasOpenToolBlock, parseBody, parseBlocks, describe };
})();
