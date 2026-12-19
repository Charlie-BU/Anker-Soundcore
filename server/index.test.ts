import { describe, expect, test } from "bun:test";
import {
  app,
  buildVhostEndpoint,
  escapeHtml,
  extractMinuteToken,
  FEISHU_SCOPES,
  FEISHU_SIMPLE_UPLOAD_LIMIT,
  generateInviteCode,
  isDefaultRecordingTitle,
  isValidRecordingS3Key,
  mergeNumberArrays,
  parseFeishuTranscriptText,
  resolvePublicOrigin,
  safeEqualStrings,
  sanitizeSpeakerAliases,
  sha256Hex,
  uploadBytesToFeishuDrive,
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

  test("isDefaultRecordingTitle detects timestamp/default names while preserving custom titles", () => {
    expect(isDefaultRecordingTitle("2026-12-19 13:24")).toBe(true);
    expect(isDefaultRecordingTitle("实时录音 12:30")).toBe(true);
    expect(isDefaultRecordingTitle("录音 1796438154")).toBe(true);
    expect(isDefaultRecordingTitle("飞书妙记 abc123")).toBe(true);
    expect(isDefaultRecordingTitle("Q4 架构评审结论")).toBe(false);
    expect(isDefaultRecordingTitle("2026-12-19 Q4 架构评审")).toBe(false);
    expect(isDefaultRecordingTitle("录音 方案评审")).toBe(false);
    expect(FEISHU_SCOPES).toContain("minutes:minutes.media:export");
    expect(FEISHU_SCOPES).toContain("minutes:minutes.upload:write");
    expect(FEISHU_SCOPES).not.toContain("minutes:minutes.media:read");
  });

  test("uploadBytesToFeishuDrive resolves root folder token and uses upload_all <= 20MB / 3-step chunked > 20MB", async () => {
    // 1. Small file (<= 20MB) -> root_folder/meta -> single-shot upload_all with non-empty parent_node
    const smallCalls: string[] = [];
    let smallParentNode = "";
    const smallFetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = String(input);
      smallCalls.push(url);
      if (url.endsWith("/drive/explorer/v2/root_folder/meta")) {
        return new Response(JSON.stringify({ code: 0, data: { token: "fldcnRoot123" } }), { status: 200 });
      }
      const fd = init?.body as FormData;
      smallParentNode = String(fd.get("parent_node") || "");
      return new Response(JSON.stringify({ code: 0, data: { file_token: "ft_small_001" } }), { status: 200 });
    }) as typeof fetch;
    const smallToken = await uploadBytesToFeishuDrive(
      new Uint8Array(1024),
      "memo.ogg",
      "u-token",
      smallFetch,
      "https://mock.feishu"
    );
    expect(smallToken).toBe("ft_small_001");
    expect(smallParentNode).toBe("fldcnRoot123");
    expect(smallCalls).toEqual([
      "https://mock.feishu/drive/explorer/v2/root_folder/meta",
      "https://mock.feishu/drive/v1/files/upload_all",
    ]);

    // 2. Large file (> 20MB, 21MB across 6 x 4MB chunks) -> root_folder/meta -> prepare -> 6x part -> finish
    const largeSize = FEISHU_SIMPLE_UPLOAD_LIMIT + 1024 * 1024; // 21 MB
    const largeBytes = new Uint8Array(largeSize);
    const chunkBlockSize = 4 * 1024 * 1024;
    const expectedBlocks = Math.ceil(largeSize / chunkBlockSize); // 6
    const seenSteps: string[] = [];
    let uploadedPartBytes = 0;
    let prepareParentNode = "";

    const largeFetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const url = String(input);
      if (url.endsWith("/drive/explorer/v2/root_folder/meta")) {
        seenSteps.push("root_meta");
        return new Response(JSON.stringify({ code: 0, data: { token: "fldcnRootLarge" } }), { status: 200 });
      }
      if (url.endsWith("/upload_prepare")) {
        const body = JSON.parse(String(init?.body || "{}"));
        prepareParentNode = String(body.parent_node || "");
        seenSteps.push("prepare");
        return new Response(
          JSON.stringify({ code: 0, data: { upload_id: "up_999", block_size: chunkBlockSize, block_num: expectedBlocks } }),
          { status: 200 }
        );
      }
      if (url.endsWith("/upload_part")) {
        const fd = init?.body as FormData;
        const seq = String(fd.get("seq"));
        const sz = Number(fd.get("size"));
        seenSteps.push(`part:${seq}`);
        uploadedPartBytes += sz;
        return new Response(JSON.stringify({ code: 0, data: {} }), { status: 200 });
      }
      if (url.endsWith("/upload_finish")) {
        seenSteps.push("finish");
        return new Response(JSON.stringify({ code: 0, data: { file_token: "ft_large_21mb" } }), { status: 200 });
      }
      return new Response("unexpected", { status: 404 });
    }) as typeof fetch;

    const largeToken = await uploadBytesToFeishuDrive(
      largeBytes,
      "long_meeting.ogg",
      "u-token",
      largeFetch,
      "https://mock.feishu"
    );
    expect(largeToken).toBe("ft_large_21mb");
    expect(prepareParentNode).toBe("fldcnRootLarge");
    expect(uploadedPartBytes).toBe(largeSize);
    expect(seenSteps).toEqual(["root_meta", "prepare", "part:0", "part:1", "part:2", "part:3", "part:4", "part:5", "finish"]);
  });
});
