# Plants du Lycée Terre d'Horizon — boutique + gestion (GitHub Pages + Supabase)

Site de vente de plants (production des élèves) avec réservation en ligne, et espace « Lycée » pour gérer le
catalogue, le stock, les commandes, la caisse, les comptes et le suivi — sans serveur à maintenir : uniquement
du HTML/JS statique (hébergé gratuitement par GitHub Pages) et une base Supabase (Postgres + authentification).

Site public : https://gestion-agro.github.io/plants-shop/

## Arborescence du dépôt

```
docs/                       # le site publié (GitHub Pages sert ce dossier)
  index.html                 # boutique publique
  admin.html                 # espace lycée (élèves/profs/admin, connexion requise)
  caisse.html                 # caisse (ventes sur place)
  mentions.html                # mentions légales, générées depuis la fiche « Structure »
  css/style.css
  js/
    config.js                  # clé Supabase du projet + réglages (non secrète, voir plus bas)
    common.js                   # utilitaires partagés (DOM, dates, auto-déconnexion…)
    shop.js / admin.js / caisse.js / xlsx.js
supabase/
  schema.sql                  # schéma complet à jour (tables, RLS, fonctions) — rejouable sur un projet vierge
  functions/                  # Edge Functions (Deno), déployées depuis le dashboard Supabase
    create-user/                # création de comptes (réservé à l'administrateur)
    manage-user/                 # modification/suppression de comptes, mots de passe (réservé à l'administrateur)
    send-confirmation/            # e-mail de confirmation de commande au client (Resend)
    sync-sheet/                    # synchronisation vers un Google Sheet (statistiques, inventaire)
.github/workflows/pages.yml   # déploiement automatique de docs/ vers GitHub Pages à chaque push sur main
```

## Rôles

| Rôle | Accès |
|---|---|
| `admin` (administrateur) | tout, y compris comptes, structure, fin de campagne |
| `prof` (professeur) | tout sauf la gestion des comptes/structure/fin de campagne |
| `bachelor` | gestion du catalogue (produits, catégories, canaux, questionnaire) + élève |
| `btsa2` | gestion des produits des catégories/secteurs qui lui sont attribués |
| `btsa1` | élève : commandes, stock, caisse, retraits |

Le rôle métier n'est jamais lu depuis le jeton de connexion : il est toujours revérifié côté base de données
(table `profiles`), ce qui protège contre une falsification côté client (voir *Sécurité* plus bas).

## 1. Mettre en place Supabase (gratuit)

1. [supabase.com](https://supabase.com) → *New project* (région Europe, ex. Francfort). Notez l'URL du projet et
   la clé `anon` (*Project Settings* → *API*).
2. *SQL Editor* : collez et exécutez `supabase/schema.sql` en entier.
3. *Authentication* → *Providers* → *Email* : désactivez **« Allow new users to sign up »** — les comptes ne se
   créent que depuis l'espace lycée (onglet Comptes), jamais par inscription libre.
4. *Authentication* → *Users* → *Add user* : créez votre tout premier compte (e-mail + mot de passe,
   *Auto confirm*). Copiez son UUID, puis dans le *SQL Editor* :
   ```sql
   insert into profiles(id, prenom, nom, role) values ('UUID-COPIÉ', 'Prénom', 'Nom', 'admin');
   ```
   Les comptes suivants (profs, élèves) se créent ensuite depuis l'onglet **Comptes** de l'espace lycée.

## 2. Déployer les Edge Functions

```bash
npm i -g supabase            # ou : npx supabase ...
supabase login
supabase link --project-ref VOTRE_REF
supabase functions deploy create-user
supabase functions deploy manage-user
supabase functions deploy send-confirmation
supabase functions deploy sync-sheet
supabase secrets set RESEND_API_KEY=re_xxx MAIL_FROM="Plants du lycée <votre-adresse@domaine.fr>"
```
E-mails : compte gratuit sur [resend.com](https://resend.com). Sans domaine vérifié, Resend n'envoie qu'à votre
propre adresse (mode test) ; pour écrire aux clients, vérifiez un domaine.

## 3. Configurer le site

Éditez `docs/js/config.js` :
```js
window.APP_CONFIG = {
  SUPABASE_URL: "https://VOTRE-PROJET.supabase.co",
  SUPABASE_ANON_KEY: "sb_publishable_...",   // clé "anon" : publique par conception, voir Sécurité
  CODE_MODELE: "un-code-au-choix",            // verrou dissuasif sur le modèle Excel d'import
  NOM_BOUTIQUE: "Plants du Lycée Terre d'Horizon"
};
```
Les informations légales (adresse, SIRET/RNA, assurance, médiateur…) ne se règlent pas dans ce fichier : elles se
saisissent dans l'espace lycée, onglet **Structure**, et alimentent automatiquement la page `mentions.html`.

## 4. Tester en local

```bash
npx serve docs
```
puis ouvrez `http://localhost:3000` (boutique) et `http://localhost:3000/admin.html` (espace lycée).

## 5. Publier sur GitHub Pages

Le dépôt contient déjà `.github/workflows/pages.yml` : à chaque `git push` sur `main`, le contenu de `docs/` est
automatiquement publié. Dans *Settings* → *Pages* du dépôt, la *Source* doit être réglée sur **GitHub Actions**
(à faire une seule fois).

```bash
git add -A && git commit -m "Message" && git push
```

## Fonctionnement

- **Boutique** : catalogue public, réservation en ligne (**sans paiement en ligne** — paiement et retrait sur
  place). Une commande bloque le stock immédiatement ; une annulation le libère.
- **Espace lycée** : Commandes, Ventes caisse, Produits, Stock, Retraits (créneaux), Canaux, Clients, Suivi
  élèves, Comptes, Structure, Fin de campagne, Journal — selon le rôle connecté.
- **Caisse** : ventes sur place, indépendantes des commandes en ligne, tracées de la même façon.
- **Journal d'activité** : trace automatiquement qui a fait quoi (créations, modifications, suppressions). Lisible
  par les professeurs et l'administrateur ; ne peut être ni modifié ni effacé depuis le site (seulement par
  requête SQL directe), pour rester une vraie trace d'audit.
- **Fin de campagne** : une campagne va de septembre à août. L'onglet *Fin de campagne* permet de sauvegarder
  (CSV), d'archiver ou de tout remettre à zéro (catalogue, commandes, comptes élèves) pour la campagne suivante.
- **Suppression de compte** : un compte supprimé ne peut plus se connecter ; s'il a un historique (ventes,
  préparations, mouvements de stock), sa fiche est conservée de façon anonymisée pour garder les chiffres
  cohérents, sans permettre de reconnexion.

## Sécurité

- **RLS (Row Level Security) partout** : chaque table Postgres a ses propres règles d'accès, appliquées par la
  base elle-même — pas seulement par l'interface. Une requête directe à l'API (en contournant le site) est
  soumise aux mêmes règles.
- **Le rôle métier n'est jamais dans le jeton de connexion** (JWT) : il est toujours recherché dans la table
  `profiles` via l'identité vérifiée cryptographiquement du jeton (`auth.uid()`). Un jeton falsifié ne peut donc
  pas s'auto-attribuer un rôle.
- **Clé `anon`** (`SUPABASE_ANON_KEY`) : publique par conception, identique pour tous les visiteurs, ne donne
  aucun droit par elle-même — toute la sécurité repose sur les règles RLS, jamais sur le secret de cette clé.
- **Edge Functions sensibles** (`create-user`, `manage-user`) : revérifient elles-mêmes le rôle de l'appelant
  (administrateur uniquement), indépendamment de ce que montre l'interface.
- **Comptes GitHub et Supabase** : activez la double authentification (2FA) sur les deux ; ce sont les seuls
  points d'accès qui contournent entièrement RLS (clé `service_role`, accès direct à la base).
- Testé en conditions réelles (audit avec Kali Linux / Burp Suite / sqlmap / nikto) : tentatives d'auto-promotion
  de rôle, de falsification de jeton et de confusion d'algorithme de signature — toutes bloquées.

## Limites connues

- Aucun paiement en ligne : réglé au retrait (espèces, carte, ou virement pour les CSE).
- Un spam de fausses commandes peut bloquer du stock : surveillez l'onglet Commandes (un captcha, ex. Cloudflare
  Turnstile, pourrait être ajouté si besoin).
- Les e-mails de confirmation nécessitent un domaine vérifié chez Resend pour être envoyés aux clients.

## Auteur

Site conçu et développé par **Clément Thieuleux**.
Contact : [clement.thieuleux@gmail.com](mailto:clement.thieuleux@gmail.com) — 06 18 08 01 35

© 2026 Clément Thieuleux. Tous droits réservés.