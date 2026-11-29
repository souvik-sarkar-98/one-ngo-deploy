#!/usr/bin/env bash
# Fails if a file still uses an environment variable name the source repository
# retired. The released code refuses to start without the new names, so a deploy
# that still sets a retired one would only fail later, on the running service.
#
#   bash .github/scripts/check-retired-names.sh [path ...]     (default: .github setup)
#
# The deploy passes the bundle's app.yaml files as well. A missing path is an error,
# so a renamed bundle layout cannot make the check pass by scanning nothing.
#
# Same approach as the source repository's CI guard: the last letter of each name
# sits in a bracket ([L], [R]) so this file never matches itself. Only file, line
# and the name are printed, never the rest of the line.

set -uo pipefail

paths=("$@")
[[ ${#paths[@]} -gt 0 ]] || paths=(.github setup)
for path in "${paths[@]}"; do
  if [[ ! -e "$path" ]]; then
    echo "::error::$path does not exist, so it cannot be checked for retired variable names."
    exit 1
  fi
done

rc=0
hits="$(grep -rHnIoE \
  '\b(DATABASE_OWNER_UR[L]|DATABASE_SYSTEM_UR[L]|DATABASE_RUNTIME_UR[L]|CONSOLE_DATABASE_UR[L]|CONSOLE_RUNTIME_UR[L]|OPERATO[R]_[A-Z0-9_]+)\b' \
  --exclude-dir=node_modules --exclude-dir=.git -- "${paths[@]}")" || rc=$?
if [[ "$rc" -gt 1 ]]; then
  echo "::error::grep failed (exit $rc) while checking for retired variable names."
  exit 1
fi

if [[ -n "$hits" ]]; then
  while IFS=: read -r file line name; do
    case "$name" in
      DATABASE_OWNER_UR[L])    use=OWNER_DATABASE_URL ;;
      DATABASE_SYSTEM_UR[L])   use=SYSTEM_DATABASE_URL ;;
      DATABASE_RUNTIME_UR[L])  use=RUNTIME_DATABASE_URL ;;
      OPERATO[R]_DATABASE_UR[L] | CONSOLE_DATABASE_UR[L]) use=CONSOLE_SYSTEM_DATABASE_URL ;;
      OPERATO[R]_RUNTIME_UR[L] | CONSOLE_RUNTIME_UR[L])   use=CONSOLE_RUNTIME_DATABASE_URL ;;
      OPERATO[R]_*)            use="CONSOLE_${name#*_}" ;;
      *)                       use="the new name" ;;
    esac
    echo "::error file=$file,line=$line::Retired variable name $name. Use $use."
  done <<< "$hits"
  exit 1
fi
echo "No retired variable names in: ${paths[*]}"
