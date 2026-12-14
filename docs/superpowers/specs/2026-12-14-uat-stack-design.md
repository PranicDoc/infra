# UAT stack and one-click environments

Status: **approved 2026-12-14**, revised the same day: the organisation is on GitHub Free, so GitHub
environments are optional (checkbox) and environment values are repository secrets by default. Plan: `../plans/2026-12-14-uat-stack.md`.

## Why

- Playwright e2e in `cph` can only target live `healingark.in` sites, and Cloudflare Bot Fight Mode
  challenges GitHub runners on production.
- Security testing for certification needs a target that stays up, behaves like production and holds no
  production data.
- Setting up another environment should be one form and one click.

## Goals

1. One compose file that runs **temporarily** in GitHub Actions and **persistently** on a VPS
   (first: `app-uat.healingark.in`, Cloudflare DNS only).
2. An e2e gate before a prod deploy, and a check after a server deploy that rolls back when it fails.
3. One workflow that creates a new environment: server, secrets, GitHub values and first deploy.

Non-goals: load testing, changes to production's compose file, the Cloud Run UAT, monitoring,
Cloudflare tunnel, creating the VPS itself.

Rule: **no production secret or data** in any environment built this way.

## Approaches considered

| | Approach | Trade-off |
|---|---|---|
| **A (chosen)** | A standalone compose file in this repo, a composite action for CI, Ansible for servers | Some duplication of production's compose and nginx files, which can drift |
| B | Production's compose file plus an override | It assumes external databases and carries tunnel and monitoring services |
| C | Finish the Cloud Run UAT | No pdfWorker there, GCP project not set up, not a compose stack |

## The stack

```
uat/
  docker-compose.yml   nginx, ui, cph, pdfworker, creditservice, pgbouncer, redis, postgres,
                       storage, seed, certbot
  nginx/               common locations + ci.conf (HTTP) + server.conf (HTTPS)
  postgres/init.sql    creates pranic_doc, templates, credit_service
  seed/seed.sql        test accounts and consents
  .env.example         names only
scripts/env/           up.sh, reset.sh, new-env.sh (shared by CI and servers)
```

- **Databases:** one Postgres with three databases. cph and pdfWorker reach `pranic_doc` through
  PgBouncer; Flyway connects directly, as in production.
- **Like production:** `SPRING_PROFILES_ACTIVE=prod`, the same nginx routes and JVM flags (including
  `-XX:-UseBASE64Intrinsics`), API docs off, rate limiting on.
- **Deliberately different:** payments on `noop`; no mail, WhatsApp or Google sign-in unless values are
  given; feature flags off unless a Harness key is given; no Cloudflare in front, so test results say
  nothing about the WAF.

### Storage: throwaway, not R2

A SeaweedFS container serves the S3 API. Its data is deleted on reset (and with the runner in CI).
(MinIO stopped publishing its community images.) Version pinned.

- cph and pdfWorker get `STORAGE_BUCKET`, `R2_ENDPOINT` and generated keys. `STORAGE_BUCKET` overrides
  the `pranicdoc-pdfs` built into both `application.yaml` files, and no production R2 key exists here.
- **No app code change**, with one catch: the storage library signs download URLs in virtual-host form
  (`<bucket>.<endpoint>`), and both the browser and cph open them. So that one name must resolve from
  both: a hosts entry plus a compose network alias in CI; two more DNS-only records and a certificate
  covering all three names on a server.
- Security findings about storage apply to SeaweedFS, not to R2.

To verify first: SeaweedFS accepts the library's presigned upload and download URLs.

### Seed data

A one-shot `seed` service runs after cph is healthy, and is safe to run twice.

| Account | Role | Fixed UUID | Purpose |
|---|---|---|---|
| admin | SUPADM | yes | admin screens and admin-side security tests |
| healer A | healer, baseline role | yes, = `E2E_TEST_HEALER_ID` | Playwright |
| healer B | healer, baseline role | yes | tenant-isolation tests |

It publishes version 1 of each mandatory consent and records each account's acceptance. Passwords come
from the environment and are hashed with `pgcrypto`; none is committed.

UAT's nginx returns 404 for `POST /api/v1/bootstrap`, which otherwise creates a super admin without
sign-in on an empty database.

## E2E check, reusable

`.github/actions/e2e-stack` starts the stack from given image versions, seeds it, runs Playwright against
`http://localhost`, and removes it. All its secrets are generated for that run.

Used in `cph`:

| When | Target | On failure |
|---|---|---|
| Every pull request to `main` from the same repo | stack built from the PR | the check fails |
| **Before** a prod deploy (replaces today's live run) | stack with the versions about to ship | prod is not touched |
| After a deploy to a **non-prod server** | that server's URL | that server is rolled back |

`e2e.yml` gets a `stack` mode that sets the URL itself; the `live` mode accepts only the URL of the
environment being deployed (`E2E_BASE_URL_<ENV>`, with `E2E_USERNAME_<ENV>` and `E2E_PASSWORD_<ENV>`;
prod keeps the unsuffixed names).

**Rollback** (servers other than prod) runs the existing Ansible deploy with the versions that were live before, read from
`deployed-versions.yml` before the deploy. Then:

- Only a test failure triggers it, after one retry. A broken runner or a failed install does not.
- It restores images, **not the database**. Migrations stay applied, so a migration must remain
  compatible with the previous release.
- The run ends red and mails the failure, saying whether the rollback worked.

The other services pulled into the stack are the versions live in prod. Their private packages need read
access for `cph`.

To verify first: Chromium accepts the app's `Secure` cookies on `http://localhost`; otherwise CI uses a
throwaway certificate.

## One-click environment

**Actions → New environment → Run workflow**, fill in the form, run. It:

1. Connects to the server with the root password, installs a new deploy key, turns password login off.
2. Provisions it with the existing Ansible roles; firewall 22, 80, 443.
3. Generates every secret not typed in, and writes the server's `.env` (mode 600).
4. Writes the secrets and variables, named with an `_<ENV>` suffix, into `infra`, `cph`, `pdfWorker` and
   `credit-service`, since each repo's Deploy reads its own.
5. Creates the DNS records (if a Cloudflare token is stored; otherwise prints them), deploys, gets
   certificates, seeds and checks health.

Running it again for the same name repairs the environment and **keeps** the existing secrets.

| Form field | Required | Blank means |
|---|---|---|
| Environment name | yes | |
| Server IP, root password | yes | |
| Domain | yes | |
| Healer and admin test passwords | no | generated, stored as secrets |
| SMTP host, user, password | no | no mail |
| Harness key | no | flags off |
| Use a GitHub environment (checkbox) | no | off: the values are repository secrets |

`prod` is refused as a name. Names are lower-case letters and digits, because they become part of secret
names.

### Where the button lives

`infra` is **public**, so its run logs are public, and GitHub does not treat form fields as secrets.
Masking them works only if every step gets it right. So:

- the script and playbooks stay in `infra`;
- the workflow with the form sits in a new **private** repo (`PranicDoc/infra-ops`), which calls them.

Inside it, values are read from the event file and masked before any other step, passed to Ansible in a
file (never on the command line), with `no_log` on every task that touches them. Anyone with write access
to that repo can still recover them, so keep its membership small.

`new-env.sh` also runs on a laptop with hidden prompts, for a case where nothing should pass through
GitHub.

### One-time setup (owner)

- [ ] Create the private `infra-ops` repo
- [ ] A fine-grained token for the four repos (secrets, variables; also administration and environments
      only if the checkbox will be used), stored there. The built-in `GITHUB_TOKEN` cannot write secrets.
- [ ] Optional: a Cloudflare token limited to DNS edits on `healingark.in`

### Deploying to a new environment

`cph`'s Deploy takes the environment name as `environment`.

- **`prod` is unchanged:** repository `VM_HOST`, `VM_USER`, `VM_SSH_KEY` or `VM_PASSWORD`, and it always
  needs approval.
- **Any other name** uses `VM_HOST_<ENV>`, `VM_USER_<ENV>`, `VM_SSH_KEY_<ENV>` and nothing else. A missing
  one is empty, so the deploy stops; it can never fall back to prod's. The playbook also checks that the
  machine's `/opt/pranicdoc/.environment` carries that name.
- **Checkbox on:** the same names are written to a GitHub environment and the repository variable
  `VM_USE_ENVIRONMENT_<ENV>=true` makes the deploy job use it. In a private repository this needs a paid
  GitHub plan.
- Today `resolve-release` allows the VM only for `prod`; it is opened to other names together with the
  rule above.

## Order of work

1. **infra:** compose stack, storage, seed, `e2e-stack` action, and a workflow here that proves the stack
   starts and signs in.
2. **cph:** `e2e.yml` `stack` mode on pull requests.
3. **infra:** per-environment deploy secrets, `new-env.sh`, playbooks; `infra-ops` workflow.
4. **cph:** gate before prod; post-deploy check with rollback on servers.

## Also needed from the owner

- [ ] A VPS for UAT: 4 GB RAM minimum, 8 GB comfortable, not linked to production
- [ ] A `cph` release that includes #229 and #230 before a server can run cleanup
- [ ] Check the VPS provider's rules on security testing before testers start
