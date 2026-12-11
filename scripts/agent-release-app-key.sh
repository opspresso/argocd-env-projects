#!/usr/bin/env bash
# Stores the private key of the GitHub App of agent* CI in Secrets Manager, where only role agent-release-github-app
# reads it (SecretStore agent-release-github-app of namespace agent-release, argocd-env-projects charts/ci).
#
#   /agent-release/github-app-key     the PEM that the App's settings page generates ("Generate a private key")
#
# Usage: scripts/agent-release-app-key.sh <PEM file>   (charts/ci README, "commit status argo/verify")
#
# Needs: aws credentials for account 396608815058. The script never prints the key and never passes it on a command
# line: it checks the file with openssl and stores it as file://. It refuses to replace a secret that already exists;
# to rotate the key, generate a new one in the App settings and run
#   aws secretsmanager put-secret-value --region ap-northeast-2 --secret-id /agent-release/github-app-key \
#     --secret-string file://<new PEM file>
# then delete the old key in the App settings. Delete the downloaded PEM file when the secret is stored.
set -Eeuo pipefail
umask 077

ACCOUNT=396608815058
REGION=ap-northeast-2
SECRET=/agent-release/github-app-key

die() { echo "error: $*" >&2; exit 1; }

[ $# -eq 1 ] || die "usage: $0 <PEM file>"
pem=$1
for tool in aws openssl; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
[ -f "$pem" ] && [ -r "$pem" ] || die "$pem is not a readable file"
# An RSA private key (the format GitHub generates), checked without printing it.
openssl rsa -in "$pem" -check -noout >/dev/null 2>&1 || die "$pem is not an RSA private key"

account=$(aws sts get-caller-identity --query Account --output text)
[ "$account" = "$ACCOUNT" ] || die "AWS account is $account, expected $ACCOUNT"

if err=$(aws secretsmanager describe-secret --region "$REGION" --secret-id "$SECRET" 2>&1 >/dev/null); then
  die "secret $SECRET already exists; put a new value with aws secretsmanager put-secret-value to rotate it"
fi
case $err in *ResourceNotFoundException*) ;; *) die "cannot check secret $SECRET: $err" ;; esac

aws secretsmanager create-secret --region "$REGION" --name "$SECRET" \
  --description "Private key of the GitHub App of agent* CI (argocd-env-projects charts/ci, role agent-release-github-app)" \
  --secret-string "file://$pem" --query Name --output text
echo "Done. Delete $pem now."
