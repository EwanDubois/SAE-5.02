-- =====================================================================
--  Schema de la base PMZ
--
--  Deux familles de tables, et la frontiere entre les deux est le
--  point le plus important du projet :
--
--  1. REFERENTIEL  (zone, equipe, pmz)
--     Decrit dans l'inventaire Ansible. Le role seed fait un upsert
--     dessus a chaque deploiement. Rien n'y est jamais supprime : un
--     objet retire de l'inventaire passe simplement actif = FALSE.
--
--  2. DONNEES METIER  (etat_pmz, ticket, historique, mail_archive)
--     Produites par les utilisateurs dans l'application. Ansible ne
--     les lit pas et ne les ecrit pas. Aucune tache du role seed ne
--     mentionne ces tables.
--
--  Consequence voulue : un PMZ declare en panne reste en panne apres
--  un second passage de deploy.yml.
-- =====================================================================

-- --- 1. REFERENTIEL ---------------------------------------------------

CREATE TABLE IF NOT EXISTS zone (
    code     TEXT PRIMARY KEY,
    libelle  TEXT    NOT NULL,
    commune  TEXT    NOT NULL,
    actif    BOOLEAN NOT NULL DEFAULT TRUE
);

CREATE TABLE IF NOT EXISTS equipe (
    nom        TEXT PRIMARY KEY,
    contact    TEXT    NOT NULL,
    zone_code  TEXT    NOT NULL REFERENCES zone (code),
    actif      BOOLEAN NOT NULL DEFAULT TRUE
);

CREATE TABLE IF NOT EXISTS pmz (
    identifiant  TEXT PRIMARY KEY,
    libelle      TEXT             NOT NULL,
    latitude     DOUBLE PRECISION NOT NULL,
    longitude    DOUBLE PRECISION NOT NULL,
    capacite     INTEGER          NOT NULL,
    locaux       INTEGER          NOT NULL,
    zone_code    TEXT             NOT NULL REFERENCES zone (code),
    actif        BOOLEAN          NOT NULL DEFAULT TRUE
);

-- --- 2. DONNEES METIER ------------------------------------------------

-- Un PMZ sans ligne ici est considere en service par l'API.
-- C'est ce qui permet au role seed de ne jamais ecrire dans cette table,
-- meme pour initialiser un PMZ qu'il vient de creer.
CREATE TABLE IF NOT EXISTS etat_pmz (
    pmz_id       TEXT PRIMARY KEY REFERENCES pmz (identifiant),
    etat         TEXT        NOT NULL CHECK (etat IN
                     ('en_service', 'en_panne', 'intervention', 'resolu')),
    type_panne   TEXT,
    modifie_le   TIMESTAMPTZ NOT NULL DEFAULT now(),
    modifie_par  TEXT        NOT NULL
);

CREATE TABLE IF NOT EXISTS ticket (
    reference        TEXT PRIMARY KEY,
    pmz_id           TEXT        NOT NULL REFERENCES pmz (identifiant),
    equipe_nom       TEXT        NOT NULL REFERENCES equipe (nom),
    type_panne       TEXT        NOT NULL,
    clients_coupes   INTEGER     NOT NULL,
    ouvert_le        TIMESTAMPTZ NOT NULL DEFAULT now(),
    ouvert_par       TEXT        NOT NULL,
    clos_le          TIMESTAMPTZ,
    statut           TEXT        NOT NULL DEFAULT 'ouvert'
);

CREATE TABLE IF NOT EXISTS historique (
    id            BIGSERIAL PRIMARY KEY,
    pmz_id        TEXT        NOT NULL REFERENCES pmz (identifiant),
    etat_avant    TEXT,
    etat_apres    TEXT        NOT NULL,
    auteur        TEXT        NOT NULL,
    horodatage    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS mail_archive (
    id               BIGSERIAL PRIMARY KEY,
    ticket_reference TEXT        NOT NULL REFERENCES ticket (reference),
    destinataire     TEXT        NOT NULL,
    objet            TEXT        NOT NULL,
    corps            TEXT        NOT NULL,   -- la version reellement envoyee
    envoye_le        TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Modeles de mail : techniquement du referentiel, mais modifiables
-- depuis l'application, donc traites comme du metier apres creation.
CREATE TABLE IF NOT EXISTS modele_mail (
    code    TEXT PRIMARY KEY,
    objet   TEXT NOT NULL,
    corps   TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_pmz_zone       ON pmz (zone_code);
CREATE INDEX IF NOT EXISTS idx_historique_pmz ON historique (pmz_id, horodatage DESC);
CREATE INDEX IF NOT EXISTS idx_ticket_pmz     ON ticket (pmz_id, ouvert_le DESC);

-- --- 3. SEQUENCE DES REFERENCES DE TICKETS ----------------------------
-- La reference etait deduite de count(*) sur la table ticket. Deux defauts :
-- une suppression faisait reutiliser un numero deja pris, et deux demandes
-- simultanees recevaient la meme reference. Une sequence garantit l'unicite
-- dans les deux cas.
--
-- Creee une seule fois, et calee sur l'existant pour ne pas entrer en
-- collision avec les tickets deja enregistres. Le troisieme argument de
-- setval a FALSE signifie : la prochaine valeur rendue sera celle-ci.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_class WHERE relname = 'ticket_reference_seq') THEN
    CREATE SEQUENCE ticket_reference_seq;
    PERFORM setval('ticket_reference_seq', (SELECT count(*) FROM ticket) + 1, FALSE);
  END IF;
END $$;


-- --- 4. MODELE DE MAIL PAR DEFAUT -------------------------------------
-- Cree s'il n'existe pas. DO NOTHING et non DO UPDATE : si quelqu'un
-- modifie le modele depuis l'application, un redeploiement ne l'ecrase pas.
INSERT INTO modele_mail (code, objet, corps) VALUES (
  'intervention',
  '[{reference}] Demande d''intervention - {pmz} - {commune}',
  'Bonjour,

Une panne vient d''etre declaree sur le point de mutualisation suivant.

  Reference PMZ    : {pmz}
  Libelle          : {libelle}
  Commune          : {commune}
  Zone             : {zone}
  Type de panne    : {type_panne}
  Locaux impactes  : {locaux}

Declaree par {auteur} le {horodatage}.
Reference du ticket : {reference}

Merci de prendre en charge l''intervention.

-- Message genere automatiquement par la supervision PMZ.'
) ON CONFLICT (code) DO NOTHING;
