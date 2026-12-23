// Curtain cloud recognition Worker (Cloudflare Workers AI).
//
// Contract with the app:
//   POST /            raw audio bytes as the request body
//   Authorization: Bearer <WORKER_TOKEN>
//   X-Language: ja    (or en; defaults to ja)
//   -> 200 {"text": "..."}
//   -> 401 if the bearer token does not match env.WORKER_TOKEN
//
// Deploy:
//   1. Create a Worker, paste this file as its code.
//   2. Add a Workers AI binding named AI
//      (Settings -> Bindings -> Workers AI, variable name: AI).
//   3. Add a secret/variable WORKER_TOKEN with a long random value.
//   4. In Curtain settings choose "云端 Cloudflare Whisper", paste
//      the Worker URL and the same token.
//
// Free Workers AI allowance is limited (10,000 neurons/day at the
// time of writing; Whisper large-v3-turbo is ~46.63 neurons per
// audio minute, roughly 3.5 hours/day). When it runs out the app
// falls back to Apple on-device recognition per segment.

export default {
  async fetch(request, env) {
    if (request.method !== "POST") {
      return json({ error: "POST audio bytes only" }, 405);
    }
    const expected = env.WORKER_TOKEN || "";
    const auth = request.headers.get("Authorization") || "";
    if (!expected || auth !== `Bearer ${expected}`) {
      return json({ error: "unauthorized" }, 401);
    }

    const buffer = await request.arrayBuffer();
    if (!buffer || buffer.byteLength === 0) {
      return json({ error: "empty audio body" }, 400);
    }
    const language = request.headers.get("X-Language") || "ja";

    try {
      const result = await env.AI.run(
        "@cf/openai/whisper-large-v3-turbo",
        {
          audio: toBase64(buffer),
          task: "transcribe",
          language,
          vad_filter: true,
        }
      );
      return json({ text: (result && result.text) || "" });
    } catch (error) {
      return json({ error: String(error && error.message || error) }, 502);
    }
  },
};

function json(value, status = 200) {
  return new Response(JSON.stringify(value), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

// Chunked base64 so large segments do not blow the argument limit
// of String.fromCharCode(...bytes).
function toBase64(buffer) {
  const bytes = new Uint8Array(buffer);
  let binary = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode.apply(
      null,
      bytes.subarray(i, i + chunk)
    );
  }
  return btoa(binary);
}
