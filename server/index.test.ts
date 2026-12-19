import { describe, expect, test } from "bun:test";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  app,
  assertSafeExternalHttpsUrl,
  audioMimeTypeForKey,
  buildSignedMediaUrl,
  buildVhostEndpoint,
  describeFeishuMediaError,
  downloadHttpsMediaToFile,
  escapeHtml,
  extractAudioM4aWithFfmpeg,
  extractMinuteToken,
  FEISHU_SCOPES,
  FEISHU_SIMPLE_UPLOAD_LIMIT,
  generateInviteCode,
  isDefaultRecordingTitle,
  isValidRecordingS3Key,
  mergeNumberArrays,
  parseFeishuDurationMs,
  parseFeishuTranscriptText,
  proxySignedMediaGet,
  resolvePublicOrigin,
  safeEqualStrings,
  sanitizeSpeakerAliases,
  sha256Hex,
  signMediaToken,
  uploadBytesToFeishuDrive,
  verifyMediaToken,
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
    expect(isValidRecordingS3Key(id, `recordings/${id}/audio-64k.m4a`)).toBe(true);
    expect(isValidRecordingS3Key(id, `recordings/other-id/audio.ogg`)).toBe(false);
    expect(isValidRecordingS3Key(id, `recordings/${id}/../../secret`)).toBe(false);

    expect(resolvePublicOrigin("http://0.0.0.0:3000/v1/pair/invite", { host: "evil.example" }, "soundbean-api-production.up.railway.app"))
      .toBe("https://soundbean-api-production.up.railway.app");
    expect(resolvePublicOrigin("http://localhost:3000/v1/recordings/1/play-url", { host: "localhost:3000" }))
      .toBe("http://localhost:3000");
  });

  test("HTTP middleware rejects unauthenticated /v1/* and invalid OAuth callback parameters", async () => {
    const syncRes = await app.request("https://soundbean.local/v1/sync");
    expect(syncRes.status).toBe(401);

    const recRes = await app.request("https://soundbean.local/v1/recordings/not-a-uuid", { method: "DELETE" });
    expect(recRes.status).toBe(401);

    const resetRes = await app.request("https://soundbean.local/v1/factory-reset", { method: "POST" });
    expect(resetRes.status).toBe(401);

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

  test("parseFeishuDurationMs preserves exact millisecond durations including <= 100s clips", () => {
    expect(parseFeishuDurationMs("60000")).toBe(60_000);
    expect(parseFeishuDurationMs("15000")).toBe(15_000);
    expect(parseFeishuDurationMs("1061000")).toBe(1_061_000);
    expect(parseFeishuDurationMs(0)).toBe(0);
    expect(parseFeishuDurationMs(null)).toBe(0);
    expect(parseFeishuDurationMs("invalid")).toBe(0);

    const id = "11111111-2222-3333-4444-555555555555";
    expect(isValidRecordingS3Key(id, `recordings/${id}/audio.m4a`)).toBe(true);
    expect(isValidRecordingS3Key(id, `recordings/${id}/audio.mp4`)).toBe(true);
    expect(isValidRecordingS3Key(id, `recordings/${id}/audio.mp3`)).toBe(true);
    expect(isValidRecordingS3Key(id, `recordings/${id}/audio.aac`)).toBe(true);
  });

  test("downloadHttpsMediaToFile enforces HTTPS, blocks internal SSRF hosts/redirects, and caps maxBytes", async () => {
    expect(() => assertSafeExternalHttpsUrl("https://localhost/a.mp4")).toThrow("media_url_unsafe_host");
    expect(() => assertSafeExternalHttpsUrl("https://169.254.169.254/latest/meta-data")).toThrow("media_url_unsafe_host");
    expect(() => assertSafeExternalHttpsUrl("https://postgres.railway.internal:5432/")).toThrow("media_url_unsafe_host");
    expect(() => assertSafeExternalHttpsUrl("https://[fe80::1]/a.mp4")).toThrow("media_url_unsafe_host");

    expect(describeFeishuMediaError({ message: "FEISHU_NOT_CONNECTED" }).status).toBe(403);
    expect(describeFeishuMediaError({ feishuCode: 2091003, message: "not ready" }).status).toBe(409);
    expect(describeFeishuMediaError({ feishuCode: 2091004, message: "deleted" }).status).toBe(404);
    expect(describeFeishuMediaError({ feishuCode: 2091005, message: "denied" }).status).toBe(403);

    const dir = await mkdtemp(join(tmpdir(), "sb-dl-test-"));
    try {
      const dst = join(dir, "clip.bin");
      await expect(downloadHttpsMediaToFile("http://insecure.example/a.mp4", dst)).rejects.toThrow("media_url_must_be_https");

      const ssrfRedirectFetch = (async () =>
        new Response(null, { status: 302, headers: { location: "http://127.0.0.1:8080/secret" } })) as unknown as typeof fetch;
      await expect(downloadHttpsMediaToFile("https://cdn.feishu.cn/start.m4a", dst, 1024, ssrfRedirectFetch)).rejects.toThrow(
        "media_url_must_be_https"
      );

      let hops = 0;
      const validRedirectFetch = (async () => {
        hops += 1;
        if (hops === 1) {
          return new Response(null, { status: 302, headers: { location: "https://media.feishu.cn/final.m4a" } });
        }
        return new Response(new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]), { status: 200 });
      }) as unknown as typeof fetch;
      const written = await downloadHttpsMediaToFile("https://cdn.feishu.cn/clip.m4a", dst, 1024, validRedirectFetch);
      expect(written).toBe(8);
      expect(hops).toBe(2);
      const saved = await readFile(dst);
      expect([...saved]).toEqual([1, 2, 3, 4, 5, 6, 7, 8]);

      const okFetch = (async () =>
        new Response(new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]), { status: 200 })) as unknown as typeof fetch;
      await expect(downloadHttpsMediaToFile("https://cdn.feishu.cn/huge.mp4", dst, 4, okFetch)).rejects.toThrow(
        "media_exceeds_size_limit"
      );
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });

  test("extractAudioM4aWithFfmpeg strips video from MP4 and transcodes non-AAC audio into valid faststart M4A", async () => {
    const ffmpeg = Bun.which("ffmpeg");
    if (!ffmpeg) return;
    const dir = await mkdtemp(join(tmpdir(), "sb-ffmpeg-test-"));
    try {
      const videoMp4 = join(dir, "meeting.mp4");
      const outCopyM4a = join(dir, "from_mp4.m4a");
      const wavIn = join(dir, "pcm.wav");
      const outTranscodeM4a = join(dir, "from_wav.m4a");

      // 1. Synthesize a 0.6s MP4 video (H.264/MPEG4 + AAC) simulating Feishu video conference recording
      const genMp4 = Bun.spawnSync([
        ffmpeg,
        "-y",
        "-f",
        "lavfi",
        "-i",
        "color=c=black:s=160x120:d=0.6",
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=440:duration=0.6",
        "-c:v",
        "mpeg4",
        "-c:a",
        "aac",
        "-shortest",
        videoMp4,
      ]);
      expect(genMp4.exitCode).toBe(0);

      const copySize = await extractAudioM4aWithFfmpeg(videoMp4, outCopyM4a, ffmpeg);
      expect(copySize).toBeGreaterThan(128);
      const m4aHeader1 = await readFile(outCopyM4a);
      expect(Buffer.from(m4aHeader1.subarray(4, 8)).toString("ascii")).toBe("ftyp");
      const moovOffset1 = Buffer.from(m4aHeader1).indexOf("moov");
      const mdatOffset1 = Buffer.from(m4aHeader1).indexOf("mdat");
      expect(moovOffset1).toBeGreaterThan(0);
      expect(moovOffset1).toBeLessThan(mdatOffset1);

      // 2. Synthesize a raw PCM WAV -> 64kbps mono faststart M4A
      const genWav = Bun.spawnSync([
        ffmpeg,
        "-y",
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=520:duration=0.5",
        "-c:a",
        "pcm_s16le",
        wavIn,
      ]);
      expect(genWav.exitCode).toBe(0);

      const transcodeSize = await extractAudioM4aWithFfmpeg(wavIn, outTranscodeM4a, ffmpeg);
      expect(transcodeSize).toBeGreaterThan(128);
      const m4aHeader2 = await readFile(outTranscodeM4a);
      expect(Buffer.from(m4aHeader2.subarray(4, 8)).toString("ascii")).toBe("ftyp");
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });

  test("same-origin HMAC /media/:id signs and verifies method, key, expiry, and MIME types", async () => {
    const id = "11111111-2222-3333-4444-555555555555";
    const key = `recordings/${id}/audio.m4a`;
    const secret = "unit_test_media_secret_key_0123456789";
    const urlStr = buildSignedMediaUrl("https://soundbean-api-production.up.railway.app", id, "GET", key, 3600, secret);
    const parsed = new URL(urlStr);
    expect(parsed.origin).toBe("https://soundbean-api-production.up.railway.app");
    expect(parsed.pathname).toBe(`/media/${id}`);
    const exp = Number(parsed.searchParams.get("exp"));
    const sig = parsed.searchParams.get("sig") || "";

    expect(verifyMediaToken({ id, method: "GET", key, exp, sig }, secret)).toBe(true);
    expect(verifyMediaToken({ id, method: "PUT", key, exp, sig }, secret)).toBe(false);
    expect(verifyMediaToken({ id, method: "GET", key: `recordings/${id}/audio.ogg`, exp, sig }, secret)).toBe(false);
    expect(verifyMediaToken({ id, method: "GET", key, exp, sig, nowSec: exp + 1 }, secret)).toBe(false);
    expect(signMediaToken({ id: id.toUpperCase(), method: "GET", key, exp }, secret)).toBe(sig);
    expect(audioMimeTypeForKey(key)).toBe("audio/mp4");
    expect(audioMimeTypeForKey(`recordings/${id}/audio.ogg`)).toBe("audio/ogg");

    const unsignedRes = await app.request(`https://soundbean.local/media/${id}?key=${encodeURIComponent(key)}&exp=${exp}&sig=deadbeef`);
    expect(unsignedRes.status).toBe(403);
    const unsignedPut = await app.request(`https://soundbean.local/media/${id}?key=${encodeURIComponent(key)}&exp=${exp}&sig=deadbeef`, {
      method: "PUT",
      body: new Uint8Array([1, 2, 3]),
    });
    expect(unsignedPut.status).toBe(403);

    // Validly signed PUT enforces Content-Length limit (413) and empty body check (400)
    const prevSecret = Bun.env.MEDIA_SIGNING_SECRET;
    Bun.env.MEDIA_SIGNING_SECRET = secret;
    try {
      const signedPutUrl = buildSignedMediaUrl("https://soundbean.local", id, "PUT", key, 300, secret);
      const tooBigPut = await app.request(signedPutUrl, {
        method: "PUT",
        headers: { "content-length": String(600 * 1024 * 1024) },
        body: new Uint8Array([1]),
      });
      expect(tooBigPut.status).toBe(413);

      const emptyPut = await app.request(signedPutUrl, { method: "PUT" });
      expect(emptyPut.status).toBe(400);
    } finally {
      if (prevSecret === undefined) delete Bun.env.MEDIA_SIGNING_SECRET;
      else Bun.env.MEDIA_SIGNING_SECRET = prevSecret;
    }

    // proxySignedMediaGet forwards Range / If-Range / identity encoding, passes 206 & 416, and handles scrub AbortError cleanly
    let seenHeaders: Headers | null = null;
    const rangeRes = await proxySignedMediaGet(
      new Request(`https://soundbean.local/media/${id}`, {
        headers: { Range: "bytes=0-1023", "If-Range": '"etag-abc"' },
      }),
      key,
      "https://mock-s3.example/audio.m4a",
      (async (_url: any, init?: RequestInit) => {
        seenHeaders = new Headers(init?.headers);
        return new Response(new Uint8Array([0x00, 0x00, 0x00, 0x20]), {
          status: 206,
          headers: {
            "content-type": "application/octet-stream",
            "content-range": "bytes 0-3/10000",
            "content-length": "4",
            etag: '"etag-abc"',
          },
        });
      }) as unknown as typeof fetch
    );
    expect(rangeRes.status).toBe(206);
    expect(seenHeaders!.get("range")).toBe("bytes=0-1023");
    expect(seenHeaders!.get("if-range")).toBe('"etag-abc"');
    expect(seenHeaders!.get("accept-encoding")).toBe("identity");
    expect(rangeRes.headers.get("content-type")).toBe("audio/mp4");
    expect(rangeRes.headers.get("content-range")).toBe("bytes 0-3/10000");
    expect(rangeRes.headers.get("accept-ranges")).toBe("bytes");

    const res416 = await proxySignedMediaGet(
      new Request(`https://soundbean.local/media/${id}`, { headers: { Range: "bytes=99999-100000" } }),
      key,
      "https://mock-s3.example/audio.m4a",
      (async () =>
        new Response("Range Not Satisfiable", {
          status: 416,
          headers: { "content-range": "bytes */10000" },
        })) as unknown as typeof fetch
    );
    expect(res416.status).toBe(416);
    expect(res416.headers.get("content-range")).toBe("bytes */10000");

    const abortCtrl = new AbortController();
    abortCtrl.abort();
    const abortedRes = await proxySignedMediaGet(
      new Request(`https://soundbean.local/media/${id}`, { signal: abortCtrl.signal }),
      key,
      "https://mock-s3.example/audio.m4a",
      (async () => {
        const err = new Error("Aborted");
        err.name = "AbortError";
        throw err;
      }) as unknown as typeof fetch
    );
    expect(abortedRes.status).toBe(499);
  });
});
