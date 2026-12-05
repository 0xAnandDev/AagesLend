/** Tiny /health endpoint for uptime checks and container orchestration. */
import { createServer, type Server } from "node:http";

export interface HealthState {
  startedAt: number;
  lastTickAt?: number;
  lastBlock?: bigint;
  lastError?: string;
  ticks: number;
  alertsSent: number;
  webhookFailures: number;
  autoFreeze: string;
}

/** Healthy when the last successful tick is recent (3 poll intervals, minimum 60s). */
export function healthBody(s: HealthState, pollMs: number, nowMs = Date.now()) {
  const maxAge = Math.max(3 * pollMs, 60_000);
  const ok = s.lastTickAt !== undefined && nowMs - s.lastTickAt <= maxAge;
  return {
    status: ok ? 200 : 503,
    body: {
      ok,
      lastTickAgeMs: s.lastTickAt === undefined ? null : nowMs - s.lastTickAt,
      lastBlock: s.lastBlock?.toString() ?? null,
      lastError: s.lastError ?? null,
      ticks: s.ticks,
      alertsSent: s.alertsSent,
      webhookFailures: s.webhookFailures,
      autoFreeze: s.autoFreeze,
      uptimeSec: Math.floor((nowMs - s.startedAt) / 1000),
    },
  };
}

export function startHealthServer(port: number, state: HealthState, pollMs: number): Server {
  const server = createServer((req, res) => {
    if (req.url !== "/health") {
      res.writeHead(404).end();
      return;
    }
    const { status, body } = healthBody(state, pollMs);
    res.writeHead(status, { "content-type": "application/json" }).end(JSON.stringify(body));
  });
  server.listen(port);
  return server;
}
