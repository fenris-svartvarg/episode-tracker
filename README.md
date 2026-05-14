# episode-tracker

Script de suivi automatique d'épisodes pour homelab.

Vérifie les épisodes manquants via Sonarr, tente de les télécharger depuis Hydracker, et notifie sur Discord si Zone-Téléchargement a du nouveau en fallback.

## Dépendances

- `curl`, `wget`, `jq`, `python3`
- Instance Sonarr fonctionnelle
- Compte Hydracker avec token API
- Webhook Discord

## Installation

```bash
git clone https://github.com/ton-user/episode-tracker.git /opt/scripts/episode-tracker
cd /opt/scripts/episode-tracker
cp .env.example .env
nano .env
chmod +x episode-tracker.sh
```

Ajouter au crontab :

```bash
# Vérification toutes les 2 heures
0 */2 * * * /opt/scripts/episode-tracker/episode-tracker.sh
```

## Configuration

Toute la config se fait dans `.env` (voir `.env.example`).

Le script crée automatiquement le cache (`episode-tracker.json`) et le log (`episode-tracker.log`) aux chemins définis dans `.env`.

## Watchlist

Édite `watchlist.json` pour ajouter ou modifier des séries :

```json
{
  "name": "Nom de la série",
  "hydracker_id": "12345",
  "sonarr_id": 4,
  "zt_url": "?p=serie&id=12345-nom-serie-saison1"
}
```

`sonarr_id` et `zt_url` acceptent `null` si non applicable.

Pour trouver l'ID Sonarr :

```bash
curl -s "http://localhost:8989/api/v3/series?apikey=TA_CLE" | jq '.[] | {id, title}'
```

## Notifications Discord

- Épisode téléchargé avec succès
- Lien trouvé sur Hydracker mais téléchargement échoué
- Nouvelle mise à jour détectée sur Zone-Téléchargement
