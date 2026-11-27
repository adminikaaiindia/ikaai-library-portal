-- ==============================================================================
-- Migration: 20261117_21_promote_akshayikaai_to_admin.sql
-- Description: Allow database admin migrations & grant permanent admin to akshayikaai@gmail.com
-- ==============================================================================

BEGIN;

-- 1. Update guard_profile_updates trigger to allow direct SQL Editor / DBA executions (auth.uid() is null)
CREATE OR REPLACE FUNCTION public.guard_profile_updates()
RETURNS trigger AS $$
DECLARE
  v_is_invited boolean := false;
BEGIN
  -- If executed directly via database console / migrations (auth.uid() is null), permit administrative changes
  IF auth.uid() IS NULL THEN
    NEW.updated_at := now();
    RETURN NEW;
  END IF;

  IF NOT public.is_admin() THEN
    -- If user is claiming an invite that matches their email in access_invites, permit activation
    IF NEW.access_status = 'active' AND OLD.access_status IS DISTINCT FROM 'active' THEN
      SELECT EXISTS (
        SELECT 1 FROM public.access_invites
        WHERE lower(trim(email)) = lower(trim(COALESCE(NEW.email, OLD.email)))
        AND status IN ('invited', 'active')
      ) INTO v_is_invited;

      IF NOT v_is_invited THEN
        RAISE EXCEPTION 'Only administrators can change account access approval status.';
      END IF;
    END IF;

    -- Non-admins cannot modify account roles unless matching an active invite
    IF NEW.role IS DISTINCT FROM OLD.role AND NOT v_is_invited THEN
      RAISE EXCEPTION 'Only administrators can change account roles.';
    END IF;

    -- Non-admins cannot modify email addresses
    IF NEW.email IS DISTINCT FROM OLD.email THEN
      RAISE EXCEPTION 'Only administrators can change email addresses.';
    END IF;

    -- Non-admins cannot modify office branch location
    IF NEW.branch IS DISTINCT FROM OLD.branch THEN
      RAISE EXCEPTION 'Only administrators can change branch location.';
    END IF;

    -- Non-admins cannot modify position title unless matching invite
    IF NEW.position IS DISTINCT FROM OLD.position AND NOT v_is_invited THEN
      RAISE EXCEPTION 'Only administrators can change position title.';
    END IF;

    -- Non-admins cannot modify assigned programme_id unless matching invite
    IF NEW.programme_id IS DISTINCT FROM OLD.programme_id AND NOT v_is_invited THEN
      RAISE EXCEPTION 'Only administrators can reassign programmes.';
    END IF;

    -- Non-admins cannot modify assigned job_id unless matching invite
    IF NEW.job_id IS DISTINCT FROM OLD.job_id AND NOT v_is_invited THEN
      RAISE EXCEPTION 'Only administrators can change assigned job role.';
    END IF;
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 2. Upgrade akshayikaai@gmail.com in public.profiles to Administrator
UPDATE public.profiles
SET 
  role = 'admin',
  programme_id = NULL,
  position = 'Administrator',
  access_status = 'active',
  updated_at = now()
WHERE lower(trim(email)) = 'akshayikaai@gmail.com';

-- 3. Ensure access_invites records akshayikaai@gmail.com as Admin
INSERT INTO public.access_invites (email, role, programme_id, status, created_at, activated_at)
VALUES ('akshayikaai@gmail.com', 'admin', NULL, 'active', now(), now())
ON CONFLICT (email) DO UPDATE 
SET role = 'admin', programme_id = NULL, status = 'active';

COMMIT;

-- 4. Verification Check: View the updated profile immediately
SELECT id, email, role, position, programme_id, access_status
FROM public.profiles
WHERE lower(trim(email)) = 'akshayikaai@gmail.com';
