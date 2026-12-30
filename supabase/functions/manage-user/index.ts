// Gestion des comptes par un professeur : liste (e-mails), modification, nouveau mot de passe, suppression.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
const pwd = () => { const c = "abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"; const a = crypto.getRandomValues(new Uint32Array(12)); return Array.from(a, (x) => c[x % c.length]).join(""); };

const ROOT_ID = "5514f9d9-473f-456a-8f20-3aab976981d1"; // compte de Clément : jamais supprimable, ni mot de passe/rôle/e-mail modifiables par personne, même par lui-même

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const url = Deno.env.get("SUPABASE_URL")!;
    const caller = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
    const { data: u } = await caller.auth.getUser();
    if (!u?.user) return json({ error: "Non connecté" }, 401);
    const { data: me } = await caller.from("profiles").select("role,actif").eq("id", u.user.id).single();
    if (!me || !me.actif || me.role !== "admin") return json({ error: "Réservé à l’administrateur" }, 403);
    const isAdmin = me.role === "admin";
    const ELEVES = ["btsa1", "btsa2", "bachelor"];

    const body = await req.json();
    const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
    const id = String(body.user_id ?? "");

    if (body.action === "list") {
      const emails: Record<string, string> = {};
      for (let page = 1; page <= 10; page++) {
        const { data, error } = await admin.auth.admin.listUsers({ page, perPage: 1000 });
        if (error) return json({ error: error.message }, 500);
        for (const x of data.users) emails[x.id] = x.email ?? "";
        if (data.users.length < 1000) break;
      }
      return json({ emails });
    }
    if (body.action === "purge_eleves") {
      // supprime tous les comptes élèves ; ceux qui ont un historique sont anonymisés et bloqués
      const { data: eleves, error: e0 } = await admin.from("profiles").select("id").in("role", ELEVES);
      if (e0) return json({ error: e0.message }, 500);
      let supprimes = 0, archives = 0;
      for (const x of eleves ?? []) {
        const { error } = await admin.auth.admin.deleteUser(x.id);
        if (error) continue;
        const { error: ed } = await admin.from("profiles").delete().eq("id", x.id);
        if (!ed) { supprimes++; continue; }
        // historique : la fiche reste, rendue anonyme
        await admin.from("profiles").update({ prenom: "Ancien", nom: "élève", actif: false, supprime: true }).eq("id", x.id);
        archives++;
      }
      return json({ ok: true, supprimes, archives });
    }
    if (!id) return json({ error: "Compte manquant" }, 400);
    // seuls les admins touchent aux comptes professeurs / admin et aux rôles
    const { data: cible } = await admin.from("profiles").select("role").eq("id", id).maybeSingle();
    const tr = cible?.role ?? "btsa1";
    if (!isAdmin && (!ELEVES.includes(tr) || (body.role && !ELEVES.includes(body.role)))) return json({ error: "Réservé à l'administrateur" }, 403);

    if (id === ROOT_ID && ["reset_password", "delete"].includes(body.action)) return json({ error: "Ce compte est protégé et ne peut pas être modifié ici." }, 403);

    if (body.action === "reset_password") {
      const password = String(body.password ?? "").trim() || pwd();
      if (password.length < 8) return json({ error: "Mot de passe trop court (8 caractères minimum)" }, 400);
      const { error } = await admin.auth.admin.updateUserById(id, { password });
      return error ? json({ error: error.message }, 400) : json({ password });
    }

    if (body.action === "update") {
      const patch: Record<string, unknown> = {};
      if (typeof body.prenom === "string") patch.prenom = body.prenom.trim();
      if (typeof body.nom === "string") patch.nom = body.nom.trim();
      if (body.role === "admin" || body.role === "prof" || ELEVES.includes(body.role)) {
        if (id === u.user.id && body.role !== me.role) return json({ error: "Vous ne pouvez pas changer votre propre rôle" }, 400);
        if (id === ROOT_ID && body.role !== cible?.role) return json({ error: "Le rôle de ce compte est protégé et ne peut pas être modifié." }, 400);
        patch.role = body.role;
      }
      if (Object.keys(patch).length) {
        const { error } = await admin.from("profiles").update(patch).eq("id", id);
        if (error) return json({ error: error.message }, 400);
      }
      if (typeof body.email === "string" && body.email.trim()) {
        const email = body.email.trim().toLowerCase();
        if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) return json({ error: "E-mail invalide" }, 400);
        if (id === ROOT_ID) return json({ error: "L'e-mail de ce compte est protégé et ne peut pas être modifié." }, 400);
        const { error } = await admin.auth.admin.updateUserById(id, { email, email_confirm: true });
        if (error) return json({ error: error.message }, 400);
      }
      return json({ ok: true });
    }

    if (body.action === "delete") {
      if (id === u.user.id) return json({ error: "Vous ne pouvez pas supprimer votre propre compte" }, 400);
      // 1) le compte de connexion est supprimé (plus de connexion possible, l'e-mail est libéré)
      const { error } = await admin.auth.admin.deleteUser(id);
      if (error && !/not found/i.test(error.message)) return json({ error: error.message }, 400);
      // 2) la fiche est supprimée ; si le compte a un historique (ventes, stock, préparations), elle est conservée
      //    pour garder le nom sur les commandes, mais désactivée et masquée de la liste des comptes
      await admin.from("profil_categories").delete().eq("profile_id", id);
      await admin.from("profil_secteurs").delete().eq("profile_id", id);
      const { error: e2 } = await admin.from("profiles").delete().eq("id", id);
      if (!e2) return json({ ok: true, supprime: true });
      const { error: e3 } = await admin.from("profiles").update({ actif: false, supprime: true }).eq("id", id);
      if (e3) return json({ error: e3.message }, 400);
      return json({ ok: true, supprime: true, conserve: true });
    }
    return json({ error: "Action inconnue" }, 400);
  } catch (e) { return json({ error: String((e as Error).message ?? e) }, 500); }
});
