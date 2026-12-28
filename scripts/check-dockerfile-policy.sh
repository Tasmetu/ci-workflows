#!/usr/bin/env bash
# Applique la politique Docker d'un dépôt à une image déjà construite :
# .dockerignore, Hadolint, base non flottante, USER numérique non-root,
# absence de caches de gestionnaires de paquets, budget de taille, smoke
# runtime en root FS lecture seule et sans réseau, tests optionnels.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-policy.sh"

repo_root=""
policy_rel=""
dockerfile_rel=""
context_rel="."
image=""
hadolint_bin=""
test_command=""

usage() {
  cat >&2 <<'EOF'
usage: check-dockerfile-policy.sh --repo-root DIR --policy FILE --dockerfile FILE --image TAG
       [--context REL] [--hadolint FILE] [--test-command CMD]
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo-root) repo_root="${2:-}"; shift 2 ;;
    --policy) policy_rel="${2:-}"; shift 2 ;;
    --dockerfile) dockerfile_rel="${2:-}"; shift 2 ;;
    --context) context_rel="${2:-}"; shift 2 ;;
    --image) image="${2:-}"; shift 2 ;;
    --hadolint) hadolint_bin="${2:-}"; shift 2 ;;
    --test-command) test_command="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "argument inconnu : $1" >&2; usage; exit 2 ;;
  esac
done

for required in repo_root policy_rel dockerfile_rel image; do
  if [ -z "${!required}" ]; then
    echo "argument requis manquant : $required" >&2
    usage
    exit 2
  fi
done

repo_root="$(cd "$repo_root" && pwd)"
resolve_path() {
  case "$1" in
    /*) realpath -m "$1" ;;
    *) realpath -m "$repo_root/$1" ;;
  esac
}
policy_file="$(resolve_path "$policy_rel")"
dockerfile_path="$(resolve_path "$dockerfile_rel")"
context_path="$(resolve_path "$context_rel")"

errors=0
pass() { echo "✓ $*"; }
fail() { echo "::error::$*"; errors=$((errors + 1)); }
summary() {
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"
  fi
}

measure_image_bytes() {
  local img="$1" cid size
  cid="$(docker create "$img")" || return 1
  if ! size="$(docker export "$cid" | wc -c)"; then
    docker rm -f "$cid" >/dev/null 2>&1 || true
    return 1
  fi
  docker rm -f "$cid" >/dev/null 2>&1 || true
  printf '%s' "${size//[[:space:]]/}"
}

if [ ! -f "$policy_file" ]; then
  echo "::error::politique Docker introuvable : $policy_file" >&2
  exit 1
fi

max_size_mib="$(policy_get "$policy_file" max_size_mib)"
hadolint_ignore="$(policy_get "$policy_file" hadolint_ignore)"
smoke_command="$(policy_get "$policy_file" smoke_command)"
smoke_tmpfs="$(policy_get "$policy_file" smoke_tmpfs)"
forbidden_paths="$(policy_get "$policy_file" forbidden_paths)"
test_network="$(policy_get "$policy_file" test_network)"
test_network="${test_network:-none}"

if [[ ! "$max_size_mib" =~ ^[0-9]+$ ]] || [ "$max_size_mib" -le 0 ]; then
  fail "max_size_mib doit être un entier positif dans $policy_rel (reçu : '$max_size_mib')"
fi

# .dockerignore
if [ ! -f "$context_path/.dockerignore" ]; then
  fail ".dockerignore absent du contexte de build ($context_rel)"
elif ! grep -Eq '^[[:space:]]*[^#[:space:]]' "$context_path/.dockerignore"; then
  fail ".dockerignore vide ou sans règle utile dans $context_rel"
else
  pass ".dockerignore présent et non vide"
fi

# Dockerfile
if [ ! -f "$dockerfile_path" ]; then
  fail "Dockerfile introuvable : $dockerfile_rel"
else
  # Hadolint
  if [ -n "$hadolint_bin" ] && [ -x "$hadolint_bin" ]; then
    hadolint_args=(--failure-threshold warning --no-color)
    hadolint_ignore="${hadolint_ignore//,/ }"
    for rule in $hadolint_ignore; do
      hadolint_args+=(--ignore "$rule")
    done
    if "$hadolint_bin" "${hadolint_args[@]}" "$dockerfile_path"; then
      pass "Hadolint"
    else
      fail "Hadolint a signalé des erreurs ou avertissements non ignorés"
    fi
  else
    echo "::warning::Hadolint non fourni ; lint Dockerfile ignoré"
  fi

  # FROM : images finales/intermédiaires, tags flottants
  declare -A stage_aliases=()
  while IFS= read -r line; do
    line="$(printf '%s' "$line" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+#.*$//')"
    read -r -a parts <<< "$line"
    idx=1
    while [ "${parts[$idx]:-}" != "" ] && [[ "${parts[$idx]}" == --* ]]; do
      idx=$((idx + 1))
    done
    ref="${parts[$idx]:-}"
    [ -z "$ref" ] && continue
    next="${parts[$((idx + 1))]:-}"
    alias="${parts[$((idx + 2))]:-}"
    if [[ "${next,,}" == "as" && -n "$alias" ]]; then
      stage_aliases["${alias,,}"]=1
    fi
    lower_ref="${ref,,}"
    if [ "$lower_ref" = "scratch" ] || [ -n "${stage_aliases[$lower_ref]:-}" ]; then
      continue
    fi
    ref_no_digest="${ref%%@*}"
    last_segment="${ref_no_digest##*/}"
    tag=""
    if [[ "$last_segment" == *:* ]]; then
      tag="${last_segment##*:}"
    fi
    if [[ "$ref" == *@sha256:* ]]; then
      if [ "$tag" = "latest" ]; then
        fail "image de base épinglée sur :latest ($ref)"
      fi
    elif [ -z "$tag" ] || [ "$tag" = "latest" ]; then
      fail "image de base sans tag précis ou sur :latest ($ref)"
    fi
  done < <(grep -iE '^[[:space:]]*FROM[[:space:]]+' "$dockerfile_path" || true)
  pass "images de base contrôlées"

  # USER de la dernière stage
  final_stage="$(awk '
    /^[[:space:]]*#/ { next }
    toupper($1) == "FROM" { stage++; content = "" }
    { if (stage > 0) content = content $0 "\n" }
    END { printf "%s", content }
  ' "$dockerfile_path")"
  last_user="$(printf '%s\n' "$final_stage" | grep -iE '^[[:space:]]*USER[[:space:]]+' | tail -n 1 | sed -E 's/^[[:space:]]*[Uu][Ss][Ee][Rr][[:space:]]+//; s/[[:space:]]+#.*$//' || true)"
  last_user="${last_user//$'\r'/}"
  last_user="$(printf '%s' "$last_user" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  if [ -z "$last_user" ]; then
    fail "aucune instruction USER dans la stage finale (utilisateur non-root numérique requis)"
  elif [[ ! "$last_user" =~ ^[0-9]+(:[0-9]+)?$ ]]; then
    fail "USER final non numérique : '$last_user' (attendu : uid ou uid:gid, hors 0)"
  elif [ "${last_user%%:*}" = "0" ]; then
    fail "USER final est root : '$last_user'"
  else
    pass "USER final numérique non-root ($last_user)"
  fi
fi

# Caractéristiques de l'image construite
if ! docker image inspect "$image" >/dev/null 2>&1; then
  fail "image introuvable : $image"
else
  config_user="$(docker image inspect --format '{{.Config.User}}' "$image")"
  config_user="${config_user//$'\r'/}"
  if [[ ! "$config_user" =~ ^[0-9]+(:[0-9]+)?$ ]]; then
    fail "Config.User de l'image doit être numérique (reçu : '$config_user')"
  elif [ "${config_user%%:*}" = "0" ]; then
    fail "Config.User de l'image est root (reçu : '$config_user')"
  else
    pass "Config.User de l'image ($config_user)"
  fi

  # Caches de gestionnaires de paquets dans l'image finale
  # shellcheck disable=SC2016
  cache_check='set -eu
bad=""
if [ -d /var/lib/apt/lists ] && [ -n "$(find /var/lib/apt/lists -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then bad="$bad /var/lib/apt/lists"; fi
if [ -d /var/cache/apt/archives ] && [ -n "$(find /var/cache/apt/archives -mindepth 1 -maxdepth 1 -name "*.deb" -print -quit 2>/dev/null)" ]; then bad="$bad /var/cache/apt/archives"; fi
if [ -d /var/cache/apk ] && [ -n "$(find /var/cache/apk -mindepth 1 -maxdepth 1 -name "*.apk" -print -quit 2>/dev/null)" ]; then bad="$bad /var/cache/apk"; fi
for d in /root/.npm /root/.cache/pip /root/.cache/go-build /root/.cache/uv; do
  if [ -d "$d" ] && [ -n "$(find "$d" -mindepth 1 -maxdepth 2 -print -quit 2>/dev/null)" ]; then bad="$bad $d"; fi
done
for d in /home/*/.npm /home/*/.cache/pip /home/*/.cache/go-build /home/*/.cache/uv; do
  if [ -d "$d" ] && [ -n "$(find "$d" -mindepth 1 -maxdepth 2 -print -quit 2>/dev/null)" ]; then bad="$bad $d"; fi
done
if [ -n "$bad" ]; then printf "%s" "$bad"; exit 1; fi'
  if cache_result="$(docker run --rm --network none --read-only --user 0:0 --entrypoint sh "$image" -c "$cache_check" 2>&1)"; then
    pass "aucun cache de gestionnaire de paquets dans l'image finale"
  else
    fail "caches de gestionnaires de paquets présents dans l'image finale : $(printf '%s' "$cache_result" | tr '\n' ' ')"
  fi

  if [ -n "$forbidden_paths" ]; then
    # shellcheck disable=SC2016
    forbidden_check='set -eu
bad=""
for p in "$@"; do
  if [ -e "$p" ]; then bad="$bad $p"; fi
done
if [ -n "$bad" ]; then printf "%s" "$bad"; exit 1; fi'
    # shellcheck disable=SC2086
    if forbidden_result="$(docker run --rm --network none --read-only --user 0:0 --entrypoint sh "$image" -c "$forbidden_check" check $forbidden_paths 2>&1)"; then
      pass "aucun outil interdit dans l'image finale"
    else
      fail "chemins interdits présents dans l'image finale : $(printf '%s' "$forbidden_result" | tr '\n' ' ')"
    fi
  fi

  # Budget de taille : export du rootfs fusionné plutôt que .Size, qui peut
  # inclure des couches de build avec le containerd image store.
  if image_bytes="$(measure_image_bytes "$image")"; then
    if [[ "$image_bytes" =~ ^[0-9]+$ ]]; then
      size_mib=$(( (image_bytes + 1048575) / 1048576 ))
      delta=$(( size_mib - max_size_mib ))
      echo "Taille de l'image : ${size_mib} MiB / budget ${max_size_mib} MiB (${image_bytes} octets)"
      summary "### Politique Docker — \`$image\`"
      summary ""
      summary "| Mesure | Valeur |"
      summary "|---|---|"
      summary "| Taille du rootfs décompressé | ${size_mib} MiB |"
      summary "| Budget (max_size_mib) | ${max_size_mib} MiB |"
      summary "| Écart | ${delta} MiB |"
      if [ "$size_mib" -gt "$max_size_mib" ]; then
        fail "budget de taille dépassé : ${size_mib} MiB > ${max_size_mib} MiB"
      else
        pass "budget de taille respecté (${size_mib} MiB <= ${max_size_mib} MiB)"
      fi
    else
      fail "taille d'image illisible pour $image ('$image_bytes')"
    fi
  else
    fail "mesure de taille impossible pour $image"
  fi

  # Smoke runtime et tests optionnels
  tmpfs_list="${smoke_tmpfs:-/tmp}"
  tmpfs_args=()
  for path in $tmpfs_list; do
    tmpfs_args+=(--tmpfs "${path}:rw,size=64m")
  done

  if [ -z "$smoke_command" ]; then
    fail "smoke_command manquant dans $policy_rel"
  else
    if ! uid="$(docker run --rm --read-only --cap-drop ALL --security-opt no-new-privileges --network none "${tmpfs_args[@]}" -e HOME=/tmp -e TMPDIR=/tmp --entrypoint sh "$image" -c 'id -u' 2>/dev/null)"; then
      fail "smoke runtime : impossible d'exécuter id -u dans l'image (uid non-root résolvable attendu)"
    else
      uid="${uid//$'\r'/}"
      uid="$(printf '%s' "$uid" | tr -d '[:space:]')"
      if [[ ! "$uid" =~ ^[0-9]+$ ]] || [ "$uid" -eq 0 ]; then
        fail "smoke runtime : uid effectif invalide ('$uid', root interdit)"
      else
        pass "smoke runtime : uid effectif $uid"
      fi
    fi
    if docker run --rm --read-only --cap-drop ALL --security-opt no-new-privileges --network none "${tmpfs_args[@]}" -e HOME=/tmp -e TMPDIR=/tmp --entrypoint sh "$image" -c "$smoke_command"; then
      pass "smoke runtime ($smoke_command)"
    else
      fail "smoke runtime échoué ($smoke_command)"
    fi
  fi

  if [ -n "$test_command" ]; then
    if docker run --rm --read-only --cap-drop ALL --security-opt no-new-privileges --network "$test_network" "${tmpfs_args[@]}" -e HOME=/tmp -e TMPDIR=/tmp -v "$repo_root:/workspace:ro" -w /workspace --entrypoint sh "$image" -c "$test_command"; then
      pass "tests runtime dans l'image"
    else
      fail "tests runtime dans l'image échoués ($test_command)"
    fi
  fi
fi

if [ "$errors" -ne 0 ]; then
  echo "Politique Docker : $errors échec(s)"
  summary ""
  summary "**Résultat : échec (${errors})**"
  exit 1
fi

echo "Politique Docker : OK"
summary ""
summary "**Résultat : OK**"
