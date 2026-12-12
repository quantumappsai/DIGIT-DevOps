#!/bin/bash
# infra-as-code/terraform/scripts/cleanup_digit_dev.sh dev [--apply]
#
# Removes the whole DIGIT dev trial from the Dev account (401172147355, us-west-2), in this order:
#   1. DIGIT apps (helmfile destroy: studio -> lpms -> core -> backbone)
#   2. App disks (every PersistentVolumeClaim outside kube-system; the gp3 class deletes the EBS volume)
#   3. Wait until the load balancer that Kubernetes created is deleted (else terraform destroy fails at the VPC)
#   4. DNS record digit.quantumapps.in (only that record, zone quantumapps.in)
#   5. Files bucket quantumapps-dev-digit-files-401172147355 (all object versions; the bucket has no force_destroy)
#  5b. Access keys of IAM user quantumapps-dev-digit-ses-smtp (made outside Terraform by ses_smtp_credentials.sh;
#      Terraform cannot delete a user that still has keys)
#   6. terraform destroy of infra-as-code/terraform/aws (EKS, nodes, RDS without final snapshot, VPC, IAM, KMS key)
#   7. State storage: bucket quantumapps-dev-digit-tf-state-401172147355 and its DynamoDB lock table
#      (the code has prevent_destroy on the bucket, so it is removed here, after step 6 succeeded)
#   8. The cluster's entry in ~/.kube/config
#   9. Leftover check: everything still tagged AppName=digit in us-west-2
#
# Dry run unless --apply: shows what it would do and changes nothing in AWS or ~/.kube/config (read-only checks only).
# Deletes only: apps and disks inside cluster quantumapps-dev-digit (kube context checked), the record
# digit.quantumapps.in, the quantumapps-dev-digit-* buckets and lock table, and what is in this Terraform state.
# Any failed check or read stops the script instead of being treated as "nothing there".
# Runs from a local terminal (not CloudShell) as qapps_devops_user or qapps_admin_user (profile aws-dev),
# the two users pinned as cluster admins in Terraform.
#
# Needs: aws, jq, kubectl, helm (+ helm-diff, helm-secrets), helmfile, terraform.
# Secrets come from AWS Secrets Manager, which this script does not delete: the database password from
# digit_dev_db_secret (for terraform destroy), and the Helm secrets from digit_dev_app_secret, written to
# saas-partner-template/environments/dev-secrets.yaml (gitignored, mode 600) for helmfile and removed on exit.
#
#   ./infra-as-code/terraform/scripts/cleanup_digit_dev.sh dev            # dry run
#   ./infra-as-code/terraform/scripts/cleanup_digit_dev.sh dev --apply    # delete
set -euo pipefail

export AWS_PROFILE="${AWS_PROFILE:-aws-dev}" AWS_REGION="${AWS_REGION:-us-west-2}" AWS_PAGER=""   # no pager prompts
cd "$(dirname "$0")/../../.."   # repo root

ENV_NAME="${1:-}"; APPLY=false
[[ "$ENV_NAME" == dev ]] || { echo "usage: $0 dev [--apply]" >&2; exit 1; }
case "${2:-}" in --apply) APPLY=true ;; "") ;; *) echo "usage: $0 dev [--apply]" >&2; exit 1 ;; esac

ACCOUNT="401172147355"
ALLOWED_ARNS="arn:aws:iam::${ACCOUNT}:user/qapps_devops_user arn:aws:iam::${ACCOUNT}:user/qapps_admin_user"
CLUSTER="quantumapps-dev-digit"
FILES_BUCKET="quantumapps-dev-digit-files-${ACCOUNT}"
SES_USER="${CLUSTER}-ses-smtp"
STATE_BUCKET="quantumapps-dev-digit-tf-state-${ACCOUNT}"
LOCK_TABLE="$STATE_BUCKET"
ZONE_ID="Z04816891J2YYYADQT0PN"          # quantumapps.in
DNS_NAME="digit.quantumapps.in."
CLUSTER_ARN="arn:aws:eks:${AWS_REGION}:${ACCOUNT}:cluster/${CLUSTER}"
KUBE_CONTEXT="$CLUSTER_ARN"   # or the alias ${CLUSTER} (aws eks update-kubeconfig --alias); picked below
TF_DIR="infra-as-code/terraform/aws"
APPS_DIR="saas-partner-template"
DB_SECRET="digit_dev_db_secret"
APP_SECRET="digit_dev_app_secret"
SECRETS_FILE="${APPS_DIR}/environments/dev-secrets.yaml"
export DIGIT_ENV="$ENV_NAME"

run() { if $APPLY; then "$@"; else echo "   (dry run) $*"; fi; }
step() { echo; echo "== $* =="; }

# ---------------------------------------------------------------------------------------------
step "0. Safety checks"
for t in aws jq kubectl helm helmfile git terraform; do
    command -v "$t" >/dev/null || { echo "❌ $t not found" >&2; exit 1; }
done
PLUGINS=$(helm plugin list) || { echo "❌ helm cannot list its plugins" >&2; exit 1; }
for pl in diff secrets; do
    awk -v p="$pl" '$1==p{f=1} END{exit !f}' <<<"$PLUGINS" || { echo "❌ helm plugin ${pl} not installed" >&2; exit 1; }
done
WHO=$(aws sts get-caller-identity --query Arn --output text)
[[ " ${ALLOWED_ARNS} " == *" ${WHO} "* ]] || { echo "❌ Running as ${WHO}, expected one of: ${ALLOWED_ARNS}" >&2; exit 1; }
[[ "$AWS_REGION" == us-west-2 ]] || { echo "❌ Region ${AWS_REGION}, expected us-west-2" >&2; exit 1; }
export TF_VAR_db_password
TF_VAR_db_password="$(aws secretsmanager get-secret-value --secret-id "$DB_SECRET" --query SecretString --output text | jq -r .password)" \
    || { echo "❌ Cannot read ${DB_SECRET} from Secrets Manager (terraform destroy needs the database password)" >&2; exit 1; }
[[ -n "$TF_VAR_db_password" && "$TF_VAR_db_password" != null ]] || { echo "❌ ${DB_SECRET} has no password" >&2; exit 1; }
ZONE_NAME=$(aws route53 get-hosted-zone --id "$ZONE_ID" --query HostedZone.Name --output text) || { echo "❌ Cannot read hosted zone ${ZONE_ID}" >&2; exit 1; }
[[ "$ZONE_NAME" == quantumapps.in. ]] || { echo "❌ Zone ${ZONE_ID} is ${ZONE_NAME}, expected quantumapps.in." >&2; exit 1; }
echo "✅ ${WHO} | ${AWS_REGION} | cluster ${CLUSTER} | zone ${ZONE_NAME} | $($APPLY && echo APPLY || echo 'DRY RUN')"

CLUSTER_UP=false
# Only "ResourceNotFoundException" means the cluster is gone; any other error stops the script.
if CLUSTER_ERR=$(aws eks describe-cluster --name "$CLUSTER" 2>&1 >/dev/null); then
    CLUSTER_UP=true
    CTXS=$(kubectl config get-contexts -o name) || { echo "❌ kubectl cannot read ~/.kube/config" >&2; exit 1; }
    grep -qxF "$KUBE_CONTEXT" <<<"$CTXS" || ! grep -qxF "$CLUSTER" <<<"$CTXS" || KUBE_CONTEXT="$CLUSTER"
    if ! grep -qxF "$KUBE_CONTEXT" <<<"$CTXS"; then
        echo "❌ No kubeconfig entry for ${CLUSTER}. Run: aws eks update-kubeconfig --name ${CLUSTER} --region ${AWS_REGION}" >&2; exit 1
    fi
    [[ "$(kubectl config current-context)" == "$KUBE_CONTEXT" ]] || {
        echo "❌ kubectl points at $(kubectl config current-context). Run: kubectl config use-context ${KUBE_CONTEXT}" >&2; exit 1; }
    echo "✅ kubectl context ${KUBE_CONTEXT}"
elif grep -q ResourceNotFoundException <<<"$CLUSTER_ERR"; then
    echo "ℹ️  Cluster ${CLUSTER} not found: skipping the in-cluster parts of steps 1-3."
else
    echo "❌ Cannot check cluster ${CLUSTER}: ${CLUSTER_ERR}" >&2; exit 1
fi

# ---------------------------------------------------------------------------------------------
step "1. DIGIT apps (helmfile destroy, reverse order)"
if $CLUSTER_UP; then
    # A failed read must stop the script, not look like "nothing installed" (that would skip the deletes).
    RELEASES=$(helm list -A -a --short) || { echo "❌ helm cannot read the cluster (login or network problem). Nothing deleted; fix access and re-run." >&2; exit 1; }
    if [[ -z "$RELEASES" ]]; then
        echo "✅ No Helm releases installed"
    else
        echo "$RELEASES" | sed 's/^/   installed: /'
        git check-ignore -q "$SECRETS_FILE" || { echo "❌ ${SECRETS_FILE} is not gitignored; not writing secrets there" >&2; exit 1; }
        ( umask 077; aws secretsmanager get-secret-value --secret-id "$APP_SECRET" --query SecretString --output text > "$SECRETS_FILE" ) \
            || { rm -f "$SECRETS_FILE"; echo "❌ Cannot read ${APP_SECRET} from Secrets Manager (helmfile needs the secrets file)" >&2; exit 1; }
        trap 'rm -f "$SECRETS_FILE"' EXIT
        for p in studio lpms core backbone; do
            if $APPLY; then
                (cd "$APPS_DIR" && helmfile -l "product=${p}" destroy)
            else
                # Dry run: a read-only helmfile list proves the labels, environment and secrets file work.
                LIST=$(cd "$APPS_DIR" && helmfile -l "product=${p}" list) || { echo "❌ helmfile cannot read product ${p}" >&2; exit 1; }
                echo "   (dry run) helmfile -l product=${p} destroy: $(awk '$1!="NAME" && $3=="true" && $4=="true"' <<<"$LIST" | wc -l) release(s)"
            fi
        done
        if $APPLY; then
            LEFT_REL=$(helm list -A -a --short) || { echo "❌ helm cannot read the cluster" >&2; exit 1; }
            [[ -z "$LEFT_REL" ]] || { echo "❌ Helm releases still installed:" >&2; echo "$LEFT_REL" >&2; exit 1; }
            echo "✅ All Helm releases removed"
        fi
    fi
fi

# ---------------------------------------------------------------------------------------------
# pv_left: number of PersistentVolumes whose claim was outside kube-system (fails if kubectl fails).
pv_left() {
    local out
    out=$(kubectl get pv -o jsonpath='{range .items[*]}{.spec.claimRef.namespace}{"\n"}{end}') || return 1
    grep -v '^kube-system$' <<<"$out" | grep -c . || true
}
step "2. App disks (PersistentVolumeClaims outside kube-system)"
if $CLUSTER_UP; then
    PVC_LIST=$(kubectl get pvc -A --no-headers -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name) || { echo "❌ kubectl cannot list disks (PVCs). Fix access and re-run." >&2; exit 1; }
    PVCS=$(awk '$1!="kube-system"' <<<"$PVC_LIST")
    if [[ -z "$PVCS" ]]; then echo "✅ No PVCs"; else
        echo "$PVCS" | sed 's/^/   /'
        while read -r ns name; do run kubectl -n "$ns" delete pvc "$name" --ignore-not-found --wait=true --timeout=5m; done <<<"$PVCS"
        if $APPLY; then
            for _ in $(seq 1 30); do
                left=$(pv_left) || { echo "❌ kubectl cannot list volumes (PVs)" >&2; exit 1; }
                [[ "$left" -eq 0 ]] && break; echo "   waiting for ${left} volume(s) to be released..."; sleep 10
            done
            left=$(pv_left) || { echo "❌ kubectl cannot list volumes (PVs)" >&2; exit 1; }
            [[ "$left" -eq 0 ]] || { echo "❌ ${left} PersistentVolume(s) still present: kubectl get pv" >&2; exit 1; }
            echo "✅ App disks deleted"
        fi
    fi
fi

# ---------------------------------------------------------------------------------------------
step "3. Load balancers made by Kubernetes"
if $CLUSTER_UP; then
    # lb_svcs: LoadBalancer services in the cluster as namespace/name (fails if kubectl fails).
    lb_svcs() {
        local s
        s=$(kubectl get svc -A --no-headers) || return 1
        awk '$3=="LoadBalancer"{print $1"/"$2}' <<<"$s"
    }
    LB_SVCS=$(lb_svcs) || { echo "❌ kubectl cannot list services. Fix access and re-run." >&2; exit 1; }
    if $APPLY && [[ -n "$LB_SVCS" ]]; then
        # Kubernetes keeps the service (Terminating) until its load balancer is deleted: wait up to 5 minutes.
        for _ in $(seq 1 30); do
            echo "   waiting for LoadBalancer service(s) to be removed: $(tr '\n' ' ' <<<"$LB_SVCS")"; sleep 10
            LB_SVCS=$(lb_svcs) || { echo "❌ kubectl cannot list services. Fix access and re-run." >&2; exit 1; }
            [[ -z "$LB_SVCS" ]] && break
        done
    fi
    if [[ -n "$LB_SVCS" ]]; then
        echo "$LB_SVCS" | sed 's/^/   still a LoadBalancer service: /'
        $APPLY && { echo "❌ A LoadBalancer service is still there after 5 minutes; step 1 did not remove it." >&2; exit 1; }
    else
        echo "✅ No LoadBalancer services"
    fi
fi
LB_ARNS=$(aws resourcegroupstaggingapi get-resources --resource-type-filters elasticloadbalancing:loadbalancer \
    --tag-filters "Key=kubernetes.io/cluster/${CLUSTER},Values=owned" --query 'ResourceTagMappingList[].ResourceARN' --output text)
[[ -n "$LB_ARNS" && "$LB_ARNS" != "None" ]] && echo "   load balancer still in AWS (Kubernetes deletes it when its service is removed): ${LB_ARNS}" || echo "✅ No load balancer tagged for ${CLUSTER}"
# lb_exists <arn>: 0 = still in AWS, 1 = deleted (classic ELB, or ALB/NLB); any other error stops the script.
lb_exists() {
    local arn=$1 err
    if [[ "${arn#*:loadbalancer/}" == */* ]]; then
        err=$(aws elbv2 describe-load-balancers --load-balancer-arns "$arn" 2>&1 >/dev/null) && return 0
    else
        err=$(aws elb describe-load-balancers --load-balancer-names "${arn##*/}" 2>&1 >/dev/null) && return 0
    fi
    grep -qE 'LoadBalancerNotFound|AccessPointNotFound' <<<"$err" && return 1
    echo "❌ Cannot check load balancer ${arn##*/}: ${err}" >&2; exit 1
}
if $APPLY && [[ -n "$LB_ARNS" && "$LB_ARNS" != "None" ]]; then
    for arn in $LB_ARNS; do
        for _ in $(seq 1 30); do
            lb_exists "$arn" || break
            echo "   waiting for ${arn##*/} to be deleted..."; sleep 10
        done
        lb_exists "$arn" && { echo "❌ Load balancer ${arn##*/} still exists after 5 minutes; stopping before terraform destroy." >&2; exit 1; }
        echo "✅ Load balancer ${arn##*/} deleted"
    done
fi

# ---------------------------------------------------------------------------------------------
step "4. DNS record ${DNS_NAME} (zone quantumapps.in only)"
RECORDS=$(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
    --query "ResourceRecordSets[?Name=='${DNS_NAME}']" --output json)
REC_COUNT=$(jq length <<<"$RECORDS")
if [[ "$REC_COUNT" -eq 0 ]]; then
    echo "✅ No record ${DNS_NAME}"
else
    jq -r '.[] | "   \(.Name) \(.Type) -> \(.AliasTarget.DNSName // ([.ResourceRecords[]?.Value]|join(",")))"' <<<"$RECORDS"
    BATCH=$(jq -c '{Changes: [ .[] | {Action: "DELETE", ResourceRecordSet: .} ]}' <<<"$RECORDS")
    run aws route53 change-resource-record-sets --hosted-zone-id "$ZONE_ID" --change-batch "$BATCH" --query 'ChangeInfo.Status' --output text
fi

# ---------------------------------------------------------------------------------------------
# bucket_exists <bucket>: 0 = exists, 1 = not found; any other error stops the script.
bucket_exists() {
    local err
    err=$(aws s3api head-bucket --bucket "$1" 2>&1 >/dev/null) && return 0
    grep -qE '404|Not Found|NoSuchBucket' <<<"$err" && return 1
    echo "❌ Cannot check bucket $1: ${err}" >&2; exit 1
}

# empty_bucket <bucket>: deletes every object version and delete marker, 1000 at a time.
empty_bucket() {
    local b=$1 page n out page_count
    if ! bucket_exists "$b"; then echo "✅ Bucket ${b} not found"; return 0; fi
    n=$(aws s3api list-object-versions --bucket "$b" --output json | jq '[(.Versions // [])[], (.DeleteMarkers // [])[]] | length')
    echo "   ${b}: ${n} object version(s) / delete marker(s)"
    $APPLY || { [[ "$n" -eq 0 ]] || echo "   (dry run) would delete all of them"; return 0; }
    while :; do
        page=$(aws s3api list-object-versions --bucket "$b" --max-keys 1000 --no-paginate --output json \
            | jq -c '{Objects: [(.Versions // [])[], (.DeleteMarkers // [])[] | {Key, VersionId}], Quiet: true}')
        page_count=$(jq '.Objects | length' <<<"$page")
        [[ "$page_count" -eq 0 ]] && break
        # delete-objects exits 0 even when some keys fail; the failures are in .Errors (Quiet mode returns only errors).
        out=$(aws s3api delete-objects --bucket "$b" --delete "$page" --output json)
        if [[ -n "$out" ]] && ! jq -e '(.Errors // []) | length == 0' <<<"$out" >/dev/null; then
            echo "❌ Some objects in ${b} could not be deleted: $(jq -c '.Errors' <<<"$out")" >&2; exit 1
        fi
    done
    echo "✅ ${b} emptied"
}

step "5. Files bucket ${FILES_BUCKET}"
empty_bucket "$FILES_BUCKET"

# ---------------------------------------------------------------------------------------------
step "5b. Access keys of IAM user ${SES_USER}"
# Only "NoSuchEntity" means the user is gone; any other error stops the script.
if SES_KEYS=$(aws iam list-access-keys --user-name "$SES_USER" --query 'AccessKeyMetadata[].AccessKeyId' --output text 2>"/tmp/ses-keys.err.$$"); then
    rm -f "/tmp/ses-keys.err.$$"
    if [[ -z "$SES_KEYS" || "$SES_KEYS" == None ]]; then
        echo "✅ No access keys on ${SES_USER}"
    else
        for key in $SES_KEYS; do
            echo "   access key ${key:0:8}… on ${SES_USER}"
            run aws iam delete-access-key --user-name "$SES_USER" --access-key-id "$key"
        done
        $APPLY && echo "✅ Access keys deleted (terraform destroy removes the user)"
    fi
elif grep -q NoSuchEntity "/tmp/ses-keys.err.$$"; then
    rm -f "/tmp/ses-keys.err.$$"; echo "✅ No user ${SES_USER}"
else
    echo "❌ Cannot list access keys of ${SES_USER}: $(cat "/tmp/ses-keys.err.$$")" >&2; rm -f "/tmp/ses-keys.err.$$"; exit 1
fi

# ---------------------------------------------------------------------------------------------
step "6. terraform destroy (${TF_DIR})"
if ! bucket_exists "$STATE_BUCKET"; then
    echo "ℹ️  State bucket ${STATE_BUCKET} not found: skipping terraform destroy (this script deletes it only after a successful destroy; step 9 lists anything left)"
elif $APPLY; then
    terraform -chdir="$TF_DIR" init -input=false >/dev/null
    terraform -chdir="$TF_DIR" destroy -input=false -auto-approve
    LEFT=$(terraform -chdir="$TF_DIR" state list | wc -l)
    [[ "$LEFT" -eq 0 ]] || { echo "❌ ${LEFT} resource(s) still in Terraform state; state storage kept." >&2; exit 1; }
    echo "✅ Terraform state is empty"
else
    terraform -chdir="$TF_DIR" init -input=false >/dev/null
    # -lock=false: the dry run only reads; it must not write a lock entry to the DynamoDB table.
    PLAN=$(terraform -chdir="$TF_DIR" plan -destroy -lock=false -input=false -no-color) || { echo "❌ terraform plan failed (see the error above)" >&2; exit 1; }
    grep -E '^Plan:|No changes' <<<"$PLAN" | sed 's/^/   /' || true
fi

# ---------------------------------------------------------------------------------------------
step "7. State storage ${STATE_BUCKET} + lock table"
empty_bucket "$STATE_BUCKET"
if bucket_exists "$STATE_BUCKET"; then run aws s3api delete-bucket --bucket "$STATE_BUCKET"; fi
# table_exists <name>: 0 = exists, 1 = not found; any other error stops the script.
table_exists() {
    local err
    err=$(aws dynamodb describe-table --table-name "$1" 2>&1 >/dev/null) && return 0
    grep -q ResourceNotFoundException <<<"$err" && return 1
    echo "❌ Cannot check table $1: ${err}" >&2; exit 1
}
if table_exists "$LOCK_TABLE"; then
    run aws dynamodb delete-table --table-name "$LOCK_TABLE" --query 'TableDescription.TableStatus' --output text
else
    echo "✅ Table ${LOCK_TABLE} not found"
fi

# ---------------------------------------------------------------------------------------------
step "8. ~/.kube/config entry for ${CLUSTER}"
CTXS=$(kubectl config get-contexts -o name) || { echo "❌ kubectl cannot read ~/.kube/config" >&2; exit 1; }
# update-kubeconfig names the cluster and user entries by ARN, and the context by ARN or by --alias.
FOUND=false
for ctx in "$CLUSTER_ARN" "$CLUSTER"; do
    grep -qxF "$ctx" <<<"$CTXS" && { FOUND=true; run kubectl config delete-context "$ctx"; }
done
CLUSTERS=$(kubectl config get-clusters) || { echo "❌ kubectl cannot read ~/.kube/config" >&2; exit 1; }
grep -qxF "$CLUSTER_ARN" <<<"$CLUSTERS" && { FOUND=true; run kubectl config delete-cluster "$CLUSTER_ARN"; }
USERS=$(kubectl config get-users) || { echo "❌ kubectl cannot read ~/.kube/config" >&2; exit 1; }
grep -qxF "$CLUSTER_ARN" <<<"$USERS" && { FOUND=true; run kubectl config delete-user "$CLUSTER_ARN"; }
$FOUND || echo "✅ No kubeconfig entry"

# ---------------------------------------------------------------------------------------------
step "9. Leftover check (AppName=digit, ${AWS_REGION})"
$APPLY && sleep 30   # tag index catches up with the deletes
# The two Secrets Manager secrets stay on purpose: the next rebuild reads them.
aws resourcegroupstaggingapi get-resources --tag-filters Key=AppName,Values=digit \
    --query 'ResourceTagMappingList[].ResourceARN' --output text | tr '\t' '\n' | sed '/^$/d' \
    | grep -v ":secret:${DB_SECRET}-\|:secret:${APP_SECRET}-" | sed 's/^/   /' || true
echo "   kept for the next rebuild: Secrets Manager ${DB_SECRET}, ${APP_SECRET}"
if KMS=$(aws kms describe-key --key-id "alias/eks/${CLUSTER}" --query 'KeyMetadata.KeyState' --output text 2>&1); then
    echo "   KMS key (alias/eks/${CLUSTER}): ${KMS}"
elif grep -q NotFoundException <<<"$KMS"; then
    echo "   KMS alias alias/eks/${CLUSTER} is gone; the key should now be PendingDeletion (30-day AWS waiting period; listed above if still tagged)"
else
    echo "❌ Cannot check the KMS key: ${KMS}" >&2; exit 1
fi
aws logs describe-log-groups --log-group-name-prefix "/aws/eks/${CLUSTER}/" --query 'logGroups[].logGroupName' --output text | sed '/^$/d;s/^/   log group still there: /'
if $APPLY; then echo; echo "✅ Cleanup finished. Anything listed in step 9 other than the KMS key needs a look."
else echo; echo "Dry run: nothing changed. Re-run with --apply."; fi
