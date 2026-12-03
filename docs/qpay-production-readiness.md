# Préparation de la mise en production QPay

Cette procédure prépare la mise en production. Son exécution requiert une autorisation explicite. Les migrations de référence et les données de Meiro-Staging sont propres à cet environnement. La branche de préparation est `feature/qpay-payment`.

## Preuves et limites

- Le 3 décembre 2026 (heure d’Oulan-Bator), quatre paiements réels de 100 MNT via Sutain Buyant ont été validés sur Staging. Ils couvrent le parcours standard, la reprise après fermeture du navigateur, la reprise depuis l’historique près de l’expiration et l’ouverture de l’application bancaire sur iPhone.
- Supabase confirme les quatre commandes et paiements au statut `paid`, des montants égaux à 100 MNT et un mouvement de vente par commande. Une facture de 100 MNT a expiré sans paiement et la réservation a été libérée.
- Les validations ultérieures du parcours de fabrication et de la résolution des paiements tardifs sont des tests simulés et SQL. La suite comprend le blocage de facturation avant acceptation, le contrôle MFA, les stocks, l’expiration et le conflit entre retard accepté et remboursement.
- Expiration locale, période de grâce et recherche des paiements tardifs ont des rôles différents. Le prestataire ne garantit ni durée maximale pour un paiement tardif ni idempotence de création. Une facture sans identifiant reçu demeure un incident à rapprocher. Le rapprochement automatique de 24 h est une fenêtre d'observation.
- La clé API historique de Staging est désactivée et son ancien secret JWT est révoqué. Les fonctions utilisent les clés Supabase actuelles. La protection des mots de passe compromis dépend du forfait Supabase.

## Candidat SQL et première répétition

Le fichier [qpay-candidate.sql](../supabase/release/qpay-candidate.sql) consolide les changements SQL à partir de l’export de production `20261128023949_meiro_production_schema_baseline.sql` et des définitions validées sur Staging. Il est rangé hors de `supabase/migrations/` pour éviter son exécution par la chaîne de migrations de Staging. Il ne recharge ni le schéma de référence ni le catalogue. Il exclut les fonctions de paiement simulé, le montant de test et les anciennes fonctions remplacées. Il exige un facteur TOTP vérifié pour tout administrateur actif avant d’appliquer le contrôle MFA.

Le test `node --test tests/qpay-release-rehearsal.test.mjs` restaure l’export dans une instance PostgreSQL locale isolée via PGlite. Il installe les politiques Auth et Storage du fichier `20261128102427_meiro_staging_auth_storage_policies.sql` sur des équivalents locaux des objets gérés, crée un catalogue synthétique, applique le candidat, vérifie la conservation du catalogue et rejoue les trois suites SQL QPay. Il vérifie aussi la facturation d’un montant autre que 100 MNT et les droits RPC. La configuration Auth, Storage, Vault, cron et Edge Functions de Supabase hébergé reste à répéter sur une copie dédiée.

Pour cette répétition hébergée, réutiliser l’export déjà archivé. Consulter le schéma courant avant de figer le candidat, afin de repérer les changements depuis l’export et les objets Auth/Storage déjà en place. Le candidat conserve les politiques gérées existantes. Prévoir séparément les ajouts ou ajustements constatés lors de la comparaison.

## Préparer la copie de répétition

1. Sauvegarder le schéma et les données de production et documenter la restauration. Comparer le schéma de production avec Staging. Construire des migrations incrémentales pour les statuts, les réservations, les décisions de fabrication, les paiements, le journal, les fonctions et leurs droits. Rejouer les migrations sur une copie isolée. Vérifier les compteurs et l'intégrité du catalogue, des prix, des variantes et des stocks avant et après.
2. Préserver les données saisies en production. Exclure les comptes et données de test, le plafond de 100 MNT, les RPC de paiement simulé et les références à Staging. Remplacer la restriction au client de test par l’autorisation réelle du propriétaire de la commande, avec montant recalculé côté serveur. Compiler et vérifier les parcours client et admin avec la configuration de la copie.
3. Déployer les fonctions avec la création de factures désactivée. Configurer les secrets de la passerelle, le callback et la tâche planifiée via Vault. Vérifier la signature du callback, les droits admin MFA, l'isolation entre clients et les droits du service de rapprochement. Vérifier que la réconciliation reste active lorsque la création est bloquée.
4. Faire passer les tests SQL, Node et navigateur sur la copie. Vérifier le scénario avec fabrication, les dossiers de paiement tardif, la reprise après reconnexion et le comportement sous contention. Examiner les incidents, les alertes et les schémas d’URL bancaires filtrés. La validation bancaire historique sur Staging est acquise. Toute nouvelle transaction réelle requiert une autorisation distincte.

## Mise en service et retour arrière

Après autorisation, appliquer la migration incrémentale validée, déployer les fonctions et le frontend, puis activer la création de factures lorsque les contrôles sont verts. Surveiller les factures sans identifiant, les erreurs du callback, les décisions de fabrication et les écarts entre stocks et commandes.

En cas d’incident, désactiver la création de nouvelles factures via `QPAY_ENABLE_REAL_INVOICES`. Garder le callback, la consultation et la réconciliation des factures existantes en service. Revenir au frontend précédent si nécessaire. Conserver les paiements, les décisions et les mouvements de stock pour rapprocher les commandes avant toute réparation de données.
