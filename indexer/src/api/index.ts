import { Hono } from "hono";
import { cors } from "hono/cors";
import { db, publicClients } from "ponder:api";
import schema from "ponder:schema";
import { and, desc, eq, graphql, replaceBigInts } from "ponder";

const { activity, borrower, marketSnapshot } = schema;

const app = new Hono();

app.use("*", cors());

// Full GraphQL API (with a playground at /graphql).
app.use("/graphql", graphql({ db, schema }));

/** GET /activity?user=0x..&chainId=31337&limit=50 : newest pool events first. */
app.get("/activity", async (c) => {
  const user = c.req.query("user")?.toLowerCase() as `0x${string}` | undefined;
  const chainId = c.req.query("chainId");
  const limit = Math.min(Number(c.req.query("limit") ?? 50), 200);
  const filters = [user ? eq(activity.user, user) : undefined, chainId ? eq(activity.chainId, Number(chainId)) : undefined].filter(
    (f) => f !== undefined,
  );
  const rows = await db
    .select()
    .from(activity)
    .where(filters.length ? and(...filters) : undefined)
    .orderBy(desc(activity.blockNumber), desc(activity.id))
    .limit(limit);
  return c.json(replaceBigInts(rows, (v) => v.toString()));
});

/** GET /borrowers : every address that has borrowed (the keeper re-checks each on-chain). */
app.get("/borrowers", async (c) => {
  const rows = await db.select().from(borrower).orderBy(desc(borrower.lastActivity));
  return c.json(replaceBigInts(rows, (v) => v.toString()));
});

/** GET /markets/:asset/history?limit=200 : rate and utilization snapshots for one market, newest first. */
app.get("/markets/:asset/history", async (c) => {
  const asset = c.req.param("asset").toLowerCase() as `0x${string}`;
  const limit = Math.min(Number(c.req.query("limit") ?? 200), 1000);
  const rows = await db
    .select()
    .from(marketSnapshot)
    .where(eq(marketSnapshot.asset, asset))
    .orderBy(desc(marketSnapshot.blockNumber))
    .limit(limit);
  return c.json(replaceBigInts(rows, (v) => v.toString()));
});

/**
 * GET /healthz : indexing lag against the chain head. 200 when the indexed block is within
 * HEALTH_MAX_LAG_BLOCKS of the head, 503 otherwise (Ponder's own /health only says the process is up,
 * and /ready only that the historical backfill finished).
 */
app.get("/healthz", async (c) => {
  const maxLag = BigInt(process.env.HEALTH_MAX_LAG_BLOCKS ?? 100);
  const chainName = process.env.PONDER_CHAIN ?? "anvil";
  const client = (publicClients as Record<string, { getBlockNumber: () => Promise<bigint> }>)[chainName];
  try {
    const port = process.env.PORT ?? "42069";
    const [head, status] = await Promise.all([
      client!.getBlockNumber(),
      fetch(`http://127.0.0.1:${port}/status`, { signal: AbortSignal.timeout(3_000) }).then(
        (r) => r.json() as Promise<Record<string, { block: { number: number } }>>,
      ),
    ]);
    const indexed = BigInt(status[chainName]?.block.number ?? 0);
    const lag = head > indexed ? head - indexed : 0n;
    const ok = lag <= maxLag;
    return c.json(
      { ok, chain: chainName, head: head.toString(), indexed: indexed.toString(), lagBlocks: lag.toString(), database: process.env.DATABASE_URL ? "postgres" : "pglite" },
      ok ? 200 : 503,
    );
  } catch (err) {
    return c.json({ ok: false, error: (err as Error).message.split("\n")[0] }, 503);
  }
});

export default app;
