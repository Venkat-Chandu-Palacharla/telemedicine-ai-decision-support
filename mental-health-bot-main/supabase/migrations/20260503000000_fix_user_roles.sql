-- Fix user_roles table: Add unique constraint on user_id alone
-- This allows each user to have only one role

-- Keep one role per account while preserving the highest privilege already
-- granted by the approval workflow. UUIDs cannot be ordered with MIN().
WITH ranked_roles AS (
  SELECT id, row_number() OVER (
    PARTITION BY user_id
    ORDER BY CASE role WHEN 'admin'::app_role THEN 1 WHEN 'doctor'::app_role THEN 2 ELSE 3 END,
             created_at ASC, id::text ASC
  ) AS role_rank
  FROM public.user_roles
)
DELETE FROM public.user_roles AS roles
USING ranked_roles
WHERE roles.id = ranked_roles.id AND ranked_roles.role_rank > 1;

-- Drop the composite unique constraint if it exists
ALTER TABLE public.user_roles DROP CONSTRAINT IF EXISTS user_roles_user_id_role_key;

-- Add new unique constraint on user_id only
ALTER TABLE public.user_roles ADD CONSTRAINT user_roles_user_id_key UNIQUE (user_id);

-- Role changes must only happen through the admin-only security-definer RPC
-- or the doctor approval trigger. Never grant arbitrary role writes to users.
REVOKE INSERT, UPDATE, DELETE ON public.user_roles FROM anon, authenticated;

-- Drop existing restrictive policies and replace with permissive ones for authenticated users
DROP POLICY IF EXISTS "Users can view their own roles" ON public.user_roles;
DROP POLICY IF EXISTS "Admins can manage all roles" ON public.user_roles;

-- Users can inspect their own role; admins can inspect all roles.
CREATE POLICY "Authenticated users can view roles" ON public.user_roles
  FOR SELECT TO authenticated USING (user_id = auth.uid() OR public.has_role(auth.uid(), 'admin'));

-- New policy: admin can do all operations
CREATE POLICY "Admin can manage all roles" ON public.user_roles
  FOR ALL TO authenticated
  USING (public.has_role(auth.uid(), 'admin'))
  WITH CHECK (public.has_role(auth.uid(), 'admin'));

-- Create a function that allows admin to update any user role
-- This bypasses RLS for admins
CREATE OR REPLACE FUNCTION public.admin_update_user_role(target_user_id UUID, new_role app_role)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Check if caller is admin
  IF NOT public.has_role(auth.uid(), 'admin') THEN
    RAISE EXCEPTION 'Only admins can update user roles';
  END IF;
  
  -- Update or insert the role
  INSERT INTO public.user_roles (user_id, role)
  VALUES (target_user_id, new_role)
  ON CONFLICT (user_id) DO UPDATE SET role = new_role;
END;
$$;

GRANT EXECUTE ON FUNCTION public.admin_update_user_role TO authenticated;
