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
  `sops`, `age`, `jq`, `curl`, `python3` (`install_dependencies_mac.sh` installs most of them).
- Files kept outside the repo (in the password manager):
  - `~/digit-secrets/db_password`: database master password.
  - `~/digit-secrets/age-dev.txt`: age key that decrypts `saas-partner-template/environments/dev-secrets.yaml`.

```bash
export AWS_PROFILE=aws-dev AWS_REGION=us-west-2
export SOPS_AGE_KEY_FILE=~/digit-secrets/age-dev.txt DIGIT_ENV=dev
export TF_VAR_db_password="$(cat ~/digit-secrets/db_password)"
```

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
   `dev-secrets.yaml` is dead after a rebuild. Make a new key and write it into the cluster:
   ```bash
   ./infra-as-code/terraform/scripts/ses_smtp_credentials.sh dev --apply --out ~/digit-mail-secret.yaml
   ```
   Paste the file's block over `egov-notification-mail` in `dev-secrets.yaml`
   (`helm secrets edit saas-partner-template/environments/dev-secrets.yaml`), commit, then delete the
   file. Without this the next helmfile apply puts `not-configured` back.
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

## Tear down

```bash
./infra-as-code/terraform/scripts/cleanup_digit_dev.sh dev           # dry run
./infra-as-code/terraform/scripts/cleanup_digit_dev.sh dev --apply
```

It removes the apps, disks, load balancer, DNS record, files bucket, the SES user's access keys,
everything in Terraform state, the state storage and the kube context, then lists anything still
tagged `AppName=digit`. The age key, database password file and `dev-secrets.yaml` stay. The mail
credentials in `dev-secrets.yaml` no longer work after teardown: rebuild step 5 replaces them.

## Rotating the mail key

```bash
./infra-as-code/terraform/scripts/ses_smtp_credentials.sh dev --rotate --apply --out ~/digit-mail-secret.yaml
```

Makes a new key, writes it into the Secret, restarts account, notification and notify, then deletes
the old key. Update `dev-secrets.yaml` from the file as in step 5.

## Not solved by a rebuild

- DIGIT's own e-mail does not go out: notify's only e-mail provider has `smtp.gmail.com` fixed in
  code, so the SES credentials are refused there.
- No service templates (master tenant), so the admin screen cannot create a licence service yet.
- 8 of 10 Studio services do not start.
- The account API (`/accounts/v3/tenants`) is open without a token.
