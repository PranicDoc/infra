-- Test accounts and their consents for a throwaway environment. Safe to run again.
-- Passwords come from the environment (scripts/env/gen-env.sh); nothing here is secret.
\getenv admin_pw ADMIN_PASSWORD
\getenv a_pw HEALER_A_PASSWORD
\getenv b_pw HEALER_B_PASSWORD

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- cph creates this role when it starts; without it the healers would have no permissions.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM rbac_role WHERE name = 'Practitioner' AND NOT is_deleted) THEN
    RAISE EXCEPTION 'role Practitioner is not there yet';
  END IF;
END $$;

INSERT INTO healer (id, created_at, updated_at, is_deleted, version, full_name, email, password_hash, role, active)
VALUES
  ('00000000-0000-7000-8000-0000000000a1', now(), now(), false, 0, 'UAT Admin',
   'admin@uat.example.com', crypt(:'admin_pw', gen_salt('bf', 10)), 'SUPADM', true),
  ('00000000-0000-7000-8000-0000000000b1', now(), now(), false, 0, 'UAT Healer A',
   'healer.a@uat.example.com', crypt(:'a_pw', gen_salt('bf', 10)), 'HEALER', true),
  ('00000000-0000-7000-8000-0000000000b2', now(), now(), false, 0, 'UAT Healer B',
   'healer.b@uat.example.com', crypt(:'b_pw', gen_salt('bf', 10)), 'HEALER', true)
ON CONFLICT DO NOTHING;

INSERT INTO user_role (id, created_at, updated_at, is_deleted, version, principal_type, principal_id, role_id, assigned_at)
SELECT gen_random_uuid(), now(), now(), false, 0, 'HEALER', h.id, r.id, now()
FROM healer h
JOIN rbac_role r ON r.name = 'Practitioner' AND NOT r.is_deleted
WHERE h.id IN ('00000000-0000-7000-8000-0000000000b1', '00000000-0000-7000-8000-0000000000b2')
ON CONFLICT DO NOTHING;

-- A first version for every document a user must accept that has none.
INSERT INTO policy_version (id, created_at, updated_at, is_deleted, version, consent_type, policy_version,
                            mandatory, effective_date, content)
SELECT gen_random_uuid(), now(), now(), false, 0, t.key, 1, true, now(), 'Test environment placeholder.'
FROM consent_type t
WHERE t.mandatory AND t.active AND NOT t.is_deleted
  AND NOT EXISTS (SELECT 1 FROM policy_version p WHERE p.consent_type = t.key)
ON CONFLICT DO NOTHING;

-- The test accounts have accepted the latest version of each.
INSERT INTO consent (id, created_at, updated_at, is_deleted, version, subject_type, subject_id, consent_type,
                     policy_version, accepted_at, accepted_by, method)
SELECT gen_random_uuid(), now(), now(), false, 0, 'HEALER', h.id, t.key, latest.v, now(), h.id, 'CLICKWRAP'
FROM healer h
CROSS JOIN consent_type t
JOIN LATERAL (SELECT max(policy_version) AS v FROM policy_version p WHERE p.consent_type = t.key) latest
  ON latest.v IS NOT NULL
WHERE h.email IN ('admin@uat.example.com', 'healer.a@uat.example.com', 'healer.b@uat.example.com')
  AND t.mandatory AND t.active AND NOT t.is_deleted
  AND NOT EXISTS (SELECT 1 FROM consent c
                  WHERE c.subject_id = h.id AND c.consent_type = t.key AND c.policy_version = latest.v
                    AND c.withdrawn_at IS NULL);
