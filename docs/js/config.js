// À remplir avec Supabase > Project Settings > API (la clé "anon" est publique par conception)
window.APP_CONFIG = {
  SUPABASE_URL: "https://pkxtkmhsabgyxpvvsfku.supabase.co",
  SUPABASE_ANON_KEY: "sb_publishable_ARic9WTfgZ83XiKBXegNKw_A_5eh5d1",
  CODE_MODELE : 'TERRE2027',
  NOM_BOUTIQUE: "Plants du Lycée Terre d'Horizon",
  STRUCTURE: {
    type: "association",                 // "association" ou "entreprise"
    nom: "",                             // ex. "Association Les Jeunes Pousses" ou "Plants & Cie SAS"
    forme: "",                           // entreprise : SAS, SARL, SCOP, EI... (association : laisser vide)
    adresse: "",                         // adresse du siège
    email: "vente-plants@terre-horizon.fr",
    telephone: "",
    representant: "",                    // président·e (association) ou gérant·e (entreprise) = directeur de la publication
    siret: "",
    rna: "",                             // association : numéro RNA (W...)
    tva: "",                             // entreprise : n° de TVA intracommunautaire, ou "non assujettie"
    capital: "",                         // entreprise : capital social
    rcs: "",                             // entreprise : ville du RCS
    mediateur: "",                       // médiateur de la consommation (obligatoire pour vendre à des particuliers)
    assurance: "",                       // assureur de responsabilité civile
    equipe: "Projet porté par les étudiants de BTSA 1re année et du Bachelor FLAM, encadrés par leur équipe pédagogique.",
    partenaire: "Lycée Terre d'Horizon (Romans-sur-Isère)",   // établissement qui accueille / prête le terrain (laisser "" si aucun)
    conservation: "3 ans après la dernière commande"
  }
};
