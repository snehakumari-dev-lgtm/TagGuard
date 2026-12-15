-- =============================================================================
-- TagGuard V1: core schema (MVP slice)
--
-- Conventions
--   * UUID primary keys (gen_random_uuid(), built into PostgreSQL 13+).
--   * All timestamps are timestamptz, stored in UTC.
--   * Tenant isolation: every tenant-owned table carries organization_id, and
--     child tables reference their parent through a COMPOSITE foreign key
--     (parent_id, organization_id). The database itself therefore rejects a row
--     whose organization differs from its parent's organization.
--   * Enum-like columns use CHECK constraints (not PostgreSQL ENUM types) so
--     adding a value in a later migration is a simple constraint swap.
--   * Notification tables and per-domain throttling arrive in later migrations
--     (Phase 9 / Phase 4) - see docs/database-schema.md.
-- =============================================================================

CREATE OR REPLACE FUNCTION set_updated_at() RETURNS trigger AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- -----------------------------------------------------------------------------
-- Identity & tenancy
-- -----------------------------------------------------------------------------
CREATE TABLE users (
    id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    email          varchar(320) NOT NULL,
    password_hash  varchar(100) NOT NULL,
    display_name   varchar(120) NOT NULL,
    enabled        boolean      NOT NULL DEFAULT true,
    last_login_at  timestamptz,
    created_at     timestamptz  NOT NULL DEFAULT now(),
    updated_at     timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT users_email_format CHECK (position('@' in email) > 1)
);
-- Case-insensitive uniqueness without requiring the citext extension.
CREATE UNIQUE INDEX users_email_lower_uq ON users (lower(email));
CREATE TRIGGER users_set_updated_at BEFORE UPDATE ON users
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE organizations (
    id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name        varchar(120) NOT NULL,
    slug        varchar(80)  NOT NULL,
    created_by  uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at  timestamptz  NOT NULL DEFAULT now(),
    updated_at  timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT organizations_slug_format CHECK (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$')
);
CREATE UNIQUE INDEX organizations_slug_uq ON organizations (slug);
CREATE TRIGGER organizations_set_updated_at BEFORE UPDATE ON organizations
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE organization_members (
    organization_id uuid        NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    user_id         uuid        NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    role            varchar(20) NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (organization_id, user_id),
    CONSTRAINT organization_members_role_chk
        CHECK (role IN ('ORG_ADMIN', 'PROJECT_MANAGER', 'VIEWER'))
);
CREATE INDEX organization_members_user_idx ON organization_members (user_id);

-- Logout support: a JWT's jti is recorded here until the token would have
-- expired anyway. Rows older than expires_at can be purged at any time.
CREATE TABLE revoked_tokens (
    jti         varchar(64) PRIMARY KEY,
    user_id     uuid        REFERENCES users (id) ON DELETE CASCADE,
    expires_at  timestamptz NOT NULL,
    revoked_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX revoked_tokens_expires_idx ON revoked_tokens (expires_at);

-- -----------------------------------------------------------------------------
-- Projects & websites
-- -----------------------------------------------------------------------------
CREATE TABLE projects (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid         NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    name            varchar(120) NOT NULL,
    description     varchar(1000),
    created_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at      timestamptz  NOT NULL DEFAULT now(),
    updated_at      timestamptz  NOT NULL DEFAULT now(),
    -- Target of composite foreign keys from tenant-owned child tables.
    CONSTRAINT projects_id_org_uq UNIQUE (id, organization_id)
);
CREATE UNIQUE INDEX projects_org_name_uq ON projects (organization_id, lower(name));
CREATE TRIGGER projects_set_updated_at BEFORE UPDATE ON projects
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE websites (
    id                        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id           uuid          NOT NULL,
    project_id                uuid          NOT NULL,
    url                       varchar(2048) NOT NULL,   -- as submitted by the user
    normalized_url            varchar(2048) NOT NULL,   -- canonical form, used for de-duplication
    host                      varchar(255)  NOT NULL,   -- lower-case hostname, used for per-domain throttling
    label                     varchar(160),
    -- Expected measurement behaviour, evaluated by the rule engine, e.g.
    -- {"conversionEvents":[{"name":"purchase","expectedValue":49.0,"currency":"USD"}],
    --  "conversionPage":true, "requireConsentBeforeFiring":true, ...}
    measurement_config        jsonb         NOT NULL DEFAULT '{}'::jsonb,
    schedule_enabled          boolean       NOT NULL DEFAULT false,
    schedule_interval_minutes integer,
    next_scheduled_at         timestamptz,
    created_by                uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at                timestamptz   NOT NULL DEFAULT now(),
    updated_at                timestamptz   NOT NULL DEFAULT now(),
    CONSTRAINT websites_project_fk FOREIGN KEY (project_id, organization_id)
        REFERENCES projects (id, organization_id) ON DELETE CASCADE,
    CONSTRAINT websites_id_org_uq UNIQUE (id, organization_id),
    CONSTRAINT websites_url_scheme_chk CHECK (url ~* '^https?://'),
    CONSTRAINT websites_schedule_chk CHECK (
        (schedule_enabled = false)
        OR (schedule_interval_minutes IS NOT NULL AND schedule_interval_minutes BETWEEN 15 AND 10080)
    ),
    CONSTRAINT websites_config_is_object_chk CHECK (jsonb_typeof(measurement_config) = 'object')
);
CREATE UNIQUE INDEX websites_project_url_uq ON websites (project_id, normalized_url);
CREATE INDEX websites_org_idx ON websites (organization_id);
CREATE INDEX websites_host_idx ON websites (host);
-- Drives the scheduler's "what is due" query without scanning every website.
CREATE INDEX websites_due_idx ON websites (next_scheduled_at) WHERE schedule_enabled;
CREATE TRIGGER websites_set_updated_at BEFORE UPDATE ON websites
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- -----------------------------------------------------------------------------
-- Scans (the logical unit of work) and scan_jobs (the queue entry that runs it)
-- -----------------------------------------------------------------------------
CREATE TABLE scans (
    id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id  uuid         NOT NULL,
    website_id       uuid         NOT NULL,
    status           varchar(16)  NOT NULL DEFAULT 'QUEUED',
    trigger_type     varchar(16)  NOT NULL DEFAULT 'MANUAL',
    requested_by     uuid REFERENCES users (id) ON DELETE SET NULL,
    -- Navigation outcome, filled by the worker.
    http_status      integer,
    final_url        varchar(2048),
    error_code       varchar(40),
    error_message    varchar(1000),
    started_at       timestamptz,
    finished_at      timestamptz,
    duration_ms      integer,
    -- Browser version, viewport, timeouts, worker id, redaction version, ...
    metadata         jsonb        NOT NULL DEFAULT '{}'::jsonb,
    -- Rule-engine output counts, e.g. {"findings":3,"bySeverity":{"HIGH":1,...},"regressions":1}
    summary          jsonb        NOT NULL DEFAULT '{}'::jsonb,
    created_at       timestamptz  NOT NULL DEFAULT now(),
    updated_at       timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT scans_website_fk FOREIGN KEY (website_id, organization_id)
        REFERENCES websites (id, organization_id) ON DELETE CASCADE,
    CONSTRAINT scans_id_org_uq UNIQUE (id, organization_id),
    -- QUEUED -> RUNNING -> CAPTURED -> COMPLETED, or FAILED / CANCELLED at any point.
    -- CAPTURED means "the worker stored evidence; the backend has not analysed it yet".
    CONSTRAINT scans_status_chk CHECK (status IN
        ('QUEUED', 'RUNNING', 'CAPTURED', 'COMPLETED', 'FAILED', 'CANCELLED')),
    CONSTRAINT scans_trigger_chk CHECK (trigger_type IN ('MANUAL', 'SCHEDULED', 'API'))
);
CREATE INDEX scans_website_created_idx ON scans (website_id, created_at DESC);
CREATE INDEX scans_org_status_created_idx ON scans (organization_id, status, created_at DESC);
-- Backend analysis poller: find scans whose evidence is waiting for the rule engine.
CREATE INDEX scans_awaiting_analysis_idx ON scans (updated_at) WHERE status = 'CAPTURED';
CREATE TRIGGER scans_set_updated_at BEFORE UPDATE ON scans
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- PostgreSQL-backed job queue. Delivery is AT-LEAST-ONCE; idempotency comes from
-- the unique scan_id (one job per scan) and from the worker writing results with
-- UPSERTs keyed on scan_id.
CREATE TABLE scan_jobs (
    id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id  uuid         NOT NULL,
    scan_id          uuid         NOT NULL,
    host             varchar(255) NOT NULL,           -- copied from websites.host for throttling
    status           varchar(16)  NOT NULL DEFAULT 'QUEUED',
    attempts         integer      NOT NULL DEFAULT 0,
    max_attempts     integer      NOT NULL DEFAULT 3,
    run_at           timestamptz  NOT NULL DEFAULT now(),   -- not claimable before this (backoff)
    locked_by        varchar(100),                          -- worker id holding the lease
    locked_at        timestamptz,
    lease_expires_at timestamptz,
    heartbeat_at     timestamptz,
    last_error       varchar(2000),
    cancel_requested boolean      NOT NULL DEFAULT false,
    finished_at      timestamptz,
    created_at       timestamptz  NOT NULL DEFAULT now(),
    updated_at       timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT scan_jobs_scan_fk FOREIGN KEY (scan_id, organization_id)
        REFERENCES scans (id, organization_id) ON DELETE CASCADE,
    CONSTRAINT scan_jobs_scan_uq UNIQUE (scan_id),
    -- DEAD = dead-letter: attempts exhausted, kept for inspection / manual requeue.
    CONSTRAINT scan_jobs_status_chk CHECK (status IN
        ('QUEUED', 'RUNNING', 'SUCCEEDED', 'FAILED', 'DEAD', 'CANCELLED')),
    CONSTRAINT scan_jobs_attempts_chk CHECK (attempts >= 0 AND max_attempts >= 1),
    CONSTRAINT scan_jobs_lease_chk CHECK (
        status <> 'RUNNING' OR (locked_by IS NOT NULL AND lease_expires_at IS NOT NULL)
    )
);
-- Claim query: WHERE status='QUEUED' AND run_at <= now() ORDER BY run_at FOR UPDATE SKIP LOCKED.
CREATE INDEX scan_jobs_claim_idx ON scan_jobs (run_at) WHERE status = 'QUEUED';
-- Reaper query: find RUNNING jobs whose lease has expired (worker crashed / hung).
CREATE INDEX scan_jobs_lease_idx ON scan_jobs (lease_expires_at) WHERE status = 'RUNNING';
CREATE INDEX scan_jobs_dead_idx ON scan_jobs (organization_id, finished_at DESC) WHERE status = 'DEAD';
CREATE INDEX scan_jobs_host_running_idx ON scan_jobs (host) WHERE status = 'RUNNING';
CREATE TRIGGER scan_jobs_set_updated_at BEFORE UPDATE ON scan_jobs
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE worker_heartbeats (
    worker_id        varchar(100) PRIMARY KEY,
    hostname         varchar(255),
    version          varchar(40),
    started_at       timestamptz NOT NULL DEFAULT now(),
    last_heartbeat_at timestamptz NOT NULL DEFAULT now(),
    active_jobs      integer     NOT NULL DEFAULT 0,
    max_concurrency  integer     NOT NULL DEFAULT 1
);
CREATE INDEX worker_heartbeats_last_idx ON worker_heartbeats (last_heartbeat_at);

-- -----------------------------------------------------------------------------
-- Evidence captured by the worker (already redacted before it is written)
-- -----------------------------------------------------------------------------
CREATE TABLE scan_captures (
    id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id   uuid        NOT NULL,
    scan_id           uuid        NOT NULL,
    schema_version    integer     NOT NULL DEFAULT 1,
    -- Array of measurement-relevant requests: vendor, method, url (sensitive params redacted),
    -- params (allow-listed), status, failure, timestamps, phase (before/after consent), ...
    network_requests  jsonb       NOT NULL DEFAULT '[]'::jsonb,
    -- Array of observed dataLayer pushes with timestamps.
    data_layer_events jsonb       NOT NULL DEFAULT '[]'::jsonb,
    -- Observable consent signals: CMP detected?, consent default state, consent updates, timings.
    consent_signals   jsonb       NOT NULL DEFAULT '{}'::jsonb,
    request_count_total   integer NOT NULL DEFAULT 0,   -- all requests seen (only measurement ones are stored)
    request_count_stored  integer NOT NULL DEFAULT 0,
    truncated         boolean     NOT NULL DEFAULT false,
    created_at        timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT scan_captures_scan_fk FOREIGN KEY (scan_id, organization_id)
        REFERENCES scans (id, organization_id) ON DELETE CASCADE,
    -- One capture per scan makes the worker's write idempotent (INSERT ... ON CONFLICT (scan_id) DO UPDATE).
    CONSTRAINT scan_captures_scan_uq UNIQUE (scan_id),
    CONSTRAINT scan_captures_requests_array_chk CHECK (jsonb_typeof(network_requests) = 'array'),
    CONSTRAINT scan_captures_datalayer_array_chk CHECK (jsonb_typeof(data_layer_events) = 'array'),
    CONSTRAINT scan_captures_consent_object_chk CHECK (jsonb_typeof(consent_signals) = 'object')
);

-- -----------------------------------------------------------------------------
-- Findings (lifecycle-tracked problems) and their per-scan occurrences
-- -----------------------------------------------------------------------------
CREATE TABLE findings (
    id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id        uuid          NOT NULL,
    website_id             uuid          NOT NULL,
    rule_id                varchar(60)   NOT NULL,   -- e.g. TG-DUP-001
    fingerprint            varchar(128)  NOT NULL,   -- stable identity of "the same problem" across scans
    severity               varchar(10)   NOT NULL,
    status                 varchar(10)   NOT NULL DEFAULT 'OPEN',
    title                  varchar(200)  NOT NULL,
    description            varchar(2000) NOT NULL,
    remediation            varchar(2000) NOT NULL,
    confidence             varchar(10)   NOT NULL,   -- HIGH | MEDIUM | LOW
    confidence_explanation varchar(1000) NOT NULL,   -- what evidence supports this and what is assumed
    evidence               jsonb         NOT NULL DEFAULT '{}'::jsonb,   -- evidence from the latest occurrence
    first_seen_scan_id     uuid,
    last_seen_scan_id      uuid,
    occurrence_count       integer       NOT NULL DEFAULT 1,
    first_seen_at          timestamptz   NOT NULL DEFAULT now(),
    last_seen_at           timestamptz   NOT NULL DEFAULT now(),
    resolved_at            timestamptz,
    ignored_by             uuid REFERENCES users (id) ON DELETE SET NULL,
    ignored_reason         varchar(500),
    created_at             timestamptz   NOT NULL DEFAULT now(),
    updated_at             timestamptz   NOT NULL DEFAULT now(),
    CONSTRAINT findings_website_fk FOREIGN KEY (website_id, organization_id)
        REFERENCES websites (id, organization_id) ON DELETE CASCADE,
    CONSTRAINT findings_first_scan_fk FOREIGN KEY (first_seen_scan_id, organization_id)
        REFERENCES scans (id, organization_id) ON DELETE SET NULL (first_seen_scan_id),
    CONSTRAINT findings_last_scan_fk FOREIGN KEY (last_seen_scan_id, organization_id)
        REFERENCES scans (id, organization_id) ON DELETE SET NULL (last_seen_scan_id),
    CONSTRAINT findings_id_org_uq UNIQUE (id, organization_id),
    CONSTRAINT findings_severity_chk CHECK (severity IN ('CRITICAL', 'HIGH', 'MEDIUM', 'LOW', 'INFO')),
    CONSTRAINT findings_status_chk CHECK (status IN ('OPEN', 'RESOLVED', 'REGRESSED', 'IGNORED')),
    CONSTRAINT findings_confidence_chk CHECK (confidence IN ('HIGH', 'MEDIUM', 'LOW'))
);
-- Fingerprint identity: re-running analysis on the same scan upserts rather than duplicating.
CREATE UNIQUE INDEX findings_website_fingerprint_uq ON findings (website_id, fingerprint);
CREATE INDEX findings_org_status_severity_idx ON findings (organization_id, status, severity);
CREATE INDEX findings_org_rule_idx ON findings (organization_id, rule_id);
CREATE INDEX findings_website_status_idx ON findings (website_id, status);
CREATE TRIGGER findings_set_updated_at BEFORE UPDATE ON findings
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- Which findings were present in which scan (and the evidence at that moment).
-- This is what makes "what changed between scan A and scan B" answerable.
CREATE TABLE scan_findings (
    scan_id         uuid        NOT NULL,
    finding_id      uuid        NOT NULL,
    organization_id uuid        NOT NULL,
    severity        varchar(10) NOT NULL,
    evidence        jsonb       NOT NULL DEFAULT '{}'::jsonb,
    created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (scan_id, finding_id),
    CONSTRAINT scan_findings_scan_fk FOREIGN KEY (scan_id, organization_id)
        REFERENCES scans (id, organization_id) ON DELETE CASCADE,
    CONSTRAINT scan_findings_finding_fk FOREIGN KEY (finding_id, organization_id)
        REFERENCES findings (id, organization_id) ON DELETE CASCADE,
    CONSTRAINT scan_findings_severity_chk CHECK (severity IN ('CRITICAL', 'HIGH', 'MEDIUM', 'LOW', 'INFO'))
);
CREATE INDEX scan_findings_finding_idx ON scan_findings (finding_id);

-- -----------------------------------------------------------------------------
-- Baselines & regressions
-- -----------------------------------------------------------------------------
-- A website has at most one ACTIVE baseline. By default it rolls forward to the
-- most recent successful scan; a user may PIN a known-good scan so it stops rolling.
CREATE TABLE scan_baselines (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid        NOT NULL,
    website_id      uuid        NOT NULL,
    scan_id         uuid        NOT NULL,
    pinned          boolean     NOT NULL DEFAULT false,
    active          boolean     NOT NULL DEFAULT true,
    selected_by     uuid REFERENCES users (id) ON DELETE SET NULL,   -- NULL = automatic selection
    reason          varchar(200),
    created_at      timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT scan_baselines_website_fk FOREIGN KEY (website_id, organization_id)
        REFERENCES websites (id, organization_id) ON DELETE CASCADE,
    CONSTRAINT scan_baselines_scan_fk FOREIGN KEY (scan_id, organization_id)
        REFERENCES scans (id, organization_id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX scan_baselines_one_active_uq ON scan_baselines (website_id) WHERE active;
CREATE INDEX scan_baselines_scan_idx ON scan_baselines (scan_id);

CREATE TABLE regression_events (
    id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id  uuid         NOT NULL,
    website_id       uuid         NOT NULL,
    baseline_scan_id uuid         NOT NULL,
    current_scan_id  uuid         NOT NULL,
    regression_type  varchar(30)  NOT NULL,
    -- What the regression is about, e.g. "event:purchase" or "vendor:ga4"; part of the idempotency key.
    subject_key      varchar(200) NOT NULL,
    severity         varchar(10)  NOT NULL,
    summary          varchar(500) NOT NULL,
    details          jsonb        NOT NULL DEFAULT '{}'::jsonb,   -- {"before": ..., "after": ...}
    finding_id       uuid,
    detected_at      timestamptz  NOT NULL DEFAULT now(),
    CONSTRAINT regression_events_website_fk FOREIGN KEY (website_id, organization_id)
        REFERENCES websites (id, organization_id) ON DELETE CASCADE,
    CONSTRAINT regression_events_baseline_fk FOREIGN KEY (baseline_scan_id, organization_id)
        REFERENCES scans (id, organization_id) ON DELETE CASCADE,
    CONSTRAINT regression_events_current_fk FOREIGN KEY (current_scan_id, organization_id)
        REFERENCES scans (id, organization_id) ON DELETE CASCADE,
    CONSTRAINT regression_events_finding_fk FOREIGN KEY (finding_id, organization_id)
        REFERENCES findings (id, organization_id) ON DELETE SET NULL (finding_id),
    CONSTRAINT regression_events_type_chk CHECK (regression_type IN (
        'MISSING_EVENT', 'DUPLICATE_EVENT', 'VALUE_CHANGED', 'CURRENCY_CHANGED',
        'REQUEST_FAILED', 'TAG_REMOVED', 'CONSENT_BEHAVIOR_CHANGED')),
    CONSTRAINT regression_events_severity_chk CHECK (severity IN ('CRITICAL', 'HIGH', 'MEDIUM', 'LOW', 'INFO')),
    CONSTRAINT regression_events_distinct_scans_chk CHECK (baseline_scan_id <> current_scan_id)
);
-- Re-running regression detection for a scan is idempotent.
CREATE UNIQUE INDEX regression_events_idem_uq
    ON regression_events (current_scan_id, regression_type, subject_key);
CREATE INDEX regression_events_website_detected_idx ON regression_events (website_id, detected_at DESC);
CREATE INDEX regression_events_org_detected_idx ON regression_events (organization_id, detected_at DESC);

-- -----------------------------------------------------------------------------
-- Audit trail (append-only by convention; never updated by the application)
-- -----------------------------------------------------------------------------
CREATE TABLE audit_logs (
    id              bigserial PRIMARY KEY,
    organization_id uuid REFERENCES organizations (id) ON DELETE CASCADE,
    actor_user_id   uuid REFERENCES users (id) ON DELETE SET NULL,
    action          varchar(60)  NOT NULL,      -- e.g. WEBSITE_CREATED, MEMBER_ROLE_CHANGED, LOGIN_FAILED
    entity_type     varchar(40),
    entity_id       varchar(64),
    details         jsonb        NOT NULL DEFAULT '{}'::jsonb,
    ip_address      varchar(45),
    created_at      timestamptz  NOT NULL DEFAULT now()
);
CREATE INDEX audit_logs_org_created_idx ON audit_logs (organization_id, created_at DESC);
CREATE INDEX audit_logs_actor_idx ON audit_logs (actor_user_id, created_at DESC);
