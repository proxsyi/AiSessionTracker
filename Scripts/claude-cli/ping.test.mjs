import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { chmod, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";
import test from "node:test";

const model = "claude-sonnet-5-20261203";
const fakeSource = `
import { existsSync, readFileSync, appendFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
export async function getSessionInfo(id, { dir }) {
  const record = join(dir, "session");
  return existsSync(record) && readFileSync(record, "utf8") === id ? { id } : null;
}
export function query({ prompt, options }) {
  if (options.env.CLAUDE_CONFIG_DIR && options.env.HOME !== options.env.CLAUDE_CONFIG_DIR) {
    throw Error("the isolated profile home must match CLAUDE_CONFIG_DIR");
  }
  if (options.env.CLAUDE_CODE_DISABLE_FAST_MODE !== "1" || options.settings.fastMode !== false) {
    throw Error("fast mode must be disabled");
  }
  const scenario = process.env.SDK_SCENARIO;
  function assertProbe(ok) { if (!ok) throw Error("unsafe usage control request"); }
  const sessionID = options.resume ?? options.sessionId;
  const input = prompt[Symbol.asyncIterator]();
  return {
    accountInfo: async () => ({
      apiProvider: "firstParty", subscriptionType: "Claude Pro",
      email: scenario === "wrong-account" ? "other@example.com"
        : options.env.CLAUDE_CONFIG_DIR?.endsWith("/account-a") ? "account-a@example.com"
          : options.env.CLAUDE_CONFIG_DIR?.endsWith("/account-b") ? "account-b@example.com"
            : "fixture@example.com"
    }),
    initializationResult: async () => ({ settings_applied: true }),
    mcpServerStatus: async () => [],
    usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET: async ({skipBehaviors}) => {
      assertProbe(skipBehaviors === true);
      return {
        session: { total_cost_usd: scenario === "charged-read" ? 1 : 0, total_api_duration_ms: 0, model_usage: {} },
        subscription_type: "pro", rate_limits_available: true, behaviors: null,
        rate_limits: {
          five_hour: { utilization: scenario === "invalid-window" ? 101 : 0, resets_at: "2026-12-23T21:00:00Z" },
          seven_day: { utilization: 25, resets_at: null },
          seven_day_sonnet: { utilization: 17, resets_at: null },
        }
      };
    },
    supportedCommands: async () => [{ name: "usage", builtin: true }],
    supportedModels: async () => [{ value: options.model, supportedEffortLevels: ["low"] }],
    close() {},
    async *[Symbol.asyncIterator]() {
      if ((await input.next()).value.message.content !== "/usage") throw Error("invalid probe");
      yield { type: "system", subtype: "init", session_id: sessionID, model: options.model,
        claude_code_version: scenario === "unknown-version" ? "2.1.358" : scenario === "latest-version" ? "2.1.357" : "2.1.346", apiKeySource: "none", permissionMode: "dontAsk",
        tools: scenario === "tool-leak" ? ["Unexpected"] : [], mcp_servers: [] };
      const week = scenario === "exhausted" ? 100 : 25;
      const credits = scenario === "credits-on" ? "\\nUsage credits: enabled" : "";
      const extras = "\\nCurrent week (Sonnet only): 17% used · fixture secret /private/path"
        + "\\nCurrent week (Opus): 102% used\\nCurrent week (unrecognized): 20% used";
      yield { type: "result", subtype: "success", num_turns: 0, total_cost_usd: 0,
        usage: { input_tokens: 0, output_tokens: 0 },
        result: "Current session: 0% used\\nCurrent week (all models): " + week + "% used" + credits + extras };
      const ping = await input.next();
      if (ping.done || ping.value.message.content !== (options.resume ? "Reply with READY." : 'Reply only "OK"')) throw Error("invalid ping");
      appendFileSync(join(options.cwd, "attempts"), (options.resume ? "resume" : "first") + "\\n");
      writeFileSync(join(options.cwd, "session"), sessionID);
      yield { type: "result", subtype: "success", is_error: false, num_turns: 1, result: "OK",
        permission_denials: [], session_id: sessionID };
    }
  };
}
`;

test("two distinct slots use one exact chat and denied scenarios send nothing", async () => {
  const projectRoot = fileURLToPath(new URL("../../", import.meta.url));
  const root = join(projectRoot, ".build", "test-fixtures", `claude-ping-unit-${randomUUID()}`);
  await mkdir(root, { recursive: true, mode: 0o700 });
  try {
    const bridge = join(root, "read.mjs");
    const workspace = join(root, "work");
    const cli = join(root, "claude");
    await mkdir(workspace, { mode: 0o700 });
    await writeFile(cli, "", { mode: 0o700 });
    await chmod(cli, 0o700);
    const source = await readFile(new URL("./read.mjs", import.meta.url), "utf8");
    await writeFile(bridge, source.replace("@anthropic-ai/claude-agent-sdk", "./fixture.mjs"));
    await writeFile(join(root, "fixture.mjs"), fakeSource);
    const hex = createHash("sha256").update("session-pinger.claude.account.v1\0fixture@example.com").digest("hex");
    const accountScope = [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16),
      hex.slice(16, 20), hex.slice(20, 32)].join("-");
    const usage = spawnSync(process.execPath, [bridge, "usage", cli], { encoding: "utf8", timeout: 4000 });
    assert.equal(usage.status, 0, usage.stdout);
    assert.deepEqual(JSON.parse(usage.stdout).additional_weekly, [{ family: "sonnet", used_percent: 17 }]);
    assert.ok(!usage.stdout.includes("/private/path"));
    const proof = spawnSync(process.execPath, [bridge, "ping-check", cli], { encoding: "utf8", timeout: 4000 });
    assert.equal(proof.status, 0, proof.stdout);
    assert.ok(!Object.hasOwn(JSON.parse(proof.stdout), "additional_weekly"));
    assert.equal(JSON.parse(proof.stdout).windows.length, 2);
    const profiles = [
      [join(root, "account-a"), "account-a@example.com"],
      [join(root, "account-b"), "account-b@example.com"]
    ];
    await Promise.all(profiles.map(([directory]) => mkdir(directory, { mode: 0o700 })));
    for (const [directory, email] of profiles) {
      const isolatedProof = spawnSync(process.execPath, [bridge, "ping-check", cli], {
        env: { ...process.env, CLAUDE_CONFIG_DIR: directory, HOME: directory }, encoding: "utf8", timeout: 4000
      });
      assert.equal(isolatedProof.status, 0, isolatedProof.stdout);
      const hash = createHash("sha256").update("session-pinger.claude.account.v1\0").update(email).digest("hex");
      const expected = [hash.slice(0, 8), hash.slice(8, 12), hash.slice(12, 16), hash.slice(16, 20), hash.slice(20, 32)].join("-");
      const identityUsage = spawnSync(process.execPath, [bridge, "usage-identity", cli], {
        env: { ...process.env, CLAUDE_CONFIG_DIR: directory, HOME: directory }, encoding: "utf8", timeout: 4000
      });
      assert.equal(identityUsage.status, 0, identityUsage.stdout);
      const identityResult = JSON.parse(identityUsage.stdout);
      assert.equal(identityResult.accountScope, expected);
      assert.equal(identityResult.windows.length, 2);
      assert.equal(Object.hasOwn(identityResult, "toolFree"), false);
      assert.equal(JSON.parse(isolatedProof.stdout).accountScope, expected);
    }
    assert.notEqual(
      JSON.parse(spawnSync(process.execPath, [bridge, "ping-check", cli], {
        env: { ...process.env, CLAUDE_CONFIG_DIR: profiles[0][0], HOME: profiles[0][0] }, encoding: "utf8", timeout: 4000
      }).stdout).accountScope,
      JSON.parse(spawnSync(process.execPath, [bridge, "ping-check", cli], {
        env: { ...process.env, CLAUDE_CONFIG_DIR: profiles[1][0], HOME: profiles[1][0] }, encoding: "utf8", timeout: 4000
      }).stdout).accountScope
    );
    const run = (scenario, sessionId = null, fields = {}) => {
      const result = spawnSync(process.execPath, [bridge, "ping-send", cli], {
        input: JSON.stringify({ accountScope, model, effort: "low", workspace, sessionId,
          creditsOffConfirmed: true, scheduledAt: Math.floor(Date.now() / 1000), ...fields }),
        env: { ...process.env, SDK_SCENARIO: scenario }, encoding: "utf8", timeout: 4000
      });
      assert.ok(result.stdout, result.stderr);
      return JSON.parse(result.stdout);
    };
    assert.equal(run("normal", null, { creditsOffConfirmed: false }).error, "invalid_request");
    assert.equal(run("wrong-account").error, "blocked_account");
    assert.equal(run("tool-leak").error, "unverified_tool_or_auth_isolation");
    assert.equal(run("unknown-version").error, "unverified_tool_or_auth_isolation");
    for (const scenario of ["latest-version", "unknown-version", "charged-read", "invalid-window"]) {
      const proof = spawnSync(process.execPath, [bridge, "usage-identity", cli], {
        env: { ...process.env, SDK_SCENARIO: scenario }, encoding: "utf8", timeout: 4000
      });
      const result = JSON.parse(proof.stdout);
      if (scenario === "charged-read" || scenario === "invalid-window") {
        assert.equal(proof.status, 1);
        assert.equal(result.error, scenario === "charged-read" ? "usage_not_read_only" : "unexpected_usage_format");
      } else {
        assert.equal(proof.status, 0, proof.stdout);
        assert.equal(result.accountScope, accountScope);
        assert.deepEqual(result.windows, ["Current session: 0% used · resets Dec 23 at 9:00pm (UTC)", "Current week (all models): 25% used"]);
      }
    }
    assert.equal(run("credits-on").error, "blocked_preflight");
    assert.equal(run("exhausted").status, "skipped_limit");
    assert.equal(run("normal", "dadd9d3a-ffbb-4cc9-8259-1104dd89aaf2").error, "blocked_session");
    for (const message of ["/help", "hello\n/usage", "", "x".repeat(513)]) {
      assert.equal(run("normal", null, { message }).error, "invalid_request");
    }
    const first = run("normal");
    assert.equal(first.status, "delivered");
    const second = run("normal", first.sessionId, { scheduledAt: Math.floor(Date.now() / 1000) - 1, message: " Reply with READY. " });
    assert.deepEqual(second, first);
    assert.equal(await readFile(join(workspace, "attempts"), "utf8"), "first\nresume\n");
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

async function previewCase(scenario) {
  const projectRoot = fileURLToPath(new URL("../../", import.meta.url));
  const root = join(projectRoot, ".build", "test-fixtures", `claude-preview-ping-${randomUUID()}`);
  await mkdir(root, { recursive: true, mode: 0o700 });
  try {
    const bridge = join(root, "read.mjs");
    const workspace = join(root, "work");
    const profile = join(root, "account-a");
    const cli = join(root, "claude");
    await Promise.all([mkdir(workspace, { mode: 0o700 }), mkdir(profile, { mode: 0o700 })]);
    await writeFile(cli, "", { mode: 0o700 });
    await writeFile(bridge, (await readFile(new URL("./read.mjs", import.meta.url), "utf8"))
      .replace("@anthropic-ai/claude-agent-sdk", "./fixture.mjs"));
    await writeFile(join(root, "fixture.mjs"), fakeSource);
    const hex = createHash("sha256").update("session-pinger.claude.account.v1\0account-a@example.com").digest("hex");
    const accountScope = [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16),
      hex.slice(16, 20), hex.slice(20, 32)].join("-");
    const result = spawnSync(process.execPath, [bridge, "ping-send-profile", cli], {
      input: JSON.stringify({ accountScope, model, effort: "low", workspace, scheduledAt: Math.floor(Date.now() / 1000) }),
      env: { ...process.env, HOME: profile, CLAUDE_CONFIG_DIR: profile, SDK_SCENARIO: scenario },
      encoding: "utf8", timeout: 4000
    });
    return JSON.parse(result.stdout).status ?? JSON.parse(result.stdout).error;
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}

test("preview ping succeeds without a manual billing attestation", async () => {
  assert.equal(await previewCase("normal"), "delivered");
});

test("preview ping still blocks reported paid credits", async () => {
  assert.equal(await previewCase("credits-on"), "blocked_preflight");
});
