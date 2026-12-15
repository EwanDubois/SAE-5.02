"""API de supervision des PMZ.

Endpoints metier :
  GET  /api/pmz                  liste des PMZ avec leur etat courant
  POST /api/pmz/{id}/etat        declare un changement d'etat
  POST /api/tickets              ouvre un ticket et envoie la demande d'intervention
  GET  /api/historique/{id}      les cinquante dernieres transitions d'un PMZ

La regle metier centrale du projet est la deduction du destinataire :
le ticket part a l'equipe de depannage de la zone du PMZ, jamais a une
adresse saisie a la main.
"""

import os
import smtplib
from datetime import datetime, timezone
from email.message import EmailMessage

import psycopg2
import psycopg2.extras
from fastapi import FastAPI, HTTPException
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

app = FastAPI(title="Supervision PMZ", docs_url="/api/docs")

ETATS = ("en_service", "en_panne", "intervention", "resolu")

# Transitions autorisees. Une transition absente de ce tableau est refusee
# cote serveur, pas seulement masquee dans l'interface.
TRANSITIONS = {
    "en_service": {"en_panne"},
    "en_panne": {"intervention", "en_service"},
    "intervention": {"resolu"},
    "resolu": {"en_service", "en_panne"},
}


def connexion():
    return psycopg2.connect(
        host=os.environ.get("PMZ_DB_HOST", "db"),
        port=int(os.environ.get("PMZ_DB_PORT", "5432")),
        dbname=os.environ["PMZ_DB_NAME"],
        user=os.environ["PMZ_DB_USER"],
        password=os.environ["PMZ_DB_PASSWORD"],
        cursor_factory=psycopg2.extras.RealDictCursor,
    )


class ChangementEtat(BaseModel):
    etat: str
    auteur: str
    type_panne: str | None = None


class DemandeTicket(BaseModel):
    pmz_id: str
    type_panne: str
    auteur: str
    corps: str | None = None   # corps modifie par l'utilisateur avant envoi


@app.get("/api/health")
def health():
    try:
        with connexion() as cx, cx.cursor() as cur:
            cur.execute("SELECT 1 AS ok")
            cur.fetchone()
        return {"statut": "ok"}
    except Exception as e:
        raise HTTPException(status_code=503, detail=f"base injoignable : {e}")


@app.get("/api/pmz")
def liste_pmz():
    """Un PMZ sans ligne dans etat_pmz est considere en service.

    C'est ce qui permet au role Ansible seed de ne jamais ecrire dans une
    table metier, meme pour initialiser un PMZ qu'il vient de creer.
    """
    requete = """
        SELECT p.identifiant, p.libelle, p.latitude, p.longitude,
               p.capacite, p.locaux, p.zone_code,
               z.libelle AS zone_libelle, z.commune,
               COALESCE(e.etat, 'en_service') AS etat,
               e.type_panne, e.modifie_le, e.modifie_par,
               eq.nom AS equipe_nom, eq.contact AS equipe_contact
          FROM pmz p
          JOIN zone z        ON z.code = p.zone_code
          LEFT JOIN etat_pmz e ON e.pmz_id = p.identifiant
          LEFT JOIN equipe eq  ON eq.zone_code = p.zone_code AND eq.actif
         WHERE p.actif
         ORDER BY p.identifiant
    """
    with connexion() as cx, cx.cursor() as cur:
        cur.execute(requete)
        return cur.fetchall()


@app.post("/api/pmz/{identifiant}/etat")
def changer_etat(identifiant: str, demande: ChangementEtat):
    if demande.etat not in ETATS:
        raise HTTPException(status_code=400, detail=f"etat inconnu : {demande.etat}")

    with connexion() as cx, cx.cursor() as cur:
        cur.execute("SELECT 1 FROM pmz WHERE identifiant = %s AND actif", (identifiant,))
        if cur.fetchone() is None:
            raise HTTPException(status_code=404, detail="PMZ inconnu")

        cur.execute("SELECT etat FROM etat_pmz WHERE pmz_id = %s", (identifiant,))
        ligne = cur.fetchone()
        avant = ligne["etat"] if ligne else "en_service"

        if demande.etat not in TRANSITIONS.get(avant, set()):
            raise HTTPException(
                status_code=409,
                detail=f"transition refusee : {avant} vers {demande.etat}",
            )

        cur.execute(
            """INSERT INTO etat_pmz (pmz_id, etat, type_panne, modifie_le, modifie_par)
               VALUES (%s, %s, %s, now(), %s)
               ON CONFLICT (pmz_id) DO UPDATE
                 SET etat = EXCLUDED.etat,
                     type_panne = EXCLUDED.type_panne,
                     modifie_le = now(),
                     modifie_par = EXCLUDED.modifie_par""",
            (identifiant, demande.etat, demande.type_panne, demande.auteur),
        )
        cur.execute(
            """INSERT INTO historique (pmz_id, etat_avant, etat_apres, auteur)
               VALUES (%s, %s, %s, %s)""",
            (identifiant, avant, demande.etat, demande.auteur),
        )
        cx.commit()

    return {"pmz": identifiant, "avant": avant, "apres": demande.etat}


def _rendre_modele(modele: dict, pmz: dict, type_panne: str, auteur: str, reference: str) -> tuple[str, str]:
    valeurs = {
        "pmz": pmz["identifiant"],
        "libelle": pmz["libelle"],
        "commune": pmz["commune"],
        "zone": pmz["zone_libelle"],
        "locaux": str(pmz["locaux"]),
        "type_panne": type_panne,
        "auteur": auteur,
        "reference": reference,
        "horodatage": datetime.now(timezone.utc).astimezone().strftime("%d/%m/%Y %H:%M"),
    }
    objet, corps = modele["objet"], modele["corps"]
    for cle, valeur in valeurs.items():
        objet = objet.replace("{" + cle + "}", valeur)
        corps = corps.replace("{" + cle + "}", valeur)
    return objet, corps


@app.post("/api/tickets")
def ouvrir_ticket(demande: DemandeTicket):
    with connexion() as cx, cx.cursor() as cur:
        cur.execute(
            """SELECT p.identifiant, p.libelle, p.locaux, p.zone_code,
                      z.libelle AS zone_libelle, z.commune,
                      eq.nom AS equipe_nom, eq.contact AS equipe_contact
                 FROM pmz p
                 JOIN zone z        ON z.code = p.zone_code
                 LEFT JOIN equipe eq ON eq.zone_code = p.zone_code AND eq.actif
                WHERE p.identifiant = %s AND p.actif""",
            (demande.pmz_id,),
        )
        pmz = cur.fetchone()
        if pmz is None:
            raise HTTPException(status_code=404, detail="PMZ inconnu")

        # La regle metier : destinataire = equipe de la zone du PMZ.
        if not pmz["equipe_contact"]:
            raise HTTPException(
                status_code=409,
                detail=f"aucune equipe active pour la zone {pmz['zone_code']}",
            )

        cur.execute("SELECT * FROM modele_mail WHERE code = 'intervention'")
        modele = cur.fetchone()
        if modele is None:
            raise HTTPException(status_code=500, detail="modele de mail absent")

        # Une sequence, pas un count : elle peut laisser des trous si une
        # insertion echoue, mais elle ne rend jamais deux fois le meme
        # numero, meme apres une suppression ou en acces concurrent.
        cur.execute("SELECT nextval('ticket_reference_seq') AS n")
        reference = "INT-{:05d}".format(cur.fetchone()["n"])

        objet, corps = _rendre_modele(modele, pmz, demande.type_panne, demande.auteur, reference)
        if demande.corps:                      # l'utilisateur a modifie le corps
            corps = demande.corps

        message = EmailMessage()
        message["From"] = os.environ.get("PMZ_SMTP_FROM", "supervision-pmz@example.com")
        message["To"] = pmz["equipe_contact"]
        message["Subject"] = objet
        message.set_content(corps)

        with smtplib.SMTP(os.environ.get("PMZ_SMTP_HOST", "mail"),
                          int(os.environ.get("PMZ_SMTP_PORT", "1025"))) as smtp:
            smtp.send_message(message)

        cur.execute(
            """INSERT INTO ticket (reference, pmz_id, equipe_nom, type_panne,
                                   clients_coupes, ouvert_par)
               VALUES (%s, %s, %s, %s, %s, %s)""",
            (reference, pmz["identifiant"], pmz["equipe_nom"],
             demande.type_panne, pmz["locaux"], demande.auteur),
        )
        # On archive le mail REELLEMENT envoye, pas le modele.
        cur.execute(
            """INSERT INTO mail_archive (ticket_reference, destinataire, objet, corps)
               VALUES (%s, %s, %s, %s)""",
            (reference, pmz["equipe_contact"], objet, corps),
        )
        cx.commit()

    return {"reference": reference, "destinataire": pmz["equipe_contact"], "objet": objet}


@app.get("/api/historique/{identifiant}")
def historique(identifiant: str):
    with connexion() as cx, cx.cursor() as cur:
        cur.execute(
            """SELECT etat_avant, etat_apres, auteur, horodatage
                 FROM historique WHERE pmz_id = %s
                ORDER BY horodatage DESC LIMIT 50""",
            (identifiant,),
        )
        return cur.fetchall()
