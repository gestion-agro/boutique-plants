// Envoie l'e-mail de confirmation au client quand un élève/prof valide la commande (via Resend)
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
const esc = (s: unknown) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const url = Deno.env.get("SUPABASE_URL")!;
  const caller = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
  const { data: staff } = await caller.rpc("is_staff");
  if (staff !== true) return json({ error: "Accès refusé" }, 403);

  const { commande_id } = await req.json();
  const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: c, error } = await admin.from("commandes")
    .select("id,statut,total,substitution,clients(email,prenom,nom),creneaux(date,heure_debut,heure_fin,libelle,canaux(nom)),commande_lignes(quantite,prix_unitaire,produits!produit_id(nom,variete))")
    .eq("id", commande_id).single();
  if (error || !c) return json({ error: "Commande introuvable" }, 404);
  if (c.statut !== "validee") return json({ error: "Commande non validée" }, 400);

  const { data: st } = await admin.from("reglages").select("valeur").eq("cle", "structure").maybeSingle();
  let nomStructure = "L'équipe des plants"; try { nomStructure = JSON.parse(st?.valeur ?? "{}").nom || nomStructure; } catch { /* valeur par défaut */ }

  const hh = (t: string | null) => { if (!t) return ""; const [a, b] = t.split(":"); return Number(a) + "h" + (b && b !== "00" ? b : ""); };
  const k = c.creneaux;
  const heure = k.heure_debut ? (k.heure_fin ? `, de ${hh(k.heure_debut)} à ${hh(k.heure_fin)}` : `, à partir de ${hh(k.heure_debut)}`) : "";

  const lignes = c.commande_lignes.map((l: any) =>
    `<tr><td>${esc(l.produits.nom)} ${esc(l.produits.variete ?? "")}</td><td>${l.quantite}</td><td>${(l.quantite * l.prix_unitaire).toFixed(2)} €</td></tr>`).join("");
  const html = `<p>Bonjour ${esc(c.clients.prenom)},</p>
  <p>Votre commande est <b>confirmée</b>. Retrait : <b>${esc(c.creneaux.canaux.nom)}${c.creneaux.libelle ? " – " + esc(c.creneaux.libelle) : ""}</b> le <b>${esc(c.creneaux.date)}${heure}</b>. Paiement sur place (espèces ou carte bancaire, chèques non acceptés).</p>
  <table border="1" cellpadding="6" style="border-collapse:collapse"><tr><th>Produit</th><th>Qté</th><th>Total</th></tr>${lignes}</table>
  <p><b>Total : ${Number(c.total).toFixed(2)} €</b></p>
  <p>${c.substitution ? "Vous avez autorisé le remplacement d'un plant manquant par un plant équivalent (au même prix)." : "Vous n'avez pas autorisé de remplacement : en cas de plant manquant, le total sera ajusté."}</p><p>${esc(nomStructure)}</p>`;

  const r = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: { Authorization: `Bearer ${Deno.env.get("RESEND_API_KEY")}`, "Content-Type": "application/json" },
    body: JSON.stringify({ from: Deno.env.get("MAIL_FROM"), to: [c.clients.email], subject: "Confirmation de votre commande de plants", html }),
  });
  if (!r.ok) return json({ error: "Envoi e-mail échoué", detail: await r.text() }, 502);
  return json({ ok: true });
});