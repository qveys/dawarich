#!/usr/bin/env bash
# Ouvre une PR quand Dawarich publie une nouvelle version stable.
# Met à jour docker/docker-compose.orgo.yml par fusion à 3 voies avec le compose d'upstream.
# Variables : UPSTREAM_URL, BASE_BRANCH (défaut master), DRY_RUN=1, DRY_RUN_OUT (dossier de sortie pour les tests).
# Codes de retour : 0 normal (y compris « à jour »), 1 erreur.
set -euo pipefail

UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/Freika/dawarich.git}"
BASE_BRANCH="${BASE_BRANCH:-master}"
DRY_RUN="${DRY_RUN:-0}"
DRY_RUN_OUT="${DRY_RUN_OUT:-}"
ORGO_FILE="docker/docker-compose.orgo.yml"
BASELINE_FILE="docker/upstream-compose.baseline.yml"
UPSTREAM_COMPOSE_PATH="docker/docker-compose.yml"
RELEASES_URL="https://github.com/Freika/dawarich/releases/tag"

log() { printf '[orgo-update] %s\n' "$*"; }
die() { printf '[orgo-update] ERREUR : %s\n' "$*" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

[ -f "$ORGO_FILE" ] || die "$ORGO_FILE introuvable (lancer depuis la racine du dépôt)"
[ -f "$BASELINE_FILE" ] || die "$BASELINE_FILE introuvable"

# a. Version actuelle
CURRENT="$(sed -n -E 's/^[[:space:]]*image:[[:space:]]*freikin\/dawarich:([0-9]+\.[0-9]+\.[0-9]+)[[:space:]]*$/\1/p' "$ORGO_FILE" | head -n1)"
[ -n "$CURRENT" ] || die "aucune ligne 'image: freikin/dawarich:X.Y.Z' dans $ORGO_FILE"
log "Version actuelle : $CURRENT"

# b. Dernier tag stable d'upstream
TAGS="$(git ls-remote --tags --refs "$UPSTREAM_URL")" || die "lecture des tags d'upstream impossible ($UPSTREAM_URL)"
LATEST_TAG="$(printf '%s\n' "$TAGS" | sed -n -E 's#^[0-9a-f]+[[:space:]]+refs/tags/(v?[0-9]+\.[0-9]+\.[0-9]+)$#\1#p' \
  | awk '{ v=$0; sub(/^v/,"",v); print v " " $0 }' | sort -V -k1,1 | tail -n1 | cut -d' ' -f2)"
[ -n "$LATEST_TAG" ] || die "aucun tag stable trouvé chez upstream"
NEW="${LATEST_TAG#v}"
log "Dernier tag stable d'upstream : $LATEST_TAG"

if [ "$NEW" = "$CURRENT" ] || [ "$(printf '%s\n%s\n' "$CURRENT" "$NEW" | sort -V | tail -n1)" = "$CURRENT" ]; then
  log "À jour (actuelle $CURRENT, upstream $NEW). Rien à faire."
  exit 0
fi

BRANCH="orgo/dawarich-$NEW"
TITLE="Dawarich $NEW disponible"

# c. Branche ou PR déjà existante
if [ -n "$(git ls-remote --heads origin "$BRANCH" 2>/dev/null)" ]; then
  log "La branche $BRANCH existe déjà. Rien à faire."
  exit 0
fi
if command -v gh >/dev/null 2>&1; then
  if OPEN="$(gh pr list --state open --search "\"$TITLE\" in:title" --json title,headRefName \
      --jq "[.[] | select(.title == \"$TITLE\" or .headRefName == \"$BRANCH\")] | length" 2>/dev/null)"; then
    if [ "${OPEN:-0}" -gt 0 ]; then
      log "Une PR ouverte « $TITLE » existe déjà. Rien à faire."
      exit 0
    fi
  elif [ "$DRY_RUN" = "1" ]; then
    log "Avertissement : lecture des PR impossible (gh), poursuite en DRY_RUN."
  else
    die "lecture des PR ouvertes impossible (gh)"
  fi
elif [ "$DRY_RUN" != "1" ]; then
  die "gh introuvable"
fi

# d. Compose d'upstream au nouveau tag, fusion à 3 voies
git fetch --quiet --depth=1 "$UPSTREAM_URL" "refs/tags/$LATEST_TAG" || die "fetch du tag $LATEST_TAG impossible"
git show "FETCH_HEAD:$UPSTREAM_COMPOSE_PATH" > "$TMP/upstream.new.yml" \
  || die "$UPSTREAM_COMPOSE_PATH absent au tag $LATEST_TAG"

cp "$ORGO_FILE" "$TMP/orgo.merged.yml"
CONFLICTS=0
git merge-file -p -L "orgo (cette PR)" -L "upstream $CURRENT" -L "upstream $NEW" "$ORGO_FILE" "$BASELINE_FILE" "$TMP/upstream.new.yml" > "$TMP/orgo.merged.yml" || CONFLICTS=$?
if [ "$CONFLICTS" -gt 100 ]; then
  die "git merge-file a échoué (code $CONFLICTS)"
fi
if [ "$CONFLICTS" -gt 0 ]; then
  LABEL="conflit-compose"
  MERGE_STATE="**$CONFLICTS conflit(s) à résoudre** dans \`$ORGO_FILE\` (marqueurs \`<<<<<<<\` / \`>>>>>>>\` laissés dans le fichier). Résoudre avant de merger."
else
  LABEL="mise-a-jour"
  MERGE_STATE="Fusion propre : aucun conflit."
fi
log "Fusion : $CONFLICTS conflit(s), libellé $LABEL"

# e. Image, commentaire de version, baseline
awk -v new="$NEW" '
  !done && /^[[:space:]]*image:[[:space:]]*freikin\/dawarich:/ {
    sub(/freikin\/dawarich:[^[:space:]]+/, "freikin/dawarich:" new); done=1
  }
  /^# Version de base upstream Dawarich : / { sub(/: .*/, ": " new); hdr=1 }
  { print }
  END { if (!done) exit 2; if (!hdr) exit 3 }
' "$TMP/orgo.merged.yml" > "$TMP/orgo.final.yml" \
  || die "mise à jour de l'image ou du commentaire de version impossible (ligne absente après fusion)"
cp "$TMP/upstream.new.yml" "$TMP/baseline.final.yml"

# Corps de la PR
diff -u "$BASELINE_FILE" "$TMP/upstream.new.yml" > "$TMP/upstream.diff" || true
if [ -s "$TMP/upstream.diff" ]; then
  TOTAL="$(wc -l < "$TMP/upstream.diff" | tr -d ' ')"
  DIFF_TXT="$(head -n 60 "$TMP/upstream.diff")"
  if [ "$TOTAL" -gt 60 ]; then
    DIFF_TXT="$DIFF_TXT"$'\n'"... (extrait : 60 lignes sur $TOTAL)"
  fi
else
  DIFF_TXT="(aucun changement du compose d'upstream entre $CURRENT et $NEW)"
fi
{
  cat <<BODY
## Dawarich $NEW disponible

- Ancienne version : \`$CURRENT\`
- Nouvelle version : \`$NEW\`
- Notes de version : $RELEASES_URL/$LATEST_TAG

### Diff du compose d'upstream ($CURRENT vers $NEW)

\`\`\`diff
$DIFF_TXT
\`\`\`

### État de la fusion

$MERGE_STATE

### Avant de merger

> **Attention** : la migration de schéma de Dawarich est irréversible sans restauration de la base. Faire une sauvegarde \`pg_dump\` avant le déploiement.

- [ ] Sauvegarde \`pg_dump\` faite
- [ ] Notes de version lues
- [ ] Merger la PR
- [ ] ORGO : Déployer
- Retour arrière : repasser l'ancien numéro d'image (\`$CURRENT\`) ; si la migration a tourné, restaurer la base.
BODY
} > "$TMP/body.md"

if [ -n "$DRY_RUN_OUT" ]; then
  mkdir -p "$DRY_RUN_OUT"
  cp "$TMP/orgo.final.yml" "$DRY_RUN_OUT/docker-compose.orgo.yml"
  cp "$TMP/baseline.final.yml" "$DRY_RUN_OUT/upstream-compose.baseline.yml"
  cp "$TMP/body.md" "$DRY_RUN_OUT/body.md"
  printf '%s\n' "$LABEL" > "$DRY_RUN_OUT/label"
fi

if [ "$DRY_RUN" = "1" ]; then
  log "DRY_RUN : aucune branche, aucun push, aucune PR."
  log "Créerait la branche $BRANCH depuis $BASE_BRANCH, commit « chore(orgo): Dawarich $NEW »"
  log "Créerait la PR « $TITLE » (libellé $LABEL)"
  exit 0
fi

# f. Branche, commit, push, PR
git checkout --quiet -b "$BRANCH" "$BASE_BRANCH" || die "création de la branche $BRANCH impossible"
cp "$TMP/orgo.final.yml" "$ORGO_FILE"
cp "$TMP/baseline.final.yml" "$BASELINE_FILE"
git add "$ORGO_FILE" "$BASELINE_FILE"
git commit --quiet -m "chore(orgo): Dawarich $NEW" || die "commit impossible"
git push --quiet origin "$BRANCH" || die "push de $BRANCH impossible"

gh label create "$LABEL" --force >/dev/null 2>&1 || log "Avertissement : libellé $LABEL non créé (déjà présent ou droit manquant)."
gh pr create --base "$BASE_BRANCH" --head "$BRANCH" --title "$TITLE" --body-file "$TMP/body.md" --label "$LABEL" \
  || die "création de la PR impossible"
log "PR créée pour $NEW."
