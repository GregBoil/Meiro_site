# Meiro QPay — point de reprise avant la répétition hébergée

## État de départ

- Dépôt `GregBoil/Meiro_site`, branche `feature/qpay-payment`. Conserver `main`, le projet Meiro de production et son catalogue intacts. Ne pas réinitialiser Meiro-Staging.
- Les quatre paiements réels de 100 MNT et l'expiration sans paiement ont été validés le 3 décembre 2026 à Oulan-Bator. Ils constituent les références bancaires. Ne pas lancer de transaction supplémentaire.
- Le parcours fabrication, la gestion des paiements tardifs et le conflit entre remboursement et acceptation ont été éprouvés sur Staging. Le statut, l'idempotence et les stocks sont couverts par les suites SQL. La validation de fabrication revérifie aussi la disponibilité de la fabrication lors de l'acceptation.

## Comparaison de schéma

L'export du 28 novembre est dans [la baseline SQL](../supabase/migrations/20261128023949_meiro_production_schema_baseline.sql). Les objets Auth et Storage associés sont dans [le complément Staging](../supabase/migrations/20261128102427_meiro_staging_auth_storage_policies.sql). Réutiliser ces deux sources séparément. Les migrations du carrousel et le renommage de référence de `main` (`3bb956c`) précèdent cet export. Le carrousel de l'export contient les nouvelles colonnes et les index introduits par ces migrations. Le corps de `admin_change_product_internal_reference` correspond à celui de la dernière migration sur `main`. Cela vérifie l'archive par rapport au code versionné.

L'API d'administration confirme que Meiro est actif sur PostgreSQL 17. Les tentatives SQL, la liste des tables et la liste des migrations de la base de production ont expiré, y compris sur une requête minimale. L'écart entre l'archive et le **schéma effectivement en service** reste donc inconnu. Ne pas figer la migration sur la foi de la seule archive.

Pour reprendre, exécuter [le relevé de schéma](../supabase/release/qpay-schema-preflight.sql) en **lecture seule** sur Meiro, lorsqu'un accès SQL répondra. Il relève colonnes, contraintes, index, RLS, politiques Storage, droits, signatures des RPC, triggers Auth et extensions. Les définitions susceptibles de contenir du texte sont comparées par empreinte quand c'est possible. Le relevé ne lit ni clients, ni produits, ni Vault, ni secrets. Comparer son résultat au même relevé sur la restauration de la baseline. Examiner chaque écart sur les objets visés par le candidat avant une répétition finale.

## Candidat et vérifications

Le [candidat SQL](../supabase/release/qpay-candidate.sql) est hors de `supabase/migrations/`. Il ne rejoue pas la baseline, ne configure pas de secrets ni de tâches planifiées et n'installe pas de paiement simulé. Il exclut la limite de 100 MNT, préserve le calcul serveur et exige un TOTP vérifié avant d'imposer le MFA. Son DDL est transactionnel, avec délais d'attente bornés en cas de verrou ou de requête longue.

La répétition automatisée avec PGlite restaure l'archive et des équivalents locaux des objets Auth et Storage gérés. Elle a vérifié la conservation du catalogue synthétique et des stocks, les droits, la facturation de 33 000 MNT et les trois suites SQL QPay. Le relevé de schéma a également répondu sur Meiro-Staging. Les 93 tests Node et le build React passent. La répétition locale ne couvre pas encore le comportement des services Supabase hébergés ni la dérive du schéma live.

## Sécurité et conditions avant gel

- Relevé Security Advisor de Staging. Cinq informations RLS portent sur des tables volontairement réservées au serveur. Dix-huit avertissements concernent des RPC destinés à des comptes authentifiés. Les RPC administratifs sont protégés par le rôle admin et le MFA côté serveur. Les vérifications précédentes ont confirmé l'absence de RPC privilégié anonyme et l'absence d'accès client direct aux tables QPay.
- Supabase signale la protection des mots de passe compromis inactive sur Staging. Ce réglage dépend du forfait. Le statut Auth réel de production n'a pas pu être contrôlé. Vérifier sur la cible les réglages de mot de passe, les redirections, l'enrôlement MFA et les accès Storage. Chercher les écarts de permissions à partir du relevé avant de figer le candidat.
- Le frontend de la branche est encore volontairement configuré pour Staging. La fonction de création exige encore `QPAY_TEST_USER_ID`. Préparer une configuration de release qui utilise les clés propres à sa cible, désactive totalement le parcours simulé et permet l'autorisation client réelle sans affaiblir le contrôle du propriétaire. Tester le build de release avec un endpoint isolé et la création de factures désactivée. Ne pas merger ni déployer vers la production.
- Tester le retour arrière sur la copie. Couper la création par `QPAY_ENABLE_REAL_INVOICES=false` et vérifier que le callback et la réconciliation des factures existantes continuent de fonctionner. Mesurer la durée des opérations DDL avec un volume synthétique représentatif.

## Faut-il un troisième projet Supabase ?

Un troisième **projet autonome** n'est pas nécessaire pour valider le SQL. Une pile Supabase locale complète permet aussi de répéter Auth, Storage, Vault, cron et les Edge Functions si le runtime est disponible. La pile complète n'est pas installée dans l'environnement utilisé aujourd'hui.

Si une validation **sur Supabase hébergé** est exigée, il faut un environnement séparé de Meiro et de Meiro-Staging pour rejouer la migration depuis la baseline. Une branche Supabase isolée, si le forfait et l'organisation le permettent, fournit cette séparation avec son instance et ses identifiants. Préférer un rattachement à Staging si cette option est retenue. Ne pas fusionner la branche d'essai, ne pas activer de déploiement automatique et ne pas recopier de données. La créer vide, puis restaurer l'archive et des fixtures. Un projet temporaire distinct est préférable si la fonctionnalité Branching est indisponible, si l'on veut isoler le cycle de vie et le déploiement, ou si la branche ne permet pas de rejouer le bon schéma de départ.

Critère de choix : pour des vérifications SQL et de configuration, poursuivre localement si une pile complète est disponible. Pour une répétition de bout en bout du service **hébergé**, choisir une branche séparée si le forfait l'autorise et qu'elle peut être alimentée uniquement par la baseline. Sinon choisir un projet temporaire. Vérifier disponibilité, quota et coûts avant toute création.

Documents Supabase : [développement local](https://supabase.com/docs/guides/local-development), [Branching](https://supabase.com/docs/guides/deployment/branching), [sécurité des mots de passe](https://supabase.com/docs/guides/auth/password-security).

## Ordre de reprise

1. Rétablir un accès en lecture seule aux métadonnées du schéma live et comparer avec la baseline.
2. Ajuster le candidat et préparer les réglages frontend et Edge Functions de release. Rejouer la suite locale.
3. Choisir puis autoriser explicitement la copie de répétition. Réutiliser l'archive, sans données de production, ni clé bancaire réelle.
4. Sur la copie, configurer les services hébergés, appliquer le candidat, exécuter les contrôles de sécurité et tester le retour arrière. Figer les migrations après ces vérifications.
5. Traiter une éventuelle mise en production dans une décision séparée.

**Point d'arrêt.** Aucun environnement Supabase créé ou réinitialisé. Aucune écriture en production, aucune modification du catalogue et aucun paiement réel supplémentaire.
