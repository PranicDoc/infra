# UAT stack: one compose file for CI end-to-end tests and security testing

Status: **proposed, waiting for approval.** No code until this is approved.

## Why

- Playwright e2e in `cph` can only target live `healingark.in` sites, and Cloudflare Bot Fight Mode
  challenges GitHub runners on production.
- Security testing for certification needs a target that stays up, behaves like production and holds no
  production data.

## Goals

One compose file that runs:

1. **Temporarily** inside a GitHub Actions job, for Playwright.
2. **Persistently** on a small VPS at `app-uat.healingark.in` (Cloudflare DNS only, no proxy).

Non-goals: load testing, changes to production's compose file, the Cloud Run UAT (left as it is),
monitoring (no Prometheus or Grafana), Cloudflare tunnel.

Rule: **no production secret or data**, in either place.

## Approaches considered

| | Approach | Trade-off |
|---|---|---|
| **A (chosen)** | A standalone `uat/docker-compose.yml` in this repo, a composite action for CI, Ansible for the VPS | Some duplication of the production compose and nginx files, which can drift |
| B | Production's compose file plus a UAT override | It assumes external databases and carries tunnel and monitoring services; the override would undo much of it |
| C | Finish the Cloud Run UAT | No pdfWorker there, its GCP project is not set up yet, and it is not a compose stack |

## The stack

```
uat/
  docker-compose.yml   nginx, ui, cph, pdfworker, creditservice, pgbouncer, redis, postgres, seed, certbot
  nginx/               common locations + ci.conf (HTTP) + vps.conf (HTTPS)
  postgres/init.sql    creates pranic_doc, templates, credit_service
  seed/seed.sql        test accounts and consents
  .env.example         names only, no values
```

- **Databases:** one Postgres container with three databases. cph and pdfWorker reach `pranic_doc`
  through PgBouncer and Flyway connects directly, as in production.
- **Like production:** `SPRING_PROFILES_ACTIVE=prod`, the same nginx routes, the same JVM flags
  (including `-XX:-UseBASE64Intrinsics`), API docs off, rate limiting on.
- **Deliberately different:** payments on `noop`; no mail, WhatsApp or Google sign-in (dummy values);
  feature flags at their defaults (off) unless a UAT Harness key is set; no Cloudflare in front, so test
  results say nothing about the WAF.
- **Extra containers** beyond the eight requested: `seed` (runs once) and `certbot` (VPS only).

### Storage bucket

`application.yaml` in both cph and pdfWorker sets `storage.bucket: pranicdoc-pdfs`. The environment
variable `STORAGE_BUCKET` overrides it in Spring, so **no app code changes**.

- The compose file passes `STORAGE_BUCKET: ${STORAGE_BUCKET:?}` to both, so it refuses to start unset.
- The R2 token is scoped to `pranicdoc-pdfs-uat` only. If the override were ever lost, writes to the
  production bucket would be refused rather than succeed.
- The bucket needs CORS for `https://app-uat.healingark.in` and `http://localhost`.

### Seed data

A one-shot `seed` service runs `seed.sql` after cph is healthy (Flyway and the baseline role exist by
then). It is safe to run twice.

| Account | Role | Fixed UUID | Purpose |
|---|---|---|---|
| admin | SUPADM | yes | admin screens; admin-side security tests |
| healer A | healer, baseline role | yes, = `E2E_TEST_HEALER_ID` | Playwright |
| healer B | healer, baseline role | yes | tenant-isolation tests |

It also publishes version 1 of each mandatory consent and records each account's acceptance. Passwords come
from the environment and are hashed with `pgcrypto` (bcrypt); no hash or password is committed.

`E2E_TEST_HEALER_ID` is set to healer A's UUID, overriding the default built into `application.yaml`.

**Bootstrap endpoint.** `POST /api/v1/bootstrap` creates a super admin without signing in while the healer
table is empty. UAT's nginx returns 404 for it, so a freshly reset public server cannot be claimed.

## Mode 1: GitHub Actions

A composite action, `.github/actions/uat-up`, that a `cph` job uses as a step:

1. Build `cph` and `cph-ui` from the commit under test.
2. Pull the released `pdfworker` and `creditservice` images.
3. Generate every secret for this run (database, JWT, encryption, internal keys, account passwords).
4. `docker compose up --wait`, then seed.
5. Playwright runs against `http://localhost`. The runner is destroyed afterwards.

Changes in `cph` (`e2e.yml`):

- A `stack` mode next to the current `live` mode. `live` keeps its two-URL allow list. `stack` sets the URL
  itself to `http://localhost`, so no variable can point it somewhere else.
- `stack` runs on pull requests to `main` from the same repository, and by hand. Fork pull requests get
  no secrets, so they skip it. Failure mail stays for `live` only.

To verify first: Chromium accepts the app's `Secure` cookies on `http://localhost`. If it does not, the CI
config uses a throwaway self-signed certificate.

## Mode 2: VPS at app-uat.healingark.in

- **Size:** 4 GB RAM minimum, 8 GB comfortable. A separate server, with no network link or shared SSH key
  to production.
- **Provisioning:** the existing Ansible `base` and `docker` roles, with a new `uat` inventory. Firewall:
  22, 80, 443 only; SSH by key.
- **TLS:** Let's Encrypt via `certbot` (HTTP-01), renewed automatically.
- **Secrets:** generated once, kept in the server's `.env` (mode 600) and in this repo's `uat-vm` GitHub
  Environment. None copied from production.
- **Deploy:** `cph`'s Deploy workflow with `target: vm`, `environment: uat`.
- **Reset:** a script that removes the volumes, starts again and re-seeds, for use between test rounds.
  The R2 bucket gets an expiry rule.

**This must be fixed as part of the work.** Today `target: vm` with `environment: uat` skips the approval
step and still uses the production server's `VM_HOST` secrets. `deploy-vm.yml` must choose separate
`UAT_VM_*` secrets and the `uat` inventory for `uat`, and fail if they are missing.

## Order of work

1. **infra:** compose stack, seed, composite action, and a workflow here that starts the stack and signs in.
2. **cph:** `e2e.yml` `stack` mode.
3. **infra + cph:** VPS provisioning, TLS, deploy path and the approval fix.

## Needed from the owner (not code)

- [ ] R2 bucket `pranicdoc-pdfs-uat` and a token limited to it
- [ ] Read access for the `cph` and `infra` repos on the private `pdfworker` and `creditservice` packages
- [ ] VPS, and an `A` record for `app-uat.healingark.in` set to DNS only
- [ ] A `cph` release that includes #229 and #230 before the VPS can run cleanup
- [ ] Check the VPS provider's rules on security testing before testers start

## Decisions to confirm

1. Run the stack e2e on every pull request to `main` (adds about 10 minutes), or only on demand?
2. Real R2 UAT bucket in CI too (chosen: matches the requested services), or a MinIO container so CI
   needs no storage secrets?
3. Prod deploys currently run e2e against production, which Bot Fight Mode blocks. This design does not
   change that. Should the stack run replace it?
