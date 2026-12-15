-- Behavioural smoke test for V1__core_schema.sql.
-- Run against a scratch database that has V1 applied:
--   psql -v ON_ERROR_STOP=1 -d <db> -f schema_smoke_test.sql
-- Each block asserts that a constraint REJECTS bad data (or that good data is accepted).
-- Phase 2 replaces/extends this with Testcontainers-based JUnit repository tests.

BEGIN;

CREATE TEMP TABLE _results (name text, passed boolean);

-- Fixtures: two organizations, one project in org A
INSERT INTO users (id, email, password_hash, display_name)
VALUES ('00000000-0000-0000-0000-0000000000a1', 'a@example.com', 'x', 'A');
INSERT INTO organizations (id, name, slug) VALUES
 ('00000000-0000-0000-0000-00000000000a', 'Org A', 'org-a'),
 ('00000000-0000-0000-0000-00000000000b', 'Org B', 'org-b');
INSERT INTO projects (id, organization_id, name) VALUES
 ('00000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-00000000000a', 'P1');
INSERT INTO websites (id, organization_id, project_id, url, normalized_url, host) VALUES
 ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-00000000000a',
  '00000000-0000-0000-0000-0000000000f1', 'https://shop.example.com/', 'https://shop.example.com/', 'shop.example.com');

-- 1. Tenant isolation: a website in org B cannot point at a project of org A.
DO $$ BEGIN
  BEGIN
    INSERT INTO websites (organization_id, project_id, url, normalized_url, host) VALUES
     ('00000000-0000-0000-0000-00000000000b', '00000000-0000-0000-0000-0000000000f1',
      'https://x.example.com/', 'https://x.example.com/', 'x.example.com');
    INSERT INTO _results VALUES ('cross-tenant website insert is rejected', false);
  EXCEPTION WHEN foreign_key_violation THEN
    INSERT INTO _results VALUES ('cross-tenant website insert is rejected', true);
  END;
END $$;

-- 2. Same normalized URL twice in one project is rejected.
DO $$ BEGIN
  BEGIN
    INSERT INTO websites (organization_id, project_id, url, normalized_url, host) VALUES
     ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000f1',
      'https://SHOP.example.com', 'https://shop.example.com/', 'shop.example.com');
    INSERT INTO _results VALUES ('duplicate normalized url rejected', false);
  EXCEPTION WHEN unique_violation THEN
    INSERT INTO _results VALUES ('duplicate normalized url rejected', true);
  END;
END $$;

-- 3. Non-http(s) URL schemes are rejected at the database level (defence in depth for SSRF/file://).
DO $$ BEGIN
  BEGIN
    INSERT INTO websites (organization_id, project_id, url, normalized_url, host) VALUES
     ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000f1',
      'file:///etc/passwd', 'file:///etc/passwd', 'localhost');
    INSERT INTO _results VALUES ('non-http url scheme rejected', false);
  EXCEPTION WHEN check_violation THEN
    INSERT INTO _results VALUES ('non-http url scheme rejected', true);
  END;
END $$;

-- 4. Case-insensitive unique email.
DO $$ BEGIN
  BEGIN
    INSERT INTO users (email, password_hash, display_name) VALUES ('A@EXAMPLE.COM', 'x', 'dup');
    INSERT INTO _results VALUES ('email uniqueness is case-insensitive', false);
  EXCEPTION WHEN unique_violation THEN
    INSERT INTO _results VALUES ('email uniqueness is case-insensitive', true);
  END;
END $$;

-- Scans for queue / baseline tests
INSERT INTO scans (id, organization_id, website_id) VALUES
 ('00000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000c1'),
 ('00000000-0000-0000-0000-0000000000d2', '00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000c1'),
 ('00000000-0000-0000-0000-0000000000d3', '00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000c1');

-- 5. A RUNNING job must hold a lease.
DO $$ BEGIN
  BEGIN
    INSERT INTO scan_jobs (organization_id, scan_id, host, status) VALUES
     ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000d1', 'shop.example.com', 'RUNNING');
    INSERT INTO _results VALUES ('RUNNING job without lease rejected', false);
  EXCEPTION WHEN check_violation THEN
    INSERT INTO _results VALUES ('RUNNING job without lease rejected', true);
  END;
END $$;

-- 6. One job per scan (idempotent enqueue).
INSERT INTO scan_jobs (organization_id, scan_id, host) VALUES
 ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000d1', 'shop.example.com');
DO $$ BEGIN
  BEGIN
    INSERT INTO scan_jobs (organization_id, scan_id, host) VALUES
     ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000d1', 'shop.example.com');
    INSERT INTO _results VALUES ('second job for same scan rejected', false);
  EXCEPTION WHEN unique_violation THEN
    INSERT INTO _results VALUES ('second job for same scan rejected', true);
  END;
END $$;

-- 7. Only one ACTIVE baseline per website.
INSERT INTO scan_baselines (organization_id, website_id, scan_id) VALUES
 ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000d1');
DO $$ BEGIN
  BEGIN
    INSERT INTO scan_baselines (organization_id, website_id, scan_id) VALUES
     ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-0000000000d2');
    INSERT INTO _results VALUES ('second active baseline rejected', false);
  EXCEPTION WHEN unique_violation THEN
    INSERT INTO _results VALUES ('second active baseline rejected', true);
  END;
END $$;

-- 8. Findings are unique per (website, fingerprint) -> analysis is idempotent.
INSERT INTO findings (organization_id, website_id, rule_id, fingerprint, severity, title, description,
                      remediation, confidence, confidence_explanation, first_seen_scan_id, last_seen_scan_id)
VALUES ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000c1', 'TG-DUP-001', 'fp1',
        'HIGH', 't', 'd', 'r', 'HIGH', 'e',
        '00000000-0000-0000-0000-0000000000d3', '00000000-0000-0000-0000-0000000000d3');
DO $$ BEGIN
  BEGIN
    INSERT INTO findings (organization_id, website_id, rule_id, fingerprint, severity, title, description,
                          remediation, confidence, confidence_explanation)
    VALUES ('00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-0000000000c1', 'TG-DUP-001', 'fp1',
            'HIGH', 't', 'd', 'r', 'HIGH', 'e');
    INSERT INTO _results VALUES ('duplicate finding fingerprint rejected', false);
  EXCEPTION WHEN unique_violation THEN
    INSERT INTO _results VALUES ('duplicate finding fingerprint rejected', true);
  END;
END $$;

-- 9. Deleting a scan keeps the finding and nulls only the scan reference (column-list SET NULL, PG15+).
DELETE FROM scans WHERE id = '00000000-0000-0000-0000-0000000000d3';
INSERT INTO _results
SELECT 'deleting a scan nulls finding scan refs but keeps finding (and org id)',
       (f.first_seen_scan_id IS NULL AND f.last_seen_scan_id IS NULL AND f.organization_id IS NOT NULL)
FROM findings f WHERE f.fingerprint = 'fp1';

-- 10. Deleting an organization cascades through the whole tenant tree.
DELETE FROM organizations WHERE id = '00000000-0000-0000-0000-00000000000a';
INSERT INTO _results
SELECT 'org delete cascades to projects/websites/scans/jobs/findings/baselines',
       (SELECT count(*) FROM projects) = 0 AND (SELECT count(*) FROM websites) = 0
       AND (SELECT count(*) FROM scans) = 0 AND (SELECT count(*) FROM scan_jobs) = 0
       AND (SELECT count(*) FROM findings) = 0 AND (SELECT count(*) FROM scan_baselines) = 0;

SELECT CASE WHEN passed THEN 'PASS' ELSE 'FAIL' END AS result, name FROM _results ORDER BY passed, name;
SELECT count(*) FILTER (WHERE passed) AS passed, count(*) FILTER (WHERE NOT passed) AS failed FROM _results;

ROLLBACK;
