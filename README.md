# Plants du Lycée Terre d'Horizon — boutique + gestion (GitHub Pages + Supabase)

Site de vente de plants (production des élèves) avec réservation en ligne, et espace « Lycée » pour gérer le
catalogue, le stock, les commandes, la caisse, les comptes et le suivi.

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
    config.js                  # clé Supabase du projet + réglages
    common.js                   # utilitaires partagés (DOM, dates, auto-déconnexion…)
    shop.js / admin.js / caisse.js / xlsx.js
supabase/
  schema.sql                  # schéma complet à jour (tables, RLS, fonctions)
  functions/                  # Edge Functions (Deno)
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

## Publier une modification

Le dépôt contient `.github/workflows/pages.yml` : à chaque `git push` sur `main`, le contenu de `docs/` est
automatiquement publié sur le site.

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

## Auteur

Site conçu et développé par **Clément Thieuleux**.
Contact : [clement.thieuleux@gmail.com](mailto:clement.thieuleux@gmail.com) — 06 18 08 01 35

© 2026 Clément Thieuleux. Tous droits réservés.