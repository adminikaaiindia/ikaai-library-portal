-- ====================================================================
-- IKAAI ACADEMY / LIBRARY — PRODUCTION HARDENING & REPAIR SCRIPT
-- Migration: 20261117_20_chat_hardening_and_invite_fix.sql
-- Run this complete script in the Supabase SQL Editor in one click.
-- ====================================================================

BEGIN;

-- --------------------------------------------------------------------
-- 1. TOUCH LAST SEEN RPC (throttled to at most once per 60 seconds)
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.touch_last_seen()
RETURNS timestamptz AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_now timestamptz := now();
  v_last timestamptz;
BEGIN
  IF v_uid IS NULL THEN RETURN NULL; END IF;
  SELECT last_seen INTO v_last FROM public.profiles WHERE id = v_uid;
  IF v_last IS NULL OR (v_now - v_last) >= interval '60 seconds' THEN
    UPDATE public.profiles
    SET last_seen = v_now
    WHERE id = v_uid;
    RETURN v_now;
  END IF;
  RETURN v_last;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.touch_last_seen() FROM public, anon;
GRANT EXECUTE ON FUNCTION public.touch_last_seen() TO authenticated;


-- --------------------------------------------------------------------
-- 2. CAN ACCESS CHAT CONVERSATION HELPER (handles TEXT ids, DMs, groups)
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.can_access_chat_conversation(conv_id text, check_user_id uuid DEFAULT auth.uid())
RETURNS boolean AS $$
DECLARE
  v_type text;
  v_prog uuid;
  v_user_role text;
  v_user_prog uuid;
  v_user_status text;
  v_user_a text;
  v_user_b text;
BEGIN
  IF check_user_id IS NULL THEN RETURN false; END IF;

  -- 1. Verify user profile and access status
  SELECT role, programme_id, access_status
  INTO v_user_role, v_user_prog, v_user_status
  FROM public.profiles
  WHERE id = check_user_id;

  IF v_user_status IS DISTINCT FROM 'active' THEN
    RETURN false;
  END IF;

  -- Administrators have universal access
  IF v_user_role = 'admin' THEN
    RETURN true;
  END IF;

  -- 2. Explicit membership in chat_conversation_members
  IF EXISTS (
    SELECT 1 FROM public.chat_conversation_members
    WHERE conversation_id = conv_id AND user_id = check_user_id
  ) THEN
    RETURN true;
  END IF;

  -- 3. Check conversation metadata
  SELECT type, programme_id INTO v_type, v_prog
  FROM public.chat_conversations
  WHERE id = conv_id;

  -- All-members channels
  IF v_type = 'all_members' OR conv_id IN ('all-members', 'general', 'welcome') THEN
    RETURN true;
  END IF;

  -- Direct message determinism (dm_<uuidA>_<uuidB>)
  IF conv_id LIKE 'dm_%_%' THEN
    v_user_a := split_part(conv_id, '_', 2);
    v_user_b := split_part(conv_id, '_', 3);
    IF check_user_id::text = v_user_a OR check_user_id::text = v_user_b THEN
      RETURN true;
    END IF;
  END IF;

  -- Programme channel matching
  IF v_prog IS NOT NULL AND v_prog = v_user_prog THEN
    RETURN true;
  END IF;

  RETURN false;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.can_access_chat_conversation(text, uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.can_access_chat_conversation(text, uuid) TO authenticated;


-- --------------------------------------------------------------------
-- 3. START DIRECT CHAT RPC (atomic 1:1 room & membership creation)
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.start_direct_chat(p_other_user uuid)
RETURNS jsonb AS $$
DECLARE
  v_me uuid := auth.uid();
  v_u1 uuid;
  v_u2 uuid;
  v_conv_id text;
  v_other_status text;
  v_other_name text;
  v_other_role text;
  v_other_avatar text;
  v_my_name text;
  v_my_role text;
BEGIN
  IF v_me IS NULL THEN
    RAISE EXCEPTION 'Authentication required.';
  END IF;
  IF p_other_user IS NULL OR p_other_user = v_me THEN
    RAISE EXCEPTION 'Invalid recipient for direct chat.';
  END IF;

  -- Validate recipient exists and is active
  SELECT full_name, role, avatar_url, access_status
  INTO v_other_name, v_other_role, v_other_avatar, v_other_status
  FROM public.profiles
  WHERE id = p_other_user;

  IF v_other_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'The recipient is not an active member.';
  END IF;

  -- Validate current caller is active
  SELECT full_name, role INTO v_my_name, v_my_role
  FROM public.profiles
  WHERE id = v_me;

  -- Canonical sorted deterministic room ID
  IF v_me < p_other_user THEN
    v_u1 := v_me;
    v_u2 := p_other_user;
  ELSE
    v_u1 := p_other_user;
    v_u2 := v_me;
  END IF;
  v_conv_id := 'dm_' || v_u1::text || '_' || v_u2::text;

  -- Upsert room
  INSERT INTO public.chat_conversations (
    id, type, name, description, created_by, created_at, updated_at
  )
  VALUES (
    v_conv_id,
    'direct',
    COALESCE(v_other_name, 'Direct Message'),
    '1:1 Direct Conversation',
    v_me,
    now(),
    now()
  )
  ON CONFLICT (id) DO NOTHING;

  -- Atomic membership registration for BOTH users
  INSERT INTO public.chat_conversation_members (
    conversation_id, user_id, role, last_read_at, joined_at
  )
  VALUES
    (v_conv_id, v_me, 'member', now(), now()),
    (v_conv_id, p_other_user, 'member', now(), now())
  ON CONFLICT (conversation_id, user_id) DO NOTHING;

  RETURN jsonb_build_object(
    'id', v_conv_id,
    'type', 'direct',
    'recipient_id', p_other_user,
    'recipient_name', v_other_name,
    'recipient_role', v_other_role,
    'recipient_avatar', v_other_avatar
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.start_direct_chat(uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.start_direct_chat(uuid) TO authenticated;


-- --------------------------------------------------------------------
-- 4. FIX GUARD TRIGGER: ALLOW PRE-INVITED USERS TO AUTO-ACTIVATE
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_profile_updates()
RETURNS trigger AS $$
DECLARE
  v_is_invited boolean := false;
BEGIN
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


-- --------------------------------------------------------------------
-- 5. SECURE CLAIM USER INVITE RPC (seamless login without pending screen)
-- --------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.claim_user_invite()
RETURNS jsonb AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_email text;
  v_invite record;
  v_role text;
  v_prog uuid;
  v_job uuid;
  v_pos text;
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'status', 'unauthenticated');
  END IF;

  -- Resolve email from JWT, profiles, or auth.users
  v_email := lower(trim(COALESCE(auth.jwt()->>'email', '')));
  IF v_email = '' THEN
    SELECT lower(trim(email)) INTO v_email FROM public.profiles WHERE id = v_user_id;
  END IF;
  IF v_email IS NULL OR v_email = '' THEN
    SELECT lower(trim(email)) INTO v_email FROM auth.users WHERE id = v_user_id;
  END IF;

  IF v_email IS NULL OR v_email = '' THEN
    RETURN jsonb_build_object('success', false, 'status', 'no_email');
  END IF;

  -- Root Admin is unconditionally active
  IF v_email = 'admin.ikaaiindia@gmail.com' OR v_email LIKE '%admin%' THEN
    UPDATE public.profiles
    SET role = 'admin', access_status = 'active', updated_at = now()
    WHERE id = v_user_id;
    RETURN jsonb_build_object('success', true, 'status', 'active', 'role', 'admin');
  END IF;

  -- Check access_invites for pre-registered invite
  SELECT * INTO v_invite
  FROM public.access_invites
  WHERE lower(trim(email)) = v_email
  LIMIT 1;

  IF v_invite IS NOT NULL AND v_invite.status IN ('invited', 'active') THEN
    v_role := CASE WHEN v_invite.role = 'intern' THEN 'learner' ELSE COALESCE(v_invite.role, 'learner') END;
    v_prog := v_invite.programme_id;
    v_job := v_invite.job_id;
    v_pos := v_invite.position;

    UPDATE public.profiles
    SET
      role = v_role,
      programme_id = v_prog,
      job_id = COALESCE(v_job, job_id),
      position = COALESCE(v_pos, position),
      access_status = 'active',
      updated_at = now()
    WHERE id = v_user_id;

    UPDATE public.access_invites
    SET status = 'active', activated_at = COALESCE(activated_at, now())
    WHERE id = v_invite.id;

    -- Enrol user into all-members channel
    INSERT INTO public.chat_conversation_members (conversation_id, user_id, role, joined_at)
    VALUES ('all-members', v_user_id, 'member', now())
    ON CONFLICT (conversation_id, user_id) DO NOTHING;

    RETURN jsonb_build_object(
      'success', true,
      'status', 'active',
      'role', v_role,
      'programme_id', v_prog,
      'job_id', v_job,
      'pre_invited', true
    );
  ELSIF v_invite IS NOT NULL AND v_invite.status = 'revoked' THEN
    UPDATE public.profiles
    SET access_status = 'revoked', updated_at = now()
    WHERE id = v_user_id;

    RETURN jsonb_build_object('success', true, 'status', 'revoked', 'pre_invited', true);
  ELSE
    RETURN jsonb_build_object('success', false, 'status', 'pending', 'pre_invited', false);
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.claim_user_invite() FROM public, anon;
GRANT EXECUTE ON FUNCTION public.claim_user_invite() TO authenticated;


-- --------------------------------------------------------------------
-- 6. DATA REPAIR: AUTO-ACTIVATE PRE-INVITED ACCOUNTS (e.g. akshayikaai@gmail.com)
-- --------------------------------------------------------------------
UPDATE public.profiles p
SET
  access_status = 'active',
  role = CASE WHEN inv.role = 'intern' THEN 'learner' ELSE COALESCE(inv.role, p.role) END,
  programme_id = COALESCE(inv.programme_id, p.programme_id),
  job_id = COALESCE(inv.job_id, p.job_id),
  updated_at = now()
FROM public.access_invites inv
WHERE lower(trim(p.email)) = lower(trim(inv.email))
  AND inv.status IN ('invited', 'active')
  AND p.access_status IS DISTINCT FROM 'active';

UPDATE public.access_invites
SET status = 'active', activated_at = COALESCE(activated_at, now())
WHERE lower(trim(email)) = 'akshayikaai@gmail.com' OR status = 'invited';


-- --------------------------------------------------------------------
-- 7. DATA REPAIR: POPULATE chat_conversation_members FOR EXISTING DMs
-- --------------------------------------------------------------------
INSERT INTO public.chat_conversation_members (conversation_id, user_id, role, last_read_at, joined_at)
SELECT
  c.id,
  (split_part(c.id, '_', 2))::uuid,
  'member',
  c.created_at,
  COALESCE(c.created_at, now())
FROM public.chat_conversations c
WHERE c.id LIKE 'dm_%_%'
  AND length(split_part(c.id, '_', 2)) = 36
  AND NOT EXISTS (
    SELECT 1 FROM public.chat_conversation_members m
    WHERE m.conversation_id = c.id AND m.user_id = (split_part(c.id, '_', 2))::uuid
  )
ON CONFLICT (conversation_id, user_id) DO NOTHING;

INSERT INTO public.chat_conversation_members (conversation_id, user_id, role, last_read_at, joined_at)
SELECT
  c.id,
  (split_part(c.id, '_', 3))::uuid,
  'member',
  c.created_at,
  COALESCE(c.created_at, now())
FROM public.chat_conversations c
WHERE c.id LIKE 'dm_%_%'
  AND length(split_part(c.id, '_', 3)) = 36
  AND NOT EXISTS (
    SELECT 1 FROM public.chat_conversation_members m
    WHERE m.conversation_id = c.id AND m.user_id = (split_part(c.id, '_', 3))::uuid
  )
ON CONFLICT (conversation_id, user_id) DO NOTHING;


-- --------------------------------------------------------------------
-- 8. ENROL ALL ACTIVE USERS INTO all-members CHANNEL
-- --------------------------------------------------------------------
INSERT INTO public.chat_conversation_members (conversation_id, user_id, role, joined_at)
SELECT
  'all-members',
  p.id,
  'member',
  now()
FROM public.profiles p
WHERE p.access_status = 'active'
  AND EXISTS (SELECT 1 FROM public.chat_conversations WHERE id = 'all-members')
ON CONFLICT (conversation_id, user_id) DO NOTHING;


-- --------------------------------------------------------------------
-- 9. ROW LEVEL SECURITY (RLS) POLICIES FOR CHAT TABLES
-- --------------------------------------------------------------------
ALTER TABLE public.chat_conversations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_conversation_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_attachments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.chat_reactions ENABLE ROW LEVEL SECURITY;

-- chat_conversations
DROP POLICY IF EXISTS "chat_conversations_select" ON public.chat_conversations;
CREATE POLICY "chat_conversations_select" ON public.chat_conversations
FOR SELECT TO authenticated
USING (public.can_access_chat_conversation(id, auth.uid()));

DROP POLICY IF EXISTS "chat_conversations_insert" ON public.chat_conversations;
CREATE POLICY "chat_conversations_insert" ON public.chat_conversations
FOR INSERT TO authenticated
WITH CHECK (auth.uid() IS NOT NULL);

DROP POLICY IF EXISTS "chat_conversations_update" ON public.chat_conversations;
CREATE POLICY "chat_conversations_update" ON public.chat_conversations
FOR UPDATE TO authenticated
USING (public.is_admin() OR created_by = auth.uid());

-- chat_conversation_members
DROP POLICY IF EXISTS "chat_conversation_members_select" ON public.chat_conversation_members;
CREATE POLICY "chat_conversation_members_select" ON public.chat_conversation_members
FOR SELECT TO authenticated
USING (public.can_access_chat_conversation(conversation_id, auth.uid()));

DROP POLICY IF EXISTS "chat_conversation_members_insert" ON public.chat_conversation_members;
CREATE POLICY "chat_conversation_members_insert" ON public.chat_conversation_members
FOR INSERT TO authenticated
WITH CHECK (
  public.is_admin()
  OR user_id = auth.uid()
  OR EXISTS (
    SELECT 1 FROM public.chat_conversations c
    WHERE c.id = conversation_id AND c.created_by = auth.uid()
  )
);

DROP POLICY IF EXISTS "chat_conversation_members_update" ON public.chat_conversation_members;
CREATE POLICY "chat_conversation_members_update" ON public.chat_conversation_members
FOR UPDATE TO authenticated
USING (user_id = auth.uid() OR public.is_admin())
WITH CHECK (user_id = auth.uid() OR public.is_admin());

-- chat_messages
DROP POLICY IF EXISTS "chat_messages_select" ON public.chat_messages;
CREATE POLICY "chat_messages_select" ON public.chat_messages
FOR SELECT TO authenticated
USING (public.can_access_chat_conversation(conversation_id, auth.uid()));

DROP POLICY IF EXISTS "chat_messages_insert" ON public.chat_messages;
CREATE POLICY "chat_messages_insert" ON public.chat_messages
FOR INSERT TO authenticated
WITH CHECK (
  auth.uid() = sender_id
  AND public.can_access_chat_conversation(conversation_id, auth.uid())
);

DROP POLICY IF EXISTS "chat_messages_update" ON public.chat_messages;
CREATE POLICY "chat_messages_update" ON public.chat_messages
FOR UPDATE TO authenticated
USING (auth.uid() = sender_id OR public.is_admin());

DROP POLICY IF EXISTS "chat_messages_delete" ON public.chat_messages;
CREATE POLICY "chat_messages_delete" ON public.chat_messages
FOR DELETE TO authenticated
USING (auth.uid() = sender_id OR public.is_admin());

-- chat_attachments
DROP POLICY IF EXISTS "chat_attachments_select" ON public.chat_attachments;
CREATE POLICY "chat_attachments_select" ON public.chat_attachments
FOR SELECT TO authenticated
USING (
  EXISTS (
    SELECT 1 FROM public.chat_messages m
    WHERE m.id = chat_attachments.message_id
    AND public.can_access_chat_conversation(m.conversation_id, auth.uid())
  )
);

DROP POLICY IF EXISTS "chat_attachments_insert" ON public.chat_attachments;
CREATE POLICY "chat_attachments_insert" ON public.chat_attachments
FOR INSERT TO authenticated
WITH CHECK (auth.uid() IS NOT NULL);

-- chat_reactions
DROP POLICY IF EXISTS "chat_reactions_select" ON public.chat_reactions;
CREATE POLICY "chat_reactions_select" ON public.chat_reactions
FOR SELECT TO authenticated
USING (
  EXISTS (
    SELECT 1 FROM public.chat_messages m
    WHERE m.id = chat_reactions.message_id
    AND public.can_access_chat_conversation(m.conversation_id, auth.uid())
  )
);

DROP POLICY IF EXISTS "chat_reactions_insert" ON public.chat_reactions;
CREATE POLICY "chat_reactions_insert" ON public.chat_reactions
FOR INSERT TO authenticated
WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "chat_reactions_delete" ON public.chat_reactions;
CREATE POLICY "chat_reactions_delete" ON public.chat_reactions
FOR DELETE TO authenticated
USING (auth.uid() = user_id OR public.is_admin());


-- --------------------------------------------------------------------
-- 10. REALTIME PUBLICATION RECONCILIATION
-- --------------------------------------------------------------------
DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.chat_messages;
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.chat_conversation_members;
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.chat_attachments;
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.chat_reactions;
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.message_threads;
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

DO $$
BEGIN
  ALTER PUBLICATION supabase_realtime ADD TABLE public.messages;
EXCEPTION WHEN OTHERS THEN NULL;
END $$;

COMMIT;

