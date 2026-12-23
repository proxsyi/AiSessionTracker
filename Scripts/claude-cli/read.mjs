// Narrow bridge to the locally installed official Claude Code CLI.
import { getSessionInfo, query } from "@anthropic-ai/claude-agent-sdk";
import { access, lstat, mkdtemp, realpath, rm } from "node:fs/promises";
import { createHash, randomUUID } from "node:crypto";
import { constants } from "node:fs";
import { homedir, tmpdir, userInfo } from "node:os";
import { isAbsolute, join, basename } from "node:path";

const [mode, executable, ...extra] = process.argv.slice(2);
const allowedModes = new Set(["usage", "usage-identity", "models", "models-identity", "ping-check", "ping-send", "ping-send-profile"]);
const profilePing = mode === "ping-send-profile";
const sending = mode === "ping-send" || profilePing;
const pingCheck = sending || mode === "ping-check";
const usageIdentity = mode === "usage-identity";
const modelsIdentity = mode === "models-identity";
const structuredUsage = mode === "usage" || usageIdentity;
const guardedQuotaRead = pingCheck || structuredUsage || modelsIdentity;
// Live model sends retain their independently verified execution versions.
// Read-only usage instead negotiates the structured control protocol without a prompt.
const verifiedClaudeCodeVersions = new Set(["2.1.346", "2.1.357"]);
const personalPlans = new Set(["Claude Pro", "Claude Max", "Claude Ultra"]);
const fail = (code) => { process.stdout.write(JSON.stringify({ error: code }) + "\n"); process.exitCode = 1; };

function privateScope(account) {
  const email = account.email?.trim().toLowerCase();
  if (!email || !/^[^\s@]+@[^\s@]+$/.test(email) || Buffer.byteLength(email) > 254) return null;
  const hex = createHash("sha256").update("session-pinger.claude.account.v1\0").update(email).digest("hex");
  return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16),
          hex.slice(16, 20), hex.slice(20, 32)].join("-");
}

async function managedConfigPresent() {
  // Leave managed installations untouched. Managed hooks can run even if
  // session settings otherwise disable hooks.
  for (const path of [
    "/Library/Application Support/ClaudeCode/managed-settings.json",
    "/Library/Application Support/ClaudeCode/managed-settings.d",
    "/Library/Application Support/ClaudeCode/managed-mcp.json",
    "/Library/Managed Preferences/com.anthropic.claudecode.plist",
    join("/Library/Managed Preferences", userInfo().username, "com.anthropic.claudecode.plist"),
    join(homedir(), "Library/Managed Preferences/com.anthropic.claudecode.plist"),
  ]) {
    try { await lstat(path); return true; } catch (error) {
      if (error.code !== "ENOENT") return true;
    }
  }
  return false;
}

const uuid = value => typeof value === "string" && /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(value);
const fullModelId = value => typeof value === "string" && /^claude-(haiku|sonnet|opus|fable)-[0-9a-z.-]{2,85}$/.test(value);

async function sendRequest() {
  let length = 0;
  const chunks = [];
  for await (const chunk of process.stdin) {
    length += chunk.length;
    if (length > 4096) return null;
    chunks.push(chunk);
  }
  const value = JSON.parse(Buffer.concat(chunks).toString("utf8"));
  const keys = new Set(["accountScope", "model", "effort", "sessionId", "workspace", "creditsOffConfirmed", "scheduledAt", "message"]);
  if (!value || Object.keys(value).some(key => !keys.has(key))
      || !uuid(value.accountScope) || !fullModelId(value.model)
      || (value.effort != null && !["low", "medium", "high", "xhigh", "max"].includes(value.effort))
      || (value.sessionId != null && !uuid(value.sessionId))
      || (profilePing ? Object.hasOwn(value, "creditsOffConfirmed") : value.creditsOffConfirmed !== true)
      || !Number.isSafeInteger(value.scheduledAt)
      || !freshSlot(value.scheduledAt) || typeof value.workspace !== "string" || !isAbsolute(value.workspace)) return null;
  if (value.message === undefined) value.message = 'Reply only "OK"';
  if (typeof value.message !== "string") return null;
  value.message = value.message.trim();
  if (!value.message || Buffer.byteLength(value.message) > 512 ||
      /^\//u.test(value.message) || /[\p{Cc}\p{Cf}]/u.test(value.message)) return null;
  const folder = await lstat(value.workspace);
  if (!folder.isDirectory() || (folder.mode & 0o777) !== 0o700 || await realpath(value.workspace) !== value.workspace) return null;
  // The dedicated directory is intentionally empty. Local and ancestor
  // project settings are excluded and no attached files are necessary.
  for (const name of [".git", ".claude", "CLAUDE.md", "AGENTS.md"]) {
    try { await lstat(join(value.workspace, name)); return null; } catch (error) {
      if (error.code !== "ENOENT") return null;
    }
  }
  return value;
}

function freshSlot(value) {
  const age = Math.floor(Date.now() / 1000) - value;
  return age >= 0 && age <= 120;
}

function includesCreditUse(result) {
  return result.split(/\r?\n/).some(line =>
    /^\s*(?:extra usage|usage credits|overage)(?:\s*:|\s+(?:on|enabled|active|in use|used)\b)/i.test(line)
      && !/^\s*(?:extra usage|usage credits|overage)\s*:\s*(?:off|disabled)\s*$/i.test(line));
}

function terminalQuota(windows) {
  const values = windows.map(line => /^(Current session|Current week \(all models\)): ([0-9]{1,3})% used(?: · [^\r\n]+)?$/.exec(line));
  if (values.some(value => value && Number(value[2]) === 100)) return "skipped_limit";
  if (values.length !== 2 || values.some(value => !value || Number(value[2]) > 99)
      || new Set(values.map(value => value[1])).size !== 2) return "blocked_preflight";
  return null;
}

// These display-only rows must never change the shape of a ping proof or
// appear as raw /usage output (the result can include local analytics).
function additionalWeeklyLimits(result) {
  const byFamily = new Map();
  for (const line of result.split(/\r?\n/)) {
    if (line.length > 220) continue;
    const match = /^Current week \((Haiku|Sonnet|Opus)(?: only)?\): ([0-9]{1,3})% used(?: · [^\r\n]+)?$/i.exec(line);
    if (!match) continue;
    const family = match[1].toLowerCase();
    const percent = Number(match[2]);
    if (percent <= 100) byFamily.set(family, percent);
  }
  return [...byFamily].map(([family, used_percent]) => ({ family, used_percent }));
}

// The experimental SDK method is a control request, not a user prompt. If
// absent or incompatible the request fails closed; no slash-command fallback
// on an unknown executable. Keep the stable private Swift/Rust envelope.
function structuredWindow(label, window) {
  if (window == null) return null;
  if (typeof window !== "object" || Array.isArray(window)) throw Error("invalid window");
  if (window.utilization === null) return null;
  const percent = window.utilization;
  if (typeof percent !== "number" || !Number.isFinite(percent) || percent < 0 || percent > 100) {
    throw Error("invalid percent");
  }
  let row = `${label}: ${Math.floor(percent)}% used`;
  if (window.resets_at !== null) {
    if (typeof window.resets_at !== "string" ||
        !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$/.test(window.resets_at)) {
      throw Error("invalid reset");
    }
    const date = new Date(window.resets_at);
    if (!Number.isFinite(date.getTime())) throw Error("invalid reset");
    const months = ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"];
    const hour = date.getUTCHours();
    const minute = String(date.getUTCMinutes()).padStart(2,"0");
    row += ` · resets ${months[date.getUTCMonth()]} ${date.getUTCDate()} at ${hour % 12 || 12}:${minute}${hour < 12 ? "am" : "pm"} (UTC)`;
  }
  return row;
}

async function readStructuredUsage(session, account) {
  const scope = privateScope(account);
  const init = await session.initializationResult();
  const noKey = row => row.apiKeySource == null || row.apiKeySource === "none";
  const mcp = await session.mcpServerStatus();
  if (!scope || init.settings_applied !== true || !noKey(account) ||
      !Array.isArray(mcp) || mcp.length !== 0) {
    return fail("unverified_tool_or_auth_isolation");
  }
  const read = session.usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET;
  if (typeof read !== "function") return fail("usage_control_unavailable");
  const result = await read.call(session, { skipBehaviors: true });
  const plan = account.subscriptionType.split(" ").at(-1).toLowerCase();
  const totals = result?.session;
  const limits = result?.rate_limits;
  const after = await session.accountInfo();
  if (privateScope(after) !== scope || after.apiProvider !== account.apiProvider ||
      after.subscriptionType !== account.subscriptionType || !noKey(after) ||
      result?.subscription_type !== plan || result?.rate_limits_available !== true ||
      result?.behaviors !== null || totals?.total_cost_usd !== 0 || totals?.total_api_duration_ms !== 0 ||
      !totals.model_usage || typeof totals.model_usage !== "object" || Array.isArray(totals.model_usage) ||
      Object.keys(totals.model_usage).length !== 0 || !limits || typeof limits !== "object" || Array.isArray(limits)) {
    return fail("usage_not_read_only");
  }
  let windows;
  try {
    windows = [structuredWindow("Current session", limits.five_hour),
      structuredWindow("Current week (all models)", limits.seven_day)].filter(Boolean);
  } catch {
    return fail("unexpected_usage_format");
  }
  if (!windows.length) return fail("unexpected_usage_format");
  const additional = [];
  for (const family of ["haiku", "sonnet", "opus"]) {
    const percent = limits[`seven_day_${family}`]?.utilization;
    if (typeof percent === "number" && Number.isFinite(percent) && percent >= 0 && percent <= 100) {
      additional.push({ family, used_percent: Math.floor(percent) });
    }
  }
  process.stdout.write(JSON.stringify(usageIdentity
    ? { schema: 1, accountScope: scope, windows }
    : { schema: 1, windows, additional_weekly: additional }) + "\n");
}

async function run() {
  if (!allowedModes.has(mode) || !executable || !isAbsolute(executable)
      || basename(executable) !== "claude" || extra.length) return fail("invalid_request");
  try { await access(executable, constants.X_OK); } catch { return fail("cli_missing"); }
  if (guardedQuotaRead && await managedConfigPresent()) return fail("managed_configuration");
  if (profilePing) {
    const profile = process.env.CLAUDE_CONFIG_DIR;
    try {
      if (!profile || !isAbsolute(profile) || profile === join(homedir(), ".claude")
          || profile.startsWith(join(homedir(), ".claude") + "/") || await realpath(profile) !== profile) return fail("invalid_profile");
      const info = await lstat(profile);
      if (!info.isDirectory() || (info.mode & 0o777) !== 0o700 || info.uid !== process.getuid()) return fail("invalid_profile");
    } catch { return fail("invalid_profile"); }
  }

  let request = null;
  if (sending) {
    try { request = await sendRequest(); } catch { return fail("invalid_request"); }
    if (!request) return fail("invalid_request");
  }
  const cwd = request?.workspace ?? await mkdtemp(join(tmpdir(), "session-tracker-claude-"));
  const exactSession = request ? request.sessionId ?? randomUUID() : null;
  if (request?.sessionId) {
    try {
      if (!(await getSessionInfo(exactSession, { dir: cwd }))) return fail("blocked_session");
    } catch { return fail("blocked_session"); }
  }
  const controller = new AbortController();
  let release;
  const latch = new Promise(resolve => { release = resolve; });
  let releasePing;
  const pingLatch = new Promise(resolve => { releasePing = resolve; });
  const input = async function* () {
    if (!(await latch) || structuredUsage) return;
    yield { type: "user", message: { role: "user", content: "/usage" },
      session_id: "", parent_tool_use_id: null };
    if (request && await pingLatch) {
      yield { type: "user", message: { role: "user", content: request.message },
        session_id: "", parent_tool_use_id: null };
    }
  };
  const timer = setTimeout(() => { release(false); releasePing(false); controller.abort(); }, request ? 50000 : 15000);
  let releasedPing = false;
  let session;
  try {
    // Do not inherit auth/API keys, gateways, hooks, plugins, or project tools.
    session = query({ prompt: input(), options: {
      pathToClaudeCodeExecutable: executable, cwd, settingSources: [],
      env: { HOME: homedir(), USER: userInfo().username, PATH: "/usr/bin:/bin:/opt/homebrew/bin", TERM: "dumb",
        ...(process.env.CLAUDE_CONFIG_DIR ? { CLAUDE_CONFIG_DIR: process.env.CLAUDE_CONFIG_DIR } : {}),
        CLAUDE_CODE_DISABLE_FAST_MODE: "1" },
      persistSession: request !== null, tools: [], skills: [], strictMcpConfig: true, mcpServers: {},
      settings: guardedQuotaRead
        ? { disableAllHooks: true, disableClaudeAiConnectors: true, fastMode: false }
        : { disableAllHooks: true, fastMode: false },
      settingsDelivery: "initialize",
      ...(guardedQuotaRead ? {
        maxTurns: 1,
        permissionMode: "dontAsk",
        canUseTool: async () => ({ behavior: "deny", message: "Tools are disabled for this read." }),
        systemPrompt: structuredUsage
          ? "This session only reads subscription usage. Never take actions."
          : "This session is only for a short subscription ping. Never take actions.",
      } : {}),
      ...(request ? {
        model: request.model,
        ...(request.effort ? { effort: request.effort } : {}),
        ...(request.sessionId ? { resume: exactSession } : { sessionId: exactSession }),
      } : {}),
      abortController: controller,
    }});
    const account = await session.accountInfo();
    if (account.apiProvider !== "firstParty" || !personalPlans.has(account.subscriptionType)) {
      return fail("subscription_sign_in_required");
    }
    if (structuredUsage) return await readStructuredUsage(session, account);
    if (mode === "models" || modelsIdentity) {
      const scope = modelsIdentity ? privateScope(account) : null;
      if (modelsIdentity && (!scope || (await session.initializationResult()).settings_applied !== true)) {
        return fail("unverified_initialization");
      }
      const models = await session.supportedModels();
      const clean = models.filter(m => typeof m.value === "string"
        && /^[a-zA-Z0-9_.:-]{1,110}$/.test(m.value)
        && typeof m.displayName === "string" && m.displayName.length <= 120);
      if (!clean.length || clean.length > 256) return fail("unexpected_catalog");
      process.stdout.write(JSON.stringify({ schema: 1, ...(modelsIdentity ? { accountScope: scope } : {}), models: clean.map(m => ({
        choice: m.value, name: m.displayName, id: m.resolvedModel ?? null,
        effort: m.supportedEffortLevels ?? [],
      })) }) + "\n");
      return;
    }

    // A non-existent slash command can become a prompt. Only dispatch an
    // explicitly advertised built-in on this exact, isolated connection.
    const scope = guardedQuotaRead ? privateScope(account) : null;
    if (guardedQuotaRead && (!scope || (await session.initializationResult()).settings_applied !== true)) {
      return fail("unverified_initialization");
    }
    if (request && scope !== request.accountScope) return fail("blocked_account");
    if (request) {
      const catalog = await session.supportedModels();
      if (!catalog.some(row => (row.resolvedModel ?? row.value) === request.model
        && (!request.effort || row.supportedEffortLevels?.includes(request.effort)))) return fail("blocked_model");
    }
    const commands = await session.supportedCommands();
    const usage = commands.filter(c => c.name === "usage");
    if (usage.length !== 1 || usage[0].builtin !== true) return fail("usage_command_unavailable");
    release(true);
    let toolFree = false;
    for await (const event of session) {
      if (guardedQuotaRead && event.type === "system" && event.subtype === "init") {
        if ((request && (event.session_id !== exactSession || event.model !== request.model))
          || !verifiedClaudeCodeVersions.has(event.claude_code_version)
          || event.apiKeySource !== "none" || event.permissionMode !== "dontAsk"
          || !Array.isArray(event.tools) || event.tools.length !== 0
          || !Array.isArray(event.mcp_servers) || event.mcp_servers.length !== 0) {
          return fail("unverified_tool_or_auth_isolation");
        }
        toolFree = true;
      }
      if (event.type === "assistant" && event.message?.content?.some(part => part.type === "tool_use")) {
        return fail(releasedPing ? "delivery_unknown" : "unverified_tool_or_auth_isolation");
      }
      if (event.type !== "result") continue;
      if (releasedPing) {
        if (event.subtype !== "success" || event.is_error || event.session_id !== exactSession
          || event.num_turns !== 1 || event.permission_denials?.length !== 0
          || typeof event.result !== "string" || !event.result.trim()) return fail("delivery_unknown");
        process.stdout.write(JSON.stringify({ status: "delivered", sessionId: exactSession }) + "\n");
        return;
      }
      if (guardedQuotaRead && !toolFree) return fail("unverified_tool_or_auth_isolation");
      if (event.subtype !== "success" || event.num_turns !== 0 || (!request?.sessionId && event.total_cost_usd !== 0)
        || event.usage?.input_tokens !== 0 || event.usage?.output_tokens !== 0
        || typeof event.result !== "string" || event.result.length > 64_000) return fail("usage_not_read_only");
      // Drop local session analytics, which can include paths and content.
      const windows = event.result.split(/\r?\n/).filter(line =>
        line.startsWith("Current session:") || line.startsWith("Current week (all models):"));
      if (!windows.length || windows.length > 2 || windows.some(line => line.length > 220)) {
        return fail("unexpected_usage_format");
      }
      if (request) {
        const reason = terminalQuota(windows);
        if (reason === "skipped_limit") {
          process.stdout.write(JSON.stringify({ status: reason }) + "\n");
          return;
        }
        if (reason || includesCreditUse(event.result) || !freshSlot(request.scheduledAt)) {
          return fail(reason ?? "blocked_preflight");
        }
        releasedPing = true;
        releasePing(true);
        continue;
      }
      process.stdout.write(JSON.stringify(usageIdentity
        ? { schema: 1, accountScope: scope, windows }
        : pingCheck
          ? { schema: 1, accountScope: scope, windows, toolFree: true }
          : { schema: 1, windows, additional_weekly: additionalWeeklyLimits(event.result) }) + "\n");
      return;
    }
    return fail(releasedPing ? "delivery_unknown" : "usage_result_missing");
  } catch {
    return fail(releasedPing ? "delivery_unknown" : controller.signal.aborted ? "timeout" : "connection_unavailable");
  } finally {
    release(false);
    releasePing(false);
    session?.close();
    clearTimeout(timer);
    if (!request) await rm(cwd, { recursive: true, force: true });
  }
}
await run();
