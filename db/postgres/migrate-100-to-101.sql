-- Schema 101: RFC 0009 Phase 3 — team MR review provenance and
-- GitHub-aligned organization_membership / team_membership / team_repository webhooks.

-- 1. Track optional team provenance on merge_review_request rows so
--    @org/team review requests retain UI attribution and survive team deletion.
ALTER TABLE merge_review_request
  ADD COLUMN requested_via_team_id BIGINT REFERENCES team(id) ON DELETE SET NULL;

CREATE INDEX merge_review_request_team_idx
  ON merge_review_request (requested_via_team_id)
  WHERE requested_via_team_id IS NOT NULL;

-- 2. Migrate pre-Phase-3 organization_webhook subscriptions from legacy
--    team_membership (which tracked organization_member) to organization_membership.
UPDATE organization_webhook
SET events = (
  SELECT string_agg(ev, ',' ORDER BY ord)
  FROM (
    SELECT ev, MIN(ord) AS ord
    FROM unnest(string_to_array(events, ',')) WITH ORDINALITY AS t(raw_ev, ord)
    CROSS JOIN LATERAL (
      SELECT CASE
        WHEN raw_ev = 'team_membership' THEN 'organization_membership'
        ELSE raw_ev
      END AS ev
    ) mapped
    GROUP BY ev
  ) dedup
)
WHERE strpos(',' || events || ',', ',team_membership,') > 0;

-- 3. Emit organization_membership on organization_member changes.
CREATE OR REPLACE FUNCTION mh_webhook_organization_membership() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  v_org_id BIGINT;
  v_user_id BIGINT;
  v_role TEXT;
  v_action TEXT;
  v_org_key TEXT;
  v_user_key TEXT;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_org_id := OLD.organization_id;
    v_user_id := OLD.user_id;
    v_role := OLD.role;
    v_action := 'removed';
  ELSIF TG_OP = 'INSERT' THEN
    v_org_id := NEW.organization_id;
    v_user_id := NEW.user_id;
    v_role := NEW.role;
    v_action := 'added';
  ELSE
    v_org_id := NEW.organization_id;
    v_user_id := NEW.user_id;
    v_role := NEW.role;
    v_action := 'role_updated';
  END IF;
  SELECT name_key INTO v_org_key FROM organization WHERE id = v_org_id;
  SELECT name_key INTO v_user_key FROM "user" WHERE id = v_user_id;
  IF v_org_key IS NOT NULL AND EXISTS (
    SELECT 1 FROM organization_webhook h
    WHERE h.organization_id = v_org_id
      AND h.active = TRUE
      AND strpos(',' || h.events || ',', ',organization_membership,') > 0
  ) THEN
    INSERT INTO organization_webhook_event (organization_id, repository_id, event_key, kind, payload)
    VALUES (
      v_org_id,
      NULL,
      'organization_membership:' || v_org_id || ':' || v_user_id || ':' || v_action || ':' || v_role || ':' || extract(epoch FROM clock_timestamp())::text,
      'organization_membership',
      jsonb_build_object(
        'schema_version', 1,
        'event', 'organization_membership',
        'action', v_action,
        'organization', v_org_key,
        'member', jsonb_build_object(
          'id', v_user_id,
          'username', COALESCE(v_user_key, ''),
          'role', v_role
        ),
        'occurred_at', to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
      )::text
    )
    ON CONFLICT DO NOTHING;
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$;

-- 4. Emit team_membership on flat org team_member changes.
CREATE OR REPLACE FUNCTION mh_webhook_team_membership() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  v_org_id BIGINT;
  v_team_id BIGINT;
  v_user_id BIGINT;
  v_role TEXT;
  v_action TEXT;
  v_org_key TEXT;
  v_team_slug TEXT;
  v_team_display TEXT;
  v_user_key TEXT;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_org_id := OLD.organization_id;
    v_team_id := OLD.team_id;
    v_user_id := OLD.user_id;
    v_role := OLD.role;
    v_action := 'removed';
  ELSIF TG_OP = 'INSERT' THEN
    v_org_id := NEW.organization_id;
    v_team_id := NEW.team_id;
    v_user_id := NEW.user_id;
    v_role := NEW.role;
    v_action := 'added';
  ELSE
    v_org_id := NEW.organization_id;
    v_team_id := NEW.team_id;
    v_user_id := NEW.user_id;
    v_role := NEW.role;
    v_action := 'role_updated';
  END IF;
  SELECT name_key INTO v_org_key FROM organization WHERE id = v_org_id;
  SELECT slug, display_name INTO v_team_slug, v_team_display
  FROM team
  WHERE id = v_team_id AND organization_id = v_org_id;
  SELECT name_key INTO v_user_key FROM "user" WHERE id = v_user_id;
  IF v_org_key IS NOT NULL AND v_team_slug IS NOT NULL AND EXISTS (
    SELECT 1 FROM organization_webhook h
    WHERE h.organization_id = v_org_id
      AND h.active = TRUE
      AND strpos(',' || h.events || ',', ',team_membership,') > 0
  ) THEN
    INSERT INTO organization_webhook_event (organization_id, repository_id, event_key, kind, payload)
    VALUES (
      v_org_id,
      NULL,
      'team_membership:' || v_org_id || ':' || v_team_id || ':' || v_user_id || ':' || v_action || ':' || v_role || ':' || extract(epoch FROM clock_timestamp())::text,
      'team_membership',
      jsonb_build_object(
        'schema_version', 1,
        'event', 'team_membership',
        'action', v_action,
        'organization', v_org_key,
        'team', jsonb_build_object(
          'id', v_team_id,
          'slug', v_team_slug,
          'display_name', COALESCE(v_team_display, v_team_slug)
        ),
        'member', jsonb_build_object(
          'id', v_user_id,
          'username', COALESCE(v_user_key, ''),
          'role', v_role
        ),
        'occurred_at', to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
      )::text
    )
    ON CONFLICT DO NOTHING;
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$;

CREATE TRIGGER webhook_team_membership_change
AFTER INSERT OR UPDATE OF role OR DELETE ON team_member
FOR EACH ROW EXECUTE FUNCTION mh_webhook_team_membership();

-- 5. Emit team_repository on flat org team_repository grant changes.
CREATE OR REPLACE FUNCTION mh_webhook_team_repository() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
  v_org_id BIGINT;
  v_team_id BIGINT;
  v_repo_id BIGINT;
  v_role TEXT;
  v_action TEXT;
  v_org_key TEXT;
  v_team_slug TEXT;
  v_team_display TEXT;
  v_repo_name TEXT;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_org_id := OLD.organization_id;
    v_team_id := OLD.team_id;
    v_repo_id := OLD.repository_id;
    v_role := OLD.role;
    v_action := 'removed';
  ELSIF TG_OP = 'INSERT' THEN
    v_org_id := NEW.organization_id;
    v_team_id := NEW.team_id;
    v_repo_id := NEW.repository_id;
    v_role := NEW.role;
    v_action := 'added';
  ELSE
    v_org_id := NEW.organization_id;
    v_team_id := NEW.team_id;
    v_repo_id := NEW.repository_id;
    v_role := NEW.role;
    v_action := 'role_updated';
  END IF;
  SELECT name_key INTO v_org_key FROM organization WHERE id = v_org_id;
  SELECT slug, display_name INTO v_team_slug, v_team_display
  FROM team
  WHERE id = v_team_id AND organization_id = v_org_id;
  SELECT name INTO v_repo_name FROM repository WHERE id = v_repo_id;
  IF v_org_key IS NOT NULL AND v_team_slug IS NOT NULL AND v_repo_name IS NOT NULL AND EXISTS (
    SELECT 1 FROM organization_webhook h
    WHERE h.organization_id = v_org_id
      AND h.active = TRUE
      AND strpos(',' || h.events || ',', ',team_repository,') > 0
  ) THEN
    INSERT INTO organization_webhook_event (organization_id, repository_id, event_key, kind, payload)
    VALUES (
      v_org_id,
      v_repo_id,
      'team_repository:' || v_org_id || ':' || v_team_id || ':' || v_repo_id || ':' || v_action || ':' || v_role || ':' || extract(epoch FROM clock_timestamp())::text,
      'team_repository',
      jsonb_build_object(
        'schema_version', 1,
        'event', 'team_repository',
        'action', v_action,
        'organization', v_org_key,
        'team', jsonb_build_object(
          'id', v_team_id,
          'slug', v_team_slug,
          'display_name', COALESCE(v_team_display, v_team_slug)
        ),
        'repository', jsonb_build_object(
          'id', v_repo_id,
          'name', v_repo_name
        ),
        'role', v_role,
        'occurred_at', to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS')
      )::text
    )
    ON CONFLICT DO NOTHING;
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$;

CREATE TRIGGER webhook_team_repository_change
AFTER INSERT OR UPDATE OF role OR DELETE ON team_repository
FOR EACH ROW EXECUTE FUNCTION mh_webhook_team_repository();
