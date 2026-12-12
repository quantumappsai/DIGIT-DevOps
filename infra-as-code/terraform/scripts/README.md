# DIGIT dev trial: rebuild and tear down

The DIGIT dev trial runs on EKS cluster `quantumapps-dev-digit` in the Dev account (401172147355,
us-west-2) at https://digit.quantumapps.in. This page is the order to bring it back after
`cleanup_digit_dev.sh`, and to take it down again. The eGov READMEs
(`infra-as-code/terraform/aws/README.md`, `saas-partner-template/README.md`) explain each tool;
this page is what we run.

Every script here is a dry run unless `--apply`: run it once without, read the output, then again
with `--apply`. Every command block below starts from the repository root.

## Before you start

Nothing is needed from any one machine. Everything secret is in AWS Secrets Manager, and the rest is in
this repository.

- **Any terminal** signed in to the Dev account as `qapps_devops_user` or `qapps_admin_user` (profile `aws-dev`; both are cluster admins), with the
  repository checked out on `dev`. Use a laptop or a long-lived shell, not CloudShell, whose sessions time out.
- **Tools:** `aws`, `terraform`, `kubectl`, `helm` 3 with `helm-diff` and `helm-secrets`, `helmfile` 1.x,
  `jq`, `curl`, `python3`, `go`. Homebrew's `helm` is Helm 4, and its `helmfile` pulls that in, so on a Mac:
  ```bash
  brew install helm@3 && brew link --force helm@3
  brew install --ignore-dependencies helmfile
  helm plugin install https://github.com/databus23/helm-diff
  helm plugin install https://github.com/jkroepke/helm-secrets
  ```
- **Secrets** (Secrets Manager, Dev account, us-west-2; teardown keeps them; the repo is public, so they are never committed):
  - `digit_dev_db_secret`: database name, host, port, user and the master password (Terraform's `db_password`).
  - `digit_dev_app_secret`: the Helm secrets for `cluster-configs` (database, Keycloak clients, HMAC,
    Kafka cluster id, files key, mail, ...) as plain JSON. `secrets_digit_dev.sh` writes it to
    `saas-partner-template/environments/dev-secrets.yaml` (gitignored) for helmfile.
    `hmac-secret` and `kraft-cluster-id` must never change.

```bash
git checkout dev && git pull
export AWS_PROFILE=aws-dev AWS_REGION=us-west-2 DIGIT_ENV=dev
export TF_VAR_db_password="$(aws secretsmanager get-secret-value --secret-id digit_dev_db_secret --query SecretString --output text | jq -r .password)"
```

## Rebuild

1. **Terraform state storage** (only after `cleanup_digit_dev.sh`, which removes it):
   ```bash
   terraform -chdir=infra-as-code/terraform/aws/remote-state init
   terraform -chdir=infra-as-code/terraform/aws/remote-state apply
   ```
2. **Infrastructure**: VPC, EKS with spot nodes, RDS, KMS, files bucket and its user and key
   (written to Secret `egov/egov-filestore`), the SES SMTP user and its send-only policy, both cluster admins.
   ```bash
   terraform -chdir=infra-as-code/terraform/aws init
   terraform -chdir=infra-as-code/terraform/aws plan
   terraform -chdir=infra-as-code/terraform/aws apply
   aws eks update-kubeconfig --name quantumapps-dev-digit --alias quantumapps-dev-digit
   ```
   The database host in `dev.yaml` and `digit_dev_db_secret` comes from the instance name, so it
   stays the same. If `terraform output` shows a different endpoint, update both.
3. **Helm secrets.** Terraform made a new files key; this copies it into `digit_dev_app_secret`,
   checks the database password, and writes `dev-secrets.yaml` for helmfile:
   ```bash
   ./infra-as-code/terraform/scripts/secrets_digit_dev.sh dev
   ./infra-as-code/terraform/scripts/secrets_digit_dev.sh dev --apply
   ```
4. **Check the charts render.** `dev.yaml` overrides chart values (otp's whole `env` block,
   mdms-v2 `extraEnv`, the ingress security header); a chart version bump can change what they
   replace. Read the diff before the first apply:
   ```bash
   (cd saas-partner-template && helmfile list && helmfile -l product=backbone diff)
   ```
   otp's `env` override is a copy of the otp 3.2.2 chart's env with one change (key `notify`). If
   the otp chart version moved, copy the new chart's env again and make that one change.
5. **DIGIT services**, in order:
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
   The Studio releases end as failed: 8 of 10 Studio services do not start in this deployment; the
   rest of the rebuild does not depend on them.
   OpenBao makes a new root token and unseal key on each deploy and keeps them in Secret
   `openbao/openbao-init`; nothing to save outside the cluster.
6. **Mail key, on every rebuild.** Teardown deletes the SES user's access key, so the one in
   `digit_dev_app_secret` is dead. This makes a new key, writes it into the cluster and into
   `digit_dev_app_secret`, and restarts account, notification and notify:
   ```bash
   ./infra-as-code/terraform/scripts/ses_smtp_credentials.sh dev --apply
   ```
7. **Remove the plain secrets file:**
   ```bash
   rm saas-partner-template/environments/dev-secrets.yaml
   ```
8. **Make the app usable**: platform tenant, a tenant, its Keycloak client, LPMS onboarding, menus,
   and the roles of the admin user (`ADMIN`, `EMPLOYEE`, `LPMS_SYSTEM_ADMIN`, `SUPERUSER`), so one sign-in
   opens the admin and employee screens.
   Tenant names take lowercase letters, digits and `_` only (LPMS rejects hyphens).
   ```bash
   ./infra-as-code/terraform/scripts/bootstrap_digit_dev.sh dev --tenant quantumapps --email <admin e-mail> --no-admin-email-code --apply
   ```
   It takes about 5 minutes. Two onboarding steps report failures on every tenant (document
   categories; notify providers and templates); the script shows them as warnings and carries on.
   Shortly after a rebuild the spot node group can replace its first nodes, which restarts every
   pod; if the script stops on Keycloak or a port-forward, wait until `kubectl get pods -A` is
   ready again and re-run it (it skips what is already done).
9. **Admin password.** DIGIT cannot e-mail it yet: in the Keycloak console
   (https://digit.quantumapps.in/keycloak/admin/, user and password in Secret `egov/kc-admin`), realm
   `QUANTUMAPPS` → Users → the admin → Credentials → set a password, not temporary.
10. **Sign in** at https://digit.quantumapps.in/license/admin/QUANTUMAPPS (also `/license/employee/QUANTUMAPPS`).
    The citizen screen signs in by SMS code, which is not set up.

Any later helmfile run (an upgrade, a `dev.yaml` change) starts with `secrets_digit_dev.sh dev --apply`
and ends with removing the file.

## Tear down

```bash
./infra-as-code/terraform/scripts/cleanup_digit_dev.sh dev           # dry run
./infra-as-code/terraform/scripts/cleanup_digit_dev.sh dev --apply
```

It removes the apps, disks, load balancer, DNS record, files bucket, the SES user's access keys,
everything in Terraform state, the state storage and the kube context, then lists anything still
tagged `AppName=digit`. It reads its secrets from Secrets Manager itself (set `AWS_PROFILE` only) and keeps
`digit_dev_db_secret` and `digit_dev_app_secret` for the next rebuild. The mail key in
`digit_dev_app_secret` no longer works after teardown: rebuild step 6 replaces it.

## Rotating the mail key

```bash
./infra-as-code/terraform/scripts/ses_smtp_credentials.sh dev --rotate --apply
```

Makes a new key, writes it into the Secret and `digit_dev_app_secret`, restarts account,
notification and notify, then deletes the old key.

## Not solved by a rebuild

- DIGIT's own e-mail does not go out: notify's only e-mail provider has `smtp.gmail.com` fixed in
  code, so the SES credentials are refused there.
- No service templates: the admin screen reads them from master tenant `default`, which has none, so
  the template list on Add service is empty.
- 8 of 10 Studio services do not start.
- The account API (`/accounts/v3/tenants`) is open without a token.
