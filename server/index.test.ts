import { describe, expect, test } from "bun:test";
import {
  app,
  buildVhostEndpoint,
  escapeHtml,
  extractMinuteToken,
  generateInviteCode,
  isValidRecordingS3Key,
  mergeNumberArrays,
  parseFeishuTranscriptText,
  resolvePublicOrigin,
  safeEqualStrings,
  sanitizeSpeakerAliases,
  sha256Hex,
} from "./index";

describe("soundbean-api contracts", () => {
  test("buildVhostEndpoint prepends bucket once for virtual-host S3", () => {
    expect(buildVhostEndpoint("https://t3.storageapi.dev", "soundbean-media-example"))
      .toBe("https://soundbean-media-example.t3.storageapi.dev");
    expect(buildVhostEndpoint("https://soundbean-media-example.t3.storageapi.dev", "soundbean-media-example"))
      .toBe("https://soundbean-media-example.t3.storageapi.dev");
  });

  test("extractMinuteToken handles Feishu URLs with query params and bare tokens", () => {
    expect(extractMinuteToken("https://airjelly.feishu.cn/minutes/obcn1234567890ab?from=notification"))
      .toBe("obcn1234567890ab");
    expect(extractMinuteToken("obcn9876543210xy")).toBe("obcn9876543210xy");
    expect(extractMinuteToken("not a valid token!")).toBeNull();
  });

  test("parseFeishuTranscriptText parses speakers and millisecond timestamps", () => {
    const sample = [
      "Charlie 00:00:01.250",
      "我们先对齐一下安克录音豆的同步协议。",
      "李工 00:01:05.080",
      "Railway Bucket 走预签名 URL 直传即可。",
    ].join("\n");
    const parsed = parseFeishuTranscriptText(sample);
    expect(parsed.segments.length).toBe(2);
    expect(parsed.segments[0]).toEqual({
      startMs: 1250,
      endMs: 65080,
      speaker: "Charlie",
      text: "我们先对齐一下安克录音豆的同步协议。",
    });
    expect(parsed.segments[1]?.speaker).toBe("李工");
    expect(parsed.segments[1]?.startMs).toBe(65080);
    expect(parsed.fullText).toContain("Charlie：我们先对齐一下");
  });

  test("mergeNumberArrays deduplicates and sorts highlight timestamps", () => {
    expect(mergeNumberArrays([9200, 1400], [1400, 4200, -5])).toEqual([1400, 4200, 9200]);
  });

  test("safeEqualStrings and sha256Hex and invite generator", () => {
    expect(safeEqualStrings("secret-123", "secret-123")).toBe(true);
    expect(safeEqualStrings("secret-123", "secret-124")).toBe(false);
    expect(safeEqualStrings("short", "longer")).toBe(false);
    expect(sha256Hex("abc")).toHaveLength(64);
    expect(generateInviteCode(8)).toMatch(/^[A-Z2-9]{8}$/);
  });

  test("escapeHtml, speaker alias tombstoning, S3 key confinement, and origin resolution", () => {
    expect(escapeHtml(`<script>alert("x")</script>`)).toBe("&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;");
    expect(sanitizeSpeakerAliases({ spk1: "Charlie", spk2: "Bob" }, { spk1: "", spk3: "Alice" }))
      .toEqual({ spk2: "Bob", spk3: "Alice" });

    const id = "11111111-2222-3333-4444-555555555555";
    expect(isValidRecordingS3Key(id, `recordings/${id}/audio.ogg`)).toBe(true);
    expect(isValidRecordingS3Key(id, `recordings/other-id/audio.ogg`)).toBe(false);
    expect(isValidRecordingS3Key(id, `recordings/${id}/../../secret`)).toBe(false);

    expect(resolvePublicOrigin("http://0.0.0.0:3000/v1/pair/invite", { host: "evil.example" }, "soundbean-api-production.up.railway.app"))
      .toBe("https://soundbean-api-production.up.railway.app");
  });

  test("HTTP middleware rejects unauthenticated /v1/* and invalid OAuth callback parameters", async () => {
    const syncRes = await app.request("https://soundbean.local/v1/sync");
    expect(syncRes.status).toBe(401);

    const recRes = await app.request("https://soundbean.local/v1/recordings/not-a-uuid", { method: "DELETE" });
    expect(recRes.status).toBe(401);

    const oauthMissing = await app.request("https://soundbean.local/v1/feishu/oauth/callback");
    expect(oauthMissing.status).toBe(400);
    expect(await oauthMissing.text()).toContain("缺少飞书授权参数");
  });
});
