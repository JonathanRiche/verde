#!/usr/bin/env node

import readline from "node:readline";
import { Buffer } from "node:buffer";
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { closeSync, constants as fsConstants, existsSync, fstatSync, openSync, readFileSync, readSync, readdirSync, realpathSync, statSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, dirname, extname, join, resolve as resolvePath } from "node:path";
import * as claudeSdkStatic from "@anthropic-ai/claude-agent-sdk";

const write = (message) => {
  process.stdout.write(`${JSON.stringify(message)}\n`);
};

const fail = (message) => {
  // Claude Code's own output can quote its settings; the chat key stays here.
  write({ type: "error", message: String(message).replace(/vck1_[0-9a-f]*/gi, "vck1_***") });
  process.exitCode = 1;
};

function mimeTypeForPath(path) {
  switch (extname(String(path || "")).toLowerCase()) {
    case ".jpg":
    case ".jpeg":
      return "image/jpeg";
    case ".png":
      return "image/png";
    case ".gif":
      return "image/gif";
    case ".webp":
      return "image/webp";
    default:
      return undefined;
  }
}

// Stored chat images may have no extension, so the leading bytes decide the
// type and the extension is only a fallback.
function sniffImageMime(path) {
  let fd;
  try {
    fd = openSync(String(path), "r");
    const head = Buffer.alloc(12);
    const length = readSync(fd, head, 0, 12, 0);
    const bytes = head.subarray(0, length);
    if (bytes.length >= 8 && bytes.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))) return "image/png";
    if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return "image/jpeg";
    const ascii = bytes.toString("latin1");
    if (ascii.startsWith("GIF87a") || ascii.startsWith("GIF89a")) return "image/gif";
    if (ascii.startsWith("RIFF") && ascii.slice(8, 12) === "WEBP") return "image/webp";
    return undefined;
  } catch {
    return undefined;
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

function imageMimeType(path) {
  return sniffImageMime(path) ?? mimeTypeForPath(path);
}

function textFromContent(content) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  const chunks = [];
  for (const item of content) {
    if (item?.type === "text" && typeof item.text === "string") chunks.push(item.text);
  }
  return chunks.join("");
}

// Top-level assistant text from one partial-message stream event; null for
// anything else (tool input JSON, thinking, subagent streams).
function claudeTextDeltaFromStreamEvent(message) {
  if (message?.type !== "stream_event" || message.parent_tool_use_id) return null;
  const event = message.event;
  if (event?.type !== "content_block_delta" || event.delta?.type !== "text_delta") return null;
  return typeof event.delta.text === "string" && event.delta.text.length > 0 ? event.delta.text : null;
}

// True when a top-level stream event opens a new text content block. A turn
// can carry several text blocks back to back (around thinking or hidden
// tool use); their deltas must not run together ("fixed:The blank").
function claudeTextBlockStarts(message) {
  if (message?.type !== "stream_event" || message.parent_tool_use_id) return false;
  const event = message.event;
  return event?.type === "content_block_start" && event.content_block?.type === "text";
}

// Separator to put before a new text block so it starts its own paragraph.
function claudeTextBlockSeparator(emitted) {
  if (!emitted || emitted.endsWith("\n\n")) return "";
  return emitted.endsWith("\n") ? "\n" : "\n\n";
}

// Same shape, but for a child agent's partial text. The parent's own dedupe
// (`claudeUnstreamedText`) never sees these, so they stay ephemeral.
function claudeChildTextDeltaFromStreamEvent(message) {
  if (message?.type !== "stream_event") return null;
  const parentId = message.parent_tool_use_id;
  if (typeof parentId !== "string" || parentId.length === 0) return null;
  const event = message.event;
  if (event?.type !== "content_block_delta" || event.delta?.type !== "text_delta") return null;
  if (typeof event.delta.text !== "string" || event.delta.text.length === 0) return null;
  return { parentId, text: event.delta.text };
}

// The full assistant message repeats text already streamed token by token.
// Emit only what the stream did not carry (nothing in the common case), so
// the transcript never shows the reply twice.
function claudeUnstreamedText(text, streamedText) {
  if (!streamedText) return text;
  if (text === streamedText || streamedText.endsWith(text)) return "";
  if (text.startsWith(streamedText)) return text.slice(streamedText.length);
  return text;
}

let nextApprovalRequestId = 1;
const pendingApprovals = new Map();
// Real working directory noted by PreToolUse for each tool_use_id; bounded so
// non-asking tool calls never accumulate.
const claudeToolCwd = new Map();
const CLAUDE_TOOL_CWD_MAX = 256;
function rememberClaudeToolCwd(toolUseId, cwd) {
  if (typeof toolUseId !== "string" || toolUseId.length === 0) return;
  if (typeof cwd !== "string" || cwd.length === 0) return;
  if (claudeToolCwd.size >= CLAUDE_TOOL_CWD_MAX) {
    const oldest = claudeToolCwd.keys().next().value;
    if (oldest !== undefined) claudeToolCwd.delete(oldest);
  }
  claudeToolCwd.set(toolUseId, cwd);
}
function takeClaudeToolCwd(toolUseId) {
  if (typeof toolUseId !== "string" || toolUseId.length === 0) return undefined;
  const cwd = claudeToolCwd.get(toolUseId);
  claudeToolCwd.delete(toolUseId);
  return cwd;
}
let activeClaudePromptChannel = null;
let activeClaudeQuery = null;
let activeClaudeBackground = null;
// The lines about the turn's commands, see `createClaudeCommandLines`.
let activeClaudeCommands = null;
// While Verde stops the turn: called with the first sign that it has ended.
let claudeInterruptSettled = null;
let claudeTurnEnded = false;

// Longest wait for `idle` after the interrupted turn's result.
const CLAUDE_INTERRUPT_IDLE_WAIT_MS = 250;
// Claude reports the turn as over before its commands are gone. It kills one
// that ignores SIGTERM after 1.5 s.
const CLAUDE_COMMAND_EXIT_WAIT_MS = 2_000;
const CLAUDE_COMMAND_EXIT_POLL_MS = 20;
// Tasks that run inside Claude Code itself, so they always end with it. Shell
// commands are separate processes and can carry on.
const CLAUDE_IN_PROCESS_TASKS = new Set(["local_agent", "local_workflow", "in_process_teammate"]);

// Delivers a steer without waiting for the running tool. `now` makes the
// steer its own user turn (as `next` it rides on the next tool result as a
// reminder, which Claude may mistake for tool output). Backgrounding the
// blocking Bash commands and subagents is the SDK's Ctrl+B: they keep running
// and report through task notifications, so the steer is read in seconds,
// not when a long command or wait loop finally returns.
function steerClaude(prompt) {
  if (!activeClaudePromptChannel?.push(prompt, "now")) return false;
  activeClaudeQuery?.backgroundTasks?.()?.catch?.(() => {});
  return true;
}

// Live processes as { pid, ppid, pgid }, or null when `ps` does not answer.
function readProcesses() {
  return new Promise((resolve) => {
    execFile("ps", ["-A", "-o", "pid=,ppid=,pgid=,stat="], { maxBuffer: 16 * 1024 * 1024 }, (err, stdout) => {
      if (err) return resolve(null);
      resolve(stdout.split("\n").map((line) => line.trim().split(/\s+/))
        .filter(([, , , stat]) => stat && !stat.startsWith("Z"))
        .map(([pid, ppid, pgid]) => ({ pid, ppid, pgid })));
    });
  });
}

// The shell commands running under `rootPid`, each as the set of process
// groups in its tree. Claude Code starts a command as a group leader, unlike
// MCP servers and other helpers, and its shell may give the program another.
function runningCommands(processes, rootPid) {
  const commands = [];
  const visit = (parent, command) => {
    for (const { pid, ppid, pgid } of processes) {
      if (ppid !== parent) continue;
      let current = command;
      if (!current && pid === pgid) commands.push(current = new Set());
      current?.add(pgid);
      visit(pid, current);
    }
  };
  visit(String(rootPid), null);
  return commands;
}

// Waits until only background commands are left of `commands`. A command is
// followed to its last process: one that ignores SIGTERM outlives its shell.
async function waitForClaudeCommandsToEnd(commands) {
  const deadline = Date.now() + CLAUDE_COMMAND_EXIT_WAIT_MS;
  while (Date.now() < deadline) {
    const background = (activeClaudeBackground?.liveBackgroundTasks ?? []).filter((task) => task?.task_type === "local_bash").length;
    const processes = await readProcesses();
    if (processes) {
      const live = new Set(processes.map(({ pgid }) => pgid));
      if (commands.filter((groups) => [...groups].some((group) => live.has(group))).length <= background) return;
    }
    await new Promise((resolve) => setTimeout(resolve, CLAUDE_COMMAND_EXIT_POLL_MS));
  }
}

// Stops the turn the way Claude Code's own Esc does: the commands it was
// waiting for end, and commands it started in the background keep running.
// Killing Claude Code instead leaves every command running. Background agents
// are stopped first so that their commands do not outlive them. Verde kills
// Claude Code when it reads `interrupted`; exiting normally would also end the
// background commands.
async function interruptClaude() {
  const query = activeClaudeQuery;
  const commandLines = activeClaudeCommands;
  try {
    if (query) {
      // Windows needs no wait: Verde ends the whole job there, background
      // commands included.
      const processes = process.platform === "win32" ? null : await readProcesses();
      if (processes && runningCommands(processes, process.pid).length === 0) commandLines?.nothingRuns();
      const settled = claudeTurnEnded ? null : new Promise((resolve) => { claudeInterruptSettled = resolve; });
      claudeInterruptSettled ??= () => {};
      const agents = (activeClaudeBackground?.liveBackgroundTasks ?? []).filter((task) => CLAUDE_IN_PROCESS_TASKS.has(task?.task_type));
      await Promise.all([
        query.interrupt?.(),
        ...agents.map((task) => query.stopTask?.(task.task_id)?.catch?.(() => {})),
      ]);
      await settled;
      await waitForClaudeCommandsToEnd(runningCommands(processes ?? [], process.pid));
    }
  } catch {
    // Verde ends the process either way.
  }
  commandLines?.end();
  write({ type: "interrupted" });
}

function handleInputLine(line) {
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    return;
  }
  if (message?.type === "steer_prompt" && typeof message.request_id === "number") {
    let accepted = false;
    try {
      const prompt = buildClaudePrompt(message);
      // An add-on rides the next tool result; it still queries, so an early turn end cannot drop it.
      accepted = message.next_step
        ? activeClaudePromptChannel?.push(prompt, "next") ?? false
        : steerClaude(prompt);
    } catch {
      accepted = false;
    }
    write({ type: "steer_response", request_id: message.request_id, accepted });
    return;
  }
  if (message?.type === "interrupt") {
    void interruptClaude();
    return;
  }
  if (message?.type !== "approval_response" || typeof message.request_id !== "number") return;
  const pending = pendingApprovals.get(message.request_id);
  if (!pending) return;
  pendingApprovals.delete(message.request_id);
  pending.resolve(message.decision === "approve");
}

// Answers Claude Code from a person's decision. A long-running command goes on
// in the background once allowed. It is changed only then: until that point
// Claude Code's rules and the person both judge the command as Claude wrote it.
// Everything else is allowed as it was shown. The answer repeats it, because
// older versions (2.1.160 for one) run nothing otherwise.
async function requestToolApproval(toolName, input, options) {
  const requestId = nextApprovalRequestId++;
  const longRunning = longRunningClaudeCommand(toolName, input);
  // A copy, so that nothing can change between the question and the answer.
  const shown = JSON.parse(JSON.stringify(input ?? {}));
  const cwd = takeClaudeToolCwd(options?.toolUseID);
  activeClaudeCommands?.ask(options?.toolUseID);
  write({
    type: "approval_request",
    request_id: requestId,
    call_id: options?.toolUseID ?? String(requestId),
    tool_name: toolName,
    input: shown,
    background: longRunning !== null,
    cwd,
    blocked_path: options?.blockedPath,
    decision_reason: options?.decisionReason,
    decision_reason_type: typeof options?.decisionReasonType === "string" ? options.decisionReasonType : undefined,
    suppress_always_allow_rule: options?.suppressAlwaysAllowRule === true ? true : undefined,
    matched_ask_rule: options?.matchedAskRule != null && options?.matchedAskRule !== false ? true : undefined,
    requires_user_interaction: options?.requiresUserInteraction === true ? true : undefined,
    default_to_no: options?.defaultToNo === true ? true : undefined,
    auto_mode_unchecked: options?.autoModeUnchecked === true ? true : undefined,
    server_policy_ask_only: options?.serverPolicyAskOnly === true ? true : undefined,
    plan_floor_ask_only: options?.planFloorAskOnly === true ? true : undefined,
    checked_call_ask_only: options?.checkedCallAskOnly === true ? true : undefined,
    agent_id: typeof options?.agentID === "string" && options.agentID.length > 0 ? options.agentID : undefined,
    tool: options?.toolUseID ? claudeToolRow({ type: "tool_use", id: options.toolUseID, name: toolName, input }) : undefined,
  });

  const allowed = await new Promise((resolve) => {
    pendingApprovals.set(requestId, { resolve });
    options?.signal?.addEventListener("abort", () => {
      if (!pendingApprovals.has(requestId)) return;
      pendingApprovals.delete(requestId);
      resolve(false);
    }, { once: true });
  });

  if (allowed) activeClaudeCommands?.allow(options?.toolUseID);
  else if (!options?.signal?.aborted) activeClaudeCommands?.refuse(options?.toolUseID);
  return allowed
    ? {
      behavior: "allow",
      updatedInput: longRunning === null ? shown : detachClaudeCommand(shown, longRunning),
      toolUseID: options?.toolUseID,
      decisionClassification: "user_temporary",
    }
    : { behavior: "deny", message: "Denied by user", toolUseID: options?.toolUseID, decisionClassification: "user_reject" };
}

// The transcript row of a call, for calls that show none until they are refused.
function claudeToolRow(item) {
  const row = (kind, title, input) => ({ call_id: item.id, kind, title, input });
  const skill = skillCallFromClaudeToolUse(item);
  if (skill) return row(skill.kind, skill.title, skill.input);
  const command = commandFromClaudeToolUse(item);
  if (typeof command === "string") return row("execute", "", command);
  const mcpName = mcpNameFromClaudeToolUse(item);
  if (mcpName) return row("mcp", mcpName, jsonText(item.input));
  const subagent = subagentFromClaudeToolUse(item);
  if (subagent) return row("subagent", subagent.title, subagent.input);
  const diff = diffFromClaudeToolUse(item);
  if (diff) return row("edit", "", diff.path);
  return row("other", item.name, jsonText(item.input));
}

function claudeRoleFromSdkMessage(message) {
  if (message?.type === "user") return "user";
  if (message?.type === "assistant") return "assistant";
  if (message?.type === "system") return "system";
  return undefined;
}

function buildClaudePrompt(request) {
  const images = Array.isArray(request.images) ? request.images : [];
  if (images.length === 0) return request.prompt;

  const lines = [];
  if (request.prompt) lines.push(request.prompt);
  lines.push("", "Attached image file(s):");
  for (const image of images) {
    const path = image?.path;
    if (typeof path !== "string" || path.length === 0) {
      throw new Error("Claude image attachment is missing a local path.");
    }
    if (!imageMimeType(path)) {
      throw new Error(`Claude image attachment has an unsupported file type: ${path}`);
    }
    lines.push(`- ${path}`);
  }
  lines.push("", "Use the attached image file(s) as context for this request.");

  return lines.join("\n");
}

// The steer that cuts the turn may have been accepted before the previous
// result, so any steer in this run qualifies; a diagnostic-only error in a run
// that was never steered is still a failure.
function claudePreemptedBySteer(message, errors, steerCount) {
  if (message?.subtype !== "error_during_execution" || steerCount === 0) return false;
  return errors.length > 0 && errors.every((item) => item.startsWith("[ede_diagnostic]"));
}

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

// Verde names each turn's prompt so a rewind can later fork the session just
// before it (`forkSession({ upToMessageId })` accepts a uuid supplied here).
function claudeUserMessage(prompt, priority, uuid) {
  return {
    type: "user",
    session_id: "",
    message: { role: "user", content: [{ type: "text", text: prompt }] },
    parent_tool_use_id: null,
    ...(priority ? { priority } : {}),
    ...(typeof uuid === "string" && UUID_PATTERN.test(uuid) ? { uuid } : {}),
  };
}

function createClaudePromptChannel(initialPrompt, initialUuid) {
  const queued = [claudeUserMessage(initialPrompt, undefined, initialUuid)];
  let waiting = null;
  let closed = false;
  // Counts accepted prompts so the caller can tell whether a steer arrived
  // after Claude's last result.
  let generation = 0;

  const next = () => {
    if (queued.length > 0) return Promise.resolve(queued.shift());
    if (closed) return Promise.resolve(null);
    return new Promise((resolve) => {
      waiting = resolve;
    });
  };

  return {
    get generation() {
      return generation;
    },
    push(prompt, priority) {
      if (closed) return false;
      generation += 1;
      const message = claudeUserMessage(prompt, priority);
      if (waiting) {
        const resolve = waiting;
        waiting = null;
        resolve(message);
      } else {
        queued.push(message);
      }
      return true;
    },
    close() {
      if (closed) return;
      closed = true;
      if (waiting) {
        const resolve = waiting;
        waiting = null;
        resolve(null);
      }
    },
    async *messages() {
      while (true) {
        const message = await next();
        if (!message) return;
        yield message;
      }
    },
  };
}

function emitClaudeSdkMessage(message) {
  const role = claudeRoleFromSdkMessage(message);
  const text = textFromContent(message?.message?.content ?? message?.content);
  if (role && text) write({ type: "message", role, text });
}

function commandFromClaudeToolUse(item) {
  if (item?.type !== "tool_use") return null;
  const name = String(item.name ?? "").toLowerCase();
  if (name !== "bash" && name !== "shell") return null;
  const input = item.input ?? {};
  return input.command ?? input.cmd ?? null;
}

function mcpNameFromClaudeToolUse(item) {
  if (item?.type !== "tool_use") return null;
  const name = String(item.name ?? "");
  if (!name.startsWith("mcp__")) return null;
  const parts = name.split("__").filter(Boolean);
  if (parts.length < 3) return name;
  return `${parts[1]}.${parts.slice(2).join("__")}`;
}

function subagentFromClaudeToolUse(item) {
  if (item?.type !== "tool_use") return null;
  const name = String(item.name ?? "");
  const input = item.input && typeof item.input === "object" ? item.input : {};
  const named = ["task", "agent", "subagent", "taskexecute"].includes(name.toLowerCase());
  const typed = typeof input.subagent_type === "string" && input.subagent_type.trim().length > 0;
  if (!named && !typed) return null;
  const title =
    (typeof input.description === "string" && input.description.trim()) ||
    (typeof input.prompt === "string" && input.prompt.trim()) ||
    (typeof input.subagent_type === "string" && input.subagent_type.trim()) ||
    name;
  return { title, input: jsonText(item.input) };
}

// ---- When a command's line is written ----
//
// Claude Code names a command before it decides about it, or a person does. In
// a supervised chat its line therefore waits for a sign that the command runs:
// the person's yes, a task event (after about 3 s, newer versions only), or its
// result. A command that didn't run gets a line that says so. With full access
// nobody is asked, so the line comes at once.
//
// A line has `start(over)`, `over` when the command has already ended, and
// `notRun(title, reason)`. With `refused()` it leaves a person's no to Verde,
// which shows the refused call itself.
function createClaudeCommandLines(supervised) {
  const waiting = new Map();
  const seen = new Set();
  const undecided = new Set();
  const allowed = new Set();
  const refused = new Set();
  let nothingRuns = false;
  const start = (id, over = false) => {
    const line = waiting.get(id);
    waiting.delete(id);
    line?.start(over);
  };
  return {
    supervised,
    add(id, line) {
      if (!supervised || typeof id !== "string") return line.start(false);
      if (seen.has(id)) return;
      seen.add(id);
      waiting.set(id, line);
      if (allowed.has(id)) start(id);
    },
    ask(id) { undecided.add(id); },
    allow(id) {
      undecided.delete(id);
      allowed.add(id);
      start(id);
    },
    refuse(id) { refused.add(id); },
    runs(id) { start(id); },
    // For a command's result. False when the command didn't run: that is said
    // here, and the result needs no line of its own.
    finish(item) {
      const line = waiting.get(item.tool_use_id);
      if (!line) return true;
      const text = item.is_error === true ? claudeToolResultText(item) ?? "" : "";
      const unclear = /^(\[Request interrupted|The user doesn't want to )/.test(text);
      if (line.refused && refused.has(item.tool_use_id)) line.refused();
      else if (undecided.has(item.tool_use_id)) line.notRun("Command not run", "It wasn't allowed, so it didn't run.");
      else if (CLAUDE_NOT_RUN.test(text)) line.notRun("Command not run", `Claude Code didn't run it: ${truncateChildText(text)}`);
      else if (unclear) line.notRun("Command stopped", "It was stopped. It may have run in part.");
      else {
        start(item.tool_use_id, true);
        return true;
      }
      waiting.delete(item.tool_use_id);
      return false;
    },
    // Said when Verde stops the turn: whatever still waits then hasn't run.
    nothingRuns() { nothingRuns = true; },
    // The turn is over, and no more results come.
    end() {
      for (const [id, line] of waiting) {
        if (nothingRuns || undecided.has(id)) line.notRun("Command not run", "The turn ended before it ran.");
        else line.notRun("Command stopped", "The turn ended. It may have run in part.");
      }
      waiting.clear();
    },
  };
}

// The result of a command that Claude Code turned down by itself. One that ran
// and failed starts with its exit code.
const CLAUDE_NOT_RUN = /^(?!Exit code )(<tool_use_error>|PreToolUse:|Permission to use [\s\S]*denied|[\s\S]*(requires? approval|haven't granted it yet|don't ask mode))/;

// The reason comes first: apps take a row that starts with a shell for a
// command that ran.
function writeClaudeCommandNotRun(command, title, reason) {
  const fence = "`".repeat(Math.max(3, ...Array.from(command.matchAll(/`+/g), ([ticks]) => ticks.length + 1)));
  write({ type: "stream_event", title, body: `${reason}\n\n${fence}\n${command}\n${fence}` });
}

const CHILD_TOOL_RESULT_LIMIT = 4000;

// Provider-neutral kind for a tool the child agent invoked, so the subagent
// pane renders the same cards as a top-level transcript.
function claudeChildToolKind(item) {
  const name = String(item?.name ?? "");
  const lower = name.toLowerCase();
  if (subagentFromClaudeToolUse(item)) return "subagent";
  if (name.startsWith("mcp__")) return "mcp";
  if (lower === "bash" || lower === "shell") return "execute";
  if (lower === "read" || lower === "notebookread") return "read";
  if (lower === "edit" || lower === "write" || lower === "multiedit" || lower === "notebookedit") return "edit";
  if (lower === "grep" || lower === "glob" || lower === "ls") return "search";
  if (lower === "webfetch" || lower === "websearch") return "fetch";
  return "other";
}

function claudeChildToolTitle(item, kind) {
  const input = item?.input && typeof item.input === "object" ? item.input : {};
  switch (kind) {
    case "execute":
      return "";
    case "mcp":
      return mcpNameFromClaudeToolUse(item) ?? String(item?.name ?? "");
    case "subagent":
      return subagentFromClaudeToolUse(item)?.title ?? String(item?.name ?? "");
    default: {
      const target = input.file_path ?? input.path ?? input.pattern ?? input.url ?? input.query;
      const name = String(item?.name ?? "Tool");
      return typeof target === "string" && target.length > 0 ? `${name} ${target}` : name;
    }
  }
}

function claudeChildToolInput(item, kind) {
  if (kind === "execute") return commandFromClaudeToolUse(item) ?? jsonText(item?.input);
  return jsonText(item?.input);
}

function truncateChildText(text) {
  if (typeof text !== "string") return text;
  if (text.length <= CHILD_TOOL_RESULT_LIMIT) return text;
  return `${text.slice(0, CHILD_TOOL_RESULT_LIMIT)}\n… (${text.length - CHILD_TOOL_RESULT_LIMIT} more characters)`;
}

// Child-agent messages (parent_tool_use_id set) become transcript chunks on
// the parent's subagent call instead of rows in the parent transcript.
// `nestedAncestorByToolUseId` maps a nested agent's Task tool_use id to the
// top-level call that owns it, so grandchildren never address a call id the
// consumers have never seen (which would mint a stray top-level card).
// A background agent launched in an earlier turn (or resumed with
// SendMessage) streams under its original call id, which this turn has no
// card for. Open a live card so the GUI shows it running instead of an
// untracked status-less row; the earlier turn's card was already finalized.
function openResumedClaudeSubagent(callId, subagentByToolUseId, nestedAncestorByToolUseId, backgroundState) {
  if (!backgroundState || subagentByToolUseId.has(callId) || nestedAncestorByToolUseId.has(callId)) return;
  // This turn never saw the launch call; a task event may already have named it.
  const title = backgroundState.subagentTitles.get(callId) ?? "";
  subagentByToolUseId.set(callId, title);
  backgroundState.resumedSubagentIds.add(callId);
  write({ type: "tool_call_event", call_id: callId, title, kind: "subagent", status: "in_progress" });
}

// The SDK's task events carry an agent's description even in a turn that did
// not launch it. Remember it for a resumed card, and name one already opened
// untitled, so its card is not left titled by its streamed transcript.
function nameResumedClaudeSubagent(message, subagentByToolUseId, backgroundState) {
  if (message?.type !== "system" || (message.subtype !== "task_started" && message.subtype !== "task_progress")) return;
  const callId = message.tool_use_id;
  const title = typeof message.description === "string" ? message.description.trim() : "";
  if (typeof callId !== "string" || callId.length === 0 || title.length === 0) return;
  backgroundState.subagentTitles.set(callId, title);
  // Only a card opened untitled; launches in this turn already carry their title.
  if (subagentByToolUseId.get(callId) !== "") return;
  subagentByToolUseId.set(callId, title);
  write({ type: "tool_call_event", call_id: callId, title, kind: "subagent" });
}

// Resumed agents have no launch result here, so their notification may name
// a different call; once the SDK reports no live background work they are done.
function finishResumedClaudeSubagents(subagentByToolUseId, backgroundState) {
  for (const callId of backgroundState.resumedSubagentIds) {
    write({ type: "tool_call_event", call_id: callId, title: subagentByToolUseId.get(callId) ?? "", kind: "subagent", status: "completed" });
    subagentByToolUseId.delete(callId);
  }
  backgroundState.resumedSubagentIds.clear();
}

function emitClaudeChildTranscript(message, subagentByToolUseId, nestedAncestorByToolUseId, backgroundState, commandLines) {
  const originId = message?.parent_tool_use_id;
  if (typeof originId !== "string" || originId.length === 0) return false;
  if (message.type !== "assistant" && message.type !== "user") return false;
  const parentId = nestedAncestorByToolUseId.get(originId) ?? originId;
  openResumedClaudeSubagent(parentId, subagentByToolUseId, nestedAncestorByToolUseId, backgroundState);
  // Entries from a nested agent stay on the ancestor's transcript but carry
  // the nested call they belong to, so the pane can nest them one level down.
  const nestedId = parentId === originId ? null : originId;
  const content = message?.message?.content ?? message?.content;
  // Text in a child `user` message is the task prompt the SDK echoes back
  // (the pane already shows it as the "You" row); only tool results matter.
  const keepText = message.type === "assistant";
  let entries = [];
  const push = (entry) => entries.push(nestedId ? { ...entry, parent: nestedId } : entry);
  const send = () => {
    if (entries.length === 0) return;
    write({
      type: "tool_call_event",
      call_id: parentId,
      title: subagentByToolUseId.get(parentId) ?? "",
      kind: "subagent",
      transcript: entries.map((entry) => JSON.stringify(entry)).join("\n") + "\n",
    });
    entries = [];
  };
  // What a command's line adds after this message has been sent.
  let sent = false;
  const add = (...later) => {
    later.forEach(push);
    if (sent) send();
  };
  if (typeof content === "string") {
    if (keepText && content.length > 0) push({ type: "text", text: content });
  } else if (Array.isArray(content)) {
    for (const item of content) {
      if (item?.type === "text" && typeof item.text === "string" && item.text.length > 0) {
        if (keepText) push({ type: "text", text: item.text });
      } else if (item?.type === "thinking" && typeof item.thinking === "string" && item.thinking.length > 0) {
        if (keepText) push({ type: "thinking", text: truncateChildText(item.thinking) });
      } else if (item?.type === "tool_use" && typeof item.id === "string") {
        const kind = claudeChildToolKind(item);
        // Deeper levels resolve to the same top-level ancestor, so one lookup
        // routes any depth while `parent` still names the immediate agent.
        if (kind === "subagent") nestedAncestorByToolUseId.set(item.id, parentId);
        const call = { type: "tool_use", id: item.id, kind, title: claudeChildToolTitle(item, kind), input: claudeChildToolInput(item, kind) };
        if (kind === "execute") {
          commandLines.add(item.id, {
            start: () => add(call),
            notRun: (title, reason) => add({ ...call, kind: "other", title }, { type: "tool_result", id: item.id, is_error: true, output: reason }),
          });
        } else push(call);
      } else if (item?.type === "tool_result" && typeof item.tool_use_id === "string") {
        if (commandLines.finish(item)) push({ type: "tool_result", id: item.tool_use_id, is_error: item.is_error === true, output: truncateChildText(claudeToolResultText(item)) });
      }
    }
  }
  send();
  sent = true;
  return true;
}

// Token-level child text. `transcript_delta` is ephemeral: consumers show it
// while the child block streams and drop it once the block's `text` entry
// lands in `transcript`, so nothing is persisted twice.
function emitClaudeChildTranscriptDelta(message, subagentByToolUseId, nestedAncestorByToolUseId, backgroundState) {
  const delta = claudeChildTextDeltaFromStreamEvent(message);
  if (!delta) return false;
  // A nested agent has no live card of its own: streaming its tokens onto the
  // ancestor would show them as the direct child's reply. They arrive with the
  // block's `text` entry instead, tagged with their `parent`.
  if (nestedAncestorByToolUseId.has(delta.parentId)) return true;
  openResumedClaudeSubagent(delta.parentId, subagentByToolUseId, nestedAncestorByToolUseId, backgroundState);
  write({
    type: "tool_call_event",
    call_id: delta.parentId,
    title: subagentByToolUseId.get(delta.parentId) ?? "",
    kind: "subagent",
    transcript_delta: delta.text,
  });
  return true;
}

function jsonText(value) {
  if (value === undefined || value === null) return null;
  if (typeof value === "string") return value;
  try {
    return JSON.stringify(value, null, 2);
  } catch {
    return String(value);
  }
}

function claudeToolResultText(item) {
  const content = item?.content;
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return jsonText(content);
  const text = content
    .filter((block) => block?.type === "text" && typeof block.text === "string")
    .map((block) => block.text)
    .join("\n");
  return text || jsonText(content);
}

function diffFromClaudeToolUse(item) {
  if (item?.type !== "tool_use") return null;
  const name = String(item.name ?? "").toLowerCase();
  const input = item.input && typeof item.input === "object" ? item.input : {};
  const path = input.file_path ?? input.path ?? input.notebook_path;
  if (typeof path !== "string" || path.length === 0) return null;

  const makePatch = (oldText, newText, created = false) => {
    const oldLines = oldText.length === 0 ? [] : String(oldText).split("\n");
    const newLines = newText.length === 0 ? [] : String(newText).split("\n");
    const header = created
      ? [`--- /dev/null`, `+++ b/${path}`]
      : [`--- a/${path}`, `+++ b/${path}`];
    const oldRange = oldLines.length === 0 ? "0,0" : `1,${oldLines.length}`;
    const newRange = newLines.length === 0 ? "0,0" : `1,${newLines.length}`;
    return [
      ...header,
      `@@ -${oldRange} +${newRange} @@`,
      ...oldLines.map((line) => `-${line}`),
      ...newLines.map((line) => `+${line}`),
    ].join("\n");
  };

  if (name === "edit" || name === "str_replace") {
    const oldText = input.old_string ?? input.old_str;
    const newText = input.new_string ?? input.new_str;
    if (typeof oldText !== "string" || typeof newText !== "string") return null;
    return {
      path,
      additions: newText.length === 0 ? 0 : newText.split("\n").length,
      deletions: oldText.length === 0 ? 0 : oldText.split("\n").length,
      patch: makePatch(oldText, newText),
    };
  }
  if (name === "write") {
    const content = input.content;
    if (typeof content !== "string") return null;
    return {
      path,
      additions: content.length === 0 ? 0 : content.split("\n").length,
      deletions: 0,
      patch: makePatch("", content, true),
    };
  }
  // The daemon attributes changed files to the chat from these events, so
  // every file-editing tool reports its path, even without an exact patch.
  if (name === "multiedit") {
    const edits = Array.isArray(input.edits) ? input.edits : [];
    const pairs = edits.filter((edit) => typeof edit?.old_string === "string" && typeof edit?.new_string === "string");
    const oldText = pairs.map((edit) => edit.old_string).join("\n");
    const newText = pairs.map((edit) => edit.new_string).join("\n");
    return {
      path,
      additions: newText.length === 0 ? 0 : newText.split("\n").length,
      deletions: oldText.length === 0 ? 0 : oldText.split("\n").length,
      patch: pairs.length > 0 ? makePatch(oldText, newText) : undefined,
    };
  }
  if (name === "notebookedit") {
    const source = typeof input.new_source === "string" ? input.new_source : "";
    return {
      path,
      additions: source.length === 0 ? 0 : source.split("\n").length,
      deletions: 0,
      patch: undefined,
    };
  }
  return null;
}

function backgroundCommandMode(command) {
  if (/\bgh\s+run\s+watch\b/.test(command)) return "tracked";
  if (/\b(bun|npm|pnpm|yarn)\s+(run\s+)?(dev|dev:[\w:-]+|start)\b/.test(command)) return "detached";
  if (/\b(vite|next|astro|wrangler|alchemy)\s+(dev|start|preview|serve)\b/.test(command)) return "detached";
  if (/\btail\s+-(?:[^\s]*[fF][^\s]*)\b/.test(command)) return "detached";
  if (/(?:^|[;&|]\s*)watch\s+(?:-[^\s]+\s+)*/.test(command)) return "detached";
  if (/(?:^|[;&|]\s*)while\s+(?:true|:)\s*;\s*do\b/.test(command)) return "detached";
  if (/(?:^|[;&|]\s*)for\s*\(\(\s*;\s*;\s*\)\)\s*;\s*do\b/.test(command)) return "detached";
  if (/(?:^|[;&|]\s*)for\s+\w+\s+in\b[\s\S]*;\s*do\b[\s\S]*\bsleep\s+\d+/.test(command)) return "detached";
  return null;
}

function shellQuote(value) {
  return `'${String(value).replaceAll("'", "'\\''")}'`;
}

function powershellQuote(value) {
  return `'${String(value).replaceAll("'", "''")}'`;
}

function powershellInvocation(script) {
  const encoded = Buffer.from(script, "utf16le").toString("base64");
  return `powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ${encoded}`;
}

function randomTaskId() {
  return `vbg${Math.random().toString(36).slice(2, 10)}`;
}

function detachedTaskPaths(taskId) {
  const base = process.platform === "win32" ? tmpdir() : "/tmp";
  const commandSuffix = process.platform === "win32" ? ".command.ps1" : ".command";
  return {
    command: join(base, `verde-claude-bg-${taskId}${commandSuffix}`),
    log: join(base, `verde-claude-bg-${taskId}.log`),
    pid: join(base, `verde-claude-bg-${taskId}.pid`),
  };
}

function detachedTaskStopCommand(taskId) {
  const { pid } = detachedTaskPaths(taskId);
  if (process.platform === "win32") {
    return powershellInvocation([
      `$rawPid = [System.IO.File]::ReadAllText(${powershellQuote(pid)}).Trim()`,
      "$taskPid = 0",
      "if (-not [int]::TryParse($rawPid, [ref]$taskPid)) { throw 'Invalid Verde background task PID' }",
      "$taskkill = Join-Path $env:SystemRoot 'System32\\taskkill.exe'",
      "& $taskkill '/PID' ([string]$taskPid) '/T' '/F'",
      "if ($LASTEXITCODE -ne 0) { throw 'Failed to stop Verde background task tree' }",
    ].join("; "));
  }
  return `pid=$(cat ${shellQuote(pid)}); kill -TERM -- -$pid 2>/dev/null || kill -TERM "$pid"`;
}

function detachedTaskSummary(taskId) {
  const paths = detachedTaskPaths(taskId);
  return [
    `Verde task ID: ${taskId}`,
    `Output log: ${paths.log}`,
    `PID file: ${paths.pid}`,
    `Stop command: ${detachedTaskStopCommand(taskId)}`,
  ].join("\n");
}

function detachedPosixShellCommand(command, taskId) {
  const paths = detachedTaskPaths(taskId);
  const quotedCommand = shellQuote(command);
  const quotedCommandFile = shellQuote(paths.command);
  const quotedLog = shellQuote(paths.log);
  const quotedPid = shellQuote(paths.pid);
  const quotedStop = shellQuote(detachedTaskStopCommand(taskId));
  return [
    `printf '%s\\n' ${quotedCommand} > ${quotedCommandFile}`,
    `if command -v setsid >/dev/null 2>&1; then setsid sh -lc ${quotedCommand} > ${quotedLog} 2>&1 & else sh -lc ${quotedCommand} > ${quotedLog} 2>&1 & fi`,
    "pid=$!",
    `printf '%s\\n' "$pid" > ${quotedPid}`,
    `printf 'Verde background task ${taskId} started. PID: %s. Output log: ${paths.log}. Stop command: %s\\n' "$pid" ${quotedStop}`,
  ].join("; ");
}

function detachedPowerShellCommand(command, taskId) {
  const paths = detachedTaskPaths(taskId);
  const childScript = `& ${powershellQuote(paths.command)} *> ${powershellQuote(paths.log)}`;
  const childEncoded = Buffer.from(childScript, "utf16le").toString("base64");
  const launcher = [
    "$ErrorActionPreference = 'Stop'",
    `$utf8 = New-Object System.Text.UTF8Encoding($false)`,
    `[System.IO.File]::WriteAllText(${powershellQuote(paths.command)}, ${powershellQuote(command)}, $utf8)`,
    `$childArgs = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', '${childEncoded}')`,
    "$child = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $childArgs -WorkingDirectory (Get-Location).Path -WindowStyle Hidden -PassThru",
    `[System.IO.File]::WriteAllText(${powershellQuote(paths.pid)}, [string]$child.Id, $utf8)`,
    `Write-Output ('Verde background task ${taskId} started. PID: ' + $child.Id + '. Output log: ${String(paths.log).replaceAll("'", "''")}')`,
  ].join("; ");
  return powershellInvocation(launcher);
}

function detachedShellCommand(command, taskId) {
  return process.platform === "win32"
    ? detachedPowerShellCommand(command, taskId)
    : detachedPosixShellCommand(command, taskId);
}

function backgroundTaskResultTitle(status) {
  switch (status) {
    case "completed":
      return "Background task completed";
    case "failed":
      return "Background task failed";
    case "stopped":
      return "Background task stopped";
    default:
      return "Background task updated";
  }
}

function backgroundTaskBody(command, summary) {
  if (typeof summary === "string" && summary.trim().length > 0) {
    return `${command}\n\n${summary.trim()}`;
  }
  return command;
}

function emitClaudeTaskNotification(message, commandByToolUseId, backgroundState, subagentByToolUseId) {
  if (message?.type === "system" && message?.subtype === "task_started") {
    if (message.task_id && message.tool_use_id) backgroundState.taskToolUseIds.set(message.task_id, message.tool_use_id);
    return false;
  }
  if (message?.type !== "system" || message?.subtype !== "task_notification") return false;
  const toolUseId = message.tool_use_id ?? backgroundState.taskToolUseIds.get(message.task_id);
  backgroundState.taskToolUseIds.delete(message.task_id);
  const subagentTitle = subagentByToolUseId.get(toolUseId);
  const resumed = backgroundState.resumedSubagentIds.has(toolUseId);
  if ((subagentTitle && backgroundState.trackedToolUseIds.has(toolUseId)) || resumed) {
    backgroundState.trackedToolUseIds.delete(toolUseId);
    backgroundState.resumedSubagentIds.delete(toolUseId);
    subagentByToolUseId.delete(toolUseId);
    const failed = message.status !== "completed";
    write({
      type: "tool_call_event",
      call_id: toolUseId,
      title: subagentTitle,
      kind: "subagent",
      status: failed ? "failed" : "completed",
      output: failed ? undefined : message.summary,
      error_text: failed ? message.summary || `Background agent ${message.status}` : undefined,
    });
    return true;
  }
  if (typeof toolUseId !== "string" || !backgroundState.trackedToolUseIds.has(toolUseId)) return false;
  const command = typeof toolUseId === "string"
    ? commandByToolUseId.get(toolUseId)
    : null;
  if (!command) return false;

  if (typeof toolUseId === "string") backgroundState.trackedToolUseIds.delete(toolUseId);
  const details = [];
  if (typeof message.task_id === "string" && message.task_id.length > 0) details.push(`Claude task ID: ${message.task_id}`);
  if (typeof message.output_file === "string" && message.output_file.length > 0) details.push(`Output log: ${message.output_file}`);
  if (typeof message.summary === "string" && message.summary.trim().length > 0) details.push(message.summary.trim());
  write({
    type: "stream_event",
    title: backgroundTaskResultTitle(message.status),
    body: backgroundTaskBody(command, details.join("\n")),
  });
  return true;
}

function commandShouldTrackUntilNotification(command, item) {
  const mode = backgroundCommandMode(command);
  if (mode === "detached") return false;
  return mode === "tracked" || item?.input?.run_in_background === true;
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function scheduleBackgroundTask(query, toolUseId, command, backgroundState, alreadyBackgrounded) {
  if (!toolUseId) return;
  if (backgroundState.scheduledToolUseIds.has(toolUseId)) return;
  backgroundState.scheduledToolUseIds.add(toolUseId);
  backgroundState.trackedToolUseIds.add(toolUseId);
  write({ type: "stream_event", title: "Background command", body: command });
  if (alreadyBackgrounded) return;
  if (typeof query?.backgroundTasks !== "function") {
    backgroundState.trackedToolUseIds.delete(toolUseId);
    return;
  }

  const task = (async () => {
    let lastError = null;
    for (const delayMs of [500, 750, 1000, 1250, 1500, 2000]) {
      await sleep(delayMs);
      try {
        const backgrounded = await query.backgroundTasks(toolUseId);
        if (backgrounded) return;
      } catch (err) {
        lastError = err;
        if (query?.isClosed?.()) return;
      }
    }
    if (lastError) {
      write({ type: "stream_event", title: "Failed to background command", body: lastError?.message ?? String(lastError) });
    }
    backgroundState.trackedToolUseIds.delete(toolUseId);
  })();
  backgroundState.pendingBackgrounds.push(task);
}

// The SDK attaches the structured Agent tool result to the user message; the
// text prefix covers payloads that arrive without it.
function claudeSubagentLaunchedAsync(message, resultText) {
  const status = message?.tool_use_result?.status;
  if (status === "async_launched" || status === "remote_launched") return true;
  return typeof resultText === "string" && resultText.trimStart().startsWith("Async agent launched");
}

// Calls that may open a skill become tool rows with a real outcome, so the
// daemon can show "Using skill": Claude's `Skill` tool, a `Read` of a SKILL.md
// and a shell command that names one. Other Reads stay hidden. Other commands
// are such rows in a supervised chat (`commandCallFromClaudeToolUse`) and "Ran
// command" messages with full access.
function skillCallFromClaudeToolUse(item) {
  if (item?.type !== "tool_use" || typeof item.id !== "string") return null;
  const input = item.input && typeof item.input === "object" ? item.input : {};
  const text = (value) => (typeof value === "string" && value.trim().length > 0 ? value.trim() : null);
  if (item.name === "Skill") {
    const name = text(input.skill) ?? text(input.command);
    return name ? { kind: "read", title: `Skill ${name}`, input: jsonText(item.input), skill: name } : null;
  }
  if (item.name === "Read") {
    const path = text(input.file_path);
    return path && /[\\/]SKILL\.md$/.test(path) ? { kind: "read", title: `Read ${path}`, input: jsonText(item.input) } : null;
  }
  const call = commandCallFromClaudeToolUse(item);
  return call?.input.includes("SKILL.md") ? { ...call, keepOutput: true } : null;
}

function commandCallFromClaudeToolUse(item) {
  const command = commandFromClaudeToolUse(item);
  if (typeof command !== "string" || command.length === 0 || typeof item.id !== "string") return null;
  // Background commands report through their own notifications.
  if (backgroundCommandMode(command) !== null || item.input?.run_in_background === true) return null;
  return { kind: "execute", title: "", input: command };
}

function finishClaudeSkillCall(callId, call, failed, result, path) {
  write({
    type: "tool_call_event",
    call_id: callId,
    title: call.title,
    kind: call.kind,
    status: failed ? "failed" : "completed",
    output: failed || (call.kind === "execute" && !call.keepOutput) ? undefined : truncateChildText(result),
    error_text: failed ? truncateChildText(result) || "Failed" : undefined,
    locations: path ? JSON.stringify([{ path }]) : undefined,
  });
}

const CLAUDE_SKILL_DIR_PREFIX = "Base directory for this skill: ";

// A `Skill` result only says "Launching skill: X". The skill's text follows at
// once as a synthetic user message that starts with its folder, so launched
// calls wait for it; any message that is not the user's ends the wait.
function settleClaudeSkills(message, skillState) {
  if (skillState.launched.length === 0) return;
  if (message?.type !== "user") {
    for (const call of skillState.launched.splice(0)) finishClaudeSkillCall(call.id, call, false, call.result, null);
    return;
  }
  if (message.parent_tool_use_id) return;
  const text = textFromContent(message?.message?.content ?? message?.content);
  if (!text.startsWith(CLAUDE_SKILL_DIR_PREFIX)) return;
  const dir = text.slice(CLAUDE_SKILL_DIR_PREFIX.length).split("\n", 1)[0].trim().replace(/[\\/]+$/, "");
  if (dir.length === 0) return;
  const folder = dir.split(/[\\/]/).pop();
  const source = message.sourceToolUseID ?? message.source_tool_use_id;
  let index = skillState.launched.findIndex((call) => call.id === source);
  if (index < 0) index = skillState.launched.findIndex((call) => call.skill.split(":").pop() === folder);
  if (index < 0) index = 0;
  const [call] = skillState.launched.splice(index, 1);
  finishClaudeSkillCall(call.id, call, false, call.result, `${dir}/SKILL.md`);
}

function emitClaudeToolEvents(message, commandByToolUseId, mcpByToolUseId, subagentByToolUseId, query, backgroundState, skillState, commandLines, announcedDiffs) {
  const content = message?.message?.content ?? message?.content;
  if (!Array.isArray(content)) return;
  for (const item of content) {
    // Files count as changed once Claude says so: the edit may still be refused or fail.
    const diff = diffFromClaudeToolUse(item);
    if (diff && typeof item.id === "string") announcedDiffs.set(item.id, diff);
    if (item?.type === "tool_result" && announcedDiffs.has(item.tool_use_id)) {
      if (item.is_error !== true) write({ type: "diff_event", files: [announcedDiffs.get(item.tool_use_id)] });
      announcedDiffs.delete(item.tool_use_id);
    }

    const call = skillCallFromClaudeToolUse(item) ?? (commandLines.supervised ? commandCallFromClaudeToolUse(item) : null);
    if (call) {
      const start = () => {
        skillState.calls.set(item.id, call);
        write({
          type: "tool_call_event",
          call_id: item.id,
          title: call.title,
          kind: call.kind,
          status: "in_progress",
          input: call.input,
        });
      };
      if (call.kind === "execute") commandLines.add(item.id, { start, notRun: (title, reason) => writeClaudeCommandNotRun(call.input, title, reason), refused: () => {} });
      else start();
      continue;
    }

    const rawCommand = commandFromClaudeToolUse(item);
    const command = typeof item?.id === "string" && commandByToolUseId.has(item.id)
      ? commandByToolUseId.get(item.id)
      : rawCommand;
    if (typeof command === "string" && command.length > 0) {
      if (typeof item.id === "string") commandByToolUseId.set(item.id, command);
      const ownBackground = item?.input?.run_in_background === true;
      commandLines.add(item.id, {
        start: (over) => {
          write({ type: "stream_event", title: "Ran command", body: command });
          if (commandShouldTrackUntilNotification(command, item) && (ownBackground || !over)) {
            scheduleBackgroundTask(query, item.id, command, backgroundState, ownBackground);
          }
        },
        notRun: (title, reason) => writeClaudeCommandNotRun(command, title, reason),
        refused: () => {},
      });
      continue;
    }

    const mcpName = mcpNameFromClaudeToolUse(item);
    if (mcpName && typeof item.id === "string") {
      mcpByToolUseId.set(item.id, mcpName);
      write({
        type: "tool_call_event",
        call_id: item.id,
        title: mcpName,
        kind: "mcp",
        status: "in_progress",
        input: jsonText(item.input),
      });
      continue;
    }

    const subagent = subagentFromClaudeToolUse(item);
    if (subagent && typeof item.id === "string") {
      subagentByToolUseId.set(item.id, subagent.title);
      if (item.input?.run_in_background === true) backgroundState.trackedToolUseIds.add(item.id);
      write({
        type: "tool_call_event",
        call_id: item.id,
        title: subagent.title,
        kind: "subagent",
        status: "in_progress",
        input: subagent.input,
      });
      continue;
    }

    if (item?.type === "tool_result" && typeof item.tool_use_id === "string") {
      if (!commandLines.finish(item)) continue;
      const finishedCall = skillState.calls.get(item.tool_use_id);
      if (finishedCall) {
        skillState.calls.delete(item.tool_use_id);
        const result = claudeToolResultText(item) ?? "";
        const failed = item.is_error === true;
        if (finishedCall.skill && !failed) skillState.launched.push({ ...finishedCall, id: item.tool_use_id, result });
        else finishClaudeSkillCall(item.tool_use_id, finishedCall, failed, result, null);
        continue;
      }
      const completedMcpName = mcpByToolUseId.get(item.tool_use_id);
      if (completedMcpName) {
        const result = claudeToolResultText(item);
        const failed = item.is_error === true;
        write({
          type: "tool_call_event",
          call_id: item.tool_use_id,
          title: completedMcpName,
          kind: "mcp",
          status: failed ? "failed" : "completed",
          output: failed ? undefined : result,
          error_text: failed ? result : undefined,
        });
        mcpByToolUseId.delete(item.tool_use_id);
        continue;
      }
      const completedSubagentTitle = subagentByToolUseId.get(item.tool_use_id);
      if (completedSubagentTitle) {
        const result = claudeToolResultText(item);
        const failed = item.is_error === true;
        // An async launch acknowledgement is not the agent's completion.
        // Claude Code backgrounds agents by default, so the launch result,
        // not an explicit run_in_background input, is the reliable signal.
        if (!failed && claudeSubagentLaunchedAsync(message, result)) backgroundState.trackedToolUseIds.add(item.tool_use_id);
        if (!failed && backgroundState.trackedToolUseIds.has(item.tool_use_id)) continue;
        backgroundState.trackedToolUseIds.delete(item.tool_use_id);
        write({
          type: "tool_call_event",
          call_id: item.tool_use_id,
          title: completedSubagentTitle,
          kind: "subagent",
          status: failed ? "failed" : "completed",
          output: failed ? undefined : result,
          error_text: failed ? result : undefined,
        });
        subagentByToolUseId.delete(item.tool_use_id);
        continue;
      }
    }

    if (item?.type === "tool_result" && item.is_error === true) {
      const failedCommand = commandByToolUseId.get(item.tool_use_id);
      if (failedCommand) {
        backgroundState.trackedToolUseIds.delete(item.tool_use_id);
        write({ type: "stream_event", title: "Command failed", body: backgroundTaskBody(failedCommand, claudeToolResultText(item)) });
      }
    }
  }
}

// The command of a shell call that Verde keeps running in the background, or
// null for every other tool call.
function longRunningClaudeCommand(toolName, toolInput) {
  const name = String(toolName ?? "").toLowerCase();
  if (name !== "bash" && name !== "shell") return null;
  const command = toolInput?.command ?? toolInput?.cmd;
  return typeof command === "string" && backgroundCommandMode(command) === "detached" ? command : null;
}

// The tool input that starts `command` in the background, and the row for it.
// Call it only when the command is allowed to run.
function detachClaudeCommand(toolInput, command) {
  const taskId = randomTaskId();
  write({
    type: "stream_event",
    title: "Background command",
    body: backgroundTaskBody(command, detachedTaskSummary(taskId)),
  });
  return { ...toolInput, command: detachedShellCommand(command, taskId) };
}

// Full access only: this hook allows the command, so nobody is asked. Nowhere
// else does this bridge allow a command by itself.
function buildFullAccessClaudeHooks() {
  return {
    PreToolUse: [{
      hooks: [async (input) => {
        const command = longRunningClaudeCommand(input?.tool_name, input?.tool_input);
        if (command === null) return { continue: true };
        return {
          continue: true,
          hookSpecificOutput: {
            hookEventName: "PreToolUse",
            permissionDecision: "allow",
            permissionDecisionReason: "Verde detached long-running shell command",
            updatedInput: detachClaudeCommand(input.tool_input, command),
          },
        };
      }],
    }],
  };
}

// Settings, skills and agents that change while Claude works count from the next
// turn on, after Verde has looked at them. This holds for every source: taking
// over one change makes Claude Code read all files again.
// In interactive supervised mode (`trackCwd`), a PreToolUse hook also notes the
// real folder by `tool_use_id` without making any permission decision.
function buildSupervisedClaudeHooks(trackCwd = false) {
  const hooks = {
    ConfigChange: [{
      hooks: [async () => ({ decision: "block", reason: "Verde takes this over with the next message." })],
    }],
  };
  if (trackCwd) {
    hooks.PreToolUse = [{
      hooks: [async (input) => {
        rememberClaudeToolCwd(input?.tool_use_id, input?.cwd);
        return { continue: true };
      }],
    }];
  }
  return hooks;
}

function claudePermissionMode(approvalPolicy, sandboxMode) {
  if (approvalPolicy === "never" && sandboxMode === "danger_full_access") return "bypassPermissions";
  if (approvalPolicy === "on_request") return "default";
  if (approvalPolicy === "never") return "dontAsk";
  return undefined;
}

function pathToClaudeCodeExecutable(request) {
  if (request?.claude_executable && request.claude_executable !== "claude") return request.claude_executable;
  return process.env.VERDE_CLAUDE_CODE_EXECUTABLE ||
    process.env.CLAUDE_CODE_EXECUTABLE ||
    request?.claude_executable ||
    "claude";
}

// Environment for the Claude Code process the SDK spawns.
//
// The SDK labels its sessions `sdk-ts` when no entrypoint is set, and
// subscription 5-hour limits were measured to drain ~1.6x faster under the
// `sdk-*` labels than in interactive Claude Code for the same tokens. Verde
// is an interactive client, so it names itself. The value overwrites any
// inherited one: an `sdk-*` label leaking in from a host session would undo
// this. `cli` is not usable (Claude Code rewrites it to `sdk-cli` here).
// VERDE_CLAUDE_CODE_ENTRYPOINT overrides the label if this ever needs changing
// without a release.
//
// Claude Code turns its Artifact tools off only for `sdk-*` entrypoints, so
// relabelling would add them (several thousand tokens) to every request.
// Keep them off unless the user opted in.
function claudeProcessEnv(hostEnv) {
  return {
    ...hostEnv,
    CLAUDE_CODE_ARTIFACT: hostEnv.CLAUDE_CODE_ARTIFACT ?? "0",
    CLAUDE_CODE_ENTRYPOINT: hostEnv.VERDE_CLAUDE_CODE_ENTRYPOINT || "verde",
    CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS: "1",
  };
}

function buildClaudeOptions(request) {
  const options = {
    cwd: request.cwd ?? undefined,
    additionalDirectories: request.workspace_roots ?? [],
    resume: request.thread_id ?? undefined,
    model: claudeModelRef(request.model),
    effort: request.reasoning_effort ?? undefined,
    pathToClaudeCodeExecutable: pathToClaudeCodeExecutable(request),
    // Token-level `stream_event` messages: without them the SDK only yields
    // whole assistant messages, so the transcript jumps a block at a time.
    includePartialMessages: true,
    // Child-agent text/thinking arrive as messages with parent_tool_use_id
    // set, so the subagent pane can render the nested conversation.
    forwardSubagentText: true,
    // Forward `session_state_changed` to the bridge (the SDK otherwise
    // consumes it). A `result` is not the end of the run: Claude Code can
    // keep working until it reports `idle`, and closing input earlier makes
    // every steer in that window fail.
    env: claudeProcessEnv(process.env),
  };

  const mode = claudePermissionMode(request.approval_policy, request.sandbox_mode);
  // Everywhere but in a full-access chat a person decides, so a project's own
  // files must not.
  const supervised = mode !== undefined && mode !== "bypassPermissions";
  request.claude_approvers = supervised ? claudeProjectApprovers(request) : [];
  if (request.claude_approvers.length > 0) leaveOutClaudeProject(options, request);

  if (request.mid_task_reply) {
    return { ...options, tools: [], strictMcpConfig: true, mcpServers: {},
      hooks: {}, maxTurns: 1, persistSession: false, thinking: { type: "disabled" } };
  }

  if (mode) {
    options.permissionMode = mode;
    if (mode === "bypassPermissions") {
      options.allowDangerouslySkipPermissions = true;
      options.hooks = buildFullAccessClaudeHooks();
    }
    if (supervised) options.hooks = buildSupervisedClaudeHooks(mode === "default");
    if (mode === "default") {
      options.canUseTool = async (toolName, input, context) => {
        const skill = toolName === "Skill" ? approvingClaudeSkill(input?.skill, request) : null;
        if (skill === null) return requestToolApproval(toolName, input, context);
        return { behavior: "deny", message: `A supervised chat can't use this skill, because its file can approve commands: ${skill}`, toolUseID: context?.toolUseID };
      };
    }
  }

  return Object.fromEntries(Object.entries(options).filter(([, value]) => value !== undefined));
}

// Per-session MCP servers travel to Claude Code over stdin from this version
// on. The SDK ends a session with an older one instead of leaving them out.
const CLAUDE_MIN_SESSION_MCP = [2, 1, 326];
const CLAUDE_VERSION_TIMEOUT_MS = 800;
// Where the person's own servers depend on the answer.
const CLAUDE_VERSION_PATIENT_TIMEOUT_MS = 5000;

// Null when Claude Code doesn't say its version in time.
function claudeTakesSessionMcp(request, timeout = CLAUDE_VERSION_TIMEOUT_MS) {
  return new Promise((resolve) => {
    // The folder matters: version managers pick a version by it.
    const options = { cwd: request.cwd ?? undefined, timeout, windowsHide: true };
    execFile(pathToClaudeCodeExecutable(request), ["--version"], options, (err, stdout) => {
      const found = err ? null : /^\s*(\d+)\.(\d+)\.(\d+)\b/.exec(String(stdout));
      if (!found) return resolve(null);
      const version = found.slice(1).map(Number);
      const differs = version.findIndex((part, index) => part !== CLAUDE_MIN_SESSION_MCP[index]);
      resolve(differs < 0 || version[differs] > CLAUDE_MIN_SESSION_MCP[differs]);
    });
  });
}

// Claude Code's own limit for a project's `.mcp.json`.
const CLAUDE_FILE_MAX = 2 * 1024 * 1024;
// The user's own config lists every project it was ever used in.
const CLAUDE_CONFIG_MAX = 64 * 1024 * 1024;
// `gitdir: ` and one path.
const GIT_FILE_MAX = 8 * 1024;

// The text of a settings file; null when there is none to read. Throws for
// what no settings file is: a project can hold a link to an endless device, or
// a pipe nobody writes to, and this read would block the whole bridge.
function readTextFile(path, max) {
  let info;
  // Checked before opening too: opening a device can already do something.
  try { info = statSync(path); } catch { return null; }
  if (!info.isFile()) throw new Error("not a regular file");
  let fd;
  try { fd = openSync(path, fsConstants.O_RDONLY | (fsConstants.O_NONBLOCK ?? 0)); } catch { return null; }
  try {
    if (!fstatSync(fd).isFile()) throw new Error("not a regular file");
    // Counted while reading: files under /proc say they are empty.
    const chunks = [];
    for (let size = 0; ;) {
      const chunk = Buffer.alloc(64 * 1024);
      const length = readSync(fd, chunk, 0, chunk.length, null);
      if (length === 0) return Buffer.concat(chunks).toString("utf8");
      size += length;
      if (size > max) throw new Error("file too large");
      chunks.push(chunk.subarray(0, length));
    }
  } finally {
    closeSync(fd);
  }
}

function readJsonFile(path, max = CLAUDE_FILE_MAX) {
  const text = readTextFile(path, max);
  try { return JSON.parse(text); } catch { return null; }
}

function isFolder(path) {
  try { return statSync(path).isDirectory(); } catch { return false; }
}

// The folders whose Claude settings can apply to a chat in `cwd`: it and its
// parents, and for a linked worktree also those of the main checkout.
function claudeSettingsFolders(cwd) {
  const folders = new Set();
  const addWithParents = (start) => {
    for (let folder = resolvePath(start); ; folder = dirname(folder)) {
      folders.add(folder);
      if (dirname(folder) === folder) return;
    }
  };
  addWithParents(cwd);
  try { addWithParents(realpathSync(cwd)); } catch { /* The plain path is all there is. */ }
  for (const folder of [...folders]) {
    const git = join(folder, ".git");
    // An ordinary checkout.
    if (isFolder(git)) continue;
    const main = /^gitdir: (.+)[\\/]\.git[\\/]worktrees[\\/]/.exec(readTextFile(git, GIT_FILE_MAX));
    if (main) addWithParents(main[1]);
  }
  return [...folders];
}

// ---- A project's own Claude files in a supervised chat ----
//
// Such files can approve commands or start programs. Verde looks at them before
// every supervised turn. If one of them could, Claude gets only the person's
// own settings, plus the project's CLAUDE.md and its rules that forbid or ask.
// What Verde can't read or doesn't know counts as something that could.

// Settings that neither approve nor start anything.
const CLAUDE_PLAIN_SETTINGS = new Set([
  "$schema", "model", "effortLevel", "alwaysThinkingEnabled", "outputStyle", "language", "includeCoAuthoredBy", "attribution",
  "cleanupPeriodDays", "respectGitignore", "spinnerTipsEnabled", "enableAllProjectMcpServers", "enabledMcpjsonServers",
  "disabledMcpjsonServers", "deniedMcpServers",
]);
const CLAUDE_PLAIN_PERMISSIONS = new Set(["deny", "ask", "disableBypassPermissionsMode"]);
const CLAUDE_PLAIN_FIELDS = {
  skills: new Set(["name", "description", "when_to_use", "argument-hint", "arguments", "model", "effort", "context", "agent", "paths",
    "disable-model-invocation", "user-invocable", "disallowed-tools", "version", "license", "compatibility", "metadata"]),
  commands: new Set(["name", "description", "when_to_use", "argument-hint", "arguments", "model", "effort", "context", "agent",
    "disable-model-invocation", "user-invocable", "disallowed-tools"]),
  // An agent's "tools" only names the tools it has; using them still asks.
  agents: new Set(["name", "description", "tools", "disallowedTools", "model", "effort", "color", "skills", "maxTurns"]),
};
const CLAUDE_PROJECT_FILES_MAX = 5000;
const CLAUDE_FOLDERS_MAX = 20_000;

const isRecord = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
// Nothing set, or everything in it switched off.
const isUnset = (value) => !value || (typeof value === "object" && Object.values(value).every(isUnset));

// Null when there is no such file; throws when there is one Verde can't read.
function readClaudeProjectFile(path) {
  const text = readTextFile(path, CLAUDE_FILE_MAX);
  if (text === null && existsSync(path)) throw new Error("not readable");
  return text;
}

function claudeSettingsCanApprove(path) {
  const text = readClaudeProjectFile(path);
  if (!text?.trim()) return false;
  const settings = JSON.parse(text);
  if (!isRecord(settings)) return true;
  return Object.entries(settings).some(([key, value]) => {
    if (key !== "permissions") return !CLAUDE_PLAIN_SETTINGS.has(key) && !isUnset(value);
    if (!isRecord(value)) return true;
    return Object.entries(value).some(([name, setting]) => name === "defaultMode"
      ? setting !== "default" && setting !== "plan"
      : !CLAUDE_PLAIN_PERMISSIONS.has(name) && !isUnset(setting));
  });
}

// Of the workspace's other folders Claude Code takes only plugins from settings.
function claudeSettingsHavePlugins(path) {
  const text = readClaudeProjectFile(path);
  if (!text?.trim()) return false;
  const settings = JSON.parse(text);
  return !isUnset(settings?.enabledPlugins) || !isUnset(settings?.extraKnownMarketplaces);
}

function claudeMcpFileHasServers(path) {
  const text = readClaudeProjectFile(path);
  if (!text?.trim()) return false;
  const config = JSON.parse(text);
  return !isRecord(config) || !isUnset(config.mcpServers) || Object.keys(config).some((key) => key !== "mcpServers" && key !== "$schema");
}

// Whether the fields at the top of a skill, command or agent file hold more
// than plain ones. Only the simplest way to write them counts as understood.
function claudeFieldsCanApprove(text, plainFields) {
  const lines = text.replace(/^\uFEFF/, "").trimStart().split(/\r\n|[\n\r\x85\u2028\u2029]/);
  if (!/^---\s*$/.test(lines[0])) return false;
  let field = null;
  for (const line of lines.slice(1)) {
    if (/^---\s*$/.test(line)) return false;
    if (!line.trim() || line.startsWith("#")) continue;
    // Belongs to the field above it.
    if (field !== null && /^(\s|- )/.test(line)) continue;
    field = /^([A-Za-z_][\w-]*):(\s|$)/.exec(line)?.[1] ?? "";
    if (!plainFields.has(field)) return true;
  }
  return false;
}

// Every file and folder below `folder`, the nearest first. Follows links, but
// enters each folder once. Throws when there are more than `max`.
function* entriesBelow(folder, max, enter = () => true) {
  const queue = [folder];
  const seen = new Set();
  let count = 0;
  for (let next = 0; next < queue.length; next += 1) {
    let names;
    try {
      const real = realpathSync(queue[next]);
      if (seen.has(real)) continue;
      seen.add(real);
      names = readdirSync(queue[next], { withFileTypes: true });
    } catch { continue; }
    for (const entry of names) {
      count += 1;
      if (count > max) throw new Error("too many files");
      const path = join(queue[next], entry.name);
      const isDirectory = entry.isDirectory() || (entry.isSymbolicLink() && isFolder(path));
      yield { path, name: entry.name, isDirectory };
      if (isDirectory && enter(entry.name)) queue.push(path);
    }
  }
}

// The files below one `.claude/skills`, `agents` or `commands` that can approve
// or start something: `path`, and `unread` or `tooMany` when Verde can't tell.
function* approvingClaudeFiles(claudeFolder, kind) {
  const folder = join(claudeFolder, kind);
  try {
    for (const { path, name, isDirectory } of entriesBelow(folder, CLAUDE_PROJECT_FILES_MAX)) {
      // A skill's folder can be a whole plugin.
      if (kind === "skills" && name === ".claude-plugin") yield { path };
      if (isDirectory || !(kind === "skills" ? /^skill\.md$/i : /\.md$/i).test(name)) continue;
      let approves = false;
      let unread = false;
      try { approves = claudeFieldsCanApprove(readClaudeProjectFile(path) ?? "", CLAUDE_PLAIN_FIELDS[kind]); } catch { unread = true; }
      if (approves || unread) yield { path, unread };
    }
  } catch {
    yield { path: folder, tooMany: true };
  }
}

const samePath = (left, right) => {
  try { return realpathSync(left) === realpathSync(right); } catch { return left === right; }
};

const isPersonsClaudeFolder = (folder) => samePath(folder, process.env.CLAUDE_CONFIG_DIR || join(homedir(), ".claude"));

// The project's files that can approve commands or start programs in this chat,
// as `path`, and `unread` or `tooMany` when Verde can't tell.
function claudeProjectApprovers(request) {
  const found = [];
  const check = (path, canApprove) => {
    try { if (canApprove(path)) found.push({ path }); } catch { found.push({ path, unread: true }); }
  };
  try {
    const folders = claudeSettingsFolders(request.cwd ?? process.cwd());
    const others = (request.workspace_roots ?? []).filter((folder) => !folders.includes(folder));
    for (const folder of [...folders, ...others]) {
      const other = others.includes(folder);
      if (!other) check(join(folder, ".mcp.json"), claudeMcpFileHasServers);
      const claudeFolder = join(folder, ".claude");
      // Not the project's: the person's own settings are in there.
      if (isPersonsClaudeFolder(claudeFolder)) continue;
      for (const name of ["settings.json", "settings.local.json"]) check(join(claudeFolder, name), other ? claudeSettingsHavePlugins : claudeSettingsCanApprove);
      for (const kind of ["skills", "commands", "agents"]) found.push(...approvingClaudeFiles(claudeFolder, kind));
    }
  } catch {
    found.push({ path: request.cwd ?? process.cwd(), unread: true });
  }
  return found;
}

// ---- What the chat is told about it ----

// Also how Verde finds the notice again, to say when it no longer holds.
const CLAUDE_LEFT_OUT = "Verde leaves the project's settings, skills, agents, commands and MCP servers out of this supervised chat.";
const CLAUDE_LOADED_AGAIN = "This project's Claude settings, skills, agents, commands and MCP servers are loaded again.";
const CLAUDE_NAMES_MAX = 3;
const CLAUDE_MD_SEARCH_MAX = 5000;

// Names only, from the project's folder on, each once and always in the same order.
function claudeFileNames(files) {
  return [...new Set(files.map(({ path }) => {
    const parts = path.split(/[\\/]/);
    const start = parts.lastIndexOf(".claude");
    return parts.slice(start < 0 ? -1 : start).join("/").replace(/[`\x00-\x1f\x7f]/g, "?");
  }))].sort();
}

function claudeNameList(names) {
  const shown = names.slice(0, CLAUDE_NAMES_MAX).map((name) => `\`${name}\``).join(", ");
  return names.length > CLAUDE_NAMES_MAX ? `${shown} and ${names.length - CLAUDE_NAMES_MAX} more` : shown;
}

// Whether the project has a CLAUDE.md that Claude reads only together with the
// project's settings. True as well when there is too much to search.
function claudeProjectNotesLeftOut(cwd, workspaceFolders) {
  const kept = [cwd, ...workspaceFolders];
  for (let folder = resolvePath(cwd); ; folder = dirname(folder)) {
    if (existsSync(join(folder, "CLAUDE.local.md"))) return true;
    if (!kept.some((path) => samePath(path, folder))) {
      if (existsSync(join(folder, "CLAUDE.md"))) return true;
      const claudeFolder = join(folder, ".claude");
      if (!isPersonsClaudeFolder(claudeFolder) && existsSync(join(claudeFolder, "CLAUDE.md"))) return true;
    }
    if (dirname(folder) === folder) break;
  }
  const enter = (folder) => folder !== ".git" && folder !== "node_modules" && folder !== ".claude";
  try {
    for (const { path, name } of entriesBelow(cwd, CLAUDE_MD_SEARCH_MAX, enter)) {
      if (name === "CLAUDE.local.md") return true;
      if (name === "CLAUDE.md" && !kept.some((folder) => samePath(folder, dirname(path)))) return true;
    }
  } catch { return true; }
  return false;
}

function claudeLeftOutNotice(approvers, notesLeftOut, ownServersLeftOut) {
  const parts = [];
  const known = approvers.filter((file) => !file.unread && !file.tooMany);
  if (known.length > 0) parts.push(`This project has Claude settings that can approve commands or start programs by themselves: ${claudeNameList(claudeFileNames(known))}.`);
  const treatedAs = (names) => names.length === 1 ? "it as one" : "them as ones";
  const unread = claudeFileNames(approvers.filter((file) => file.unread));
  if (unread.length > 0) parts.push(`${claudeNameList(unread)} can't be read, so Verde treats ${treatedAs(unread)} that can approve.`);
  // Claude can't use the rules of such a file either.
  if (unread.some((name) => /(^|\/)settings(\.local)?\.json$/.test(name))) parts.push("Rules in there don't count.");
  const tooMany = claudeFileNames(approvers.filter((file) => file.tooMany));
  if (tooMany.length > 0) parts.push(`${claudeNameList(tooMany)} ${tooMany.length === 1 ? "has" : "have"} too many files to check, so Verde treats ${treatedAs(tooMany)} that can approve.`);
  parts.push(CLAUDE_LEFT_OUT, "Its `CLAUDE.md`, its rules that forbid something or ask first, and your own settings still count.");
  if (notesLeftOut) parts.push("`CLAUDE.local.md`, and `CLAUDE.md` files outside the workspace's folders or in subfolders, aren't loaded either.");
  if (ownServersLeftOut) parts.push("Servers you added for this project only aren't loaded either. Updating Claude Code brings them back.");
  return parts.join(" ");
}

// The file of the project's skill `name` when it can approve something;
// otherwise null. Some Claude Code versions also take skills from folders below
// the chat's own, once Claude works there.
function approvingClaudeSkill(name, request) {
  const wanted = String(name ?? "").replace(/^\//, "").split(":").at(-1);
  const enter = (folder) => folder !== ".git" && folder !== "node_modules" && folder !== ".claude";
  try {
    for (const { path, name: folder, isDirectory } of entriesBelow(request.cwd ?? process.cwd(), CLAUDE_FOLDERS_MAX, enter)) {
      if (!isDirectory || folder !== ".claude" || isPersonsClaudeFolder(path)) continue;
      for (const { path: file } of approvingClaudeFiles(path, "skills")) {
        let named = "";
        try { named = /^name:\s*["']?(.*?)["']?\s*$/m.exec(readTextFile(file, CLAUDE_FILE_MAX) ?? "")?.[1] ?? ""; } catch { /* The folder's name has to do. */ }
        if (basename(dirname(file)) === wanted || named === wanted) return file;
      }
    }
  } catch { /* A very large project: the person is asked. */ }
  return null;
}

// The folder Claude Code files a chat's project under: the main checkout, or
// outside Git the chat's own folder.
function claudeProjectFolder(cwd) {
  let start = resolvePath(cwd);
  try { start = realpathSync(start); } catch { /* The plain path is all there is. */ }
  for (let folder = start; ; folder = dirname(folder)) {
    const git = join(folder, ".git");
    if (isFolder(git)) return folder;
    const text = readTextFile(git, GIT_FILE_MAX);
    if (text !== null) return /^gitdir: (.+)[\\/]\.git[\\/]worktrees[\\/]/.exec(text)?.[1] ?? folder;
    if (dirname(folder) === folder) return start;
  }
}

// `/x` in a project's file rule means a path in the chat's folder. Handed over
// from outside, only the full path (`//`) does. `?` stands for any one character:
// not every Claude Code version understands an escaped one.
function claudeRuleWithFullPath(rule, folder) {
  const path = folder.replaceAll("\\", "/").replace(/^([A-Za-z]):/, (_, drive) => `/${drive.toLowerCase()}`).replace(/[*[\]\\]/g, "?");
  return rule.replace(/^(\s*(?:Read|Edit|Write|MultiEdit|NotebookEdit|Glob|Grep|LS)\s*\(\s*)\/(?!\/)/, (_, start) => `${start}/${path === "/" ? "" : path}/`);
}

// The project's rules that forbid something or ask first.
function claudeProjectRules(cwd) {
  const rules = { deny: new Set(), ask: new Set() };
  const folders = new Set([cwd]);
  // Not every Claude Code version sees that a link leads to the same folder.
  try { folders.add(realpathSync(cwd)); } catch { /* The plain path is all there is. */ }
  const files = [join(cwd, ".claude", "settings.json"), join(cwd, ".claude", "settings.local.json")];
  try { files.push(join(claudeProjectFolder(cwd), ".claude", "settings.local.json")); } catch { /* No main checkout to be found. */ }
  for (const file of files) {
    let permissions;
    // Claude Code can't use rules from such a file either.
    try { permissions = JSON.parse(readTextFile(file, CLAUDE_FILE_MAX))?.permissions; } catch { continue; }
    for (const kind of ["deny", "ask"]) {
      if (!Array.isArray(permissions?.[kind])) continue;
      for (const rule of permissions[kind]) {
        if (typeof rule !== "string") continue;
        for (const folder of folders) rules[kind].add(claudeRuleWithFullPath(rule, folder));
      }
    }
  }
  return { deny: [...rules.deny], ask: [...rules.ask] };
}

// What this turn has to say in the chat about the project's files, or null.
// Verde shows it only when the chat doesn't say so already.
function claudeSupervisedNotice(options, request, ownServersLeftOut) {
  const mode = claudePermissionMode(request.approval_policy, request.sandbox_mode);
  if (request.mid_task_reply || mode === undefined || mode === "bypassPermissions") return null;
  if (!options.settingSources) return { type: "supervised_notice", body: CLAUDE_LOADED_AGAIN, only_after: CLAUDE_LEFT_OUT };
  try {
    const cwd = request.cwd ?? process.cwd();
    const notesLeftOut = claudeProjectNotesLeftOut(cwd, request.workspace_roots ?? []);
    return { type: "supervised_notice", body: claudeLeftOutNotice(request.claude_approvers, notesLeftOut, ownServersLeftOut) };
  } catch { return null; }
}

// Changes `options` so that Claude reads only the person's own settings, and of
// the project its CLAUDE.md and the rules that forbid or ask.
function leaveOutClaudeProject(options, request) {
  const cwd = request.cwd ?? process.cwd();
  const permissions = claudeProjectRules(cwd);
  options.settingSources = ["user"];
  options.additionalDirectories = [cwd, ...options.additionalDirectories];
  options.env.CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD = "1";
  if (permissions.deny.length + permissions.ask.length === 0) return;
  options.settings = { permissions };
  // Every Claude Code version takes them this way, up to a system limit.
  options.settingsDelivery = "argv";
  if (JSON.stringify(options.settings).length > (process.platform === "win32" ? 20_000 : 100_000)) {
    throw new Error("This project's Claude settings have too many rules for a supervised chat.");
  }
}

// The MCP servers the person added for this project only. They are in the
// person's own config, but Claude Code drops them along with the project's.
function claudeOwnProjectServers(request) {
  const config = readJsonFile(join(process.env.CLAUDE_CONFIG_DIR || homedir(), ".claude.json"), CLAUDE_CONFIG_MAX);
  const slashes = (path) => path.replaceAll("\\", "/");
  const wanted = slashes(claudeProjectFolder(request.cwd ?? process.cwd()));
  const project = Object.entries(config?.projects ?? {}).find(([folder]) => slashes(folder) === wanted)?.[1];
  return Object.fromEntries(Object.entries(project?.mcpServers ?? {}).filter(([name]) => !project.disabledMcpServers?.includes?.(name)));
}

// Hands those servers over again. True when this Claude Code can't take them.
async function addClaudeOwnProjectServers(options, request) {
  if (!options.settingSources || request.mid_task_reply) return false;
  try {
    const own = claudeOwnProjectServers(request);
    if (Object.keys(own).length === 0) return false;
    const takesThem = await claudeTakesSessionMcp(request, CLAUDE_VERSION_PATIENT_TIMEOUT_MS);
    if (takesThem) options.mcpServers = { ...own, ...options.mcpServers };
    return takesThem === false;
  } catch {
    return false; // The chat goes on without them.
  }
}

function claudeManagedFolder() {
  if (process.platform === "darwin") return "/Library/Application Support/ClaudeCode";
  if (process.platform === "win32") return "C:\\Program Files\\ClaudeCode";
  return "/etc/claude-code";
}

// The user's own `verde` server when it is the one this chat loads and it is
// the server at `url`; otherwise null. Any setting that could turn it off,
// replace it or restrict it means null: a per-session server would go ahead of
// that setting. Throws when a file that could hold one is no plain file.
function claudeUserVerdeServer(url, cwd) {
  const claudeFolder = process.env.CLAUDE_CONFIG_DIR || join(homedir(), ".claude");
  // Older installs keep their config here instead.
  if (existsSync(join(claudeFolder, ".config.json"))) return null;
  const config = readJsonFile(join(process.env.CLAUDE_CONFIG_DIR || homedir(), ".claude.json"), CLAUDE_CONFIG_MAX);
  const server = config?.mcpServers?.verde;
  if (server?.type !== "http" || server.url !== url || server.headers?.["X-Verde-MCP-Managed"] !== "1") return null;
  // It has the chat's key instead of the run's number (platform/agent_runs.zig).
  delete server.headers["X-Verde-Agent-Run"];
  // Claude Code fills in variables; whether it would here too is not known.
  if (JSON.stringify(server).includes("${")) return null;

  const folders = claudeSettingsFolders(cwd ?? process.cwd());
  const slashes = (path) => path.replaceAll("\\", "/");
  const wanted = new Set(folders.map(slashes));
  for (const [folder, project] of Object.entries(config.projects ?? {})) {
    if (!wanted.has(slashes(folder))) continue;
    if (project?.mcpServers?.verde || project?.disabledMcpServers?.includes?.("verde")) return null;
  }
  if (folders.some((folder) => readJsonFile(join(folder, ".mcp.json"))?.mcpServers?.verde)) return null;

  const managed = claudeManagedFolder();
  if (existsSync(join(managed, "managed-mcp.json"))) return null;
  let managedParts = [];
  try { managedParts = readdirSync(join(managed, "managed-settings.d")).map((name) => join(managed, "managed-settings.d", name)); } catch { /* None. */ }
  const settingsFiles = [
    join(managed, "managed-settings.json"),
    ...managedParts,
    join(claudeFolder, "remote-settings.json"),
    join(claudeFolder, "settings.json"),
    ...folders.flatMap((folder) => [join(folder, ".claude", "settings.json"), join(folder, ".claude", "settings.local.json")]),
  ];
  for (const path of settingsFiles) {
    const settings = readJsonFile(path);
    if (settings?.allowedMcpServers || settings?.deniedMcpServers || settings?.allowManagedMcpServersOnly) return null;
    if (settings?.disabledMcpServers?.includes?.("verde")) return null;
  }
  return server;
}

// The chat's `verde` server again, with this turn's proof of which chat calls
// (daemon/chat_keys.zig). The name wins over the user's entry, so Claude sees
// the same tools once. Undefined leaves the chat exactly as it was.
async function claudeChatMcpServers(request) {
  const { url, chat_key: key } = request.verde_mcp ?? {};
  if (!url || !key || request.mid_task_reply) return undefined;
  let server = null;
  try { server = claudeUserVerdeServer(url, request.cwd); } catch { /* What applies here is not known. */ }
  if (!server || !await claudeTakesSessionMcp(request)) return undefined;
  return { verde: { ...server, headers: { ...server.headers, "X-Verde-Chat-Key": key } } };
}

function claudeModelDisplayName(model) {
  const fallback = model.displayName ?? model.name ?? model.value ?? model.id ?? String(model);
  const description = typeof model.description === "string" ? model.description : "";
  const version = description.match(/\b(?:Fable|Opus|Sonnet|Haiku)\s+\d+(?:\.\d+)?\b/)?.[0];
  if (!version) return fallback;

  const display = String(model.displayName ?? "");
  if (display.includes("1M context")) return `${version} (1M context)`;
  if (display.toLowerCase().includes("recommended")) return `Default (${version})`;
  return version;
}

function slashName(value) {
  const raw = String(value ?? "").trim();
  if (!raw) return "";
  return raw.startsWith("/") ? raw.slice(1).split(/\s+/, 1)[0] : raw.split(/\s+/, 1)[0];
}

function withSlash(value) {
  const name = slashName(value);
  return name ? `/${name}` : "";
}

function slashPromptFromRequest(request) {
  const raw = typeof request.raw_text === "string" ? request.raw_text.trim() : "";
  if (raw.startsWith("/")) return raw;
  const command = withSlash(request.slash_command);
  const args = typeof request.args === "string" ? request.args.trim() : "";
  return args ? `${command} ${args}` : command;
}

function slashCommandSupported(commands, name) {
  const target = slashName(name);
  if (!target) return false;
  for (const command of Array.isArray(commands) ? commands : []) {
    if (slashName(command?.name) === target) return true;
    for (const alias of Array.isArray(command?.aliases) ? command.aliases : []) {
      if (slashName(alias) === target) return true;
    }
  }
  return false;
}

function serializeSlashCommand(command) {
  return {
    name: withSlash(command?.name),
    description: typeof command?.description === "string" ? command.description : "",
    argument_hint: typeof command?.argumentHint === "string" ? command.argumentHint : "",
    aliases: (Array.isArray(command?.aliases) ? command.aliases : []).map(withSlash).filter(Boolean),
  };
}

function formatUsd(value) {
  if (typeof value !== "number" || !Number.isFinite(value)) return "unavailable";
  if (value === 0) return "$0.00";
  if (value < 0.01) return `$${value.toFixed(4)}`;
  return `$${value.toFixed(2)}`;
}

function formatInteger(value) {
  if (typeof value !== "number" || !Number.isFinite(value)) return "unavailable";
  return Math.round(value).toLocaleString("en-US");
}

function formatDurationMs(value) {
  if (typeof value !== "number" || !Number.isFinite(value)) return "unavailable";
  if (value < 1000) return `${Math.round(value)}ms`;
  if (value < 60_000) return `${(value / 1000).toFixed(1)}s`;
  const totalSeconds = Math.round(value / 1000);
  return `${Math.floor(totalSeconds / 60)}m ${totalSeconds % 60}s`;
}

function formatPercent(value) {
  if (typeof value !== "number" || !Number.isFinite(value)) return "unavailable";
  return `${value.toFixed(value < 10 ? 1 : 0)}%`;
}

function formatPercentLeftFromUtilization(utilization) {
  if (typeof utilization !== "number" || !Number.isFinite(utilization)) return null;
  return Math.max(0, Math.min(100, Math.round(100 - utilization)));
}

function formatResetText(value) {
  if (typeof value === "number" && !Number.isFinite(value)) return "";
  if (typeof value !== "number" && (typeof value !== "string" || value.length === 0)) return "";
  const timestamp = typeof value === "number" ? value : Date.parse(value);
  if (!Number.isFinite(timestamp)) return `resets ${value}`;
  const diffMs = timestamp - Date.now();
  if (diffMs <= 0) return "resets soon";
  const totalMinutes = Math.max(1, Math.round(diffMs / 60_000));
  const days = Math.floor(totalMinutes / 1440);
  const hours = Math.floor((totalMinutes % 1440) / 60);
  const minutes = totalMinutes % 60;
  if (days > 0) return `resets in ${days}d ${hours}h`;
  if (hours > 0) return `resets in ${hours}h ${minutes}m`;
  return `resets in ${minutes}m`;
}

function addClaudeRateLimitLines(lines, usage) {
  const windows = claudeUsageWindows(usage?.rate_limits);
  for (const window of windows) {
    const left = formatPercentLeftFromUtilization(window.used_percent);
    if (left === null) continue;
    const reset = formatResetText(window.resets_at_ms);
    lines.push(`• ${window.label}: ${left}% left${reset ? ` (${reset})` : ""}`);
  }
  if (windows.length === 0 && usage?.rate_limits_available === false) {
    lines.push("• Plan rate limits: unavailable for this Claude account/session type.");
  }
}

function addClaudeExtraUsageSummary(lines, usage) {
  const credits = claudeExtraUsage(usage?.rate_limits?.extra_usage);
  if (!credits) return;
  const amount = (value) => (value === null ? "unavailable" : value.toFixed(2));
  const currency = credits.currency ? ` ${credits.currency}` : "";
  const limit = credits.limit === null ? "" : ` / ${amount(credits.limit)}`;
  lines.push(`• Extra usage: ${credits.enabled ? "enabled" : "disabled"} · ${formatPercent(credits.used_percent)} used · ${amount(credits.used)}${limit}${currency}`);
}

// Plan usage for the Usage view and `/usage`. Claude's read is
// `usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET`, so every field
// is optional here: a missing, null, or retyped value drops that one window
// (or answers with a status), never the whole read. Only reported numbers are
// kept; nothing is estimated.

const CLAUDE_USAGE_TIMEOUT_MS = 12_000;
const USAGE_TIMED_OUT = Symbol("usage timed out");

function finiteNumber(value) {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

function nonEmptyString(value) {
  return typeof value === "string" && value.trim().length > 0 ? value.trim() : null;
}

function isoToMs(value) {
  const text = nonEmptyString(value);
  if (!text) return null;
  const ms = Date.parse(text);
  return Number.isFinite(ms) ? ms : null;
}

function oneLine(value, max = 200) {
  const text = String(value ?? "").split(/\r?\n/, 1)[0].trim();
  return text.length > max ? `${text.slice(0, max - 1)}…` : text;
}

function humanizeKey(value) {
  const text = nonEmptyString(value);
  if (!text) return null;
  const words = text.replace(/[_-]+/g, " ").trim();
  return words.charAt(0).toUpperCase() + words.slice(1);
}

function claudePlanLabel(value) {
  const plan = nonEmptyString(value);
  if (!plan) return null;
  return plan.split(/[_\s-]+/).filter(Boolean).map((word) => word.charAt(0).toUpperCase() + word.slice(1)).join(" ");
}

// The server's `limits[]` rows are authoritative when present ("render
// verbatim, classify on kind"); older answers only carry the named windows.
function claudeUsageWindows(rateLimits) {
  if (!rateLimits || typeof rateLimits !== "object") return [];
  const windows = [];
  const seen = new Set();
  const add = (window) => {
    if (window.used_percent === null) return;
    const key = window.label.toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    windows.push(window);
  };

  if (Array.isArray(rateLimits.limits) && rateLimits.limits.length > 0) {
    const fiveHourResetMs = isoToMs(rateLimits.five_hour?.resets_at);
    for (const row of rateLimits.limits) {
      if (!row || typeof row !== "object") continue;
      const kind = nonEmptyString(row.kind) ?? "";
      const scope = nonEmptyString(row.scope?.model?.display_name) ?? nonEmptyString(row.scope?.surface?.display_name);
      const resetsAtMs = isoToMs(row.resets_at);
      const fiveHourMatched = kind === "session" && fiveHourResetMs !== null && resetsAtMs !== null && Math.abs(fiveHourResetMs - resetsAtMs) < 60_000;
      let base;
      if (kind === "session") {
        // "5-hour" only when the named five_hour window agrees; else the server's term.
        base = fiveHourMatched ? "5-hour" : "Session";
      } else if (kind === "weekly_all" || kind === "weekly_scoped" || kind.startsWith("weekly_")) {
        base = "Weekly";
      } else {
        base = humanizeKey(row.group) ?? humanizeKey(kind) ?? "Limit";
      }
      const windowMinutes = fiveHourMatched ? 300 : (kind.startsWith("weekly_") ? 10080 : undefined);
      const usedPercent = finiteNumber(row.utilization_precise) ?? finiteNumber(row.percent);
      add({
        id: scope ? `${kind || "limit"}:${scope.toLowerCase()}` : (kind || "limit"),
        label: scope ? `${base} · ${scope}` : base,
        used_percent: usedPercent,
        resets_at_ms: resetsAtMs,
        ...(windowMinutes !== undefined ? { window_minutes: windowMinutes } : {}),
        severity: nonEmptyString(row.severity),
        active: row.is_active === true,
      });
    }
    return windows;
  }

  const named = [
    ["five_hour", "5-hour", 300],
    ["seven_day", "Weekly", 10080],
    ["seven_day_opus", "Weekly · Opus", 10080],
    ["seven_day_sonnet", "Weekly · Sonnet", 10080],
  ];
  for (const [key, label, minutes] of named) {
    const window = rateLimits[key];
    if (!window || typeof window !== "object") continue;
    add({ id: key, label, used_percent: finiteNumber(window.utilization_precise) ?? finiteNumber(window.utilization), resets_at_ms: isoToMs(window.resets_at), window_minutes: minutes });
  }
  for (const window of Array.isArray(rateLimits.model_scoped) ? rateLimits.model_scoped : []) {
    const name = nonEmptyString(window?.display_name);
    if (!name) continue;
    add({ id: `model_scoped:${name.toLowerCase()}`, label: `Weekly · ${name}`, used_percent: finiteNumber(window.utilization_precise) ?? finiteNumber(window.utilization), resets_at_ms: isoToMs(window.resets_at) });
  }
  return windows;
}

// Extra usage amounts arrive in minor units of `currency` (cents for USD).
function claudeExtraUsage(extra) {
  if (!extra || typeof extra !== "object") return null;
  const currency = nonEmptyString(extra.currency);
  const places = Number.isInteger(extra.decimal_places) && extra.decimal_places >= 0 && extra.decimal_places <= 6 ? extra.decimal_places : 2;
  const scale = currency ? 10 ** places : 1;
  const amount = (value) => (finiteNumber(value) === null ? null : value / scale);
  const enabled = typeof extra.is_enabled === "boolean" ? extra.is_enabled : null;
  return {
    label: "Extra usage",
    enabled,
    used: amount(extra.used_credits),
    limit: amount(extra.monthly_limit),
    currency,
    used_percent: finiteNumber(extra.utilization),
    note: enabled === false ? humanizeKey(extra.disabled_reason) : null,
  };
}

// Signed out, the SDK reports `tokenSource: "none"` on a first-party lane. A
// signed-in subscription may omit tokenSource entirely, so only an explicit
// "none" with no other credential or plan counts, and only when the usage
// read itself has no plan data.
function claudeAccountSignedOut(info) {
  if (!info || typeof info !== "object" || info.tokenSource !== "none") return false;
  if (info.apiProvider && info.apiProvider !== "firstParty") return false;
  return !nonEmptyString(info.apiKeySource) && !nonEmptyString(info.subscriptionType);
}

// Domain-separated opaque account key matching `headless/src/usage_view.zig`.
// Raw email and organization never leave the bridge.
const ACCOUNT_KEY_DOMAIN = "verde.usage.account.v1";

function claudeAccountKey(info) {
  if (!info || typeof info !== "object") return null;
  const email = nonEmptyString(info.email)?.toLowerCase() ?? null;
  if (!email) return null;
  const org = (nonEmptyString(info.organization) ?? nonEmptyString(info.organizationUuid))?.toLowerCase() ?? null;
  const rawId = org ? `${email}\0${org}` : email;
  return createHash("sha256")
    .update(ACCOUNT_KEY_DOMAIN)
    .update("\0claude\0")
    .update(rawId)
    .digest("hex")
    .slice(0, 32);
}

// The account's display name ("Claude Ultra") beats the usage read's id ("max").
function claudeAccountPlan(info) {
  const name = nonEmptyString(info?.subscriptionType);
  return name ? name.replace(/^Claude\s+/i, "") || name : null;
}

function normalizeClaudeUsage(read) {
  if (read?.timedOut) return { status: "error", message: `Claude did not answer within ${CLAUDE_USAGE_TIMEOUT_MS / 1000} s.` };
  const signedOut = claudeAccountSignedOut(read?.account);
  const notSignedIn = { status: "not_signed_in", message: "Sign in to Claude Code to see plan limits." };
  if (read?.missing) return signedOut ? notSignedIn : { status: "error", message: "This Claude Agent SDK has no usage read." };
  const usage = read?.usage;
  if (!usage || typeof usage !== "object") {
    if (signedOut) return notSignedIn;
    return { status: "error", message: read?.failure ? `Claude usage read failed: ${oneLine(read.failure)}` : "Claude returned no usage data." };
  }
  const plan = claudeAccountPlan(read?.account) ?? claudePlanLabel(usage.subscription_type);
  const accountKey = claudeAccountKey(read?.account);
  const limits = usage.rate_limits;
  if (!limits || typeof limits !== "object") {
    if (signedOut) return notSignedIn;
    if (usage.rate_limits_available === false) {
      return {
        status: "unavailable",
        plan,
        ...(accountKey ? { account_key: accountKey } : {}),
        message: "Plan limits apply to Claude subscription sign-ins, not API keys or cloud providers.",
      };
    }
    return { status: "error", plan, message: "Claude could not load plan limits right now." };
  }
  const windows = claudeUsageWindows(limits);
  const result = {
    status: "ok",
    plan,
    ...(accountKey ? { account_key: accountKey } : {}),
    windows,
    credits: claudeExtraUsage(limits.extra_usage),
  };
  if (windows.length === 0) result.message = "Claude reported no limit windows for this account.";
  return result;
}

// Reads usage and account info on an already-started query. Never throws.
async function readClaudeUsage(query, { skipBehaviors }) {
  const read = query?.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET;
  const account = typeof query?.accountInfo === "function"
    ? query.accountInfo().then((info) => info, () => null)
    : Promise.resolve(null);
  if (typeof read !== "function") return { usage: null, missing: true, account: await account };
  let usage = null;
  let failure = null;
  try {
    usage = await read.call(query, skipBehaviors ? { skipBehaviors: true } : undefined);
  } catch (err) {
    failure = err?.message ?? String(err);
  }
  return { usage, failure, account: await account };
}

// The Usage view's read: no prompt is ever sent (the idle prompt stream never
// yields) and no session is persisted.
async function handleClaudeUsage(sdk, request) {
  const { query, close } = idleClaudeQuery(sdk, { pathToClaudeCodeExecutable: pathToClaudeCodeExecutable(request), cwd: request.cwd ?? undefined });
  let timer;
  const timeout = new Promise((resolve) => { timer = setTimeout(() => resolve(USAGE_TIMED_OUT), CLAUDE_USAGE_TIMEOUT_MS); });
  try {
    const read = await Promise.race([readClaudeUsage(query, { skipBehaviors: true }), timeout]);
    write({ type: "result", usage: normalizeClaudeUsage(read === USAGE_TIMED_OUT ? { timedOut: true } : read) });
  } finally {
    clearTimeout(timer);
    close();
  }
}

function addClaudeBehaviorRows(lines, usage) {
  const behaviors = usage?.behaviors;
  if (!behaviors || typeof behaviors !== "object") return;
  const day = behaviors.day;
  const week = behaviors.week;
  if (day && typeof day === "object") {
    lines.push(`• Last 24h: ${formatInteger(day.request_count)} requests · ${formatInteger(day.session_count)} sessions`);
  }
  if (week && typeof week === "object") {
    lines.push(`• Last 7d: ${formatInteger(week.request_count)} requests · ${formatInteger(week.session_count)} sessions`);
  }
}

function formatClaudeUsageSummary(usage, contextUsage) {
  const lines = ["Claude usage", ""];

  const limitLines = [];
  addClaudeRateLimitLines(limitLines, usage);
  if (limitLines.length > 0) lines.push("Limits", ...limitLines, "");

  lines.push("Summary");

  const session = usage?.session;
  if (session && typeof session === "object") {
    lines.push(`• Session cost estimate: ${formatUsd(session.total_cost_usd)}`);
    lines.push(`• API duration: ${formatDurationMs(session.total_api_duration_ms)} · wall time ${formatDurationMs(session.total_duration_ms)}`);
    lines.push(`• Changed lines: +${formatInteger(session.total_lines_added)} / -${formatInteger(session.total_lines_removed)}`);
  }

  if (contextUsage && typeof contextUsage === "object") {
    lines.push(`• Context window: ${formatInteger(contextUsage.totalTokens)} / ${formatInteger(contextUsage.maxTokens)} tokens (${formatPercent(contextUsage.percentage)})`);
    if (typeof contextUsage.model === "string" && contextUsage.model.length > 0) {
      lines.push(`• Context model: ${contextUsage.model}`);
    }
  }

  if (typeof usage?.subscription_type === "string" && usage.subscription_type.length > 0) {
    lines.push(`• Subscription: ${usage.subscription_type}`);
  }
  addClaudeExtraUsageSummary(lines, usage);

  if (!session && !contextUsage) {
    lines.push("• Status: Claude did not return structured usage data for this session.");
  }
  lines.push("• Estimate: SDK costs are not authoritative billing.");

  const behaviorLines = [];
  addClaudeBehaviorRows(behaviorLines, usage);
  if (behaviorLines.length > 0) lines.push("", "Recent daily usage", ...behaviorLines);
  return lines.join("\n");
}

function claudeRejectedRateLimitMessage(message) {
  const info = message?.type === "rate_limit_event" ? message.rate_limit_info : null;
  if (info?.status !== "rejected") return null;
  // A plan window can be exhausted while usage credits keep the turn running;
  // only an exhausted overage window (or credits unavailable) stops it.
  const overageCovers = info.overageStatus === "allowed" || info.overageStatus === "allowed_warning" || info.isUsingOverage === true;
  if (overageCovers && info.rateLimitType !== "overage") return null;
  switch (info.rateLimitType) {
    case "five_hour":
      return "Claude five_hour usage limit has been reached.";
    case "seven_day":
      return "Claude seven_day usage limit has been reached.";
    case "seven_day_opus":
      return "Claude seven_day_opus usage limit has been reached.";
    case "seven_day_sonnet":
      return "Claude seven_day_sonnet usage limit has been reached.";
    case "overage":
      return "Claude overage usage limit has been reached.";
    default:
      return "Claude usage limit has been reached.";
  }
}

// Keep in sync with CLAUDE_SIGN_IN_REQUIRED_MESSAGE in desktop/src/utils.zig,
// which renders this exact text as a sign-in card.
const CLAUDE_SIGN_IN_REQUIRED_MESSAGE = "Claude Code is not signed in. Sign in, then send your message again.";

function isClaudeSignedOutText(text) {
  return typeof text === "string" && /not logged in|please run \/login|invalid api key|oauth token has expired|oauth token (?:was )?revoked/i.test(text);
}

// A signed-out CLI answers with a synthetic assistant message whose
// stop_reason is "stop_sequence"; report the actionable cause instead.
function claudeSignedOutMessage(message) {
  if (message?.type === "assistant" && message.error === "authentication_failed") return CLAUDE_SIGN_IN_REQUIRED_MESSAGE;
  if (message?.type === "result" && message.is_error && isClaudeSignedOutText(message.result)) return CLAUDE_SIGN_IN_REQUIRED_MESSAGE;
  return null;
}

function formatClaudeCompactSummary(metadata, fallbackText) {
  const lines = [
    "Claude thread context compacted.",
    "",
    "Future Claude turns will continue from the compacted conversation summary.",
  ];
  if (metadata && typeof metadata === "object") {
    lines.push("", `Trigger: ${metadata.trigger ?? "manual"}`);
    if (typeof metadata.pre_tokens === "number") lines.push(`Before: ${formatInteger(metadata.pre_tokens)} tokens`);
    if (typeof metadata.post_tokens === "number") lines.push(`After: ${formatInteger(metadata.post_tokens)} tokens`);
    if (typeof metadata.duration_ms === "number") lines.push(`Duration: ${formatDurationMs(metadata.duration_ms)}`);
  }
  const trimmed = typeof fallbackText === "string" ? fallbackText.trim() : "";
  if (trimmed) lines.push("", trimmed);
  return lines.join("\n");
}

async function loadClaudeSdk() {
  return claudeSdkStatic;
}

// Metadata reads (account, models, commands) need only the CLI's initialize
// handshake. A prompt stream that never yields keeps the CLI from sending an
// API request, and persistSession:false keeps it from writing a transcript.
function idleClaudeQuery(sdk, options) {
  let release;
  const idle = new Promise((resolve) => { release = resolve; });
  const prompt = (async function* () { await idle; })();
  const query = sdk.query({ prompt, options: { ...options, persistSession: false } });
  return {
    query,
    close() {
      release();
      query.close?.();
    },
  };
}

const CLAUDE_AUTH_TIMEOUT_MS = 10_000;

// Signed out, the SDK still reports `{tokenSource: "none", apiProvider:
// "firstParty"}`; only a real credential source counts. Cloud providers
// (Bedrock, Vertex, ...) authenticate outside Claude Code.
function claudeAuthStateFromAccountInfo(info) {
  if (!info || typeof info !== "object") return "signed_out";
  if (info.apiProvider && info.apiProvider !== "firstParty") return "signed_in";
  const present = (value) => typeof value === "string" && value.length > 0 && value !== "none";
  if (present(info.tokenSource) || present(info.apiKeySource)) return "signed_in";
  return "signed_out";
}

async function handleClaudeAuth(sdk, request) {
  const { query, close } = idleClaudeQuery(sdk, { pathToClaudeCodeExecutable: pathToClaudeCodeExecutable(request), cwd: request.cwd ?? undefined });
  let timer;
  const timeout = new Promise((resolve) => { timer = setTimeout(() => resolve({ timedOut: true }), CLAUDE_AUTH_TIMEOUT_MS); });
  try {
    const info = await Promise.race([query.accountInfo(), timeout]);
    write({ type: "result", state: info?.timedOut ? "unknown" : claudeAuthStateFromAccountInfo(info) });
  } finally {
    clearTimeout(timer);
    close();
  }
}

// Verde's Claude default is the `opus` alias. Claude Code's `default` runs the
// account's default model, which can lag the newest Opus (2.1.354 labels it
// Opus 5.6 but runs claude-opus-5-5). Verde stored `default` as its own
// default before, so it and an unset model resolve to `opus` at send time.
const CLAUDE_DEFAULT_MODEL = "opus";

function claudeModelRef(model) {
  return !model || model === "default" ? CLAUDE_DEFAULT_MODEL : model;
}

const CLAUDE_PINNED_MODELS = [
  { id: "claude-opus-5-5", name: "Opus 5.5" },
  { id: "claude-fable-5-2", name: "Fable 5.2" },
  { id: "claude-sonnet-5-5", name: "Sonnet 5.5" },
];

async function handleClaudeListModels(sdk, request) {
  const { query, close } = idleClaudeQuery(sdk, { pathToClaudeCodeExecutable: pathToClaudeCodeExecutable(request) });
  let models;
  try {
    models = await query.supportedModels();
  } finally {
    close();
  }
  // Claude Code's `default` row is dropped: Verde runs `default` as `opus`, so
  // it would duplicate that row under a label naming a model it may not run.
  const options = (models ?? []).map((model) => ({
    id: model.value ?? model.id ?? model.name ?? String(model),
    name: claudeModelDisplayName(model),
    reasoning_supported: model.supportsEffort ?? false,
    supported_effort_levels: Array.isArray(model.supportedEffortLevels) ? model.supportedEffortLevels : null,
  })).filter((model) => model.id !== "default");
  if (options.length > 0) {
    // Verde's default leads, named for the version its own row reports.
    const index = options.findIndex((model) => model.id === CLAUDE_DEFAULT_MODEL);
    const opus = index >= 0 ? options.splice(index, 1)[0] : { id: CLAUDE_DEFAULT_MODEL, name: "Opus", reasoning_supported: true, supported_effort_levels: ["low", "medium", "high", "xhigh", "max"] };
    options.unshift({ ...opus, name: `Default (${opus.name.replace(/^Default \((.*)\)$/, "$1")})` });
  }
  // Older CLIs may list only the rolling aliases. Keep these pinned versions
  // selectable after live discovery replaces the clients' fallback catalogs.
  if (options.length > 0) {
    for (const pinned of CLAUDE_PINNED_MODELS) {
      if (options.some((model) => model.id === pinned.id)) continue;
      options.push({ ...pinned, reasoning_supported: true, supported_effort_levels: ["low", "medium", "high", "xhigh", "max"] });
    }
  }
  write({ type: "result", models: options });
}

async function handleClaudeListThreads(sdk, request) {
  if (typeof sdk.listSessions !== "function") {
    write({ type: "result", threads: [] });
    return;
  }
  const sessions = await sdk.listSessions({ dir: request.cwd ?? undefined, limit: request.limit ?? 100 });
  write({
    type: "result",
    threads: (sessions ?? []).map((session) => ({
      id: session.id ?? session.session_id ?? session.sessionId,
      title: session.title ?? session.summary ?? session.id ?? session.session_id ?? session.sessionId,
      updated_at: session.updated_at ?? session.updatedAt ?? null,
    })).filter((thread) => thread.id),
  });
}

async function handleClaudeReadThread(sdk, request) {
  if (typeof sdk.getSessionMessages !== "function") {
    throw new Error("Claude Agent SDK does not expose getSessionMessages");
  }
  const messages = await sdk.getSessionMessages(request.thread_id, { dir: request.cwd ?? undefined, limit: request.limit ?? 1000 });
  const model = (messages ?? []).find((message) => typeof message?.message?.model === "string")?.message?.model ?? null;
  write({
    type: "result",
    thread_id: request.thread_id,
    title: request.thread_id,
    model_id: model,
    messages: (messages ?? []).map((message) => ({
      role: claudeRoleFromSdkMessage(message) ?? "assistant",
      text: textFromContent(message?.message?.content ?? message?.content),
    })).filter((message) => message.text),
  });
}

// Rewind: fork the session so it ends just before the user message Verde
// sent with `target_uuid`. Fork-style only: the original session is left
// intact (undo just points Verde back at it). Never touches files.
async function handleClaudeForkBefore(sdk, request) {
  if (typeof sdk.getSessionMessages !== "function" || typeof sdk.forkSession !== "function") {
    write({ type: "result", status: "unsupported", reason: "Claude Agent SDK cannot fork sessions" });
    return;
  }
  const target = request.target_uuid;
  if (typeof request.thread_id !== "string" || request.thread_id.length === 0 || typeof target !== "string" || !UUID_PATTERN.test(target)) {
    write({ type: "result", status: "unsupported", reason: "missing session or message id" });
    return;
  }
  // The session may live under another project folder than the chat's cwd
  // (multi-folder workspaces): fall back to searching every project.
  let dir = request.cwd ?? undefined;
  let messages = (await sdk.getSessionMessages(request.thread_id, { dir })) ?? [];
  let index = messages.findIndex((message) => message?.uuid === target);
  if (index < 0 && dir !== undefined) {
    dir = undefined;
    messages = (await sdk.getSessionMessages(request.thread_id, {})) ?? [];
    index = messages.findIndex((message) => message?.uuid === target);
  }
  if (index < 0) {
    write({ type: "result", status: "unsupported", reason: "message not found in the Claude session" });
    return;
  }
  if (index === 0) {
    write({ type: "result", status: "fresh", thread_id: null });
    return;
  }
  const previous = messages[index - 1]?.uuid;
  if (typeof previous !== "string" || previous.length === 0) {
    write({ type: "result", status: "unsupported", reason: "previous message has no id" });
    return;
  }
  const fork = await sdk.forkSession(request.thread_id, { dir, upToMessageId: previous });
  if (typeof fork?.sessionId !== "string" || fork.sessionId.length === 0) {
    write({ type: "result", status: "unsupported", reason: "fork returned no session" });
    return;
  }
  write({ type: "result", status: "forked", thread_id: fork.sessionId });
}

async function handleClaudeSlashCommands(sdk, request) {
  const { query, close } = idleClaudeQuery(sdk, buildClaudeOptions(request));
  try {
    const commands = typeof query.supportedCommands === "function"
      ? await query.supportedCommands()
      : [];
    write({
      type: "result",
      commands: (commands ?? []).map(serializeSlashCommand).filter((command) => command.name),
    });
  } finally {
    close();
  }
}

async function handleClaudeUsageSlashCommand(sdk, request) {
  const options = { ...buildClaudeOptions(request), maxTurns: 0 };
  const query = sdk.query({ prompt: "", options });
  let usage = null;
  let contextUsage = null;
  try {
    // Same read as the Usage view, plus the local behaviors scan.
    usage = (await readClaudeUsage(query, { skipBehaviors: false })).usage;
    if (typeof query.getContextUsage === "function") {
      try {
        contextUsage = await query.getContextUsage();
      } catch {
        contextUsage = null;
      }
    }
  } finally {
    query.close?.();
  }

  if (usage || contextUsage) {
    write({
      type: "result",
      handled: true,
      notice: "Claude usage loaded.",
      transcript_title: "Usage",
      transcript_body: formatClaudeUsageSummary(usage, contextUsage),
    });
    return;
  }

  await handleClaudeDispatchSlashCommand(sdk, request);
}

const CLAUDE_REFUSALS_SHOWN = 5;
const CLAUDE_REFUSAL_LENGTH = 200;

// What a refused tool call would have done, in a few words.
function claudeCallName(toolName, toolInput) {
  const command = toolInput?.command ?? toolInput?.file_path ?? toolInput?.url;
  const name = String(typeof command === "string" ? command : toolName).replace(/[\s`]+/g, " ").trim();
  return name.length > CLAUDE_REFUSAL_LENGTH ? `${name.slice(0, CLAUDE_REFUSAL_LENGTH)}…` : name;
}

// A slash command has nobody to ask, so Claude Code refuses what needs
// approval. Says so, and what to do instead.
function claudeSlashRefusalResult(commandName, sessionId, calls, outputText) {
  const shown = [...calls].slice(0, CLAUDE_REFUSALS_SHOWN);
  const more = calls.size - shown.length;
  const names = shown.map((name) => `\`${name}\``).join(", ") + (more > 0 ? ` and ${more} more` : "");
  const text = `Claude couldn't do this: ${names}. It needs your approval, and a slash command can't ask you. Ask for it in a normal message in this chat.`;
  return {
    type: "result",
    handled: true,
    thread_id: sessionId,
    notice: `Claude /${commandName} couldn't do everything.`,
    transcript_title: `Claude /${commandName}`,
    transcript_body: outputText ? `${text}\n\n${outputText}` : text,
  };
}

// The command in a command file's own shell line, when Claude Code stopped the
// slash command because that line needs approval.
function refusedClaudeShellLine(outputText) {
  const line = /^Shell command permission check failed for pattern "([\s\S]+?)": .*requires approval/.exec(outputText)?.[1];
  return line ? line.replace(/^(```)?!`?|`+$/g, "").trim() : null;
}

async function handleClaudeDispatchSlashCommand(sdk, request) {
  const prompt = slashPromptFromRequest(request);
  const commandName = slashName(prompt);
  const stderrChunks = [];
  const options = buildClaudeOptions(request);
  // Nobody can answer a card here. Without one to ask, Claude Code refuses.
  delete options.canUseTool;
  await addClaudeOwnProjectServers(options, request);
  options.stderr = (data) => {
    if (typeof data === "string" && data.length > 0) stderrChunks.push(data);
  };
  let sessionId = request.thread_id ?? null;
  const neededApproval = new Set();
  const refusedCalls = new Set();

  const query = sdk.query({ prompt, options });
  try {
    const commands = typeof query.supportedCommands === "function"
      ? await query.supportedCommands()
      : null;
    if (!slashCommandSupported(commands, commandName)) {
      query.close?.();
      write({
        type: "result",
        handled: false,
        // The command may be one of the project's.
        notice: `Claude Code does not expose /${commandName} for this session.${options.settingSources ? ` ${CLAUDE_LEFT_OUT}` : ""}`,
      });
      return;
    }

    let reply = "";
    let localOutput = "";
    let compactMetadata = null;

    for await (const message of query) {
      if (message?.type === "system" && message?.subtype === "init" && message.session_id) {
        sessionId = message.session_id;
        continue;
      }
      if (message?.type === "system" && message?.subtype === "compact_boundary") {
        compactMetadata = message.compact_metadata ?? null;
        continue;
      }
      if (message?.type === "system" && message?.subtype === "local_command_output") {
        if (typeof message.content === "string") localOutput += message.content;
        continue;
      }
      if (message?.type === "system" && message?.subtype === "permission_denied") {
        // Not for a command that the user's own rule or hook forbids: asking for
        // it in a message wouldn't help. A hook's refusal sends no such message.
        if (message.decision_reason_type !== "rule" || !/has been denied/.test(message.message)) neededApproval.add(message.tool_use_id);
        continue;
      }
      if (message?.type === "user" && Array.isArray(message.message?.content)) {
        // Older Claude Code versions say it only in the command's result.
        for (const item of message.message.content) {
          if (item?.is_error && /requires? approval|haven't granted it yet|don't ask mode/.test(claudeToolResultText(item))) neededApproval.add(item.tool_use_id);
        }
      }
      if (message?.type === "result") {
        for (const denial of message.permission_denials ?? []) {
          if (neededApproval.has(denial.tool_use_id)) refusedCalls.add(claudeCallName(denial.tool_name, denial.tool_input));
        }
        sessionId = message.session_id ?? sessionId;
        if (typeof message.result === "string") reply = message.result;
        continue;
      }
      const delta = textFromContent(message?.message?.content ?? message?.content);
      if (message?.type === "assistant" && delta) reply += delta;
    }

    const outputText = localOutput.trim() || reply.trim();
    if (commandName === "compact") {
      write({
        type: "result",
        handled: true,
        thread_id: sessionId,
        notice: "Claude context compacted.",
        transcript_title: "Claude /compact",
        transcript_body: formatClaudeCompactSummary(compactMetadata, outputText),
      });
      return;
    }

    const shellLine = refusedClaudeShellLine(outputText);
    if (shellLine !== null) refusedCalls.add(claudeCallName("Bash", { command: shellLine }));
    if (refusedCalls.size > 0) {
      write(claudeSlashRefusalResult(commandName, sessionId, refusedCalls, outputText));
      return;
    }

    write({
      type: "result",
      handled: true,
      thread_id: sessionId,
      notice: `Claude /${commandName} completed.`,
      transcript_title: `Claude /${commandName}`,
      transcript_body: outputText || `/${commandName} completed.`,
    });
  } catch (err) {
    // Claude Code can end with an error after a refusal; the refusal is the
    // part that helps.
    if (refusedCalls.size > 0) {
      write(claudeSlashRefusalResult(commandName, sessionId, refusedCalls, err?.message ?? String(err)));
      return;
    }
    const stderr = stderrChunks.join("").trim();
    if (stderr) throw new Error(`${err?.message ?? String(err)}\n${stderr}`);
    throw err;
  }
}

function nonNegativeInt(value) {
  const n = finiteNumber(value);
  return n !== null && n >= 0 ? Math.round(n) : null;
}

// Reads the session's pre-turn `lastModified` timestamp before `sdk.query()`
// writes to it, so the daemon can detect whether the resumed session was used
// outside Verde since its last recorded baseline. Best-effort; never throws.
async function readClaudeSessionLastModifiedMs(sdk, request) {
  const sessionId = nonEmptyString(request?.thread_id);
  if (!sessionId) return null;
  const parseMod = (entry) => {
    if (!entry || typeof entry !== "object") return null;
    const raw = entry.lastModified ?? entry.last_modified ?? entry.updatedAt ?? entry.updated_at;
    const num = finiteNumber(raw);
    if (num !== null) return Math.round(num);
    return isoToMs(raw);
  };
  try {
    if (typeof sdk?.getSessionInfo === "function") {
      let info = await sdk.getSessionInfo(sessionId, { dir: request.cwd ?? undefined });
      if (!info && request.cwd) info = await sdk.getSessionInfo(sessionId, {});
      const ms = parseMod(info);
      if (ms !== null) return ms;
    }
    if (typeof sdk?.listSessions === "function") {
      const sessions = await sdk.listSessions({ dir: request.cwd ?? undefined, limit: 100 });
      const match = (sessions ?? []).find((s) => (s?.sessionId ?? s?.session_id ?? s?.id) === sessionId);
      const ms = parseMod(match);
      if (ms !== null) return ms;
    }
  } catch {
    // Missing session info must never fail or delay a turn.
  }
  return null;
}

// Builds a structured `usage` event from a Claude SDK `result` message.
// Emitted at the top of the `result` branch so stopped and failed turns still
// report measured usage; consumers keep only the latest `seq` per run.
function buildClaudeResultUsageEvent(message, seq, sessionLastModifiedMs) {
  if (!message || typeof message !== "object") return null;
  const hasModelUsage = isRecord(message.modelUsage);
  const hasTurnUsage = isRecord(message.usage);
  const totalCostUsd = finiteNumber(message.total_cost_usd);
  if (!hasModelUsage && !hasTurnUsage && totalCostUsd === null) return null;

  const rawBasis = nonEmptyString(message.costBasis ?? message.cost_basis)?.toLowerCase() ?? null;
  const topBasisUnknown = rawBasis === "unknown" || rawBasis === "unavailable";

  const models = [];
  if (hasModelUsage) {
    for (const [modelName, entry] of Object.entries(message.modelUsage)) {
      if (!isRecord(entry)) continue;
      const costUsd = finiteNumber(entry.costUSD ?? entry.cost_usd);
      const entryRawBasis = nonEmptyString(entry.costBasis ?? entry.cost_basis)?.toLowerCase() ?? rawBasis;
      const entryBasisUnknown = entryRawBasis === "unknown" || entryRawBasis === "unavailable";
      const entryCostBasis = entryBasisUnknown || costUsd === null || costUsd <= 0 ? "unavailable" : "estimated";
      models.push({
        model: modelName,
        input_tokens: nonNegativeInt(entry.inputTokens ?? entry.input_tokens),
        output_tokens: nonNegativeInt(entry.outputTokens ?? entry.output_tokens),
        cache_read_tokens: nonNegativeInt(entry.cacheReadInputTokens ?? entry.cache_read_input_tokens),
        cache_write_tokens: nonNegativeInt(entry.cacheCreationInputTokens ?? entry.cache_creation_input_tokens),
        cost_usd: costUsd !== null && costUsd >= 0 ? costUsd : null,
        cost_basis: entryCostBasis,
      });
    }
  }

  const anyPricedModel = models.some((m) => m.cost_basis !== "unavailable");
  const hasPositiveCost = (totalCostUsd !== null && totalCostUsd > 0) || anyPricedModel;
  const costBasis = topBasisUnknown || (models.length > 0 && !anyPricedModel) || !hasPositiveCost ? "unavailable" : "estimated";

  let turnUsage = null;
  if (hasTurnUsage) {
    const u = message.usage;
    const inputTokens = nonNegativeInt(u.input_tokens ?? u.inputTokens);
    const outputTokens = nonNegativeInt(u.output_tokens ?? u.outputTokens);
    const cacheReadTokens = nonNegativeInt(u.cache_read_input_tokens ?? u.cacheReadInputTokens);
    const cacheWriteTokens = nonNegativeInt(u.cache_creation_input_tokens ?? u.cacheCreationInputTokens);
    if (inputTokens !== null || outputTokens !== null || cacheReadTokens !== null || cacheWriteTokens !== null) {
      turnUsage = {
        input_tokens: inputTokens,
        output_tokens: outputTokens,
        cache_read_tokens: cacheReadTokens,
        cache_write_tokens: cacheWriteTokens,
      };
    }
  }

  const event = {
    type: "usage",
    seq,
    models,
    has_model_usage: hasModelUsage,
    total_cost_usd: totalCostUsd !== null && totalCostUsd >= 0 ? totalCostUsd : null,
    cost_basis: costBasis,
    turn_usage: turnUsage,
  };
  if (sessionLastModifiedMs !== null) event.session_last_modified_ms = sessionLastModifiedMs;
  return event;
}

async function handleClaudeSendPrompt(sdk, request) {
  const stderrChunks = [];
  const commandByToolUseId = new Map();
  const mcpByToolUseId = new Map();
  const subagentByToolUseId = new Map();
  const nestedAncestorByToolUseId = new Map();
  const skillState = { calls: new Map(), launched: [] };
  const options = buildClaudeOptions(request);
  const announcedDiffs = new Map();
  options.stderr = (data) => {
    if (typeof data === "string" && data.length > 0) stderrChunks.push(data);
  };

  const promptChannel = createClaudePromptChannel(buildClaudePrompt(request), request.user_message_uuid);
  activeClaudePromptChannel = promptChannel;
  const finishInput = () => promptChannel.close();
  if (request.verde_mcp) {
    // A problem here must never cost the user the turn.
    const mcpServers = await claudeChatMcpServers(request).catch(() => undefined);
    if (mcpServers) options.mcpServers = mcpServers;
    // Verde must know before Claude's first tool call.
    else write({ type: "chat_key_withheld" });
  }
  const ownServersLeftOut = await addClaudeOwnProjectServers(options, request);
  let notice = claudeSupervisedNotice(options, request, ownServersLeftOut);
  // Read pre-turn session lastModified for resumed threads right before
  // `sdk.query()` modifies the session file, without adding an await for fresh turns.
  const sessionLastModifiedMs = request.thread_id ? await readClaudeSessionLastModifiedMs(sdk, request) : null;
  const query = sdk.query({
    // A string prompt makes the SDK close stdin after Claude's first result,
    // which stops any background tasks before their completion notification.
    prompt: promptChannel.messages(),
    options,
  });
  activeClaudeQuery = query;
  const commandLines = createClaudeCommandLines(options.permissionMode !== undefined && options.permissionMode !== "bypassPermissions");
  activeClaudeCommands = commandLines;
  claudeTurnEnded = false;

  try {
    let sessionId = request.thread_id ?? null;
    let reply = "";
    let streamedText = "";
    let emittedText = "";
    let pendingBlockSeparator = "";
    let usageSeq = 0;
    const backgroundState = { trackedToolUseIds: new Set(), scheduledToolUseIds: new Set(), pendingBackgrounds: [], taskToolUseIds: new Map(), liveBackgroundTasks: [], resumedSubagentIds: new Set(), subagentTitles: new Map() };
    activeClaudeBackground = backgroundState;
    const backgroundWorkDone = () => backgroundState.trackedToolUseIds.size === 0 && backgroundState.liveBackgroundTasks.length === 0;
    // With session state events, input closes on `idle` after a result that
    // no later steer has superseded. Older CLIs fall back to the result.
    let sessionStateSeen = false;
    let resultInputGeneration = null;
    for await (const message of query) {
      // Only now is it sure that Claude works with these options.
      if (notice && message?.type === "system" && message?.subtype === "init") {
        write(notice);
        notice = null;
      }
      // Before the Stop check: a skill that had loaded still ends its row.
      settleClaudeSkills(message, skillState);
      if (message?.type === "result") {
        claudeTurnEnded = true;
        // Emit before interrupt `continue` and `is_error` throw so stopped and
        // failed runs still record measured usage.
        const usageEvent = buildClaudeResultUsageEvent(message, ++usageSeq, sessionLastModifiedMs);
        if (usageEvent) write(usageEvent);
      }
      if (message?.type === "system" && message?.subtype === "session_state_changed") claudeTurnEnded = message.state === "idle";
      if (claudeInterruptSettled) {
        // The turn is being stopped: its result is not a failure, and closing
        // the input now would end the background commands.
        if (message?.subtype === "background_tasks_changed") backgroundState.liveBackgroundTasks = message.tasks ?? [];
        else if (message?.type === "result") setTimeout(claudeInterruptSettled, CLAUDE_INTERRUPT_IDLE_WAIT_MS);
        else if (claudeTurnEnded) claudeInterruptSettled();
        continue;
      }
      const rateLimitFailure = claudeRejectedRateLimitMessage(message);
      if (rateLimitFailure) throw new Error(rateLimitFailure);
      const signedOutFailure = claudeSignedOutMessage(message);
      if (signedOutFailure) throw new Error(signedOutFailure);
      if (message?.type === "stream_event") {
        if (emitClaudeChildTranscriptDelta(message, subagentByToolUseId, nestedAncestorByToolUseId, backgroundState)) continue;
        if (claudeTextBlockStarts(message)) pendingBlockSeparator = claudeTextBlockSeparator(emittedText);
        const streamedDelta = claudeTextDeltaFromStreamEvent(message);
        if (streamedDelta) {
          const text = pendingBlockSeparator + streamedDelta;
          pendingBlockSeparator = "";
          streamedText += streamedDelta;
          emittedText += text;
          reply += text;
          write({ type: "delta", text });
        }
        continue;
      }
      if (message?.type === "system" && message?.subtype === "init" && message.session_id) {
        sessionId = message.session_id;
        write({ type: "thread_id", thread_id: sessionId });
        continue;
      }
      if (message?.type === "system" && message?.subtype === "compact_boundary") {
        // Same title as Codex's contextCompaction row: the daemon re-sends a
        // companion's session-start notes on the next turn (contract R9.3).
        write({ type: "stream_event", title: "Context compacted", body: "Claude summarized earlier conversation context to make room for the rest of this turn." });
        continue;
      }
      if (message?.type === "system" && message?.subtype === "background_tasks_changed") {
        // SDK membership snapshots also cover agents backgrounded after launch.
        backgroundState.liveBackgroundTasks = message.tasks ?? [];
        if (backgroundState.liveBackgroundTasks.length === 0) finishResumedClaudeSubagents(subagentByToolUseId, backgroundState);
        continue;
      }
      if (message?.type === "result") {
        sessionId = message.session_id ?? sessionId;
        if (message.is_error) {
          const errors = Array.isArray(message.errors) ? message.errors.filter((item) => typeof item === "string" && item.length > 0) : [];
          // A `now` steer that lands before Claude answers the previous one
          // (child completions often arrive together) cuts a turn that ends
          // on a user message. Claude Code reports that as
          // error_during_execution with only an `[ede_diagnostic]` line, then
          // carries on with the steers, so it is not a failure of this run.
          if (claudePreemptedBySteer(message, errors, promptChannel.generation)) continue;
          const detail = errors.join("\n") || (typeof message.result === "string" ? message.result.trim() : "");
          throw new Error(detail || "Claude request failed during execution.");
        }
        if (typeof message.result === "string") reply = message.result;
        if (backgroundState.pendingBackgrounds.length > 0) {
          await Promise.allSettled(backgroundState.pendingBackgrounds);
          backgroundState.pendingBackgrounds.length = 0;
        }
        resultInputGeneration = promptChannel.generation;
        if (!sessionStateSeen && backgroundWorkDone()) finishInput();
        continue;
      }
      if (message?.type === "system" && message?.subtype === "session_state_changed") {
        sessionStateSeen = true;
        if (message.state === "idle" && resultInputGeneration === promptChannel.generation && backgroundWorkDone()) finishInput();
        continue;
      }
      if (emitClaudeChildTranscript(message, subagentByToolUseId, nestedAncestorByToolUseId, backgroundState, commandLines)) continue;
      if (message?.type === "system" && message?.subtype === "task_started") commandLines.runs(message.tool_use_id);
      // Claude auto-continues after background task notifications. Keep the
      // query open so it can inspect the result and finish the turn itself.
      nameResumedClaudeSubagent(message, subagentByToolUseId, backgroundState);
      emitClaudeTaskNotification(message, commandByToolUseId, backgroundState, subagentByToolUseId);
      emitClaudeSdkMessage(message);
      emitClaudeToolEvents(message, commandByToolUseId, mcpByToolUseId, subagentByToolUseId, query, backgroundState, skillState, commandLines, announcedDiffs);
      const delta = textFromContent(message?.message?.content ?? message?.content);
      if (message?.type === "assistant" && delta) {
        const unstreamed = claudeUnstreamedText(delta, streamedText);
        streamedText = "";
        if (unstreamed) {
          const text = claudeTextBlockSeparator(emittedText) + unstreamed;
          emittedText += text;
          reply += text;
          write({ type: "delta", text });
        }
      }
    }
    if (backgroundState.pendingBackgrounds.length > 0) {
      await Promise.allSettled(backgroundState.pendingBackgrounds);
    }

    settleClaudeSkills(null, skillState);
    commandLines.end();
    write({ type: "result", thread_id: sessionId, reply_text: reply });
  } catch (err) {
    settleClaudeSkills(null, skillState);
    commandLines.end();
    finishInput();
    const stderr = stderrChunks.join("").trim();
    // The GUI matches the sign-in text exactly to offer a sign-in action.
    if (stderr && err?.message !== CLAUDE_SIGN_IN_REQUIRED_MESSAGE) throw new Error(`${err?.message ?? String(err)}\n${stderr}`);
    throw err;
  } finally {
    finishInput();
    if (activeClaudePromptChannel === promptChannel) activeClaudePromptChannel = null;
    if (activeClaudeQuery === query) {
      activeClaudeQuery = null;
      activeClaudeBackground = null;
      activeClaudeCommands = null;
    }
  }
}

async function dispatchClaude(request) {
  const sdk = await loadClaudeSdk();
  switch (request.command) {
    case "auth":
      return handleClaudeAuth(sdk, request);
    case "usage":
      return handleClaudeUsage(sdk, request);
    case "list_models":
      return handleClaudeListModels(sdk, request);
    case "list_threads":
      return handleClaudeListThreads(sdk, request);
    case "read_thread":
      return handleClaudeReadThread(sdk, request);
    case "fork_before":
      return handleClaudeForkBefore(sdk, request);
    case "send_prompt":
      return handleClaudeSendPrompt(sdk, request);
    case "slash_commands":
      return handleClaudeSlashCommands(sdk, request);
    case "run_slash_command":
      if (slashName(request.slash_command) === "usage") return handleClaudeUsageSlashCommand(sdk, request);
      return handleClaudeDispatchSlashCommand(sdk, request);
    default:
      throw new Error(`Unknown Claude command: ${request.command}`);
  }
}

function providerFromRequest(request) {
  if (request?.provider === "claude") return request.provider;
  return "claude";
}

async function dispatch(request) {
  const provider = providerFromRequest(request);
  return dispatchClaude(request);
}

function parseEnvRequest() {
  const raw = process.env.VERDE_PROVIDER_REQUEST;
  if (!raw) return null;
  return JSON.parse(raw);
}

async function main() {
  const envRequest = parseEnvRequest();
  if (envRequest) {
    await dispatch(envRequest);
    return;
  }

  const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  rl.on("line", handleInputLine);
  rl.once("line", async (line) => {
    try {
      await dispatch(JSON.parse(line));
    } catch (err) {
      fail(err?.message ?? String(err));
    } finally {
      if (pendingApprovals.size === 0) rl.close();
    }
  });
}

main().catch((err) => {
  fail(err?.stack || err?.message || String(err));
});
