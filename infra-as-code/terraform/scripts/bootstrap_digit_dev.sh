#!/bin/bash
# infra-as-code/terraform/scripts/bootstrap_digit_dev.sh dev --tenant <name> --email <address> [--no-admin-email-code] [--apply]
#
# After `helmfile apply`, makes the DIGIT dev trial usable: the data and Keycloak setup that the
# charts do not do. Each step checks first and changes only what is missing, so a re-run is safe.
#   1. Live settings that come from dev.yaml (otp notify address, Redis host of mdms-v2 and
#      ui-access-control, the ingress security header). Report only; a mismatch means helmfile
#      apply has not run. The ingress controller is restarted when its header is stale, because it
#      does not reload the add-headers ConfigMap by itself.
#   2. Platform tenant "default": its schema in otp, notify and notification (/internal/migrate),
#      then notify templates, provider mappings and otp configs (seed-defaults.sh from the account image).
#      Every tenant falls back to it for e-mail templates; without it sign-up codes cannot be sent.
#   3. The tenant: created through the account API when it does not exist. LPMS accepts only letters,
#      digits and _ in a tenant code, so the name has no hyphen. Its temporary admin password cannot be
#      e-mailed while notify has no working mail provider: set it in Keycloak (realm <TENANT>, Users).
#   4. Keycloak client auth-server of the tenant realm: its secret set to the one license-certificate
#      uses (Secret lpms/license-certificate), and its service account given realm-admin, which LPMS
#      uses to set up each certificate type at go-live.
#   5. LPMS onboarding (tables, sign-in settings, translations, themes, ID formats, registries), then
#      the four access-control steps (Keycloak resources, roles and policies, permissions, menus).
#      Run with the auth-server token; the service account holds SUPERUSER and ADMIN only for this step.
#   6. --no-admin-email-code: turns off the e-mail code step of the realm's Admin flow (dev only,
#      while e-mail does not deliver). Without it the step is left as it is.
#  6b. Roles of the tenant admin (--email): ADMIN, EMPLOYEE, LPMS_SYSTEM_ADMIN and SUPERUSER, so one
#      sign-in opens the admin and employee screens. The account service gives only some of them.
#   7. Check: the tenant's admin menu entries exist in MDMS.
#
# Dry run unless --apply: reads and reports, changes nothing. Any failed check stops the script.
# Runs from a local terminal with access to cluster quantumapps-dev-digit (profile aws-dev).
# Secrets (Keycloak admin, client secrets, tokens) are read from the cluster and never printed.
#
# Needs: kubectl, curl, jq.
#
#   ./infra-as-code/terraform/scripts/bootstrap_digit_dev.sh dev --tenant quantumapps --email someone@quantumapps.ai
#   ./infra-as-code/terraform/scripts/bootstrap_digit_dev.sh dev --tenant quantumapps --email someone@quantumapps.ai --no-admin-email-code --apply
set -euo pipefail

export AWS_PROFILE="${AWS_PROFILE:-aws-dev}" AWS_REGION="${AWS_REGION:-us-west-2}" AWS_PAGER=""

usage() { echo "usage: $0 dev --tenant <name> --email <address> [--no-admin-email-code] [--apply]" >&2; exit 1; }
[[ "${1:-}" == dev ]] || usage; shift
APPLY=false; TENANT_NAME=""; EMAIL=""; NO_ADMIN_EMAIL_CODE=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --apply) APPLY=true ;;
        --tenant) TENANT_NAME="${2:-}"; shift ;;
        --email) EMAIL="${2:-}"; shift ;;
        --no-admin-email-code) NO_ADMIN_EMAIL_CODE=true ;;
        *) usage ;;
    esac
    shift
done
[[ -n "$TENANT_NAME" && -n "$EMAIL" ]] || usage
[[ "$TENANT_NAME" =~ ^[a-z][a-z0-9_]{1,40}$ ]] || { echo "❌ tenant name: lowercase letters, digits and _ only (LPMS rejects hyphens)" >&2; exit 1; }
[[ "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || { echo "❌ not an e-mail address: $EMAIL" >&2; exit 1; }
TENANT=$(echo "$TENANT_NAME" | tr '[:lower:]' '[:upper:]')    # account derives the code by upper-casing the name

SITE="https://digit.quantumapps.in"
KC="$SITE/keycloak"
CLUSTER="quantumapps-dev-digit"
ARN_CONTEXT="arn:aws:eks:${AWS_REGION}:401172147355:cluster/${CLUSTER}"

run() { if $APPLY; then "$@"; else echo "   (dry run) $*"; fi; }
step() { echo; echo "== $* =="; }
ok() { echo "   ✅ $*"; }
todo() { echo "   ➜ $*"; }
die() { echo "❌ $*" >&2; exit 1; }

WORK=$(mktemp -d); chmod 700 "$WORK"
PF_PIDS=""
cleanup() {
    for p in $PF_PIDS; do kill "$p" 2>/dev/null || true; done
    rm -rf "$WORK"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------------------------
step "0. Safety checks"
for t in kubectl curl jq; do command -v "$t" >/dev/null || die "$t not found"; done
if [[ -n "${KUBE_CONTEXT:-}" ]]; then :
elif kubectl config get-contexts -o name | grep -qx "$ARN_CONTEXT"; then KUBE_CONTEXT="$ARN_CONTEXT"
elif kubectl config get-contexts -o name | grep -qx "$CLUSTER"; then KUBE_CONTEXT="$CLUSTER"
else die "no kube context for $CLUSTER (aws eks update-kubeconfig --name $CLUSTER --alias $CLUSTER)"; fi
k() { kubectl --context "$KUBE_CONTEXT" "$@"; }
SERVER=$(k config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
k -n egov get deploy account >/dev/null || die "cannot read cluster $CLUSTER with context $KUBE_CONTEXT"
ok "cluster $CLUSTER ($SERVER), context $KUBE_CONTEXT"
$APPLY && echo "   mode: APPLY" || echo "   mode: dry run (nothing is changed)"

# Port-forward a service to a free local port; prints the port.
forward() {   # namespace service
    local port=$((20000 + RANDOM % 20000))
    k -n "$1" port-forward "svc/$2" "$port:8080" >/dev/null 2>&1 &
    PF_PIDS="$PF_PIDS $!"
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        curl -s -o /dev/null "http://127.0.0.1:$port/" && { echo "$port"; return; }
        sleep 1
    done
    die "port-forward to $1/$2 did not come up"
}

secret() {   # namespace name key  -> value, never echoed by callers
    k -n "$1" get secret "$2" -o go-template="{{index .data \"$3\" | base64decode}}"
}

kc_admin_token() {
    local u p
    u=$(secret egov kc-admin username); p=$(secret egov kc-admin password)
    curl -sf "$KC/realms/master/protocol/openid-connect/token" \
        --data-urlencode grant_type=password --data-urlencode client_id=admin-cli \
        --data-urlencode "username=$u" --data-urlencode "password=$p" | jq -r .access_token
}

# ---------------------------------------------------------------------------------------------
step "1. Settings from dev.yaml"
DRIFT=false
otp_notify=$(k -n egov get deploy otp -o json | jq -r '.spec.template.spec.containers[0].env[] | select(.name=="NOTIFY_BASE_URL") | (.value // .valueFrom.configMapKeyRef.key)')
case "$otp_notify" in notify|http://notify.egov:8080/) ok "otp sends through notify ($otp_notify)" ;; *) todo "otp NOTIFY_BASE_URL is '$otp_notify', dev.yaml sets key notify: run helmfile apply"; DRIFT=true ;; esac
mdms_redis=$(k -n egov get deploy mdms-v2 -o json | jq -r '[.spec.template.spec.containers[0].env[] | select(.name=="SPRING_REDIS_HOST")] | length')
[[ "$mdms_redis" -ge 1 ]] && ok "mdms-v2 has SPRING_REDIS_HOST" || { todo "mdms-v2 has no SPRING_REDIS_HOST (image default redis.backbone does not exist): run helmfile apply"; DRIFT=true; }
uiac_redis=$(k -n lpms get deploy ui-access-control -o json | jq -r '.spec.template.spec.containers[0].env[] | select(.name=="REDIS_HOST") | .value')
[[ "$uiac_redis" == valkey.backbone ]] && ok "ui-access-control Redis host valkey.backbone" || { todo "ui-access-control REDIS_HOST is '$uiac_redis': run helmfile apply"; DRIFT=true; }
cm_csp=$(k -n backbone get cm ingress-nginx-custom-add-headers -o json | jq -r '.data["Content-Security-Policy"] // ""')
live_csp=$(curl -s -D - -o /dev/null "$SITE/keycloak/admin/master/console/" | tr -d '\r' | sed -n 's/^[Cc]ontent-[Ss]ecurity-[Pp]olicy: //p')
if [[ "$cm_csp" != *"frame-ancestors 'self'"* ]]; then
    todo "ingress header still allows frames from *.digit.org only: run helmfile apply"; DRIFT=true
elif [[ "$live_csp" != *"frame-ancestors 'self'"* ]]; then
    todo "ingress controller serves an old header: restarting it"
    run k -n backbone rollout restart deploy/ingress-nginx-controller
    run k -n backbone rollout status deploy/ingress-nginx-controller --timeout=180s
else
    ok "ingress header allows same-site frames (Keycloak console)"
fi
$DRIFT && echo "   (the steps below run anyway; sign-up e-mail and menus fail until helmfile apply has run)"

# ---------------------------------------------------------------------------------------------
step "2. Platform tenant 'default'"
NOTIFY_PORT=$(forward egov notify)
OTP_PORT=$(forward egov otp)
NOTIFICATION_PORT=$(forward egov notification)
have_templates=$(curl -s "http://127.0.0.1:$NOTIFY_PORT/notify/v3/notification-configs?limit=50" -H 'X-Tenant-ID: default' \
    | jq -r '[.. | objects | select(has("templateCode")) | .templateCode] | index("otp-generic") != null' 2>/dev/null || echo false)
if [[ "$have_templates" == true ]]; then
    ok "notify templates for 'default' exist (otp-generic found)"
else
    todo "platform tenant not set up: /internal/migrate on otp, notify, notification + seed-defaults.sh"
    for svc_port in "otp:$OTP_PORT" "notify:$NOTIFY_PORT" "notification:$NOTIFICATION_PORT"; do
        svc=${svc_port%%:*}; port=${svc_port#*:}
        if $APPLY; then
            code=$(curl -s -o "$WORK/migrate.out" -w '%{http_code}' -X POST "http://127.0.0.1:$port/$svc/internal/migrate" \
                -H 'X-Tenant-ID: default' -H 'Content-Type: application/json' -d '{"tenantId":"default"}')
            [[ "$code" == 200 ]] && ok "$svc: schema 'default' ready" || die "$svc /internal/migrate answered $code: $(head -c 300 "$WORK/migrate.out")"
        else
            echo "   (dry run) POST $svc/internal/migrate  X-Tenant-ID: default"
        fi
    done
    if $APPLY; then
    k -n egov exec deploy/account -c account -- sh -c \
        'cd /tmp && rm -rf seedx && mkdir seedx && cd seedx && jar xf /opt/egov/app.jar BOOT-INF/classes/default-config/seed-defaults.sh && cat BOOT-INF/classes/default-config/seed-defaults.sh; cd /tmp && rm -rf seedx' \
        > "$WORK/seed-defaults.sh"
    grep -q 'notification-configs' "$WORK/seed-defaults.sh" || die "could not read seed-defaults.sh from the account image"
    sed -i.bak "s|/tmp/seed-|$WORK/seed-|g" "$WORK/seed-defaults.sh"
    bash "$WORK/seed-defaults.sh" "http://127.0.0.1:$NOTIFY_PORT/notify" default "http://127.0.0.1:$OTP_PORT/otp"
    else
        echo "   (dry run) run the account image's default-config/seed-defaults.sh for tenant default"
    fi
fi

# ---------------------------------------------------------------------------------------------
step "3. Tenant $TENANT"
tenants=$(curl -sf "$SITE/accounts/v3/tenants?size=100") || die "account API did not answer"
if echo "$tenants" | jq -e --arg c "$TENANT" '.tenants[] | select(.code==$c)' >/dev/null; then
    ok "tenant $TENANT exists"
else
    todo "creating tenant $TENANT_NAME (admin $EMAIL)"
    if $APPLY; then
        curl -sf -X POST "$SITE/accounts/v3/tenants" -H 'Content-Type: application/json' \
            -d "$(jq -n --arg n "$TENANT_NAME" --arg e "$EMAIL" '{name:$n,email:$e}')" \
            | jq -e --arg c "$TENANT" '.code==$c' >/dev/null || die "tenant create did not return code $TENANT"
        ok "tenant $TENANT created; set its admin password in Keycloak (realm $TENANT → Users → $EMAIL → Credentials)"
        echo "   waiting 30 s for the services to create its schemas"; sleep 30
    else
        echo "   (dry run) POST /accounts/v3/tenants {name: $TENANT_NAME, email: $EMAIL}"
        echo "   (dry run) the steps below need the tenant; they are reported as they would run"
    fi
fi
TENANT_EXISTS=$(curl -sf "$SITE/accounts/v3/tenants?size=100" | jq -r --arg c "$TENANT" '[.tenants[] | select(.code==$c)] | length')

# ---------------------------------------------------------------------------------------------
step "4. Keycloak client auth-server in realm $TENANT"
LC_SECRET=$(secret lpms license-certificate egov-keycloak-client-secret)
if [[ "$TENANT_EXISTS" == 0 ]]; then
    echo "   (dry run) would align the auth-server secret and grant its service account realm-admin"
else
    ADM=$(kc_admin_token); [[ -n "$ADM" && "$ADM" != null ]] || die "Keycloak admin sign-in failed (Secret egov/kc-admin)"
    RB="$KC/admin/realms/$TENANT"
    CID=$(curl -sf -H "Authorization: Bearer $ADM" "$RB/clients?clientId=auth-server" | jq -r '.[0].id')
    [[ -n "$CID" && "$CID" != null ]] || die "realm $TENANT has no client auth-server"
    code=$(curl -s -o /dev/null -w '%{http_code}' "$KC/realms/$TENANT/protocol/openid-connect/token" \
        --data-urlencode grant_type=client_credentials --data-urlencode client_id=auth-server --data-urlencode "client_secret=$LC_SECRET")
    if [[ "$code" == 200 ]]; then
        ok "auth-server secret matches license-certificate's"
    else
        todo "auth-server secret differs from license-certificate's (token $code): aligning it"
        if $APPLY; then
            curl -sf -H "Authorization: Bearer $ADM" "$RB/clients/$CID" | jq --arg s "$LC_SECRET" '.secret=$s' > "$WORK/client.json"
            curl -sf -X PUT -H "Authorization: Bearer $ADM" -H 'Content-Type: application/json' "$RB/clients/$CID" --data @"$WORK/client.json"
            rm -f "$WORK/client.json"; ok "secret aligned"
        else echo "   (dry run) PUT client auth-server secret"; fi
    fi
    SAU=$(curl -sf -H "Authorization: Bearer $ADM" "$RB/clients/$CID/service-account-user" | jq -r .id)
    RM=$(curl -sf -H "Authorization: Bearer $ADM" "$RB/clients?clientId=realm-management" | jq -r '.[0].id')
    if curl -sf -H "Authorization: Bearer $ADM" "$RB/users/$SAU/role-mappings/clients/$RM" | jq -e '.[] | select(.name=="realm-admin")' >/dev/null; then
        ok "auth-server service account has realm-admin"
    else
        todo "granting realm-admin to the auth-server service account"
        RA=$(curl -sf -H "Authorization: Bearer $ADM" "$RB/clients/$RM/roles/realm-admin" | jq -c '[{id,name}]')
        run curl -sf -X POST -H "Authorization: Bearer $ADM" -H 'Content-Type: application/json' "$RB/users/$SAU/role-mappings/clients/$RM" -d "$RA"
    fi
fi

# ---------------------------------------------------------------------------------------------
step "5. LPMS onboarding and access control for $TENANT"
if [[ "$TENANT_EXISTS" == 0 ]]; then
    echo "   (dry run) POST /license/onboarding/_onboard-tenant, then access-control _provision-scopes-and-resources,"
    echo "             _provision-roles-and-policies, _provision-permissions, _provision-ui-actions"
else
    LC_PORT=$(forward lpms license-certificate)
    MDMS_PORT=$(forward egov mdms-v2)
    nodes=$(curl -s "http://127.0.0.1:$MDMS_PORT/mdms-v2/v2?schemaCode=ui-access.UiNode&limit=100" \
        -H "X-Tenant-ID: $TENANT" -H 'X-Client-ID: ui-access-control' | jq -r '.mdms | length' 2>/dev/null || echo 0)
    if [[ "$nodes" -gt 0 ]]; then
        ok "$TENANT already onboarded ($nodes menu entries); onboarding and access control are re-run only with --apply"
    else
        todo "$TENANT not onboarded (no menu entries)"
    fi
    if $APPLY; then
        ADMIN_ROLES=$(curl -sf -H "Authorization: Bearer $ADM" "$RB/roles" | jq -c '[.[] | select(.name=="SUPERUSER" or .name=="ADMIN") | {id,name}]')
        curl -sf -X POST -H "Authorization: Bearer $ADM" -H 'Content-Type: application/json' "$RB/users/$SAU/role-mappings/realm" -d "$ADMIN_ROLES"
        revoke() { local t; t=$(kc_admin_token); curl -s -o /dev/null -X DELETE -H "Authorization: Bearer $t" -H 'Content-Type: application/json' "$RB/users/$SAU/role-mappings/realm" -d "$ADMIN_ROLES"; }
        trap 'revoke; cleanup' EXIT
        TOK=$(curl -sf "$KC/realms/$TENANT/protocol/openid-connect/token" --data-urlencode grant_type=client_credentials \
            --data-urlencode client_id=auth-server --data-urlencode "client_secret=$LC_SECRET" | jq -r .access_token)
        hdr=(-H 'Content-Type: application/json' -H "X-Tenant-ID: $TENANT" -H "X-User-Id: $EMAIL" -H "Authorization: Bearer $TOK")
        curl -s -m 900 -X POST "http://127.0.0.1:$LC_PORT/license/onboarding/_onboard-tenant" "${hdr[@]}" \
            -d "$(jq -n --arg o "$TENANT_NAME" '{account:{orgName:$o},selectedTheme:"teal",languages:["en_IN"],selectedLanguage:"en_IN"}')" \
            > "$WORK/onboard.json"
        jq -e .steps "$WORK/onboard.json" >/dev/null || die "onboarding failed: $(head -c 400 "$WORK/onboard.json")"
        jq -r '.steps | to_entries[] | "   " + (if (.value|tostring|test("FAILED")) then "⚠️ " else "✅ " end) + .key + ": " + (.value|tostring|.[0:110])' "$WORK/onboard.json"
        for s in _provision-scopes-and-resources _provision-roles-and-policies _provision-permissions _provision-ui-actions; do
            curl -s -m 600 -X POST "http://127.0.0.1:$LC_PORT/license/access-control/$s" "${hdr[@]}" -d '{}' > "$WORK/ac.json"
            fails=$(jq -r '[(.steps // {}) | to_entries[] | select(.value|tostring|test("FAILED"))] | length' "$WORK/ac.json" 2>/dev/null || echo "?")
            if jq -e '.code' "$WORK/ac.json" >/dev/null 2>&1; then die "$s: $(jq -r '.code + ": " + .message' "$WORK/ac.json")"; fi
            [[ "$fails" == 0 ]] && ok "$s" || die "$s: $fails failed steps ($(jq -c '.summary // {}' "$WORK/ac.json" | head -c 300))"
        done
        revoke; trap cleanup EXIT
        ok "auth-server service account back to its own roles (SUPERUSER and ADMIN removed)"
    else
        echo "   (dry run) onboarding + 4 access-control steps (auth-server token, SUPERUSER/ADMIN held for the run only)"
    fi
fi

# ---------------------------------------------------------------------------------------------
step "6. Admin e-mail code step (realm $TENANT)"
if [[ "$TENANT_EXISTS" == 0 ]]; then
    echo "   (dry run) left as the realm sets it unless --no-admin-email-code"
else
    ADM=$(kc_admin_token)
    FLOW=$(curl -sf -H "Authorization: Bearer $ADM" "$RB" | jq -r .browserFlow)
    FE=$(jq -rn --arg f "$FLOW" '$f|@uri')
    curl -sf -H "Authorization: Bearer $ADM" "$RB/authentication/flows/$FE/executions" > "$WORK/flow.json"
    ADMIN_OTP=$(jq -c 'reduce .[] as $e ({in:false,hit:null};
        if $e.level==1 then .in=($e.displayName=="Admin Flow")
        elif (.in and $e.providerId=="otp-email-authenticator" and .hit==null) then .hit=$e else . end) | .hit' "$WORK/flow.json")
    if [[ "$ADMIN_OTP" == null ]]; then
        ok "flow '$FLOW' has no admin e-mail code step"
    else
        req=$(echo "$ADMIN_OTP" | jq -r .requirement)
        if ! $NO_ADMIN_EMAIL_CODE; then
            ok "admin e-mail code step is $req (unchanged; --no-admin-email-code turns it off)"
        elif [[ "$req" == DISABLED ]]; then
            ok "admin e-mail code step is off"
        else
            todo "turning the admin e-mail code step off (was $req)"
            run curl -sf -X PUT -H "Authorization: Bearer $ADM" -H 'Content-Type: application/json' \
                "$RB/authentication/flows/$FE/executions" -d "$(echo "$ADMIN_OTP" | jq -c '.requirement="DISABLED"')"
        fi
    fi
fi

# ---------------------------------------------------------------------------------------------
step "6b. Roles of $EMAIL (realm $TENANT)"
ADMIN_USER_ROLES="ADMIN EMPLOYEE LPMS_SYSTEM_ADMIN SUPERUSER"
if [[ "$TENANT_EXISTS" == 0 ]]; then
    echo "   (dry run) grant $ADMIN_USER_ROLES to $EMAIL once the tenant exists"
else
    ADM=$(kc_admin_token)
    UID_=$(curl -sf -H "Authorization: Bearer $ADM" "$RB/users?email=$(jq -rn --arg e "$EMAIL" '$e|@uri')&exact=true" | jq -r '.[0].id // empty')
    [[ -n "$UID_" ]] || die "realm $TENANT has no user $EMAIL (the account service makes it with the tenant)"
    HAVE=$(curl -sf -H "Authorization: Bearer $ADM" "$RB/users/$UID_/role-mappings/realm" | jq -r '[.[].name] | join(" ")')
    MISSING=""; for r in $ADMIN_USER_ROLES; do [[ " $HAVE " == *" $r "* ]] || MISSING="$MISSING $r"; done
    if [[ -z "$MISSING" ]]; then
        ok "$EMAIL has $ADMIN_USER_ROLES"
    else
        todo "granting$MISSING to $EMAIL"
        GRANT=$(curl -sf -H "Authorization: Bearer $ADM" "$RB/roles" | jq -c --arg m "$MISSING" '($m | split(" ") | map(select(. != ""))) as $w | [.[] | select(.name as $n | $w | index($n)) | {id,name}]')
        [[ $(jq length <<<"$GRANT") -eq $(wc -w <<<"$MISSING") ]] || die "realm $TENANT lacks some of:$MISSING (has LPMS onboarding run?)"
        run curl -sf -X POST -H "Authorization: Bearer $ADM" -H 'Content-Type: application/json' "$RB/users/$UID_/role-mappings/realm" -d "$GRANT"
    fi
fi

# ---------------------------------------------------------------------------------------------
step "7. Check"
if [[ "$TENANT_EXISTS" == 0 ]]; then
    echo "   (dry run) tenant does not exist yet"
else
    MDMS_PORT=${MDMS_PORT:-$(forward egov mdms-v2)}
    nodes=$(curl -s "http://127.0.0.1:$MDMS_PORT/mdms-v2/v2?schemaCode=ui-access.UiNode&limit=100" \
        -H "X-Tenant-ID: $TENANT" -H 'X-Client-ID: ui-access-control' | jq -r '[.mdms[] | .data.app] | group_by(.) | map("\(.[0]) \(length)") | join(", ")' 2>/dev/null || true)
    [[ -n "$nodes" ]] && ok "menu entries for $TENANT: $nodes" || todo "no menu entries for $TENANT yet"
    echo "   Admin:    $SITE/license/admin/$TENANT"
    echo "   Employee: $SITE/license/employee/$TENANT"
    echo "   Citizen:  $SITE/license/citizen/$TENANT (signs in by SMS code)"
fi
