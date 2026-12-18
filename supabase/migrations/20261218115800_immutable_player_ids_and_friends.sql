BEGIN;

-- Assign fixed-width, permanent player IDs. ID 000000001 is reserved for Janith's account.
ALTER TABLE public.profiles ADD COLUMN player_id text;

WITH non_host_profiles AS (
  SELECT p.user_id,
         row_number() OVER (ORDER BY p.created_at, p.user_id) AS ordinal
  FROM public.profiles p
  LEFT JOIN auth.users u ON u.id = p.user_id
  WHERE lower(coalesce(u.email, '')) <> 'janithdenuwan252@gmail.com'
)
UPDATE public.profiles p
SET player_id = CASE
  WHEN lower(coalesce(u.email, '')) = 'janithdenuwan252@gmail.com' THEN '000000001'
  ELSE lpad((nh.ordinal + 1)::text, 9, '0')
END
FROM auth.users u
LEFT JOIN non_host_profiles nh ON nh.user_id = u.id
WHERE p.user_id = u.id;

ALTER TABLE public.profiles ALTER COLUMN player_id SET NOT NULL;
ALTER TABLE public.profiles ADD CONSTRAINT profiles_player_id_format CHECK (player_id ~ '^[0-9]{9}$');
ALTER TABLE public.profiles ADD CONSTRAINT profiles_player_id_key UNIQUE (player_id);
ALTER TABLE public.profiles DROP COLUMN custom_id;

-- Track the last allocated ID transactionally, so concurrent sign-ins do not create gaps.
CREATE TABLE public.player_id_allocator (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  current_id integer NOT NULL CHECK (current_id BETWEEN 1 AND 999999999)
);
INSERT INTO public.player_id_allocator(singleton, current_id)
SELECT true, greatest(coalesce(max(player_id::integer), 1), 1)
FROM public.profiles;
ALTER TABLE public.player_id_allocator ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.player_id_allocator FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.prevent_player_id_change()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  IF NEW.player_id IS DISTINCT FROM OLD.player_id THEN
    RAISE EXCEPTION 'player_id_immutable' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER profiles_player_id_immutable
BEFORE UPDATE OF player_id ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.prevent_player_id_change();

-- Profile creation and skin grants remain server-controlled. Clients may only edit profile text.
DROP POLICY IF EXISTS profiles_insert_own ON public.profiles;
REVOKE ALL ON TABLE public.profiles FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.profiles TO authenticated;
GRANT UPDATE (display_name, bio) ON TABLE public.profiles TO authenticated;

CREATE OR REPLACE FUNCTION public.ensure_game_profile(p_display_name text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_email text := lower(coalesce(auth.jwt() ->> 'email', ''));
  v_label text;
  v_player_id text;
  v_current_id integer;
  v_is_host boolean;
  v_skin record;
  v_inserted integer;
  v_profile public.profiles%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  -- Repeated concurrent auth callbacks for one account must reuse its row and its ID.
  PERFORM pg_advisory_xact_lock(hashtextextended(v_uid::text, 0));
  v_label := left(trim(coalesce(nullif(p_display_name, ''), auth.jwt() -> 'user_metadata' ->> 'full_name', split_part(v_email, '@', 1), 'Player')), 40);
  IF v_label = '' THEN v_label := 'Player'; END IF;
  v_is_host := v_email = 'janithdenuwan252@gmail.com';

  IF v_is_host THEN
    FOR v_skin IN SELECT id, edition_limit FROM public.skins WHERE active LOOP
      INSERT INTO public.user_skins(user_id, skin_id, source)
      VALUES(v_uid, v_skin.id, 'host_grant') ON CONFLICT (user_id, skin_id) DO NOTHING;
      GET DIAGNOSTICS v_inserted = ROW_COUNT;
      IF v_inserted = 1 AND v_skin.edition_limit IS NOT NULL THEN
        UPDATE public.skins
        SET edition_minted = edition_minted + 1
        WHERE id = v_skin.id AND edition_minted < edition_limit;
      END IF;
    END LOOP;
  ELSE
    INSERT INTO public.user_skins(user_id, skin_id, source)
    SELECT v_uid, s.id, 'free' FROM public.skins s WHERE s.active AND s.tier = 'free'
    ON CONFLICT (user_id, skin_id) DO NOTHING;
  END IF;

  SELECT * INTO v_profile FROM public.profiles WHERE user_id = v_uid;
  IF NOT FOUND THEN
    IF v_is_host THEN
      v_player_id := '000000001';
    ELSE
      SELECT current_id INTO v_current_id
      FROM public.player_id_allocator WHERE singleton = true FOR UPDATE;
      IF v_current_id >= 999999999 THEN RAISE EXCEPTION 'player_id_exhausted'; END IF;
      v_player_id := lpad((v_current_id + 1)::text, 9, '0');
      UPDATE public.player_id_allocator SET current_id = v_current_id + 1 WHERE singleton = true;
    END IF;
    INSERT INTO public.profiles(user_id, player_id, display_name, bio, equipped_skin_id)
    VALUES(v_uid, v_player_id, v_label, '', 'classic')
    ON CONFLICT (user_id) DO NOTHING;
    SELECT * INTO v_profile FROM public.profiles WHERE user_id = v_uid;
  END IF;

  RETURN jsonb_build_object(
    'user_id', v_profile.user_id,
    'player_id', v_profile.player_id,
    'display_name', v_profile.display_name,
    'bio', v_profile.bio,
    'avatar_url', v_profile.avatar_url,
    'equipped_skin_id', v_profile.equipped_skin_id,
    'is_host', v_is_host
  );
END;
$$;
REVOKE ALL ON FUNCTION public.ensure_game_profile(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ensure_game_profile(text) TO authenticated;

-- The old profile label is no longer used as an in-game character identity.
UPDATE public.skins SET name = 'Classic Robot' WHERE id = 'classic' AND name = 'Classic Janith';
UPDATE public.skins SET name = 'Golden Robot' WHERE id = 'gold' AND name = 'Golden Host';

-- Reuse the existing friendships table, but make all relationship changes go through RPCs.
CREATE UNIQUE INDEX friendships_unique_unordered_pair
ON public.friendships (LEAST(requester_id, addressee_id), GREATEST(requester_id, addressee_id));
DROP POLICY IF EXISTS friendships_insert_requester ON public.friendships;
DROP POLICY IF EXISTS friendships_update_participant ON public.friendships;
DROP POLICY IF EXISTS friendships_read_participant ON public.friendships;
REVOKE ALL ON TABLE public.friendships FROM PUBLIC, anon, authenticated;
ALTER TABLE public.friendships ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.add_friend_by_player_id(p_player_id text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_target uuid;
  v_low uuid;
  v_high uuid;
  v_status text;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF p_player_id IS NULL OR p_player_id !~ '^[0-9]{9}$' THEN RAISE EXCEPTION 'invalid_player_id'; END IF;
  PERFORM public.ensure_game_profile(NULL);
  SELECT user_id INTO v_target FROM public.profiles WHERE player_id = p_player_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'player_not_found'; END IF;
  IF v_target = v_uid THEN RAISE EXCEPTION 'cannot_add_self'; END IF;

  v_low := least(v_uid, v_target);
  v_high := greatest(v_uid, v_target);
  PERFORM pg_advisory_xact_lock(hashtextextended(v_low::text || ':' || v_high::text, 1));
  SELECT status INTO v_status
  FROM public.friendships
  WHERE (requester_id = v_uid AND addressee_id = v_target)
     OR (requester_id = v_target AND addressee_id = v_uid)
  LIMIT 1 FOR UPDATE;
  IF v_status = 'blocked' THEN RAISE EXCEPTION 'friend_blocked'; END IF;
  IF FOUND THEN
    UPDATE public.friendships
    SET status = 'accepted', updated_at = now()
    WHERE (requester_id = v_uid AND addressee_id = v_target)
       OR (requester_id = v_target AND addressee_id = v_uid);
  ELSE
    INSERT INTO public.friendships(requester_id, addressee_id, status)
    VALUES(v_low, v_high, 'accepted');
  END IF;
  RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION public.remove_friend_by_player_id(p_player_id text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_target uuid;
  v_low uuid;
  v_high uuid;
  v_deleted integer;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF p_player_id IS NULL OR p_player_id !~ '^[0-9]{9}$' THEN RAISE EXCEPTION 'invalid_player_id'; END IF;
  SELECT user_id INTO v_target FROM public.profiles WHERE player_id = p_player_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'friend_not_found'; END IF;
  IF v_target = v_uid THEN RAISE EXCEPTION 'cannot_remove_self'; END IF;
  v_low := least(v_uid, v_target);
  v_high := greatest(v_uid, v_target);
  PERFORM pg_advisory_xact_lock(hashtextextended(v_low::text || ':' || v_high::text, 1));
  DELETE FROM public.friendships
  WHERE (requester_id = v_uid AND addressee_id = v_target)
     OR (requester_id = v_target AND addressee_id = v_uid);
  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  RETURN v_deleted > 0;
END;
$$;

CREATE OR REPLACE FUNCTION public.list_player_friends()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_friends jsonb;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'player_id', p.player_id,
        'display_name', p.display_name,
        'equipped_skin_id', p.equipped_skin_id,
        'palette', coalesce(s.palette, '{}'::jsonb)
      ) ORDER BY p.player_id
    ),
    '[]'::jsonb
  ) INTO v_friends
  FROM public.friendships f
  JOIN public.profiles p ON p.user_id = CASE WHEN f.requester_id = v_uid THEN f.addressee_id ELSE f.requester_id END
  LEFT JOIN public.skins s ON s.id = p.equipped_skin_id
  WHERE f.status = 'accepted' AND (f.requester_id = v_uid OR f.addressee_id = v_uid);
  RETURN v_friends;
END;
$$;

REVOKE ALL ON FUNCTION public.add_friend_by_player_id(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.remove_friend_by_player_id(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_player_friends() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_friend_by_player_id(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.remove_friend_by_player_id(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_player_friends() TO authenticated;

-- Keep the room protocol intact while exposing the new immutable ID instead of custom_id.
CREATE OR REPLACE FUNCTION public.get_mob_room_state(p_room_code text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.mob_multiplayer_rooms%ROWTYPE;
  v_secret text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms WHERE room_code = upper(trim(p_room_code));
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF auth.uid() <> v_room.player1_id AND auth.uid() IS DISTINCT FROM v_room.player2_id THEN
    RAISE EXCEPTION 'not_room_member';
  END IF;
  IF v_room.status = 'complete' THEN
    SELECT mob_name INTO v_secret FROM public.mob_multiplayer_secrets WHERE room_id = v_room.id;
  END IF;
  RETURN jsonb_build_object(
    'protocol_version', 1,
    'room_id', v_room.id,
    'room_code', v_room.room_code,
    'created_by', v_room.created_by,
    'status', v_room.status,
    'round_number', v_room.round_number,
    'question_count', v_room.question_count,
    'question_log', v_room.question_log,
    'used_questions', to_jsonb(v_room.used_questions),
    'guesses', v_room.guesses,
    'turn_user_id', v_room.turn_user_id,
    'winner_id', v_room.winner_id,
    'revision', v_room.revision,
    'expires_at', v_room.expires_at,
    'expired', v_room.expires_at <= now(),
    'player1', (SELECT jsonb_build_object('id', p.user_id, 'player_id', p.player_id, 'display_name', p.display_name, 'equipped_skin_id', p.equipped_skin_id) FROM public.profiles p WHERE p.user_id = v_room.player1_id),
    'player2', (SELECT jsonb_build_object('id', p.user_id, 'player_id', p.player_id, 'display_name', p.display_name, 'equipped_skin_id', p.equipped_skin_id) FROM public.profiles p WHERE p.user_id = v_room.player2_id),
    'hidden_mob', v_secret
  );
END;
$$;
REVOKE ALL ON FUNCTION public.get_mob_room_state(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_mob_room_state(text) TO authenticated;

COMMIT;
