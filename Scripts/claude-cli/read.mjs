// Narrow metadata bridge. No inference commands are accepted by this entry point.
import { query } from "@anthropic-ai/claude-agent-sdk";
import { access, lstat, mkdtemp, rm } from "node:fs/promises";
import { createHash } from "node:crypto";
import { constants } from "node:fs";
import { homedir, tmpdir, userInfo } from "node:os";
import { isAbsolute, join, basename } from "node:path";

const [mode, executable, ...extra] = process.argv.slice(2);
const allowedModes = new Set(["usage", "models", "ping-check"]);
const pingCheck = mode === "ping-check";
const verifiedClaudeCode = "2.1.346";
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

async function run() {
  if (!allowedModes.has(mode) || !executable || !isAbsolute(executable)
      || basename(executable) !== "claude" || extra.length) return fail("invalid_request");
  try { await access(executable, constants.X_OK); } catch { return fail("cli_missing"); }
  if (pingCheck && await managedConfigPresent()) return fail("managed_configuration");

  const cwd = await mkdtemp(join(tmpdir(), "session-tracker-claude-"));
  const controller = new AbortController();
  let release;
  const latch = new Promise(resolve => { release = resolve; });
  const input = async function* () {
    if (await latch) yield {
      type: "user", message: { role: "user", content: "/usage" },
      session_id: "", parent_tool_use_id: null,
    };
  };
  const timer = setTimeout(() => { release(false); controller.abort(); }, 15000);
  let session;
  try {
    // Do not inherit auth/API keys, gateways, hooks, plugins, or project tools.
    session = query({ prompt: input(), options: {
      pathToClaudeCodeExecutable: executable, cwd, settingSources: [],
      env: { HOME: homedir(), USER: userInfo().username, PATH: "/usr/bin:/bin:/opt/homebrew/bin", TERM: "dumb" },
      persistSession: false, tools: [], skills: [], strictMcpConfig: true, mcpServers: {},
      settings: pingCheck ? { disableAllHooks: true, disableClaudeAiConnectors: true } : { disableAllHooks: true },
      settingsDelivery: "initialize",
      ...(pingCheck ? {
        maxTurns: 1,
        permissionMode: "dontAsk",
        canUseTool: async () => ({ behavior: "deny", message: "Tools are disabled for this check." }),
        systemPrompt: "This session is only for a short subscription ping. Never take actions.",
      } : {}),
      abortController: controller,
    }});
    const account = await session.accountInfo();
    if (account.apiProvider !== "firstParty" || !personalPlans.has(account.subscriptionType)) {
      return fail("subscription_sign_in_required");
    }
    if (mode === "models") {
      const models = await session.supportedModels();
      const clean = models.filter(m => typeof m.value === "string"
        && /^[a-zA-Z0-9_.:-]{1,110}$/.test(m.value)
        && typeof m.displayName === "string" && m.displayName.length <= 120);
      if (!clean.length || clean.length > 256) return fail("unexpected_catalog");
      process.stdout.write(JSON.stringify({ schema: 1, models: clean.map(m => ({
        choice: m.value, name: m.displayName, id: m.resolvedModel ?? null,
        effort: m.supportedEffortLevels ?? [],
      })) }) + "\n");
      return;
    }

    // A non-existent slash command can become a prompt. Only dispatch an
    // explicitly advertised built-in on this exact, isolated connection.
    const scope = pingCheck ? privateScope(account) : null;
    if (pingCheck && (!scope || (await session.initializationResult()).settings_applied !== true)) {
      return fail("unverified_initialization");
    }
    const commands = await session.supportedCommands();
    const usage = commands.filter(c => c.name === "usage");
    if (usage.length !== 1 || usage[0].builtin !== true) return fail("usage_command_unavailable");
    release(true);
    let toolFree = false;
    for await (const event of session) {
      if (pingCheck && event.type === "system" && event.subtype === "init") {
        if (toolFree || event.claude_code_version !== verifiedClaudeCode
          || event.apiKeySource !== "none" || event.permissionMode !== "dontAsk"
          || !Array.isArray(event.tools) || event.tools.length !== 0
          || !Array.isArray(event.mcp_servers) || event.mcp_servers.length !== 0) {
          return fail("unverified_tool_or_auth_isolation");
        }
        toolFree = true;
      }
      if (event.type !== "result") continue;
      if (pingCheck && !toolFree) return fail("unverified_tool_or_auth_isolation");
      if (event.subtype !== "success" || event.num_turns !== 0 || event.total_cost_usd !== 0
        || event.usage?.input_tokens !== 0 || event.usage?.output_tokens !== 0
        || typeof event.result !== "string" || event.result.length > 64_000) return fail("usage_not_read_only");
      // Drop local session analytics, which can include paths and content.
      const windows = event.result.split(/\r?\n/).filter(line =>
        line.startsWith("Current session:") || line.startsWith("Current week (all models):"));
      if (!windows.length || windows.length > 2 || windows.some(line => line.length > 220)) {
        return fail("unexpected_usage_format");
      }
      process.stdout.write(JSON.stringify(pingCheck
        ? { schema: 1, accountScope: scope, windows, toolFree: true }
        : { schema: 1, windows }) + "\n");
      return;
    }
    return fail("usage_result_missing");
  } catch {
    return fail(controller.signal.aborted ? "timeout" : "connection_unavailable");
  } finally {
    release(false);
    session?.close();
    clearTimeout(timer);
    await rm(cwd, { recursive: true, force: true });
  }
}
await run();
