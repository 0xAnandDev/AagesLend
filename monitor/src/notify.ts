/** Delivers alerts to Telegram and/or Discord webhooks, with per-key cooldown so an ongoing problem doesn't spam. */
import type { Alert } from "./rules.ts";

export interface NotifierOptions {
  telegram?: { token: string; chatId: string };
  discordWebhook?: string;
  cooldownSec: number;
  /** Injected for tests. */
  fetch?: typeof fetch;
  now?: () => number;
  log?: (msg: string) => void;
}

const ICON = { info: "ℹ️", warning: "⚠️", critical: "🚨" } as const;

export const formatAlert = (a: Alert, chain: string) => `${ICON[a.severity]} [${chain}] ${a.severity.toUpperCase()}: ${a.title}\n${a.detail}`;

export class Notifier {
  private readonly lastSent = new Map<string, number>();
  private readonly fetchFn: typeof fetch;
  private readonly now: () => number;
  private readonly log: (msg: string) => void;
  failures = 0;

  constructor(private readonly opts: NotifierOptions, private readonly chain: string) {
    this.fetchFn = opts.fetch ?? fetch;
    this.now = opts.now ?? (() => Math.floor(Date.now() / 1000));
    this.log = opts.log ?? ((m) => console.log(m));
  }

  /** Sends alerts not sent within the cooldown. Returns the alerts actually sent. */
  async send(alerts: Alert[]): Promise<Alert[]> {
    const now = this.now();
    const fresh = alerts.filter((a) => {
      const last = this.lastSent.get(a.key);
      return last === undefined || now - last >= this.opts.cooldownSec;
    });
    for (const a of fresh) {
      this.lastSent.set(a.key, now);
      const text = formatAlert(a, this.chain);
      this.log(text.replace("\n", " | "));
      await Promise.all([this.telegram(text), this.discord(text)]);
    }
    return fresh;
  }

  private async post(url: string, body: unknown, label: string) {
    try {
      const res = await this.fetchFn(url, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(body),
        signal: AbortSignal.timeout(5_000),
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
    } catch (err) {
      this.failures++;
      this.log(`${label} webhook failed: ${(err as Error).message}`);
    }
  }

  private async telegram(text: string) {
    const t = this.opts.telegram;
    if (!t) return;
    await this.post(`https://api.telegram.org/bot${t.token}/sendMessage`, { chat_id: t.chatId, text, disable_web_page_preview: true }, "Telegram");
  }

  private async discord(text: string) {
    if (!this.opts.discordWebhook) return;
    await this.post(this.opts.discordWebhook, { content: text.slice(0, 2000) }, "Discord");
  }
}
