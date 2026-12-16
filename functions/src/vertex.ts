/**
 * Vertex-AI-Aufrufe via REST (Embeddings, Reranking, Gemini Generation).
 * Wir nutzen den Standard-Service-Account der Cloud Function
 * (Application Default Credentials) für Auth.
 */

import { GoogleAuth } from "google-auth-library";

const PROJECT_ID = process.env.GCLOUD_PROJECT ?? "aktenwerk-88c35";
const EMBED_LOCATION = "europe-west1";
const EMBEDDING_MODEL = "text-multilingual-embedding-002";
const GEN_LOCATION = process.env.GEN_LOCATION ?? "europe-west1";
export const GEN_MODEL_FAST = process.env.GEN_MODEL_FAST ?? "gemini-2.5-flash";
export const GEN_MODEL_PRO = process.env.GEN_MODEL_PRO ?? "gemini-3.1-pro-preview";
export const GEN_MODEL_OCR = "gemini-2.5-flash";
const GEN_MODEL_FALLBACK = "gemini-2.5-flash";
const RANKING_MODEL = "semantic-ranker-default@latest";

export type EmbeddingTaskType = "RETRIEVAL_DOCUMENT" | "RETRIEVAL_QUERY";

let cachedToken: string | undefined;
let cachedTokenExpiresAt = 0;

async function getAuthHeader(forceRefresh = false): Promise<string> {
  const now = Date.now();
  if (
    !forceRefresh &&
    cachedToken &&
    cachedTokenExpiresAt > now + 60_000
  ) {
    return `Bearer ${cachedToken}`;
  }
  const auth = new GoogleAuth({
    scopes: ["https://www.googleapis.com/auth/cloud-platform"],
  });
  const client = await auth.getClient();
  const tokenResp = await client.getAccessToken();
  if (!tokenResp.token) {
    throw new Error("Kein Access-Token von ADC erhalten.");
  }
  cachedToken = tokenResp.token;
  cachedTokenExpiresAt = (tokenResp.res?.data?.expires_in as number | undefined)
    ? now + (tokenResp.res!.data.expires_in as number) * 1000
    : now + 30 * 60_000;
  return `Bearer ${cachedToken}`;
}

function invalidateTokenCache(): void {
  cachedToken = undefined;
  cachedTokenExpiresAt = 0;
}

/**
 * Embedded Texte mit `text-multilingual-embedding-002` (768 Dimensionen,
 * optimiert für deutsche Fachtexte & Normen).
 *
 * WICHTIG:
 * - Beim Indexieren von Norm-Chunks: `taskType = "RETRIEVAL_DOCUMENT"`
 * - Beim Suchen einer Nutzerfrage:   `taskType = "RETRIEVAL_QUERY"`
 */
export async function embedTexts(
  texts: string[],
  taskType: EmbeddingTaskType = "RETRIEVAL_DOCUMENT"
): Promise<number[][]> {
  if (texts.length === 0) return [];
  const url = `https://${EMBED_LOCATION}-aiplatform.googleapis.com/v1/projects/${PROJECT_ID}/locations/${EMBED_LOCATION}/publishers/google/models/${EMBEDDING_MODEL}:predict`;

  const out: number[][] = [];
  for (let i = 0; i < texts.length; i += 12) {
    const batch = texts.slice(i, i + 12);
    const body = {
      instances: batch.map((content) => ({
        content,
        task_type: taskType,
      })),
    };
    const data = await fetchWithRetry(url, body, "Embedding");
    const predictions =
      (data as { predictions?: { embeddings?: { values: number[] } }[] })
        .predictions ?? [];
    for (const p of predictions) {
      const values = p.embeddings?.values;
      if (!values) throw new Error("Embedding-Antwort ohne values");
      out.push(values);
    }
  }
  return out;
}

export interface RankCandidate {
  id: string;
  title: string;
  content: string;
}

export interface RankedResult {
  id: string;
  score: number;
}

/**
 * Ruft die Vertex AI Ranking API (`semantic-ranker-default@latest`) auf,
 * um die aus Firestore geladenen Kandidaten-Chunks mittels Cross-Encoder
 * präzise nach Relevanz zur Frage neu zu sortieren.
 */
export async function rerankCandidates(
  query: string,
  candidates: RankCandidate[],
  topN: number
): Promise<RankedResult[]> {
  if (candidates.length === 0) return [];
  if (candidates.length === 1) {
    return [{ id: candidates[0].id, score: 1.0 }];
  }

  const url = `https://discoveryengine.googleapis.com/v1/projects/${PROJECT_ID}/locations/global/rankingConfigs/default_ranking_config:rank`;
  const body = {
    model: RANKING_MODEL,
    query: query.slice(0, 2000),
    records: candidates.slice(0, 100).map((c) => ({
      id: c.id,
      title: c.title.slice(0, 300),
      content: c.content.slice(0, 4000),
    })),
    topN: Math.min(topN, candidates.length),
    ignoreRecordDetailsInResponse: true,
  };

  try {
    const auth = await getAuthHeader();
    const resp = await fetch(url, {
      method: "POST",
      headers: {
        Authorization: auth,
        "Content-Type": "application/json",
        "X-Goog-User-Project": PROJECT_ID,
      },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(10_000),
    });
    if (!resp.ok) {
      return candidates.slice(0, topN).map((c, idx) => ({
        id: c.id,
        score: Math.max(0.1, 1 - idx * 0.03),
      }));
    }
    const data = (await resp.json()) as {
      records?: { id: string; score?: number }[];
    };
    const records = data.records ?? [];
    if (records.length === 0) {
      return candidates.slice(0, topN).map((c, idx) => ({
        id: c.id,
        score: Math.max(0.1, 1 - idx * 0.03),
      }));
    }
    return records.map((r) => ({
      id: r.id,
      score: typeof r.score === "number" ? r.score : 0.5,
    }));
  } catch {
    // Graceful Fallback, falls Ranking-API kurzzeitig nicht erreichbar ist
    return candidates.slice(0, topN).map((c, idx) => ({
      id: c.id,
      score: Math.max(0.1, 1 - idx * 0.03),
    }));
  }
}

/**
 * POST mit exponentiellem Backoff bei 429/503/500 UND bei Netzwerk-Fehlern
 * ("fetch failed", ECONNRESET, ETIMEDOUT, …). Wartet 2s, 4s, 8s, 16s, 32s.
 */
async function fetchWithRetry(
  url: string,
  body: unknown,
  label: string,
  maxAttempts = 5
): Promise<unknown> {
  let lastErr = "";
  for (let attempt = 0; attempt < maxAttempts; attempt++) {
    try {
      const auth = await getAuthHeader(attempt > 0);
      const resp = await fetch(url, {
        method: "POST",
        headers: { Authorization: auth, "Content-Type": "application/json" },
        body: JSON.stringify(body),
      });
      if (resp.ok) {
        return await resp.json();
      }
      const text = await resp.text();
      lastErr = `${resp.status}: ${text.slice(0, 300)}`;
      if (resp.status === 401) {
        invalidateTokenCache();
      }
      const retriable =
        resp.status === 401 ||
        resp.status === 429 ||
        resp.status === 503 ||
        resp.status === 500;
      if (!retriable || attempt === maxAttempts - 1) {
        throw new Error(`${label} fehlgeschlagen (${lastErr})`);
      }
    } catch (err) {
      const isFetchEx =
        err instanceof Error &&
        (err.message.includes("fetch failed") ||
          err.message.includes("ECONNRESET") ||
          err.message.includes("ETIMEDOUT") ||
          err.message.includes("ENOTFOUND") ||
          err.message.includes("EAI_AGAIN"));
      if (!isFetchEx) {
        throw err;
      }
      lastErr = `network: ${(err as Error).message}`;
      if (attempt === maxAttempts - 1) {
        throw new Error(`${label} fehlgeschlagen (${lastErr})`);
      }
    }
    const baseMs = 2000 * Math.pow(2, attempt);
    const jitter = Math.floor(Math.random() * 1000);
    await new Promise((r) => setTimeout(r, baseMs + jitter));
  }
  throw new Error(
    `${label} fehlgeschlagen nach ${maxAttempts} Versuchen (${lastErr})`
  );
}

export interface ChatAnhangPayload {
  mimeType: string;
  base64Data: string;
}

export interface AnswerArgs {
  system: string;
  historie?: { rolle: string; text: string }[];
  userPrompt: string;
  anhaenge?: ChatAnhangPayload[];
  temperature?: number;
  maxOutputTokens?: number;
  responseMimeType?: string;
  model?: string;
  thinkingBudget?: number;
}

/**
 * Ruft Gemini via Vertex AI auf und liefert den Antworttext zurück.
 * Standardmäßig werden Gemini 3.8 Flash (FAST) bzw. Gemini 3.1 Pro (Standard)
 * über den Global-Endpoint angesprochen, mit automatischem Fallback auf
 * Gemini 2.5 Flash (EU-Multi-Region) bei 429/503/404.
 */
export async function generateAnswer(args: AnswerArgs): Promise<string> {
  const contents: { role: string; parts: unknown[] }[] = [];
  for (const turn of args.historie ?? []) {
    const role = turn.rolle === "user" ? "user" : "model";
    if (turn.text && turn.text.trim().length > 0) {
      contents.push({ role, parts: [{ text: turn.text }] });
    }
  }

  const userParts: unknown[] = [{ text: args.userPrompt }];
  if (args.anhaenge && args.anhaenge.length > 0) {
    for (const a of args.anhaenge) {
      if (a.base64Data && a.mimeType) {
        userParts.push({
          inlineData: {
            mimeType: a.mimeType,
            data: a.base64Data,
          },
        });
      }
    }
  }

  contents.push({ role: "user", parts: userParts });

  const body = {
    systemInstruction: { role: "system", parts: [{ text: args.system }] },
    contents,
    generationConfig: {
      temperature: args.temperature ?? 0.15,
      maxOutputTokens: args.maxOutputTokens ?? 8192,
      ...(args.responseMimeType
        ? { responseMimeType: args.responseMimeType }
        : {}),
      ...(typeof args.thinkingBudget === "number"
        ? { thinkingConfig: { thinkingBudget: args.thinkingBudget } }
        : {}),
    },
  };

  const requestedModel = args.model ?? GEN_MODEL_FAST;
  const rawTargets: { model: string; location: string }[] = [];

  if (requestedModel.startsWith("gemini-3")) {
    rawTargets.push(
      { model: requestedModel, location: "global" },
      { model: GEN_MODEL_FALLBACK, location: GEN_LOCATION },
      { model: GEN_MODEL_FALLBACK, location: "europe-west4" },
      { model: GEN_MODEL_FALLBACK, location: "global" }
    );
  } else {
    for (const loc of Array.from(
      new Set([GEN_LOCATION, "europe-west4", "europe-west3", "global"])
    )) {
      rawTargets.push({ model: requestedModel, location: loc });
    }
  }
  const seenTargetKeys = new Set<string>();
  const targets = rawTargets.filter((t) => {
    const k = `${t.model}@${t.location}`;
    if (seenTargetKeys.has(k)) return false;
    seenTargetKeys.add(k);
    return true;
  });

  let lastStatus = 0;
  let lastErrText = "";

  for (let i = 0; i < targets.length; i++) {
    const { model, location: loc } = targets[i];
    const host =
      loc === "global"
        ? "aiplatform.googleapis.com"
        : `${loc}-aiplatform.googleapis.com`;
    const url = `https://${host}/v1/projects/${PROJECT_ID}/locations/${loc}/publishers/google/models/${model}:generateContent`;

    // Bis zu 2 Versuche pro Ziel bei 429/503/500 oder Netzwerkfehler
    for (let attempt = 0; attempt < 2; attempt++) {
      let resp: Response;
      try {
        const auth = await getAuthHeader(attempt > 0);
        resp = await fetch(url, {
          method: "POST",
          headers: { Authorization: auth, "Content-Type": "application/json" },
          body: JSON.stringify(body),
          signal: AbortSignal.timeout(65_000),
        });
      } catch (netErr) {
        lastStatus = 0;
        lastErrText = netErr instanceof Error ? netErr.message : String(netErr);
        if (attempt === 0) {
          await new Promise((r) => setTimeout(r, 800));
          continue;
        }
        break;
      }
      if (resp.ok) {
        const data = (await resp.json()) as {
          candidates?: {
            content?: { parts?: { text?: string; thought?: boolean }[] };
          }[];
        };
        const cand = data.candidates?.[0];
        return (
          cand?.content?.parts
            ?.filter((p) => !p.thought)
            .map((p) => p.text ?? "")
            .join("") ?? ""
        );
      }

      lastStatus = resp.status;
      lastErrText = await resp.text();
      if (resp.status === 401) {
        invalidateTokenCache();
      }

      // Bei 404 (Modell in dieser Region nicht verfügbar) direkt nächstes Ziel versuchen
      if (resp.status === 404 && i < targets.length - 1) {
        break;
      }

      const retriable =
        resp.status === 429 ||
        resp.status === 503 ||
        resp.status === 500 ||
        resp.status === 401;
      if (!retriable) {
        throw new Error(
          `Gemini-Aufruf fehlgeschlagen (${lastStatus}): ${lastErrText.slice(0, 500)}`
        );
      }

      // Bei 429/503 kurz warten und ggf. sofort auf das nächste Ziel ausweichen
      if (attempt === 0 && i < targets.length - 1 && resp.status === 429) {
        await new Promise((r) => setTimeout(r, 600));
        break;
      }
      await new Promise((r) => setTimeout(r, 1500 * (attempt + 1)));
    }
  }

  throw new Error(
    `Gemini-Aufruf fehlgeschlagen (${lastStatus}): ${lastErrText.slice(0, 500)}`
  );
}

/**
 * Streamt die Gemini-Antwort via Vertex AI `:streamGenerateContent?alt=sse`
 * und ruft `onDelta` für jedes eingehende Text-Fragment auf.
 * Gibt am Ende den vollständigen zusammengesetzten Antworttext zurück.
 */
export async function generateAnswerStream(
  args: AnswerArgs,
  onDelta: (chunk: string) => void
): Promise<string> {
  const contents: { role: string; parts: unknown[] }[] = [];
  for (const turn of args.historie ?? []) {
    const role = turn.rolle === "user" ? "user" : "model";
    if (turn.text && turn.text.trim().length > 0) {
      contents.push({ role, parts: [{ text: turn.text }] });
    }
  }

  const userParts: unknown[] = [{ text: args.userPrompt }];
  if (args.anhaenge && args.anhaenge.length > 0) {
    for (const a of args.anhaenge) {
      if (a.base64Data && a.mimeType) {
        userParts.push({
          inlineData: {
            mimeType: a.mimeType,
            data: a.base64Data,
          },
        });
      }
    }
  }
  contents.push({ role: "user", parts: userParts });

  const body = {
    systemInstruction: { role: "system", parts: [{ text: args.system }] },
    contents,
    generationConfig: {
      temperature: args.temperature ?? 0.15,
      maxOutputTokens: args.maxOutputTokens ?? 8192,
      ...(args.responseMimeType
        ? { responseMimeType: args.responseMimeType }
        : {}),
      ...(typeof args.thinkingBudget === "number"
        ? { thinkingConfig: { thinkingBudget: args.thinkingBudget } }
        : {}),
    },
  };

  const requestedModel = args.model ?? GEN_MODEL_FAST;
  const rawTargets: { model: string; location: string }[] = [];
  if (requestedModel.startsWith("gemini-3")) {
    rawTargets.push(
      { model: requestedModel, location: "global" },
      { model: GEN_MODEL_FALLBACK, location: GEN_LOCATION },
      { model: GEN_MODEL_FALLBACK, location: "europe-west4" },
      { model: GEN_MODEL_FALLBACK, location: "global" }
    );
  } else {
    for (const loc of Array.from(
      new Set([GEN_LOCATION, "europe-west4", "europe-west3", "global"])
    )) {
      rawTargets.push({ model: requestedModel, location: loc });
    }
  }
  const seenStreamKeys = new Set<string>();
  const targets = rawTargets.filter((t) => {
    const k = `${t.model}@${t.location}`;
    if (seenStreamKeys.has(k)) return false;
    seenStreamKeys.add(k);
    return true;
  });

  let lastStatus = 0;
  let lastErrText = "";

  for (let i = 0; i < targets.length; i++) {
    const { model, location: loc } = targets[i];
    const host =
      loc === "global"
        ? "aiplatform.googleapis.com"
        : `${loc}-aiplatform.googleapis.com`;
    const url = `https://${host}/v1/projects/${PROJECT_ID}/locations/${loc}/publishers/google/models/${model}:streamGenerateContent?alt=sse`;

    for (let attempt = 0; attempt < 2; attempt++) {
      let resp: Response;
      try {
        const auth = await getAuthHeader(attempt > 0);
        resp = await fetch(url, {
          method: "POST",
          headers: { Authorization: auth, "Content-Type": "application/json" },
          body: JSON.stringify(body),
          signal: AbortSignal.timeout(90_000),
        });
      } catch (netErr) {
        lastStatus = 0;
        lastErrText = netErr instanceof Error ? netErr.message : String(netErr);
        if (attempt === 0) {
          await new Promise((r) => setTimeout(r, 800));
          continue;
        }
        break;
      }

      if (resp.ok && resp.body) {
        const reader = resp.body.getReader();
        const decoder = new TextDecoder();
        let sseBuf = "";
        let fullText = "";

        const processSseLine = (rawLine: string) => {
          const line = rawLine.trim();
          if (!line.startsWith("data:")) return;
          const jsonStr = line.slice(5).trim();
          if (!jsonStr || jsonStr === "[DONE]") return;
          try {
            const parsed = JSON.parse(jsonStr) as {
              candidates?: {
                content?: { parts?: { text?: string; thought?: boolean }[] };
              }[];
            };
            const piece =
              parsed.candidates?.[0]?.content?.parts
                ?.filter((p) => !p.thought)
                .map((p) => p.text ?? "")
                .join("") ?? "";
            if (piece) {
              fullText += piece;
              onDelta(piece);
            }
          } catch {
            // Unvollständiges/nicht-JSON-Fragment überspringen
          }
        };

        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          sseBuf += decoder.decode(value, { stream: true });
          let nlIdx: number;
          while ((nlIdx = sseBuf.indexOf("\n")) !== -1) {
            processSseLine(sseBuf.slice(0, nlIdx));
            sseBuf = sseBuf.slice(nlIdx + 1);
          }
        }
        sseBuf += decoder.decode();
        if (sseBuf.trim()) processSseLine(sseBuf);
        return fullText;
      }

      lastStatus = resp.status;
      lastErrText = await resp.text();
      if (resp.status === 401) invalidateTokenCache();
      if (resp.status === 404 && i < targets.length - 1) break;

      const retriable =
        resp.status === 429 ||
        resp.status === 503 ||
        resp.status === 500 ||
        resp.status === 401;
      if (!retriable) {
        throw new Error(
          `Gemini-Stream fehlgeschlagen (${lastStatus}): ${lastErrText.slice(0, 500)}`
        );
      }
      if (attempt === 0 && i < targets.length - 1 && resp.status === 429) {
        await new Promise((r) => setTimeout(r, 600));
        break;
      }
      await new Promise((r) => setTimeout(r, 1500 * (attempt + 1)));
    }
  }

  throw new Error(
    `Gemini-Stream fehlgeschlagen (${lastStatus}): ${lastErrText.slice(0, 500)}`
  );
}
