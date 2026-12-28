#!/usr/bin/env bash
# Vérifie l'hygiène des workflows d'un dépôt :
# - permissions explicites au niveau du workflow, jamais write-all ;
# - pas de pull_request_target ;
# - actions et workflows réutilisables épinglés par SHA complet.
set -euo pipefail

root="${1:-.}"
workflows_dir="$root/.github/workflows"

if [ ! -d "$workflows_dir" ]; then
  echo "Aucun répertoire .github/workflows dans $root"
  exit 0
fi

files=()
while IFS= read -r -d '' file; do
  files+=("$file")
done < <(find "$workflows_dir" -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) -print0 | sort -z)

if [ "${#files[@]}" -eq 0 ]; then
  echo "Aucun workflow à vérifier dans $workflows_dir"
  exit 0
fi

status=0
error() {
  echo "::error file=$1::$2"
  status=1
}

for file in "${files[@]}"; do
  rel="${file#"$root"/}"

  if ! grep -Eq '^permissions:' "$file"; then
    error "$rel" "bloc permissions explicite manquant au niveau du workflow (minimum : permissions: contents: read)"
  fi
  if grep -Eq 'permissions:[[:space:]]*write-all' "$file"; then
    error "$rel" "permissions: write-all interdit ; déclarer les permissions minimales"
  fi
  if grep -Eq '^[^#]*pull_request_target' "$file"; then
    error "$rel" "pull_request_target interdit (le workflow s'exécute avec le jeton du dépôt de base)"
  fi

  while IFS= read -r match; do
    line_no="${match%%:*}"
    rest="${match#*:}"
    rest="${rest%%#*}"
    value="${rest#*uses:}"
    value="${value//$'\r'/}"
    value="$(printf '%s' "$value" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/^"//; s/"$//; s/^'"'"'//; s/'"'"'$//')"

    if [ -z "$value" ]; then
      error "$rel:$line_no" "uses vide"
      continue
    fi
    if [[ "$value" == ./* || "$value" == \$/* ]]; then
      continue
    fi
    if [[ "$value" == docker://* ]]; then
      error "$rel:$line_no" "image docker:// non épinglée par digest : $value"
      continue
    fi
    if [[ ! "$value" =~ @[0-9a-f]{40}$ ]]; then
      error "$rel:$line_no" "action ou workflow réutilisable non épinglé par SHA complet (40 hex) : $value"
    fi
  done < <(grep -nE '^[[:space:]]*(-[[:space:]]+)?uses:' "$file" || true)
done

if [ "$status" -ne 0 ]; then
  echo "Hygiène des workflows : échec"
  exit 1
fi

echo "Hygiène des workflows : OK (${#files[@]} fichier(s))"
