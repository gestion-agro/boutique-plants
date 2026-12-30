// Met à jour le Google Sheet "Suivi des quantités" depuis Supabase, via l'API Google Sheets (compte de service).
// Déclenchée par le bouton de l'espace lycée (compte connecté) ou par une tâche planifiée (en-tête x-cron-secret).
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-secret" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
// Colonnes des canaux : F, G, H… (une par canal, ajoutée automatiquement) ; la dernière avant « Qté vendue (total) » = « Autres canaux ».
const colL = (i: number) => { let s = "", n = i + 1; while (n > 0) { const m = (n - 1) % 26; s = String.fromCharCode(65 + m) + s; n = Math.floor((n - 1) / 26); } return s; };
const COL0 = 5;                                                                          // index de la colonne F
const L1 = 7, L2 = 260;                                                              // lignes de données de chaque onglet
const norm = (s: unknown) => String(s ?? "").normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase().replace(/\s+/g, " ").trim();
const b64url = (b: ArrayBuffer | string) => btoa(typeof b === "string" ? b : String.fromCharCode(...new Uint8Array(b))).replace(/=/g, "").replace(/\+/g, "-").replace(/\//g, "_");
// Seules ces personnes peuvent modifier le Google Sheet ; tout le monde d'autre (élève avec le lien de partage, etc.) le voit en lecture
// seule, SAUF la colonne « Qté prévue » des onglets d'année (D7:D260), que les BTSA 1 doivent pouvoir remplir à la main.
const EDITEURS = ["vente-pm@glossy-champion-426109-j2.iam.gserviceaccount.com", "sophie.bossy@terre-horizon.fr", "clement.thieuleux@gmail.com"];
const DESC_PROTECTION = "Verrouillage automatique (sync-sheet) : ne pas supprimer, recréé à chaque synchronisation";
// Une synchronisation fait des dizaines d'appels à l'API Google Sheets d'affilée : en cas de quota dépassé (429) ou
// d'indisponibilité passagère (503), Google demande de réessayer après un court délai plutôt que d'abandonner tout de suite.
// Sans ce filet, un seul appel raté au mauvais moment pouvait laisser un onglet à moitié écrit (ex. en-têtes manquants)
// sans qu'aucune erreur ne remonte, ce qui causait l'erreur « colonne introuvable » au prochain passage.
const gfetch = async (url: string, opts: RequestInit) => {
  let r = await fetch(url, opts);
  for (let i = 0; i < 4 && (r.status === 429 || r.status === 503); i++) { await new Promise((res) => setTimeout(res, 400 * 2 ** i)); r = await fetch(url, opts); }
  return r;
};

async function googleToken(sa: { client_email: string; private_key: string }) {
  const now = Math.floor(Date.now() / 1000);
  const head = b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64url(JSON.stringify({ iss: sa.client_email, scope: "https://www.googleapis.com/auth/spreadsheets", aud: "https://oauth2.googleapis.com/token", iat: now, exp: now + 3600 }));
  const pem = sa.private_key.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  const der = Uint8Array.from(atob(pem), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(`${head}.${claims}`));
  const r = await fetch("https://oauth2.googleapis.com/token", { method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: `${head}.${claims}.${b64url(sig)}` }) });
  const j = await r.json(); if (!r.ok) throw new Error("Google (jeton) : " + JSON.stringify(j));
  return j.access_token as string;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const url = Deno.env.get("SUPABASE_URL")!;
    const cron = Deno.env.get("CRON_SECRET");
    if (!(cron && req.headers.get("x-cron-secret") === cron)) {
      const caller = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
      const { data: staff } = await caller.rpc("is_staff");
      if (staff !== true) return json({ error: "Accès refusé" }, 403);
    }
    const sheetId = Deno.env.get("SHEET_ID")!;
    // juste le lien du Google Sheet (affiché en permanence sur la page), sans déclencher toute la synchronisation
    const body = await req.json().catch(() => ({}));
    if (body.action === "url") return json({ url: `https://docs.google.com/spreadsheets/d/${sheetId}/edit` });
    const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
    const { data: reg } = await admin.from("reglages").select("valeur").eq("cle", "token_bilan").single();
    if (!reg) return json({ error: "token_bilan manquant (migration 4)" }, 500);
    // campagne en cours = année de la vente : de septembre N-1 à août N (changement d'année automatique)
    const nowP = new Date(new Date().toLocaleString("en-US", { timeZone: "Europe/Paris" }));
    const campagne = nowP.getFullYear() + (nowP.getMonth() >= 8 ? 1 : 0);
    const { data: gelRow } = await admin.from("reglages").select("valeur").eq("cle", "sync_gel").maybeSingle();
    const gel = gelRow ? Number(gelRow.valeur) : 0;   // campagne clôturée par une suppression : le Sheet n'est plus touché
    const years = [String(campagne)];
    const token = await googleToken(JSON.parse(Deno.env.get("GOOGLE_SERVICE_ACCOUNT")!));
    const gh = { Authorization: `Bearer ${token}`, "Content-Type": "application/json" };
    const base = `https://sheets.googleapis.com/v4/spreadsheets/${sheetId}`;
    const n = L2 - L1 + 1, out: Record<string, unknown> = {};
    const AUTRES = "Autres canaux", COL_TOTAL = "Qté vendue (total)";
    // crée l'onglet de l'année s'il n'existe pas, entièrement construit par le script (en-têtes, mise en forme, formules) —
    // ne dépend plus d'un onglet existant à copier, pour fonctionner même quand tous les onglets ont été supprimés.
    const ensureTab = async (y: string) => {
      const rm = await gfetch(`${base}?fields=sheets.properties(sheetId,title)`, { headers: gh });
      const jm = await rm.json(); if (!rm.ok) throw new Error("Google (onglets) : " + JSON.stringify(jm));
      const tabs = jm.sheets.map((t: any) => t.properties);
      let tab = tabs.find((t: any) => t.title === y);
      if (tab) {
        // l'onglet existe déjà : s'il a bien ses en-têtes ET rien d'étranger dans la zone titre (ex. l'en-tête d'un autre
        // genre d'onglet collé là par un vieux bug), rien à faire. Sinon — onglet laissé à moitié construit par une
        // synchronisation interrompue, ou avec un reste d'un autre contenu — on (re)construit tout ci-dessous, sans jamais
        // toucher aux lignes de données (D7:D260 « Qté prévue » comprise).
        const rh = await gfetch(`${base}/values/${encodeURIComponent(`'${y}'!A3:AZ${L1 - 1}`)}`, { headers: gh });
        const jh = await rh.json(); if (!rh.ok) throw new Error(`Google (en-têtes ${y}) : ` + JSON.stringify(jh));
        const vals = (jh.values ?? []) as unknown[][];
        const ligne3 = vals[0] ?? [], ligneEntetes = vals[(L1 - 1) - 3] ?? [];
        const entetesOk = ligneEntetes.map(String).some((x) => norm(x) === "qte vendue (total)");
        const ligne3Vide = !ligne3.some((x) => String(x ?? "").trim() !== "");
        if (entetesOk && ligne3Vide) return false;
      }
      const { data: cs } = await admin.from("canaux").select("nom").order("nom");
      const hd = [...(cs ?? []).map((c: any) => String(c.nom).trim()).filter((v: string) => v), AUTRES];
      const lastL = colL(COL0 + hd.length - 1), totL = colL(COL0 + hd.length);
      let sid: number;
      if (!tab) {
        const r = await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ addSheet: { properties: { title: y, index: 0, gridProperties: { frozenRowCount: L1 - 1, frozenColumnCount: 3 } } } }] }) });
        const j = await r.json(); if (!r.ok) throw new Error("Google (création onglet " + y + ") : " + JSON.stringify(j));
        sid = j.replies[0].addSheet.properties.sheetId;
      } else sid = tab.sheetId;
      const head = ["Espèce", "Variété", "Catégorie", "Qté prévue", "Qté produite", ...hd, COL_TOTAL];
      const tot = ["TOTAL", "", "", `=SUM(D${L1}:D${L2})`, `=SUM(E${L1}:E${L2})`, ...hd.map((_: string, i: number) => `=SUM(${colL(COL0 + i)}${L1}:${colL(COL0 + i)}${L2})`), `=SUM(${totL}${L1}:${totL}${L2})`];
      const totLignes = Array.from({ length: n }, (_, i) => [`=SUM(F${L1 + i}:${lastL}${L1 + i})`]);
      // efface d'abord toute la zone titre/description/total/en-têtes (lignes 1 à 6) : un onglet réparé peut garder un reste
      // de contenu d'un autre genre d'onglet (ex. collé là par l'ancien bug) au-delà des cellules qu'on réécrit ci-dessous.
      // Les lignes de données (7+, dont la « Qté prévue » déjà saisie) ne sont jamais touchées.
      await gfetch(`${base}/values:batchClear`, { method: "POST", headers: gh, body: JSON.stringify({ ranges: [`'${y}'!A1:AZ6`] }) });
      const rv = await gfetch(`${base}/values:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ valueInputOption: "USER_ENTERED", data: [
        { range: `'${y}'!A1`, values: [[`Suivi de la campagne ${y}`]] },
        { range: `'${y}'!A2`, values: [["« Qté prévue » : à remplir par les BTSA 1 lors du choix des plants (quantité qu'ils comptent produire). Le reste (Qté produite, ventes par canal, total) se met à jour automatiquement depuis le site. Une ligne par produit, ajoutée automatiquement au fur et à mesure des productions enregistrées."]] },
        { range: `'${y}'!A5:${totL}5`, values: [tot] },
        { range: `'${y}'!A6:${totL}6`, values: [head] },
        { range: `'${y}'!${totL}${L1}:${totL}${L2}`, values: totLignes },
      ] }) });
      const jv = await rv.json(); if (!rv.ok) throw new Error(`Google (en-têtes onglet ${y}) : ` + JSON.stringify(jv));   // sans cette vérification, un échec passait inaperçu et laissait l'onglet sans en-têtes
      await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [
        { repeatCell: { range: { sheetId: sid, startRowIndex: 5, endRowIndex: 6, startColumnIndex: 0, endColumnIndex: 6 + hd.length }, cell: { userEnteredFormat: { textFormat: { bold: true, foregroundColor: { red: 1, green: 1, blue: 1 } }, backgroundColor: { red: 0.18, green: 0.42, blue: 0.24 }, wrapStrategy: "WRAP" } }, fields: "userEnteredFormat(textFormat,backgroundColor,wrapStrategy)" } },
        { repeatCell: { range: { sheetId: sid, startRowIndex: 4, endRowIndex: 5, startColumnIndex: 0, endColumnIndex: 6 + hd.length }, cell: { userEnteredFormat: { textFormat: { bold: true } } }, fields: "userEnteredFormat.textFormat.bold" } },
        { repeatCell: { range: { sheetId: sid, startRowIndex: 0, endRowIndex: 1, startColumnIndex: 0, endColumnIndex: 1 }, cell: { userEnteredFormat: { textFormat: { bold: true, fontSize: 14 } } }, fields: "userEnteredFormat.textFormat" } },
        { updateDimensionProperties: { range: { sheetId: sid, dimension: "COLUMNS", startIndex: 0, endIndex: 3 }, properties: { pixelSize: 140 }, fields: "pixelSize" } },
        { updateDimensionProperties: { range: { sheetId: sid, dimension: "COLUMNS", startIndex: 3, endIndex: 6 + hd.length }, properties: { pixelSize: 100 }, fields: "pixelSize" } },
      ] }) });
      return true;
    };

    // lit les en-têtes des canaux d'un onglet (de F jusqu'avant « Qté vendue (total) »)
    const canauxDe = (row: unknown[] | undefined, y: string) => {
      const r = (row ?? []).map(String), end = r.findIndex((x) => norm(x) === "qte vendue (total)");
      if (end < 1) throw new Error(`Onglet ${y} : colonne « Qté vendue (total) » introuvable`);
      return r.slice(0, end);
    };
    // ajoute une colonne par canal de la base qui n'a pas encore la sienne (onglets par année + Synthèse)
    const alignerCanaux = async () => {
      const { data: cs } = await admin.from("canaux").select("nom").order("nom");
      const noms = (cs ?? []).map((c: any) => String(c.nom).trim()).filter((n: string) => n && norm(n) !== "autres canaux");
      const rm = await gfetch(`${base}?fields=sheets.properties(sheetId,title)`, { headers: gh });
      const jm = await rm.json(); if (!rm.ok) throw new Error("Google (onglets) : " + JSON.stringify(jm));
      const tabs = jm.sheets.map((t: any) => t.properties);
      const annees = tabs.filter((t: any) => /^\d{4}$/.test(t.title));
      if (!annees.length) return 0;
      const rg = await gfetch(`${base}/values:batchGet?` + annees.map((t: any) => `ranges=${encodeURIComponent(`'${t.title}'!F${L1 - 1}:AZ${L1 - 1}`)}`).join("&"), { headers: gh });
      const jg = await rg.json(); if (!rg.ok) throw new Error("Google (en-têtes) : " + JSON.stringify(jg));
      const hds: Record<string, string[]> = {};
      annees.forEach((t: any, i: number) => { hds[t.title] = canauxDe(jg.valueRanges[i].values?.[0], t.title); });
      let ajoutes = 0;
      const write = (data: unknown[]) => gfetch(`${base}/values:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ valueInputOption: "USER_ENTERED", data }) });
      for (const t of annees) {
        const hd = hds[t.title];
        for (const nom of noms) {
          if (hd.slice(0, -1).some((x) => norm(x) === norm(nom))) continue;
          const col = COL0 + hd.length - 1;                                   // position actuelle de « Autres canaux »
          const ri = await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ insertDimension: { range: { sheetId: t.sheetId, dimension: "COLUMNS", startIndex: col, endIndex: col + 1 }, inheritFromBefore: true } }] }) });
          const ji = await ri.json(); if (!ri.ok) throw new Error(`Google (colonne ${nom}, ${t.title}) : ` + JSON.stringify(ji));
          const L = colL(col);
          await write([{ range: `'${t.title}'!${L}${L1 - 2}`, values: [[`=SUM(${L}${L1}:${L}${L2})`]] }, { range: `'${t.title}'!${L}${L1 - 1}`, values: [[nom]] }]);
          hd.splice(hd.length - 1, 0, nom); ajoutes++;
        }
      }
      // Synthèse : une colonne par canal, qui pointe vers la ligne TOTAL de chaque onglet
      const syn = tabs.find((t: any) => norm(t.title) === "synthese");
      if (syn && ajoutes) {
        const r4 = await (await gfetch(`${base}/values/${encodeURIComponent("'" + syn.title + "'!A4:AZ4")}`, { headers: gh })).json();
        const sh = ((r4.values?.[0] ?? []) as string[]).map(String);
        const ra = await (await gfetch(`${base}/values/${encodeURIComponent("'" + syn.title + "'!A5:A60")}`, { headers: gh })).json();
        const lignes: [number, string][] = ((ra.values ?? []) as string[][]).map((v, i) => [i + 5, String(v[0] ?? "")] as [number, string]).filter(([, y]) => hds[y]);
        for (const nom of noms) {
          if (sh.some((x, j) => j > 5 && norm(x) === norm(nom))) continue;
          const a = sh.findIndex((x) => norm(x) === "autres canaux"); if (a < 0) continue;
          const ri = await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ insertDimension: { range: { sheetId: syn.sheetId, dimension: "COLUMNS", startIndex: a, endIndex: a + 1 }, inheritFromBefore: true } }] }) });
          const ji = await ri.json(); if (!ri.ok) throw new Error(`Google (Synthèse, ${nom}) : ` + JSON.stringify(ji));
          const L = colL(a);
          await write([{ range: `'${syn.title}'!${L}4`, values: [[nom]] }, ...lignes.map(([row, y]) => ({ range: `'${syn.title}'!${L}${row}`, values: [[`='${y}'!${colL(COL0 + hds[y].findIndex((x, j) => j < hds[y].length - 1 && norm(x) === norm(nom)))}${L1 - 2}`]] }))]);
          sh.splice(a, 0, nom);
        }
      }
      return ajoutes;
    };

    // Verrouille chaque onglet (nouveau ou déjà existant) pour qu'il ne soit modifiable que par EDITEURS — sauf la colonne
    // « Qté prévue » des onglets d'année, laissée ouverte à tous ceux qui ont accès en modification au classeur (les BTSA 1).
    // Idempotent : repère ses propres protections via leur description pour ne jamais les recréer en double à chaque synchro,
    // et ne touche donc pas à une protection posée manuellement par ailleurs. S'applique tout seul à un onglet créé en cours
    // de campagne suivante, sans rien à refaire à la main chaque année.
    const protegerTout = async () => {
      const rm = await gfetch(`${base}?fields=sheets(properties(sheetId,title),protectedRanges(description))`, { headers: gh });
      const jm = await rm.json(); if (!rm.ok) throw new Error("Google (protections, lecture) : " + JSON.stringify(jm));
      let n2 = 0;
      for (const s of jm.sheets ?? []) {
        const sid = s.properties.sheetId, titre = s.properties.title;
        if ((s.protectedRanges ?? []).some((p: any) => p.description === DESC_PROTECTION)) continue;
        const protectedRange: Record<string, unknown> = { range: { sheetId: sid }, description: DESC_PROTECTION, editors: { users: EDITEURS } };
        if (/^\d{4}$/.test(titre)) protectedRange.unprotectedRanges = [{ sheetId: sid, startRowIndex: L1 - 1, endRowIndex: L2, startColumnIndex: 3, endColumnIndex: 4 }];
        const r = await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ addProtectedRange: { protectedRange } }] }) });
        const j = await r.json(); if (!r.ok) throw new Error(`Google (protection ${titre}) : ` + JSON.stringify(j));
        n2++;
      }
      return n2;
    };

    // Onglet « Synthèse » : une ligne par campagne, calculée depuis l'onglet de chaque année ; recréé s'il a été supprimé.
    // Mise en page choisie par défaut (modifiable ensuite) : A-F = totaux (campagne, qté prévue/produite/vendue, CA prévu/réalisé),
    // puis une colonne par canal (ajoutée automatiquement par alignerCanaux) pointant vers le total de ce canal dans l'onglet de l'année.
    const majSynthese = async () => {
      const rm = await (await gfetch(`${base}?fields=sheets.properties(sheetId,title)`, { headers: gh })).json();
      const tt = (rm.sheets ?? []).map((t: any) => t.properties);
      const annees = tt.filter((t: any) => /^\d{4}$/.test(t.title)).map((t: any) => t.title).sort();
      if (!annees.length) return;
      const rg = await gfetch(`${base}/values:batchGet?` + annees.map((y: string) => `ranges=${encodeURIComponent(`'${y}'!F${L1 - 1}:AZ${L1 - 1}`)}`).join("&"), { headers: gh });
      const jg = await rg.json(); if (!rg.ok) throw new Error("Google (en-têtes Synthèse) : " + JSON.stringify(jg));
      const totCol: Record<string, string> = {};
      annees.forEach((y: string, i: number) => { totCol[y] = colL(COL0 + canauxDe(jg.valueRanges[i].values?.[0], y).length); });
      let syn = tt.find((t: any) => norm(t.title) === "synthese");
      if (!syn) {
        const r = await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ addSheet: { properties: { title: "Synthèse", gridProperties: { frozenRowCount: 4, frozenColumnCount: 1 } } } }] }) });
        const j = await r.json(); if (!r.ok) throw new Error("Google (Synthèse) : " + JSON.stringify(j));
        syn = j.replies[0].addSheet.properties;
      }
      await gfetch(`${base}/values:batchClear`, { method: "POST", headers: gh, body: JSON.stringify({ ranges: ["'Synthèse'!A1:F60"] }) });
      await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [
        { repeatCell: { range: { sheetId: syn.sheetId, startRowIndex: 3, endRowIndex: 4, startColumnIndex: 0, endColumnIndex: 6 }, cell: { userEnteredFormat: { textFormat: { bold: true, foregroundColor: { red: 1, green: 1, blue: 1 } }, backgroundColor: { red: 0.18, green: 0.42, blue: 0.24 }, wrapStrategy: "WRAP" } }, fields: "userEnteredFormat(textFormat,backgroundColor,wrapStrategy)" } },
        { repeatCell: { range: { sheetId: syn.sheetId, startRowIndex: 0, endRowIndex: 1, startColumnIndex: 0, endColumnIndex: 1 }, cell: { userEnteredFormat: { textFormat: { bold: true, fontSize: 14 } } }, fields: "userEnteredFormat.textFormat" } },
        { repeatCell: { range: { sheetId: syn.sheetId, startRowIndex: 4, endRowIndex: 60, startColumnIndex: 4, endColumnIndex: 6 }, cell: { userEnteredFormat: { numberFormat: { type: "CURRENCY", pattern: "#,##0.00 €" } } }, fields: "userEnteredFormat.numberFormat" } },
        { updateDimensionProperties: { range: { sheetId: syn.sheetId, dimension: "COLUMNS", startIndex: 0, endIndex: 6 }, properties: { pixelSize: 130 }, fields: "pixelSize" } },
      ] }) });
      await gfetch(`${base}/values:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ valueInputOption: "USER_ENTERED", data: [
        { range: "'Synthèse'!A1", values: [["Synthèse de toutes les campagnes"]] },
        { range: "'Synthèse'!A2", values: [["Une ligne par campagne, calculée automatiquement depuis l'onglet de chaque année. Les colonnes à droite (ajoutées automatiquement) détaillent les quantités vendues par canal. Ne rien saisir ici."]] },
        { range: "'Synthèse'!A4:F4", values: [["Campagne", "Qté prévue totale", "Qté produite totale", "Qté vendue totale", "CA prévu (€)", "CA réalisé (€)"]] },
        { range: `'Synthèse'!A5:F${4 + annees.length}`, values: annees.map((y: string) => [y, `='${y}'!D5`, `='${y}'!E5`, `='${y}'!${totCol[y]}5`, `='CA ${y}'!E5`, `='CA ${y}'!F5`]) },
      ] }) });
    };

    // Onglet « CA AAAA » : prix unitaire, CA prévu (Qté prévue × prix) et CA réalisé par canal ; recalculé à chaque synchronisation.
    // Les lignes suivent exactement celles de l'onglet de l'année (mêmes numéros de ligne). Onglet « Synthèse CA » : une ligne par année.
    const ecrireCA = async (y: string, hd: string[], ids: unknown[][], index: Record<string, number>, agg: Record<string, any>) => {
      const nom = `CA ${y}`, nc = hd.length, last = colL(6 + nc - 1);
      const rm = await (await gfetch(`${base}?fields=sheets.properties(sheetId,title)`, { headers: gh })).json();
      let tab = (rm.sheets ?? []).map((t: any) => t.properties).find((t: any) => t.title === nom);
      if (!tab) {
        const r = await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ addSheet: { properties: { title: nom, gridProperties: { frozenRowCount: 6, frozenColumnCount: 2 } } } }] }) });
        const j = await r.json(); if (!r.ok) throw new Error("Google (onglet " + nom + ") : " + JSON.stringify(j));
        tab = j.replies[0].addSheet.properties;
      }
      const sid = tab.sheetId;
      // efface jusqu'à AZ (pas seulement jusqu'à la largeur actuelle) : si le nombre de canaux a diminué depuis la
      // dernière synchronisation, les anciennes colonnes au-delà de « last » ne doivent pas garder leurs valeurs figées.
      await gfetch(`${base}/values:batchClear`, { method: "POST", headers: gh, body: JSON.stringify({ ranges: [`'${nom}'!A1:AZ${L2}`] }) });
      const rows: unknown[][] = Array.from({ length: L2 - L1 + 1 }, () => Array(6 + nc).fill(""));
      const rev: Record<number, string> = {}; for (const [k, i] of Object.entries(index)) rev[i] = k;
      for (let i = 0; i < rows.length; i++) {
        const L = L1 + i, a = rev[i] ? agg[rev[i]] : null;
        if (ids[i][0] === "") continue;
        const row = rows[i];
        row[0] = `='${y}'!A${L}`; row[1] = `='${y}'!B${L}`; row[2] = `='${y}'!C${L}`;
        row[3] = a && a.prix != null ? a.prix : "";
        row[4] = `=SUM('${y}'!D${L})*D${L}`;   // sans virgule : fonctionne quel que soit le réglage régional du tableur
        row[5] = `=SUM(G${L}:${last}${L})`;
        if (a) a.ca.forEach((x: number, j: number) => { row[6 + j] = x ? Math.round(x * 100) / 100 : ""; });
      }
      const tot = ["TOTAL", "", "", "", ...Array.from({ length: 2 + nc }, (_, j) => { const c = colL(4 + j); return `=SUM(${c}${L1}:${c}${L2})`; })];
      const head = ["Espèce", "Variété", "Catégorie", "Prix unitaire (€)", "CA prévu (€)", "CA réalisé (€)", ...hd.map((h) => "CA " + h + " (€)")];
      const eur = (c0: number, c1: number) => ({ repeatCell: { range: { sheetId: sid, startRowIndex: 4, endRowIndex: L2, startColumnIndex: c0, endColumnIndex: c1 }, cell: { userEnteredFormat: { numberFormat: { type: "CURRENCY", pattern: "#,##0.00 €;-#,##0.00 €;;@" } } }, fields: "userEnteredFormat.numberFormat" } });
      await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [
        eur(3, 6 + nc),
        { repeatCell: { range: { sheetId: sid, startRowIndex: 5, endRowIndex: 6, startColumnIndex: 0, endColumnIndex: 6 + nc }, cell: { userEnteredFormat: { textFormat: { bold: true, foregroundColor: { red: 1, green: 1, blue: 1 } }, backgroundColor: { red: 0.18, green: 0.42, blue: 0.24 }, wrapStrategy: "WRAP" } }, fields: "userEnteredFormat(textFormat,backgroundColor,wrapStrategy)" } },
        { repeatCell: { range: { sheetId: sid, startRowIndex: 4, endRowIndex: 5, startColumnIndex: 0, endColumnIndex: 6 + nc }, cell: { userEnteredFormat: { textFormat: { bold: true } } }, fields: "userEnteredFormat.textFormat.bold" } },
        { repeatCell: { range: { sheetId: sid, startRowIndex: 0, endRowIndex: 1, startColumnIndex: 0, endColumnIndex: 1 }, cell: { userEnteredFormat: { textFormat: { bold: true, fontSize: 14 } } }, fields: "userEnteredFormat.textFormat" } },
        { updateDimensionProperties: { range: { sheetId: sid, dimension: "COLUMNS", startIndex: 0, endIndex: 3 }, properties: { pixelSize: 150 }, fields: "pixelSize" } },
        { updateDimensionProperties: { range: { sheetId: sid, dimension: "COLUMNS", startIndex: 3, endIndex: 6 + nc }, properties: { pixelSize: 105 }, fields: "pixelSize" } },
      ] }) });
      const rw = await gfetch(`${base}/values:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ valueInputOption: "USER_ENTERED", data: [
        { range: `'${nom}'!A1`, values: [[`Chiffre d'affaires ${y}`]] },
        { range: `'${nom}'!A2`, values: [["Calculé automatiquement : prix du catalogue, CA prévu = Qté prévue × prix, CA réalisé = ventes réellement faites (caisse + retraits). Ne rien saisir ici : l'onglet est réécrit à chaque synchronisation."]] },
        { range: `'${nom}'!A5:${last}5`, values: [tot] }, { range: `'${nom}'!A6:${last}6`, values: [head] },
        { range: `'${nom}'!A${L1}:${last}${L2}`, values: rows }] }) });
      const jw = await rw.json(); if (!rw.ok) throw new Error(`Google (écriture ${nom}) : ` + JSON.stringify(jw));
      // Synthèse CA : une ligne par année ayant un onglet « CA AAAA »
      const rt = await (await gfetch(`${base}?fields=sheets.properties(sheetId,title)`, { headers: gh })).json();
      const tt = (rt.sheets ?? []).map((t: any) => t.properties);
      const anneesCA = tt.map((t: any) => t.title).filter((t: string) => /^CA \d{4}$/.test(t)).sort();
      let syn = tt.find((t: any) => t.title === "Synthèse CA");
      if (!syn) {
        const r = await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ addSheet: { properties: { title: "Synthèse CA" } } }] }) });
        const j = await r.json(); if (!r.ok) throw new Error("Google (Synthèse CA) : " + JSON.stringify(j));
        syn = j.replies[0].addSheet.properties;
      }
      await gfetch(`${base}/values:batchClear`, { method: "POST", headers: gh, body: JSON.stringify({ ranges: ["'Synthèse CA'!A1:D60"] }) });
      await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [
        { repeatCell: { range: { sheetId: syn.sheetId, startRowIndex: 3, endRowIndex: 60, startColumnIndex: 1, endColumnIndex: 4 }, cell: { userEnteredFormat: { numberFormat: { type: "CURRENCY", pattern: "#,##0.00 €;-#,##0.00 €;;@" } } }, fields: "userEnteredFormat.numberFormat" } },
        { repeatCell: { range: { sheetId: syn.sheetId, startRowIndex: 2, endRowIndex: 3, startColumnIndex: 0, endColumnIndex: 4 }, cell: { userEnteredFormat: { textFormat: { bold: true, foregroundColor: { red: 1, green: 1, blue: 1 } }, backgroundColor: { red: 0.18, green: 0.42, blue: 0.24 } } }, fields: "userEnteredFormat(textFormat,backgroundColor)" } },
        { updateDimensionProperties: { range: { sheetId: syn.sheetId, dimension: "COLUMNS", startIndex: 0, endIndex: 4 }, properties: { pixelSize: 130 }, fields: "pixelSize" } },
      ] }) });
      await gfetch(`${base}/values:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ valueInputOption: "USER_ENTERED", data: [
        { range: "'Synthèse CA'!A1", values: [["Synthèse du chiffre d'affaires par campagne"]] },
        { range: "'Synthèse CA'!A3:D3", values: [["Campagne", "CA prévu (€)", "CA réalisé (€)", "Réalisé / prévu"]] },
        { range: `'Synthèse CA'!A4:D${3 + anneesCA.length}`, values: anneesCA.map((t: string) => [t.slice(3), `='${t}'!E5`, `='${t}'!F5`, `=IFERROR(C${4 + anneesCA.indexOf(t)}/B${4 + anneesCA.indexOf(t)})`]) }] }) });
      await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ repeatCell: { range: { sheetId: syn.sheetId, startRowIndex: 3, endRowIndex: 60, startColumnIndex: 3, endColumnIndex: 4 }, cell: { userEnteredFormat: { numberFormat: { type: "PERCENT", pattern: "0%;-0%;;@" } } }, fields: "userEnteredFormat.numberFormat" } }] }) });
    };

    // Onglet « Catalogue » (toujours à jour) et « Catalogue AAAA » (daté, une copie par campagne) : reflet du catalogue du site
    // (produit, variété, catégorie, prix, stock, visible). Réécrits à chaque synchronisation TANT QUE la campagne est en cours ;
    // dès que l'année change, l'onglet de l'année précédente n'est plus touché et garde la liste telle qu'elle était.
    const ecrireCatalogue = async (nom: string, datee: boolean) => {
      const { data: ps, error } = await admin.from("produits").select("nom,variete,categorie,prix,stock,actif").order("categorie").order("nom").order("variete");
      if (error) throw new Error("Base (catalogue) : " + error.message);
      const rm = await (await gfetch(`${base}?fields=sheets.properties(sheetId,title)`, { headers: gh })).json();
      let tab = (rm.sheets ?? []).map((t: any) => t.properties).find((t: any) => t.title === nom);
      const nouveau = !tab;
      if (!tab) {
        const r = await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ addSheet: { properties: { title: nom, gridProperties: { frozenRowCount: 3 } } } }] }) });
        const j = await r.json(); if (!r.ok) throw new Error(`Google (onglet ${nom}) : ` + JSON.stringify(j));
        tab = j.replies[0].addSheet.properties;
      }
      const sid = tab.sheetId, rows = (ps ?? []) as any[], fin = Math.max(rows.length + 3, 400);
      await gfetch(`${base}/values:batchClear`, { method: "POST", headers: gh, body: JSON.stringify({ ranges: [`'${nom}'!A1:F${fin}`] }) });
      if (nouveau) await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [
        { repeatCell: { range: { sheetId: sid, startRowIndex: 2, endRowIndex: 3, startColumnIndex: 0, endColumnIndex: 6 }, cell: { userEnteredFormat: { textFormat: { bold: true, foregroundColor: { red: 1, green: 1, blue: 1 } }, backgroundColor: { red: 0.18, green: 0.42, blue: 0.24 } } }, fields: "userEnteredFormat(textFormat,backgroundColor)" } },
        { repeatCell: { range: { sheetId: sid, startRowIndex: 3, endRowIndex: 1000, startColumnIndex: 3, endColumnIndex: 4 }, cell: { userEnteredFormat: { numberFormat: { type: "CURRENCY", pattern: "#,##0.00 €" } } }, fields: "userEnteredFormat.numberFormat" } },
        { repeatCell: { range: { sheetId: sid, startRowIndex: 0, endRowIndex: 1, startColumnIndex: 0, endColumnIndex: 1 }, cell: { userEnteredFormat: { textFormat: { bold: true, fontSize: 14 } } }, fields: "userEnteredFormat.textFormat" } },
        { updateDimensionProperties: { range: { sheetId: sid, dimension: "COLUMNS", startIndex: 0, endIndex: 6 }, properties: { pixelSize: 140 }, fields: "pixelSize" } },
      ] }) });
      const maj = new Date().toLocaleString("fr-FR", { timeZone: "Europe/Paris" });
      const note = datee
        ? `Catalogue de la campagne ${nom.replace("Catalogue ", "")}, mis à jour automatiquement tant que cette campagne est en cours (dernière màj le ${maj}). Une fois la campagne suivante commencée, cet onglet n'est plus touché : il garde la liste telle qu'elle était. Ne rien saisir ici.`
        : `Catalogue actuel du site, mis à jour automatiquement le ${maj}. Pour changer un prix ou un produit : espace lycée › Produits. Ne rien saisir ici.`;
      const rw = await gfetch(`${base}/values:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ valueInputOption: "RAW", data: [
        { range: `'${nom}'!A1`, values: [[datee ? `Catalogue ${nom.replace("Catalogue ", "")} (lecture seule)` : "Catalogue du site (lecture seule)"]] },
        { range: `'${nom}'!A2`, values: [[note]] },
        { range: `'${nom}'!A3:F3`, values: [["Espèce", "Variété", "Catégorie", "Prix unitaire (€)", "Stock", "Visible sur le site"]] },
        { range: `'${nom}'!A4:F${3 + rows.length}`, values: rows.map((p) => [p.nom, p.variete ?? "", p.categorie ?? "", Number(p.prix), Number(p.stock ?? 0), p.actif ? "oui" : "non"]) }].filter((d: any) => d.values.length) }) });
      const jw = await rw.json(); if (!rw.ok) throw new Error(`Google (écriture ${nom}) : ` + JSON.stringify(jw));
      return rows.length;
    };

    // Onglet « Débouchés AAAA » : un tableau des débouchés (canaux) de la campagne : plants vendus, CA, parts, prix moyen. Formules sans virgule.
    const ecrireDebouches = async (y: string, hd: string[]) => {
      const nom = `Débouchés ${y}`, n = hd.length, fin = 4 + n;          // lignes 5 .. 4+n = un débouché par ligne (pas de total)
      const rm = await (await gfetch(`${base}?fields=sheets.properties(sheetId,title)`, { headers: gh })).json();
      let tab = (rm.sheets ?? []).map((t: any) => t.properties).find((t: any) => t.title === nom);
      const nouveau = !tab;
      if (!tab) {
        const r = await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ addSheet: { properties: { title: nom } } }] }) });
        const j = await r.json(); if (!r.ok) throw new Error("Google (onglet " + nom + ") : " + JSON.stringify(j));
        tab = j.replies[0].addSheet.properties;
      }
      const sid = tab.sheetId;
      await gfetch(`${base}/values:batchClear`, { method: "POST", headers: gh, body: JSON.stringify({ ranges: [`'${nom}'!A1:F60`] }) });
      if (nouveau) await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [
        { repeatCell: { range: { sheetId: sid, startRowIndex: 3, endRowIndex: 4, startColumnIndex: 0, endColumnIndex: 3 }, cell: { userEnteredFormat: { textFormat: { bold: true, foregroundColor: { red: 1, green: 1, blue: 1 } }, backgroundColor: { red: 0.18, green: 0.42, blue: 0.24 }, wrapStrategy: "WRAP" } }, fields: "userEnteredFormat(textFormat,backgroundColor,wrapStrategy)" } },
        { repeatCell: { range: { sheetId: sid, startRowIndex: 0, endRowIndex: 1, startColumnIndex: 0, endColumnIndex: 1 }, cell: { userEnteredFormat: { textFormat: { bold: true, fontSize: 14 } } }, fields: "userEnteredFormat.textFormat" } },
        { repeatCell: { range: { sheetId: sid, startRowIndex: 4, endRowIndex: 60, startColumnIndex: 2, endColumnIndex: 3 }, cell: { userEnteredFormat: { numberFormat: { type: "CURRENCY", pattern: "#,##0.00 €" } } }, fields: "userEnteredFormat.numberFormat" } },
        { updateDimensionProperties: { range: { sheetId: sid, dimension: "COLUMNS", startIndex: 0, endIndex: 1 }, properties: { pixelSize: 190 }, fields: "pixelSize" } },
        { updateDimensionProperties: { range: { sheetId: sid, dimension: "COLUMNS", startIndex: 1, endIndex: 3 }, properties: { pixelSize: 120 }, fields: "pixelSize" } },
      ] }) });
      await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ repeatCell: { range: { sheetId: sid, startRowIndex: 4, endRowIndex: 60, startColumnIndex: 0, endColumnIndex: 6 }, cell: { userEnteredFormat: { textFormat: { bold: false } } }, fields: "userEnteredFormat.textFormat.bold" } }] }) });
      const lignes = hd.map((c, j) => { const L = 5 + j;
        return [c, `='${y}'!${colL(COL0 + j)}5`, `='CA ${y}'!${colL(6 + j)}5`]; });
      const rw = await gfetch(`${base}/values:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ valueInputOption: "USER_ENTERED", data: [
        { range: `'${nom}'!A1`, values: [[`Débouchés de la campagne ${y}`]] },
        { range: `'${nom}'!A2`, values: [["Un débouché = un canal de vente créé sur le site (espace lycée › Canaux). Plants vendus et CA réalisé se mettent à jour automatiquement ; un nouveau canal apparaît ici tout seul."]] },
        { range: `'${nom}'!A4:C4`, values: [["Débouché", "Plants vendus", "CA réalisé (€)"]] },
        { range: `'${nom}'!A5:C${fin}`, values: lignes }] }) });
      const jw = await rw.json(); if (!rw.ok) throw new Error(`Google (écriture ${nom}) : ` + JSON.stringify(jw));
    };

    // onglet « Questionnaire AAAA » : résultats anonymes (nombre de réponses par question), réécrit à chaque synchronisation
    const ecrireQuestionnaire = async (y: string) => {
      const { data, error } = await admin.rpc("bilan_questionnaire", { p_annee: Number(y), p_token: reg.valeur });
      if (error) throw new Error("Base (questionnaire) : " + error.message);
      const nom = `Questionnaire ${y}`;
      const rm = await (await gfetch(`${base}?fields=sheets.properties(sheetId,title)`, { headers: gh })).json();
      let tab = (rm.sheets ?? []).map((t: any) => t.properties).find((t: any) => t.title === nom);
      if (!tab) {
        const r = await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ addSheet: { properties: { title: nom } } }] }) });
        const j = await r.json(); if (!r.ok) throw new Error("Google (onglet " + nom + ") : " + JSON.stringify(j));
        tab = j.replies[0].addSheet.properties;
        await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [
          { repeatCell: { range: { sheetId: tab.sheetId, startRowIndex: 3, endRowIndex: 4, startColumnIndex: 0, endColumnIndex: 4 }, cell: { userEnteredFormat: { textFormat: { bold: true, foregroundColor: { red: 1, green: 1, blue: 1 } }, backgroundColor: { red: 0.18, green: 0.43, blue: 0.24 } } }, fields: "userEnteredFormat(textFormat,backgroundColor)" } },
          { repeatCell: { range: { sheetId: tab.sheetId, startRowIndex: 0, endRowIndex: 1, startColumnIndex: 0, endColumnIndex: 1 }, cell: { userEnteredFormat: { textFormat: { bold: true, fontSize: 14 } } }, fields: "userEnteredFormat.textFormat" } },
          { updateDimensionProperties: { range: { sheetId: tab.sheetId, dimension: "COLUMNS", startIndex: 0, endIndex: 2 }, properties: { pixelSize: 280 }, fields: "pixelSize" } },
        ] }) });
      }
      await gfetch(`${base}/values:batchClear`, { method: "POST", headers: gh, body: JSON.stringify({ ranges: [`'${nom}'!A1:D500`] }) });
      const rows: (string | number)[][] = []; let derniere = "", total = 0;
      for (const r of (data ?? []) as any[]) {
        total = Math.max(total, Number(r.total) || 0);
        const q = r.question === derniere ? "" : r.question; derniere = r.question;
        rows.push([q, r.reponse, Number(r.nb), Number(r.total) > 0 ? Math.round((1000 * Number(r.nb)) / Number(r.total)) / 1000 : 0]);
      }
      const fin = 4 + Math.max(rows.length, 1);
      const rw = await gfetch(`${base}/values:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ valueInputOption: "RAW", data: [
        { range: `'${nom}'!A1`, values: [[`Questionnaire de la campagne ${y} — résultats anonymes`]] },
        { range: `'${nom}'!A2`, values: [["Nombre de réponses par question. Les questions se modifient sur le site (espace lycée › Questionnaire) ; aucune donnée personnelle n'est envoyée ici. Onglet réécrit à chaque synchronisation."]] },
        { range: `'${nom}'!A4:D4`, values: [["Question", "Réponse", "Nombre", "Part des réponses"]] },
        ...(rows.length ? [{ range: `'${nom}'!A5:D${fin}`, values: rows }] : []) ] }) });
      const jw = await rw.json(); if (!rw.ok) throw new Error(`Google (écriture ${nom}) : ` + JSON.stringify(jw));
      await gfetch(`${base}:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ requests: [{ repeatCell: { range: { sheetId: tab.sheetId, startRowIndex: 4, endRowIndex: 500, startColumnIndex: 3, endColumnIndex: 4 }, cell: { userEnteredFormat: { numberFormat: { type: "PERCENT", pattern: "0.0%" } } }, fields: "userEnteredFormat.numberFormat" } }] }) });
      return rows.length;
    };

    for (const y of years) {
      if (Number(y) <= gel) { out[y] = { ignore: "campagne clôturée (données supprimées) : Google Sheet conservé tel quel" }; continue; }
      const { data, error } = await admin.rpc("bilan_quantites", { p_annee: Number(y), p_token: reg.valeur });
      if (error) throw new Error("Base : " + error.message);
      // les onglets de la campagne sont créés dès le début (même sans données), pour qu'on les voie tout de suite
      const cree = await ensureTab(y);
      const nvCol = await alignerCanaux();
      const rh = await gfetch(`${base}/values/${encodeURIComponent(`'${y}'!F${L1 - 1}:AZ${L1 - 1}`)}`, { headers: gh });
      const jh = await rh.json(); if (!rh.ok) throw new Error(`Google (en-têtes ${y}) : ` + JSON.stringify(jh));
      const hd = canauxDe(jh.values?.[0], y), nc = hd.length, lastL = colL(COL0 + nc - 1), totL = colL(COL0 + nc);   // nc = canaux + « Autres canaux »
      // sécurité : efface tout ce qui traîne après la colonne « Qté vendue (total) » — une ancienne colonne de canal
      // supprimé du site, ou une colonne déplacée/supprimée à la main dans le Sheet — pour ne jamais laisser de
      // données obsolètes et désalignées (ex. un ancien total figé dans une colonne qui n'est plus la bonne).
      await gfetch(`${base}/values:batchClear`, { method: "POST", headers: gh, body: JSON.stringify({ ranges: [`'${y}'!${colL(COL0 + nc + 1)}5:AZ${L2}`] }) });
      const agg: Record<string, { espece: string; variete: string; categorie: string; prod: number; can: number[]; ca: number[]; prix: number | null }> = {};
      for (const r of (data ?? []) as any[]) {
        const k = r.produit_id;   // identifiant stable : ne change pas si le produit est renommé (évite les lignes en double)
        const o = agg[k] ??= { espece: r.espece, variete: r.variete ?? "", categorie: r.categorie, prod: 0, can: Array(nc).fill(0), ca: Array(nc).fill(0), prix: null };
        if (r.prix != null) o.prix = Math.max(o.prix ?? 0, Number(r.prix));
        if (r.genre === "produite") o.prod += Number(r.qte);
        else { let i = hd.findIndex((c, j) => j < nc - 1 && norm(c) === norm(r.canal)); if (i < 0) i = nc - 1; o.can[i] += Number(r.qte); o.ca[i] += Number(r.ca ?? 0); }
      }
      const q = (rng: string) => `ranges=${encodeURIComponent(`'${y}'!${rng}`)}`;
      const rg = await gfetch(`${base}/values:batchGet?${q(`A${L1}:C${L2}`)}&${q(`E${L1}:${lastL}${L2}`)}`, { headers: gh });
      const jg = await rg.json(); if (!rg.ok) throw new Error(`Google (lecture ${y}) : ` + JSON.stringify(jg));
      const pad = (rows: unknown[][] | undefined, w: number) => Array.from({ length: n }, (_, i) => Array.from({ length: w }, (_, j) => (rows?.[i]?.[j] ?? "")));
      const ids = pad(jg.valueRanges[0].values, 3), vals = pad(jg.valueRanges[1].values, nc + 1);
      // correspondance ligne <-> produit, mémorisée en base (table sheet_lignes) : ne dépend plus du nom affiché dans le
      // Sheet, donc renommer un produit met à jour sa ligne existante au lieu d'en créer une seconde en double.
      const { data: liens } = await admin.from("sheet_lignes").select("produit_id,ligne").eq("annee", Number(y));
      const index: Record<string, number> = {}, reliees = new Set<number>();
      (liens ?? []).forEach((l: any) => { if (l.ligne >= 0 && l.ligne < n) { index[l.produit_id] = l.ligne; reliees.add(l.ligne); } });
      // lignes pas encore reliées (créées avant cette version) : repérées une fois par leur nom actuel, puis reliées ci-dessous
      const parNom: Record<string, number> = {};
      ids.forEach((r, i) => { if (!reliees.has(i) && r[0] !== "") parNom[norm(r[0]) + "|" + norm(r[1])] = i; });
      const prochaineLibre = (apres: number) => { let j = apres + 1; while (j < n && (ids[j][0] !== "" || reliees.has(j))) j++; return j < n ? j : -1; };
      let libre = ids.findIndex((r, i) => r[0] === "" && !reliees.has(i)), ajoutes = 0;
      const aLier: { produit_id: string; ligne: number }[] = [];
      for (const [k, a] of Object.entries(agg)) {
        if (k in index) continue;
        let i = parNom[norm(a.espece) + "|" + norm(a.variete)];
        if (i === undefined) { if (libre < 0) continue; i = libre; libre = prochaineLibre(i); ajoutes++; }
        index[k] = i; reliees.add(i); aLier.push({ produit_id: k, ligne: i });
      }
      if (aLier.length) {
        const { error: eLien } = await admin.from("sheet_lignes").upsert(aLier.map((x) => ({ annee: Number(y), ...x })));
        if (eLien) throw new Error("Base (sheet_lignes) : " + eLien.message);
      }
      for (const [k, i] of Object.entries(index)) { const a = agg[k]; if (a) ids[i] = [a.espece, a.variete, a.categorie]; }   // nom/variété/catégorie suivent le site (renommage d'un produit ou d'une catégorie)
      for (const [k, i] of Object.entries(index)) { const a = agg[k]; vals[i] = a ? [a.prod || "", ...a.can.map((x) => x || "")] : Array(nc + 1).fill(""); }
      const rw = await gfetch(`${base}/values:batchUpdate`, { method: "POST", headers: gh, body: JSON.stringify({ valueInputOption: "RAW", data: [
        { range: `'${y}'!A${L1}:C${L2}`, values: ids }, { range: `'${y}'!E${L1}:${lastL}${L2}`, values: vals }] }) });
      const jw = await rw.json(); if (!rw.ok) throw new Error(`Google (écriture ${y}) : ` + JSON.stringify(jw));
      await ecrireCA(y, hd, ids, index, agg);
      await ecrireDebouches(y, hd);
      let nq = 0; try { nq = await ecrireQuestionnaire(y); } catch (e) { nq = -1; out[y + "_questionnaire"] = String((e as Error).message ?? e); }
      out[y] = { produitsAvecDonnees: Object.keys(agg).length, reponsesQuestionnaire: nq, produitsAjoutes: ajoutes, ...(cree ? { ongletCree: true } : {}), ...(nvCol ? { colonnesCanauxAjoutees: nvCol } : {}) };
    }
    out.catalogue = { produits: await ecrireCatalogue("Catalogue", false) };
    if (Number(campagne) > gel) out[`catalogue_${campagne}`] = { produits: await ecrireCatalogue(`Catalogue ${campagne}`, true) };
    try { await majSynthese(); } catch (e) { out.synthese = String((e as Error).message ?? e); }
    try { const np = await protegerTout(); if (np) out.protections = `${np} onglet(s) verrouillé(s)`; } catch (e) { out.protections = String((e as Error).message ?? e); }
    return json({ ok: true, annees: out, url: `https://docs.google.com/spreadsheets/d/${sheetId}/edit` });
  } catch (e) { return json({ error: String((e as Error).message ?? e) }, 500); }
});