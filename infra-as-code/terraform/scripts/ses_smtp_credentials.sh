#!/bin/bash
# infra-as-code/terraform/scripts/ses_smtp_credentials.sh dev [--rotate] [--out <file>] [--apply]
#
# SES SMTP credentials for the DIGIT dev trial. Terraform (ses_smtp.tf) makes IAM user
# quantumapps-dev-digit-ses-smtp and its send-only policy, but not its access key, so the key never
# lands in Terraform state. This script makes the key and puts it where DIGIT reads it.
#   1. Checks: tools, AWS identity and region, the IAM user, the cluster.
#   2. Compares Secret egov/egov-notification-mail with the user's access keys. The Secret is in place
#      when its user name is an active key of the IAM user.
#   3. When it is not in place (a fresh deploy: the Secret says not-configured), or with --rotate:
#      makes a new access key, works out its SES SMTP password (AWS's SigV4 derivation for SES,
#      version 4), writes both into the Secret, restarts account, notification and notify (they read
#      the Secret only at start), and with --rotate deletes the old keys afterwards.
#   4. --out <file>: writes the egov-notification-mail block for environments/dev-secrets.yaml to <file>
#      (mode 600), from the Secret as it then stands. Copy it into dev-secrets.yaml with
#      `helm secrets edit` on the machine that has the age key, then delete <file>. Without this,
#      the next helmfile apply puts not-configured back.
#
# Dry run unless --apply: reads and reports, changes nothing (--out is written in a dry run too,
# when the Secret is in place). Any failed check stops the script.
# Key, password and Secret values are never printed; key ids are shown as their first 8 characters.
#
# Needs: aws, kubectl, jq, python3.
#
#   ./infra-as-code/terraform/scripts/ses_smtp_credentials.sh dev
#   ./infra-as-code/terraform/scripts/ses_smtp_credentials.sh dev --apply --out ~/digit-mail-secret.yaml
set -euo pipefail

export AWS_PROFILE="${AWS_PROFILE:-aws-dev}" AWS_REGION="${AWS_REGION:-us-west-2}" AWS_PAGER=""

usage() { echo "usage: $0 dev [--rotate] [--out <file>] [--apply]" >&2; exit 1; }
[[ "${1:-}" == dev ]] || usage; shift
APPLY=false; ROTATE=false; OUT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --apply) APPLY=true ;;
        --rotate) ROTATE=true ;;
        --out) OUT="${2:-}"; [[ -n "$OUT" ]] || usage; shift ;;
        *) usage ;;
    esac
    shift
done

ACCOUNT="401172147355"
CLUSTER="quantumapps-dev-digit"
SES_USER="${CLUSTER}-ses-smtp"
NS="egov"; SECRET="egov-notification-mail"
CONSUMERS="account notification notify"

run() { if $APPLY; then "$@"; else echo "   (dry run) $*"; fi; }
step() { echo; echo "== $* =="; }
ok() { echo "   ✅ $*"; }
die() { echo "❌ $*" >&2; exit 1; }

WORK=$(mktemp -d); chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------------------------------------
step "1. Safety checks"
for t in aws kubectl jq python3; do command -v "$t" >/dev/null || die "$t not found"; done
WHO_ACCOUNT=$(aws sts get-caller-identity --query Account --output text) || die "AWS sign-in failed (profile $AWS_PROFILE)"
[[ "$WHO_ACCOUNT" == "$ACCOUNT" ]] || die "account $WHO_ACCOUNT, expected $ACCOUNT"
[[ "$AWS_REGION" == us-west-2 ]] || die "region $AWS_REGION, expected us-west-2 (SES SMTP host email-smtp.us-west-2.amazonaws.com)"
aws iam get-user --user-name "$SES_USER" >/dev/null 2>&1 || die "IAM user $SES_USER not found: run terraform apply first (ses_smtp.tf)"
if [[ -z "${KUBE_CONTEXT:-}" ]]; then
    for c in "arn:aws:eks:${AWS_REGION}:${ACCOUNT}:cluster/${CLUSTER}" "$CLUSTER"; do
        kubectl config get-contexts -o name | grep -qxF "$c" && { KUBE_CONTEXT="$c"; break; }
    done
fi
[[ -n "${KUBE_CONTEXT:-}" ]] || die "no kube context for $CLUSTER (aws eks update-kubeconfig --name $CLUSTER --alias $CLUSTER)"
k() { kubectl --context "$KUBE_CONTEXT" "$@"; }
k -n "$NS" get secret "$SECRET" >/dev/null || die "Secret $NS/$SECRET not found: run helmfile apply first (cluster-configs makes it)"
ok "account $ACCOUNT | $AWS_REGION | user $SES_USER | context $KUBE_CONTEXT | $($APPLY && echo APPLY || echo 'dry run')"

# ---------------------------------------------------------------------------------------------
step "2. Secret $NS/$SECRET against the access keys of $SES_USER"
SECRET_USER=$(k -n "$NS" get secret "$SECRET" -o go-template='{{if .data.mailsenderusername}}{{.data.mailsenderusername | base64decode}}{{end}}')
KEYS=$(aws iam list-access-keys --user-name "$SES_USER" --query 'AccessKeyMetadata[].[AccessKeyId,Status]' --output text)
[[ "$KEYS" == None ]] && KEYS=""   # no keys: a fresh deploy, or after cleanup_digit_dev.sh
KEY_COUNT=$(grep -c . <<<"$KEYS" || true)
while read -r id status; do
    if [[ -n "$id" ]]; then echo "   access key ${id:0:8}… $status"; fi
done <<<"$KEYS"
[[ "$KEY_COUNT" -eq 0 ]] && echo "   no access keys"
IN_PLACE=false
if [[ -n "$SECRET_USER" ]] && awk -v u="$SECRET_USER" '$1==u && $2=="Active"{f=1} END{exit !f}' <<<"$KEYS"; then
    IN_PLACE=true; ok "Secret uses active key ${SECRET_USER:0:8}…"
elif [[ "$SECRET_USER" == not-configured || -z "$SECRET_USER" ]]; then
    echo "   ➜ Secret has no mail credentials (${SECRET_USER:-empty})"
else
    echo "   ➜ Secret uses ${SECRET_USER:0:8}…, which is not an active key of $SES_USER"
fi

# ---------------------------------------------------------------------------------------------
step "3. Credentials"
if $IN_PLACE && ! $ROTATE; then
    ok "nothing to do (--rotate makes a new key and deletes the old one)"
else
    OLD_KEYS=$(awk '{print $1}' <<<"$KEYS")
    # IAM allows 2 keys per user. Without --rotate the old keys stay, so the new key needs a free slot.
    if [[ "$KEY_COUNT" -ge 2 ]]; then
        die "$SES_USER already has 2 access keys; delete the unused one first (aws iam delete-access-key)"
    fi
    if $APPLY; then
        aws iam create-access-key --user-name "$SES_USER" --output json > "$WORK/key.json"
        jq -r .AccessKey.AccessKeyId "$WORK/key.json" > "$WORK/user"
        jq -r .AccessKey.SecretAccessKey "$WORK/key.json" > "$WORK/secret-key"
        rm -f "$WORK/key.json"
        NEW_KEY=$(cat "$WORK/user")
        # SES SMTP password from the secret access key (docs.aws.amazon.com/ses/latest/dg/smtp-credentials.html).
        # The key goes in on stdin, never on the command line.
        python3 -I -c '
import base64, hmac, hashlib, sys
region = sys.argv[1]
def sign(key, msg): return hmac.new(key, msg.encode(), hashlib.sha256).digest()
sig = sign(("AWS4" + sys.stdin.read().strip()).encode(), "11111111")
for part in (region, "ses", "aws4_request", "SendRawEmail"): sig = sign(sig, part)
sys.stdout.write(base64.b64encode(bytes([0x04]) + sig).decode())
' "$AWS_REGION" < "$WORK/secret-key" > "$WORK/password"
        rm -f "$WORK/secret-key"
        jq -n --rawfile u "$WORK/user" --rawfile p "$WORK/password" \
            '{data:{mailsenderusername:($u|rtrimstr("\n")|@base64), mailsenderpassword:($p|@base64)}}' > "$WORK/patch.json"
        rm -f "$WORK/password"
        k -n "$NS" patch secret "$SECRET" --type merge --patch-file "$WORK/patch.json" >/dev/null
        rm -f "$WORK/patch.json"
        ok "new key ${NEW_KEY:0:8}… written to $NS/$SECRET"
        for d in $CONSUMERS; do k -n "$NS" rollout restart "deploy/$d" >/dev/null; done
        for d in $CONSUMERS; do k -n "$NS" rollout status "deploy/$d" --timeout=300s >/dev/null || die "deploy/$d did not come back"; done
        ok "restarted $CONSUMERS"
        if $ROTATE; then
            for id in $OLD_KEYS; do
                aws iam delete-access-key --user-name "$SES_USER" --access-key-id "$id"
                ok "old key ${id:0:8}… deleted"
            done
        fi
        IN_PLACE=true
    else
        echo "   (dry run) aws iam create-access-key --user-name $SES_USER"
        echo "   (dry run) work out the SES SMTP password; patch $NS/$SECRET (mailsenderusername, mailsenderpassword)"
        echo "   (dry run) rollout restart deploy/{${CONSUMERS// /,}} in $NS"
        if $ROTATE; then for id in $OLD_KEYS; do echo "   (dry run) delete old key ${id:0:8}…"; done; fi
    fi
fi

# ---------------------------------------------------------------------------------------------
step "4. Block for environments/dev-secrets.yaml"
if [[ -z "$OUT" ]]; then
    echo "   --out <file> writes it (mode 600); dev-secrets.yaml needs it before the next helmfile apply"
elif ! $IN_PLACE; then
    echo "   (dry run) would write it to $OUT once the Secret is in place"
else
    ( umask 077
      U=$(k -n "$NS" get secret "$SECRET" -o go-template='{{.data.mailsenderusername | base64decode}}')
      P=$(k -n "$NS" get secret "$SECRET" -o go-template='{{.data.mailsenderpassword | base64decode}}')
      printf '    egov-notification-mail:\n      namespace: [egov]\n      mailsenderusername: %s\n      mailsenderpassword: %s\n' "$U" "$P" > "$OUT" )
    chmod 600 "$OUT"
    ok "written to $OUT (mode 600): paste it over the egov-notification-mail block of dev-secrets.yaml, then delete the file"
fi
