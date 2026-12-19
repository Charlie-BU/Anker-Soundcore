import { Hono } from "hono";
import { timingSafeEqual, createHash, createHmac, randomBytes, randomUUID } from "node:crypto";
import { open, stat, unlink } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

// ── Pure helpers (exported for unit tests) ──────────────────────────────────

export const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const ALLOWED_AUDIO_EXTS = new Set(["ogg", "opus", "m4a", "mp3", "mp4", "aac", "wav", "caf"]);
export const FEISHU_SIMPLE_UPLOAD_LIMIT = 20 * 1024 * 1024;
export const FEISHU_MAX_UPLOAD_BYTES = 512 * 1024 * 1024;
export const FEISHU_MEDIA_DOWNLOAD_LIMIT = 1536 * 1024 * 1024;

export function parseFeishuDurationMs(raw: unknown): number {
  const num = Number(raw);
  if (!Number.isFinite(num) || num <= 0) return 0;
  return Math.round(num);
}

export function isDefaultRecordingTitle(title: string): boolean {
  const t = title.trim();
  if (!t) return true;
  return (
    /^20\d{2}-\d{2}-\d{2}(\s+\d{2}:\d{2}(:\d{2})?)?$/.test(t) ||
    /^实时录音(\s+\d{2}:\d{2})?$/.test(t) ||
    /^录音\s+\d+$/.test(t) ||
    /^飞书妙记\s+[A-Za-z0-9_-]+$/.test(t)
  );
}

export function escapeHtml(input: string): string {
  return input
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export function sanitizeSpeakerAliases(
  base: Record<string, string>,
  patch: Record<string, unknown>
): Record<string, string> {
  const out: Record<string, string> = { ...base };
  for (const [k, rawVal] of Object.entries(patch)) {
    const key = k.trim();
    if (!key) continue;
    if (rawVal === null || rawVal === "") {
      delete out[key];
    } else if (typeof rawVal === "string" && rawVal.trim()) {
      out[key] = rawVal.trim().slice(0, 64);
    }
  }
  return out;
}

export function isValidRecordingS3Key(recordingId: string, key: string): boolean {
  const re = new RegExp(`^recordings/${recordingId}/audio(?:-64k)?\\.(ogg|opus|m4a|mp3|mp4|aac|wav|caf)$`, "i");
  return re.test(key);
}

export function sha256Hex(input: string): string {
  return createHash("sha256").update(input, "utf8").digest("hex");
}

export function audioMimeTypeForKey(key: string): string {
  const ext = key.split(".").pop()?.toLowerCase() || "";
  switch (ext) {
    case "m4a":
      return "audio/mp4";
    case "mp4":
      return "video/mp4";
    case "mp3":
      return "audio/mpeg";
    case "aac":
      return "audio/aac";
    case "wav":
      return "audio/wav";
    case "caf":
      return "audio/x-caf";
    default:
      return "audio/ogg";
  }
}

export function signMediaToken(
  params: { id: string; method: "GET" | "PUT"; key: string; exp: number },
  secret: string
): string {
  const canonical = `${params.method}\n${params.id.toLowerCase()}\n${params.key}\n${params.exp}`;
  return createHmac("sha256", secret).update(canonical, "utf8").digest("hex");
}

export function verifyMediaToken(
  params: { id: string; method: "GET" | "PUT"; key: string; exp: number; sig: string; nowSec?: number },
  secret: string
): boolean {
  if (!secret || !UUID_RE.test(params.id) || !isValidRecordingS3Key(params.id, params.key)) {
    return false;
  }
  const nowSec = params.nowSec ?? Math.floor(Date.now() / 1000);
  if (!Number.isInteger(params.exp) || params.exp <= nowSec) {
    return false;
  }
  const expected = signMediaToken(params, secret);
  return safeEqualStrings(params.sig, expected);
}

export function buildSignedMediaUrl(
  origin: string,
  id: string,
  method: "GET" | "PUT",
  key: string,
  ttlSeconds: number,
  secret: string
): string {
  const cleanOrigin = origin.replace(/\/+$/, "");
  const exp = Math.floor(Date.now() / 1000) + ttlSeconds;
  const sig = signMediaToken({ id, method, key, exp }, secret);
  return `${cleanOrigin}/media/${encodeURIComponent(id.toLowerCase())}?key=${encodeURIComponent(key)}&exp=${exp}&sig=${sig}`;
}

const fallbackBootMediaSecret = randomBytes(32).toString("hex");
function getMediaSigningSecret(): string {
  return (
    Bun.env.MEDIA_SIGNING_SECRET?.trim() ||
    Bun.env.S3_SECRET_ACCESS_KEY?.trim() ||
    Bun.env.DATABASE_URL?.trim() ||
    fallbackBootMediaSecret
  );
}

export function safeEqualStrings(a: string, b: string): boolean {
  const bufA = Buffer.from(a, "utf8");
  const bufB = Buffer.from(b, "utf8");
  if (bufA.length !== bufB.length || bufA.length === 0) return false;
  return timingSafeEqual(bufA, bufB);
}

export function buildVhostEndpoint(endpoint: string, bucket: string): string {
  const u = new URL(endpoint);
  if (!u.hostname.startsWith(`${bucket}.`)) {
    u.hostname = `${bucket}.${u.hostname}`;
  }
  return u.origin;
}

export function generateInviteCode(length = 8): string {
  const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  const bytes = randomBytes(length);
  let out = "";
  for (let i = 0; i < length; i++) {
    out += alphabet[bytes[i]! % alphabet.length];
  }
  return out;
}

export function extractMinuteToken(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  try {
    if (trimmed.startsWith("http://") || trimmed.startsWith("https://")) {
      const u = new URL(trimmed);
      const parts = u.pathname.split("/").filter(Boolean);
      const idx = parts.indexOf("minutes");
      const candidate = idx >= 0 ? parts[idx + 1] : parts[parts.length - 1];
      return candidate && /^[A-Za-z0-9_-]{8,64}$/.test(candidate) ? candidate : null;
    }
  } catch {
    return null;
  }
  return /^[A-Za-z0-9_-]{8,64}$/.test(trimmed) ? trimmed : null;
}

export interface TranscriptSegment {
  startMs: number;
  endMs: number;
  speaker?: string;
  text: string;
}

export function parseFeishuTranscriptText(raw: string): {
  fullText: string;
  segments: TranscriptSegment[];
} {
  const lines = raw.replace(/\r\n/g, "\n").split("\n");
  const segments: TranscriptSegment[] = [];
  // Matches Feishu transcript header: "张三 00:01:23.450" or "说话人 1 01:23"
  const headerRe = /^(.+?)\s+(\d{1,2}):(\d{2})(?::(\d{2}))?(?:\.(\d{1,3}))?\s*$/;
  let currentSpeaker: string | undefined;
  let currentStartMs = 0;
  let currentLines: string[] = [];

  const flush = (nextStartMs?: number) => {
    const text = currentLines.join("\n").trim();
    if (text) {
      segments.push({
        startMs: currentStartMs,
        endMs: nextStartMs && nextStartMs > currentStartMs ? nextStartMs : currentStartMs + 3000,
        speaker: currentSpeaker,
        text,
      });
    }
    currentLines = [];
  };

  for (const line of lines) {
    const m = headerRe.exec(line.trim());
    if (m) {
      const hasHours = m[4] !== undefined;
      const hours = hasHours ? Number(m[2]) : 0;
      const mins = hasHours ? Number(m[3]) : Number(m[2]);
      const secs = hasHours ? Number(m[4]) : Number(m[3]);
      const frac = m[5] ? Number(m[5].padEnd(3, "0")) : 0;
      const ms = ((hours * 3600 + mins * 60 + secs) * 1000) + frac;
      flush(ms);
      currentSpeaker = m[1]!.trim();
      currentStartMs = ms;
    } else if (line.trim()) {
      currentLines.push(line.trim());
    }
  }
  flush();

  if (segments.length === 0) {
    const cleaned = raw.trim();
    return { fullText: cleaned, segments: [] };
  }
  const fullText = segments
    .map((s) => (s.speaker ? `${s.speaker}：${s.text}` : s.text))
    .join("\n");
  return { fullText, segments };
}

export function mergeNumberArrays(a: unknown, b: unknown): number[] {
  const set = new Set<number>();
  for (const src of [a, b]) {
    if (Array.isArray(src)) {
      for (const v of src) {
        if (typeof v === "number" && Number.isFinite(v) && v >= 0) {
          set.add(Math.round(v));
        }
      }
    }
  }
  return [...set].sort((x, y) => x - y);
}

// ── Schema & Database connection ────────────────────────────────────────────

const SCHEMA_SQL = `
CREATE SEQUENCE IF NOT EXISTS sync_revision_seq START WITH 1 INCREMENT BY 1;

CREATE TABLE IF NOT EXISTS devices (
  serial_number TEXT PRIMARY KEY,
  ble_mac       TEXT,
  name          TEXT NOT NULL DEFAULT 'soundcore Work',
  firmware      TEXT,
  account_id    TEXT,
  binding_key   TEXT,
  revision      BIGINT NOT NULL DEFAULT nextval('sync_revision_seq'),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS devices_revision_idx ON devices (revision);

CREATE TABLE IF NOT EXISTS recordings (
  id                  UUID PRIMARY KEY,
  source              TEXT NOT NULL CHECK (source IN ('d3200', 'feishu_minutes')),
  device_sn           TEXT,
  device_file_id      BIGINT,
  feishu_minute_token TEXT UNIQUE,
  feishu_minute_url   TEXT,
  feishu_note_id      TEXT,
  title               TEXT NOT NULL,
  recorded_at         TIMESTAMPTZ NOT NULL,
  duration_ms         INTEGER NOT NULL DEFAULT 0,
  size_bytes          BIGINT NOT NULL DEFAULT 0,
  audio_s3_key        TEXT,
  audio_format        TEXT,
  highlights_ms       JSONB NOT NULL DEFAULT '[]'::jsonb,
  speaker_aliases     JSONB NOT NULL DEFAULT '{}'::jsonb,
  transcript_text     TEXT NOT NULL DEFAULT '',
  transcript_segments JSONB NOT NULL DEFAULT '[]'::jsonb,
  translations        JSONB NOT NULL DEFAULT '{}'::jsonb,
  ai_digest           JSONB,
  stt_provider        TEXT,
  source_language     TEXT,
  deleted_at          TIMESTAMPTZ,
  revision            BIGINT NOT NULL DEFAULT nextval('sync_revision_seq'),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS recordings_device_file_uidx
  ON recordings (device_sn, device_file_id)
  WHERE device_sn IS NOT NULL AND device_file_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS recordings_revision_idx ON recordings (revision);
CREATE INDEX IF NOT EXISTS recordings_recorded_at_idx ON recordings (recorded_at DESC);

CREATE TABLE IF NOT EXISTS integrations (
  provider       TEXT PRIMARY KEY,
  app_id         TEXT NOT NULL DEFAULT '',
  app_secret     TEXT NOT NULL DEFAULT '',
  user_open_id   TEXT,
  user_name      TEXT,
  access_token   TEXT NOT NULL DEFAULT '',
  refresh_token  TEXT,
  expires_at     TIMESTAMPTZ,
  scopes         TEXT,
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS client_sessions (
  id           UUID PRIMARY KEY,
  device_name  TEXT NOT NULL,
  platform     TEXT NOT NULL,
  token_hash   TEXT NOT NULL UNIQUE,
  last_seen_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS pairing_invites (
  code         TEXT PRIMARY KEY,
  created_by   UUID REFERENCES client_sessions(id) ON DELETE CASCADE,
  expires_at   TIMESTAMPTZ NOT NULL,
  consumed_at  TIMESTAMPTZ,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS oauth_states (
  state        TEXT PRIMARY KEY,
  redirect_uri TEXT NOT NULL,
  expires_at   TIMESTAMPTZ NOT NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
`;

let dbClient: InstanceType<typeof Bun.SQL> | null = null;
let schemaReady: Promise<void> | null = null;

async function getDb(): Promise<InstanceType<typeof Bun.SQL>> {
  const url = Bun.env.DATABASE_URL;
  if (!url) throw new Error("DATABASE_URL is not configured");
  if (!dbClient) {
    const disableTls = /[?&]sslmode=disable\b/i.test(url);
    const isRailwayInternal = url.includes(".railway.internal") || url.includes("railway");
    dbClient = new Bun.SQL({
      url,
      tls: disableTls ? false : { rejectUnauthorized: !isRailwayInternal },
      max: 10,
    });
  }
  if (!schemaReady) {
    schemaReady = (async () => {
      await dbClient!.unsafe(SCHEMA_SQL);
      // One-time idempotent self-heal: clear legacy default `audio_format = 'ogg'` on pure Feishu Minutes without S3 audio.
      await dbClient!`
        UPDATE recordings
        SET audio_format = NULL,
            revision = nextval('sync_revision_seq'),
            updated_at = now()
        WHERE source = 'feishu_minutes'
          AND audio_s3_key IS NULL
          AND audio_format = 'ogg'
          AND deleted_at IS NULL
      `;
    })().catch((err) => {
      schemaReady = null;
      dbClient = null;
      throw err;
    });
  }
  await schemaReady;
  return dbClient;
}

export function resolvePublicOrigin(reqUrl: string, headers: { host?: string }, envDomain?: string): string {
  const cleanDomain = envDomain?.trim().replace(/^https?:\/\//, "").replace(/\/+$/, "");
  if (cleanDomain) return `https://${cleanDomain}`;
  const h = headers.host?.trim();
  if (h && !h.startsWith("localhost") && !h.startsWith("127.0.0.1") && !h.startsWith("0.0.0.0")) {
    return `https://${h}`;
  }
  const parsed = new URL(reqUrl);
  if (
    parsed.hostname === "localhost" ||
    parsed.hostname === "127.0.0.1" ||
    parsed.hostname === "0.0.0.0"
  ) {
    return parsed.origin;
  }
  return parsed.origin.replace(/^http:/, "https:");
}

function getS3(): InstanceType<typeof Bun.S3Client> | null {
  const endpoint = Bun.env.S3_ENDPOINT;
  const bucket = Bun.env.S3_BUCKET;
  const accessKeyId = Bun.env.S3_ACCESS_KEY_ID;
  const secretAccessKey = Bun.env.S3_SECRET_ACCESS_KEY;
  if (!endpoint || !bucket || !accessKeyId || !secretAccessKey) return null;
  return new Bun.S3Client({
    endpoint: buildVhostEndpoint(endpoint, bucket),
    region: Bun.env.S3_REGION || "auto",
    accessKeyId,
    secretAccessKey,
    virtualHostedStyle: true,
  });
}

function parseJsonCol<T>(val: unknown, fallback: T): T {
  if (val === null || val === undefined) return fallback;
  if (typeof val === "string") {
    try {
      return JSON.parse(val) as T;
    } catch {
      return fallback;
    }
  }
  return val as T;
}

function formatRecordingRow(r: Record<string, any>) {
  return {
    id: String(r.id),
    source: String(r.source),
    deviceSn: r.device_sn ?? null,
    deviceFileId: r.device_file_id !== null && r.device_file_id !== undefined ? Number(r.device_file_id) : null,
    feishuMinuteToken: r.feishu_minute_token ?? null,
    feishuMinuteUrl: r.feishu_minute_url ?? null,
    feishuNoteId: r.feishu_note_id ?? null,
    title: String(r.title),
    recordedAt: new Date(r.recorded_at).toISOString(),
    durationMs: Number(r.duration_ms ?? 0),
    sizeBytes: Number(r.size_bytes ?? 0),
    audioS3Key: r.audio_s3_key ?? null,
    audioFormat: r.audio_format ?? null,
    highlightsMs: parseJsonCol<number[]>(r.highlights_ms, []),
    speakerAliases: parseJsonCol<Record<string, string>>(r.speaker_aliases, {}),
    transcriptText: String(r.transcript_text ?? ""),
    transcriptSegments: parseJsonCol<TranscriptSegment[]>(r.transcript_segments, []),
    translations: parseJsonCol<Record<string, string>>(r.translations, {}),
    aiDigest: parseJsonCol<Record<string, unknown> | null>(r.ai_digest, null),
    sttProvider: r.stt_provider ?? null,
    sourceLanguage: r.source_language ?? null,
    deletedAt: r.deleted_at ? new Date(r.deleted_at).toISOString() : null,
    revision: Number(r.revision),
    updatedAt: new Date(r.updated_at).toISOString(),
  };
}

function formatDeviceRow(d: Record<string, any>) {
  return {
    serialNumber: String(d.serial_number),
    bleMac: d.ble_mac ?? null,
    name: String(d.name ?? "soundcore Work"),
    firmware: d.firmware ?? null,
    accountId: d.account_id ?? null,
    bindingKeyHex: d.binding_key ?? null,
    revision: Number(d.revision),
    updatedAt: new Date(d.updated_at).toISOString(),
  };
}

// ── Feishu OAuth & Token Refresh Mutex ──────────────────────────────────────

const FEISHU_BASE = "https://open.feishu.cn/open-apis";
export const FEISHU_SCOPES = [
  "minutes:minutes:readonly",
  "minutes:minutes.basic:read",
  "minutes:minutes.search:read",
  "minutes:minutes.artifacts:read",
  "minutes:minutes.media:export",
  "minutes:minutes.transcript:export",
  "minutes:minutes.upload:write",
  "minutes:permission:apply",
  "drive:drive",
  "offline_access",
].join(" ");

let refreshInFlight: Promise<string> | null = null;

async function getValidFeishuToken(): Promise<{ token: string; userOpenId: string | null }> {
  const sql = await getDb();
  const rows = await sql`SELECT * FROM integrations WHERE provider = 'feishu' LIMIT 1`;
  const row = rows[0];
  if (!row || !row.access_token) {
    throw new Error("FEISHU_NOT_CONNECTED");
  }
  const expiresAt = row.expires_at ? new Date(row.expires_at).getTime() : 0;
  const stillValid = expiresAt === 0 || expiresAt - Date.now() > 5 * 60 * 1000;
  if (stillValid) {
    return { token: String(row.access_token), userOpenId: row.user_open_id ?? null };
  }
  if (!row.refresh_token || !row.app_id || !row.app_secret) {
    throw new Error("FEISHU_TOKEN_EXPIRED");
  }

  if (!refreshInFlight) {
    refreshInFlight = (async () => {
      try {
        const res = await fetch(`${FEISHU_BASE}/authen/v2/oauth/token`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            grant_type: "refresh_token",
            client_id: row.app_id,
            client_secret: row.app_secret,
            refresh_token: row.refresh_token,
          }),
        });
        const data = (await res.json()) as Record<string, any>;
        if (!res.ok || !data.access_token) {
          throw new Error(`FEISHU_REFRESH_FAILED: ${data.error_description || data.msg || res.status}`);
        }
        const nextExpires = new Date(Date.now() + Number(data.expires_in || 7200) * 1000);
        const nextRefresh = data.refresh_token || row.refresh_token;
        await sql`
          UPDATE integrations
          SET access_token = ${data.access_token},
              refresh_token = ${nextRefresh},
              expires_at = ${nextExpires.toISOString()},
              scopes = COALESCE(${data.scope ?? null}, scopes),
              updated_at = now()
          WHERE provider = 'feishu'
        `;
        return String(data.access_token);
      } finally {
        refreshInFlight = null;
      }
    })();
  }
  const refreshed = await refreshInFlight;
  return { token: refreshed, userOpenId: row.user_open_id ?? null };
}

async function feishuFetch(path: string, token: string, init?: RequestInit): Promise<any> {
  const res = await fetch(`${FEISHU_BASE}${path}`, {
    ...init,
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
      ...(init?.headers || {}),
    },
  });
  const text = await res.text();
  let json: any = null;
  try {
    json = JSON.parse(text);
  } catch {
    if (!res.ok) throw new Error(`Feishu HTTP ${res.status}`);
    return text;
  }
  if (json && typeof json.code === "number" && json.code !== 0) {
    const err = new Error(json.msg || `Feishu code ${json.code}`) as Error & { feishuCode?: number };
    err.feishuCode = json.code;
    throw err;
  }
  return json?.data ?? json;
}

// ── HTTP Server (Hono) ──────────────────────────────────────────────────────

type Variables = {
  sessionId: string;
};

export const app = new Hono<{ Variables: Variables }>();

app.get("/health", async (c) => {
  try {
    const sql = await getDb();
    await sql`SELECT 1 AS ok`;
    const s3 = getS3();
    return c.json({
      ok: true,
      service: "soundbean-api",
      db: "ready",
      s3: s3 ? "ready" : "unconfigured",
      ffmpeg: Bun.which("ffmpeg") ? "ready" : "missing",
      time: new Date().toISOString(),
    });
  } catch (err: any) {
    return c.json({ ok: false, error: err?.message || "db_error" }, 503);
  }
});

// Public pairing endpoint
app.post("/v1/pair", async (c) => {
  const body = (await c.req.json().catch(() => ({}))) as Record<string, any>;
  const deviceName = String(body.deviceName || "SoundBean Client").slice(0, 80);
  const platform = body.platform === "macos" ? "macos" : "ios";
  const masterKey = typeof body.masterKey === "string" ? body.masterKey.trim() : "";
  const inviteCode = typeof body.inviteCode === "string" ? body.inviteCode.trim().toUpperCase() : "";
  const bootstrap = body.bootstrap === true;

  const sql = await getDb();
  const sessionId = randomUUID();
  const rawToken = `sb_live_${randomBytes(32).toString("hex")}`;
  const tokenHash = sha256Hex(rawToken);

  const paired = await sql.begin(async (tx: any) => {
    let authorized = false;
    const expectedMaster = Bun.env.SOUNDBEAN_MASTER_KEY?.trim() || "";
    if (masterKey && expectedMaster && safeEqualStrings(masterKey, expectedMaster)) {
      authorized = true;
    } else if (inviteCode) {
      const consumed = await tx`
        UPDATE pairing_invites
        SET consumed_at = now()
        WHERE code = ${inviteCode}
          AND consumed_at IS NULL
          AND expires_at > now()
        RETURNING code
      `;
      if (consumed.length > 0) authorized = true;
    } else if (bootstrap && !expectedMaster) {
      await tx.unsafe("LOCK TABLE client_sessions IN EXCLUSIVE MODE");
      const countRows = await tx`
        SELECT
          (SELECT count(*)::int FROM client_sessions) AS sessions_cnt,
          (SELECT count(*)::int FROM recordings) AS rec_cnt,
          (SELECT count(*)::int FROM devices) AS dev_cnt,
          (SELECT count(*)::int FROM pairing_invites) AS inv_cnt
      `;
      const r = countRows[0];
      if (
        Number(r?.sessions_cnt ?? 1) === 0 &&
        Number(r?.rec_cnt ?? 1) === 0 &&
        Number(r?.dev_cnt ?? 1) === 0 &&
        Number(r?.inv_cnt ?? 1) === 0
      ) {
        authorized = true;
      }
    }
    if (!authorized) return false;
    await tx`
      INSERT INTO client_sessions (id, device_name, platform, token_hash)
      VALUES (${sessionId}, ${deviceName}, ${platform}, ${tokenHash})
    `;
    return true;
  });

  if (!paired) {
    return c.json({ ok: false, error: "invalid_or_expired_credentials" }, 401);
  }

  return c.json({
    ok: true,
    sessionId,
    token: rawToken,
    deviceName,
    platform,
    serverTime: new Date().toISOString(),
  });
});

// Public Feishu OAuth browser callback
app.get("/v1/feishu/oauth/callback", async (c) => {
  const code = c.req.query("code") || "";
  const state = c.req.query("state") || "";
  if (!code || !state) {
    return c.html("<h3>缺少飞书授权参数，请返回 SoundBean 重试。</h3>", 400);
  }
  const sql = await getDb();
  const states = await sql`
    DELETE FROM oauth_states
    WHERE state = ${state} AND expires_at > now()
    RETURNING redirect_uri
  `;
  if (states.length === 0) {
    return c.html("<h3>授权会话已过期，请返回 SoundBean 重新发起连接。</h3>", 400);
  }
  const redirectUri = String(states[0].redirect_uri);
  const cfgRows = await sql`SELECT app_id, app_secret FROM integrations WHERE provider = 'feishu' LIMIT 1`;
  const appId = cfgRows[0]?.app_id || Bun.env.FEISHU_APP_ID || "";
  const appSecret = cfgRows[0]?.app_secret || Bun.env.FEISHU_APP_SECRET || "";
  if (!appId || !appSecret) {
    return c.html("<h3>未配置飞书 App ID / Secret。</h3>", 400);
  }

  const tokenRes = await fetch(`${FEISHU_BASE}/authen/v2/oauth/token`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      grant_type: "authorization_code",
      client_id: appId,
      client_secret: appSecret,
      code,
      redirect_uri: redirectUri,
    }),
  });
  const tokenJson = (await tokenRes.json()) as Record<string, any>;
  if (!tokenRes.ok || !tokenJson.access_token) {
    const safeErr = escapeHtml(String(tokenJson.error_description || tokenJson.msg || tokenRes.status));
    return c.html(`<h3>飞书令牌交换失败：${safeErr}</h3>`, 400);
  }

  let userOpenId: string | null = null;
  let userName: string | null = null;
  try {
    const info = await feishuFetch("/authen/v1/user_info", tokenJson.access_token);
    userOpenId = info?.open_id ?? null;
    userName = info?.name ?? null;
  } catch {}

  const expiresAt = new Date(Date.now() + Number(tokenJson.expires_in || 7200) * 1000);
  await sql`
    INSERT INTO integrations (provider, app_id, app_secret, user_open_id, user_name, access_token, refresh_token, expires_at, scopes, updated_at)
    VALUES ('feishu', ${appId}, ${appSecret}, ${userOpenId}, ${userName}, ${tokenJson.access_token}, ${tokenJson.refresh_token ?? null}, ${expiresAt.toISOString()}, ${tokenJson.scope ?? FEISHU_SCOPES}, now())
    ON CONFLICT (provider) DO UPDATE SET
      app_id = EXCLUDED.app_id,
      app_secret = EXCLUDED.app_secret,
      user_open_id = COALESCE(EXCLUDED.user_open_id, integrations.user_open_id),
      user_name = COALESCE(EXCLUDED.user_name, integrations.user_name),
      access_token = EXCLUDED.access_token,
      refresh_token = COALESCE(EXCLUDED.refresh_token, integrations.refresh_token),
      expires_at = EXCLUDED.expires_at,
      scopes = EXCLUDED.scopes,
      updated_at = now()
  `;

  const safeUser = userName ? `（${escapeHtml(String(userName))}）` : "";
  return c.html(`<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>SoundBean · 飞书已连接</title><style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:#fcfcfc;color:#1c1c1c;display:flex;align-items:center;justify-content:center;min-height:90vh;margin:0;text-align:center}a{display:inline-block;margin-top:18px;padding:12px 24px;border-radius:999px;background:#1c1c1c;color:#fff;text-decoration:none;font-weight:600}</style></head><body><div><h2>飞书妙记已连接${safeUser}</h2><p>你的 iPhone 与 Mac 现已共享飞书妙记同步权限。</p><a href="soundbean://feishu-connected">返回 SoundBean</a></div></body></html>`);
});

export async function proxySignedMediaGet(
  req: Request,
  key: string,
  upstreamUrl: string,
  fetchImpl: typeof fetch = fetch
): Promise<Response> {
  const isHead = req.method === "HEAD";
  const fwdHeaders = new Headers();
  fwdHeaders.set("Accept-Encoding", "identity");
  const range = req.headers.get("range");
  const ifRange = req.headers.get("if-range");
  if (range) fwdHeaders.set("Range", range);
  if (ifRange) fwdHeaders.set("If-Range", ifRange);

  let upstream: Response;
  try {
    upstream = await fetchImpl(upstreamUrl, {
      method: isHead ? "HEAD" : "GET",
      headers: fwdHeaders,
      signal: req.signal,
    });
  } catch (err: any) {
    if (req.signal?.aborted || err?.name === "AbortError") {
      return new Response(null, { status: 499 });
    }
    return Response.json({ ok: false, error: "media_upstream_unreachable" }, { status: 502 });
  }

  if (!upstream.ok && upstream.status !== 206 && upstream.status !== 304 && upstream.status !== 416) {
    await upstream.body?.cancel().catch(() => {});
    return Response.json(
      { ok: false, error: `media_upstream_${upstream.status}` },
      { status: upstream.status === 404 ? 404 : 502 }
    );
  }

  const outHeaders = new Headers();
  const rawType = upstream.headers.get("content-type") || "";
  outHeaders.set(
    "Content-Type",
    !rawType || rawType === "application/octet-stream" ? audioMimeTypeForKey(key) : rawType
  );
  for (const h of ["content-length", "content-range", "etag", "last-modified"]) {
    const val = upstream.headers.get(h);
    if (val) outHeaders.set(h, val);
  }
  outHeaders.set("Accept-Ranges", upstream.headers.get("accept-ranges") || "bytes");
  outHeaders.set("Cache-Control", "private, max-age=3600");

  return new Response(isHead || upstream.status === 416 ? null : upstream.body, {
    status: upstream.status,
    headers: outHeaders,
  });
}

// Same-origin HMAC-signed S3 streaming & upload gateway (bypasses slow/blocked client direct connections to *.t3.storageapi.dev)
app.on(["GET", "HEAD"], "/media/:id", async (c) => {
  const id = c.req.param("id");
  const key = c.req.query("key") || "";
  const exp = Number(c.req.query("exp") || 0);
  const sig = c.req.query("sig") || "";
  if (!verifyMediaToken({ id, method: "GET", key, exp, sig }, getMediaSigningSecret())) {
    return c.json({ ok: false, error: "invalid_or_expired_media_signature" }, 403);
  }
  const s3 = getS3();
  if (!s3) return c.json({ ok: false, error: "s3_unconfigured" }, 503);

  const isHead = c.req.method === "HEAD";
  const upstreamUrl = s3.presign(key, { method: isHead ? "HEAD" : "GET", expiresIn: 300 });
  return proxySignedMediaGet(c.req.raw, key, upstreamUrl);
});

app.put("/media/:id", async (c) => {
  const id = c.req.param("id");
  const key = c.req.query("key") || "";
  const exp = Number(c.req.query("exp") || 0);
  const sig = c.req.query("sig") || "";
  if (!verifyMediaToken({ id, method: "PUT", key, exp, sig }, getMediaSigningSecret())) {
    return c.json({ ok: false, error: "invalid_or_expired_media_signature" }, 403);
  }
  const declaredLen = Number(c.req.header("content-length") || 0);
  if (declaredLen > FEISHU_MAX_UPLOAD_BYTES) {
    return c.json({ ok: false, error: "file_too_large" }, 413);
  }
  if (!c.req.raw.body) return c.json({ ok: false, error: "empty_upload_body" }, 400);
  const s3 = getS3();
  if (!s3) return c.json({ ok: false, error: "s3_unconfigured" }, 503);

  const tmpPath = join(tmpdir(), `sb-put-${id}-${randomBytes(4).toString("hex")}.bin`);
  let fh: Awaited<ReturnType<typeof open>> | null = null;
  try {
    fh = await open(tmpPath, "w");
    const reader = c.req.raw.body.getReader();
    let total = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value && value.byteLength > 0) {
        total += value.byteLength;
        if (total > FEISHU_MAX_UPLOAD_BYTES) {
          await reader.cancel().catch(() => {});
          return c.json({ ok: false, error: "file_too_large" }, 413);
        }
        await fh.write(value);
      }
    }
    if (total <= 0) {
      return c.json({ ok: false, error: "empty_upload_body" }, 400);
    }
    await fh.close();
    fh = null;
    await s3.write(key, Bun.file(tmpPath), { type: audioMimeTypeForKey(key) });
    return c.json({ ok: true, key, sizeBytes: total });
  } finally {
    await fh?.close().catch(() => {});
    await unlink(tmpPath).catch(() => {});
  }
});

// Auth middleware for all /v1/* endpoints below
app.use("/v1/*", async (c, next) => {
  const header = c.req.header("Authorization") || "";
  const token = header.startsWith("Bearer ") ? header.slice(7).trim() : "";
  if (!token) return c.json({ ok: false, error: "unauthorized" }, 401);
  const hash = sha256Hex(token);
  const sql = await getDb();
  const rows = await sql`
    UPDATE client_sessions
    SET last_seen_at = now()
    WHERE token_hash = ${hash}
    RETURNING id
  `;
  if (rows.length === 0) return c.json({ ok: false, error: "session_revoked" }, 401);
  c.set("sessionId", String(rows[0].id));
  await next();
});

app.post("/v1/pair/invite", async (c) => {
  const sql = await getDb();
  const sessionId = c.get("sessionId");
  const code = generateInviteCode(8);
  const expiresAt = new Date(Date.now() + 10 * 60 * 1000);
  await sql`DELETE FROM pairing_invites WHERE expires_at <= now() OR consumed_at IS NOT NULL`;
  await sql`
    INSERT INTO pairing_invites (code, created_by, expires_at)
    VALUES (${code}, ${sessionId}, ${expiresAt.toISOString()})
  `;
  const origin = resolvePublicOrigin(
    c.req.url,
    { host: c.req.header("host") },
    Bun.env.PUBLIC_ORIGIN || Bun.env.RAILWAY_PUBLIC_DOMAIN
  );
  const pairUrl = `soundbean://pair?endpoint=${encodeURIComponent(origin)}&invite=${encodeURIComponent(code)}`;
  return c.json({ ok: true, code, pairUrl, endpoint: origin, expiresAt: expiresAt.toISOString() });
});

app.get("/v1/sessions", async (c) => {
  const sql = await getDb();
  const currentId = c.get("sessionId");
  const rows = await sql`
    SELECT id, device_name, platform, last_seen_at, created_at
    FROM client_sessions
    ORDER BY last_seen_at DESC
  `;
  return c.json({
    ok: true,
    currentSessionId: currentId,
    sessions: rows.map((r: any) => ({
      id: String(r.id),
      deviceName: String(r.device_name),
      platform: String(r.platform),
      isCurrent: String(r.id) === currentId,
      lastSeenAt: new Date(r.last_seen_at).toISOString(),
      createdAt: new Date(r.created_at).toISOString(),
    })),
  });
});

app.delete("/v1/sessions/:id", async (c) => {
  const id = c.req.param("id");
  if (!UUID_RE.test(id)) return c.json({ ok: false, error: "invalid_uuid" }, 400);
  if (id.toLowerCase() === c.get("sessionId").toLowerCase()) {
    return c.json({ ok: false, error: "cannot_revoke_current_session" }, 400);
  }
  const sql = await getDb();
  await sql`DELETE FROM client_sessions WHERE id = ${id}`;
  return c.json({ ok: true });
});

app.post("/v1/factory-reset", async (c) => {
  const body = (await c.req.json().catch(() => ({}))) as Record<string, any>;
  if (body.confirm !== "FACTORY_RESET") {
    return c.json({ ok: false, error: "confirmation_required" }, 400);
  }
  const sql = await getDb();
  const s3 = getS3();
  const keys = new Set<string>();
  const dbRows = await sql`SELECT audio_s3_key FROM recordings WHERE audio_s3_key IS NOT NULL`;
  for (const r of dbRows) {
    if (r?.audio_s3_key) keys.add(String(r.audio_s3_key));
  }
  if (s3) {
    let continuationToken: string | undefined;
    for (let page = 0; page < 20; page++) {
      const listed = await s3.list(continuationToken ? { maxKeys: 1000, continuationToken } : { maxKeys: 1000 }).catch(() => null);
      for (const obj of listed?.contents ?? []) {
        if (obj?.key) keys.add(String(obj.key));
      }
      if (!listed?.isTruncated || !listed?.nextContinuationToken) break;
      continuationToken = listed.nextContinuationToken;
    }
    for (const k of keys) {
      await s3.delete(k).catch(() => {});
    }
  }
  await sql.unsafe("TRUNCATE TABLE recordings, devices, integrations, client_sessions, pairing_invites, oauth_states RESTART IDENTITY CASCADE");
  await sql.unsafe("ALTER SEQUENCE sync_revision_seq RESTART WITH 1");
  feishuArchiveCooldownUntil.clear();
  return c.json({ ok: true, deletedS3Objects: keys.size });
});

// ── D3200 Devices & 0B/8B Key Vault ─────────────────────────────────────────

app.put("/v1/devices/:sn", async (c) => {
  const sn = c.req.param("sn").trim().toLowerCase();
  if (!sn || sn.length > 64) return c.json({ ok: false, error: "invalid_sn" }, 400);
  const body = (await c.req.json().catch(() => ({}))) as Record<string, any>;
  const bleMac = typeof body.bleMac === "string" ? body.bleMac.trim().toUpperCase() : null;
  const name = typeof body.name === "string" && body.name.trim() ? body.name.trim().slice(0, 80) : "soundcore Work";
  const firmware = typeof body.firmware === "string" ? body.firmware.trim().slice(0, 32) : null;
  const accountId = typeof body.accountId === "string" && body.accountId.trim() ? body.accountId.trim().slice(0, 128) : null;
  let bindingKey: string | null = null;
  if (typeof body.bindingKeyHex === "string" && body.bindingKeyHex.trim()) {
    const cleaned = body.bindingKeyHex.trim().replace(/^0x/i, "").replace(/[\s:-]/g, "").toLowerCase();
    if (!/^[0-9a-f]{64}$/.test(cleaned)) {
      return c.json({ ok: false, error: "binding_key_must_be_32_bytes_hex" }, 400);
    }
    bindingKey = cleaned;
  }

  const sql = await getDb();
  const existing = await sql`SELECT * FROM devices WHERE serial_number = ${sn} LIMIT 1`;
  if (existing.length > 0) {
    const ex = existing[0];
    const nextMac = bleMac ?? ex.ble_mac;
    const nextFw = firmware ?? ex.firmware;
    const nextAcc = accountId ?? ex.account_id;
    const nextKey = bindingKey ?? ex.binding_key;
    if (
      nextMac === ex.ble_mac &&
      name === ex.name &&
      nextFw === ex.firmware &&
      nextAcc === ex.account_id &&
      nextKey === ex.binding_key
    ) {
      return c.json({ ok: true, device: formatDeviceRow(ex) });
    }
  }
  const rows = await sql`
    INSERT INTO devices (serial_number, ble_mac, name, firmware, account_id, binding_key, revision, updated_at)
    VALUES (${sn}, ${bleMac}, ${name}, ${firmware}, ${accountId}, ${bindingKey}, nextval('sync_revision_seq'), now())
    ON CONFLICT (serial_number) DO UPDATE SET
      ble_mac = COALESCE(EXCLUDED.ble_mac, devices.ble_mac),
      name = EXCLUDED.name,
      firmware = COALESCE(EXCLUDED.firmware, devices.firmware),
      account_id = COALESCE(EXCLUDED.account_id, devices.account_id),
      binding_key = COALESCE(EXCLUDED.binding_key, devices.binding_key),
      revision = nextval('sync_revision_seq'),
      updated_at = now()
    RETURNING *
  `;
  return c.json({ ok: true, device: formatDeviceRow(rows[0]) });
});

// ── Incremental Sync ────────────────────────────────────────────────────────

app.get("/v1/sync", async (c) => {
  const since = Math.max(0, Number(c.req.query("since") || "0") || 0);
  const limit = Math.min(200, Math.max(1, Number(c.req.query("limit") || "100") || 100));
  const sql = await getDb();

  const recordings = await sql`
    SELECT * FROM recordings
    WHERE revision > ${since}
    ORDER BY revision ASC
    LIMIT ${limit + 1}
  `;
  const hasMore = recordings.length > limit;
  const page = hasMore ? recordings.slice(0, limit) : recordings;

  let nextSince = since;
  let devices: any[];
  if (hasMore) {
    nextSince = Number(page[page.length - 1].revision);
    devices = await sql`
      SELECT * FROM devices
      WHERE revision > ${since} AND revision <= ${nextSince}
      ORDER BY revision ASC
    `;
  } else {
    devices = await sql`
      SELECT * FROM devices
      WHERE revision > ${since}
      ORDER BY revision ASC
    `;
    const maxRec = page.length > 0 ? Number(page[page.length - 1].revision) : since;
    const maxDev = devices.length > 0 ? Number(devices[devices.length - 1].revision) : since;
    nextSince = Math.max(since, maxRec, maxDev);
  }
  const currentRevision = nextSince;

  const feishuRows = await sql`
    SELECT app_id, user_open_id, user_name, expires_at, scopes, (access_token <> '') AS has_token
    FROM integrations WHERE provider = 'feishu' LIMIT 1
  `;
  const f = feishuRows[0];

  return c.json({
    ok: true,
    devices: devices.map(formatDeviceRow),
    recordings: page.map(formatRecordingRow),
    feishu: {
      connected: Boolean(f?.has_token),
      appId: f?.app_id || Bun.env.FEISHU_APP_ID || null,
      userOpenId: f?.user_open_id ?? null,
      userName: f?.user_name ?? null,
      expiresAt: f?.expires_at ? new Date(f.expires_at).toISOString() : null,
      scopes: f?.scopes ?? null,
    },
    currentRevision,
    nextSince,
    hasMore,
  });
});

// ── Recordings & S3 Presigned Media ─────────────────────────────────────────

async function upsertRecording(sql: InstanceType<typeof Bun.SQL>, id: string, body: Record<string, any>) {
  const source = body.source === "feishu_minutes" ? "feishu_minutes" : "d3200";
  const deviceSn = typeof body.deviceSn === "string" && body.deviceSn.trim() ? body.deviceSn.trim().toLowerCase() : null;
  const deviceFileId = typeof body.deviceFileId === "number" && Number.isFinite(body.deviceFileId) ? Math.trunc(body.deviceFileId) : null;
  const feishuMinuteToken = typeof body.feishuMinuteToken === "string" && body.feishuMinuteToken.trim() ? body.feishuMinuteToken.trim() : null;
  const feishuMinuteUrl = typeof body.feishuMinuteUrl === "string" && body.feishuMinuteUrl.trim() ? body.feishuMinuteUrl.trim() : null;
  const feishuNoteId = typeof body.feishuNoteId === "string" && body.feishuNoteId.trim() ? body.feishuNoteId.trim() : null;
  const title = (typeof body.title === "string" && body.title.trim() ? body.title.trim() : "未命名录音").slice(0, 200);
  const recordedAt = body.recordedAt ? new Date(body.recordedAt) : new Date();
  const safeRecordedAt = Number.isNaN(recordedAt.getTime()) ? new Date() : recordedAt;
  const durationMs = Math.max(0, Math.trunc(Number(body.durationMs || 0)));
  const sizeBytes = Math.max(0, Math.trunc(Number(body.sizeBytes || 0)));
  const rawS3Key = typeof body.audioS3Key === "string" && body.audioS3Key.trim() ? body.audioS3Key.trim() : null;
  const rawFormat = typeof body.audioFormat === "string" && body.audioFormat.trim() ? body.audioFormat.trim().toLowerCase().replace(/^\./, "") : null;
  if (rawFormat && !ALLOWED_AUDIO_EXTS.has(rawFormat)) {
    throw Object.assign(new Error("unsupported_audio_ext"), { statusCode: 400 });
  }
  const audioFormat = rawFormat;
  const transcriptText = typeof body.transcriptText === "string" ? body.transcriptText : "";
  const transcriptSegments = Array.isArray(body.transcriptSegments) ? body.transcriptSegments : [];
  const speakerAliasesPatch = body.speakerAliases && typeof body.speakerAliases === "object" ? body.speakerAliases : {};
  const translations = body.translations && typeof body.translations === "object" ? body.translations : {};
  const aiDigest = body.aiDigest && typeof body.aiDigest === "object" ? body.aiDigest : null;
  const sttProvider = typeof body.sttProvider === "string" ? body.sttProvider : null;
  const sourceLanguage = typeof body.sourceLanguage === "string" ? body.sourceLanguage : null;
  const baseRevision = typeof body.baseRevision === "number" && Number.isFinite(body.baseRevision) ? body.baseRevision : null;

  return await sql.begin(async (tx: any) => {
    // Locate existing row by id, (device_sn, device_file_id), or feishu_minute_token
    let existingRows = await tx`SELECT * FROM recordings WHERE id = ${id} FOR UPDATE`;
    if (existingRows.length === 0 && deviceSn && deviceFileId !== null) {
      existingRows = await tx`
        SELECT * FROM recordings
        WHERE device_sn = ${deviceSn} AND device_file_id = ${deviceFileId}
        FOR UPDATE
      `;
    }
    if (existingRows.length === 0 && feishuMinuteToken) {
      existingRows = await tx`
        SELECT * FROM recordings
        WHERE feishu_minute_token = ${feishuMinuteToken}
        FOR UPDATE
      `;
    }

    if (existingRows.length > 0) {
      const ex = existingRows[0];
      const targetId = String(ex.id);
      if (rawS3Key && !isValidRecordingS3Key(targetId, rawS3Key) && !isValidRecordingS3Key(id, rawS3Key)) {
        throw Object.assign(new Error("invalid_audio_s3_key"), { statusCode: 400 });
      }
      const isStalePush = baseRevision !== null && baseRevision < Number(ex.revision);
      const mergedHighlights = mergeNumberArrays(parseJsonCol(ex.highlights_ms, []), body.highlightsMs);
      const mergedAliases = sanitizeSpeakerAliases(
        parseJsonCol<Record<string, string>>(ex.speaker_aliases, {}),
        speakerAliasesPatch
      );
      const mergedTranslations = {
        ...parseJsonCol<Record<string, string>>(ex.translations, {}),
        ...translations,
      };
      const exText = String(ex.transcript_text ?? "");
      const exSegs = parseJsonCol<TranscriptSegment[]>(ex.transcript_segments, []);
      const exDigest = parseJsonCol<Record<string, unknown> | null>(ex.ai_digest, null);

      const nextTitle = (!isStalePush && body.title !== undefined) ? title : String(ex.title);
      const nextText = (!isStalePush && transcriptText.trim()) ? transcriptText : (exText || transcriptText);
      const nextSegs = (!isStalePush && transcriptSegments.length > 0) ? transcriptSegments : (exSegs.length > 0 ? exSegs : transcriptSegments);
      const nextDigest = (!isStalePush && aiDigest) ? aiDigest : (exDigest ?? aiDigest);

      const updated = await tx`
        UPDATE recordings SET
          title = ${nextTitle},
          device_sn = COALESCE(${deviceSn}, device_sn),
          device_file_id = COALESCE(${deviceFileId}, device_file_id),
          feishu_minute_token = COALESCE(${feishuMinuteToken}, feishu_minute_token),
          feishu_minute_url = COALESCE(${feishuMinuteUrl}, feishu_minute_url),
          feishu_note_id = COALESCE(${feishuNoteId}, feishu_note_id),
          duration_ms = CASE WHEN ${durationMs} > 0 THEN ${durationMs} ELSE duration_ms END,
          size_bytes = CASE WHEN ${sizeBytes} > 0 THEN ${sizeBytes} ELSE size_bytes END,
          audio_s3_key = COALESCE(audio_s3_key, ${rawS3Key}),
          audio_format = COALESCE(audio_format, ${audioFormat}),
          highlights_ms = ${JSON.stringify(mergedHighlights)}::jsonb,
          speaker_aliases = ${JSON.stringify(mergedAliases)}::jsonb,
          transcript_text = ${nextText},
          transcript_segments = ${JSON.stringify(nextSegs)}::jsonb,
          translations = ${JSON.stringify(mergedTranslations)}::jsonb,
          ai_digest = ${nextDigest ? JSON.stringify(nextDigest) : null}::jsonb,
          stt_provider = COALESCE(${sttProvider}, stt_provider),
          source_language = COALESCE(${sourceLanguage}, source_language),
          deleted_at = NULL,
          revision = nextval('sync_revision_seq'),
          updated_at = now()
        WHERE id = ${targetId}
        RETURNING *
      `;
      return updated[0];
    }

    if (rawS3Key && !isValidRecordingS3Key(id, rawS3Key)) {
      throw Object.assign(new Error("invalid_audio_s3_key"), { statusCode: 400 });
    }
    const cleanAliases = sanitizeSpeakerAliases({}, speakerAliasesPatch);
    const highlights = mergeNumberArrays([], body.highlightsMs);
    const inserted = await tx`
      INSERT INTO recordings (
        id, source, device_sn, device_file_id, feishu_minute_token, feishu_minute_url, feishu_note_id,
        title, recorded_at, duration_ms, size_bytes, audio_s3_key, audio_format,
        highlights_ms, speaker_aliases, transcript_text, transcript_segments,
        translations, ai_digest, stt_provider, source_language, revision, updated_at
      ) VALUES (
        ${id}, ${source}, ${deviceSn}, ${deviceFileId}, ${feishuMinuteToken}, ${feishuMinuteUrl}, ${feishuNoteId},
        ${title}, ${safeRecordedAt.toISOString()}, ${durationMs}, ${sizeBytes}, ${rawS3Key}, ${audioFormat},
        ${JSON.stringify(highlights)}::jsonb, ${JSON.stringify(cleanAliases)}::jsonb,
        ${transcriptText}, ${JSON.stringify(transcriptSegments)}::jsonb,
        ${JSON.stringify(translations)}::jsonb, ${aiDigest ? JSON.stringify(aiDigest) : null}::jsonb,
        ${sttProvider}, ${sourceLanguage}, nextval('sync_revision_seq'), now()
      )
      RETURNING *
    `;
    return inserted[0];
  });
}

app.put("/v1/recordings/:id", async (c) => {
  const id = c.req.param("id");
  if (!UUID_RE.test(id)) {
    return c.json({ ok: false, error: "invalid_uuid" }, 400);
  }
  const body = (await c.req.json().catch(() => ({}))) as Record<string, any>;
  const sql = await getDb();
  try {
    const row = await upsertRecording(sql, id, body);
    const formatted = formatRecordingRow(row);
    // Parallel silent pipeline: when a D3200 audio file lands in Railway S3, automatically push to Feishu Minutes
    // and start background polling for speaker-diarized transcript + AI minutes (without blocking the PUT response).
    if (
      body.autoPushFeishu !== false &&
      formatted.source === "d3200" &&
      formatted.audioS3Key &&
      !formatted.feishuMinuteToken
    ) {
      triggerAutoPushToFeishuIfConnected(formatted.id);
    }
    return c.json({ ok: true, recording: formatted });
  } catch (err: any) {
    if (err?.statusCode === 400) {
      return c.json({ ok: false, error: err.message }, 400);
    }
    throw err;
  }
});

app.delete("/v1/recordings/:id", async (c) => {
  const id = c.req.param("id");
  if (!UUID_RE.test(id)) return c.json({ ok: false, error: "invalid_uuid" }, 400);
  const sql = await getDb();
  const rows = await sql`
    WITH prev AS (
      SELECT id, audio_s3_key FROM recordings WHERE id = ${id} AND deleted_at IS NULL FOR UPDATE
    )
    UPDATE recordings r
    SET deleted_at = now(),
        audio_s3_key = NULL,
        revision = nextval('sync_revision_seq'),
        updated_at = now()
    FROM prev
    WHERE r.id = prev.id
    RETURNING prev.audio_s3_key
  `;
  const s3Key = rows[0]?.audio_s3_key;
  if (s3Key) {
    const s3 = getS3();
    if (s3) {
      await s3.delete(String(s3Key)).catch(() => {});
      const legacyOrigKey = `recordings/${id.toLowerCase()}/audio.m4a`;
      if (String(s3Key) !== legacyOrigKey) {
        await s3.delete(legacyOrigKey).catch(() => {});
      }
    }
  }
  return c.json({ ok: true });
});

app.post("/v1/recordings/:id/upload-url", async (c) => {
  const id = c.req.param("id");
  if (!UUID_RE.test(id)) {
    return c.json({ ok: false, error: "invalid_uuid" }, 400);
  }
  const s3 = getS3();
  if (!s3) return c.json({ ok: false, error: "s3_unconfigured" }, 503);

  const body = (await c.req.json().catch(() => ({}))) as Record<string, any>;
  const ext = String(body.ext || "ogg").toLowerCase().replace(/^\./, "");
  if (!ALLOWED_AUDIO_EXTS.has(ext)) {
    return c.json({ ok: false, error: "unsupported_audio_ext" }, 400);
  }
  const sizeBytes = Number(body.sizeBytes || 0);
  if (sizeBytes > 512 * 1024 * 1024) {
    return c.json({ ok: false, error: "file_too_large" }, 413);
  }

  const key = `recordings/${id.toLowerCase()}/audio.${ext}`;
  const origin = resolvePublicOrigin(
    c.req.url,
    { host: c.req.header("host") },
    Bun.env.PUBLIC_ORIGIN || Bun.env.RAILWAY_PUBLIC_DOMAIN
  );
  const uploadUrl = buildSignedMediaUrl(origin, id, "PUT", key, 1800, getMediaSigningSecret());
  return c.json({ ok: true, key, ext, uploadUrl, expiresIn: 1800 });
});

export function describeFeishuMediaError(err: any): { code: string; message: string; status: 403 | 404 | 409 | 502 } {
  const rawMsg = String(err?.message || "");
  const fCode = Number(err?.feishuCode || 0);
  if (rawMsg === "FEISHU_NOT_CONNECTED") {
    return { code: "feishu_not_connected", message: "尚未在设置中连接飞书妙记账号，无法获取该妙记音频", status: 403 };
  }
  if (rawMsg === "FEISHU_TOKEN_EXPIRED" || rawMsg.startsWith("FEISHU_REFRESH_FAILED")) {
    return { code: "feishu_token_expired", message: "飞书授权已过期，请在设置中重新完成飞书网页授权", status: 403 };
  }
  if (fCode === 2091002) {
    return { code: "feishu_minute_not_found", message: "飞书侧未找到该妙记或无访问权限（2091002）", status: 404 };
  }
  if (fCode === 2091003) {
    return { code: "feishu_minute_not_ready", message: "飞书妙记仍在转写处理中，请稍后再试（2091003）", status: 409 };
  }
  if (fCode === 2091004) {
    return { code: "feishu_minute_deleted", message: "该妙记在飞书侧已被删除（2091004）", status: 404 };
  }
  if (fCode === 2091005) {
    return { code: "feishu_permission_denied", message: "当前飞书账号无该妙记的音视频导出权限（2091005）", status: 403 };
  }
  if (/scope|permission/i.test(rawMsg)) {
    return { code: "feishu_scope_missing", message: `飞书权限不足（${rawMsg}），请在设置中重新网页授权飞书`, status: 403 };
  }
  return { code: "feishu_media_unavailable", message: rawMsg || "暂时无法获取飞书妙记媒体链接", status: 502 };
}

app.get("/v1/recordings/:id/play-url", async (c) => {
  const id = c.req.param("id");
  if (!UUID_RE.test(id)) return c.json({ ok: false, error: "invalid_uuid" }, 400);
  const sql = await getDb();
  const rows = await sql`
    SELECT audio_s3_key, audio_format, source, feishu_minute_token
    FROM recordings
    WHERE id = ${id} AND deleted_at IS NULL
    LIMIT 1
  `;
  if (rows.length === 0) {
    return c.json({ ok: false, errorCode: "recording_not_found", error: "云端未找到该记录或已被其他设备删除" }, 404);
  }
  const row = rows[0];

  if (row.audio_s3_key) {
    const s3 = getS3();
    if (!s3) return c.json({ ok: false, error: "s3_unconfigured" }, 503);
    const key = String(row.audio_s3_key);
    const extFromKey = key.split(".").pop()?.toLowerCase() || "";
    const fmt = ALLOWED_AUDIO_EXTS.has(String(row.audio_format || "").toLowerCase())
      ? String(row.audio_format).toLowerCase()
      : (ALLOWED_AUDIO_EXTS.has(extFromKey) ? extFromKey : "ogg");
    const origin = resolvePublicOrigin(
      c.req.url,
      { host: c.req.header("host") },
      Bun.env.PUBLIC_ORIGIN || Bun.env.RAILWAY_PUBLIC_DOMAIN
    );
    const playUrl = buildSignedMediaUrl(origin, id, "GET", key, 3600, getMediaSigningSecret());
    return c.json({ ok: true, source: "s3", format: fmt, playUrl, expiresIn: 3600 });
  }

  if (row.feishu_minute_token) {
    const minuteToken = String(row.feishu_minute_token);
    enqueueFeishuMediaArchive(id, minuteToken);
    try {
      const { token } = await getValidFeishuToken();
      const media = await feishuFetch(`/minutes/v1/minutes/${encodeURIComponent(minuteToken)}/media`, token);
      const downloadUrl = typeof media?.download_url === "string" ? media.download_url.trim() : "";
      if (!downloadUrl) {
        return c.json({ ok: false, errorCode: "feishu_media_unavailable", error: "飞书妙记暂未返回有效音频流链接" }, 502);
      }
      assertSafeExternalHttpsUrl(downloadUrl);
      return c.json({ ok: true, source: "feishu", format: "mp4", playUrl: downloadUrl, expiresIn: 1800 });
    } catch (err: any) {
      const mapped = describeFeishuMediaError(err);
      return c.json({ ok: false, errorCode: mapped.code, error: mapped.message, feishuCode: err?.feishuCode }, mapped.status);
    }
  }

  return c.json({ ok: false, errorCode: "audio_not_uploaded", error: "该录音尚未完成云端音频上传" }, 404);
});

// ── Feishu Minutes Integration Endpoints ────────────────────────────────────

app.post("/v1/feishu/config", async (c) => {
  const body = (await c.req.json().catch(() => ({}))) as Record<string, any>;
  const appId = String(body.appId || "").trim();
  const appSecret = String(body.appSecret || "").trim();
  if (!appId || !appSecret) {
    return c.json({ ok: false, error: "missing_app_credentials" }, 400);
  }
  const sql = await getDb();
  await sql`
    INSERT INTO integrations (provider, app_id, app_secret, updated_at)
    VALUES ('feishu', ${appId}, ${appSecret}, now())
    ON CONFLICT (provider) DO UPDATE SET
      app_id = EXCLUDED.app_id,
      app_secret = EXCLUDED.app_secret,
      updated_at = now()
  `;
  return c.json({ ok: true, appId });
});

app.post("/v1/feishu/oauth/start", async (c) => {
  const sql = await getDb();
  const rows = await sql`SELECT app_id, app_secret FROM integrations WHERE provider = 'feishu' LIMIT 1`;
  const appId = rows[0]?.app_id || Bun.env.FEISHU_APP_ID || "";
  const appSecret = rows[0]?.app_secret || Bun.env.FEISHU_APP_SECRET || "";
  if (!appId || !appSecret) {
    return c.json({ ok: false, error: "feishu_app_not_configured" }, 400);
  }
  const origin = resolvePublicOrigin(
    c.req.url,
    { host: c.req.header("host") },
    Bun.env.PUBLIC_ORIGIN || Bun.env.RAILWAY_PUBLIC_DOMAIN
  );
  const redirectUri = `${origin}/v1/feishu/oauth/callback`;
  const state = randomBytes(20).toString("hex");
  const expiresAt = new Date(Date.now() + 15 * 60 * 1000);

  await sql`DELETE FROM oauth_states WHERE expires_at <= now()`;
  await sql`
    INSERT INTO oauth_states (state, redirect_uri, expires_at)
    VALUES (${state}, ${redirectUri}, ${expiresAt.toISOString()})
  `;

  const authUrl = new URL("https://accounts.feishu.cn/open-apis/authen/v1/authorize");
  authUrl.searchParams.set("client_id", appId);
  authUrl.searchParams.set("redirect_uri", redirectUri);
  authUrl.searchParams.set("response_type", "code");
  authUrl.searchParams.set("scope", FEISHU_SCOPES);
  authUrl.searchParams.set("state", state);

  return c.json({ ok: true, authorizeUrl: authUrl.toString(), redirectUri });
});

app.post("/v1/feishu/token", async (c) => {
  const body = (await c.req.json().catch(() => ({}))) as Record<string, any>;
  const accessToken = String(body.accessToken || "").trim();
  if (!accessToken) return c.json({ ok: false, error: "missing_access_token" }, 400);

  let userOpenId = typeof body.userOpenId === "string" ? body.userOpenId.trim() : null;
  let userName = typeof body.userName === "string" ? body.userName.trim() : null;
  try {
    const info = await feishuFetch("/authen/v1/user_info", accessToken);
    userOpenId = info?.open_id || userOpenId;
    userName = info?.name || userName;
  } catch {}

  const appId = typeof body.appId === "string" ? body.appId.trim() : (Bun.env.FEISHU_APP_ID || "");
  const refreshToken = typeof body.refreshToken === "string" && body.refreshToken.trim() ? body.refreshToken.trim() : null;
  const expiresSec = Math.max(300, Number(body.expiresIn || 7200));
  const expiresAt = new Date(Date.now() + expiresSec * 1000);

  const sql = await getDb();
  await sql`
    INSERT INTO integrations (provider, app_id, user_open_id, user_name, access_token, refresh_token, expires_at, scopes, updated_at)
    VALUES ('feishu', ${appId}, ${userOpenId}, ${userName}, ${accessToken}, ${refreshToken}, ${expiresAt.toISOString()}, ${body.scopes ?? FEISHU_SCOPES}, now())
    ON CONFLICT (provider) DO UPDATE SET
      app_id = CASE WHEN ${appId} <> '' THEN ${appId} ELSE integrations.app_id END,
      user_open_id = COALESCE(${userOpenId}, integrations.user_open_id),
      user_name = COALESCE(${userName}, integrations.user_name),
      access_token = EXCLUDED.access_token,
      refresh_token = COALESCE(EXCLUDED.refresh_token, integrations.refresh_token),
      expires_at = EXCLUDED.expires_at,
      updated_at = now()
  `;
  return c.json({ ok: true, userOpenId, userName, expiresAt: expiresAt.toISOString() });
});

app.delete("/v1/feishu", async (c) => {
  const sql = await getDb();
  await sql`
    UPDATE integrations
    SET access_token = '', refresh_token = NULL, expires_at = NULL, updated_at = now()
    WHERE provider = 'feishu'
  `;
  return c.json({ ok: true });
});

async function fetchAndIngestOneMinute(
  sql: InstanceType<typeof Bun.SQL>,
  token: string,
  minuteToken: string,
  targetRecordingId?: string
) {
  const metaResp = await feishuFetch(`/minutes/v1/minutes/${encodeURIComponent(minuteToken)}`, token);
  const minute = metaResp?.minute ?? metaResp ?? {};
  let artifacts: Record<string, any> = {};
  try {
    artifacts = (await feishuFetch(
      `/minutes/v1/minutes/${encodeURIComponent(minuteToken)}/artifacts`,
      token
    )) ?? {};
  } catch {}

  let rawTranscript = "";
  if (typeof artifacts.transcript === "string") {
    rawTranscript = artifacts.transcript;
  } else {
    try {
      const tr = await feishuFetch(
        `/minutes/v1/minutes/${encodeURIComponent(minuteToken)}/transcript`,
        token
      );
      if (typeof tr === "string") rawTranscript = tr;
      else if (typeof tr?.transcript === "string") rawTranscript = tr.transcript;
    } catch {}
  }

  const parsed = parseFeishuTranscriptText(rawTranscript);
  const createTimeMs = Number(minute.create_time || 0) > 1e11
    ? Number(minute.create_time)
    : Number(minute.create_time || 0) * 1000;
  const recordedAt = createTimeMs > 0 ? new Date(createTimeMs) : new Date();
  const durationMs = parseFeishuDurationMs(minute.duration);

  const aiDigest: Record<string, unknown> | null =
    artifacts.summary || artifacts.todos || artifacts.chapters || artifacts.keywords
      ? {
          provider: "feishu_minutes",
          summary: artifacts.summary ?? "",
          todos: Array.isArray(artifacts.todos) ? artifacts.todos : [],
          chapters: Array.isArray(artifacts.chapters) ? artifacts.chapters : [],
          keywords: Array.isArray(artifacts.keywords) ? artifacts.keywords : [],
        }
      : null;

  const existingCheck = targetRecordingId
    ? await sql`SELECT * FROM recordings WHERE id = ${targetRecordingId} AND deleted_at IS NULL LIMIT 1`
    : await sql`SELECT * FROM recordings WHERE feishu_minute_token = ${minuteToken} AND deleted_at IS NULL LIMIT 1`;

  const existingRow = existingCheck[0];
  // Never resurrect a recording that was deleted while Feishu artifact polling was in flight.
  if (targetRecordingId && !existingRow) {
    return null;
  }

  const feishuTitle = typeof minute.title === "string" && minute.title.trim() ? minute.title.trim() : "";
  const resolvedTitle =
    existingRow && !isDefaultRecordingTitle(String(existingRow.title || ""))
      ? String(existingRow.title)
      : (feishuTitle || (existingRow ? String(existingRow.title) : `飞书妙记 ${minuteToken.slice(-6)}`));

  // Skip empty no-op updates during background polling so `updated_at` and `sync_revision_seq` do not churn forever.
  if (existingRow) {
    const prevTranscript = String(existingRow.transcript_text || "").trim();
    const prevDigest = parseJsonCol<Record<string, unknown> | null>(existingRow.ai_digest, null);
    const prevTitle = String(existingRow.title || "");
    const digestSig = (d: Record<string, unknown> | null) =>
      d
        ? JSON.stringify({
            provider: d.provider ?? null,
            summary: d.summary ?? "",
            todos: Array.isArray(d.todos) ? d.todos : [],
            chapters: Array.isArray(d.chapters) ? d.chapters : [],
            keywords: Array.isArray(d.keywords) ? d.keywords : [],
          })
        : null;
    const hasNewTranscript = parsed.fullText.trim().length > 0 && parsed.fullText.trim() !== prevTranscript;
    const hasNewDigest = aiDigest !== null && digestSig(aiDigest) !== digestSig(prevDigest);
    const hasNewTitle = resolvedTitle !== prevTitle;
    const hasFixedDuration = durationMs > 0 && durationMs !== Number(existingRow.duration_ms || 0);
    if (!hasNewTranscript && !hasNewDigest && !hasNewTitle && !hasFixedDuration) {
      if (String(existingRow.source) === "feishu_minutes" && !existingRow.audio_s3_key && minuteToken) {
        enqueueFeishuMediaArchive(String(existingRow.id), minuteToken);
      }
      return formatRecordingRow(existingRow);
    }
  }

  const row = await upsertRecording(sql, existingRow ? String(existingRow.id) : (targetRecordingId ?? randomUUID()), {
    source: existingRow ? String(existingRow.source) : "feishu_minutes",
    feishuMinuteToken: minuteToken,
    feishuMinuteUrl: minute.url || `https://feishu.cn/minutes/${minuteToken}`,
    feishuNoteId: minute.note_id ?? artifacts.note_id ?? null,
    title: resolvedTitle,
    recordedAt: recordedAt.toISOString(),
    durationMs,
    transcriptText: parsed.fullText,
    transcriptSegments: parsed.segments,
    aiDigest,
    sttProvider: parsed.fullText || parsed.segments.length > 0 ? "feishu" : undefined,
  });
  if (String(row.source) === "feishu_minutes" && !row.audio_s3_key && minuteToken) {
    enqueueFeishuMediaArchive(String(row.id), minuteToken);
  }
  return formatRecordingRow(row);
}

app.post("/v1/feishu/minutes/sync", async (c) => {
  let auth: { token: string; userOpenId: string | null };
  try {
    auth = await getValidFeishuToken();
  } catch (err: any) {
    return c.json({ ok: false, error: err?.message || "feishu_not_connected" }, 400);
  }

  const body = (await c.req.json().catch(() => ({}))) as Record<string, any>;
  const explicitInputs: string[] = Array.isArray(body.minuteTokens) ? body.minuteTokens : [];
  if (typeof body.minuteUrlOrToken === "string" && body.minuteUrlOrToken.trim()) {
    explicitInputs.push(body.minuteUrlOrToken.trim());
  }

  const tokenSet = new Set<string>();
  for (const item of explicitInputs) {
    const parsed = extractMinuteToken(String(item));
    if (parsed) tokenSet.add(parsed);
  }

  if (tokenSet.size === 0) {
    const openId = auth.userOpenId;
    const query = typeof body.query === "string" && body.query.trim() ? body.query.trim() : undefined;
    const searchBodies: Array<Record<string, any>> = [];
    if (query) {
      searchBodies.push({ query });
    } else if (openId) {
      searchBodies.push({ filter: { owner_ids: [openId] } });
      searchBodies.push({ filter: { participant_ids: [openId] } });
    } else {
      const end = new Date();
      const start = new Date(end.getTime() - 29 * 24 * 3600 * 1000);
      searchBodies.push({ filter: { start_time: Math.floor(start.getTime() / 1000), end_time: Math.floor(end.getTime() / 1000) } });
    }

    for (const reqBody of searchBodies) {
      try {
        const res = await feishuFetch("/minutes/v1/minutes/search?page_size=20", auth.token, {
          method: "POST",
          body: JSON.stringify(reqBody),
        });
        const items = Array.isArray(res?.items) ? res.items : Array.isArray(res?.minutes) ? res.minutes : [];
        for (const it of items) {
          const tk = it?.token || it?.minute_token || extractMinuteToken(String(it?.url || ""));
          if (tk) tokenSet.add(String(tk));
        }
      } catch (err: any) {
        if (searchBodies.length === 1) {
          return c.json({ ok: false, error: err?.message || "feishu_search_failed", feishuCode: err?.feishuCode }, 502);
        }
      }
    }
  }

  const sql = await getDb();
  const synced: any[] = [];
  const permissionDenied: string[] = [];
  const errors: Array<{ minuteToken: string; error: string }> = [];

  for (const tk of [...tokenSet].slice(0, 30)) {
    try {
      const rec = await fetchAndIngestOneMinute(sql, auth.token, tk);
      if (rec) synced.push(rec);
    } catch (err: any) {
      if (err?.feishuCode === 2091005) {
        permissionDenied.push(tk);
      } else {
        errors.push({ minuteToken: tk, error: err?.message || "failed" });
      }
    }
  }

  return c.json({ ok: true, syncedCount: synced.length, synced, permissionDenied, errors });
});

app.post("/v1/feishu/minutes/:token/apply-permission", async (c) => {
  const minuteToken = extractMinuteToken(c.req.param("token"));
  if (!minuteToken) return c.json({ ok: false, error: "invalid_minute_token" }, 400);
  const body = (await c.req.json().catch(() => ({}))) as Record<string, any>;
  const perm = body.perm === "edit" ? "edit" : "view";
  try {
    const { token } = await getValidFeishuToken();
    await feishuFetch(`/minutes/v1/minutes/${encodeURIComponent(minuteToken)}/permissions/apply`, token, {
      method: "POST",
      body: JSON.stringify({ perm }),
    });
    return c.json({ ok: true, minuteToken, perm });
  } catch (err: any) {
    return c.json({ ok: false, error: err?.message || "apply_permission_failed", feishuCode: err?.feishuCode }, 502);
  }
});

/**
 * Uploads audio bytes to Feishu Drive:
 * - Resolves the user's root Drive folder token via `/drive/explorer/v2/root_folder/meta` (required for `parent_type: "explorer"`).
 * - `<= 20 MB`: single-shot `/drive/v1/files/upload_all`
 * - `> 20 MB` (up to 512 MB): official 3-step chunked upload (`upload_prepare` -> `upload_part` -> `upload_finish`)
 */
export async function uploadBytesToFeishuDrive(
  audioBytes: Uint8Array,
  fileName: string,
  token: string,
  fetchImpl: typeof fetch = fetch,
  baseUrl: string = FEISHU_BASE,
  parentNode?: string
): Promise<string> {
  const totalBytes = audioBytes.byteLength;
  if (totalBytes <= 0) {
    throw new Error("empty_audio_bytes");
  }
  if (totalBytes > FEISHU_MAX_UPLOAD_BYTES) {
    throw Object.assign(new Error("audio_exceeds_512mb_limit"), { statusCode: 413 });
  }

  let resolvedParentNode = parentNode?.trim() || "";
  if (!resolvedParentNode) {
    const metaRes = await fetchImpl(`${baseUrl}/drive/explorer/v2/root_folder/meta`, {
      method: "GET",
      headers: { Authorization: `Bearer ${token}` },
    });
    const metaJson = (await metaRes.json().catch(() => ({}))) as Record<string, any>;
    const rootToken = metaJson?.data?.token;
    if (!metaRes.ok || (metaJson?.code !== undefined && metaJson.code !== 0) || !rootToken) {
      throw Object.assign(new Error(metaJson?.msg || "feishu_root_folder_lookup_failed"), {
        feishuCode: metaJson?.code,
      });
    }
    resolvedParentNode = String(rootToken);
  }

  if (totalBytes <= FEISHU_SIMPLE_UPLOAD_LIMIT) {
    const form = new FormData();
    form.append("file_name", fileName);
    form.append("parent_type", "explorer");
    form.append("parent_node", resolvedParentNode);
    form.append("size", String(totalBytes));
    form.append("file", new Blob([audioBytes]), fileName);

    const upRes = await fetchImpl(`${baseUrl}/drive/v1/files/upload_all`, {
      method: "POST",
      headers: { Authorization: `Bearer ${token}` },
      body: form,
    });
    const upJson = (await upRes.json().catch(() => ({}))) as Record<string, any>;
    const fileToken = upJson?.data?.file_token;
    if (!upRes.ok || (upJson?.code !== undefined && upJson.code !== 0) || !fileToken) {
      throw Object.assign(new Error(upJson?.msg || "feishu_drive_upload_failed"), {
        feishuCode: upJson?.code,
      });
    }
    return String(fileToken);
  }

  // > 20 MB: 3-step Feishu Drive chunked upload (`upload_prepare` -> `upload_part` -> `upload_finish`)
  const prepRes = await fetchImpl(`${baseUrl}/drive/v1/files/upload_prepare`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      file_name: fileName,
      parent_type: "explorer",
      parent_node: resolvedParentNode,
      size: totalBytes,
    }),
  });
  const prepJson = (await prepRes.json().catch(() => ({}))) as Record<string, any>;
  const uploadId = prepJson?.data?.upload_id;
  const blockSize = Number(prepJson?.data?.block_size || 4 * 1024 * 1024);
  const blockNum = Number(prepJson?.data?.block_num || Math.ceil(totalBytes / blockSize));
  if (!prepRes.ok || (prepJson?.code !== undefined && prepJson.code !== 0) || !uploadId || blockNum <= 0) {
    throw Object.assign(new Error(prepJson?.msg || "feishu_upload_prepare_failed"), {
      feishuCode: prepJson?.code,
    });
  }

  for (let seq = 0; seq < blockNum; seq++) {
    const start = seq * blockSize;
    const end = Math.min(totalBytes, start + blockSize);
    const chunk = audioBytes.subarray(start, end);
    const partForm = new FormData();
    partForm.append("upload_id", String(uploadId));
    partForm.append("seq", String(seq));
    partForm.append("size", String(chunk.byteLength));
    partForm.append("file", new Blob([chunk]), `${fileName}.part${seq}`);

    const partRes = await fetchImpl(`${baseUrl}/drive/v1/files/upload_part`, {
      method: "POST",
      headers: { Authorization: `Bearer ${token}` },
      body: partForm,
    });
    const partJson = (await partRes.json().catch(() => ({}))) as Record<string, any>;
    if (!partRes.ok || (partJson?.code !== undefined && partJson.code !== 0)) {
      throw Object.assign(new Error(partJson?.msg || `feishu_upload_part_${seq}_failed`), {
        feishuCode: partJson?.code,
      });
    }
  }

  const finRes = await fetchImpl(`${baseUrl}/drive/v1/files/upload_finish`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      upload_id: String(uploadId),
      block_num: blockNum,
    }),
  });
  const finJson = (await finRes.json().catch(() => ({}))) as Record<string, any>;
  const fileToken = finJson?.data?.file_token;
  if (!finRes.ok || (finJson?.code !== undefined && finJson.code !== 0) || !fileToken) {
    throw Object.assign(new Error(finJson?.msg || "feishu_upload_finish_failed"), {
      feishuCode: finJson?.code,
    });
  }
  return String(fileToken);
}

type PushFeishuResult = {
  minuteToken: string | null;
  minuteUrl: string;
  recording: ReturnType<typeof formatRecordingRow>;
};

const inFlightFeishuPushes = new Map<string, Promise<PushFeishuResult>>();
const inFlightFeishuPolls = new Set<string>();
const queuedAutoPushIds = new Set<string>();
let autoPushQueueTail: Promise<void> = Promise.resolve();

function scheduleFeishuArtifactPoll(recordingId: string, minuteToken: string) {
  if (!minuteToken || inFlightFeishuPolls.has(minuteToken)) return;
  inFlightFeishuPolls.add(minuteToken);

  void (async () => {
    const delaysMs = [12_000, 15_000, 18_000, 22_000, 25_000, 30_000, 35_000, 40_000, 45_000, 50_000, 60_000, 60_000, 60_000];
    try {
      for (const waitMs of delaysMs) {
        await Bun.sleep(waitMs);
        const sql = await getDb();
        const check = await sql`
          SELECT id, transcript_text, ai_digest, deleted_at
          FROM recordings WHERE id = ${recordingId} LIMIT 1
        `;
        if (check.length === 0 || check[0]?.deleted_at) return;
        const alreadyHasTranscript = String(check[0]?.transcript_text || "").trim().length > 0;
        const alreadyHasDigest = check[0]?.ai_digest !== null && check[0]?.ai_digest !== undefined;
        if (alreadyHasTranscript && alreadyHasDigest) return;

        let auth: { token: string; userOpenId: string | null };
        try {
          auth = await getValidFeishuToken();
        } catch {
          return;
        }
        try {
          const updated = await fetchAndIngestOneMinute(sql, auth.token, minuteToken, recordingId);
          if (!updated) return;
          if (updated.transcriptText.trim().length > 0 && updated.aiDigest) {
            return;
          }
        } catch {}
      }
    } finally {
      inFlightFeishuPolls.delete(minuteToken);
    }
  })();
}

function pushRecordingToFeishuCore(id: string): Promise<PushFeishuResult> {
  const existing = inFlightFeishuPushes.get(id);
  if (existing) return existing;

  const task = (async (): Promise<PushFeishuResult> => {
    const sql = await getDb();
    const rows = await sql`SELECT * FROM recordings WHERE id = ${id} AND deleted_at IS NULL LIMIT 1`;
    if (rows.length === 0) throw Object.assign(new Error("not_found"), { statusCode: 404 });
    const rec = rows[0];
    if (!rec.audio_s3_key) throw Object.assign(new Error("audio_not_in_cloud"), { statusCode: 400 });

    // Idempotent: if already pushed to Feishu, ensure background poller is running and return immediately.
    if (rec.feishu_minute_token) {
      scheduleFeishuArtifactPoll(id, String(rec.feishu_minute_token));
      return {
        minuteToken: String(rec.feishu_minute_token),
        minuteUrl: String(rec.feishu_minute_url || `https://feishu.cn/minutes/${rec.feishu_minute_token}`),
        recording: formatRecordingRow(rec),
      };
    }

    const s3 = getS3();
    if (!s3) throw Object.assign(new Error("s3_unconfigured"), { statusCode: 503 });

    let auth: { token: string; userOpenId: string | null };
    try {
      auth = await getValidFeishuToken();
    } catch (err: any) {
      throw Object.assign(new Error(err?.message || "feishu_not_connected"), { statusCode: 400 });
    }

    const s3File = s3.file(String(rec.audio_s3_key));
    const audioBuffer = await s3File.arrayBuffer();
    const audioBytes = new Uint8Array(audioBuffer);
    const ext = ALLOWED_AUDIO_EXTS.has(String(rec.audio_format || "").toLowerCase())
      ? String(rec.audio_format).toLowerCase()
      : "ogg";
    const fileName = `${String(rec.title || "recording").replace(/[\\/:*?"<>|]/g, "_")}.${ext}`;

    const fileToken = await uploadBytesToFeishuDrive(audioBytes, fileName, auth.token);
    const minData = await feishuFetch("/minutes/v1/minutes/upload", auth.token, {
      method: "POST",
      body: JSON.stringify({ file_token: fileToken }),
    });
    const minuteUrl = minData?.minute_url || minData?.url || "";
    const minuteToken = minData?.minute_token || extractMinuteToken(String(minuteUrl));

    const updated = await sql`
      UPDATE recordings SET
        feishu_minute_token = COALESCE(${minuteToken}, feishu_minute_token),
        feishu_minute_url = COALESCE(${minuteUrl || null}, feishu_minute_url),
        revision = nextval('sync_revision_seq'),
        updated_at = now()
      WHERE id = ${id} AND deleted_at IS NULL
      RETURNING *
    `;
    if (updated.length === 0) {
      throw Object.assign(new Error("not_found"), { statusCode: 404 });
    }
    if (minuteToken) {
      scheduleFeishuArtifactPoll(id, String(minuteToken));
    }
    return {
      minuteToken,
      minuteUrl,
      recording: formatRecordingRow(updated[0]),
    };
  })().finally(() => {
    inFlightFeishuPushes.delete(id);
  });

  inFlightFeishuPushes.set(id, task);
  return task;
}

function triggerAutoPushToFeishuIfConnected(recordingId: string) {
  if (queuedAutoPushIds.has(recordingId) || inFlightFeishuPushes.has(recordingId)) return;
  queuedAutoPushIds.add(recordingId);
  // Serialize background auto-pushes 1-at-a-time so batch SoftAP uploads never buffer multiple large audio files in RAM simultaneously.
  autoPushQueueTail = autoPushQueueTail
    .catch(() => {})
    .then(async () => {
      try {
        await pushRecordingToFeishuCore(recordingId);
      } catch (err: any) {
        if (err?.statusCode !== 400 && err?.statusCode !== 404) {
          console.warn(`[soundbean-api] auto-push Feishu failed for ${recordingId}:`, err?.message || err);
        }
      } finally {
        queuedAutoPushIds.delete(recordingId);
      }
    });
}

// ── Background Feishu Media -> ffmpeg Audio-Only M4A -> Railway S3 Archiver ─

const queuedFeishuArchiveIds = new Set<string>();
const feishuArchiveCooldownUntil = new Map<string, number>();
let feishuArchiveQueueTail: Promise<void> = Promise.resolve();

async function runFfmpegCommand(args: string[], timeoutMs = 300_000): Promise<{ code: number; stderr: string }> {
  const proc = Bun.spawn(args, {
    stdin: "ignore",
    stdout: "ignore",
    stderr: "pipe",
  });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    try {
      proc.kill();
    } catch {}
  }, timeoutMs);
  try {
    const [code, stderrText] = await Promise.all([
      proc.exited,
      new Response(proc.stderr).text().catch(() => ""),
    ]);
    if (timedOut) {
      return { code: -1, stderr: "ffmpeg_timeout" };
    }
    return { code, stderr: stderrText.trim() };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Extracts and compacts pure speech audio from any Feishu video/audio file (`.mp4`, `.m4a`, `.mp3`, `.wav`, `.ogg`)
 * into a compact `24 kHz` mono `64 kbps` AAC fast-start `.m4a` (`ftyp`, `moov` at byte 0) container (~480 KB/min).
 */
export async function extractAudioM4aWithFfmpeg(
  sourcePath: string,
  destM4aPath: string,
  ffmpegBin: string = Bun.which("ffmpeg") || "ffmpeg"
): Promise<number> {
  await unlink(destM4aPath).catch(() => {});
  const transcodeAttempt = await runFfmpegCommand([
    ffmpegBin,
    "-y",
    "-nostdin",
    "-loglevel",
    "error",
    "-i",
    sourcePath,
    "-vn",
    "-map",
    "0:a:0",
    "-ac",
    "1",
    "-ar",
    "24000",
    "-c:a",
    "aac",
    "-b:a",
    "64k",
    "-movflags",
    "+faststart",
    "-f",
    "ipod",
    destM4aPath,
  ]);
  const info = await stat(destM4aPath).catch(() => null);
  if (transcodeAttempt.code !== 0 || !info || info.size < 128) {
    throw new Error(`ffmpeg_extract_failed: ${transcodeAttempt.stderr || transcodeAttempt.code}`);
  }
  return info.size;
}

export function assertSafeExternalHttpsUrl(rawUrl: string): URL {
  const parsed = new URL(rawUrl);
  if (parsed.protocol !== "https:") {
    throw new Error("media_url_must_be_https");
  }
  if (parsed.username || parsed.password) {
    throw new Error("media_url_unsafe_host");
  }
  const host = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  if (
    !host ||
    host === "localhost" ||
    host.endsWith(".localhost") ||
    host.endsWith(".local") ||
    host.endsWith(".internal") ||
    host === "::1" ||
    host === "::" ||
    host.startsWith("fe80:") ||
    host.startsWith("fc") ||
    host.startsWith("fd") ||
    host.startsWith("::ffff:127.") ||
    host.startsWith("::ffff:10.") ||
    host.startsWith("::ffff:192.168.") ||
    host.startsWith("::ffff:169.254.")
  ) {
    throw new Error("media_url_unsafe_host");
  }
  const ipv4 = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(host);
  if (ipv4) {
    const [a, b] = [Number(ipv4[1]), Number(ipv4[2])];
    if (
      a === 0 ||
      a === 10 ||
      a === 127 ||
      (a === 169 && b === 254) ||
      (a === 172 && b >= 16 && b <= 31) ||
      (a === 192 && b === 168) ||
      (a === 100 && b >= 64 && b <= 127) ||
      a >= 224
    ) {
      throw new Error("media_url_unsafe_host");
    }
  }
  return parsed;
}

export async function downloadHttpsMediaToFile(
  mediaUrl: string,
  destPath: string,
  maxBytes: number = FEISHU_MEDIA_DOWNLOAD_LIMIT,
  fetchImpl: typeof fetch = fetch
): Promise<number> {
  let currentUrl = assertSafeExternalHttpsUrl(mediaUrl).toString();
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 600_000);
  let fh: Awaited<ReturnType<typeof open>> | null = null;
  try {
    let res: Response | null = null;
    for (let hop = 0; hop <= 5; hop++) {
      const candidate = await fetchImpl(currentUrl, { signal: controller.signal, redirect: "manual" });
      if (candidate.status >= 300 && candidate.status < 400) {
        const loc = candidate.headers.get("location");
        await candidate.body?.cancel().catch(() => {});
        if (!loc || hop === 5) {
          throw new Error("media_redirect_invalid");
        }
        currentUrl = assertSafeExternalHttpsUrl(new URL(loc, currentUrl).toString()).toString();
        continue;
      }
      res = candidate;
      break;
    }
    if (!res || !res.ok || !res.body) {
      throw new Error(`media_download_http_${res?.status ?? 0}`);
    }
    const declaredLen = Number(res.headers.get("content-length") || 0);
    if (declaredLen > maxBytes) {
      throw new Error("media_exceeds_size_limit");
    }
    fh = await open(destPath, "w");
    const reader = res.body.getReader();
    let total = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value && value.byteLength > 0) {
        total += value.byteLength;
        if (total > maxBytes) {
          await reader.cancel().catch(() => {});
          throw new Error("media_exceeds_size_limit");
        }
        await fh.write(value);
      }
    }
    if (total <= 0) {
      throw new Error("media_download_empty");
    }
    return total;
  } finally {
    clearTimeout(timeout);
    await fh?.close().catch(() => {});
  }
}

async function archiveFeishuMinuteAudioToS3Core(recordingId: string, minuteToken: string): Promise<boolean> {
  const s3 = getS3();
  if (!s3 || !Bun.which("ffmpeg")) return false;

  const sql = await getDb();
  const rows = await sql`
    SELECT id, audio_s3_key, deleted_at
    FROM recordings
    WHERE id = ${recordingId}
    LIMIT 1
  `;
  if (rows.length === 0 || rows[0]?.deleted_at || rows[0]?.audio_s3_key) {
    return false;
  }

  const { token } = await getValidFeishuToken();
  const media = await feishuFetch(`/minutes/v1/minutes/${encodeURIComponent(minuteToken)}/media`, token);
  const downloadUrl = typeof media?.download_url === "string" ? media.download_url.trim() : "";
  if (!downloadUrl) {
    throw new Error("feishu_media_url_missing");
  }

  const uid = `${recordingId}-${randomBytes(4).toString("hex")}`;
  const tmpIn = join(tmpdir(), `sb-feishu-in-${uid}.bin`);
  const tmpOut = join(tmpdir(), `sb-feishu-out-${uid}.m4a`);

  try {
    await downloadHttpsMediaToFile(downloadUrl, tmpIn);
    const m4aBytes = await extractAudioM4aWithFfmpeg(tmpIn, tmpOut);

    const key = `recordings/${recordingId}/audio.m4a`;
    await s3.write(key, Bun.file(tmpOut), { type: "audio/mp4" });

    const updated = await sql`
      UPDATE recordings
      SET audio_s3_key = ${key},
          audio_format = 'm4a',
          size_bytes = ${m4aBytes},
          revision = nextval('sync_revision_seq'),
          updated_at = now()
      WHERE id = ${recordingId}
        AND deleted_at IS NULL
        AND audio_s3_key IS NULL
      RETURNING id
    `;
    if (updated.length === 0) {
      // Recording was deleted or concurrently archived while ffmpeg ran; avoid leaking orphan S3 object.
      const check = await sql`SELECT audio_s3_key FROM recordings WHERE id = ${recordingId} AND deleted_at IS NULL LIMIT 1`;
      if (check.length === 0 || check[0]?.audio_s3_key !== key) {
        await s3.delete(key).catch(() => {});
      }
      return false;
    }
    feishuArchiveCooldownUntil.delete(recordingId);
    return true;
  } finally {
    await unlink(tmpIn).catch(() => {});
    await unlink(tmpOut).catch(() => {});
  }
}

function enqueueFeishuMediaArchive(recordingId: string, minuteToken: string) {
  if (!recordingId || !minuteToken) return;
  if (queuedFeishuArchiveIds.has(recordingId)) return;
  const cooldown = feishuArchiveCooldownUntil.get(recordingId) || 0;
  if (cooldown > Date.now()) return;

  queuedFeishuArchiveIds.add(recordingId);
  feishuArchiveQueueTail = feishuArchiveQueueTail
    .catch(() => {})
    .then(async () => {
      try {
        await archiveFeishuMinuteAudioToS3Core(recordingId, minuteToken);
      } catch (err: any) {
        const fCode = Number(err?.feishuCode || 0);
        const isPermanentUnexportable = fCode === 2091002 || fCode === 2091004 || fCode === 2091005;
        const cooldownMs = isPermanentUnexportable ? 24 * 60 * 60 * 1000 : 15 * 60 * 1000;
        feishuArchiveCooldownUntil.set(recordingId, Date.now() + cooldownMs);
        if (err?.message !== "FEISHU_NOT_CONNECTED") {
          console.warn(`[soundbean-api] archive Feishu media failed for ${recordingId}:`, err?.message || err);
        }
      } finally {
        queuedFeishuArchiveIds.delete(recordingId);
      }
    });
}

function enqueueOversizedS3AudioCompact(recordingId: string) {
  if (!recordingId || queuedFeishuArchiveIds.has(recordingId)) return;
  if ((feishuArchiveCooldownUntil.get(recordingId) || 0) > Date.now()) return;

  queuedFeishuArchiveIds.add(recordingId);
  feishuArchiveQueueTail = feishuArchiveQueueTail
    .catch(() => {})
    .then(async () => {
      const s3 = getS3();
      if (!s3 || !Bun.which("ffmpeg")) return;
      const sql = await getDb();
      const rows = await sql`
        SELECT id, audio_s3_key, size_bytes, deleted_at
        FROM recordings
        WHERE id = ${recordingId}
        LIMIT 1
      `;
      const row = rows[0];
      if (!row || row.deleted_at || !row.audio_s3_key) return;
      const oldKey = String(row.audio_s3_key);
      const newKey = `recordings/${recordingId.toLowerCase()}/audio-64k.m4a`;
      const oldBytes = Number(row.size_bytes || 0);
      const uid = `${recordingId}-${randomBytes(4).toString("hex")}`;
      const tmpIn = join(tmpdir(), `sb-compact-in-${uid}.m4a`);
      const tmpOut = join(tmpdir(), `sb-compact-out-${uid}.m4a`);
      try {
        const internalGetUrl = s3.presign(oldKey, { method: "GET", expiresIn: 600 });
        await downloadHttpsMediaToFile(internalGetUrl, tmpIn);
        const newBytes = await extractAudioM4aWithFfmpeg(tmpIn, tmpOut);
        if (oldBytes > 0 && newBytes >= oldBytes * 0.88) {
          feishuArchiveCooldownUntil.set(recordingId, Date.now() + 24 * 60 * 60 * 1000);
          return;
        }
        await s3.write(newKey, Bun.file(tmpOut), { type: "audio/mp4" });
        const updated = await sql`
          UPDATE recordings
          SET audio_s3_key = ${newKey},
              size_bytes = ${newBytes},
              revision = nextval('sync_revision_seq'),
              updated_at = now()
          WHERE id = ${recordingId} AND deleted_at IS NULL
          RETURNING id
        `;
        if (updated.length === 0) {
          await s3.delete(newKey).catch(() => {});
          return;
        }
        if (oldKey !== newKey) {
          // Drain old key after 5 minutes so any AVPlayer currently Range-streaming oldKey never experiences a mid-stream byte shift.
          const timer = setTimeout(() => {
            s3.delete(oldKey).catch(() => {});
          }, 5 * 60 * 1000);
          (timer as any).unref?.();
        }
      } catch (err: any) {
        feishuArchiveCooldownUntil.set(recordingId, Date.now() + 30 * 60 * 1000);
        console.warn(`[soundbean-api] compact oversized S3 audio failed for ${recordingId}:`, err?.message || err);
      } finally {
        queuedFeishuArchiveIds.delete(recordingId);
        await unlink(tmpIn).catch(() => {});
        await unlink(tmpOut).catch(() => {});
      }
    });
}

app.post("/v1/recordings/:id/push-to-feishu", async (c) => {
  const id = c.req.param("id");
  if (!UUID_RE.test(id)) return c.json({ ok: false, error: "invalid_uuid" }, 400);
  try {
    const result = await pushRecordingToFeishuCore(id);
    return c.json({ ok: true, ...result });
  } catch (err: any) {
    const status = err?.statusCode || 502;
    return c.json(
      { ok: false, error: err?.message || "feishu_push_failed", feishuCode: err?.feishuCode },
      status
    );
  }
});

// Start HTTP listener when run as main entry (Railway Bun Function & local bun run)
if (import.meta.main) {
  const port = Number(Bun.env.PORT || 3000);
  Bun.serve({
    port,
    hostname: "0.0.0.0",
    maxRequestBodySize: FEISHU_MAX_UPLOAD_BYTES,
    idleTimeout: 120,
    fetch: app.fetch,
  });
  console.log(`[soundbean-api] listening on 0.0.0.0:${port}`);

  const runBackgroundMediaSweep = async () => {
    try {
      const sql = await getDb();
      const pending = await sql`
        SELECT id, feishu_minute_token
        FROM recordings
        WHERE feishu_minute_token IS NOT NULL
          AND (transcript_text = '' OR ai_digest IS NULL)
          AND deleted_at IS NULL
          AND updated_at > now() - interval '2 hours'
        ORDER BY updated_at DESC
        LIMIT 5
      `;
      for (const row of pending) {
        if (row.id && row.feishu_minute_token) {
          scheduleFeishuArtifactPoll(String(row.id), String(row.feishu_minute_token));
        }
      }

      // Prune expired failure cooldowns and backfill audio-only `.m4a` into Railway S3 without starving older minutes.
      const now = Date.now();
      for (const [recId, until] of feishuArchiveCooldownUntil.entries()) {
        if (until <= now) feishuArchiveCooldownUntil.delete(recId);
      }
      const unarchived = await sql`
        SELECT id, feishu_minute_token
        FROM recordings
        WHERE source = 'feishu_minutes'
          AND audio_s3_key IS NULL
          AND feishu_minute_token IS NOT NULL
          AND deleted_at IS NULL
        ORDER BY recorded_at DESC
        LIMIT 500
      `;
      let enqueued = 0;
      for (const row of unarchived) {
        const recId = String(row.id || "");
        const tk = String(row.feishu_minute_token || "");
        if (!recId || !tk) continue;
        if (queuedFeishuArchiveIds.has(recId)) continue;
        if ((feishuArchiveCooldownUntil.get(recId) || 0) > now) continue;
        enqueueFeishuMediaArchive(recId, tk);
        enqueued += 1;
        if (enqueued >= 3) break;
      }

      // Auto-compact previously archived oversized high-bitrate (>96 kbps, >2 MB) Feishu `.m4a` files down to 64kbps speech AAC.
      const oversized = await sql`
        SELECT id
        FROM recordings
        WHERE source = 'feishu_minutes'
          AND audio_s3_key IS NOT NULL
          AND audio_s3_key NOT LIKE '%/audio-64k.m4a'
          AND audio_format = 'm4a'
          AND duration_ms >= 30000
          AND size_bytes > GREATEST(2097152::bigint, (duration_ms::bigint * 12))
          AND deleted_at IS NULL
        ORDER BY size_bytes DESC
        LIMIT 50
      `;
      let compactQueued = 0;
      for (const row of oversized) {
        const recId = String(row.id || "");
        if (!recId || queuedFeishuArchiveIds.has(recId)) continue;
        if ((feishuArchiveCooldownUntil.get(recId) || 0) > now) continue;
        enqueueOversizedS3AudioCompact(recId);
        compactQueued += 1;
        if (compactQueued >= 2) break;
      }
    } catch {}
  };

  setTimeout(runBackgroundMediaSweep, 8_000);
  setInterval(runBackgroundMediaSweep, 60_000);
}
