#!/usr/bin/env bash
#
# seal-anthropic-key.sh - add (or rotate) ANTHROPIC_API_KEY in the
# portfolio-site `groq-credentials` SealedSecret, next to the keys already
# there (GROQ_API_KEY, GITHUB_TOKEN), which it leaves untouched.
#
# The key is read from a SILENT prompt: never passed as an argument, echoed,
# shown in the process list, written to disk in plaintext, or stored in shell
# history. This script holds no secret and is safe to commit.
#
# It only seals. It does not commit or push: review `git diff` first.
#
#   Usage:  bash ~/homelab-platform/charts/portfolio-site/seal-anthropic-key.sh
#
set -euo pipefail

# --- config (matches seal-github-token.sh) -----------------------------------
REPO_DIR="${HOMELAB_DIR:-$HOME/homelab-platform}"
SEALED_FILE="charts/portfolio-site/groq-credentials-sealed.yaml"
SECRET_NAME="groq-credentials"
NAMESPACE="portfolio-site"
CONTROLLER_NAME="sealed-secrets-controller"
CONTROLLER_NS="sealed-secrets"
MODEL="${ANTHROPIC_MODEL:-claude-sonnet-5-5}"   # the model the site will use
KEEP_KEYS="GROQ_API_KEY GITHUB_TOKEN"            # must survive the merge
# -----------------------------------------------------------------------------

cd "$REPO_DIR"

for bin in kubectl kubeseal curl; do
  command -v "$bin" >/dev/null || { echo "ERROR: '$bin' not found in PATH." >&2; exit 1; }
done
[[ -f "$SEALED_FILE" ]] || { echo "ERROR: $SEALED_FILE not found under $REPO_DIR." >&2; exit 1; }

backup="$(mktemp)"
cp "$SEALED_FILE" "$backup"
trap 'unset ANTHROPIC_KEY 2>/dev/null || true; rm -f "$backup"' EXIT

printf 'Paste the Anthropic API key, then press Enter: '
read -rs ANTHROPIC_KEY
echo
[[ -n "${ANTHROPIC_KEY:-}" ]] || { echo "ERROR: no key entered." >&2; exit 1; }
# Personal (sk-ant-usr...), service account and legacy workspace (sk-ant-api...)
# keys all pass; the live check below is what really decides.
case "$ANTHROPIC_KEY" in
  sk-ant-admin*) echo "ERROR: that's an Admin key, which can't call Claude. Create a normal API key for the site instead." >&2; exit 1 ;;
  sk-ant-oat*|sk-ant-ort*|sk-ant-sid*)
                 echo "ERROR: that's a sign-in token, not an API key. Create a key on the Console's API keys page instead." >&2; exit 1 ;;
  sk-ant-*)      : ;;
  *)             echo "ERROR: that doesn't look like an Anthropic API key (sk-ant-...)." >&2; exit 1 ;;
esac

# The key goes to curl on stdin (-H @-), so it never appears in the process list.
# The legacy x-api-key header is used on purpose: every API key works with it,
# but sign-in (OAuth) tokens don't, so a 200 here means a real API key. (The
# site's SDK sends the key as "Authorization: Bearer", which API keys accept too.)
echo "Checking the key can use $MODEL (a model lookup; costs nothing) ..."
http="$(printf 'x-api-key: %s\n' "$ANTHROPIC_KEY" \
  | curl -s -o /dev/null -w '%{http_code}' -H @- \
         -H "anthropic-version: 2026-10-21" \
         "https://api.anthropic.com/v1/models/$MODEL")" || http="000"
case "$http" in
  200) echo "  OK: the key works and can see $MODEL." ;;
  401) echo "ERROR: the key was not accepted (HTTP 401). Use an API key from the Console's API keys page (not a sign-in token) and check it hasn't expired. Nothing sealed." >&2; exit 1 ;;
  403) echo "ERROR: the key is not allowed to do this (HTTP 403). Check the key's workspace. Nothing sealed." >&2; exit 1 ;;
  404) echo "ERROR: $MODEL is not available to this key (HTTP 404). Nothing sealed." >&2; exit 1 ;;
  *)   echo "ERROR: unexpected answer from the API (HTTP $http). Nothing sealed." >&2; exit 1 ;;
esac

# Same for kubectl: the value comes from stdin, never from an argument.
echo "Sealing ANTHROPIC_API_KEY into $SEALED_FILE ($KEEP_KEYS left untouched) ..."
if ! printf '%s' "$ANTHROPIC_KEY" \
   | kubectl create secret generic "$SECRET_NAME" -n "$NAMESPACE" \
       --from-file=ANTHROPIC_API_KEY=/dev/stdin --dry-run=client -o yaml \
   | kubeseal --controller-name="$CONTROLLER_NAME" \
              --controller-namespace="$CONTROLLER_NS" \
              -o yaml --merge-into "$SEALED_FILE"; then
  cp "$backup" "$SEALED_FILE"
  echo "ERROR: sealing failed; the file was restored unchanged." >&2
  exit 1
fi
unset ANTHROPIC_KEY

for k in $KEEP_KEYS ANTHROPIC_API_KEY; do
  if ! grep -qE "^[[:space:]]+$k:" "$SEALED_FILE"; then
    cp "$backup" "$SEALED_FILE"
    echo "ERROR: $k missing after sealing; the file was restored unchanged." >&2
    exit 1
  fi
done
echo "  OK: GROQ_API_KEY, GITHUB_TOKEN and ANTHROPIC_API_KEY are all present (encrypted)."

cat <<'NOTE'

Sealed. Nothing is committed or pushed yet, and the live site is unchanged.
If this key has an expiry date, the chat stops working on that date: to rotate,
create a new key and run this script again.
Next: tell Claude "sealed". It checks the file and, with your OK, commits and
pushes it. The api pod then restarts with the key but keeps using DeepInfra
until the provider is switched.
NOTE
