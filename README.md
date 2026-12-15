# Supervision déclarative des PMZ — SAÉ 5.02

Déploiement automatisé par Ansible d'une application web de suivi de l'état des PMZ
(points de mutualisation de zone).

L'application est volontairement minimale. L'essentiel du travail porte sur
l'automatisation : déploiement depuis un inventaire, secrets dans Vault, accès en
HTTPS, et sauvegarde vers une seconde VM.

**Aucune donnée réelle d'Orange n'est utilisée.** Le référentiel (zones, PMZ, équipes
de dépannage) est entièrement fictif et décrit dans l'inventaire Ansible.

---

## 1. Environnement

### Machines virtuelles

| VM | Rôle | Adresse | Ressources |
| --- | --- | --- | --- |
| VM-ctrl | nœud de contrôle Ansible | 192.168.119.10 | 2 vCPU, 4 Go RAM |
| VM-app | application et conteneurs | 192.168.119.118 | 3 vCPU, 4 Go RAM |
| VM-backup | dépôt des sauvegardes | 192.168.119.218 | 2 vCPU, 4 Go RAM |

- Distribution : **Debian 13 (trixie)**, installation minimale sans environnement graphique.
- Hyperviseur : VirtualBox. Carte 1 en NAT pour l'accès Internet, carte 2 en réseau
  privé hôte pour les adresses fixes.
- **Le nœud de contrôle est une VM**, pas mon poste. Ansible, le dépôt et les clés
  vivent sur VM-ctrl ; mon poste Windows ne sert qu'à ouvrir des sessions SSH et le
  navigateur de démonstration. Déporter le nœud de contrôle évite de dépendre de la
  configuration de mon poste, et rend la plateforme reproductible ailleurs.
- VM-ctrl et VM-backup ont été obtenues par clonage, avec régénération de
  l'adresse IP, du nom d'hôte, du `machine-id` et des clés d'hôte SSH. Sans cela,
  deux machines partagent la même identité système et la même empreinte SSH.
- Les VM sont créées vierges à l'avance (Debian + SSH). Tout le reste est fait par
  `deploy.yml`.

### Images Docker

Les versions sont figées, aucune image en `latest`.

| Service | Image | Rôle |
| --- | --- | --- |
| `front` | `nginx:1.27-alpine` | reverse proxy, terminaison TLS, sert l'interface |
| `api` | `python:3.12-slim` | API REST, règles métier, envoi des demandes |
| `db` | `postgres:16.4-alpine` | référentiel et données métier |
| `mail` | `axllent/mailpit:v1.21` | serveur SMTP de test et boîte de réception |

Réseau Docker dédié : `172.20.0.0/24`. Seul le port 443 est publié sur VM-app.

---

## 2. L'application

L'interface est une page statique (HTML + **Leaflet**) servie par le conteneur `front`.
Elle est déposée par le rôle `app` et n'a pas de conteneur à elle. Elle interroge
l'API en `/api/`, que nginx relaie en interne vers `api:8000`.

L'API est écrite en **FastAPI** et expose cinq points d'entrée :

| Méthode | Chemin | Rôle |
| --- | --- | --- |
| `GET` | `/api/health` | sonde utilisée par le rôle `reverse_proxy` |
| `GET` | `/api/pmz` | liste des PMZ avec leur état courant |
| `POST` | `/api/pmz/{id}/etat` | changement d'état |
| `POST` | `/api/tickets` | ouverture d'une demande d'intervention |
| `GET` | `/api/historique/{id}` | les cinquante dernières transitions d'un PMZ |

Deux règles sont tenues côté serveur, pas côté navigateur :

**Les transitions d'état sont contrôlées.** Un dictionnaire de transitions autorisées
refuse les passages incohérents avec un code `409`. Un PMZ ne peut pas passer de
« résolu » à « en intervention » sans repasser par une panne.

**Le destinataire du mail n'est jamais choisi par le client.** Il est déduit en base :
le PMZ donne sa zone, la zone donne son équipe de dépannage, et c'est l'adresse de
cette équipe qui est utilisée. Si la zone n'a pas d'équipe active, la demande est
refusée plutôt qu'envoyée au hasard.

Le corps du mail est produit à partir d'un modèle stocké en base (`modele_mail`), avec
substitution des champs du PMZ. Ce qui est archivé dans `mail_archive`, c'est le
**message réellement envoyé**, pas le modèle : si quelqu'un modifie le modèle plus
tard, l'archive reste fidèle à ce qui est parti.

Périmètre assumé : pas d'authentification, pas d'alerte temps réel, pas d'indicateurs.
L'interface se rafraîchit toutes les quinze secondes.

**Limite connue** : Leaflet va chercher ses tuiles sur un serveur externe, ce qui
suppose un accès Internet depuis le navigateur de démonstration. Si l'accès est coupé,
la carte s'affiche vide — les marqueurs et les fiches, eux, continuent de fonctionner.
Piste : embarquer un fond de carte statique dans le volume, ce qui suffit pour une
zone fictive de quelques kilomètres carrés.

---

## 3. Rôle `seed` : idempotence et séparation des données

C'est le point le plus délicat du projet. Une seconde exécution de `deploy.yml` ne doit
créer aucun doublon ni écraser ce qui a été saisi dans l'application.

### Deux catégories de données

**Référentiel, géré par Ansible.** Décrit dans `inventory/group_vars/all/referentiel.yml`,
recréable à volonté — aujourd'hui cinq zones et quarante PMZ fictifs :

- `zone` — code, libellé, commune fictive
- `pmz` — identifiant, coordonnées, capacité, locaux raccordables, zone de rattachement
- `equipe` — nom, adresse de contact collective, zone couverte

**Données métier, jamais touchées par Ansible.** Produites par les utilisateurs :

- `etat_pmz` — état courant de chaque PMZ et sa date de changement
- `ticket` — demandes d'intervention
- `historique` — transitions d'état
- `mail_archive` — mails réellement envoyés

### Comportement

Le rôle `seed` fait un **upsert sur l'identifiant naturel** de chaque objet du
référentiel : il crée si absent, met à jour si présent, et ne supprime jamais.

```sql
INSERT INTO pmz (identifiant, libelle, latitude, longitude, capacite, locaux, zone_code)
VALUES (...)
ON CONFLICT (identifiant) DO UPDATE SET
  libelle = EXCLUDED.libelle,
  latitude = EXCLUDED.latitude,
  longitude = EXCLUDED.longitude,
  capacite = EXCLUDED.capacite,
  locaux = EXCLUDED.locaux,
  zone_code = EXCLUDED.zone_code;
```

Les tables `etat_pmz`, `ticket`, `historique` et `mail_archive` ne sont référencées dans
aucune tâche du rôle. Un PMZ déclaré en panne reste en panne après un redéploiement.

**Le mécanisme qui rend cela possible** : un PMZ sans ligne dans `etat_pmz` est
considéré « en service » par l'API. Le rôle `seed` n'a donc jamais besoin d'écrire
dans une table métier, même pour créer un PMZ.

Le modèle de mail par défaut est inséré en `ON CONFLICT DO NOTHING` et non
`DO UPDATE` : si un pilote le modifie depuis l'application, un redéploiement ne
l'écrase pas.

**Un piège que j'ai corrigé** : dans ma première version, l'état courant était une
colonne de la table `pmz`, donc l'upsert l'aurait écrasé à chaque passage. Je l'ai sorti
dans une table `etat_pmz` séparée. C'est ce qui rend la frontière nette entre les deux
catégories.

Une zone retirée de l'inventaire n'est pas supprimée en base, elle est marquée inactive.
Supprimer effacerait des tickets rattachés. C'est un choix assumé, au prix d'un
nettoyage manuel si le référentiel diverge beaucoup.

---

## 4. Accès à Mailpit

Mailpit écoute sur deux ports internes au réseau Docker : `1025` en SMTP pour l'API, et
`8025` pour son interface web. **Aucun des deux n'est publié sur l'interface réseau de
VM-app**, conformément à la règle « seul le 443 est ouvert ».

L'interface est servie par le reverse proxy sur **`https://192.168.119.118/mail/`**.
Mailpit reçoit `MP_WEBROOT: /mail` pour servir ses propres fichiers sous ce chemin, et
nginx relaie `location /mail/` vers `mail:8025` sur le réseau Docker.

Conséquence : consulter les mails ne demande ni tunnel SSH, ni port supplémentaire dans
le pare-feu. La règle ufw de VM-app reste `22` et `443`.

Le port `8025` est tout de même republié sur la seule boucle locale
(`127.0.0.1:8025`) : c'est un accès de secours depuis la VM elle-même, inaccessible
depuis le réseau.

---

## 5. Sauvegarde et restauration

### Mécanisme

`backup.yml` lance un `pg_dump -Fc` dans le conteneur `db`, **vérifie que l'archive
n'est pas vide**, puis la transfère vers VM-backup par SSH. Les archives de plus de
14 jours y sont supprimées.

`restore.yml` prend une archive en paramètre, la rapatrie depuis VM-backup, arrête
l'API, restaure la base avec `pg_restore --clean --if-exists`, puis redémarre l'API.

### Trois choix à expliquer

**La clé de transfert est générée sur VM-app**, pas sur le nœud de contrôle. Sa partie
privée ne quitte jamais la machine applicative ; seule la partie publique est déposée
sur VM-backup. La tâche porte un `creates:`, sinon une nouvelle clé serait générée à
chaque passage et la cible n'accepterait plus l'ancienne.

**La clé est restreinte** par `no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding`.
Si elle est compromise, elle permet de déposer des fichiers, pas d'ouvrir un terminal.

**Le flux va de VM-app vers VM-backup**, jamais l'inverse. Une cible de sauvegarde qui
tirerait les données devrait détenir un accès au serveur qu'elle protège — exactement
ce qu'on cherche à éviter.

### Scénario de recette

Joué et vérifié le 15 décembre :

1. **État connu** — PMZ en panne et demandes ouvertes, 13 tickets en base.
2. **Sauvegarde** — `backup.yml`. Archive de 16,3 Ko déposée sur VM-backup.
3. **Modification destructrice** — déclaration d'une panne sur `PMZ-E-004`, ticket
   `INT-00014` créé.
4. **Restauration** — `restore.yml` avec l'archive de l'étape 2.
5. **Contrôle** — `PMZ-E-004` de nouveau en service, `INT-00014` absent, compteurs
   revenus à 13 tickets et 13 mails archivés.

Sortie conservée dans `docs/preuves/restauration.log`.

**Ce que la restauration ne défait pas** : le message reste visible dans Mailpit. C'est
cohérent — Mailpit a son propre stockage, hors de PostgreSQL, et un mail envoyé est
envoyé. Ce qui revient en arrière, c'est la trace applicative (`mail_archive`), pas la
boîte de réception du destinataire. En production la messagerie serait un service tiers
avec sa propre rétention, hors du périmètre de ce mécanisme.

### Limites

**Les trois VM tournent sur le même poste physique.** Une panne de son disque emporte la
sauvegarde avec l'original. La séparation démontre le mécanisme, pas la résilience.
Piste : une cible hors du poste, partage réseau ou stockage objet.

**Le déclenchement n'est pas planifié.** `backup.yml` se lance à la main depuis le nœud
de contrôle. Une sauvegarde réellement quotidienne demanderait soit une tâche planifiée
sur le nœud de contrôle, soit un script déposé sur VM-app et appelé par `cron`. Le
mécanisme est en place, son automatisation ne l'est pas.

---

## 6. Preuves

Les sorties sont conservées dans `docs/preuves/`.

**Idempotence** — seconde exécution de `deploy.yml` sans rien changer :
`ok=38 changed=0 failed=0` sur VM-app. Toute tâche qui resterait en `changed` à la
seconde passe serait un défaut à corriger, pas un résultat acceptable.
Fichier : `docs/preuves/idempotence.log`.

**Reproductibilité** — `teardown.yml` puis `deploy.yml` reconstruisent l'ensemble sur
une machine déjà préparée, sans intervention manuelle.

**Ajout de PMZ par les seules variables** — la procédure :

1. relever le nombre de PMZ en base et capturer la carte
2. ajouter zones et PMZ dans `inventory/group_vars/all/referentiel.yml`
3. relancer `deploy.yml`
4. recharger la carte : les nouveaux PMZ apparaissent, et **les PMZ en panne le
   restent**

Aucune modification du code applicatif, aucun `psql` manuel, aucune action dans
l'interface. Le `git diff` entre les deux états ne porte que sur le fichier de
variables.

---

## 7. Arborescence

```
.
├── inventory/
│   ├── hosts.yml
│   └── group_vars/
│       ├── app.yml              # ports ouverts : 22, 443
│       ├── backup.yml           # ports ouverts : 22
│       └── all/
│           ├── referentiel.yml  # 5 zones, 40 PMZ, 5 équipes
│           └── vault.yml        # chiffré
├── roles/
│   ├── common/          # comptes, clés SSH, pare-feu
│   ├── docker/          # Docker Engine et Compose
│   ├── app/             # arborescence, Compose généré en Jinja2, secrets
│   ├── seed/            # schéma et peuplement du référentiel
│   ├── reverse_proxy/   # nginx, TLS, publication de /mail/
│   └── backup/          # compte de dépôt et clé autorisée sur VM-backup
├── playbooks/
│   ├── deploy.yml
│   ├── backup.yml
│   ├── restore.yml
│   └── teardown.yml
├── app/
│   ├── api/             # FastAPI, Dockerfile, requirements
│   └── web/             # page Leaflet
├── infra/               # scripts de création des VM (hors périmètre Ansible)
└── docs/
    └── preuves/
```

---

## 8. Déploiement

Depuis VM-ctrl, dans `~/SAE-5.02` :

```bash
# première fois
ansible-galaxy install -r requirements.yml

# déploiement complet (VM-app puis VM-backup)
ansible-playbook playbooks/deploy.yml --ask-vault-pass -K

# vérifier l'idempotence
ansible-playbook playbooks/deploy.yml --ask-vault-pass -K    # attendu : changed=0

# sauvegarde et restauration
ansible-playbook playbooks/backup.yml --ask-vault-pass -K
ansible-playbook playbooks/restore.yml -e archive=pmz-AAAAMMJJTHHMMSS.dump --ask-vault-pass -K
```

`-K` demande le mot de passe `sudo`, `--ask-vault-pass` la phrase de déchiffrement du
Vault. Les deux sont demandés dans cet ordre.

`teardown.yml` arrête et supprime les conteneurs et efface `/opt/pmz`, mais **conserve
le volume de données** par défaut : démanteler le service ne doit pas détruire les
tickets. Il faut passer `-e supprimer_volumes=true` pour repartir d'une base vierge.

---

## 9. Sécurité

- Aucun secret en clair dans le dépôt : mot de passe de la base, compte SMTP et clé de
  session sont dans `vault.yml`, chiffré avec Ansible Vault. Le fichier `.env` généré
  sur la VM est en `0600` et la tâche qui l'écrit porte `no_log: true`, pour que le
  mot de passe n'apparaisse pas dans la sortie d'Ansible.
- TLS sur le `front`, certificat auto-signé généré par le rôle `reverse_proxy`, clé
  privée en `0600`.
- Seul le port 443 est publié sur VM-app. Base, API et Mailpit ne sont joignables que
  depuis le réseau Docker ou la boucle locale. Le pare-feu `ufw` est configuré par le
  rôle `common` à partir d'une variable d'inventaire : `[22, 443]` sur VM-app,
  `[22]` sur VM-backup.
- SSH par clés uniquement, authentification par mot de passe désactivée. La clé
  publique est déposée **avant** la désactivation du mot de passe, et la configuration
  est validée par `sshd -t` avant rechargement : une erreur de syntaxe ne peut pas
  rendre la machine inaccessible.
- `/opt/pmz` et ses sous-répertoires sont en `0750`, propriété du compte de
  déploiement. **Seul `/opt/pmz/web` est en `0755`** : le worker nginx tourne sous un
  compte non privilégié (uid 101) dans son conteneur, et sans droit de traversée il
  renvoie `403`. La configuration, les secrets et le certificat restent inaccessibles.

**Pas d'authentification applicative**, c'est un choix de périmètre. L'application reste
donc accessible à quiconque atteint le 443 de VM-app. L'accès est maintenu limité au
réseau de laboratoire. Piste : une authentification HTTP de base au niveau de nginx
coûterait moins d'une heure et fermerait cette porte sans toucher à l'application.

---

## 10. Limites connues

| Limite | Conséquence | Piste |
| --- | --- | --- |
| Pas d'authentification | accès libre sur le réseau du labo | auth basique nginx |
| Tuiles cartographiques externes | fond de carte vide sans Internet | fond statique embarqué |
| Les trois VM sur le même disque | pas de résilience réelle | cible de sauvegarde externe |
| Sauvegarde non planifiée | lancement manuel | tâche `cron` sur VM-app |
| Mailpit hors du périmètre de sauvegarde | les mails ne sont pas restaurés | relais SMTP réel avec sa propre rétention |
| Certificat auto-signé | avertissement navigateur | hors périmètre, usage labo |
| Pas de tests automatisés au déploiement | régressions détectées à la main | pipeline CI |
