-- Existing invite hashes remain compatible with this migration.
BEGIN;

CREATE OR REPLACE FUNCTION public.create_company_invite(
  p_company_id uuid,
  p_max_uses integer DEFAULT 1,
  p_expires_at timestamptz DEFAULT NULL
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_token text;
  v_hash bytea;
  v_prefix text;
BEGIN
  IF p_max_uses IS NULL OR p_max_uses < 1 OR p_expires_at <= now() THEN
    RAISE EXCEPTION 'Invalid invite limits';
  END IF;

  -- Verify company exists
  IF NOT EXISTS (SELECT 1 FROM public.companies WHERE id = p_company_id) THEN
    RAISE EXCEPTION 'Company not found';
  END IF;

  -- Generate 128-bit (16 byte) random token, URL-safe base64 (22 chars)
  v_token := rtrim(translate(encode(extensions.gen_random_bytes(16), 'base64'), '+/', '-_'), '=');
  v_hash := sha256(convert_to(v_token, 'UTF8'));
  v_prefix := left(v_token, 8);

  INSERT INTO public.company_invites (company_id, token_hash, token_prefix, max_uses, expires_at, created_by)
  VALUES (p_company_id, v_hash, v_prefix, p_max_uses, p_expires_at, auth.uid());

  RETURN v_token;  -- Only time plaintext is returned
END;
$$;

CREATE OR REPLACE FUNCTION public.validate_invite_token(p_token text)
RETURNS TABLE (company_name text, company_slug text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_token text := btrim(coalesce(p_token, ''));
  v_hash bytea;
  v_prefix text;
  v_row public.company_invites%ROWTYPE;
  v_company public.companies%ROWTYPE;
  v_rate_key text := 'enterprise_invite:' || coalesce(host(inet_client_addr()), 'unknown');
  v_window_start timestamptz := date_trunc('minute', now());
  v_attempts integer;
BEGIN
  -- Basic validation: token format (base64url, 128+ bits = 22+ chars)
  IF length(v_token) < 22 OR v_token !~ '^[A-Za-z0-9_-]+$' THEN
    RETURN;
  END IF;

  -- Use a stable minute bucket and keep the invite budget separate from other RPCs.
  IF random() < 0.01 THEN
    DELETE FROM public.rate_limits
    WHERE key LIKE 'enterprise_invite:%' AND window_start < now() - interval '1 day';
  END IF;

  INSERT INTO public.rate_limits (key, window_start, count)
  VALUES (v_rate_key, v_window_start, 1)
  ON CONFLICT (key) DO UPDATE
  SET window_start = excluded.window_start,
      count = CASE WHEN rate_limits.window_start = excluded.window_start
                   THEN least(rate_limits.count + 1, 11) ELSE 1 END
  RETURNING count INTO v_attempts;

  IF v_attempts > 10 THEN
    RETURN;
  END IF;

  v_hash := sha256(convert_to(v_token, 'UTF8'));
  v_prefix := left(v_token, 8);

  SELECT * INTO v_row
  FROM public.company_invites
  WHERE token_prefix = v_prefix
    AND token_hash = v_hash
    AND revoked_at IS NULL
    AND (expires_at IS NULL OR expires_at > now())
    AND used_count < max_uses
  LIMIT 1;

  IF NOT FOUND THEN
    -- Generic response: same whether token invalid, expired, revoked, or exhausted
    RETURN;
  END IF;

  -- Fetch public branding only
  SELECT name, slug INTO v_company
  FROM public.companies
  WHERE id = v_row.company_id
  LIMIT 1;

  RETURN QUERY SELECT v_company.name, v_company.slug;
END;
$$;

CREATE TABLE public.company_invite_handoffs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  invite_id uuid NOT NULL REFERENCES public.company_invites(id) ON DELETE CASCADE,
  expires_at timestamptz NOT NULL,
  claimed_by uuid REFERENCES auth.users(id) ON DELETE CASCADE
);

ALTER TABLE public.company_invite_handoffs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.company_invite_handoffs FROM PUBLIC, anon, authenticated;
CREATE INDEX company_invite_handoffs_expiry_idx
  ON public.company_invite_handoffs (expires_at);
CREATE INDEX company_invite_handoffs_invite_idx
  ON public.company_invite_handoffs (invite_id);

CREATE FUNCTION public.prepare_company_invite_signup(p_token text)
RETURNS TABLE (company_name text, company_slug text, handoff_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_token text := btrim(coalesce(p_token, ''));
  v_company record;
  v_invite_id uuid;
  v_handoff_id uuid;
BEGIN
  SELECT * INTO v_company FROM public.validate_invite_token(v_token);
  IF NOT FOUND THEN
    RETURN;
  END IF;

  SELECT id INTO v_invite_id
  FROM public.company_invites
  WHERE token_prefix = left(v_token, 8)
    AND token_hash = sha256(convert_to(v_token, 'UTF8'))
    AND revoked_at IS NULL
    AND (expires_at IS NULL OR expires_at > now())
    AND used_count < max_uses
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN;
  END IF;

  DELETE FROM public.company_invite_handoffs
  WHERE id IN (
    SELECT id FROM public.company_invite_handoffs
    WHERE expires_at < now() AND (claimed_by IS NULL OR expires_at < now() - interval '1 day')
    ORDER BY expires_at
    LIMIT 100
    FOR UPDATE SKIP LOCKED
  );

  INSERT INTO public.company_invite_handoffs (invite_id, expires_at)
  VALUES (v_invite_id, now() + interval '1 hour')
  RETURNING id INTO v_handoff_id;

  RETURN QUERY SELECT v_company.company_name, v_company.company_slug, v_handoff_id;
END;
$$;

REVOKE ALL ON FUNCTION public.prepare_company_invite_signup(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.prepare_company_invite_signup(text) TO anon, authenticated;

-- Only the confirmed account carrying the signup handoff can redeem it.
-- Serialize claims on both the profile and invite to prevent tenant switches
-- and prevent two separately prepared handoffs from exceeding max_uses.
CREATE FUNCTION public.redeem_company_invite_signup()
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_handoff_text text;
  v_handoff public.company_invite_handoffs%ROWTYPE;
  v_invite public.company_invites%ROWTYPE;
  v_current_company uuid;
BEGIN
  SELECT raw_user_meta_data ->> 'company_invite_handoff' INTO v_handoff_text
  FROM auth.users
  WHERE id = v_user_id AND email_confirmed_at IS NOT NULL;

  IF v_handoff_text IS NULL OR v_handoff_text !~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'Missing or invalid company invite handoff';
  END IF;

  SELECT company_id INTO v_current_company
  FROM public.profiles WHERE id = v_user_id FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Workspace profile is unavailable';
  END IF;

  SELECT * INTO v_handoff
  FROM public.company_invite_handoffs
  WHERE id = v_handoff_text::uuid
  FOR UPDATE;

  IF NOT FOUND OR (v_handoff.expires_at <= now() AND v_handoff.claimed_by IS NULL) THEN
    RAISE EXCEPTION 'Invalid or expired company invite handoff';
  END IF;

  SELECT * INTO v_invite FROM public.company_invites
  WHERE id = v_handoff.invite_id FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invalid or expired company invite';
  END IF;

  IF v_handoff.claimed_by = v_user_id AND v_current_company = v_invite.company_id THEN
    RETURN v_current_company;
  END IF;

  IF v_handoff.claimed_by IS NOT NULL OR v_current_company IS NOT NULL
    OR v_invite.revoked_at IS NOT NULL OR v_invite.expires_at <= now()
    OR v_invite.used_count >= v_invite.max_uses THEN
    RAISE EXCEPTION 'Company invite cannot be redeemed';
  END IF;

  UPDATE public.profiles
  SET company_id = v_invite.company_id, updated_at = now()
  WHERE id = v_user_id;

  UPDATE public.company_invites
  SET used_count = used_count + 1,
      revoked_at = CASE WHEN used_count + 1 >= max_uses THEN now() ELSE NULL END
  WHERE id = v_invite.id;

  UPDATE public.company_invite_handoffs SET claimed_by = v_user_id
  WHERE id = v_handoff.id;

  RETURN v_invite.company_id;
END;
$$;

REVOKE ALL ON FUNCTION public.redeem_company_invite_signup() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.redeem_company_invite_signup() TO authenticated;

-- Preserve the direct API for confirmed callers. Both paths serialize on
-- the profile and invite, enforce the same limits, and leave tasks untouched.
CREATE OR REPLACE FUNCTION public.join_company_via_invite(p_token text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_token text := btrim(coalesce(p_token, ''));
  v_user_id uuid := auth.uid();
  v_current_company uuid;
  v_invite public.company_invites%ROWTYPE;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM auth.users
    WHERE id = v_user_id AND email_confirmed_at IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Confirm your email before joining a workspace';
  END IF;

  SELECT company_id INTO v_current_company
  FROM public.profiles WHERE id = v_user_id FOR UPDATE;

  IF NOT FOUND OR v_current_company IS NOT NULL THEN
    RAISE EXCEPTION 'Workspace profile is unavailable or already assigned';
  END IF;

  SELECT * INTO v_invite
  FROM public.company_invites
  WHERE token_prefix = left(v_token, 8)
    AND token_hash = sha256(convert_to(v_token, 'UTF8'))
    AND revoked_at IS NULL
    AND (expires_at IS NULL OR expires_at > now())
    AND used_count < max_uses
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invalid or expired company invite';
  END IF;

  UPDATE public.profiles
  SET company_id = v_invite.company_id, updated_at = now()
  WHERE id = v_user_id;

  UPDATE public.company_invites
  SET used_count = used_count + 1,
      revoked_at = CASE WHEN used_count + 1 >= max_uses THEN now() ELSE NULL END
  WHERE id = v_invite.id;

  RETURN v_invite.company_id;
END;
$$;

COMMIT;
