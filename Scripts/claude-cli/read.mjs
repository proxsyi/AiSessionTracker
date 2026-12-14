// Narrow metadata bridge. No inference commands are accepted by this entry point.
import { query } from "@anthropic-ai/claude-agent-sdk";
import { access, mkdtemp, rm } from "node:fs/promises";
import { constants } from "node:fs";
import { homedir, tmpdir, userInfo } from "node:os";
import { isAbsolute, join, basename } from "node:path";

const [mode, executable, ...extra] = process.argv.slice(2);
const allowedModes = new Set(["usage", "models"]);
const personalPlans = new Set(["Claude Pro", "Claude Max", "Claude Ultra"]);
const fail = (code) => { process.stdout.write(JSON.stringify({ error: code }) + "\n"); process.exitCode = 1; };

async function run() {
  if (!allowedModes.has(mode) || !executable || !isAbsolute(executable)
      || basename(executable) !== "claude" || extra.length) return fail("invalid_request");
  try { await access(executable, constants.X_OK); } catch { return fail("cli_missing"); }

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
      settings: { disableAllHooks: true }, settingsDelivery: "initialize",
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
    const commands = await session.supportedCommands();
    const usage = commands.filter(c => c.name === "usage");
    if (usage.length !== 1 || usage[0].builtin !== true) return fail("usage_command_unavailable");
    release(true);
    for await (const event of session) {
      if (event.type !== "result") continue;
      if (event.subtype !== "success" || event.num_turns !== 0 || event.total_cost_usd !== 0
        || event.usage?.input_tokens !== 0 || event.usage?.output_tokens !== 0
        || typeof event.result !== "string" || event.result.length > 64_000) return fail("usage_not_read_only");
      // Drop local session analytics, which can include paths and content.
      const windows = event.result.split(/\r?\n/).filter(line =>
        line.startsWith("Current session:") || line.startsWith("Current week (all models):"));
      if (!windows.length || windows.length > 2 || windows.some(line => line.length > 220)) {
        return fail("unexpected_usage_format");
      }
      process.stdout.write(JSON.stringify({ schema: 1, windows }) + "\n");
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
