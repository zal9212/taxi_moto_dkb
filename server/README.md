# Douka Moto Sync API

Backend FastAPI pour ajouter l'authentification et la synchronisation hors ligne
aux applications Flutter.

## Services

- API FastAPI sur le port `8000`
- PostgreSQL 16 pour les données synchronisées
- Redis 7 pour limiter les tentatives de connexion au PIN

## Compte et données

- Cette version est destinée à une seule personne : le compte est créé au
  premier démarrage depuis `ADMIN_PHONE` et `ADMIN_PASSWORD`. Ces variables
  initialisent le compte et ne remplacent pas les identifiants modifiés ensuite.
- Il n'existe volontairement aucune page ni endpoint d'inscription publique.
- La connexion utilise le numéro au format international (`+224...`) et le
  code PIN à 4 chiffres de l'application. Aucun SMS/OTP n'est envoyé.
- Le numéro de connexion peut être modifié dans « Compte et synchronisation »
  en fournissant le PIN actuel. Le nouveau numéro sert aux prochaines
  connexions; les sessions déjà autorisées restent actives.
- Chaque connexion crée une session d'appareil révocable. La page
  « Compte et synchronisation » affiche les appareils autorisés et permet de
  couper immédiatement la synchronisation d'un téléphone perdu.
- Le serveur conserve un snapshot SQLite chiffré en transit (HTTPS), pas les
  données sous plusieurs comptes. PostgreSQL doit être sauvegardé ou chiffré au
  repos selon les exigences de sécurité de votre hébergeur.
- SQLite reste la base de travail sur le téléphone. Les triggers SQLite
  détectent une écriture; l'application n'envoie le fichier qu'après une
  modification, et vérifie périodiquement si un autre téléphone a publié un
  snapshot plus récent.
- Le conflit est résolu au niveau du fichier complet : le snapshot le plus
  récent remplace l'ancien. Ce mécanisme convient à une utilisation séquentielle
  des téléphones, mais ne fusionne pas deux modifications hors ligne simultanées.

## Déploiement Coolify

1. Créer une application Docker Compose ou Dockerfile dans Coolify.
2. Définir les variables d'environnement à partir de `.env.example`.
3. Générer un secret JWT avec une commande équivalente à :
   `openssl rand -hex 32`
4. Définir `ADMIN_PHONE` et `ADMIN_PASSWORD` pour le compte unique.
   `ADMIN_PASSWORD` doit être exactement le code PIN à 4 chiffres utilisé
   pour verrouiller l'application sur le téléphone.
5. Pour PostgreSQL, utiliser dans Coolify un service PostgreSQL managé ou les
   variables du service Compose. Ne jamais exposer PostgreSQL sur Internet.
6. Ajouter le domaine HTTPS, puis pointer les applications Flutter vers
   `https://votre-domaine.example`.
7. Exécuter les migrations automatiquement au démarrage de l'API.

Les variables obligatoires sont `DATABASE_URL` et `JWT_SECRET`. `REDIS_URL`
reste disponible pour les protections anti-abus futures.
