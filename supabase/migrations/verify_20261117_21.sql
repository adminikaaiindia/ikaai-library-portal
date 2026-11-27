-- Verification check for akshayikaai@gmail.com role & permissions
SELECT 
  id,
  email,
  role,
  position,
  programme_id,
  access_status
FROM public.profiles
WHERE lower(trim(email)) = 'akshayikaai@gmail.com';
