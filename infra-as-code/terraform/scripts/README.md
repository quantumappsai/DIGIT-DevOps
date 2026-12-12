# DIGIT dev trial: rebuild and tear down

The DIGIT dev trial runs on EKS cluster `quantumapps-dev-digit` in the Dev account (401172147355,
us-west-2) at https://digit.quantumapps.in. This page is the order to bring it back after
`cleanup_digit_dev.sh`, and to take it down again. The eGov READMEs
(`infra-as-code/terraform/aws/README.md`, `saas-partner-template/README.md`) explain each tool;
this page is what we run.

Every script here is a dry run unless `--apply`: run it once without, read the output, then again
with `--apply`. Every command block below starts from the repository root.

## Before you start

- Local terminal (not CloudShell), signed in as `qapps_devops_user`: `export AWS_PROFILE=aws-dev`.
- Tools: `aws`, `terraform`, `kubectl`, `helm` 3 with `helm-diff` and `helm-secrets`, `helmfile` 1.x,
  `jq`, `curl`, `python3`, `go` (`install_dependencies_mac.sh` installs most of them).
- Secrets live in AWS Secrets Manager (Dev account, us-west-2), not in the repo, which is public.
  Teardown keeps them.
  - `digit_dev_db_secret`: database name, host, port, user and the master password (Terraform's `db_password`).
  - `digit_dev_app_secret`: the Helm secrets for `cluster-configs` (database, Keycloak, HMAC, Kafka id,
    mail, ...), as plain JSON. helmfile reads it as `saas-partner-template/environments/dev-secrets.yaml`,
    which is gitignored. `hmac-secret` and `kraft-cluster-id` must never change.

```bash
export AWS_PROFILE=aws-dev AWS_REGION=us-west-2 DIGIT_ENV=dev
export TF_VAR_db_password="$(aws secretsmanager get-secret-value --secret-id digit_dev_db_secret --query SecretString --output text | jq -r .password)"
(umask 077; aws secretsmanager get-secret-value --secret-id digit_dev_app_secret --query SecretString --output text > saas-partner-template/environments/dev-secrets.yaml)
```

Delete `saas-partner-template/environments/dev-secrets.yaml` when the rebuild is done (step 9).

## Rebuild

1. **Terraform state storage** (only if `cleanup_digit_dev.sh` removed it):
   ```bash
   terraform -chdir=infra-as-code/terraform/aws/remote-state init
   terraform -chdir=infra-as-code/terraform/aws/remote-state apply
   ```
2. **Infrastructure**: VPC, EKS with spot nodes, RDS, KMS, filestore bucket and user, the SES SMTP
   user and its send-only policy, both cluster admins.
   ```bash
   terraform -chdir=infra-as-code/terraform/aws init
   terraform -chdir=infra-as-code/terraform/aws plan
   terraform -chdir=infra-as-code/terraform/aws apply
   aws eks update-kubeconfig --name quantumapps-dev-digit --alias quantumapps-dev-digit
   ```
   If the database endpoint changed, update `saas-partner-template/environments/dev.yaml` and check the diff:
   ```bash
   (cd infra-as-code/terraform/aws && terraform output -json | go run ../scripts/envYAMLUpdater.go)
   ```
3. **Check the charts render.** `dev.yaml` overrides chart values (otp's whole `env` block,
   mdms-v2 `extraEnv`, the ingress security header); a chart version bump can change what they
   replace. Read the diff before the first apply:
   ```bash
   (cd saas-partner-template && helmfile list && helmfile -l product=backbone diff)
   ```
   otp's `env` override is a copy of the otp 3.2.2 chart's env with one change (key `notify`). If
   the otp chart version moved, copy the new chart's env again and make that one change.
4. **DIGIT services**, in order:
   ```bash
   (cd saas-partner-template && helmfile -l product=backbone apply)
   kubectl -n backbone get svc ingress-nginx-controller -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'
   ```
   Point `digit.quantumapps.in` (Route 53, zone `quantumapps.in`) at that host as an alias record,
   then:
   ```bash
   (cd saas-partner-template && helmfile -l product=core apply)
   (cd saas-partner-template && helmfile -l product=lpms apply)
   (cd saas-partner-template && helmfile -l product=studio apply)
   ```
   Save OpenBao's root token and unseal key from Secret `openbao/openbao-init` in the password manager.
5. **Mail credentials, on every rebuild.** Teardown deletes the SES user's access key, so the one in
   `digit_dev_app_secret` is dead after a rebuild. This makes a new key, writes it into the cluster,
   and updates `digit_dev_app_secret` so the next helmfile apply keeps it:
   ```bash
   ./infra-as-code/terraform/scripts/ses_smtp_credentials.sh dev --apply
   ```
6. **Make the app usable**: platform tenant, a tenant, its Keycloak client, LPMS onboarding, menus.
   Tenant names take lowercase letters, digits and `_` only (LPMS rejects hyphens).
   ```bash
   ./infra-as-code/terraform/scripts/bootstrap_digit_dev.sh dev --tenant qappstest --email <admin e-mail> --no-admin-email-code --apply
   ```
   It takes about 5 minutes. Two onboarding steps report failures on every tenant (document
   categories; notify providers and templates); the script shows them as warnings and carries on.
7. **Admin password.** DIGIT cannot e-mail it yet: in the Keycloak console
   (https://digit.quantumapps.in/keycloak/admin/, user and password in Secret `egov/kc-admin`), realm
   `QAPPSTEST` → Users → the admin → Credentials → set a password, not temporary.
8. **Sign in** at https://digit.quantumapps.in/license/admin/QAPPSTEST (also `/license/employee/QAPPSTEST`).
   The citizen screen signs in by SMS code, which is not set up.
9. **Remove the plain secrets file:**
   ```bash
   rm saas-partner-template/environments/dev-secrets.yaml
   ```

## Tear down

```bash
./infra-as-code/terraform/scripts/cleanup_digit_dev.sh dev           # dry run
./infra-as-code/terraform/scripts/cleanup_digit_dev.sh dev --apply
```

It removes the apps, disks, load balancer, DNS record, files bucket, the SES user's access keys,
everything in Terraform state, the state storage and the kube context, then lists anything still
tagged `AppName=digit`. It reads its secrets from Secrets Manager (set `AWS_PROFILE` only) and keeps
`digit_dev_db_secret` and `digit_dev_app_secret` for the next rebuild. The mail key in
`digit_dev_app_secret` no longer works after teardown: rebuild step 5 replaces it.

## Rotating the mail key

```bash
./infra-as-code/terraform/scripts/ses_smtp_credentials.sh dev --rotate --apply
```

Makes a new key, writes it into the Secret and `digit_dev_app_secret`, restarts account,
notification and notify, then deletes the old key.

## Not solved by a rebuild

- DIGIT's own e-mail does not go out: notify's only e-mail provider has `smtp.gmail.com` fixed in
  code, so the SES credentials are refused there.
- No service templates (master tenant), so the admin screen cannot create a licence service yet.
- 8 of 10 Studio services do not start.
- The account API (`/accounts/v3/tenants`) is open without a token.
