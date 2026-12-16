/**
 * Aktenwerk RAG-Backend für die Normen-Bibliothek (Hybrid Search + Vertex AI Reranker).
 *
 * Funktionen:
 *  - `indexNormPdf` (Firestore-Trigger): Wird ausgelöst, sobald die App
 *    ein Dokument unter `norm_pdfs/{key}` mit `status='pending'` schreibt.
 *    Lädt die hinterlegte PDF aus Firebase Storage, extrahiert seitenweise
 *    Text inkl. Markdown-Tabellen (`| Spalte 1 | Spalte 2 |`), erzeugt
 *    kontextangereicherte Multilingual-Embeddings (`RETRIEVAL_DOCUMENT`)
 *    und legt jeden Chunk unter `norm_chunks/{chunkId}` ab.
 *
 *  - `normChat` / `normChatHttp`:
 *    1. Bettet Suchanfragen mit `RETRIEVAL_QUERY` in `text-multilingual-embedding-002` ein.
 *    2. Führt eine Hybrid-Suche durch (Firestore Vector Search + gezielter Abruf
 *       explizit genannter DIN-/EN-/ISO-/VOB-Normen).
 *    3. Sortiert die Kandidaten über die **Vertex AI Ranking API**
 *       (`semantic-ranker-default@latest`) + lexikalischem Fachbegriff-Boost
 *       präzise nach Relevanz.
 *    4. Generiert die fundierte Antwort mit Gemini 3.5 Flash inkl. exakter
 *       Quellen-Zitate für Klick-Highlighting.
 */

import { initializeApp } from "firebase-admin/app";
import { FieldValue, getFirestore } from "firebase-admin/firestore";
import { getStorage } from "firebase-admin/storage";
import { onCall, HttpsError, CallableRequest, onRequest, Request } from "firebase-functions/v2/https";
import { onDocumentWritten, FirestoreEvent, Change, DocumentSnapshot } from "firebase-functions/v2/firestore";
import { getAuth } from "firebase-admin/auth";
import type { Response } from "express";
import { setGlobalOptions } from "firebase-functions/v2";
import * as logger from "firebase-functions/logger";

import {
  embedTexts,
  generateAnswer,
  generateAnswerStream,
  rerankCandidates,
  RankCandidate,
  GEN_MODEL_FAST,
  GEN_MODEL_OCR,
  GEN_MODEL_PRO,
} from "./vertex";
import { extractPdfChunks } from "./pdf";

setGlobalOptions({ region: "europe-west1", maxInstances: 5 });

initializeApp();

const VECTOR_CANDIDATES_K = 24;
const FINAL_TOP_K = 10;
const EMBEDDING_DIMS = 768;

/**
 * Extrahiert normalisierte Norm-Kennungen aus einem Text oder Normtitel
 * (z.B. "DIN EN 1090-2" -> ["din en 1090-2", "1090-2", "1090", "en 1090-2"]).
 */
function extractNormTokens(input: string): string[] {
  const low = input.toLowerCase();
  const tokens = new Set<string>();

  const normRegex =
    /\b(?:din\s+en\s+iso|din\s+en|din\s+iso|din|en\s+iso|en|iso|vob\s*\/?\s*[abc]|asr|etag|ead|ral|trgs|trbs|dvgw|vdi|vde|zdb|bki|mo)[-\s./]*([a-z0-9]+(?:[-./][a-z0-9]+)*)/gi;
  let m: RegExpExecArray | null;
  while ((m = normRegex.exec(low)) !== null) {
    const full = m[0].replace(/\s+/g, " ").trim();
    const compact = full.replace(/[\s\-./]/g, "");
    const numPart = (m[1] ?? "").trim();
    if (full.length >= 3) tokens.add(full);
    if (compact.length >= 3) tokens.add(compact);
    if (numPart.length >= 2) {
      tokens.add(numPart);
      const baseNum = numPart.split(/[-./]/)[0];
      if (baseNum.length >= 3) tokens.add(baseNum);
    }
  }
  return Array.from(tokens).slice(0, 25);
}

// ---------------------------------------------------------------------------
// 0b) Zentrale Auth-, Freigabe- & Mandanten-Guards
// ---------------------------------------------------------------------------

interface UserAuthContext {
  uid: string;
  approved: boolean;
  isSuperAdmin: boolean;
}

async function loadUserAuthContext(
  db: FirebaseFirestore.Firestore,
  uid: string
): Promise<UserAuthContext> {
  const snap = await db.collection("users").doc(uid).get();
  const data = snap.exists ? snap.data() ?? {} : {};
  const isSuperAdmin = data.isSuperAdmin === true;
  const approved = isSuperAdmin || data.approved === true;
  return { uid, approved, isSuperAdmin };
}

async function verifyOrgAccess(
  db: FirebaseFirestore.Firestore,
  userCtx: UserAuthContext,
  orgId: string
): Promise<boolean> {
  if (!orgId) return true;
  if (userCtx.isSuperAdmin) return true;
  // Prüfe organisationsseitige oder nutzerseitige Mitgliedschaft
  const [orgMem, userMem] = await Promise.all([
    db.collection("organizations").doc(orgId).collection("members").doc(userCtx.uid).get(),
    db.collection("users").doc(userCtx.uid).collection("memberships").doc(orgId).get(),
  ]);
  return orgMem.exists || userMem.exists;
}

const ALLOWED_ATTACHMENT_MIMES = new Set([
  "image/jpeg",
  "image/jpg",
  "image/png",
  "image/webp",
  "application/pdf",
]);
const MAX_ATTACHMENTS = 8;
const MAX_ATTACHMENT_B64_CHARS = 7 * 1024 * 1024; // ~5 MB binär
const MAX_TOTAL_ATTACHMENT_B64_CHARS = 20 * 1024 * 1024; // ~15 MB binär

function validateAttachments(
  raw: Array<{ mimeType: string; base64Data: string }>
): { ok: true; items: Array<{ mimeType: string; base64Data: string }> } | { ok: false; error: string } {
  if (raw.length > MAX_ATTACHMENTS) {
    return { ok: false, error: `Maximal ${MAX_ATTACHMENTS} Anhänge gleichzeitig erlaubt.` };
  }
  let totalChars = 0;
  const items: Array<{ mimeType: string; base64Data: string }> = [];
  for (const a of raw) {
    const mime = a.mimeType.trim().toLowerCase();
    if (!ALLOWED_ATTACHMENT_MIMES.has(mime)) {
      return { ok: false, error: `Dateityp nicht erlaubt: ${mime}` };
    }
    if (a.base64Data.length > MAX_ATTACHMENT_B64_CHARS) {
      return { ok: false, error: "Einzelner Anhang überschreitet das 5-MB-Limit." };
    }
    totalChars += a.base64Data.length;
    if (totalChars > MAX_TOTAL_ATTACHMENT_B64_CHARS) {
      return { ok: false, error: "Gesamtgröße aller Anhänge überschreitet das 15-MB-Limit." };
    }
    items.push({ mimeType: mime, base64Data: a.base64Data });
  }
  return { ok: true, items };
}

function isAllowedNormStoragePath(storagePath: string): boolean {
  const normalized = storagePath.replace(/^\/+/, "");
  if (!normalized || normalized.includes("..") || normalized.includes("\\")) {
    return false;
  }
  if (!normalized.toLowerCase().endsWith(".pdf")) return false;
  return (
    normalized.startsWith("normen/") ||
    /^organizations\/[A-Za-z0-9_-]+\/normen\//.test(normalized)
  );
}

// ---------------------------------------------------------------------------
// 1) PDF Indexierung (Firestore-Trigger)
// ---------------------------------------------------------------------------

export const indexNormPdf = onDocumentWritten(
  {
    document: "norm_pdfs/{key}",
    timeoutSeconds: 540,
    memory: "4GiB",
  },
  async (event: FirestoreEvent<Change<DocumentSnapshot> | undefined, { key: string }>) => {
    const after = event.data?.after.data();
    if (!after) return;
    if (after.status !== "pending") return;

    const key = event.params.key;
    const db = getFirestore();
    const pdfRef = db.collection("norm_pdfs").doc(key);

    // Atomarer Status-Übergang pending -> indexing verhindert Doppel-Indexierung bei At-Least-Once-Delivery
    let claimed = false;
    try {
      claimed = await db.runTransaction(async (tx) => {
        const snap = await tx.get(pdfRef);
        if (!snap.exists || snap.data()?.status !== "pending") return false;
        tx.update(pdfRef, {
          status: "indexing",
          indexingStartedAt: FieldValue.serverTimestamp(),
        });
        return true;
      });
    } catch (err) {
      logger.error("Konnte Status nicht atomar auf 'indexing' setzen", err);
      return;
    }
    if (!claimed) return;

    try {
      const storagePath =
        (after.storagePath as string) || pathFromUrl(after.storageUrl as string);
      if (!storagePath) {
        throw new Error("Weder storagePath noch storageUrl im Doc gesetzt.");
      }
      if (!isAllowedNormStoragePath(storagePath)) {
        throw new Error(`Unzulässiger Storage-Pfad für Normen-PDF: ${storagePath}`);
      }

      const bucket = getStorage().bucket();
      const file = bucket.file(storagePath);
      const [exists] = await file.exists();
      if (!exists) {
        throw new Error(`Datei nicht in Storage: ${storagePath}`);
      }
      const [meta] = await file.getMetadata();
      const sizeBytes = Number(meta.size ?? 0);
      if (sizeBytes > 60 * 1024 * 1024) {
        throw new Error(`PDF zu groß (${Math.round(sizeBytes / (1024 * 1024))} MB, max. 60 MB).`);
      }
      const [pdfBuffer] = await file.download();

      const chunks = await extractPdfChunks(pdfBuffer);
      if (chunks.length === 0) {
        throw new Error("Keine Text-Chunks aus PDF extrahiert.");
      }

      await deleteExistingChunks(db, key);

      const normId = after.normId as number | undefined;
      const nummer = (after.nummer as string | undefined) ?? "";
      const titel = (after.titel as string | undefined) ?? "";
      const gewerk = (after.gewerk as string | undefined) ?? "";
      const orgId = (after.orgId as string | undefined) ?? "";

      // Kontext-Header in den Embedding-Text einbetten, damit jeder Vektor
      // die Norm-Nummer, den Titel und die Seitenzahl semantisch kennt.
      const textsForEmbedding = chunks.map(
        (c) =>
          `Norm/Regelwerk: ${nummer}${titel ? ` — ${titel}` : ""}${
            gewerk ? ` (${gewerk})` : ""
          } | Seite ${c.page}\n${c.text}`
      );

      const embeddings = await embedTexts(
        textsForEmbedding,
        "RETRIEVAL_DOCUMENT"
      );
      if (embeddings.length !== chunks.length) {
        throw new Error("Embeddings-Länge passt nicht zur Chunk-Anzahl.");
      }

      const docTokens = extractNormTokens(`${nummer} ${titel}`);

      const chunksCol = db.collection("norm_chunks");
      let batch = db.batch();
      for (let i = 0; i < chunks.length; i++) {
        const chunk = chunks[i];
        const embedding = embeddings[i];
        const chunkId = `${key}_${String(i).padStart(4, "0")}`;
        const chunkTokens = Array.from(
          new Set([...docTokens, ...extractNormTokens(chunk.text.slice(0, 600))])
        ).slice(0, 30);

        batch.set(chunksCol.doc(chunkId), {
          pdfKey: key,
          normId: normId ?? null,
          nummer,
          titel,
          gewerk,
          orgId,
          page: chunk.page,
          chunkIdx: i,
          text: chunk.text,
          normTokens: chunkTokens,
          embedding: FieldValue.vector(embedding),
          createdAt: FieldValue.serverTimestamp(),
        });
        if ((i + 1) % 400 === 0) {
          await batch.commit();
          batch = db.batch();
        }
      }
      await batch.commit();

      await pdfRef.update({
        status: "indexed",
        chunkCount: chunks.length,
        embeddingModel: "text-multilingual-embedding-002",
        indexedAt: FieldValue.serverTimestamp(),
        errorMessage: FieldValue.delete(),
      });
      logger.info(`Indexed ${chunks.length} chunks for ${key}`);
    } catch (err) {
      logger.error(`Indexierung fehlgeschlagen für ${key}`, err);
      try {
        await pdfRef.update({
          status: "failed",
          errorMessage: (err instanceof Error ? err.message : String(err)).slice(
            0,
            500
          ),
        });
      } catch {
        // ignore
      }
    }
  }
);

function pathFromUrl(url: string | undefined): string | undefined {
  if (!url) return undefined;
  try {
    const m = url.match(/\/o\/([^?]+)/);
    if (!m) return undefined;
    return decodeURIComponent(m[1]);
  } catch {
    return undefined;
  }
}

async function deleteExistingChunks(
  db: FirebaseFirestore.Firestore,
  key: string
): Promise<void> {
  const snap = await db
    .collection("norm_chunks")
    .where("pdfKey", "==", key)
    .get();
  if (snap.empty) return;
  let batch = db.batch();
  let i = 0;
  for (const doc of snap.docs) {
    batch.delete(doc.ref);
    i++;
    if (i % 400 === 0) {
      await batch.commit();
      batch = db.batch();
    }
  }
  await batch.commit();
}

// ---------------------------------------------------------------------------
// 1b) Hintergrund-Re-Indexierung aller gespeicherten Dokumente & PDFs
// ---------------------------------------------------------------------------

export const reindexAllNormPdfs = onRequest(
  {
    timeoutSeconds: 300,
    memory: "512MiB",
    cors: true,
  },
  async (req: Request, res: Response) => {
    if (req.method !== "POST") {
      res.status(405).json({ error: "method_not_allowed" });
      return;
    }
    const authHeader = req.headers.authorization;
    if (!authHeader?.startsWith("Bearer ")) {
      res.status(401).json({ error: "missing_auth_header" });
      return;
    }
    const db = getFirestore();
    try {
      const decoded = await getAuth().verifyIdToken(authHeader.slice(7));
      const userCtx = await loadUserAuthContext(db, decoded.uid);
      if (!userCtx.isSuperAdmin) {
        res.status(403).json({ error: "superadmin_required" });
        return;
      }
    } catch (err) {
      logger.warn("reindexAllNormPdfs auth failed", err);
      res.status(401).json({ error: "invalid_token" });
      return;
    }

    try {
      const onlyFailed = req.query.onlyFailed === "true";
      const snap = await db.collection("norm_pdfs").get();
      let updated = 0;

      for (const doc of snap.docs) {
        const st = doc.data().status as string | undefined;
        if (onlyFailed && st === "indexed") continue;
        await doc.ref.update({
          status: "pending",
          updatedAt: FieldValue.serverTimestamp(),
        });
        updated++;
      }

      const bucket = getStorage().bucket();
      const [files] = await bucket.getFiles({ prefix: "normen/" });
      let neuRegistriert = 0;

      for (const file of files) {
        if (!file.name.endsWith(".pdf")) continue;
        const filename = file.name.split("/").pop() || "";
        const cleanName = filename.replace(/\.pdf$/i, "");
        const docKey = `norm_storage_${cleanName.replace(
          /[^A-Za-z0-9._\-]/g,
          "_"
        )}`;
        const docRef = db.collection("norm_pdfs").doc(docKey);
        const docSnap = await docRef.get();

        if (!docSnap.exists) {
          await docRef.set({
            nummer: cleanName,
            titel: cleanName,
            storagePath: file.name,
            status: "pending",
            updatedAt: FieldValue.serverTimestamp(),
          });
          neuRegistriert++;
        }
      }

      res.json({
        success: true,
        message: `Hintergrund-Indexierung gestartet: ${updated} bestehende Dokumente zurückgesetzt, ${neuRegistriert} neue Storage-PDFs registriert.`,
        updated,
        neuRegistriert,
      });
    } catch (err) {
      logger.error("reindexAllNormPdfs failed", err);
      res.status(500).json({ error: (err as Error).message });
    }
  }
);

export const getNormIndexProgress = onRequest(
  {
    timeoutSeconds: 30,
    memory: "256MiB",
    cors: true,
  },
  async (req: Request, res: Response) => {
    const authHeader = req.headers.authorization;
    if (!authHeader?.startsWith("Bearer ")) {
      res.status(401).json({ error: "missing_auth_header" });
      return;
    }
    const db = getFirestore();
    try {
      const decoded = await getAuth().verifyIdToken(authHeader.slice(7));
      const userCtx = await loadUserAuthContext(db, decoded.uid);
      if (!userCtx.approved) {
        res.status(403).json({ error: "user_not_approved" });
        return;
      }
    } catch (err) {
      logger.warn("getNormIndexProgress auth failed", err);
      res.status(401).json({ error: "invalid_token" });
      return;
    }

    try {
      const snap = await db.collection("norm_pdfs").get();
      const counts: Record<string, number> = {
        indexed: 0,
        indexing: 0,
        pending: 0,
        failed: 0,
        gesamt: snap.size,
      };
      for (const doc of snap.docs) {
        const st = (doc.data().status as string) || "unbekannt";
        counts[st] = (counts[st] || 0) + 1;
      }
      const chunkSnap = await db.collection("norm_chunks").count().get();
      counts["chunksGesamt"] = chunkSnap.data().count;

      res.json(counts);
    } catch (err) {
      res.status(500).json({ error: (err as Error).message });
    }
  }
);

// ---------------------------------------------------------------------------
// 2) Chat-Endpoint (HTTPS Callable & HTTP)
// ---------------------------------------------------------------------------

interface ChatAnhangItem {
  dateiname?: string;
  mimeType?: string;
  base64Data?: string;
}

interface ChatRequestData {
  frage?: string;
  historie?: { rolle: string; text: string }[];
  normIds?: number[];
  orgId?: string;
  fastMode?: boolean;
  anhaenge?: ChatAnhangItem[];
}

interface ChatQuelle {
  chunkId: string;
  pdfKey?: string;
  normId: string;
  nummer: string;
  titel: string;
  page: string;
  snippet: string;
  storageUrl?: string;
}

function filterUndAnreichernQuellen(
  quellen: ChatQuelle[],
  antwort: string,
  urlMap: Map<string, string>
): ChatQuelle[] {
  const antwortLow = antwort.toLowerCase();
  const antwortCompact = antwortLow.replace(/[\s\-_./]/g, "");

  const gefiltert = quellen.filter((q) => {
    if (!q.nummer) return false;
    const numLow = q.nummer.trim().toLowerCase();
    const numCompact = numLow.replace(/[\s\-_./]/g, "");
    const titleLow = q.titel.trim().toLowerCase();
    const baseNum = numLow.split("-")[0].trim();

    return (
      antwortLow.includes(numLow) ||
      (numCompact.length >= 4 && antwortCompact.includes(numCompact)) ||
      (baseNum.length >= 5 &&
        antwortLow.includes(baseNum) &&
        antwortLow.includes(`s. ${q.page}`)) ||
      (titleLow.length > 5 && antwortLow.includes(titleLow))
    );
  });

  const ergebnis = gefiltert.length > 0 ? gefiltert : quellen.slice(0, 3);
  const seen = new Set<string>();
  const deduped: ChatQuelle[] = [];
  for (const q of ergebnis) {
    const key = `${q.pdfKey || q.nummer}_${q.page}`;
    if (seen.has(key)) continue;
    seen.add(key);
    deduped.push({
      ...q,
      storageUrl:
        (q.pdfKey ? urlMap.get(q.pdfKey) : undefined) ?? q.storageUrl ?? "",
    });
  }
  return deduped;
}

async function ladePdfUrls(
  db: FirebaseFirestore.Firestore,
  quellen: ChatQuelle[]
): Promise<Map<string, string>> {
  const urlMap = new Map<string, string>();
  const keys = Array.from(
    new Set(
      quellen
        .map((q) => q.pdfKey || (q.normId ? `norm_${q.normId}` : ""))
        .filter((k) => k.length > 0)
    )
  );
  if (keys.length === 0) return urlMap;
  try {
    const refs = keys.map((k) => db.collection("norm_pdfs").doc(k));
    const snaps = await db.getAll(...refs);
    for (const s of snaps) {
      if (!s.exists) continue;
      const d = s.data();
      const url = (d?.storageUrl as string) || "";
      if (url) {
        urlMap.set(s.id, url);
      }
    }
  } catch (err) {
    logger.warn("Konnte storageUrls aus norm_pdfs nicht nachladen", err);
  }
  return urlMap;
}

/**
 * Berechnet einen lexikalischen Präzisions-Boost (BM25-ähnlich) für exakte
 * Normnummern, Tabellenreferenzen ("Tab. 6.12", "Tabelle B.3") und Schlüsselwörter.
 */
function computeLexicalBoost(
  query: string,
  nummer: string,
  titel: string,
  text: string
): number {
  const qLow = query.toLowerCase();
  const docFull = `${nummer} ${titel} ${text}`.toLowerCase();
  const docCompact = docFull.replace(/[\s\-./]/g, "");
  let boost = 0;

  // 1) Exakte Norm-Tokens aus der Anfrage im Chunk prüfen
  const qNormTokens = extractNormTokens(query);
  for (const tok of qNormTokens) {
    const tokCompact = tok.replace(/[\s\-./]/g, "");
    if (
      nummer.toLowerCase().includes(tok) ||
      nummer.toLowerCase().replace(/[\s\-./]/g, "").includes(tokCompact)
    ) {
      boost += 0.25;
    } else if (docFull.includes(tok) || docCompact.includes(tokCompact)) {
      boost += 0.12;
    }
  }

  // 2) Tabellen- oder Abschnittsreferenzen (z.B. "Tabelle 3", "Tab. 6.12", "Abschnitt 5.1")
  const tabMatches = qLow.match(/\b(?:tabelle|tab\.|abschnitt|abs\.|anhang)\s*[a-z0-9.]+/gi) ?? [];
  for (const tm of tabMatches) {
    if (docFull.includes(tm.toLowerCase())) {
      boost += 0.2;
    }
  }

  // 3) Fachbegriffe (>= 5 Zeichen) aus der Anfrage
  const words = qLow
    .replace(/[^a-zäöüß0-9\s-]/g, " ")
    .split(/\s+/)
    .filter((w) => w.length >= 5);
  if (words.length > 0) {
    let hits = 0;
    for (const w of words) {
      if (docFull.includes(w)) hits++;
    }
    boost += (hits / words.length) * 0.15;
  }

  return Math.min(boost, 0.45);
}

interface ChatResponse {
  antwort: string;
  quellen: ChatQuelle[];
  modell: string;
  dauerMs: string;
  anzahlChunks: string;
}

/**
 * Gemeinsame Hybrid-RAG-Pipeline mit Vertex AI Cross-Encoder Reranking.
 */
async function fuehreNormChatAus(
  db: FirebaseFirestore.Firestore,
  params: {
    frage: string;
    historie: { rolle: string; text: string }[];
    filterNormIds: number[];
    filterOrgId?: string;
    fastMode: boolean;
    anhaenge: { mimeType: string; base64Data: string }[];
    onStatus?: (text: string) => void;
    onDelta?: (chunk: string) => void;
  }
): Promise<ChatResponse> {
  const {
    frage,
    historie,
    filterNormIds,
    filterOrgId,
    fastMode,
    anhaenge,
    onStatus,
    onDelta,
  } = params;
  const t0 = Date.now();

  // 1) Schnelle, parallele OCR- & Fragen-Extraktion pro Foto/Dokument
  let ocrVolltext = "";
  let suchAnfragen: string[] = [frage];
  const tOcr0 = Date.now();

  if (anhaenge.length > 0) {
    onStatus?.(
      anhaenge.length > 1
        ? `${anhaenge.length} Fotos werden parallel ausgelesen …`
        : "Foto wird ausgelesen …"
    );
    const ocrSystem =
      "Du bist ein schneller, präziser OCR- und Fragen-Extrahierer. " +
      "Lies alle Fragen (inkl. Nummer und Antwortoptionen A/B/C/D), Norm-Nummern und Fachbegriffe exakt aus. " +
      "Wenn mehrere Fragen auf dem Blatt stehen, trenne jede Frage mit '---FRAGE---'.";
    const ocrPrompt =
      "Extrahiere alle Fragen, Antwortoptionen, Maßangaben und Normen aus dem Anhang. Trenne mehrere Fragen mit '---FRAGE---'.";

    try {
      let ocrText = "";
      if (anhaenge.length === 1) {
        ocrText = await generateAnswer({
          system: ocrSystem,
          userPrompt: ocrPrompt,
          anhaenge,
          model: GEN_MODEL_OCR,
          temperature: 0.0,
          maxOutputTokens: fastMode ? 1200 : 1536,
          thinkingBudget: 0,
        });
      } else {
        // Paralleles OCR pro Bild auf EU gemini-2.5-flash (kein 429-Throttling auf global!)
        const perImageResults = await Promise.all(
          anhaenge.map((att) =>
            generateAnswer({
              system: ocrSystem,
              userPrompt: ocrPrompt,
              anhaenge: [att],
              model: GEN_MODEL_OCR,
              temperature: 0.0,
              maxOutputTokens: fastMode ? 800 : 1200,
              thinkingBudget: 0,
            }).catch((err) => {
              logger.warn("Einzelbild-OCR fehlgeschlagen", err);
              return "";
            })
          )
        );
        ocrText = perImageResults
          .map((t) => t.trim())
          .filter((t) => t.length > 0)
          .join("\n---FRAGE---\n");
      }

      if (ocrText && ocrText.trim().length > 0) {
        ocrVolltext = ocrText.trim();
        const teile = ocrVolltext
          .split(/---FRAGE---/i)
          .map((s) => s.trim())
          .filter((s) => s.length >= 8);
        if (teile.length > 1) {
          const maxQueries = fastMode ? 6 : 12;
          if (teile.length <= maxQueries) {
            suchAnfragen = teile.map((teil) => `${frage}\n${teil}`);
          } else {
            // Mehrere Fragen kompakt zu maxQueries Suchgruppen bündeln (spart Vector-Queries)
            const chunkSize = Math.ceil(teile.length / maxQueries);
            suchAnfragen = [];
            for (let i = 0; i < teile.length; i += chunkSize) {
              suchAnfragen.push(teile.slice(i, i + chunkSize).join("\n"));
            }
          }
        } else {
          suchAnfragen = [`${frage}\n\n[Inhalt aus Anhang]:\n${ocrVolltext}`];
        }
      }
    } catch (err) {
      logger.warn("Fehler beim OCR-Prepass für Vektorsuche", err);
    }
  } else {
    const textTeile = frage
      .split(/\n(?=\s*(?:Frage\s*)?\d+[\.)]\s+)/i)
      .map((s) => s.trim())
      .filter((s) => s.length >= 12);
    if (textTeile.length > 1 && textTeile.length <= 15) {
      suchAnfragen = fastMode ? textTeile.slice(0, 6) : textTeile;
    }
  }
  const ocrMs = Date.now() - tOcr0;

  onStatus?.("Normen-Datenbank wird durchsucht …");

  const combinedSearchQuery = ocrVolltext
    ? `${frage}\n${ocrVolltext}`
    : frage;

  // 2) Alle Suchanfragen als RETRIEVAL_QUERY in `text-multilingual-embedding-002` einbetten
  const tEmbed0 = Date.now();
  const embeddings = await embedTexts(suchAnfragen, "RETRIEVAL_QUERY");
  const embedMs = Date.now() - tEmbed0;
  const validEmbeddings = embeddings.filter(
    (e) => e && e.length === EMBEDDING_DIMS
  );
  if (validEmbeddings.length === 0) {
    throw new Error("Embedding der Frage fehlgeschlagen.");
  }

  // 3) Hybrid Search:
  //    a) Parallele Firestore Vector Search (Top-24 Kandidaten)
  //    b) Gezielte Abfrage explizit genannter Normen (falls in Frage erwähnt)
  const tSearch0 = Date.now();
  let baseQuery: FirebaseFirestore.Query = db.collection("norm_chunks");
  if (filterOrgId) {
    baseQuery = baseQuery.where("orgId", "==", filterOrgId);
  }
  if (filterNormIds.length > 0 && filterNormIds.length <= 30) {
    baseQuery = baseQuery.where("normId", "in", filterNormIds);
  }

  const limitProFrage =
    validEmbeddings.length === 1
      ? fastMode
        ? 14
        : VECTOR_CANDIDATES_K
      : Math.max(4, Math.ceil((fastMode ? 20 : 32) / validEmbeddings.length));

  const vectorPromises = validEmbeddings.map((emb) =>
    baseQuery
      .findNearest({
        vectorField: "embedding",
        queryVector: FieldValue.vector(emb),
        limit: limitProFrage,
        distanceMeasure: "COSINE",
      })
      .get()
  );

  // Explizite Norm-Tokens aus der Frage für direkten Hybrid-Abruf
  const explicitNormTokens = extractNormTokens(combinedSearchQuery).slice(0, 10);
  const keywordPromise =
    explicitNormTokens.length > 0 && filterNormIds.length === 0
      ? (filterOrgId
          ? db
              .collection("norm_chunks")
              .where("orgId", "==", filterOrgId)
              .where("normTokens", "array-contains-any", explicitNormTokens)
              .limit(12)
              .get()
          : db
              .collection("norm_chunks")
              .where("normTokens", "array-contains-any", explicitNormTokens)
              .limit(12)
              .get()
        ).catch(() => null)
      : Promise.resolve(null);

  const [vectorSettled, keywordSnap] = await Promise.all([
    Promise.allSettled(vectorPromises),
    keywordPromise,
  ]);
  const vectorSnaps = vectorSettled.flatMap((r) =>
    r.status === "fulfilled" ? [r.value] : []
  );
  const searchMs = Date.now() - tSearch0;

  // Alle Kandidaten-Dokumente per Round-Robin nach Rang deduplizieren,
  // damit bei Mehrfach-Fragen jede einzelne Frage ihre Top-Treffer bekommt
  // (statt dass Frage 1 oder unsortierte Keyword-Treffer Rang-0-Vektortreffer verdrängen!).
  const maxCandidates = fastMode ? 32 : 42;
  const candidateDocsMap = new Map<
    string,
    FirebaseFirestore.QueryDocumentSnapshot
  >();
  const maxRank = vectorSnaps.reduce((m, s) => Math.max(m, s.docs.length), 0);
  // Zuerst Rang-0-Vektortreffer jeder Teilfrage sichern
  for (const s of vectorSnaps) {
    const doc = s.docs[0];
    if (doc && !candidateDocsMap.has(doc.id) && candidateDocsMap.size < maxCandidates) {
      candidateDocsMap.set(doc.id, doc);
    }
  }
  // Danach explizite Norm-Keyword-Treffer beimischen
  if (keywordSnap && !keywordSnap.empty) {
    for (const doc of keywordSnap.docs.slice(0, 8)) {
      if (!candidateDocsMap.has(doc.id) && candidateDocsMap.size < maxCandidates) {
        candidateDocsMap.set(doc.id, doc);
      }
    }
  }
  // Abschließend übrige Vektor-Ränge im Round-Robin auffüllen
  for (let rank = 1; rank < maxRank && candidateDocsMap.size < maxCandidates; rank++) {
    for (const s of vectorSnaps) {
      const doc = s.docs[rank];
      if (doc && !candidateDocsMap.has(doc.id) && candidateDocsMap.size < maxCandidates) {
        candidateDocsMap.set(doc.id, doc);
      }
    }
  }

  const candidateDocs = Array.from(candidateDocsMap.values());

  // Fallback auf das stärkste Modell (Gemini 3.1 Pro), wenn keine Norm-Auszüge vorliegen
  if (candidateDocs.length === 0) {
    onStatus?.("Keine Norm-Auszüge gefunden – Expertenmodell (Gemini 3.1 Pro) wird zugeschaltet …");
    const hinweisBanner =
      "> **Hinweis:** Zu dieser Anfrage liegen keine passenden Auszüge in deiner eigenen Normen-Datenbank vor. " +
      "Die folgende Antwort wurde automatisch vom stärksten Modell (**Gemini 3.1 Pro**) auf Basis allgemeinen technischen Fachwissens erstellt.\n\n";
    if (onDelta) onDelta(hinweisBanner);
    const proSystem =
      "Du bist ein öffentlich bestellter und vereidigter Bauwesen- & Metallbau-Sachverständiger. " +
      "Es lagen keine Auszüge aus der eigenen Normen-Datenbank vor. Beantworte jede Frage (Multiple-Choice inkl. Mehrfachauswahl sowie offene Fachfragen) " +
      "fachlich präzise, vollständig und normgerecht nach aktuellem Stand der Technik (DIN, EN, ISO, VOB, MBO, ASR, DVS, DASt). " +
      "Verwende KEINEN LaTeX-Code (nur normale Unicode-Zeichen wie ≥, ≤, °C, mm²).";
    const proPrompt = ocrVolltext
      ? `Erkannter Text / Fragen aus dem Anhang:\n${ocrVolltext}\n\nAuftrag: ${frage}\n\nAntwort:`
      : `Frage / Auftrag: ${frage}\n\nAntwort:`;
    const proGenArgs = {
      system: proSystem,
      historie: historie.slice(-6),
      userPrompt: proPrompt,
      anhaenge: anhaenge.length > 0 ? anhaenge : undefined,
      model: GEN_MODEL_PRO,
      maxOutputTokens: 8192,
    };
    const proAntwort = (
      onDelta
        ? await generateAnswerStream(proGenArgs, onDelta)
        : await generateAnswer(proGenArgs)
    ).trim();
    return {
      antwort: `${hinweisBanner}${proAntwort}`,
      quellen: [],
      modell: GEN_MODEL_PRO,
      dauerMs: String(Date.now() - t0),
      anzahlChunks: "0",
    };
  }

  // 4) Reranking: Im Standard-Modus via Cross-Encoder (`semantic-ranker-default@latest`),
  //    im FAST-Modus direkt über Round-Robin-Vektor-Rang + lexikalischen Boost + Quellen-Priorität.
  const targetTopK = fastMode
    ? suchAnfragen.length > 1
      ? Math.min(18, Math.max(10, suchAnfragen.length * 3))
      : 10
    : suchAnfragen.length > 1
      ? Math.min(22, Math.max(FINAL_TOP_K, suchAnfragen.length * 3))
      : FINAL_TOP_K;

  const tRerank0 = Date.now();
  const scoreMap = new Map<string, number>();
  if (fastMode) {
    candidateDocs.forEach((doc, idx) => {
      scoreMap.set(doc.id, Math.max(0.15, 0.9 - idx * 0.025));
    });
  } else {
    const rankCandidatesList: RankCandidate[] = candidateDocs.map((doc) => {
      const d = doc.data();
      const nummer = (d.nummer as string) ?? "";
      const titel = (d.titel as string) ?? "";
      const page = (d.page as number) ?? 0;
      const text = (d.text as string) ?? "";
      return {
        id: doc.id,
        title: `${nummer}${titel ? ` — ${titel}` : ""} (S. ${page})`,
        content: text,
      };
    });

    const reranked = await rerankCandidates(
      combinedSearchQuery,
      rankCandidatesList,
      candidateDocs.length
    );
    for (const r of reranked) {
      scoreMap.set(r.id, r.score);
    }
  }
  const rerankMs = Date.now() - tRerank0;

  /**
   * Quellen-Rangfolge gemäß Sachverständigen-Hierarchie:
   * 1. Normen (DIN, EN, ISO, VOB, ETA/EAD)              -> +0.10
   * 2. RAL-Montageleitfaden für Fenster & Haustüren     -> +0.07
   * 3. Richtlinien & Merkblätter (ift, VFF, ZDB, VDI…)  -> +0.05
   * 4. Fachbücher / sonstige Literatur                  ->  0.00
   * 5. Vorlesungsskripte (allerletzte Zusatzquelle)     -> -0.08
   */
  const computeSourcePriorityBoost = (nummer: string, titel: string): number => {
    const combined = `${nummer} ${titel}`.toLowerCase();
    // 5. Vorlesungsskripte immer ganz ans Ende (auch wenn im Titel eine DIN-Nummer steht!)
    if (/\b(vorlesungsskript|skript\s+[abkptw]\d{2}|skript\s+rft)\b/.test(combined)) {
      return -0.08;
    }
    // 1. Normen (höchste Priorität)
    if (
      /\b(din|en|iso|vob|ead|etag|eta|eurocode)\b/.test(combined) &&
      !/fachbuch|kommentar|handbuch/.test(combined)
    ) {
      return 0.1;
    }
    // 2. RAL-Montageleitfaden für Fenster & Haustüren (vor sonstigen Richtlinien)
    if (/\b(ral|montageleitfaden)\b/.test(combined)) {
      return 0.07;
    }
    // 3. Richtlinien & technische Regeln
    if (
      /\b(richtlinie|richtlinien|merkblatt|merkblätter|ift|vff|zdb|vdi|vde|dvgw|asr|trgs|trbs|fachregel|flachdachrichtlinie|abdichtungsrichtlinie|arbeitsblatt)\b/.test(
        combined
      )
    ) {
      return 0.05;
    }
    // 4. Fachbücher, Hersteller-Infos, sonstige Quellen
    return 0.0;
  };

  const scoredDocs = candidateDocs
    .map((doc) => {
      const d = doc.data();
      const semanticScore = scoreMap.get(doc.id) ?? 0.2;
      const nummer = (d.nummer as string) ?? "";
      const titel = (d.titel as string) ?? "";
      const lexicalBoost = computeLexicalBoost(
        combinedSearchQuery,
        nummer,
        titel,
        (d.text as string) ?? ""
      );
      const priorityBoost = computeSourcePriorityBoost(nummer, titel);
      return {
        doc,
        totalScore: semanticScore + lexicalBoost + priorityBoost,
      };
    })
    .sort((a, b) => b.totalScore - a.totalScore)
    .slice(0, targetTopK)
    .map((item) => item.doc);

  // 5) Kontext & Quellen-Metadaten aufbauen
  const quellen: ChatQuelle[] = [];
  const kontextBlocks: string[] = [];
  for (const doc of scoredDocs) {
    const d = doc.data();
    const nummer = (d.nummer as string) ?? "";
    const titel = (d.titel as string) ?? "";
    const page = (d.page as number) ?? 0;
    const snippet = (d.text as string) ?? "";
    const pdfKey =
      (d.pdfKey as string) ??
      (typeof d.normId === "number" ? `norm_${d.normId}` : "");
    kontextBlocks.push(
      `[Quelle: ${nummer}${titel ? ` (${titel})` : ""} · S. ${page}]\n${snippet}`
    );
    quellen.push({
      chunkId: doc.id,
      pdfKey,
      normId: typeof d.normId === "number" ? String(d.normId) : "",
      nummer,
      titel,
      page: String(page),
      snippet: snippet.slice(0, 650),
    });
  }

  let systemAnweisung =
    "Du bist ein Bauwesen-Sachverständigen-Assistent. Du beantwortest Fragen " +
    "zu DIN-/EN-/ISO-Normen, Richtlinien, dem RAL-Montageleitfaden und VOB auf Basis der untenstehenden Auszüge aus der Normen-Bibliothek " +
    "sowie den vom Nutzer bereitgestellten Fotos oder Dokumenten.\n\n" +
    "VERBINDLICHE QUELLEN-RANGFOLGE (STRENG EINHALTEN):\n" +
    "Beantworte und begründe jede Frage vorzugsweise in genau dieser Priorität:\n" +
    "1. **Normen** (DIN, DIN EN, DIN EN ISO, VOB/A/B/C, ETA/EAD) — immer erste Wahl.\n" +
    "2. **RAL-Montageleitfaden** („Leitfaden zur Planung und Ausführung der Montage von Fenstern und Haustüren“) — zweite Wahl.\n" +
    "3. **Richtlinien & technische Merkblätter** (z. B. ift-, VFF-, ZDB-, VDI-Richtlinien, Flachdachrichtlinie, ASR, TRGS).\n" +
    "4. **Fachbücher**, Fachliteratur, Herstellerinformationen oder allgemeines Fachwissen — nur ergänzend, wenn in Stufe 1–3 keine passende Aussage vorliegt.\n" +
    "5. **Vorlesungsskripte (ALLERLETZTE ZUSATZQUELLE)** — nur heranziehen, wenn weder Stufe 1–3 noch Fachbücher (Stufe 4) eine ausreichende Antwort liefern. Jede Aussage aus einem Vorlesungsskript MUSS ausdrücklich als Vorlesungsskript gekennzeichnet werden (z. B. [Vorlesungsskript: Skript K04 · S. 12]). Bei Widersprüchen hat immer die höhere Rangstufe Vorrang.\n\n" +
    "WICHTIGE REGELN FÜR FRAGEBÖGEN, MULTIPLE-CHOICE- UND OFFENE FRAGEN:\n" +
    "1. Wenn ein Blatt mit einer oder mehreren Fragen fotografiert oder eingegeben wurde, arbeite JEDE Frage der Reihe nach vollständig ab (keine Frage auslassen!).\n" +
    "2. Bei Multiple-Choice-Fragen: Prüfe JEDE einzelne Antwortoption (A, B, C, D, E, F ...) sorgfältig auf Fangformulierungen ('grundsätzlich', 'immer', 'nur', 'ausschließlich') und Mehrfachantworten (oft sind mehrere Antworten gleichzeitig richtig!). Gib sofort die Fragenummer, alle richtigen Antwortbuchstaben und eine präzise Begründung inkl. Quelle an:\n" +
    "   Format: **Frage <Nr.>: Antwort <A/B/C/...> – Richtig** (<Stichwort>) – <präzise Begründung in 1–2 Sätzen> [Norm · S. Seite]\n" +
    "3. Bei offenen Fragen (Freitextfragen): Gib die Fragenummer und direkt dahinter eine fachlich vollständige, prüfungssichere Antwort auf den Punkt (konkrete Maße, Formeln, Grenzwerte, Normbezüge in klaren Stichpunkten oder 2–3 präzisen Sätzen) inkl. Quelle:\n" +
    "   Format: **Frage <Nr.>:** <Vollständige, präzise Fachantwort> [Norm · S. Seite]\n" +
    "4. Zitiere bei jedem aus den Auszügen belegten Punkt die exakte Quelle in eckigen Klammern exakt wie in der Überschrift angegeben: [Norm · S. Seite].\n" +
    "5. Falls der Nutzer ein Baustellenfoto/Bauteil ohne Fragebogen geschickt hat, analysiere es präzise anhand der Normen mit Quellenangabe [Norm · S. Seite].\n" +
    "6. KEINE VERWEIGERUNG BEI FEHLENDEN AUSZÜGEN (SEHR WICHTIG!): Schreibe NIEMALS 'Die bereitgestellten Auszüge enthalten keine Informationen...' und lasse KEINE Frage unbeantwortet! Wenn zu einer Frage oder Teilfrage kein passender Auszug aus der eigenen Normen-Datenbank vorliegt, beantworte die Frage trotzdem vollständig und fachlich korrekt nach aktuellem DIN-/EN-/ISO-/VOB-Fachwissen und kennzeichne sie klar mit: **[Allgemeines Fachwissen – nicht aus eigener Normen-Datenbank belegt]**.\n" +
    "7. FORMATIERUNG: Verwende NIEMALS LaTeX-Code (kein $...$, kein \\ge, \\le, ^\\circ, \\text{...}, \\,). Schreibe Einheiten, Werte und Vergleiche immer als normalen Text mit Unicode-Zeichen (z. B. ≥ 1.000 °C, < 1.000 °C, ≤ 3 mm, ± 0,5 mm, µm, m², N/mm²).";

  if (fastMode) {
    systemAnweisung +=
      "\n\nWICHTIG — FAST-MODUS AKTIV (MAXIMALE KÜRZE & DIREKTHEIT):\n" +
      "- Kein Vorgeplänkel, keine Einleitung, keine Wiederholung der kompletten Fragestellung.\n" +
      "- Bei Multiple-Choice-Fragen: Pro Frage kompakt:\n" +
      "  **Frage <Nr.>: Antwort <A/B/C/...> – Richtig** – <kurze Kernaussage/Begründung in max. 1 Satz> [Norm · S. Seite]\n" +
      "- Bei offenen Fragen: Pro Frage direkt die kurze, präzise Antwort auf den Punkt (max. 1–3 Sätze oder kurze Stichpunkte mit exakten Werten) + [Norm · S. Seite].";
  }

  const kontext = kontextBlocks.join("\n\n---\n\n");
  const ocrHinweis = ocrVolltext
    ? `\n\nErkannter Text / Fragen auf dem fotografierten Blatt:\n${ocrVolltext}`
    : "";
  const userPrompt = `Auszüge aus der Normen-Bibliothek:\n\n${kontext}${ocrHinweis}\n\nFrage / Auftrag: ${frage}\n\nAntwort:`;

  const gewaehltesModell = fastMode ? GEN_MODEL_FAST : GEN_MODEL_PRO;

  // Im FAST-Modus wurden Text/Fragen bereits vollständig per OCR extrahiert:
  // Fotos nicht ein zweites Mal als Multimodal-Tokens mitsenden (halbiert Antwortzeit),
  // außer es handelt sich um ein reines Baustellen-/Detailfoto mit kaum Text (< 80 Zeichen).
  const sendImagesInFinalCall = !fastMode || ocrVolltext.length < 80;

  const tGen0 = Date.now();
  onStatus?.("Antwort wird erstellt …");
  const genArgs = {
    system: systemAnweisung,
    historie: historie.slice(-6),
    userPrompt,
    anhaenge: sendImagesInFinalCall ? anhaenge : undefined,
    model: gewaehltesModell,
    maxOutputTokens: fastMode ? 3200 : 8192,
    // Kleines Thinking-Budget (512) im FAST-Modus: +~1 s, verhindert aber Fangfragen- & Mehrfachauswahl-Fehler!
    ...(fastMode ? { thinkingBudget: 512 } : {}),
  };
  let [antwortRaw, urlMap] = await Promise.all([
    onDelta ? generateAnswerStream(genArgs, onDelta) : generateAnswer(genArgs),
    ladePdfUrls(db, quellen),
  ]);

  // Sicherheitsnetz: Falls im FAST-Modus dennoch echte Lücken/Verweigerungen auftreten
  // (ohne dass bereits [Allgemeines Fachwissen …] ergänzt wurde), automatisch Gemini 3.1 Pro zuschalten!
  const refusalPattern =
    /(enthalten keine informationen|keine angaben in den auszügen|nicht in den bereitgestellten|liegt kein auszug vor|kann anhand der auszüge nicht)/i;
  let verwendetesModell = gewaehltesModell;
  const alreadyHasGeneralKnowledge = antwortRaw.includes("[Allgemeines Fachwissen");
  if (fastMode && !alreadyHasGeneralKnowledge && refusalPattern.test(antwortRaw)) {
    onStatus?.("Lücken erkannt – Expertenmodell (Gemini 3.1 Pro) ergänzt fehlende Antworten …");
    const proHeader =
      "\n\n---\n> **Ergänzung durch Expertenmodell (Gemini 3.1 Pro – allgemeines Fachwissen, nicht aus eigener Normen-Datenbank belegt):**\n\n";
    if (onDelta) onDelta(proHeader);
    const proFollowArgs = {
      system:
        "Du bist ein öffentlich bestellter und vereidigter Sachverständiger im Bauwesen und Metallbauerhandwerk. " +
        "Beantworte ausschließlich die Fragen/Teilfragen, die im vorherigen Entwurf mangels Datenbank-Auszügen unbeantwortet blieben, " +
        "vollständig, präzise und normgerecht (inkl. konkreter Normnummern, Formeln und Grenzwerte). " +
        "Kennzeichne jede ergänzte Antwort mit [Allgemeines Fachwissen – nicht aus eigener Datenbank belegt]. Kein LaTeX.",
      userPrompt:
        `Ursprüngliche Fragen/Anfrage:\n${ocrVolltext || frage}\n\nBisheriger Entwurf mit Lücken:\n${antwortRaw}\n\nErgänze nun alle fehlenden/unbeantworteten Fragen präzise:`,
      historie: historie.slice(-6),
      anhaenge: anhaenge.length > 0 ? anhaenge : undefined,
      model: GEN_MODEL_PRO,
      maxOutputTokens: 4096,
    };
    const proErgaenzung = (
      onDelta
        ? await generateAnswerStream(proFollowArgs, onDelta)
        : await generateAnswer(proFollowArgs)
    ).trim();
    antwortRaw = `${antwortRaw.trim()}${proHeader}${proErgaenzung}`;
    verwendetesModell = `${gewaehltesModell} + ${GEN_MODEL_PRO}`;
  }

  const genMs = Date.now() - tGen0;
  const antwort = antwortRaw.trim();
  const relevanteQuellen = filterUndAnreichernQuellen(quellen, antwort, urlMap);
  const totalMs = Date.now() - t0;

  logger.info("normChat timing", {
    fastMode,
    anhaenge: anhaenge.length,
    queries: suchAnfragen.length,
    chunks: scoredDocs.length,
    sendImagesInFinalCall,
    verwendetesModell,
    ocrMs,
    embedMs,
    searchMs,
    rerankMs,
    genMs,
    totalMs,
  });

  return {
    antwort,
    quellen: relevanteQuellen,
    modell: verwendetesModell,
    dauerMs: String(totalMs),
    anzahlChunks: String(scoredDocs.length),
  };
}

export const normChat = onCall(
  {
    timeoutSeconds: 120,
    memory: "512MiB",
    cors: true,
  },
  async (req: CallableRequest<ChatRequestData>): Promise<ChatResponse> => {
    if (!req.auth?.uid) {
      throw new HttpsError("unauthenticated", "Bitte zuerst anmelden.");
    }

    const db = getFirestore();
    const userCtx = await loadUserAuthContext(db, req.auth.uid);
    if (!userCtx.approved) {
      throw new HttpsError("permission-denied", "Benutzerkonto ist noch nicht freigeschaltet.");
    }

    const data = req.data ?? {};
    const frage = (data.frage ?? "").trim();
    if (!frage) {
      throw new HttpsError("invalid-argument", "Feld 'frage' ist erforderlich.");
    }
    if (frage.length > 20_000) {
      throw new HttpsError("invalid-argument", "Anfrage überschreitet das Limit von 20.000 Zeichen.");
    }

    const historie = data.historie ?? [];
    const filterNormIds = data.normIds ?? [];
    const filterOrgId = (data.orgId ?? "").trim() || undefined;
    if (filterOrgId && !(await verifyOrgAccess(db, userCtx, filterOrgId))) {
      throw new HttpsError("permission-denied", "Kein Zugriff auf diese Organisation.");
    }
    const fastMode = !!data.fastMode;
    const rawAnhaenge = (data.anhaenge ?? [])
      .map((a) => ({
        mimeType: a.mimeType ?? "",
        base64Data: a.base64Data ?? "",
      }))
      .filter((a) => a.mimeType && a.base64Data);
    const attCheck = validateAttachments(rawAnhaenge);
    if (!attCheck.ok) {
      throw new HttpsError("invalid-argument", attCheck.error);
    }
    const anhaenge = attCheck.items;

    try {
      return await fuehreNormChatAus(db, {
        frage,
        historie,
        filterNormIds,
        filterOrgId,
        fastMode,
        anhaenge,
      });
    } catch (err) {
      logger.error("normChat failed", err);
      throw new HttpsError(
        "internal",
        err instanceof Error ? err.message : String(err)
      );
    }
  }
);

// ---------------------------------------------------------------------------
// 3) Chat-Endpoint als HTTP (umgeht cloud_functions Web-Plugin / Int64-Bug)
// ---------------------------------------------------------------------------

export const normChatHttp = onRequest(
  {
    timeoutSeconds: 120,
    memory: "512MiB",
    cors: true,
  },
  async (req: Request, res: Response) => {
    if (req.method !== "POST") {
      res.status(405).json({ error: "method_not_allowed" });
      return;
    }
    const auth = req.headers.authorization;
    if (!auth?.startsWith("Bearer ")) {
      res.status(401).json({ error: "missing_auth_header" });
      return;
    }
    const db = getFirestore();
    let userCtx: UserAuthContext;
    try {
      const decoded = await getAuth().verifyIdToken(auth.slice(7));
      userCtx = await loadUserAuthContext(db, decoded.uid);
      if (!userCtx.approved) {
        res.status(403).json({ error: "user_not_approved" });
        return;
      }
    } catch (err) {
      logger.warn("Token verification failed", err);
      res.status(401).json({ error: "invalid_token" });
      return;
    }

    const data = (req.body ?? {}) as ChatRequestData & {
      mode?: string;
      system?: string;
      prompt?: string;
      stream?: boolean;
      suchbegriffe?: string[];
      ausfuehrungsjahr?: number;
    };

    const requestedOrgId = String(data.orgId ?? "").trim();
    if (requestedOrgId && !(await verifyOrgAccess(db, userCtx, requestedOrgId))) {
      res.status(403).json({ error: "org_access_denied" });
      return;
    }

    if (data.mode === "wizard_rag") {
      try {
        const orgId = requestedOrgId;
        const ausfuehrungsjahr =
          typeof data.ausfuehrungsjahr === "number" &&
          data.ausfuehrungsjahr >= 1980 &&
          data.ausfuehrungsjahr <= 2035
            ? data.ausfuehrungsjahr
            : undefined;
        const queries = (Array.isArray(data.suchbegriffe) ? data.suchbegriffe : [])
          .map((q) => String(q ?? "").trim())
          .filter((q) => q.length >= 4)
          .slice(0, 10);
        if (queries.length === 0) {
          res.json({
            normenKontext: "",
            stichtagHinweise: [],
            gefundeneNormen: [],
            anzahlChunks: 0,
          });
          return;
        }

        const embeddings = await embedTexts(queries, "RETRIEVAL_QUERY");
        const validEmbeddings = embeddings.filter(
          (e) => e && e.length === EMBEDDING_DIMS
        );
        if (validEmbeddings.length === 0) {
          res.json({
            normenKontext: "",
            stichtagHinweise: [],
            gefundeneNormen: [],
            anzahlChunks: 0,
          });
          return;
        }

        let baseQuery: FirebaseFirestore.Query = db.collection("norm_chunks");
        if (orgId) {
          baseQuery = baseQuery.where("orgId", "==", orgId);
        }
        const limitPerQ = Math.max(4, Math.ceil(28 / validEmbeddings.length));
        const vectorSnaps = await Promise.all(
          validEmbeddings.map((emb) =>
            baseQuery
              .findNearest({
                vectorField: "embedding",
                queryVector: FieldValue.vector(emb),
                limit: limitPerQ,
                distanceMeasure: "COSINE",
              })
              .get()
          )
        );

        // Round-Robin-Deduplizierung über alle Beweisfragen (max. 24 Top-Chunks)
        const chunkMap = new Map<string, FirebaseFirestore.QueryDocumentSnapshot>();
        const maxRank = vectorSnaps.reduce((m, s) => Math.max(m, s.docs.length), 0);
        for (let rank = 0; rank < maxRank && chunkMap.size < 24; rank++) {
          for (const s of vectorSnaps) {
            const doc = s.docs[rank];
            if (doc && !chunkMap.has(doc.id) && chunkMap.size < 24) {
              chunkMap.set(doc.id, doc);
            }
          }
        }
        const selectedChunks = Array.from(chunkMap.values());

        // Metadaten (Ausgabe, gueltigVon, gueltigBis, aktualitaetStatus) aus organizations/{orgId}/normen laden
        const normIds = Array.from(
          new Set(
            selectedChunks
              .map((c) => c.data().normId)
              .filter((id): id is number => typeof id === "number")
          )
        );
        const normMetaMap = new Map<number, Record<string, unknown>>();
        if (orgId && normIds.length > 0) {
          const refs = normIds.map((nid) =>
            db.collection("organizations").doc(orgId).collection("normen").doc(String(nid))
          );
          const metaSnaps = await db.getAll(...refs);
          for (const ms of metaSnaps) {
            if (ms.exists) {
              const md = ms.data() ?? {};
              const nid = typeof md.id === "number" ? md.id : parseInt(ms.id, 10);
              if (Number.isFinite(nid)) normMetaMap.set(nid, md);
            }
          }
        }

        const stichtagHinweise: string[] = [];
        const gefundeneNormen: Record<string, unknown>[] = [];
        const seenNormKeys = new Set<string>();

        const parseYear = (s: string): number | null => {
          const m = s.match(/\b(19\d{2}|20\d{2})\b/);
          return m ? parseInt(m[1], 10) : null;
        };

        for (const md of normMetaMap.values()) {
          const nummer = String(md.nummer ?? "").trim();
          const titel = String(md.titel ?? "").trim();
          const ausgabe = String(md.ausgabe ?? "").trim();
          const gueltigVon = String(md.gueltigVon ?? ausgabe).trim();
          const gueltigBis = String(md.gueltigBis ?? "").trim();
          const status = String(md.aktualitaetStatus ?? "").trim();
          const notiz = String(md.aktualitaetNotiz ?? "").trim();
          const key = `${nummer}|${ausgabe}`;
          if (seenNormKeys.has(key)) continue;
          seenNormKeys.add(key);

          let stichtagPassend: boolean | null = null;
          if (ausfuehrungsjahr) {
            const yVon = parseYear(gueltigVon);
            const yBis =
              !gueltigBis || gueltigBis.toLowerCase() === "heute"
                ? 2099
                : parseYear(gueltigBis) ?? 2099;
            if (yVon !== null) {
              stichtagPassend = ausfuehrungsjahr >= yVon && ausfuehrungsjahr <= yBis;
              if (yVon > ausfuehrungsjahr) {
                stichtagHinweise.push(
                  `${nummer} (${ausgabe}): Ausgabe erschien erst NACH dem Ausführungsjahr ${ausfuehrungsjahr} — für die Beurteilung der ${ausfuehrungsjahr} erbrachten Leistung ist ggf. die Vorgängerausgabe maßgeblich.`
                );
              } else if (yBis < ausfuehrungsjahr) {
                stichtagHinweise.push(
                  `${nummer} (${ausgabe}, gültig ${gueltigVon} bis ${gueltigBis}): War zum Ausführungsjahr ${ausfuehrungsjahr} bereits zurückgezogen — für die Beurteilung ist die Nachfolgeausgabe maßgeblich (${notiz || "neuerer Stand prüfen"}).`
                );
              } else if (gueltigBis && gueltigBis.toLowerCase() !== "heute" && yBis >= ausfuehrungsjahr) {
                stichtagHinweise.push(
                  `${nummer} (${ausgabe}, gültig ${gueltigVon} bis ${gueltigBis}): War zum Ausführungsjahr ${ausfuehrungsjahr} gültig, wurde inzwischen aber durch eine neuere Ausgabe ersetzt (${notiz || "neuer Stand"}).`
                );
              }
            }
          }

          gefundeneNormen.push({
            id: md.id,
            nummer,
            titel,
            ausgabe,
            gueltigVon,
            gueltigBis,
            aktualitaetStatus: status,
            stichtagPassend,
          });
        }

        const kontextBlocks = selectedChunks.map((c) => {
          const d = c.data();
          const nid = typeof d.normId === "number" ? d.normId : -1;
          const meta = normMetaMap.get(nid);
          const nummer = String(meta?.nummer ?? d.nummer ?? "").trim();
          const titel = String(meta?.titel ?? d.titel ?? "").trim();
          const ausgabe = String(meta?.ausgabe ?? "").trim();
          const gueltigVon = String(meta?.gueltigVon ?? ausgabe).trim();
          const gueltigBis = String(meta?.gueltigBis ?? "").trim();
          const page = d.page ?? 0;
          const validStr = gueltigVon
            ? ` · Ausgabe ${ausgabe || gueltigVon}${gueltigBis ? ` (gültig ${gueltigVon}–${gueltigBis})` : ""}`
            : "";
          return `[Norm-Datenbank: ${nummer}${titel ? ` – ${titel}` : ""}${validStr} · S. ${page}]\n${String(d.text ?? "").slice(0, 1400)}`;
        });

        res.json({
          normenKontext: kontextBlocks.join("\n\n---\n\n"),
          stichtagHinweise: Array.from(new Set(stichtagHinweise)),
          gefundeneNormen,
          anzahlChunks: selectedChunks.length,
        });
        return;
      } catch (err) {
        logger.error("normChatHttp wizard_rag failed", err);
        res.status(500).json({
          error: "internal",
          message: err instanceof Error ? err.message : String(err),
        });
        return;
      }
    }

    if (data.mode === "direct_json") {
      try {
        const system = String(data.system ?? "").trim();
        const prompt = String(data.prompt ?? data.frage ?? "").trim();
        if (!prompt) {
          res.status(400).json({ error: "prompt_required" });
          return;
        }
        const rawJson = await generateAnswer({
          system,
          userPrompt: prompt,
          temperature: 0.1,
          maxOutputTokens: 8192,
          responseMimeType: "application/json",
          model: GEN_MODEL_FAST,
        });
        res.json({
          antwort: rawJson,
          quellen: [],
          modell: GEN_MODEL_FAST,
          dauerMs: "0",
          anzahlChunks: "0",
        });
        return;
      } catch (err) {
        logger.error("normChatHttp direct_json failed", err);
        res.status(500).json({
          error: "internal",
          message: err instanceof Error ? err.message : String(err),
        });
        return;
      }
    }

    const frage = (data.frage ?? "").trim();
    if (!frage) {
      res.status(400).json({ error: "frage_required" });
      return;
    }
    if (frage.length > 20_000) {
      res.status(400).json({ error: "frage_too_long" });
      return;
    }

    const historie = data.historie ?? [];
    const filterNormIds = data.normIds ?? [];
    const filterOrgId = requestedOrgId || undefined;
    const fastMode = !!data.fastMode;
    const rawAnhaenge = (data.anhaenge ?? [])
      .map((a: any) => ({
        mimeType: String(a?.mimeType ?? ""),
        base64Data: String(a?.base64Data ?? ""),
      }))
      .filter((a) => a.mimeType && a.base64Data);
    const attCheck = validateAttachments(rawAnhaenge);
    if (!attCheck.ok) {
      res.status(400).json({ error: "invalid_attachments", message: attCheck.error });
      return;
    }
    const anhaenge = attCheck.items;

    const useStream = !!data.stream;

    if (useStream) {
      // text/event-stream (SSE) + flushHeaders verhindert Proxy-Buffering in Google Cloud Run / GFE!
      res.status(200);
      res.setHeader("Content-Type", "text/event-stream; charset=utf-8");
      res.setHeader("Cache-Control", "no-cache, no-transform");
      res.setHeader("X-Accel-Buffering", "no");
      res.flushHeaders?.();
      const writeEvent = (obj: Record<string, unknown>) => {
        if (!res.writableEnded) {
          try {
            res.write(`data: ${JSON.stringify(obj)}\n\n`);
          } catch {
            // Verbindung bereits geschlossen
          }
        }
      };
      const heartbeat = setInterval(() => {
        if (!res.writableEnded) {
          try {
            res.write(": ping\n\n");
          } catch {
            // ignore
          }
        }
      }, 10_000);
      res.on("close", () => clearInterval(heartbeat));

      try {
        const result = await fuehreNormChatAus(db, {
          frage,
          historie,
          filterNormIds,
          filterOrgId,
          fastMode,
          anhaenge,
          onStatus: (text) => writeEvent({ type: "status", text }),
          onDelta: (text) => writeEvent({ type: "delta", text }),
        });
        clearInterval(heartbeat);
        writeEvent({ type: "done", ...result });
        if (!res.writableEnded) res.end();
      } catch (err) {
        clearInterval(heartbeat);
        logger.error("normChatHttp stream failed", err);
        writeEvent({
          type: "error",
          message: err instanceof Error ? err.message : String(err),
        });
        if (!res.writableEnded) res.end();
      }
      return;
    }

    // Standard-JSON-Modus (z. B. Flutter-App): sofort Header + Leerzeichen-Heartbeat alle 10 s
    res.status(200);
    res.setHeader("Content-Type", "application/json; charset=utf-8");
    res.setHeader("Cache-Control", "no-cache, no-transform");
    res.write(" ");
    const heartbeat = setInterval(() => {
      if (!res.writableEnded) {
        try {
          res.write(" ");
        } catch {
          // Verbindung bereits geschlossen
        }
      }
    }, 10_000);

    try {
      const result = await fuehreNormChatAus(db, {
        frage,
        historie,
        filterNormIds,
        filterOrgId,
        fastMode,
        anhaenge,
      });
      clearInterval(heartbeat);
      if (!res.writableEnded) {
        res.end(JSON.stringify(result));
      }
    } catch (err) {
      clearInterval(heartbeat);
      logger.error("normChatHttp failed", err);
      if (!res.writableEnded) {
        res.end(
          JSON.stringify({
            error: "internal",
            message: err instanceof Error ? err.message : String(err),
          })
        );
      }
    }
  }
);

// ---------------------------------------------------------------------------
// 4) Destatis GENESIS-Online Proxy (CORS-Workaround)
// ---------------------------------------------------------------------------

interface DestatisRequest {
  username?: string;
  password?: string;
  tableId?: string;
}

export const destatisProxy = onRequest(
  {
    timeoutSeconds: 60,
    memory: "256MiB",
    cors: true,
  },
  async (req: Request, res: Response) => {
    if (req.method !== "POST") {
      res.status(405).json({ error: "method_not_allowed" });
      return;
    }

    const auth = req.headers.authorization;
    if (!auth?.startsWith("Bearer ")) {
      res.status(401).json({ error: "missing_auth_header" });
      return;
    }
    const db = getFirestore();
    try {
      const decoded = await getAuth().verifyIdToken(auth.slice(7));
      const userCtx = await loadUserAuthContext(db, decoded.uid);
      if (!userCtx.approved) {
        res.status(403).json({ error: "user_not_approved" });
        return;
      }
    } catch (err) {
      logger.warn("Token verification failed", err);
      res.status(401).json({ error: "invalid_token" });
      return;
    }

    const data = (req.body ?? {}) as DestatisRequest;
    const username = (data.username ?? "").trim();
    const password = data.password ?? "";
    const tableId = (data.tableId ?? "61261-0001").trim();
    if (!username || !password) {
      res.status(400).json({ error: "credentials_required" });
      return;
    }
    if (!/^[0-9]{5}-[0-9]{4}$/.test(tableId)) {
      res.status(400).json({ error: "invalid_table_id" });
      return;
    }

    const params = new URLSearchParams({
      username,
      password,
      name: tableId,
      area: "all",
      format: "csv",
      compress: "false",
      transpose: "false",
      language: "de",
    });
    const url = `https://www-genesis.destatis.de/genesisWS/rest/2020/data/tablefile?${params.toString()}`;

    try {
      const r = await fetch(url, {
        method: "GET",
        signal: AbortSignal.timeout(30_000),
      });
      const body = await r.text();
      res
        .status(r.status)
        .set("Content-Type", "text/csv; charset=utf-8")
        .send(body);
    } catch (err) {
      logger.error("destatisProxy failed", err);
      res.status(502).json({
        error: "upstream_failed",
        message: err instanceof Error ? err.message : String(err),
      });
    }
  }
);
