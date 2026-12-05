import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { healthBody } from "./health.ts";
import { Notifier } from "./notify.ts";
import type { Alert } from "./rules.ts";

const alert: Alert = { key: "k1", severity: "critical", title: "WETH feed stale", detail: "last update 4000s ago" };

function mockFetch(status = 200) {
  const calls: { url: string; body: any }[] = [];
  const fn = (async (url: string | URL, init?: RequestInit) => {
    calls.push({ url: String(url), body: JSON.parse(String(init?.body)) });
    return new Response(null, { status });
  }) as typeof fetch;
  return { calls, fn };
}

describe("Notifier", () => {
  it("posts to Telegram and Discord with the formatted alert", async () => {
    const { calls, fn } = mockFetch();
    const n = new Notifier({ telegram: { token: "T", chatId: "42" }, discordWebhook: "https://discord.test/hook", cooldownSec: 60, fetch: fn, log: () => {} }, "Anvil");
    const sent = await n.send([alert]);
    assert.equal(sent.length, 1);
    assert.equal(calls.length, 2);
    const tg = calls.find((c) => c.url.startsWith("https://api.telegram.org/botT/sendMessage"))!;
    assert.equal(tg.body.chat_id, "42");
    assert.match(tg.body.text, /\[Anvil\] CRITICAL: WETH feed stale/);
    const dc = calls.find((c) => c.url === "https://discord.test/hook")!;
    assert.match(dc.body.content, /last update 4000s ago/);
  });

  it("de-duplicates the same key within the cooldown and repeats after it", async () => {
    const { calls, fn } = mockFetch();
    let now = 1000;
    const n = new Notifier({ discordWebhook: "https://d/h", cooldownSec: 60, fetch: fn, now: () => now, log: () => {} }, "x");
    await n.send([alert]);
    assert.equal((await n.send([alert])).length, 0);
    now += 60;
    assert.equal((await n.send([alert])).length, 1);
    assert.equal(calls.length, 2);
  });

  it("counts webhook failures without throwing", async () => {
    const { fn } = mockFetch(500);
    const n = new Notifier({ discordWebhook: "https://d/h", cooldownSec: 0, fetch: fn, log: () => {} }, "x");
    await n.send([alert]);
    assert.equal(n.failures, 1);
  });

  it("only logs when no channel is configured", async () => {
    const logs: string[] = [];
    const n = new Notifier({ cooldownSec: 0, fetch: (() => assert.fail("no fetch")) as unknown as typeof fetch, log: (m) => logs.push(m) }, "x");
    await n.send([alert]);
    assert.equal(logs.length, 1);
  });
});

describe("health", () => {
  it("is 503 before the first tick and when ticks stop, 200 when fresh", () => {
    const s = { startedAt: 0, ticks: 0, alertsSent: 0, webhookFailures: 0, autoFreeze: "dry-run" };
    assert.equal(healthBody(s, 15_000, 1_000).status, 503);
    assert.equal(healthBody({ ...s, lastTickAt: 1_000 }, 15_000, 30_000).status, 200);
    assert.equal(healthBody({ ...s, lastTickAt: 1_000 }, 15_000, 62_000).status, 503);
  });
});
