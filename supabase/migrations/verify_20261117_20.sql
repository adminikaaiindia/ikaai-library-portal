-- Read-only verification check for Migration 20261117_20
SELECT routine_name, routine_type
FROM information_schema.routines
WHERE routine_schema = 'public'
  AND routine_name IN ('touch_last_seen', 'can_access_chat_conversation', 'start_direct_chat', 'claim_user_invite', 'guard_profile_updates');

-- Check policy count on chat tables
SELECT tablename, policyname, cmd
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename IN ('chat_conversations', 'chat_conversation_members', 'chat_messages', 'chat_attachments', 'chat_reactions');

-- Check user profile status for akshayikaai@gmail.com
SELECT id, email, full_name, role, access_status, programme_id
FROM public.profiles
WHERE lower(trim(email)) = 'akshayikaai@gmail.com';

-- Check access_invites for akshayikaai@gmail.com
SELECT id, email, role, status, programme_id, job_id, activated_at
FROM public.access_invites
WHERE lower(trim(email)) = 'akshayikaai@gmail.com';

-- Check count of repaired DM members
SELECT count(*) AS total_dm_members
FROM public.chat_conversation_members
WHERE conversation_id LIKE 'dm_%_%';

