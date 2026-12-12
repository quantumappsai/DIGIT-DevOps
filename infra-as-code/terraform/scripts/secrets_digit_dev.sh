#!/bin/bash
# infra-as-code/terraform/scripts/secrets_digit_dev.sh dev [--apply]
#
# Prepares the Helm secrets for a helmfile run of the DIGIT dev trial. Run after terraform apply,
# before helmfile. Secrets live in AWS Secrets Manager (Dev account, us-west-2), not on any machine:
#   digit_dev_db_secret   database name, host, port, user, master password (TF_VAR_db_password)
#   digit_dev_app_secret  the cluster-configs Helm secrets as plain JSON
#   1. Checks: tools, AWS account and region, both secrets, the cluster.
#   2. Files key: Terraform makes a new access key for the files bucket user on every rebuild and
#      writes it to Secret egov/egov-filestore. The files service reads it from the "minio" entry of
#      the Helm secrets, so that entry is set to Terraform's key when they differ.
#   3. Database: digit_dev_db_secret's password matches the database password in the Helm secrets.
#   4. Writes saas-partner-template/environments/dev-secrets.yaml (mode 600, only if gitignored:
#      the repo is public) from digit_dev_app_secret. Delete it when the helmfile runs are done.
#
# Dry run unless --apply: reads and reports, changes nothing, writes no file. Any failed check stops
# the script. Secret values are never printed; key ids are shown as their first 8 characters.
#
# Needs: aws, kubectl, jq, git.
#
#   ./infra-as-code/terraform/scripts/secrets_digit_dev.sh dev
#   ./infra-as-code/terraform/scripts/secrets_digit_dev.sh dev --apply
set -euo pipefail

export AWS_PROFILE="${AWS_PROFILE:-aws-dev}" AWS_REGION="${AWS_REGION:-us-west-2}" AWS_PAGER=""
cd "$(dirname "$0")/../../.."   # repo root

[[ "${1:-}" == dev ]] || { echo "usage: $0 dev [--apply]" >&2; exit 1; }
APPLY=false
case "${2:-}" in --apply) APPLY=true ;; "") ;; *) echo "usage: $0 dev [--apply]" >&2; exit 1 ;; esac

ACCOUNT="401172147355"
CLUSTER="quantumapps-dev-digit"
DB_SECRET="digit_dev_db_secret"
APP_SECRET="digit_dev_app_secret"
SECRETS_FILE="saas-partner-template/environments/dev-secrets.yaml"

step() { echo; echo "== $* =="; }
ok() { echo "   ✅ $*"; }
die() { echo "❌ $*" >&2; exit 1; }

WORK=$(mktemp -d); chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------------------------------------
step "1. Safety checks"
for t in aws kubectl jq git; do command -v "$t" >/dev/null || die "$t not found"; done
[[ "$(aws sts get-caller-identity --query Account --output text)" == "$ACCOUNT" ]] || die "not signed in to account $ACCOUNT (profile $AWS_PROFILE)"
[[ "$AWS_REGION" == us-west-2 ]] || die "region $AWS_REGION, expected us-west-2"
( umask 077
  aws secretsmanager get-secret-value --secret-id "$APP_SECRET" --query SecretString --output text > "$WORK/app.json"
  aws secretsmanager get-secret-value --secret-id "$DB_SECRET" --query SecretString --output text > "$WORK/db.json" ) \
    || die "cannot read $APP_SECRET and $DB_SECRET from Secrets Manager"
jq -e '."cluster-configs".secrets.minio and ."cluster-configs".secrets.db' "$WORK/app.json" >/dev/null || die "$APP_SECRET has no minio or db entry"
if [[ -z "${KUBE_CONTEXT:-}" ]]; then
    for c in "arn:aws:eks:${AWS_REGION}:${ACCOUNT}:cluster/${CLUSTER}" "$CLUSTER"; do
        kubectl config get-contexts -o name | grep -qxF "$c" && { KUBE_CONTEXT="$c"; break; }
    done
fi
[[ -n "${KUBE_CONTEXT:-}" ]] || die "no kube context for $CLUSTER (aws eks update-kubeconfig --name $CLUSTER --alias $CLUSTER)"
k() { kubectl --context "$KUBE_CONTEXT" "$@"; }
k -n egov get secret egov-filestore >/dev/null || die "Secret egov/egov-filestore not found: run terraform apply first"
ok "account $ACCOUNT | $AWS_REGION | $APP_SECRET, $DB_SECRET | context $KUBE_CONTEXT | $($APPLY && echo APPLY || echo 'dry run')"

# ---------------------------------------------------------------------------------------------
step "2. Files bucket key (minio entry)"
CHANGED=false
k -n egov get secret egov-filestore -o go-template='{{.data.awskey | base64decode}}' > "$WORK/fkey"
k -n egov get secret egov-filestore -o go-template='{{.data.awssecretkey | base64decode}}' > "$WORK/fsecret"
if jq -e --rawfile a "$WORK/fkey" --rawfile s "$WORK/fsecret" \
    '."cluster-configs".secrets.minio | .accesskey==$a and .secretkey==$s' "$WORK/app.json" >/dev/null; then
    ok "minio entry uses Terraform's key $(head -c 8 "$WORK/fkey")…"
else
    echo "   ➜ minio entry differs from Terraform's key $(head -c 8 "$WORK/fkey")…: setting it"
    jq -c --rawfile a "$WORK/fkey" --rawfile s "$WORK/fsecret" \
        '."cluster-configs".secrets.minio += {accesskey:$a, secretkey:$s}' "$WORK/app.json" > "$WORK/app-new.json"
    mv "$WORK/app-new.json" "$WORK/app.json"; CHANGED=true
fi
rm -f "$WORK/fkey" "$WORK/fsecret"

# ---------------------------------------------------------------------------------------------
step "3. Database password"
if jq -e --slurpfile d "$WORK/db.json" '."cluster-configs".secrets.db | .password==$d[0].password and .username==$d[0].username' "$WORK/app.json" >/dev/null; then
    ok "db entry matches $DB_SECRET"
else
    die "the db entry of $APP_SECRET differs from $DB_SECRET; fix by hand (the RDS master password is in $DB_SECRET)"
fi

if $CHANGED; then
    if $APPLY; then
        aws secretsmanager put-secret-value --secret-id "$APP_SECRET" --secret-string "file://$WORK/app.json" >/dev/null
        ok "$APP_SECRET updated"
    else
        echo "   (dry run) put the new minio entry into $APP_SECRET"
    fi
fi

# ---------------------------------------------------------------------------------------------
step "4. $SECRETS_FILE"
git check-ignore -q "$SECRETS_FILE" || die "$SECRETS_FILE is not gitignored; not writing secrets there"
if $APPLY; then
    ( umask 077; cp "$WORK/app.json" "$SECRETS_FILE" ); chmod 600 "$SECRETS_FILE"
    ok "written (mode 600, gitignored); delete it when the helmfile runs are done: rm $SECRETS_FILE"
else
    echo "   (dry run) write it from $APP_SECRET"
fi
