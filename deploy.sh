#!/usr/bin/env bash
# =============================================================================
# deploy.sh — Déploie la dernière version de la branche main sur le VPS.
#
# Usage (sur le VPS, depuis n'importe quel dossier) :
#   ~/apps/Based-repo-for-deploiement-on-vps/deploy.sh
#
# Ce que fait le script :
#   1. Vérifie les prérequis (.env présent, aucun changement local, bonne branche)
#   2. Met à jour le code depuis origin/main (fast-forward uniquement)
#   3. Reconstruit les images AVANT de toucher aux conteneurs en service
#   4. Redémarre uniquement les conteneurs de ce projet
#   5. Recrée le Nginx du conteneur si default.conf a changé
#   6. Vérifie que l'API répond ; sinon revient à la version précédente
#   7. Supprime les images orphelines (jamais les volumes)
#
# Idempotent : le lancer deux fois de suite donne le même résultat.
# =============================================================================

# Tout le script est dans main() : bash lit la fonction en entier avant de
# l'exécuter, donc un git pull qui modifie ce fichier ne casse pas
# l'exécution en cours.
main() {
  set -euo pipefail

  # --- Configuration --------------------------------------------------------
  local branch="${DEPLOY_BRANCH:-main}"
  local base_url="${DEPLOY_BASE_URL:-http://127.0.0.1:7700}"
  local health_retries="${DEPLOY_HEALTH_RETRIES:-30}"   # x 2 s = 60 s max

  # --- Se placer dans le dossier du projet, d'où que l'on lance le script ---
  local script_path
  script_path="$(readlink -f "${BASH_SOURCE[0]}")"
  cd "$(dirname "$script_path")"

  # --- Verrou : un seul déploiement à la fois sur le serveur ---------------
  if [[ -z "${DEPLOY_REEXEC:-}" ]]; then
    exec 9>"/tmp/deploy-$(basename "$PWD").lock"
    flock -n 9 || fail "un autre déploiement est déjà en cours."
  fi

  log "Déploiement dans $PWD (branche $branch)"

  # --- 1. Prérequis ---------------------------------------------------------
  [[ -f .env ]] || fail ".env introuvable dans $PWD. Copie .env.example vers .env et renseigne des secrets forts."

  local current_branch
  current_branch="$(git rev-parse --abbrev-ref HEAD)"
  [[ "$current_branch" == "$branch" ]] \
    || fail "le dépôt est sur la branche '$current_branch' au lieu de '$branch'."

  # Refuser d'écraser du travail local (les changements de droits sont ignorés)
  if ! git -c core.fileMode=false diff --quiet \
     || ! git -c core.fileMode=false diff --cached --quiet; then
    git status --short
    fail "modifications locales non commitées sur le serveur : rien n'a été écrasé, déploiement annulé."
  fi

  # --- 2. Mise à jour du code ----------------------------------------------
  # PREV = version en service avant ce déploiement (transmise en cas de relance)
  local prev="${DEPLOY_PREV:-$(git rev-parse HEAD)}"

  if [[ -z "${DEPLOY_REEXEC:-}" ]]; then
    git fetch --prune origin "$branch"
    git merge --ff-only "origin/$branch" \
      || fail "l'historique local a divergé de origin/$branch : intervention manuelle requise."

    # Si deploy.sh vient de changer, relancer la NOUVELLE version du script
    if ! git diff --quiet "$prev" HEAD -- deploy.sh; then
      log "deploy.sh a été mis à jour : relance avec la nouvelle version"
      exec env DEPLOY_REEXEC=1 DEPLOY_PREV="$prev" bash "$script_path" "$@"
    fi
  fi

  local new
  new="$(git rev-parse HEAD)"
  if [[ "$prev" == "$new" ]]; then
    log "Code déjà à jour ($(git rev-parse --short HEAD))"
  else
    log "Mise à jour $(git rev-parse --short "$prev") -> $(git rev-parse --short "$new")"
    git --no-pager log --oneline "$prev..$new"
  fi

  # --- 3. Build AVANT de toucher aux conteneurs en service ------------------
  # Si le build échoue, l'ancienne version continue de tourner.
  log "Construction des images"
  if ! docker compose build; then
    rollback_code "$prev" "$new"
    fail "échec du build : l'ancienne version est toujours en service."
  fi

  # --- 4. Redémarrage des seuls conteneurs de ce projet ---------------------
  # Pas de 'down' : pas de coupure inutile, et surtout jamais 'down -v'
  # (qui supprimerait le volume pgdata, donc la base de données).
  log "Démarrage des conteneurs"
  docker compose up -d --remove-orphans

  # --- 5. default.conf est monté en volume : Docker ne voit pas ses changements
  if [[ "$prev" != "$new" ]] && ! git diff --quiet "$prev" "$new" -- default.conf; then
    log "default.conf modifié : recréation du conteneur nginx"
    docker compose up -d --no-deps --force-recreate nginx
  fi

  # --- 6. Vérification de santé ---------------------------------------------
  if ! healthcheck "$base_url" "$health_retries"; then
    dump_logs
    if [[ "$prev" != "$new" ]]; then
      log "Retour à la version précédente $(git rev-parse --short "$prev")"
      rollback_code "$prev" "$new"
      docker compose up -d --build --remove-orphans
      docker compose up -d --no-deps --force-recreate nginx
      if healthcheck "$base_url" "$health_retries"; then
        log "Version précédente restaurée et fonctionnelle."
      else
        dump_logs
        log "ATTENTION : la version précédente ne répond pas non plus."
      fi
    fi
    fail "l'application ne répond pas après le déploiement de $(git rev-parse --short "$new")."
  fi

  # --- 7. Nettoyage (images orphelines uniquement, jamais les volumes) ------
  docker image prune -f >/dev/null
  log "Déploiement réussi : $(git rev-parse --short HEAD) est en service."
}

# --- Fonctions utilitaires -------------------------------------------------

log()  { printf '[deploy %s] %s\n' "$(date '+%F %T')" "$*"; }
fail() { printf '[deploy %s] ERREUR : %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

# Remet le code dans l'état de la version précédente (le dépôt est propre :
# vérifié au début du script ; .env n'est pas suivi par Git et reste intact).
rollback_code() {
  local prev="$1" new="$2"
  if [[ "$prev" != "$new" ]]; then
    git reset --hard --quiet "$prev"
  fi
}

# L'API doit répondre sur /auth (health check) et /categories (accès à la base).
healthcheck() {
  local base_url="$1" retries="$2" i
  log "Vérification de santé sur $base_url"
  for ((i = 1; i <= retries; i++)); do
    if curl -fsS -o /dev/null --max-time 5 "$base_url/auth" \
       && curl -fsS -o /dev/null --max-time 5 "$base_url/categories"; then
      log "L'API répond (tentative $i/$retries)"
      return 0
    fi
    sleep 2
  done
  return 1
}

dump_logs() {
  echo "----- docker compose ps -----" >&2
  docker compose ps >&2 || true
  echo "----- 50 dernières lignes de logs (api, nginx) -----" >&2
  docker compose logs --tail 50 api nginx >&2 || true
}

main "$@"
