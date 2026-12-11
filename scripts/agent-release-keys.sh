#!/usr/bin/env bash
# Creates the credentials of the agent-forge release Workflow (argocd-env-projects charts/ci, namespace
# agent-release) and stores them in Secrets Manager, where only role agent-release-secrets reads them.
#
#   /agent-release/github-app-key           GitHub App private key (PEM file given as the first argument)
#   /agent-release/checkout-agent-forge     SSH key; its public half is a read-only deploy key on opspresso/agent-forge
#   /agent-release/gitops-argocd-env-apps   SSH key; its public half is a write deploy key on opspresso/argocd-env-apps
#
# Usage: scripts/agent-release-keys.sh <path to the App .pem>   (charts/ci README, "릴리즈")
#
# Needs: aws credentials for account 396608815058, gh signed in as an admin of both repositories, ssh-keygen, openssl.
# The script never prints a private key and never passes one on a command line: keys go to Secrets Manager as
# file:// from a private temporary directory that is removed on exit. It refuses to replace a secret or a deploy key
# that already exists, so a stored key cannot drift from its deploy key.
set -Eeuo pipefail
umask 077

ACCOUNT=396608815058
REGION=ap-northeast-2
APP_SECRET=/agent-release/github-app-key
CHECKOUT_SECRET=/agent-release/checkout-agent-forge
CHECKOUT_REPO=opspresso/agent-forge
CHECKOUT_TITLE="agent-release checkout (eks-demo)"
GITOPS_SECRET=/agent-release/gitops-argocd-env-apps
GITOPS_REPO=opspresso/argocd-env-apps
GITOPS_TITLE="agent-release gitops (eks-demo)"

die() { echo "error: $*" >&2; exit 1; }

[ $# -eq 1 ] || die "usage: $0 <path to the GitHub App .pem>"
app_key=$1
[ -f "$app_key" ] || die "$app_key is not a file"
openssl pkey -in "$app_key" -noout 2>/dev/null || die "$app_key is not a PEM private key"
for tool in aws gh ssh-keygen openssl; do command -v "$tool" >/dev/null || die "$tool is not installed"; done

account=$(aws sts get-caller-identity --query Account --output text)
[ "$account" = "$ACCOUNT" ] || die "AWS account is $account, expected $ACCOUNT"

# Check everything before creating anything.
for secret in "$APP_SECRET" "$CHECKOUT_SECRET" "$GITOPS_SECRET"; do
  if err=$(aws secretsmanager describe-secret --region "$REGION" --secret-id "$secret" 2>&1 >/dev/null); then
    die "secret $secret already exists; delete it (and its deploy key) first if you mean to replace it"
  fi
  case $err in *ResourceNotFoundException*) ;; *) die "cannot check secret $secret: $err" ;; esac
done
for pair in "$CHECKOUT_REPO|$CHECKOUT_TITLE" "$GITOPS_REPO|$GITOPS_TITLE"; do
  repo=${pair%%|*}
  title=${pair#*|}
  titles=$(gh api "repos/$repo/keys" --jq '.[].title') || die "cannot list the deploy keys of $repo (admin access needed)"
  if printf '%s\n' "$titles" | grep -Fxq "$title"; then
    die "$repo already has a deploy key titled \"$title\""
  fi
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

step="none"
trap 'echo "failed during: $step. Secrets created so far stay; delete them with aws secretsmanager delete-secret --region $REGION --force-delete-without-recovery --secret-id <name> before a rerun." >&2' ERR

store() { # <secret name> <file> <description>
  step="create secret $1"
  aws secretsmanager create-secret --region "$REGION" --name "$1" --description "$3" \
    --secret-string "file://$2" --query Name --output text
}

deploy_key() { # <secret name> <repo> <title> <read_only true|false>
  ssh-keygen -q -t ed25519 -N "" -C "$3" -f "$work/key"
  store "$1" "$work/key" "SSH key of the deploy key \"$3\" on $2 (argocd-env-projects charts/ci)"
  step="add deploy key to $2"
  gh api -X POST "repos/$2/keys" -f title="$3" -f key="$(cat "$work/key.pub")" -F read_only="$4" \
    --jq '"deploy key \(.id) \(.title) read_only=\(.read_only)"'
  rm -f "$work/key" "$work/key.pub"
}

store "$APP_SECRET" "$app_key" "Private key of the GitHub App of agent* CI (argocd-env-projects charts/ci)"
deploy_key "$CHECKOUT_SECRET" "$CHECKOUT_REPO" "$CHECKOUT_TITLE" true
deploy_key "$GITOPS_SECRET" "$GITOPS_REPO" "$GITOPS_TITLE" false
step="done"
echo "Done. Delete the downloaded App key now: rm -P \"$app_key\""
