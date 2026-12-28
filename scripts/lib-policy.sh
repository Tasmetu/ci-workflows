# shellcheck shell=bash
# Lecture volontairement restreinte de .github/docker-policy.yml :
# seules les lignes `clé: valeur` scalaires sont supportées.
policy_get() {
  local file="$1" key="$2" value
  value="$(sed -n -E "s/^[[:space:]]*${key}:[[:space:]]*(.*)$/\1/p" "$file" | head -n 1)"
  value="${value%$'\r'}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  if [[ ${#value} -ge 2 && "${value:0:1}" == '"' && "${value: -1}" == '"' ]]; then
    value="${value:1:${#value}-2}"
  elif [[ ${#value} -ge 2 && "${value:0:1}" == "'" && "${value: -1}" == "'" ]]; then
    value="${value:1:${#value}-2}"
  fi
  printf '%s' "$value"
}
