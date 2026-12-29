-- ============================================================
-- Schéma complet et à jour du projet plants-shop
-- Généré le 2026-12-29 en rejouant schema.sql + migration_2 à migration_35 dans l'ordre.
-- Permet de recréer la structure actuelle de la base sur un projet Supabase vierge.
-- ============================================================

-- ============ SCHEMA PLANTS SHOP (Supabase / PostgreSQL) ============
create extension if not exists pgcrypto;

create table profiles (
  id uuid primary key references auth.users on delete cascade,
  prenom text, nom text,
  role text not null check (role in ('prof','eleve')),
  actif boolean not null default true,
  created_at timestamptz not null default now()
);

create table produits (
  id uuid primary key default gen_random_uuid(),
  nom text not null,
  categorie text not null,            -- maraîcher / fleurs comestibles / ornementales / aromatiques
  variete text,
  description text,
  image_url text,
  prix numeric(8,2) not null check (prix >= 0),
  stock integer not null default 0 check (stock >= 0),   -- stock DISPONIBLE (réservations déjà déduites)
  actif boolean not null default true,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

create table canaux (id uuid primary key default gen_random_uuid(), nom text not null unique);

create table creneaux (
  id uuid primary key default gen_random_uuid(),
  canal_id uuid not null references canaux on delete cascade,
  date date not null,
  libelle text,                        -- nom facultatif (ex. CSE Dupont)
  capacite integer,                    -- null = illimité (nb de commandes)
  actif boolean not null default true
);
create unique index creneaux_uniq on creneaux (canal_id, date, coalesce(libelle,''));

create table clients (
  id uuid primary key default gen_random_uuid(),
  email text not null unique,
  prenom text not null, nom text not null,
  tel text, age integer check (age between 5 and 120), csp text,
  consentement boolean not null default false,
  created_at timestamptz not null default now()
);

create table commandes (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references clients,
  creneau_id uuid not null references creneaux,
  statut text not null default 'en_attente' check (statut in ('en_attente','validee','retiree','annulee')),
  total numeric(10,2) not null default 0,
  validee_par uuid references profiles, validee_at timestamptz,
  created_at timestamptz not null default now()
);

create table commande_lignes (
  id uuid primary key default gen_random_uuid(),
  commande_id uuid not null references commandes on delete cascade,
  produit_id uuid not null references produits,
  quantite integer not null check (quantite > 0),
  prix_unitaire numeric(8,2) not null
);

create table mouvements_stock (
  id uuid primary key default gen_random_uuid(),
  produit_id uuid not null references produits,
  delta integer not null,
  motif text not null,                 -- production, perte, reservation, annulation, correction...
  commande_id uuid references commandes,
  created_by uuid default auth.uid() references profiles,
  created_at timestamptz not null default now()
);

-- ---------- helpers de droits ----------
create or replace function is_staff() returns boolean language sql stable security definer set search_path=public as
$$ select exists(select 1 from profiles where id = auth.uid() and actif) $$;
create or replace function is_prof() returns boolean language sql stable security definer set search_path=public as
$$ select exists(select 1 from profiles where id = auth.uid() and actif and role='prof') $$;

-- le stock ne peut changer que via les fonctions ci-dessous (traçabilité)
create or replace function protege_stock() returns trigger language plpgsql as $$
begin
  if new.stock <> old.stock and coalesce(current_setting('app.rpc', true),'') <> 'on' then
    raise exception 'Modifier le stock via "ajuster_stock" uniquement';
  end if;
  return new;
end $$;
create trigger t_protege_stock before update on produits for each row execute function protege_stock();

-- ---------- commande publique (réservation = bloque le stock) ----------
create or replace function passer_commande(p_client jsonb, p_creneau uuid, p_lignes jsonb)
returns uuid language plpgsql security definer set search_path=public as $$
declare v_client uuid; v_cmd uuid; v_total numeric := 0; l jsonb; v_prix numeric; v_q int; v_pid uuid; v_cap int; v_n int; v_email text;
begin
  perform set_config('app.rpc','on',true);
  if coalesce((p_client->>'consentement')::boolean,false) is not true then raise exception 'Consentement obligatoire'; end if;
  v_email := lower(trim(p_client->>'email'));
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'E-mail invalide'; end if;
  if coalesce(trim(p_client->>'nom'),'')='' or coalesce(trim(p_client->>'prenom'),'')='' then raise exception 'Nom et prénom obligatoires'; end if;
  if jsonb_typeof(p_lignes)<>'array' or jsonb_array_length(p_lignes) not between 1 and 40 then raise exception 'Panier invalide'; end if;

  select capacite into v_cap from creneaux where id=p_creneau and actif and date >= current_date;
  if not found then raise exception 'Créneau indisponible'; end if;
  select count(*) into v_n from commandes where creneau_id=p_creneau and statut<>'annulee';
  if v_cap is not null and v_n >= v_cap then raise exception 'Créneau complet'; end if;

  insert into clients(email,prenom,nom,tel,age,csp,consentement)
  values (v_email, trim(p_client->>'prenom'), trim(p_client->>'nom'), nullif(trim(p_client->>'tel'),''),
          nullif(p_client->>'age','')::int, nullif(trim(p_client->>'csp'),''), true)
  on conflict (email) do update set prenom=excluded.prenom, nom=excluded.nom, tel=excluded.tel,
     age=coalesce(excluded.age,clients.age), csp=coalesce(excluded.csp,clients.csp), consentement=true
  returning id into v_client;

  insert into commandes(client_id,creneau_id) values (v_client,p_creneau) returning id into v_cmd;

  for l in select * from jsonb_array_elements(p_lignes) loop
    v_pid := (l->>'produit_id')::uuid; v_q := (l->>'quantite')::int;
    if v_q is null or v_q < 1 or v_q > 200 then raise exception 'Quantité invalide'; end if;
    update produits set stock = stock - v_q where id=v_pid and actif and stock >= v_q returning prix into v_prix;
    if not found then raise exception 'Stock insuffisant pour un produit du panier'; end if;
    insert into commande_lignes(commande_id,produit_id,quantite,prix_unitaire) values (v_cmd,v_pid,v_q,v_prix);
    insert into mouvements_stock(produit_id,delta,motif,commande_id,created_by) values (v_pid,-v_q,'reservation',v_cmd,null);
    v_total := v_total + v_q*v_prix;
  end loop;
  update commandes set total=v_total where id=v_cmd;
  return v_cmd;
end $$;
grant execute on function passer_commande(jsonb,uuid,jsonb) to anon, authenticated;

-- ---------- changement de statut (élèves + profs) ----------
create or replace function changer_statut(p_commande uuid, p_statut text) returns void
language plpgsql security definer set search_path=public as $$
declare v_old text; r record;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if p_statut not in ('en_attente','validee','retiree','annulee') then raise exception 'Statut inconnu'; end if;
  perform set_config('app.rpc','on',true);
  select statut into v_old from commandes where id=p_commande for update;
  if v_old is null then raise exception 'Commande introuvable'; end if;
  if v_old='annulee' then raise exception 'Commande déjà annulée'; end if;
  if p_statut='annulee' then
    for r in select produit_id, quantite from commande_lignes where commande_id=p_commande loop
      update produits set stock = stock + r.quantite where id=r.produit_id;
      insert into mouvements_stock(produit_id,delta,motif,commande_id) values (r.produit_id,r.quantite,'annulation',p_commande);
    end loop;
  end if;
  update commandes set statut=p_statut,
     validee_par = case when p_statut='validee' then auth.uid() else validee_par end,
     validee_at  = case when p_statut='validee' then now() else validee_at end
   where id=p_commande;
end $$;

-- ---------- ajustement manuel du stock (production, perte...) ----------
create or replace function ajuster_stock(p_produit uuid, p_delta int, p_motif text) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  perform set_config('app.rpc','on',true);
  update produits set stock = stock + p_delta where id=p_produit;   -- check(stock>=0) protège
  insert into mouvements_stock(produit_id,delta,motif) values (p_produit,p_delta,coalesce(nullif(p_motif,''),'correction'));
end $$;

-- ---------- fin d'année : désactiver tous les élèves ----------
create or replace function archiver_eleves() returns int language plpgsql security definer set search_path=public as $$
declare n int;
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  update profiles set actif=false where role='eleve'; get diagnostics n = row_count; return n;
end $$;

-- ---------- suivi par élève ----------
create view vue_suivi_eleves with (security_invoker=true) as
select p.id, p.prenom, p.nom, p.actif,
  (select count(*) from commandes c where c.validee_par=p.id) as commandes_validees,
  (select coalesce(sum(c.total),0) from commandes c where c.validee_par=p.id) as ca_valide,
  (select count(*) from mouvements_stock m where m.created_by=p.id) as mouvements_stock
from profiles p;

-- ---------- RLS ----------
alter table profiles enable row level security;
alter table produits enable row level security;
alter table canaux enable row level security;
alter table creneaux enable row level security;
alter table clients enable row level security;
alter table commandes enable row level security;
alter table commande_lignes enable row level security;
alter table mouvements_stock enable row level security;

create policy p_sel on profiles for select using (id=auth.uid() or is_staff());
create policy p_upd on profiles for update using (is_prof()) with check (is_prof());
create policy p_del on profiles for delete using (is_prof());

create policy pr_sel on produits for select using (actif or is_staff());
create policy pr_ins on produits for insert with check (is_staff());
create policy pr_upd on produits for update using (is_staff()) with check (is_staff());
create policy pr_del on produits for delete using (is_prof());

create policy ca_sel on canaux for select using (true);
create policy ca_all on canaux for all using (is_prof()) with check (is_prof());

create policy cr_sel on creneaux for select using ((actif and date >= current_date) or is_staff());
create policy cr_ins on creneaux for insert with check (is_staff());
create policy cr_upd on creneaux for update using (is_staff()) with check (is_staff());
create policy cr_del on creneaux for delete using (is_prof());

-- fiches clients : profs ET élèves (lecture + modification), suppression prof (RGPD)
create policy cl_sel on clients for select using (is_staff());
create policy cl_upd on clients for update using (is_staff()) with check (is_staff());
create policy cl_del on clients for delete using (is_prof());

create policy co_sel on commandes for select using (is_staff());
create policy li_sel on commande_lignes for select using (is_staff());
create policy mv_sel on mouvements_stock for select using (is_staff());

insert into canaux(nom) values ('Marché'),('Super U'),('CSE'),('Magasin du lycée'),('Vente interne');

-- ===== MIGRATION 2 : photos, catégories, nouvelle année =====
-- 1) Catégories : seulement maraîcher / fleurs / aromatiques
update produits set categorie='fleurs' where categorie in ('fleurs comestibles','ornementales');

-- 2) Photos importées (Supabase Storage, bucket public "photos")
insert into storage.buckets (id, name, public) values ('photos','photos',true) on conflict (id) do nothing;
create policy "photos_lecture" on storage.objects for select using (bucket_id = 'photos');
create policy "photos_ajout" on storage.objects for insert to authenticated with check (bucket_id = 'photos' and public.is_staff());
create policy "photos_modif" on storage.objects for update to authenticated using (bucket_id = 'photos' and public.is_staff());
create policy "photos_suppr" on storage.objects for delete to authenticated using (bucket_id = 'photos' and public.is_staff());

-- 3) Nouvelle année : vide catalogue + stock (profs seulement)
create or replace function nouvelle_annee() returns jsonb language plpgsql security definer set search_path=public as $$
declare v_del int; v_arch int;
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if exists (select 1 from commandes where statut in ('en_attente','validee')) then
    raise exception 'Il reste des commandes en attente ou validées : passez-les en "retirée" ou annulez-les avant.';
  end if;
  perform set_config('app.rpc','on',true);
  delete from mouvements_stock where produit_id in (select p.id from produits p where not exists (select 1 from commande_lignes l where l.produit_id = p.id));
  delete from produits p where not exists (select 1 from commande_lignes l where l.produit_id = p.id);
  get diagnostics v_del = row_count;
  update produits set actif = false, stock = 0 where actif or stock <> 0;
  get diagnostics v_arch = row_count;
  return jsonb_build_object('supprimes', v_del, 'archives', v_arch);
end $$;
-- ===== MIGRATION 3 : caisse enregistreuse =====
create table ventes_caisse (
  id uuid primary key,                       -- fourni par la caisse (évite les doublons en cas de renvoi)
  created_at timestamptz not null default now(),
  created_by uuid references profiles default auth.uid(),
  canal_id uuid references canaux,
  paiement text not null check (paiement in ('especes','cb','cheque')),
  remise numeric(8,2) not null default 0 check (remise >= 0),
  total numeric(10,2) not null default 0,
  annulee boolean not null default false
);
create table ventes_caisse_lignes (
  id uuid primary key default gen_random_uuid(),
  vente_id uuid not null references ventes_caisse on delete cascade,
  produit_id uuid not null references produits,
  quantite integer not null check (quantite > 0),
  prix_unitaire numeric(8,2) not null
);
alter table ventes_caisse enable row level security;
alter table ventes_caisse_lignes enable row level security;
create policy vc_sel on ventes_caisse for select using (is_staff());
create policy vcl_sel on ventes_caisse_lignes for select using (is_staff());
grant select on ventes_caisse, ventes_caisse_lignes to authenticated;

create or replace function vente_caisse(p_id uuid, p_lignes jsonb, p_paiement text, p_canal uuid default null, p_remise numeric default 0, p_date timestamptz default now())
returns uuid language plpgsql security definer set search_path=public as $$
declare l jsonb; v_pid uuid; v_q int; v_prix numeric; v_total numeric := 0;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if exists (select 1 from ventes_caisse where id = p_id) then return p_id; end if;   -- déjà enregistrée
  if p_paiement not in ('especes','cb','cheque') then raise exception 'Paiement invalide'; end if;
  if jsonb_typeof(p_lignes) <> 'array' or jsonb_array_length(p_lignes) not between 1 and 80 then raise exception 'Ticket invalide'; end if;
  perform set_config('app.rpc','on',true);
  insert into ventes_caisse(id, created_at, canal_id, paiement, remise)
  values (p_id, least(coalesce(p_date, now()), now()), p_canal, p_paiement, greatest(coalesce(p_remise,0),0));
  for l in select * from jsonb_array_elements(p_lignes) loop
    v_pid := (l->>'produit_id')::uuid; v_q := (l->>'quantite')::int;
    if v_q is null or v_q < 1 or v_q > 500 then raise exception 'Quantité invalide'; end if;
    select prix into v_prix from produits where id = v_pid;
    if not found then raise exception 'Produit inconnu'; end if;
    update produits set stock = greatest(stock - v_q, 0) where id = v_pid;   -- la vente a eu lieu : le stock ne bloque pas
    insert into ventes_caisse_lignes(vente_id, produit_id, quantite, prix_unitaire) values (p_id, v_pid, v_q, v_prix);
    insert into mouvements_stock(produit_id, delta, motif) values (v_pid, -v_q, 'vente caisse');
    v_total := v_total + v_q * v_prix;
  end loop;
  update ventes_caisse set total = greatest(v_total - remise, 0) where id = p_id;
  return p_id;
end $$;

create or replace function annuler_vente_caisse(p_id uuid) returns void
language plpgsql security definer set search_path=public as $$
declare r record;
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if (select annulee from ventes_caisse where id = p_id) is not false then raise exception 'Vente introuvable ou déjà annulée'; end if;
  perform set_config('app.rpc','on',true);
  for r in select produit_id, quantite from ventes_caisse_lignes where vente_id = p_id loop
    update produits set stock = stock + r.quantite where id = r.produit_id;
    insert into mouvements_stock(produit_id, delta, motif) values (r.produit_id, r.quantite, 'annulation caisse');
  end loop;
  update ventes_caisse set annulee = true where id = p_id;
end $$;
-- ===== MIGRATION 4 : bilan des quantités pour le Google Sheet =====
-- 1) Réglage secret (illisible depuis le site : RLS activé, aucune règle d'accès)
create table if not exists reglages (cle text primary key, valeur text not null);
alter table reglages enable row level security;
revoke all on reglages from anon, authenticated;

-- 2) Choisissez un code long et aléatoire (à recopier ensuite dans le Google Sheet) :
--    insert into reglages(cle, valeur) values ('token_bilan', 'REMPLACEZ-PAR-UN-CODE-LONG-ET-ALEATOIRE')
--      on conflict (cle) do update set valeur = excluded.valeur;

-- 3) Quantités produites et vendues par année, produit et canal (aucune donnée client)
create or replace function bilan_quantites(p_annee int, p_token text)
returns table(espece text, variete text, categorie text, genre text, canal text, qte bigint)
language plpgsql security definer set search_path=public as $$
begin
  if p_token is null or p_token is distinct from (select r.valeur from reglages r where r.cle = 'token_bilan') then
    raise exception 'Accès refusé';
  end if;
  return query
  -- produites : entrées de stock (production, stock initial, import, correction positive)
  select p.nom, p.variete, p.categorie, 'produite'::text, ''::text, sum(m.delta)::bigint
    from mouvements_stock m join produits p on p.id = m.produit_id
   where m.delta > 0 and m.motif not in ('annulation', 'annulation caisse')
     and extract(year from m.created_at at time zone 'Europe/Paris') = p_annee
   group by p.nom, p.variete, p.categorie
  union all
  -- vendues à la caisse (ventes non annulées)
  select p.nom, p.variete, p.categorie, 'vendue'::text, coalesce(c.nom, '')::text, sum(l.quantite)::bigint
    from ventes_caisse v
    join ventes_caisse_lignes l on l.vente_id = v.id
    join produits p on p.id = l.produit_id
    left join canaux c on c.id = v.canal_id
   where not v.annulee and extract(year from v.created_at at time zone 'Europe/Paris') = p_annee
   group by p.nom, p.variete, p.categorie, coalesce(c.nom, '')
  union all
  -- vendues en ligne (commandes retirées), au canal du retrait
  select p.nom, p.variete, p.categorie, 'vendue'::text, c.nom::text, sum(l.quantite)::bigint
    from commandes o
    join creneaux k on k.id = o.creneau_id
    join canaux c on c.id = k.canal_id
    join commande_lignes l on l.commande_id = o.id
    join produits p on p.id = l.produit_id
   where o.statut = 'retiree' and extract(year from k.date) = p_annee
   group by p.nom, p.variete, p.categorie, c.nom;
end $$;
grant execute on function bilan_quantites(int, text) to anon, authenticated;

-- ===== migration_2.sql =====
-- ===== MIGRATION 2 : photos, catégories, nouvelle année =====
-- 1) Catégories : seulement maraîcher / fleurs / aromatiques
update produits set categorie='fleurs' where categorie in ('fleurs comestibles','ornementales');

-- 2) Photos importées (Supabase Storage, bucket public "photos")
insert into storage.buckets (id, name, public) values ('photos','photos',true) on conflict (id) do nothing;
create policy "photos_lecture" on storage.objects for select using (bucket_id = 'photos');
create policy "photos_ajout" on storage.objects for insert to authenticated with check (bucket_id = 'photos' and public.is_staff());
create policy "photos_modif" on storage.objects for update to authenticated using (bucket_id = 'photos' and public.is_staff());
create policy "photos_suppr" on storage.objects for delete to authenticated using (bucket_id = 'photos' and public.is_staff());

-- 3) Nouvelle année : vide catalogue + stock (profs seulement)
create or replace function nouvelle_annee() returns jsonb language plpgsql security definer set search_path=public as $$
declare v_del int; v_arch int;
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if exists (select 1 from commandes where statut in ('en_attente','validee')) then
    raise exception 'Il reste des commandes en attente ou validées : passez-les en "retirée" ou annulez-les avant.';
  end if;
  perform set_config('app.rpc','on',true);
  delete from mouvements_stock where produit_id in (select p.id from produits p where not exists (select 1 from commande_lignes l where l.produit_id = p.id));
  delete from produits p where not exists (select 1 from commande_lignes l where l.produit_id = p.id);
  get diagnostics v_del = row_count;
  update produits set actif = false, stock = 0 where actif or stock <> 0;
  get diagnostics v_arch = row_count;
  return jsonb_build_object('supprimes', v_del, 'archives', v_arch);
end $$;

-- ===== migration_3.sql =====
-- ===== MIGRATION 3 : caisse enregistreuse =====
create table ventes_caisse (
  id uuid primary key,                       -- fourni par la caisse (évite les doublons en cas de renvoi)
  created_at timestamptz not null default now(),
  created_by uuid references profiles default auth.uid(),
  canal_id uuid references canaux,
  paiement text not null check (paiement in ('especes','cb','cheque')),
  remise numeric(8,2) not null default 0 check (remise >= 0),
  total numeric(10,2) not null default 0,
  annulee boolean not null default false
);
create table ventes_caisse_lignes (
  id uuid primary key default gen_random_uuid(),
  vente_id uuid not null references ventes_caisse on delete cascade,
  produit_id uuid not null references produits,
  quantite integer not null check (quantite > 0),
  prix_unitaire numeric(8,2) not null
);
alter table ventes_caisse enable row level security;
alter table ventes_caisse_lignes enable row level security;
create policy vc_sel on ventes_caisse for select using (is_staff());
create policy vcl_sel on ventes_caisse_lignes for select using (is_staff());
grant select on ventes_caisse, ventes_caisse_lignes to authenticated;

create or replace function vente_caisse(p_id uuid, p_lignes jsonb, p_paiement text, p_canal uuid default null, p_remise numeric default 0, p_date timestamptz default now())
returns uuid language plpgsql security definer set search_path=public as $$
declare l jsonb; v_pid uuid; v_q int; v_prix numeric; v_total numeric := 0;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if exists (select 1 from ventes_caisse where id = p_id) then return p_id; end if;   -- déjà enregistrée
  if p_paiement not in ('especes','cb','cheque') then raise exception 'Paiement invalide'; end if;
  if jsonb_typeof(p_lignes) <> 'array' or jsonb_array_length(p_lignes) not between 1 and 80 then raise exception 'Ticket invalide'; end if;
  perform set_config('app.rpc','on',true);
  insert into ventes_caisse(id, created_at, canal_id, paiement, remise)
  values (p_id, least(coalesce(p_date, now()), now()), p_canal, p_paiement, greatest(coalesce(p_remise,0),0));
  for l in select * from jsonb_array_elements(p_lignes) loop
    v_pid := (l->>'produit_id')::uuid; v_q := (l->>'quantite')::int;
    if v_q is null or v_q < 1 or v_q > 500 then raise exception 'Quantité invalide'; end if;
    select prix into v_prix from produits where id = v_pid;
    if not found then raise exception 'Produit inconnu'; end if;
    update produits set stock = greatest(stock - v_q, 0) where id = v_pid;   -- la vente a eu lieu : le stock ne bloque pas
    insert into ventes_caisse_lignes(vente_id, produit_id, quantite, prix_unitaire) values (p_id, v_pid, v_q, v_prix);
    insert into mouvements_stock(produit_id, delta, motif) values (v_pid, -v_q, 'vente caisse');
    v_total := v_total + v_q * v_prix;
  end loop;
  update ventes_caisse set total = greatest(v_total - remise, 0) where id = p_id;
  return p_id;
end $$;

create or replace function annuler_vente_caisse(p_id uuid) returns void
language plpgsql security definer set search_path=public as $$
declare r record;
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if (select annulee from ventes_caisse where id = p_id) is not false then raise exception 'Vente introuvable ou déjà annulée'; end if;
  perform set_config('app.rpc','on',true);
  for r in select produit_id, quantite from ventes_caisse_lignes where vente_id = p_id loop
    update produits set stock = stock + r.quantite where id = r.produit_id;
    insert into mouvements_stock(produit_id, delta, motif) values (r.produit_id, r.quantite, 'annulation caisse');
  end loop;
  update ventes_caisse set annulee = true where id = p_id;
end $$;

-- ===== migration_4.sql =====
-- ===== MIGRATION 4 : bilan des quantités pour le Google Sheet =====
-- 1) Réglage secret (illisible depuis le site : RLS activé, aucune règle d'accès)
create table if not exists reglages (cle text primary key, valeur text not null);
alter table reglages enable row level security;
revoke all on reglages from anon, authenticated;

-- 2) Choisissez un code long et aléatoire (à recopier ensuite dans le Google Sheet) :
--    insert into reglages(cle, valeur) values ('token_bilan', 'REMPLACEZ-PAR-UN-CODE-LONG-ET-ALEATOIRE')
--      on conflict (cle) do update set valeur = excluded.valeur;

-- 3) Quantités produites et vendues par année, produit et canal (aucune donnée client)
create or replace function bilan_quantites(p_annee int, p_token text)
returns table(espece text, variete text, categorie text, genre text, canal text, qte bigint)
language plpgsql security definer set search_path=public as $$
begin
  if p_token is null or p_token is distinct from (select r.valeur from reglages r where r.cle = 'token_bilan') then
    raise exception 'Accès refusé';
  end if;
  return query
  -- produites : entrées de stock (production, stock initial, import, correction positive)
  select p.nom, p.variete, p.categorie, 'produite'::text, ''::text, sum(m.delta)::bigint
    from mouvements_stock m join produits p on p.id = m.produit_id
   where m.delta > 0 and m.motif not in ('annulation', 'annulation caisse')
     and extract(year from m.created_at at time zone 'Europe/Paris') = p_annee
   group by p.nom, p.variete, p.categorie
  union all
  -- vendues à la caisse (ventes non annulées)
  select p.nom, p.variete, p.categorie, 'vendue'::text, coalesce(c.nom, '')::text, sum(l.quantite)::bigint
    from ventes_caisse v
    join ventes_caisse_lignes l on l.vente_id = v.id
    join produits p on p.id = l.produit_id
    left join canaux c on c.id = v.canal_id
   where not v.annulee and extract(year from v.created_at at time zone 'Europe/Paris') = p_annee
   group by p.nom, p.variete, p.categorie, coalesce(c.nom, '')
  union all
  -- vendues en ligne (commandes retirées), au canal du retrait
  select p.nom, p.variete, p.categorie, 'vendue'::text, c.nom::text, sum(l.quantite)::bigint
    from commandes o
    join creneaux k on k.id = o.creneau_id
    join canaux c on c.id = k.canal_id
    join commande_lignes l on l.commande_id = o.id
    join produits p on p.id = l.produit_id
   where o.statut = 'retiree' and extract(year from k.date) = p_annee
   group by p.nom, p.variete, p.categorie, c.nom;
end $$;
grant execute on function bilan_quantites(int, text) to anon, authenticated;

-- ===== migration_5.sql =====
-- Migration 5 : mise à jour automatique du Google Sheet à chaque modification
-- (tampon d'1 minute : plusieurs ventes rapprochées = une seule synchronisation)
--
-- AVANT de lancer : remplacez les 3 valeurs ci-dessous (lignes "A REMPLACER").
--   URL_PROJET  : https://pkxtkmhsabgyxpvvsfku.supabase.co
--   CRON_SECRET : le même mot de passe que le secret CRON_SECRET de la fonction sync-sheet

create extension if not exists pg_net;
create extension if not exists pg_cron;

-- 1. Réglages utilisés par la tâche planifiée
insert into reglages(cle, valeur) values ('sync_url', 'https://pkxtkmhsabgyxpvvsfku.supabase.co/functions/v1/sync-sheet')   -- A REMPLACER si besoin
  on conflict (cle) do update set valeur = excluded.valeur;
insert into reglages(cle, valeur) values ('sync_secret', 'MON_CRON_SECRET')                                                  -- A REMPLACER
  on conflict (cle) do update set valeur = excluded.valeur;
insert into reglages(cle, valeur) values ('sync_dirty', '0')
  on conflict (cle) do nothing;

-- 2. Les modifications lèvent un drapeau "à synchroniser"
create or replace function marquer_sync() returns trigger language plpgsql security definer set search_path = public as $$
begin
  update reglages set valeur = '1' where cle = 'sync_dirty';
  return null;
end $$;

drop trigger if exists t_sync_mouvements on mouvements_stock;
create trigger t_sync_mouvements after insert on mouvements_stock for each statement execute function marquer_sync();
drop trigger if exists t_sync_caisse on ventes_caisse;
create trigger t_sync_caisse after insert or update on ventes_caisse for each statement execute function marquer_sync();
drop trigger if exists t_sync_commandes on commandes;
create trigger t_sync_commandes after update on commandes for each statement execute function marquer_sync();

-- 3. Chaque minute : si le drapeau est levé, on le baisse et on appelle la fonction
create or replace function lancer_sync() returns void language plpgsql security definer set search_path = public as $$
declare d text; u text; s text;
begin
  select valeur into d from reglages where cle = 'sync_dirty';
  if d is distinct from '1' then return; end if;
  update reglages set valeur = '0' where cle = 'sync_dirty';
  select valeur into u from reglages where cle = 'sync_url';
  select valeur into s from reglages where cle = 'sync_secret';
  perform net.http_post(url := u, headers := jsonb_build_object('Content-Type','application/json','x-cron-secret', s), body := '{}'::jsonb);
end $$;
revoke all on function lancer_sync() from public, anon, authenticated;
revoke all on function marquer_sync() from public, anon, authenticated;

select cron.unschedule('sync-sheet') where exists (select 1 from cron.job where jobname = 'sync-sheet');
select cron.schedule('sync-sheet', '* * * * *', $$select lancer_sync()$$);

-- ===== migration_6.sql =====
-- ===== MIGRATION 6 : le bilan compte par CAMPAGNE =====
-- Campagne N = de septembre N-1 à août N.
-- Ex. : une production en décembre 2026 et des ventes en avril-mai 2027 comptent toutes pour 2027.
-- (Pour changer le mois de début, remplacez 9 ci-dessous.)

-- Quantités produites et vendues par CAMPAGNE (année de vente), produit et canal (aucune donnée client)
create or replace function bilan_quantites(p_annee int, p_token text)
returns table(espece text, variete text, categorie text, genre text, canal text, qte bigint)
language plpgsql security definer set search_path=public as $$
begin
  if p_token is null or p_token is distinct from (select r.valeur from reglages r where r.cle = 'token_bilan') then
    raise exception 'Accès refusé';
  end if;
  return query
  -- produites : entrées de stock (production, stock initial, import, correction positive)
  select p.nom, p.variete, p.categorie, 'produite'::text, ''::text, sum(m.delta)::bigint
    from mouvements_stock m join produits p on p.id = m.produit_id
   where m.delta > 0 and m.motif not in ('annulation', 'annulation caisse')
     and (extract(year from m.created_at at time zone 'Europe/Paris') + (extract(month from m.created_at at time zone 'Europe/Paris') >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie
  union all
  -- vendues à la caisse (ventes non annulées)
  select p.nom, p.variete, p.categorie, 'vendue'::text, coalesce(c.nom, '')::text, sum(l.quantite)::bigint
    from ventes_caisse v
    join ventes_caisse_lignes l on l.vente_id = v.id
    join produits p on p.id = l.produit_id
    left join canaux c on c.id = v.canal_id
   where not v.annulee and (extract(year from v.created_at at time zone 'Europe/Paris') + (extract(month from v.created_at at time zone 'Europe/Paris') >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie, coalesce(c.nom, '')
  union all
  -- vendues en ligne (commandes retirées), au canal du retrait
  select p.nom, p.variete, p.categorie, 'vendue'::text, c.nom::text, sum(l.quantite)::bigint
    from commandes o
    join creneaux k on k.id = o.creneau_id
    join canaux c on c.id = k.canal_id
    join commande_lignes l on l.commande_id = o.id
    join produits p on p.id = l.produit_id
   where o.statut = 'retiree' and (extract(year from k.date) + (extract(month from k.date) >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie, c.nom;
end $$;
grant execute on function bilan_quantites(int, text) to anon, authenticated;

-- ===== migration_7.sql =====
-- ===== MIGRATION 7 : préparation des commandes (verrou, contrôle des quantités, blocage du compte) =====
-- Parcours : en_attente -> validee -> (préparation) -> preparee -> retiree

alter table commandes
  add column if not exists prepare_par uuid references profiles,
  add column if not exists prepare_debut timestamptz,
  add column if not exists prepare_fin timestamptz,
  add column if not exists commentaire_prep text;

alter table commandes drop constraint if exists commandes_statut_check;
alter table commandes add constraint commandes_statut_check
  check (statut in ('en_attente','validee','preparee','retiree','annulee'));

-- commande dont la préparation est en cours pour un compte (null s'il n'y en a pas)
create or replace function prep_en_cours(p_uid uuid) returns uuid
language sql stable security definer set search_path=public as
$$ select id from commandes where prepare_par = p_uid and prepare_fin is null and statut = 'validee' limit 1 $$;

-- 1) Démarrer (ou reprendre) la préparation : refusé si quelqu'un d'autre la prépare
create or replace function demarrer_preparation(p_commande uuid) returns void
language plpgsql security definer set search_path=public as $$
declare o record; autre uuid; who text;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  select * into o from commandes where id = p_commande for update;
  if not found then raise exception 'Commande introuvable'; end if;
  if o.statut <> 'validee' then raise exception 'Seule une commande validée peut être préparée'; end if;
  if o.prepare_par is not null and o.prepare_fin is null and o.prepare_par <> auth.uid() then
    select coalesce(prenom,'') || ' ' || coalesce(nom,'') into who from profiles where id = o.prepare_par;
    raise exception 'Déjà en cours de préparation par %', trim(who);
  end if;
  autre := prep_en_cours(auth.uid());
  if autre is not null and autre <> p_commande then
    raise exception 'Terminez d''abord votre préparation en cours';
  end if;
  update commandes set prepare_par = auth.uid(),
         prepare_debut = coalesce(case when prepare_par = auth.uid() then prepare_debut end, now()),
         prepare_fin = null
   where id = p_commande;
end $$;

-- 2) Finaliser : le serveur revérifie que les quantités comptées = quantités commandées
create or replace function finaliser_preparation(p_commande uuid, p_comptage jsonb, p_commentaire text default null) returns void
language plpgsql security definer set search_path=public as $$
declare o record; bad int;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  select * into o from commandes where id = p_commande for update;
  if not found then raise exception 'Commande introuvable'; end if;
  if o.statut <> 'validee' or o.prepare_par is distinct from auth.uid() or o.prepare_fin is not null then
    raise exception 'Cette préparation n''est pas la vôtre ou est déjà terminée';
  end if;
  select count(*) into bad from
    (select produit_id, sum(quantite)::int as q from commande_lignes where commande_id = p_commande group by produit_id) l
    full join
    (select (e->>'produit_id')::uuid as produit_id, sum((e->>'quantite')::int)::int as q
       from jsonb_array_elements(coalesce(p_comptage, '[]'::jsonb)) e group by 1) c using (produit_id)
   where l.q is distinct from c.q;
  if bad > 0 then raise exception 'Les quantités comptées ne correspondent pas à la commande'; end if;
  update commandes set statut = 'preparee', prepare_fin = now(), commentaire_prep = nullif(trim(coalesce(p_commentaire,'')), '')
   where id = p_commande;
end $$;

-- 3) Libérer une préparation bloquée (professeurs uniquement)
create or replace function liberer_preparation(p_commande uuid) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  update commandes set prepare_par = null, prepare_debut = null
   where id = p_commande and statut = 'validee' and prepare_fin is null;
end $$;

-- 4) changer_statut : nouveau statut "preparee" (uniquement via finaliser_preparation), retrait seulement après préparation
create or replace function changer_statut(p_commande uuid, p_statut text) returns void
language plpgsql security definer set search_path=public as $$
declare v_old text; v_par uuid; v_fin timestamptz; r record;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if p_statut not in ('en_attente','validee','retiree','annulee') then raise exception 'Statut inconnu (la préparation passe par l''écran de préparation)'; end if;
  perform set_config('app.rpc','on',true);
  select statut, prepare_par, prepare_fin into v_old, v_par, v_fin from commandes where id = p_commande for update;
  if v_old is null then raise exception 'Commande introuvable'; end if;
  if v_old = 'annulee' then raise exception 'Commande déjà annulée'; end if;
  if p_statut = 'retiree' and v_old <> 'preparee' then raise exception 'Préparez la commande avant le retrait'; end if;
  if v_old = 'validee' and v_par is not null and v_fin is null and v_par <> auth.uid() and not is_prof() then
    raise exception 'Commande en cours de préparation par un autre compte';
  end if;
  if p_statut = 'annulee' then
    for r in select produit_id, quantite from commande_lignes where commande_id = p_commande loop
      update produits set stock = stock + r.quantite where id = r.produit_id;
      insert into mouvements_stock(produit_id,delta,motif,commande_id) values (r.produit_id, r.quantite, 'annulation', p_commande);
    end loop;
  end if;
  update commandes set statut = p_statut,
     validee_par = case when p_statut = 'validee' then auth.uid() else validee_par end,
     validee_at  = case when p_statut = 'validee' then now() else validee_at end
   where id = p_commande;
end $$;

-- 5) Blocage : un compte qui a une préparation non finalisée ne peut rien faire d'autre
create or replace function bloque_si_preparation() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is not null and prep_en_cours(auth.uid()) is not null then
    raise exception 'Terminez d''abord la préparation de commande en cours';
  end if;
  return new;
end $$;
drop trigger if exists t_bloque_mouvements on mouvements_stock;
create trigger t_bloque_mouvements before insert on mouvements_stock for each row execute function bloque_si_preparation();
drop trigger if exists t_bloque_caisse on ventes_caisse;
create trigger t_bloque_caisse before insert on ventes_caisse for each row execute function bloque_si_preparation();

create or replace function bloque_autre_commande() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is not null and exists (select 1 from commandes where prepare_par = auth.uid() and prepare_fin is null and statut = 'validee' and id <> new.id) then
    raise exception 'Terminez d''abord la préparation de commande en cours';
  end if;
  return new;
end $$;
drop trigger if exists t_bloque_commandes on commandes;
create trigger t_bloque_commandes before update on commandes for each row execute function bloque_autre_commande();

-- 6) Droits
revoke all on function demarrer_preparation(uuid), finaliser_preparation(uuid,jsonb,text), liberer_preparation(uuid), changer_statut(uuid,text), prep_en_cours(uuid) from public, anon;
grant execute on function demarrer_preparation(uuid), finaliser_preparation(uuid,jsonb,text), liberer_preparation(uuid), changer_statut(uuid,text) to authenticated;

-- 7) nouvelle_annee : une commande préparée mais non retirée bloque aussi
create or replace function nouvelle_annee() returns jsonb language plpgsql security definer set search_path=public as $$
declare v_del int; v_arch int;
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if exists (select 1 from commandes where statut in ('en_attente','validee','preparee')) then
    raise exception 'Il reste des commandes non retirées : passez-les en "retirée" ou annulez-les avant.';
  end if;
  perform set_config('app.rpc','on',true);
  delete from mouvements_stock where produit_id in (select p.id from produits p where not exists (select 1 from commande_lignes l where l.produit_id = p.id));
  delete from produits p where not exists (select 1 from commande_lignes l where l.produit_id = p.id);
  get diagnostics v_del = row_count;
  update produits set actif = false, stock = 0 where actif or stock <> 0;
  get diagnostics v_arch = row_count;
  return jsonb_build_object('supprimes', v_del, 'archives', v_arch);
end $$;

-- 8) Suivi par élève : nombre de commandes préparées
create or replace view vue_suivi_eleves with (security_invoker=true) as
select p.id, p.prenom, p.nom, p.actif,
  (select count(*) from commandes c where c.validee_par=p.id) as commandes_validees,
  (select coalesce(sum(c.total),0) from commandes c where c.validee_par=p.id) as ca_valide,
  (select count(*) from mouvements_stock m where m.created_by=p.id) as mouvements_stock,
  (select count(*) from commandes c where c.prepare_par=p.id and c.prepare_fin is not null) as commandes_preparees
from profiles p;

-- 9) Suppression définitive d'un produit (professeurs) : refusée s'il a déjà été commandé ou vendu
create or replace function supprimer_produit(p_id uuid) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if exists (select 1 from commande_lignes where produit_id = p_id) or exists (select 1 from ventes_caisse_lignes where produit_id = p_id) then
    raise exception 'Ce produit a déjà été commandé ou vendu : décochez « Visible » pour le masquer.';
  end if;
  perform set_config('app.rpc','on',true);
  delete from mouvements_stock where produit_id = p_id;
  delete from produits where id = p_id;
end $$;
revoke all on function supprimer_produit(uuid) from public, anon;
grant execute on function supprimer_produit(uuid) to authenticated;

-- ===== migration_8.sql =====
-- ===== MIGRATION 8 : plants manquants / remplacement, paiement des commandes, fin des chèques =====
-- À lancer APRÈS migration_7.sql

-- 1) Colonnes
alter table commandes
  add column if not exists substitution boolean not null default false,        -- le client autorise un plant de remplacement
  add column if not exists total_final numeric(10,2),                          -- total après préparation (manques / remplacements)
  add column if not exists paye boolean not null default false,
  add column if not exists moyen_paiement text check (moyen_paiement in ('especes','cb')),
  add column if not exists paye_at timestamptz,
  add column if not exists paye_par uuid references profiles;
alter table commande_lignes
  add column if not exists quantite_preparee integer check (quantite_preparee >= 0),
  add column if not exists produit_remplacement uuid references produits,
  add column if not exists quantite_remplacement integer not null default 0 check (quantite_remplacement >= 0);

-- 2) Chèques interdits (Trésor public) : valable pour les nouvelles ventes, l'historique n'est pas touché
alter table ventes_caisse drop constraint if exists ventes_caisse_paiement_check;
alter table ventes_caisse add constraint ventes_caisse_paiement_check check (paiement in ('especes','cb')) not valid;

create or replace function vente_caisse(p_id uuid, p_lignes jsonb, p_paiement text, p_canal uuid default null, p_remise numeric default 0, p_date timestamptz default now())
returns uuid language plpgsql security definer set search_path=public as $$
declare l jsonb; v_pid uuid; v_q int; v_prix numeric; v_total numeric := 0;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if exists (select 1 from ventes_caisse where id = p_id) then return p_id; end if;
  if p_paiement not in ('especes','cb') then raise exception 'Paiement invalide : espèces ou carte uniquement (chèques non acceptés)'; end if;
  if jsonb_typeof(p_lignes) <> 'array' or jsonb_array_length(p_lignes) not between 1 and 80 then raise exception 'Ticket invalide'; end if;
  perform set_config('app.rpc','on',true);
  insert into ventes_caisse(id, created_at, canal_id, paiement, remise)
  values (p_id, least(coalesce(p_date, now()), now()), p_canal, p_paiement, greatest(coalesce(p_remise,0),0));
  for l in select * from jsonb_array_elements(p_lignes) loop
    v_pid := (l->>'produit_id')::uuid; v_q := (l->>'quantite')::int;
    if v_q is null or v_q < 1 or v_q > 500 then raise exception 'Quantité invalide'; end if;
    select prix into v_prix from produits where id = v_pid;
    if not found then raise exception 'Produit inconnu'; end if;
    update produits set stock = greatest(stock - v_q, 0) where id = v_pid;
    insert into ventes_caisse_lignes(vente_id, produit_id, quantite, prix_unitaire) values (p_id, v_pid, v_q, v_prix);
    insert into mouvements_stock(produit_id, delta, motif) values (v_pid, -v_q, 'vente caisse');
    v_total := v_total + v_q * v_prix;
  end loop;
  update ventes_caisse set total = greatest(v_total - remise, 0) where id = p_id;
  return p_id;
end $$;

-- 3) Commande en ligne : enregistre l'autorisation de remplacement (p_client->>'substitution')
create or replace function passer_commande(p_client jsonb, p_creneau uuid, p_lignes jsonb)
returns uuid language plpgsql security definer set search_path=public as $$
declare v_client uuid; v_cmd uuid; v_total numeric := 0; l jsonb; v_prix numeric; v_q int; v_pid uuid; v_cap int; v_n int; v_email text;
begin
  perform set_config('app.rpc','on',true);
  if coalesce((p_client->>'consentement')::boolean,false) is not true then raise exception 'Consentement obligatoire'; end if;
  v_email := lower(trim(p_client->>'email'));
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'E-mail invalide'; end if;
  if coalesce(trim(p_client->>'nom'),'')='' or coalesce(trim(p_client->>'prenom'),'')='' then raise exception 'Nom et prénom obligatoires'; end if;
  if jsonb_typeof(p_lignes)<>'array' or jsonb_array_length(p_lignes) not between 1 and 40 then raise exception 'Panier invalide'; end if;

  select capacite into v_cap from creneaux where id=p_creneau and actif and date >= current_date;
  if not found then raise exception 'Créneau indisponible'; end if;
  select count(*) into v_n from commandes where creneau_id=p_creneau and statut<>'annulee';
  if v_cap is not null and v_n >= v_cap then raise exception 'Créneau complet'; end if;

  insert into clients(email,prenom,nom,tel,age,csp,consentement)
  values (v_email, trim(p_client->>'prenom'), trim(p_client->>'nom'), nullif(trim(p_client->>'tel'),''),
          nullif(p_client->>'age','')::int, nullif(trim(p_client->>'csp'),''), true)
  on conflict (email) do update set prenom=excluded.prenom, nom=excluded.nom, tel=excluded.tel,
     age=coalesce(excluded.age,clients.age), csp=coalesce(excluded.csp,clients.csp), consentement=true
  returning id into v_client;

  insert into commandes(client_id,creneau_id,substitution)
  values (v_client,p_creneau,coalesce((p_client->>'substitution')::boolean,false)) returning id into v_cmd;

  for l in select * from jsonb_array_elements(p_lignes) loop
    v_pid := (l->>'produit_id')::uuid; v_q := (l->>'quantite')::int;
    if v_q is null or v_q < 1 or v_q > 200 then raise exception 'Quantité invalide'; end if;
    update produits set stock = stock - v_q where id=v_pid and actif and stock >= v_q returning prix into v_prix;
    if not found then raise exception 'Stock insuffisant pour un produit du panier'; end if;
    insert into commande_lignes(commande_id,produit_id,quantite,prix_unitaire) values (v_cmd,v_pid,v_q,v_prix);
    insert into mouvements_stock(produit_id,delta,motif,commande_id,created_by) values (v_pid,-v_q,'reservation',v_cmd,null);
    v_total := v_total + v_q*v_prix;
  end loop;
  update commandes set total=v_total where id=v_cmd;
  return v_cmd;
end $$;
grant execute on function passer_commande(jsonb,uuid,jsonb) to anon, authenticated;

-- 4) Finaliser la préparation, avec plants manquants et remplacements
--    p_comptage = [{ "produit_id": "...", "quantite": <compté>, "remplacement": { "produit_id": "...", "quantite": n } | null }, ...]
--    - quantité comptée <= quantité commandée ; commentaire obligatoire s'il manque des plants
--    - remplacement seulement si le client l'a autorisé, au prix du plant commandé (le client ne paie pas plus)
--    - le stock du plant de remplacement est décompté ; le manque n'est PAS remis en stock (le stock réel était plus bas)
create or replace function finaliser_preparation(p_commande uuid, p_comptage jsonb, p_commentaire text default null) returns void
language plpgsql security definer set search_path=public as $$
declare o record; g record; l record; e jsonb; r record;
  v_com text; prep int; manq int; reste int; rem_pid uuid; rem_q int; rem_left int; pl int; rl int;
  v_total numeric := 0; short boolean := false; remps jsonb := '[]'::jsonb; n_ordre int; n_cmp int;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  select * into o from commandes where id = p_commande for update;
  if not found then raise exception 'Commande introuvable'; end if;
  if o.statut <> 'validee' or o.prepare_par is distinct from auth.uid() or o.prepare_fin is not null then
    raise exception 'Cette préparation n''est pas la vôtre ou est déjà terminée';
  end if;
  v_com := nullif(trim(coalesce(p_commentaire,'')), '');
  select count(distinct produit_id) into n_ordre from commande_lignes where commande_id = p_commande;
  n_cmp := jsonb_array_length(coalesce(p_comptage, '[]'::jsonb));
  if n_ordre <> n_cmp then raise exception 'Comptage incomplet : une ligne par produit est attendue'; end if;

  for g in select produit_id, sum(quantite)::int as q from commande_lignes where commande_id = p_commande group by produit_id loop
    select x into e from jsonb_array_elements(p_comptage) x where (x->>'produit_id')::uuid = g.produit_id limit 1;
    if e is null then raise exception 'Comptage incomplet'; end if;
    prep := (e->>'quantite')::int;
    if prep is null or prep < 0 or prep > g.q then raise exception 'Quantité comptée invalide'; end if;
    manq := g.q - prep; if manq > 0 then short := true; end if;
    rem_pid := nullif(e->'remplacement'->>'produit_id','')::uuid;
    rem_q := coalesce((e->'remplacement'->>'quantite')::int, 0);
    if rem_q > 0 then
      if not o.substitution then raise exception 'Le client n''a pas autorisé le remplacement'; end if;
      if rem_pid is null or rem_pid = g.produit_id or rem_q > manq then raise exception 'Remplacement invalide'; end if;
    else rem_q := 0; rem_pid := null; end if;
    reste := prep; rem_left := rem_q;
    for l in select id, quantite, prix_unitaire from commande_lignes where commande_id = p_commande and produit_id = g.produit_id order by id loop
      pl := least(l.quantite, reste); reste := reste - pl;
      rl := least(l.quantite - pl, rem_left); rem_left := rem_left - rl;
      update commande_lignes set quantite_preparee = pl, produit_remplacement = case when rl > 0 then rem_pid end, quantite_remplacement = rl where id = l.id;
      v_total := v_total + (pl + rl) * l.prix_unitaire;
    end loop;
    if rem_q > 0 then remps := remps || jsonb_build_object('pid', rem_pid, 'q', rem_q); end if;
  end loop;
  if short and v_com is null then raise exception 'Un commentaire est obligatoire quand il manque des plants'; end if;

  -- d'abord le statut (sinon le blocage "préparation en cours" empêcherait le mouvement de stock)
  update commandes set statut = 'preparee', prepare_fin = now(), commentaire_prep = v_com, total_final = v_total where id = p_commande;
  perform set_config('app.rpc','on',true);
  for r in select (x->>'pid')::uuid as pid, sum((x->>'q')::int)::int as q from jsonb_array_elements(remps) x group by 1 loop
    if (select stock from produits where id = r.pid) < r.q then raise exception 'Stock insuffisant pour le plant de remplacement'; end if;
    update produits set stock = stock - r.q where id = r.pid;
    insert into mouvements_stock(produit_id, delta, motif, commande_id) values (r.pid, -r.q, 'remplacement', p_commande);
  end loop;
end $$;
revoke all on function finaliser_preparation(uuid,jsonb,text) from public, anon;
grant execute on function finaliser_preparation(uuid,jsonb,text) to authenticated;

-- 5) Annulation : le stock est remis à jour (quantités réellement préparées + plants de remplacement)
create or replace function changer_statut(p_commande uuid, p_statut text) returns void
language plpgsql security definer set search_path=public as $$
declare v_old text; v_par uuid; v_fin timestamptz; r record;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if p_statut not in ('en_attente','validee','annulee') then raise exception 'Statut non modifiable ici (préparation et retrait ont leurs propres boutons)'; end if;
  perform set_config('app.rpc','on',true);
  select statut, prepare_par, prepare_fin into v_old, v_par, v_fin from commandes where id = p_commande for update;
  if v_old is null then raise exception 'Commande introuvable'; end if;
  if v_old = 'annulee' then raise exception 'Commande déjà annulée'; end if;
  if v_old = 'retiree' then raise exception 'Commande déjà retirée et payée'; end if;
  if v_old = 'validee' and v_par is not null and v_fin is null and v_par <> auth.uid() and not is_prof() then
    raise exception 'Commande en cours de préparation par un autre compte';
  end if;
  if p_statut = 'annulee' then
    for r in select produit_id, coalesce(quantite_preparee, quantite) as q, produit_remplacement, quantite_remplacement as qr from commande_lignes where commande_id = p_commande loop
      if r.q > 0 then
        update produits set stock = stock + r.q where id = r.produit_id;
        insert into mouvements_stock(produit_id,delta,motif,commande_id) values (r.produit_id, r.q, 'annulation', p_commande);
      end if;
      if r.produit_remplacement is not null and r.qr > 0 then
        update produits set stock = stock + r.qr where id = r.produit_remplacement;
        insert into mouvements_stock(produit_id,delta,motif,commande_id) values (r.produit_remplacement, r.qr, 'annulation', p_commande);
      end if;
    end loop;
  end if;
  update commandes set statut = p_statut,
     validee_par = case when p_statut = 'validee' then auth.uid() else validee_par end,
     validee_at  = case when p_statut = 'validee' then now() else validee_at end
   where id = p_commande;
end $$;

-- 6) Retrait + paiement (espèces ou carte, jamais de chèque)
create or replace function retirer_commande(p_commande uuid, p_moyen text) returns void
language plpgsql security definer set search_path=public as $$
declare v_old text;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if p_moyen not in ('especes','cb') then raise exception 'Moyen de paiement invalide : espèces ou carte uniquement'; end if;
  select statut into v_old from commandes where id = p_commande for update;
  if v_old is null then raise exception 'Commande introuvable'; end if;
  if v_old <> 'preparee' then raise exception 'Préparez la commande avant le retrait'; end if;
  update commandes set statut = 'retiree', paye = true, moyen_paiement = p_moyen, paye_at = now(), paye_par = auth.uid() where id = p_commande;
end $$;
revoke all on function retirer_commande(uuid,text), changer_statut(uuid,text) from public, anon;
grant execute on function retirer_commande(uuid,text), changer_statut(uuid,text) to authenticated;

-- 7) Bilan : une commande en ligne compte les plants réellement livrés + les plants de remplacement
create or replace function bilan_quantites(p_annee int, p_token text)
returns table(espece text, variete text, categorie text, genre text, canal text, qte bigint)
language plpgsql security definer set search_path=public as $$
begin
  if p_token is null or p_token is distinct from (select r.valeur from reglages r where r.cle = 'token_bilan') then
    raise exception 'Accès refusé';
  end if;
  return query
  select p.nom, p.variete, p.categorie, 'produite'::text, ''::text, sum(m.delta)::bigint
    from mouvements_stock m join produits p on p.id = m.produit_id
   where m.delta > 0 and m.motif not in ('annulation', 'annulation caisse')
     and (extract(year from m.created_at at time zone 'Europe/Paris') + (extract(month from m.created_at at time zone 'Europe/Paris') >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie
  union all
  select p.nom, p.variete, p.categorie, 'vendue'::text, coalesce(c.nom, '')::text, sum(l.quantite)::bigint
    from ventes_caisse v
    join ventes_caisse_lignes l on l.vente_id = v.id
    join produits p on p.id = l.produit_id
    left join canaux c on c.id = v.canal_id
   where not v.annulee and (extract(year from v.created_at at time zone 'Europe/Paris') + (extract(month from v.created_at at time zone 'Europe/Paris') >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie, coalesce(c.nom, '')
  union all
  select p.nom, p.variete, p.categorie, 'vendue'::text, c.nom::text, sum(coalesce(l.quantite_preparee, l.quantite))::bigint
    from commandes o
    join creneaux k on k.id = o.creneau_id
    join canaux c on c.id = k.canal_id
    join commande_lignes l on l.commande_id = o.id
    join produits p on p.id = l.produit_id
   where o.statut = 'retiree' and (extract(year from k.date) + (extract(month from k.date) >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie, c.nom
  having sum(coalesce(l.quantite_preparee, l.quantite)) > 0
  union all
  select pr.nom, pr.variete, pr.categorie, 'vendue'::text, c.nom::text, sum(l.quantite_remplacement)::bigint
    from commandes o
    join creneaux k on k.id = o.creneau_id
    join canaux c on c.id = k.canal_id
    join commande_lignes l on l.commande_id = o.id and l.quantite_remplacement > 0
    join produits pr on pr.id = l.produit_remplacement
   where o.statut = 'retiree' and (extract(year from k.date) + (extract(month from k.date) >= 9)::int) = p_annee
   group by pr.nom, pr.variete, pr.categorie, c.nom;
end $$;
grant execute on function bilan_quantites(int, text) to anon, authenticated;

-- ===== migration_9.sql =====
-- ===== MIGRATION 9 : virement (CSE), remplacement au même prix, fin de campagne =====
-- À lancer APRÈS migration_8.sql

-- 1) Virement : accepté pour les commandes (CSE). Le virement est "à recevoir" jusqu'à ce qu'un prof le marque reçu.
alter table commandes drop constraint if exists commandes_moyen_paiement_check;
alter table commandes add constraint commandes_moyen_paiement_check check (moyen_paiement in ('especes','cb','virement'));

create or replace function retirer_commande(p_commande uuid, p_moyen text) returns void
language plpgsql security definer set search_path=public as $$
declare v_old text;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if p_moyen not in ('especes','cb','virement') then raise exception 'Moyen de paiement invalide : espèces, carte ou virement (pas de chèque)'; end if;
  select statut into v_old from commandes where id = p_commande for update;
  if v_old is null then raise exception 'Commande introuvable'; end if;
  if v_old <> 'preparee' then raise exception 'Préparez la commande avant le retrait'; end if;
  update commandes set statut = 'retiree', moyen_paiement = p_moyen,
         paye = (p_moyen <> 'virement'),
         paye_at = case when p_moyen <> 'virement' then now() end,
         paye_par = case when p_moyen <> 'virement' then auth.uid() end
   where id = p_commande;
end $$;

create or replace function confirmer_virement(p_commande uuid) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  update commandes set paye = true, paye_at = now(), paye_par = auth.uid()
   where id = p_commande and statut = 'retiree' and moyen_paiement = 'virement' and not paye;
  if not found then raise exception 'Cette commande n''attend pas de virement'; end if;
end $$;
revoke all on function retirer_commande(uuid,text), confirmer_virement(uuid) from public, anon;
grant execute on function retirer_commande(uuid,text), confirmer_virement(uuid) to authenticated;

-- 2) Remplacement : uniquement par un plant du MÊME PRIX que le plant commandé (pas d'écart de compta)
create or replace function finaliser_preparation(p_commande uuid, p_comptage jsonb, p_commentaire text default null) returns void
language plpgsql security definer set search_path=public as $$
declare o record; g record; l record; e jsonb; r record;
  v_com text; prep int; manq int; reste int; rem_pid uuid; rem_q int; rem_left int; pl int; rl int; v_pu numeric;
  v_total numeric := 0; short boolean := false; remps jsonb := '[]'::jsonb; n_ordre int; n_cmp int;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  select * into o from commandes where id = p_commande for update;
  if not found then raise exception 'Commande introuvable'; end if;
  if o.statut <> 'validee' or o.prepare_par is distinct from auth.uid() or o.prepare_fin is not null then
    raise exception 'Cette préparation n''est pas la vôtre ou est déjà terminée';
  end if;
  v_com := nullif(trim(coalesce(p_commentaire,'')), '');
  select count(distinct produit_id) into n_ordre from commande_lignes where commande_id = p_commande;
  n_cmp := jsonb_array_length(coalesce(p_comptage, '[]'::jsonb));
  if n_ordre <> n_cmp then raise exception 'Comptage incomplet : une ligne par produit est attendue'; end if;

  for g in select produit_id, sum(quantite)::int as q from commande_lignes where commande_id = p_commande group by produit_id loop
    select x into e from jsonb_array_elements(p_comptage) x where (x->>'produit_id')::uuid = g.produit_id limit 1;
    if e is null then raise exception 'Comptage incomplet'; end if;
    prep := (e->>'quantite')::int;
    if prep is null or prep < 0 or prep > g.q then raise exception 'Quantité comptée invalide'; end if;
    manq := g.q - prep; if manq > 0 then short := true; end if;
    rem_pid := nullif(e->'remplacement'->>'produit_id','')::uuid;
    rem_q := coalesce((e->'remplacement'->>'quantite')::int, 0);
    if rem_q > 0 then
      if not o.substitution then raise exception 'Le client n''a pas autorisé le remplacement'; end if;
      if rem_pid is null or rem_pid = g.produit_id or rem_q > manq then raise exception 'Remplacement invalide'; end if;
      select prix_unitaire into v_pu from commande_lignes where commande_id = p_commande and produit_id = g.produit_id limit 1;
      if (select prix from produits where id = rem_pid) is distinct from v_pu then
        raise exception 'Le plant de remplacement doit avoir le même prix que le plant commandé (% €)', v_pu;
      end if;
    else rem_q := 0; rem_pid := null; end if;
    reste := prep; rem_left := rem_q;
    for l in select id, quantite, prix_unitaire from commande_lignes where commande_id = p_commande and produit_id = g.produit_id order by id loop
      pl := least(l.quantite, reste); reste := reste - pl;
      rl := least(l.quantite - pl, rem_left); rem_left := rem_left - rl;
      update commande_lignes set quantite_preparee = pl, produit_remplacement = case when rl > 0 then rem_pid end, quantite_remplacement = rl where id = l.id;
      v_total := v_total + (pl + rl) * l.prix_unitaire;
    end loop;
    if rem_q > 0 then remps := remps || jsonb_build_object('pid', rem_pid, 'q', rem_q); end if;
  end loop;
  if short and v_com is null then raise exception 'Un commentaire est obligatoire quand il manque des plants'; end if;

  update commandes set statut = 'preparee', prepare_fin = now(), commentaire_prep = v_com, total_final = v_total where id = p_commande;
  perform set_config('app.rpc','on',true);
  for r in select (x->>'pid')::uuid as pid, sum((x->>'q')::int)::int as q from jsonb_array_elements(remps) x group by 1 loop
    if (select stock from produits where id = r.pid) < r.q then raise exception 'Stock insuffisant pour le plant de remplacement'; end if;
    update produits set stock = stock - r.q where id = r.pid;
    insert into mouvements_stock(produit_id, delta, motif, commande_id) values (r.pid, -r.q, 'remplacement', p_commande);
  end loop;
end $$;
revoke all on function finaliser_preparation(uuid,jsonb,text) from public, anon;
grant execute on function finaliser_preparation(uuid,jsonb,text) to authenticated;

-- 3) Fin de campagne (professeurs). Le Google Sheet est "gelé" pour la campagne concernée : il n'est plus réécrit ensuite.
create or replace function geler_sheet() returns void language plpgsql security definer set search_path=public as $$
begin
  insert into reglages(cle, valeur) values ('sync_gel', extract(year from now() at time zone 'Europe/Paris')::int::text)
  on conflict (cle) do update set valeur = excluded.valeur;
end $$;
revoke all on function geler_sheet() from public, anon, authenticated;

create or replace function verifier_fin_campagne() returns void language plpgsql security definer set search_path=public as $$
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if exists (select 1 from commandes where statut in ('en_attente','validee','preparee')) then
    raise exception 'Il reste des commandes non retirées : retirez-les ou annulez-les d''abord.';
  end if;
  if exists (select 1 from commandes where statut = 'retiree' and moyen_paiement = 'virement' and not paye) then
    raise exception 'Il reste des virements à recevoir : marquez-les comme reçus avant de supprimer.';
  end if;
end $$;
revoke all on function verifier_fin_campagne() from public, anon;
grant execute on function verifier_fin_campagne() to authenticated;

create or replace function purger_commandes() returns jsonb language plpgsql security definer set search_path=public as $$
declare a int; b int;
begin
  perform verifier_fin_campagne();
  perform set_config('app.rpc','on',true);
  update mouvements_stock set commande_id = null where commande_id is not null;   -- l'historique du stock est conservé
  delete from ventes_caisse; get diagnostics a = row_count;
  delete from commandes; get diagnostics b = row_count;
  perform geler_sheet();
  return jsonb_build_object('commandes', b, 'ventes_caisse', a);
end $$;

-- Tout supprimer : ventes, commandes, mouvements de stock, produits, retraits. Conservés : profs, canaux, fiches clients, réglages.
-- (les comptes élèves sont supprimés ensuite par la fonction manage-user)
create or replace function nouvelle_campagne() returns jsonb language plpgsql security definer set search_path=public as $$
declare a int; b int; c int;
begin
  perform verifier_fin_campagne();
  perform set_config('app.rpc','on',true);
  delete from ventes_caisse; get diagnostics a = row_count;
  delete from commandes; get diagnostics b = row_count;
  delete from mouvements_stock;
  delete from produits; get diagnostics c = row_count;
  delete from creneaux;
  perform geler_sheet();
  return jsonb_build_object('commandes', b, 'ventes_caisse', a, 'produits', c);
end $$;
revoke all on function purger_commandes(), nouvelle_campagne() from public, anon;
grant execute on function purger_commandes(), nouvelle_campagne() to authenticated;

-- ===== migration_10.sql =====
-- ===== MIGRATION 10 : un produit masqué ne peut plus être vendu (caisse) ni réservé (boutique) =====
-- À lancer après migration_9.sql

create or replace function vente_caisse(p_id uuid, p_lignes jsonb, p_paiement text, p_canal uuid default null, p_remise numeric default 0, p_date timestamptz default now())
returns uuid language plpgsql security definer set search_path=public as $$
declare l jsonb; v_pid uuid; v_q int; v_prix numeric; v_actif boolean; v_total numeric := 0;
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if exists (select 1 from ventes_caisse where id = p_id) then return p_id; end if;
  if p_paiement not in ('especes','cb') then raise exception 'Paiement invalide : espèces ou carte uniquement (chèques non acceptés)'; end if;
  if jsonb_typeof(p_lignes) <> 'array' or jsonb_array_length(p_lignes) not between 1 and 80 then raise exception 'Ticket invalide'; end if;
  perform set_config('app.rpc','on',true);
  insert into ventes_caisse(id, created_at, canal_id, paiement, remise)
  values (p_id, least(coalesce(p_date, now()), now()), p_canal, p_paiement, greatest(coalesce(p_remise,0),0));
  for l in select * from jsonb_array_elements(p_lignes) loop
    v_pid := (l->>'produit_id')::uuid; v_q := (l->>'quantite')::int;
    if v_q is null or v_q < 1 or v_q > 500 then raise exception 'Quantité invalide'; end if;
    select prix, actif into v_prix, v_actif from produits where id = v_pid;
    if not found then raise exception 'Produit inconnu'; end if;
    if not v_actif then raise exception 'Un produit du ticket est masqué (plus en vente) : retirez-le du ticket'; end if;
    update produits set stock = greatest(stock - v_q, 0) where id = v_pid;
    insert into ventes_caisse_lignes(vente_id, produit_id, quantite, prix_unitaire) values (p_id, v_pid, v_q, v_prix);
    insert into mouvements_stock(produit_id, delta, motif) values (v_pid, -v_q, 'vente caisse');
    v_total := v_total + v_q * v_prix;
  end loop;
  update ventes_caisse set total = greatest(v_total - remise, 0) where id = p_id;
  return p_id;
end $$;

create or replace function passer_commande(p_client jsonb, p_creneau uuid, p_lignes jsonb)
returns uuid language plpgsql security definer set search_path=public as $$
declare v_client uuid; v_cmd uuid; v_total numeric := 0; l jsonb; v_prix numeric; v_q int; v_pid uuid; v_cap int; v_n int; v_email text;
begin
  perform set_config('app.rpc','on',true);
  if coalesce((p_client->>'consentement')::boolean,false) is not true then raise exception 'Consentement obligatoire'; end if;
  v_email := lower(trim(p_client->>'email'));
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'E-mail invalide'; end if;
  if coalesce(trim(p_client->>'nom'),'')='' or coalesce(trim(p_client->>'prenom'),'')='' then raise exception 'Nom et prénom obligatoires'; end if;
  if jsonb_typeof(p_lignes)<>'array' or jsonb_array_length(p_lignes) not between 1 and 40 then raise exception 'Panier invalide'; end if;

  select capacite into v_cap from creneaux where id=p_creneau and actif and date >= current_date;
  if not found then raise exception 'Créneau indisponible'; end if;
  select count(*) into v_n from commandes where creneau_id=p_creneau and statut<>'annulee';
  if v_cap is not null and v_n >= v_cap then raise exception 'Créneau complet'; end if;

  insert into clients(email,prenom,nom,tel,age,csp,consentement)
  values (v_email, trim(p_client->>'prenom'), trim(p_client->>'nom'), nullif(trim(p_client->>'tel'),''),
          nullif(p_client->>'age','')::int, nullif(trim(p_client->>'csp'),''), true)
  on conflict (email) do update set prenom=excluded.prenom, nom=excluded.nom, tel=excluded.tel,
     age=coalesce(excluded.age,clients.age), csp=coalesce(excluded.csp,clients.csp), consentement=true
  returning id into v_client;

  insert into commandes(client_id,creneau_id,substitution)
  values (v_client,p_creneau,coalesce((p_client->>'substitution')::boolean,false)) returning id into v_cmd;

  for l in select * from jsonb_array_elements(p_lignes) loop
    v_pid := (l->>'produit_id')::uuid; v_q := (l->>'quantite')::int;
    if v_q is null or v_q < 1 or v_q > 200 then raise exception 'Quantité invalide'; end if;
    if not exists (select 1 from produits where id = v_pid and actif) then raise exception 'Un produit du panier n''est plus disponible (retiré de la vente). Fermez le panier et rechargez la page.'; end if;
    update produits set stock = stock - v_q where id=v_pid and actif and stock >= v_q returning prix into v_prix;
    if not found then raise exception 'Stock insuffisant pour un produit du panier'; end if;
    insert into commande_lignes(commande_id,produit_id,quantite,prix_unitaire) values (v_cmd,v_pid,v_q,v_prix);
    insert into mouvements_stock(produit_id,delta,motif,commande_id,created_by) values (v_pid,-v_q,'reservation',v_cmd,null);
    v_total := v_total + v_q*v_prix;
  end loop;
  update commandes set total=v_total where id=v_cmd;
  return v_cmd;
end $$;
grant execute on function passer_commande(jsonb,uuid,jsonb) to anon, authenticated;

-- ===== migration_11.sql =====
-- ===== MIGRATION 11 : rôle "admin" au-dessus de "prof" =====
-- admin = tout ce que fait un prof + modification / suppression des comptes professeurs et des rôles.
-- À lancer après migration_10.sql

alter table profiles drop constraint if exists profiles_role_check;
alter table profiles add constraint profiles_role_check check (role in ('admin','prof','eleve'));

create or replace function is_admin() returns boolean language sql stable security definer set search_path=public as
$$ select exists(select 1 from profiles where id = auth.uid() and actif and role = 'admin') $$;
-- un admin a tous les droits d'un prof
create or replace function is_prof() returns boolean language sql stable security definer set search_path=public as
$$ select exists(select 1 from profiles where id = auth.uid() and actif and role in ('prof','admin')) $$;

-- un prof ne peut ni changer un rôle, ni modifier / supprimer un autre prof ou un admin
create or replace function protege_comptes() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is null or is_admin() then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  if tg_op = 'DELETE' then
    if old.role in ('prof','admin') then raise exception 'Seul un administrateur peut supprimer un compte professeur'; end if;
    return old;
  end if;
  if new.role is distinct from old.role then raise exception 'Seul un administrateur peut changer un rôle'; end if;
  if old.role in ('prof','admin') and old.id <> auth.uid() then raise exception 'Seul un administrateur peut modifier un compte professeur'; end if;
  return new;
end $$;
drop trigger if exists t_protege_comptes_upd on profiles;
create trigger t_protege_comptes_upd before update on profiles for each row execute function protege_comptes();
drop trigger if exists t_protege_comptes_del on profiles;
create trigger t_protege_comptes_del before delete on profiles for each row execute function protege_comptes();

-- la fin de campagne reste accessible aux professeurs (et aux admins)
create or replace function verifier_fin_campagne() returns void language plpgsql security definer set search_path=public as $$
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if exists (select 1 from commandes where statut in ('en_attente','validee','preparee')) then
    raise exception 'Il reste des commandes non retirées : retirez-les ou annulez-les d''abord.';
  end if;
  if exists (select 1 from commandes where statut = 'retiree' and moyen_paiement = 'virement' and not paye) then
    raise exception 'Il reste des virements à recevoir : marquez-les comme reçus avant de supprimer.';
  end if;
end $$;

-- ===== VOTRE COMPTE ADMIN : remplacez l'e-mail puis lancez cette ligne =====
-- update profiles set role = 'admin' where id = (select id from auth.users where email = 'votre@email.fr');

-- ===== migration_12.sql =====
-- ===== MIGRATION 12 : post-it « mot des élèves » modifiable depuis la boutique =====
insert into reglages(cle, valeur) values
  ('mot_texte', 'Chaque plant est suivi par les élèves de la section production végétale. Si une variété manque à la préparation, on vous propose un plant du même prix.'),
  ('mot_signature', 'les élèves du lycée')
on conflict (cle) do nothing;

-- lecture publique (uniquement ces deux réglages)
create or replace function lire_mot() returns jsonb
language sql stable security definer set search_path=public as
$$ select jsonb_build_object(
     'texte', (select valeur from reglages where cle='mot_texte'),
     'signature', (select valeur from reglages where cle='mot_signature')) $$;

-- modification : élèves, professeurs, admin
create or replace function modifier_mot(p_texte text, p_signature text) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if length(trim(coalesce(p_texte,''))) = 0 then raise exception 'Le message ne peut pas être vide'; end if;
  if length(p_texte) > 400 then raise exception 'Message trop long (400 caractères maximum)'; end if;
  update reglages set valeur = trim(p_texte) where cle = 'mot_texte';
  update reglages set valeur = left(trim(coalesce(p_signature,'')), 60) where cle = 'mot_signature';
end $$;

revoke all on function lire_mot(), modifier_mot(text,text) from public;
grant execute on function lire_mot() to anon, authenticated;
grant execute on function modifier_mot(text,text) to authenticated;

-- ===== migration_13.sql =====
-- ===== MIGRATION 13 : structure qui vend (lycée aujourd'hui, association ou entreprise plus tard), modifiable par les profs =====
insert into reglages(cle, valeur) values ('structure', '{
 "type":"lycee","nom":"Lycée Terre d''Horizon","adresse":"1414, chemin de Rosey Ouest, BP 224, 26105 Romans-sur-Isère",
 "email":"vente-plants@terre-horizon.fr","telephone":"","representant":"","siret":"","rna":"","tva":"","capital":"","rcs":"","forme":"",
 "mediateur":"","assurance":"",
 "equipe":"Projet porté par les étudiants de BTSA 1re année et du Bachelor FLAM, encadrés par leur équipe pédagogique.",
 "partenaire":"","conservation":"3 ans après la dernière commande"}')
on conflict (cle) do nothing;

create or replace function lire_structure() returns jsonb
language sql stable security definer set search_path=public as
$$ select coalesce((select valeur::jsonb from reglages where cle='structure'), '{}'::jsonb) $$;

create or replace function modifier_structure(p jsonb) returns void
language plpgsql security definer set search_path=public as $$
declare k text; clean jsonb := '{}'::jsonb;
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if coalesce(p->>'type','') not in ('lycee','association','entreprise') then raise exception 'Type de structure inconnu'; end if;
  foreach k in array array['type','nom','forme','adresse','email','telephone','representant','siret','rna','tva','capital','rcs','mediateur','assurance','equipe','partenaire','conservation'] loop
    clean := clean || jsonb_build_object(k, left(trim(coalesce(p->>k,'')), 300));
  end loop;
  if length(clean->>'nom') = 0 then raise exception 'Le nom de la structure est obligatoire'; end if;
  update reglages set valeur = clean::text where cle = 'structure';
end $$;

revoke all on function lire_structure(), modifier_structure(jsonb) from public;
grant execute on function lire_structure() to anon, authenticated;
grant execute on function modifier_structure(jsonb) to authenticated;

-- ===== migration_14.sql =====
-- ===== MIGRATION 14 : 3 champs de plus dans la fiche « Structure » (hébergement, prix/TVA, garanties de transfert) =====
update reglages set valeur = (jsonb_build_object('hebergement','','prix','','transfert','') || valeur::jsonb)::text where cle = 'structure';

create or replace function modifier_structure(p jsonb) returns void
language plpgsql security definer set search_path=public as $$
declare k text; clean jsonb := '{}'::jsonb;
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if coalesce(p->>'type','') not in ('lycee','association','entreprise') then raise exception 'Type de structure inconnu'; end if;
  foreach k in array array['type','nom','forme','adresse','email','telephone','representant','siret','rna','tva','capital','rcs','mediateur','assurance','equipe','partenaire','conservation','hebergement','prix','transfert'] loop
    clean := clean || jsonb_build_object(k, left(trim(coalesce(p->>k,'')), 300));
  end loop;
  if length(clean->>'nom') = 0 then raise exception 'Le nom de la structure est obligatoire'; end if;
  update reglages set valeur = clean::text where cle = 'structure';
end $$;
revoke all on function modifier_structure(jsonb) from public;
grant execute on function modifier_structure(jsonb) to authenticated;

-- ===== migration_15.sql =====
-- ===== MIGRATION 15 : remplit les champs de la fiche « Structure » qui sont vides (ne touche pas à ce que vous avez déjà saisi) =====
update reglages set valeur = (
  jsonb_build_object(
    'hebergement', 'UE – Irlande (AWS eu-west-1)',
    'transfert',   'clauses contractuelles types prévues dans les accords de traitement des données de Supabase et de Resend'
  ) || (select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) from jsonb_each(valeur::jsonb) where value <> '""'::jsonb)
)::text
where cle = 'structure';
select valeur from reglages where cle = 'structure';

-- ===== migration_16.sql =====
-- ===== MIGRATION 16 : ventes privées (ex. CSE) : un retrait réservé aux personnes qui ont le lien =====
alter table creneaux add column if not exists prive boolean not null default false;

-- Les retraits privés n'apparaissent plus dans la liste publique (le personnel les voit toujours)
drop policy if exists cr_sel on creneaux;
create policy cr_sel on creneaux for select using ((actif and date >= current_date and not prive) or is_staff());

-- Le lien contient l'identifiant (aléatoire, impossible à deviner) du retrait privé
create or replace function lire_vente_privee(p_id uuid) returns jsonb
language sql stable security definer set search_path=public as $$
  select jsonb_build_object('id', k.id, 'date', k.date, 'libelle', k.libelle, 'canal', c.nom)
  from creneaux k join canaux c on c.id = k.canal_id
  where k.id = p_id and k.prive and k.actif and k.date >= current_date
$$;
revoke all on function lire_vente_privee(uuid) from public;
grant execute on function lire_vente_privee(uuid) to anon, authenticated;

-- ===== migration_17.sql =====
-- ===== MIGRATION 17 : droit à l'effacement (RGPD) : suppression ou anonymisation d'une fiche client =====
-- Sans commande : la fiche est supprimée. Avec commandes : la fiche est anonymisée (les commandes et les totaux
-- sont conservés pour la comptabilité, sans aucune donnée personnelle). Refusé si une commande est encore en cours.
create or replace function effacer_client(p_id uuid) returns text
language plpgsql security definer set search_path=public as $$
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  perform set_config('app.rpc','on',true);
  if not exists (select 1 from clients where id = p_id) then raise exception 'Fiche introuvable'; end if;
  if exists (select 1 from commandes where client_id = p_id and statut in ('en_attente','validee','preparee')) then
    raise exception 'Une commande de ce client est encore en cours : retirez-la ou annulez-la d''abord.';
  end if;
  if not exists (select 1 from commandes where client_id = p_id) then
    delete from clients where id = p_id;
    return 'supprime';
  end if;
  update clients set prenom = 'Client', nom = 'anonymisé', email = 'anonyme-' || id || '@supprime.invalid',
         tel = null, age = null, csp = null, consentement = false
   where id = p_id;
  return 'anonymise';
end $$;
revoke all on function effacer_client(uuid) from public, anon;
grant execute on function effacer_client(uuid) to authenticated;

-- ===== migration_18.sql =====
-- ===== MIGRATION 18 : heures de retrait (début et fin facultatives) =====
alter table creneaux add column if not exists heure_debut time, add column if not exists heure_fin time;
alter table creneaux drop constraint if exists creneaux_heures_ok;
alter table creneaux add constraint creneaux_heures_ok check (heure_fin is null or (heure_debut is not null and heure_fin > heure_debut));

create or replace function lire_vente_privee(p_id uuid) returns jsonb
language sql stable security definer set search_path=public as $$
  select jsonb_build_object('id', k.id, 'date', k.date, 'libelle', k.libelle, 'canal', c.nom, 'heure_debut', k.heure_debut, 'heure_fin', k.heure_fin)
  from creneaux k join canaux c on c.id = k.canal_id
  where k.id = p_id and k.prive and k.actif and k.date >= current_date
$$;

-- ===== migration_19.sql =====
-- ===== MIGRATION 19 : corrige « DELETE requires a WHERE clause » (Supabase interdit un DELETE sans WHERE) + suppression d'un retrait =====
create or replace function purger_commandes() returns jsonb language plpgsql security definer set search_path=public as $$
declare a int; b int;
begin
  perform verifier_fin_campagne();
  perform set_config('app.rpc','on',true);
  update mouvements_stock set commande_id = null where commande_id is not null;   -- l'historique du stock est conservé
  delete from ventes_caisse where true; get diagnostics a = row_count;
  delete from commandes where true; get diagnostics b = row_count;
  perform geler_sheet();
  return jsonb_build_object('commandes', b, 'ventes_caisse', a);
end $$;

create or replace function nouvelle_campagne() returns jsonb language plpgsql security definer set search_path=public as $$
declare a int; b int; c int;
begin
  perform verifier_fin_campagne();
  perform set_config('app.rpc','on',true);
  delete from ventes_caisse where true; get diagnostics a = row_count;
  delete from commandes where true; get diagnostics b = row_count;
  delete from mouvements_stock where true;
  delete from produits where true; get diagnostics c = row_count;
  delete from creneaux where true;
  perform geler_sheet();
  return jsonb_build_object('commandes', b, 'ventes_caisse', a, 'produits', c);
end $$;

-- Suppression d'un retrait : refusée avec un message clair s'il a déjà des commandes
create or replace function supprimer_retrait(p_id uuid) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if exists (select 1 from commandes where creneau_id = p_id) then
    raise exception 'Ce retrait a déjà des commandes (même annulées ou retirées). Décochez « Visible » pour le masquer : il pourra être supprimé après « Fin de campagne ».';
  end if;
  delete from creneaux where id = p_id;
end $$;

revoke all on function purger_commandes(), nouvelle_campagne(), supprimer_retrait(uuid) from public, anon;
grant execute on function purger_commandes(), nouvelle_campagne(), supprimer_retrait(uuid) to authenticated;

-- ===== migration_20.sql =====
-- ===== MIGRATION 20 : clients par campagne + effacement en une fois (clients ET leurs commandes) =====
-- Campagne = septembre N-1 -> août N (ex. une commande de mars 2027 appartient à la campagne 2027)
create or replace function campagne_de(t timestamptz) returns int language sql immutable as $$
  select extract(year from (t at time zone 'Europe/Paris'))::int + case when extract(month from (t at time zone 'Europe/Paris')) >= 9 then 1 else 0 end
$$;

-- Pour chaque client : les campagnes où il a commandé (un client qui revient garde UNE seule fiche)
create or replace view vue_clients_campagnes with (security_invoker = true) as
select client_id, string_agg(c::text, ', ' order by c) as campagnes, sum(n)::int as nb_commandes
from (select client_id, campagne_de(created_at) as c, count(*) as n from commandes group by 1, 2) x
group by client_id;

-- Efface les commandes d'une campagne (ou de toutes si p_campagne est vide) et les clients qui n'ont plus aucune commande.
-- Un client qui a aussi commandé pendant une autre campagne est conservé (avec ses autres commandes).
create or replace function effacer_clients_campagne(p_campagne int default null) returns jsonb
language plpgsql security definer set search_path=public as $$
declare nc int; ncl int; g int;
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  if exists (select 1 from commandes where statut in ('en_attente','validee','preparee') and (p_campagne is null or campagne_de(created_at) = p_campagne)) then
    raise exception 'Il reste des commandes en cours (en attente, validée ou préparée) : retirez-les ou annulez-les d''abord.';
  end if;
  if exists (select 1 from commandes where statut = 'retiree' and moyen_paiement = 'virement' and not paye and (p_campagne is null or campagne_de(created_at) = p_campagne)) then
    raise exception 'Il reste des virements à recevoir : marquez-les comme reçus avant d''effacer.';
  end if;
  perform set_config('app.rpc','on',true);
  update mouvements_stock set commande_id = null
   where commande_id in (select id from commandes where p_campagne is null or campagne_de(created_at) = p_campagne);   -- l'historique du stock est conservé
  delete from commandes where (p_campagne is null or campagne_de(created_at) = p_campagne); get diagnostics nc = row_count;
  delete from clients c where not exists (select 1 from commandes o where o.client_id = c.id); get diagnostics ncl = row_count;
  -- le Google Sheet de cette campagne n'est plus modifié (ses quantités sont conservées telles quelles)
  g := coalesce(p_campagne, campagne_de(now()));
  insert into reglages(cle, valeur) values ('sync_gel', g::text)
  on conflict (cle) do update set valeur = greatest(coalesce(nullif(reglages.valeur,'')::int, 0), g)::text;
  return jsonb_build_object('commandes', nc, 'clients', ncl);
end $$;
revoke all on function effacer_clients_campagne(int) from public, anon;
grant execute on function effacer_clients_campagne(int) to authenticated;

-- ===== migration_21.sql =====
-- Migration 21 : le Google Sheet liste tous les produits actifs du site (pas seulement ceux qui ont eu du stock).
create or replace function bilan_quantites(p_annee int, p_token text)
returns table(espece text, variete text, categorie text, genre text, canal text, qte bigint)
language plpgsql security definer set search_path=public as $$
begin
  if p_token is null or p_token is distinct from (select r.valeur from reglages r where r.cle = 'token_bilan') then
    raise exception 'Accès refusé';
  end if;
  return query
  select p.nom, p.variete, p.categorie, 'produite'::text, ''::text, sum(m.delta)::bigint
    from mouvements_stock m join produits p on p.id = m.produit_id
   where m.delta > 0 and m.motif not in ('annulation', 'annulation caisse')
     and (extract(year from m.created_at at time zone 'Europe/Paris') + (extract(month from m.created_at at time zone 'Europe/Paris') >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie
  union all
  select p.nom, p.variete, p.categorie, 'vendue'::text, coalesce(c.nom, '')::text, sum(l.quantite)::bigint
    from ventes_caisse v
    join ventes_caisse_lignes l on l.vente_id = v.id
    join produits p on p.id = l.produit_id
    left join canaux c on c.id = v.canal_id
   where not v.annulee and (extract(year from v.created_at at time zone 'Europe/Paris') + (extract(month from v.created_at at time zone 'Europe/Paris') >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie, coalesce(c.nom, '')
  union all
  select p.nom, p.variete, p.categorie, 'vendue'::text, c.nom::text, sum(coalesce(l.quantite_preparee, l.quantite))::bigint
    from commandes o
    join creneaux k on k.id = o.creneau_id
    join canaux c on c.id = k.canal_id
    join commande_lignes l on l.commande_id = o.id
    join produits p on p.id = l.produit_id
   where o.statut = 'retiree' and (extract(year from k.date) + (extract(month from k.date) >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie, c.nom
  having sum(coalesce(l.quantite_preparee, l.quantite)) > 0
  union all
  select pr.nom, pr.variete, pr.categorie, 'vendue'::text, c.nom::text, sum(l.quantite_remplacement)::bigint
    from commandes o
    join creneaux k on k.id = o.creneau_id
    join canaux c on c.id = k.canal_id
    join commande_lignes l on l.commande_id = o.id and l.quantite_remplacement > 0
    join produits pr on pr.id = l.produit_remplacement
   where o.statut = 'retiree' and (extract(year from k.date) + (extract(month from k.date) >= 9)::int) = p_annee
   group by pr.nom, pr.variete, pr.categorie, c.nom
  union all
  -- migration 21 : tous les produits actifs figurent dans le Google Sheet, même sans mouvement (quantité 0)
  select p.nom, p.variete, p.categorie, 'produite'::text, ''::text, 0::bigint from produits p where p.actif;
end $$;

-- ===== migration_22.sql =====
-- Migration 22 : les élèves peuvent gérer les canaux de vente (ajouter, renommer, supprimer si inutilisé).
drop policy if exists ca_all on canaux;
create policy ca_all on canaux for all using (is_staff()) with check (is_staff());

-- ===== migration_23.sql =====
-- Migration 23 : « Tout supprimer — nouvelle campagne » échouait (clé étrangère mouvements_stock → commandes).
-- Les mouvements de stock sont maintenant supprimés AVANT les commandes.
create or replace function nouvelle_campagne() returns jsonb language plpgsql security definer set search_path=public as $$
declare a int; b int; c int;
begin
  perform verifier_fin_campagne();
  perform set_config('app.rpc','on',true);
  delete from ventes_caisse where true; get diagnostics a = row_count;
  delete from mouvements_stock where true;
  delete from commandes where true; get diagnostics b = row_count;
  delete from produits where true; get diagnostics c = row_count;
  delete from creneaux where true;
  perform geler_sheet();
  return jsonb_build_object('commandes', b, 'ventes_caisse', a, 'produits', c);
end $$;
revoke all on function nouvelle_campagne() from public, anon;
grant execute on function nouvelle_campagne() to authenticated;

-- ===== migration_24.sql =====
-- Migration 24 : bouton « Dégeler le Google Sheet » (professeurs) — plus besoin de SQL.
create or replace function degeler_sheet() returns void language plpgsql security definer set search_path=public as $$
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  delete from reglages where cle = 'sync_gel';
end $$;
revoke all on function degeler_sheet() from public, anon;
grant execute on function degeler_sheet() to authenticated;

-- ===== migration_25.sql =====
-- Migration 25 : le Google Sheet reçoit aussi les prix et le chiffre d'affaires (onglets « CA AAAA » et « Synthèse CA »).
-- bilan_quantites renvoie en plus le prix catalogue (prix) et le chiffre d'affaires réalisé (ca = quantité × prix de la vente).
drop function if exists bilan_quantites(int, text);
create function bilan_quantites(p_annee int, p_token text)
returns table(espece text, variete text, categorie text, genre text, canal text, qte bigint, prix numeric, ca numeric)
language plpgsql security definer set search_path=public as $$
begin
  if p_token is null or p_token is distinct from (select r.valeur from reglages r where r.cle = 'token_bilan') then
    raise exception 'Accès refusé';
  end if;
  return query
  select p.nom, p.variete, p.categorie, 'produite'::text, ''::text, sum(m.delta)::bigint, max(p.prix), 0::numeric
    from mouvements_stock m join produits p on p.id = m.produit_id
   where m.delta > 0 and m.motif not in ('annulation', 'annulation caisse')
     and (extract(year from m.created_at at time zone 'Europe/Paris') + (extract(month from m.created_at at time zone 'Europe/Paris') >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie
  union all
  select p.nom, p.variete, p.categorie, 'vendue'::text, coalesce(c.nom, '')::text, sum(l.quantite)::bigint, max(p.prix), sum(l.quantite * l.prix_unitaire)
    from ventes_caisse v
    join ventes_caisse_lignes l on l.vente_id = v.id
    join produits p on p.id = l.produit_id
    left join canaux c on c.id = v.canal_id
   where not v.annulee and (extract(year from v.created_at at time zone 'Europe/Paris') + (extract(month from v.created_at at time zone 'Europe/Paris') >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie, coalesce(c.nom, '')
  union all
  select p.nom, p.variete, p.categorie, 'vendue'::text, c.nom::text, sum(coalesce(l.quantite_preparee, l.quantite))::bigint, max(p.prix), sum(coalesce(l.quantite_preparee, l.quantite) * l.prix_unitaire)
    from commandes o
    join creneaux k on k.id = o.creneau_id
    join canaux c on c.id = k.canal_id
    join commande_lignes l on l.commande_id = o.id
    join produits p on p.id = l.produit_id
   where o.statut = 'retiree' and (extract(year from k.date) + (extract(month from k.date) >= 9)::int) = p_annee
   group by p.nom, p.variete, p.categorie, c.nom
  having sum(coalesce(l.quantite_preparee, l.quantite)) > 0
  union all
  select pr.nom, pr.variete, pr.categorie, 'vendue'::text, c.nom::text, sum(l.quantite_remplacement)::bigint, max(pr.prix), sum(l.quantite_remplacement * l.prix_unitaire)
    from commandes o
    join creneaux k on k.id = o.creneau_id
    join canaux c on c.id = k.canal_id
    join commande_lignes l on l.commande_id = o.id and l.quantite_remplacement > 0
    join produits pr on pr.id = l.produit_remplacement
   where o.statut = 'retiree' and (extract(year from k.date) + (extract(month from k.date) >= 9)::int) = p_annee
   group by pr.nom, pr.variete, pr.categorie, c.nom
  union all
  -- migration 21 : tous les produits actifs figurent dans le Google Sheet, même sans mouvement (quantité 0)
  select p.nom, p.variete, p.categorie, 'produite'::text, ''::text, 0::bigint, p.prix, 0::numeric from produits p where p.actif;
end $$;

grant execute on function bilan_quantites(int, text) to anon, authenticated;

-- ===== migration_26.sql =====
-- Migration 26 : le Google Sheet suit aussi le catalogue (prix, nouveaux produits, renommages, stock, canaux).
-- Jusqu'ici seules les ventes et les mouvements de stock déclenchaient la mise à jour du tableur.
-- Désormais toute modification d'un produit ou d'un canal lève le drapeau « à synchroniser » (mise à jour sous ~1 minute).
drop trigger if exists t_sync_produits on produits;
create trigger t_sync_produits after insert or update or delete on produits for each statement execute function marquer_sync();
drop trigger if exists t_sync_canaux on canaux;
create trigger t_sync_canaux after insert or update or delete on canaux for each statement execute function marquer_sync();
-- on lève le drapeau tout de suite pour que le premier passage écrive l'onglet « Catalogue »
update reglages set valeur = '1' where cle = 'sync_dirty';

-- ===== migration_27.sql =====
-- Migration 27 : catégories de produits gérables depuis l'espace lycée (ajouter, renommer, changer l'icône, supprimer si vide).
create table if not exists categories (
  nom text primary key check (nom = lower(btrim(nom)) and length(nom) between 2 and 40),
  icone text not null default '🌱'
);
insert into categories(nom, icone) values ('maraîcher','🍅'),('fleurs','🌸'),('aromatiques','🌿') on conflict do nothing;
-- les catégories déjà utilisées par des produits sont reprises
insert into categories(nom) select distinct lower(btrim(categorie)) from produits where categorie is not null and btrim(categorie) <> '' on conflict do nothing;

alter table categories enable row level security;
drop policy if exists cat_sel on categories;
create policy cat_sel on categories for select using (true);
drop policy if exists cat_all on categories;
create policy cat_all on categories for all using (is_staff()) with check (is_staff());
grant select on categories to anon, authenticated;
grant insert, update, delete on categories to authenticated;

-- renommer une catégorie : tous ses produits suivent
create or replace function renommer_categorie(p_ancien text, p_nouveau text) returns void
language plpgsql security definer set search_path = public as $$
declare n text := lower(btrim(p_nouveau));
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if n is null or length(n) < 2 then raise exception 'Nom de catégorie trop court'; end if;
  if exists (select 1 from categories where nom = n) then raise exception 'Cette catégorie existe déjà'; end if;
  update categories set nom = n where nom = p_ancien;
  update produits set categorie = n where categorie = p_ancien;
end $$;

-- supprimer une catégorie : seulement si aucun produit ne l'utilise
create or replace function supprimer_categorie(p_nom text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if exists (select 1 from produits where categorie = p_nom) then raise exception 'Impossible : des produits utilisent encore cette catégorie. Déplacez-les d''abord.'; end if;
  delete from categories where nom = p_nom;
end $$;
revoke all on function renommer_categorie(text, text), supprimer_categorie(text) from public, anon;
grant execute on function renommer_categorie(text, text), supprimer_categorie(text) to authenticated;

-- ===== migration_28.sql =====
-- Migration 28 : les catégories peuvent avoir des majuscules (« Aromatiques ») ; l'unicité ne tient plus compte de la casse.
alter table categories drop constraint if exists categories_nom_check;
alter table categories add constraint categories_nom_long check (length(btrim(nom)) between 2 and 40);
create unique index if not exists categories_nom_ci on categories (lower(nom));

create or replace function renommer_categorie(p_ancien text, p_nouveau text) returns void
language plpgsql security definer set search_path = public as $$
declare n text := btrim(p_nouveau);
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  if n is null or length(n) < 2 then raise exception 'Nom de catégorie trop court'; end if;
  if exists (select 1 from categories where lower(nom) = lower(n) and nom <> p_ancien) then raise exception 'Cette catégorie existe déjà'; end if;
  update categories set nom = n where nom = p_ancien;
  update produits set categorie = n where categorie = p_ancien;
end $$;
revoke all on function renommer_categorie(text, text) from public, anon;
grant execute on function renommer_categorie(text, text) to authenticated;

-- ===== migration_29.sql =====
-- Migration 29 : journal d'activité (qui a fait quoi, quand), lisible par les professeurs.
-- Rempli automatiquement par la base : produits, canaux, catégories, retraits, commandes (statuts, paiement), annulations de vente de caisse,
-- réglages ; et par le site pour les actions sensibles (comptes, fin de campagne, sauvegardes, imports, connexions).
-- Le journal ne peut être ni modifié ni effacé depuis le site.
create table if not exists journal (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  user_id uuid,
  acteur text not null,
  action text not null,
  objet text,
  detail text
);
create index if not exists journal_date on journal (created_at desc);
alter table journal enable row level security;
drop policy if exists j_sel on journal;
create policy j_sel on journal for select using (is_prof());
grant select on journal to authenticated;

-- écriture interne (jamais appelable depuis le site)
create or replace function jlog(p_action text, p_objet text, p_detail text) returns void
language plpgsql security definer set search_path = public as $$
declare a text;
begin
  if coalesce(current_setting('app.journal_off', true), '') = 'on' then return; end if;
  select coalesce(prenom || ' ' || nom, '?') || ' (' || case role when 'prof' then 'professeur' when 'admin' then 'administrateur' else 'élève' end || ')'
    into a from profiles where id = auth.uid();
  insert into journal(user_id, acteur, action, objet, detail)
  values (auth.uid(), coalesce(a, case when auth.uid() is null then 'Visiteur / système' else 'Compte inconnu' end), p_action, left(p_objet, 200), left(p_detail, 600));
end $$;
revoke all on function jlog(text, text, text) from public, anon, authenticated;

-- note envoyée par le site pour une action sensible (réservé au personnel)
create or replace function noter_journal(p_action text, p_objet text default null, p_detail text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_staff() then return; end if;
  perform jlog(left(p_action, 120), p_objet, p_detail);
exception when others then null;
end $$;
revoke all on function noter_journal(text, text, text) from public, anon;
grant execute on function noter_journal(text, text, text) to authenticated;

-- déclencheur générique : arguments = colonnes suivies
create or replace function j_suivi() returns trigger
language plpgsql security definer set search_path = public as $$
declare t text := tg_table_name; e text; o jsonb; n jsonb; k text; ch text := ''; lab text; nom text; r jsonb;
begin
  r := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
  nom := case t when 'produits' then 'Produit' when 'canaux' then 'Canal' when 'categories' then 'Catégorie' when 'creneaux' then 'Retrait'
             when 'commandes' then 'Commande' when 'ventes_caisse' then 'Vente de caisse' when 'reglages' then 'Réglage' else t end;
  e := case when t in ('categories', 'commandes', 'ventes_caisse') then 'e' else '' end;
  lab := case t
    when 'produits' then (r->>'nom') || coalesce(' – ' || nullif(r->>'variete', ''), '')
    when 'canaux' then r->>'nom'
    when 'categories' then r->>'nom'
    when 'creneaux' then coalesce((select c.nom from canaux c where c.id = (r->>'canal_id')::uuid), '?') || ' ' || (r->>'date') || coalesce(' ' || nullif(r->>'libelle', ''), '')
    when 'commandes' then coalesce((select c.prenom || ' ' || c.nom from clients c where c.id = (r->>'client_id')::uuid), '?')
    when 'ventes_caisse' then to_char((r->>'created_at')::timestamptz at time zone 'Europe/Paris', 'DD/MM HH24:MI') || ' – ' || (r->>'total') || ' €'
    when 'reglages' then r->>'cle' end;
  if t = 'reglages' and (r->>'cle') like 'sync\_%' and (r->>'cle') <> 'sync_gel' then return null; end if;
  begin
  if tg_op = 'INSERT' then
    foreach k in array tg_argv loop ch := ch || case when ch = '' then '' else ', ' end || k || ' = ' || coalesce(r->>k, '—'); end loop;
    perform jlog(case t when 'commandes' then 'Commande reçue' when 'reglages' then 'Réglage créé' else nom || ' créé' || e end, lab, left(ch, 500));
  elsif tg_op = 'DELETE' then
    perform jlog(nom || ' supprimé' || e, lab, null);
  else
    o := to_jsonb(old); n := to_jsonb(new);
    foreach k in array tg_argv loop
      if o->>k is distinct from n->>k then ch := ch || case when ch = '' then '' else ' ; ' end || k || ' : ' || coalesce(left(o->>k, 80), '—') || ' → ' || coalesce(left(n->>k, 80), '—'); end if;
    end loop;
    if ch <> '' then perform jlog(nom || ' modifié' || e, lab, ch); end if;
  end if;
  exception when others then null;   -- le journal ne doit jamais bloquer une action du site
  end;
  return null;
end $$;

drop trigger if exists j_produits on produits;
create trigger j_produits after insert or update or delete on produits for each row execute function j_suivi('prix', 'nom', 'variete', 'categorie', 'actif');
drop trigger if exists j_canaux on canaux;
create trigger j_canaux after insert or update or delete on canaux for each row execute function j_suivi('nom');
drop trigger if exists j_categories on categories;
create trigger j_categories after insert or update or delete on categories for each row execute function j_suivi('nom', 'icone');
drop trigger if exists j_creneaux on creneaux;
create trigger j_creneaux after insert or update or delete on creneaux for each row execute function j_suivi('date', 'libelle', 'capacite', 'actif');
drop trigger if exists j_commandes on commandes;
create trigger j_commandes after insert or update on commandes for each row execute function j_suivi('total', 'statut', 'paye', 'moyen_paiement');
drop trigger if exists j_ventes on ventes_caisse;
create trigger j_ventes after update on ventes_caisse for each row execute function j_suivi('annulee');
drop trigger if exists j_reglages on reglages;
create trigger j_reglages after insert or update on reglages for each row execute function j_suivi('valeur');

-- la remise à zéro ne remplit pas le journal de milliers de lignes : une seule note est ajoutée par le site
create or replace function nouvelle_campagne() returns jsonb language plpgsql security definer set search_path=public as $$
declare a int; b int; c int;
begin
  perform verifier_fin_campagne();
  perform set_config('app.rpc','on',true);
  perform set_config('app.journal_off','on',true);
  delete from ventes_caisse where true; get diagnostics a = row_count;
  delete from mouvements_stock where true;
  delete from commandes where true; get diagnostics b = row_count;
  delete from produits where true; get diagnostics c = row_count;
  delete from creneaux where true;
  perform geler_sheet();
  return jsonb_build_object('commandes', b, 'ventes_caisse', a, 'produits', c);
end $$;
revoke all on function nouvelle_campagne() from public, anon;
grant execute on function nouvelle_campagne() to authenticated;

-- ===== migration_30.sql =====
-- Migration 30 : nouveaux rôles d'élèves.
--   btsa1    : commandes, caisse, stock, retraits, canaux, clients (lecture du catalogue seulement : ne crée ni produits ni catégories)
--   btsa2    : crée/modifie les produits des catégories qui lui sont attribuées, leur stock, et voit les ventes de ces produits
--   bachelor : comme btsa1 + produits, catégories (et leur attribution aux BTSA 2), questionnaire
--   prof     : comme avant ; admin : tout
-- Les comptes « eleve » existants deviennent « btsa1 » (un professeur ou un administrateur peut changer ensuite).
alter table profiles drop constraint if exists profiles_role_check;
update profiles set role = 'btsa1' where role = 'eleve';
alter table profiles add constraint profiles_role_check check (role in ('admin','prof','bachelor','btsa1','btsa2'));

-- is_staff() = personnel « opérationnel » (tout sauf BTSA 2) : commandes, clients, caisse, retraits, canaux, stock global…
create or replace function is_staff() returns boolean language sql stable security definer set search_path=public as
$$ select exists(select 1 from profiles where id = auth.uid() and actif and role in ('btsa1','bachelor','prof','admin')) $$;
create or replace function is_btsa2() returns boolean language sql stable security definer set search_path=public as
$$ select exists(select 1 from profiles where id = auth.uid() and actif and role = 'btsa2') $$;
create or replace function is_catalogue() returns boolean language sql stable security definer set search_path=public as
$$ select exists(select 1 from profiles where id = auth.uid() and actif and role in ('bachelor','prof','admin')) $$;

-- catégories attribuées aux BTSA 2 (par un Bachelor ou un professeur)
create table if not exists profil_categories (
  profile_id uuid not null references profiles on delete cascade,
  categorie text not null references categories(nom) on update cascade on delete cascade,
  primary key (profile_id, categorie)
);
alter table profil_categories enable row level security;
drop policy if exists pc_sel on profil_categories;
create policy pc_sel on profil_categories for select using (profile_id = auth.uid() or is_catalogue());
drop policy if exists pc_all on profil_categories;
create policy pc_all on profil_categories for all using (is_catalogue()) with check (is_catalogue());
grant select, insert, update, delete on profil_categories to authenticated;

create or replace function peut_categorie(c text) returns boolean language sql stable security definer set search_path=public as
$$ select is_catalogue() or (is_btsa2() and exists (select 1 from profil_categories where profile_id = auth.uid() and categorie = c)) $$;
create or replace function mes_categories() returns setof text language sql stable security definer set search_path=public as
$$ select nom from categories where is_catalogue() union select categorie from profil_categories where profile_id = auth.uid() and is_btsa2() $$;
grant execute on function is_btsa2(), is_catalogue(), peut_categorie(text), mes_categories() to authenticated;

-- produits : création et modification réservées au catalogue (bachelor, prof, admin) ou au BTSA 2 pour ses catégories
drop policy if exists pr_sel on produits;
create policy pr_sel on produits for select using (actif or is_staff() or (is_btsa2() and peut_categorie(categorie)));
drop policy if exists pr_ins on produits;
create policy pr_ins on produits for insert with check (peut_categorie(categorie));
drop policy if exists pr_upd on produits;
create policy pr_upd on produits for update using (peut_categorie(categorie)) with check (peut_categorie(categorie));

-- catégories : bachelor, prof, admin
drop policy if exists cat_all on categories;
create policy cat_all on categories for all using (is_catalogue()) with check (is_catalogue());
create or replace function renommer_categorie(p_ancien text, p_nouveau text) returns void
language plpgsql security definer set search_path = public as $$
declare n text := btrim(p_nouveau);
begin
  if not is_catalogue() then raise exception 'Accès refusé'; end if;
  if n is null or length(n) < 2 then raise exception 'Nom de catégorie trop court'; end if;
  if exists (select 1 from categories where lower(nom) = lower(n) and nom <> p_ancien) then raise exception 'Cette catégorie existe déjà'; end if;
  update categories set nom = n where nom = p_ancien;       -- les attributions aux BTSA 2 suivent (on update cascade)
  update produits set categorie = n where categorie = p_ancien;
end $$;
create or replace function supprimer_categorie(p_nom text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_catalogue() then raise exception 'Accès refusé'; end if;
  if exists (select 1 from produits where categorie = p_nom) then raise exception 'Impossible : des produits utilisent encore cette catégorie. Déplacez-les d''abord.'; end if;
  delete from categories where nom = p_nom;
end $$;

-- stock : le BTSA 2 ajuste et lit uniquement le stock des produits de ses catégories
create or replace function ajuster_stock(p_produit uuid, p_delta int, p_motif text) returns void
language plpgsql security definer set search_path=public as $$
begin
  if not (is_staff() or peut_categorie((select categorie from produits where id = p_produit))) then raise exception 'Accès refusé'; end if;
  perform set_config('app.rpc','on',true);
  update produits set stock = stock + p_delta where id=p_produit;
  insert into mouvements_stock(produit_id,delta,motif) values (p_produit,p_delta,coalesce(nullif(p_motif,''),'correction'));
end $$;
drop policy if exists mv_sel on mouvements_stock;
create policy mv_sel on mouvements_stock for select using (is_staff() or (is_btsa2() and exists (select 1 from produits p where p.id = produit_id and peut_categorie(p.categorie))));

-- photos des produits : le BTSA 2 peut aussi en ajouter
drop policy if exists "photos_ajout" on storage.objects;
create policy "photos_ajout" on storage.objects for insert to authenticated with check (bucket_id = 'photos' and (public.is_staff() or public.is_btsa2()));
drop policy if exists "photos_modif" on storage.objects;
create policy "photos_modif" on storage.objects for update to authenticated using (bucket_id = 'photos' and (public.is_staff() or public.is_btsa2()));
drop policy if exists "photos_suppr" on storage.objects;
create policy "photos_suppr" on storage.objects for delete to authenticated using (bucket_id = 'photos' and (public.is_staff() or public.is_btsa2()));

-- ventes : plants produits / vendus et CA, limités aux catégories autorisées (BTSA 2) — tout le catalogue pour les autres
create or replace function mes_ventes(p_annee int default null) returns table(espece text, variete text, categorie text, genre text, canal text, qte bigint, prix numeric, ca numeric)
language plpgsql security definer set search_path=public as $$
declare a int := coalesce(p_annee, (extract(year from now() at time zone 'Europe/Paris') + (extract(month from now() at time zone 'Europe/Paris') >= 9)::int)::int);
begin
  if not (is_staff() or is_btsa2()) then raise exception 'Accès refusé'; end if;
  return query select b.* from bilan_quantites(a, (select r.valeur from reglages r where r.cle = 'token_bilan')) b
   where is_staff() or peut_categorie(b.categorie);
end $$;
revoke all on function mes_ventes(int) from public, anon;
grant execute on function mes_ventes(int) to authenticated;

-- fin d'année : tous les comptes d'élèves (btsa1, btsa2, bachelor)
create or replace function archiver_eleves() returns int language plpgsql security definer set search_path=public as $$
declare n int;
begin
  if not is_prof() then raise exception 'Réservé aux professeurs'; end if;
  update profiles set actif=false where role in ('btsa1','btsa2','bachelor'); get diagnostics n = row_count; return n;
end $$;

-- un professeur peut changer le rôle d'un élève (btsa1 / btsa2 / bachelor) ; tout le reste reste réservé à l'administrateur
create or replace function protege_comptes() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is null or is_admin() then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  if tg_op = 'DELETE' then
    if old.role in ('prof','admin') then raise exception 'Seul un administrateur peut supprimer un compte professeur'; end if;
    return old;
  end if;
  if new.role is distinct from old.role and not (old.role in ('btsa1','btsa2','bachelor') and new.role in ('btsa1','btsa2','bachelor')) then
    raise exception 'Seul un administrateur peut changer ce rôle'; end if;
  if old.role in ('prof','admin') and old.id <> auth.uid() then raise exception 'Seul un administrateur peut modifier un compte professeur'; end if;
  return new;
end $$;

-- journal : libellé des rôles
create or replace function jlog(p_action text, p_objet text, p_detail text) returns void
language plpgsql security definer set search_path = public as $$
declare a text;
begin
  if coalesce(current_setting('app.journal_off', true), '') = 'on' then return; end if;
  select coalesce(prenom || ' ' || nom, '?') || ' (' || case role when 'prof' then 'professeur' when 'admin' then 'administrateur' when 'bachelor' then 'Bachelor' when 'btsa1' then 'BTSA 1' when 'btsa2' then 'BTSA 2' else role end || ')'
    into a from profiles where id = auth.uid();
  insert into journal(user_id, acteur, action, objet, detail)
  values (auth.uid(), coalesce(a, case when auth.uid() is null then 'Visiteur / système' else 'Compte inconnu' end), p_action, left(p_objet, 200), left(p_detail, 600));
end $$;
revoke all on function jlog(text, text, text) from public, anon, authenticated;

-- ===== migration_31.sql =====
-- Migration 31 : questionnaire modifiable (âge, CSP et toutes les questions voulues), géré par Bachelor / professeurs / administrateurs.
-- Les réponses sont gardées sur la commande ; le tableur Google reçoit uniquement des résultats anonymes (onglet « Questionnaire AAAA »).
create table if not exists questions (
  id uuid primary key default gen_random_uuid(),
  ordre int not null default 0,
  libelle text not null check (length(btrim(libelle)) between 2 and 120),
  type text not null default 'texte' check (type in ('texte', 'nombre', 'choix')),
  options text not null default '',          -- choix : une réponse possible par ligne ; nombre : tranches « 18-29 », une par ligne (facultatif)
  obligatoire boolean not null default false,
  actif boolean not null default true
);
alter table questions enable row level security;
drop policy if exists q_sel on questions;
create policy q_sel on questions for select using (actif or is_staff());
drop policy if exists q_all on questions;
create policy q_all on questions for all using (is_catalogue()) with check (is_catalogue());
grant select on questions to anon, authenticated;
grant insert, update, delete on questions to authenticated;

insert into questions (ordre, libelle, type, options)
select 1, 'Âge', 'nombre', E'0-17\n18-29\n30-44\n45-59\n60-74\n75-120' where not exists (select 1 from questions);
insert into questions (ordre, libelle, type, options)
select 2, 'Catégorie socio-professionnelle', 'choix',
  E'Agriculteur exploitant\nArtisan, commerçant, chef d’entreprise\nCadre, profession intellectuelle supérieure\nProfession intermédiaire\nEmployé\nOuvrier\nRetraité\nÉtudiant / lycéen\nSans activité'
where (select count(*) from questions) = 1;

alter table commandes add column if not exists reponses jsonb not null default '{}';
alter table clients add column if not exists reponses jsonb not null default '{}';

-- passer_commande : valide et enregistre les réponses (p_client->'reponses' = { id_question : réponse })
create or replace function passer_commande(p_client jsonb, p_creneau uuid, p_lignes jsonb)
returns uuid language plpgsql security definer set search_path=public as $$
declare v_client uuid; v_cmd uuid; v_total numeric := 0; l jsonb; v_prix numeric; v_q int; v_pid uuid; v_cap int; v_n int; v_email text;
        qq record; v_val text; v_rep jsonb := '{}';
begin
  perform set_config('app.rpc','on',true);
  if coalesce((p_client->>'consentement')::boolean,false) is not true then raise exception 'Consentement obligatoire'; end if;
  v_email := lower(trim(p_client->>'email'));
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'E-mail invalide'; end if;
  if coalesce(trim(p_client->>'nom'),'')='' or coalesce(trim(p_client->>'prenom'),'')='' then raise exception 'Nom et prénom obligatoires'; end if;
  if jsonb_typeof(p_lignes)<>'array' or jsonb_array_length(p_lignes) not between 1 and 40 then raise exception 'Panier invalide'; end if;

  -- questionnaire
  for qq in select * from questions where actif order by ordre loop
    v_val := left(btrim(coalesce(p_client->'reponses'->>(qq.id::text), '')), 200);
    if v_val = '' then
      if qq.obligatoire then raise exception 'Question obligatoire : %', qq.libelle; end if;
      continue;
    end if;
    if qq.type = 'nombre' then
      if v_val !~ '^[0-9]{1,4}([.,][0-9]{1,2})?$' then raise exception 'Réponse invalide (nombre attendu) : %', qq.libelle; end if;
      v_val := replace(v_val, ',', '.');
    elsif qq.type = 'choix' then
      if not exists (select 1 from unnest(string_to_array(qq.options, E'\n')) o where btrim(o) = v_val) then raise exception 'Réponse invalide : %', qq.libelle; end if;
    end if;
    v_rep := v_rep || jsonb_build_object(qq.libelle, v_val);
  end loop;

  select capacite into v_cap from creneaux where id=p_creneau and actif and date >= current_date;
  if not found then raise exception 'Créneau indisponible'; end if;
  select count(*) into v_n from commandes where creneau_id=p_creneau and statut<>'annulee';
  if v_cap is not null and v_n >= v_cap then raise exception 'Créneau complet'; end if;

  insert into clients(email,prenom,nom,tel,consentement,reponses)
  values (v_email, trim(p_client->>'prenom'), trim(p_client->>'nom'), nullif(trim(p_client->>'tel'),''), true, v_rep)
  on conflict (email) do update set prenom=excluded.prenom, nom=excluded.nom, tel=excluded.tel, consentement=true,
     reponses = clients.reponses || excluded.reponses
  returning id into v_client;

  insert into commandes(client_id,creneau_id,substitution,reponses)
  values (v_client,p_creneau,coalesce((p_client->>'substitution')::boolean,false), v_rep) returning id into v_cmd;

  for l in select * from jsonb_array_elements(p_lignes) loop
    v_pid := (l->>'produit_id')::uuid; v_q := (l->>'quantite')::int;
    if v_q is null or v_q < 1 or v_q > 200 then raise exception 'Quantité invalide'; end if;
    if not exists (select 1 from produits where id = v_pid and actif) then raise exception 'Un produit du panier n''est plus disponible (retiré de la vente). Fermez le panier et rechargez la page.'; end if;
    update produits set stock = stock - v_q where id=v_pid and actif and stock >= v_q returning prix into v_prix;
    if not found then raise exception 'Stock insuffisant pour un produit du panier'; end if;
    insert into commande_lignes(commande_id,produit_id,quantite,prix_unitaire) values (v_cmd,v_pid,v_q,v_prix);
    insert into mouvements_stock(produit_id,delta,motif,commande_id,created_by) values (v_pid,-v_q,'reservation',v_cmd,null);
    v_total := v_total + v_q*v_prix;
  end loop;
  update commandes set total=v_total where id=v_cmd;
  return v_cmd;
end $$;
grant execute on function passer_commande(jsonb,uuid,jsonb) to anon, authenticated;

-- résultats anonymes pour le Google Sheet : nombre de commandes par question et par réponse (âge regroupé en tranches)
create or replace function bilan_questionnaire(p_annee int, p_token text)
returns table(question text, qordre int, reponse text, rang int, nb bigint, total bigint)
language plpgsql security definer set search_path=public as $$
begin
  if p_token is null or p_token is distinct from (select r.valeur from reglages r where r.cle = 'token_bilan') then raise exception 'Accès refusé'; end if;
  return query
  with cmd as (
    select o.reponses from commandes o join creneaux k on k.id = o.creneau_id
     where o.statut <> 'annulee' and (extract(year from k.date) + (extract(month from k.date) >= 9)::int) = p_annee
  ),
  rep as (
    select e.key as q, e.value as v from cmd, jsonb_each_text(cmd.reponses) e where btrim(e.value) <> ''
  ),
  cl as (
    select r.q, r.v, qs.type, qs.options, coalesce(qs.ordre, 999) as o from rep r left join questions qs on qs.libelle = r.q
  ),
  rg as (  -- réponse affichée + rang d'affichage
    select c.q, c.o,
      case
        when c.type = 'texte' then '(réponse libre : non détaillée)'
        when c.type = 'nombre' then coalesce(
          (select btrim(t) from unnest(string_to_array(c.options, E'\n')) t
            where btrim(t) ~ '^[0-9]+-[0-9]+$' and c.v::numeric between split_part(btrim(t), '-', 1)::numeric and split_part(btrim(t), '-', 2)::numeric limit 1),
          case when btrim(c.options) = '' then c.v else 'Autre' end)
        else c.v end as rep,
      coalesce((select i::int from unnest(string_to_array(c.options, E'\n')) with ordinality as u(t, i)
                 where btrim(u.t) = case when c.type = 'nombre' then (select btrim(t) from unnest(string_to_array(c.options, E'\n')) t
                    where btrim(t) ~ '^[0-9]+-[0-9]+$' and c.v::numeric between split_part(btrim(t), '-', 1)::numeric and split_part(btrim(t), '-', 2)::numeric limit 1) else c.v end limit 1), 999) as rk
      from cl c
  )
  select g.q, g.o, g.rep, min(g.rk), count(*)::bigint, (select count(*) from cmd)::bigint from rg g group by g.q, g.o, g.rep order by g.o, g.q, min(g.rk), count(*) desc;
end $$;
revoke all on function bilan_questionnaire(int, text) from public;
grant execute on function bilan_questionnaire(int, text) to anon, authenticated;

-- ===== migration_32.sql =====
-- Migration 32 : secteurs (sous-catégories internes) pour les BTSA 2, canaux réservés, droits des profs réduits, résultats du questionnaire.
-- À lancer APRÈS les migrations 30 et 31.

-- ============ 1) SECTEURS : sous-catégories internes (invisibles dans la boutique) ============
create table if not exists secteurs (
  id uuid primary key default gen_random_uuid(),
  categorie text not null references categories(nom) on update cascade on delete cascade,
  nom text not null check (length(btrim(nom)) >= 1)
);
create unique index if not exists secteurs_uniq on secteurs (categorie, lower(nom));
alter table secteurs enable row level security;
drop policy if exists sec_sel on secteurs;
create policy sec_sel on secteurs for select using (is_staff() or is_btsa2());
drop policy if exists sec_all on secteurs;
create policy sec_all on secteurs for all using (is_catalogue()) with check (is_catalogue());
grant select, insert, update, delete on secteurs to authenticated;

alter table produits add column if not exists secteur_id uuid references secteurs(id) on delete set null;

create table if not exists profil_secteurs (
  profile_id uuid not null references profiles on delete cascade,
  secteur_id uuid not null references secteurs(id) on delete cascade,
  primary key (profile_id, secteur_id)
);
alter table profil_secteurs enable row level security;
drop policy if exists ps_sel on profil_secteurs;
create policy ps_sel on profil_secteurs for select using (profile_id = auth.uid() or is_catalogue());
drop policy if exists ps_all on profil_secteurs;
create policy ps_all on profil_secteurs for all using (is_catalogue()) with check (is_catalogue());
grant select, insert, update, delete on profil_secteurs to authenticated;

-- droit sur un produit : catalogue (bachelor/prof/admin) ; BTSA 2 = catégorie entière attribuée OU secteur attribué
create or replace function peut_produit(c text, s uuid) returns boolean language sql stable security definer set search_path=public as
$$ select is_catalogue() or (is_btsa2() and (
     exists (select 1 from profil_categories where profile_id = auth.uid() and categorie = c)
     or (s is not null and exists (select 1 from profil_secteurs where profile_id = auth.uid() and secteur_id = s)))) $$;

-- ce que peut utiliser le BTSA 2 connecté : (catégorie, secteur) ; secteur NULL = catégorie entière
create or replace function mes_secteurs() returns table(categorie text, secteur_id uuid, secteur text) language sql stable security definer set search_path=public as $$
  select pc.categorie, null::uuid, null::text from profil_categories pc where pc.profile_id = auth.uid() and is_btsa2()
  union all
  select s.categorie, s.id, s.nom from profil_secteurs ps join secteurs s on s.id = ps.secteur_id where ps.profile_id = auth.uid() and is_btsa2()
$$;
create or replace function mes_categories() returns setof text language sql stable security definer set search_path=public as
$$ select nom from categories where is_catalogue() union select categorie from mes_secteurs() $$;
grant execute on function peut_produit(text, uuid), mes_secteurs(), mes_categories() to authenticated;

drop policy if exists pr_sel on produits;
create policy pr_sel on produits for select using (actif or is_staff() or (is_btsa2() and peut_produit(categorie, secteur_id)));
drop policy if exists pr_ins on produits;
create policy pr_ins on produits for insert with check (peut_produit(categorie, secteur_id));
drop policy if exists pr_upd on produits;
create policy pr_upd on produits for update using (peut_produit(categorie, secteur_id)) with check (peut_produit(categorie, secteur_id));

create or replace function ajuster_stock(p_produit uuid, p_delta int, p_motif text) returns void
language plpgsql security definer set search_path=public as $$
declare pr record;
begin
  select categorie, secteur_id into pr from produits where id = p_produit;
  if not (is_staff() or peut_produit(pr.categorie, pr.secteur_id)) then raise exception 'Accès refusé'; end if;
  perform set_config('app.rpc','on',true);
  update produits set stock = stock + p_delta where id=p_produit;
  insert into mouvements_stock(produit_id,delta,motif) values (p_produit,p_delta,coalesce(nullif(p_motif,''),'correction'));
end $$;
drop policy if exists mv_sel on mouvements_stock;
create policy mv_sel on mouvements_stock for select using (is_staff() or (is_btsa2() and exists (select 1 from produits p where p.id = produit_id and peut_produit(p.categorie, p.secteur_id))));

-- ventes visibles par un BTSA 2 : seulement ses produits (catégorie ou secteur attribué)
create or replace function mes_ventes(p_annee int default null) returns table(espece text, variete text, categorie text, genre text, canal text, qte bigint, prix numeric, ca numeric)
language plpgsql security definer set search_path=public as $$
declare a int := coalesce(p_annee, (extract(year from now() at time zone 'Europe/Paris') + (extract(month from now() at time zone 'Europe/Paris') >= 9)::int)::int);
begin
  if not (is_staff() or is_btsa2()) then raise exception 'Accès refusé'; end if;
  return query select b.* from bilan_quantites(a, (select r.valeur from reglages r where r.cle = 'token_bilan')) b
   where is_staff() or exists (select 1 from produits p where p.nom = b.espece and p.variete is not distinct from b.variete and p.categorie = b.categorie and peut_produit(p.categorie, p.secteur_id));
end $$;
revoke all on function mes_ventes(int) from public, anon;
grant execute on function mes_ventes(int) to authenticated;

-- ============ 2) CANAUX : réservés au catalogue (bachelor, prof, admin) ; les BTSA 1 et 2 ne font que les lire ============
drop policy if exists ca_all on canaux;
create policy ca_all on canaux for all using (is_catalogue()) with check (is_catalogue());
drop policy if exists ca_sel on canaux;
create policy ca_sel on canaux for select using (true);

-- ============ 3) PROFESSEURS : droits « sensibles » réservés à l'administrateur ============
-- comptes (création, rôle, activation), structure, fin de campagne (nouvelle année, archivage des élèves, effacement des clients), dégel du Google Sheet
do $$
declare r record; d text;
begin
  for r in select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in ('modifier_structure','nouvelle_annee','nouvelle_campagne','archiver_eleves','effacer_clients_campagne','degeler_sheet','purger_commandes') loop
    d := pg_get_functiondef(r.oid);
    d := replace(d, 'is_prof()', 'is_admin()');
    d := replace(d, 'Réservé aux professeurs', 'Réservé à l’administrateur');
    execute d;
  end loop;
end $$;
drop policy if exists p_upd on profiles;
create policy p_upd on profiles for update using (is_admin()) with check (is_admin());
drop policy if exists p_del on profiles;
create policy p_del on profiles for delete using (is_admin());

-- ============ 4) RÉSULTATS DU QUESTIONNAIRE visibles dans le site (personnel) ============
create or replace function resultats_questionnaire(p_annee int default null) returns table(question text, qordre int, reponse text, rang int, nb bigint, total bigint)
language plpgsql security definer set search_path=public as $$
declare a int := coalesce(p_annee, (extract(year from now() at time zone 'Europe/Paris') + (extract(month from now() at time zone 'Europe/Paris') >= 9)::int)::int);
begin
  if not is_staff() then raise exception 'Accès refusé'; end if;
  return query select * from bilan_questionnaire(a, (select r.valeur from reglages r where r.cle = 'token_bilan'));
end $$;
revoke all on function resultats_questionnaire(int) from public, anon;
grant execute on function resultats_questionnaire(int) to authenticated;

-- ===== migration_33.sql =====
-- Migration 33 : les Bachelor (et professeurs, admin) peuvent supprimer des produits ; un BTSA 2 peut supprimer ceux de son secteur.
-- À lancer après la migration 32.
create or replace function supprimer_produit(p_id uuid) returns void
language plpgsql security definer set search_path=public as $$
declare pr record;
begin
  select categorie, secteur_id into pr from produits where id = p_id;
  if not found then raise exception 'Produit introuvable'; end if;
  if not peut_produit(pr.categorie, pr.secteur_id) then raise exception 'Accès refusé'; end if;
  if exists (select 1 from commande_lignes where produit_id = p_id) or exists (select 1 from ventes_caisse_lignes where produit_id = p_id) then
    raise exception 'Ce produit a déjà été commandé ou vendu : décochez « Visible » pour le masquer.';
  end if;
  perform set_config('app.rpc','on',true);
  delete from mouvements_stock where produit_id = p_id;
  delete from produits where id = p_id;
end $$;
revoke all on function supprimer_produit(uuid) from public, anon;
grant execute on function supprimer_produit(uuid) to authenticated;

drop policy if exists pr_del on produits;
create policy pr_del on produits for delete using (peut_produit(categorie, secteur_id));

-- ===== migration_34.sql =====
-- Migration 34 : limites de longueur sur la commande (un visiteur pouvait enregistrer des textes de 100 000 caractères).
-- À lancer après la migration 33. Elle complète la fonction passer_commande existante, sans la réécrire.
do $$
declare d text;
begin
  select pg_get_functiondef('public.passer_commande(jsonb,uuid,jsonb)'::regprocedure) into d;
  if d like '%Champ trop long%' then raise notice 'déjà appliquée'; return; end if;
  if position('  if jsonb_typeof(p_lignes)<>''array''' in d) = 0 then raise exception 'repère introuvable dans passer_commande'; end if;
  d := replace(d, '  if jsonb_typeof(p_lignes)<>''array''',
$f$  if length(coalesce(p_client->>'prenom','')) > 80 or length(coalesce(p_client->>'nom','')) > 80 or length(coalesce(p_client->>'tel','')) > 30 or length(coalesce(p_client->>'email','')) > 254 then raise exception 'Champ trop long'; end if;
  if jsonb_typeof(p_client->'reponses') = 'object' and exists (select 1 from jsonb_each_text(p_client->'reponses') e where length(e.value) > 300) then raise exception 'Réponse trop longue (300 caractères maximum)'; end if;
  if jsonb_typeof(p_client->'reponses') = 'object' and (select count(*) from jsonb_object_keys(p_client->'reponses')) > 30 then raise exception 'Trop de réponses'; end if;
  if jsonb_typeof(p_lignes)<>'array'$f$);
  execute d;
end $$;

-- ===== migration_35.sql =====
-- Migration 35 : supprimer VRAIMENT un compte qui a un historique.
-- Le compte de connexion disparaît (plus de connexion possible, l'e-mail est libéré),
-- mais la fiche (prénom, nom) reste pour que les commandes, ventes et mouvements de stock gardent le nom.

alter table profiles add column if not exists supprime boolean not null default false;

-- la fiche ne dépend plus du compte de connexion
do $$
declare c text;
begin
  for c in select conname from pg_constraint
           where conrelid = 'public.profiles'::regclass and contype = 'f' and confrelid = 'auth.users'::regclass loop
    execute format('alter table public.profiles drop constraint %I', c);
  end loop;
end $$;

-- le suivi garde les comptes supprimés (leur travail passé) ; la colonne est ajoutée à la fin
create or replace view vue_suivi_eleves with (security_invoker=true) as
select p.id, p.prenom, p.nom, p.actif,
  (select count(*) from commandes c where c.validee_par=p.id) as commandes_validees,
  (select coalesce(sum(c.total),0) from commandes c where c.validee_par=p.id) as ca_valide,
  (select count(*) from mouvements_stock m where m.created_by=p.id) as mouvements_stock,
  (select count(*) from commandes c where c.prepare_par=p.id and c.prepare_fin is not null) as commandes_preparees,
  p.supprime
from profiles p;

-- si un compte est supprimé depuis le tableau de bord Supabase : la fiche est supprimée,
-- ou conservée (désactivée) quand elle a un historique
create or replace function fiche_apres_suppression_compte() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  begin
    delete from profiles where id = old.id;
  exception when others then
    update profiles set supprime = true, actif = false where id = old.id;
  end;
  return old;
end $$;

do $$
begin
  drop trigger if exists trg_fiche_apres_suppression on auth.users;
  create trigger trg_fiche_apres_suppression after delete on auth.users
    for each row execute function fiche_apres_suppression_compte();
exception when others then
  raise notice 'Trigger auth.users non créé (droits) : la fonction manage-user fait le même travail.';
end $$;
