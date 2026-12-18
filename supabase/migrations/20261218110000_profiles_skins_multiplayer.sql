-- Guess the Mob 2: profiles, skin inventory, and Supabase-hosted multiplayer.
-- Multiplayer room state is stored without the hidden mob; the secret table has no client access.

ALTER TABLE public.skins
  ADD COLUMN IF NOT EXISTS rarity text NOT NULL DEFAULT 'common',
  ADD COLUMN IF NOT EXISTS edition_limit integer,
  ADD COLUMN IF NOT EXISTS edition_minted integer NOT NULL DEFAULT 0;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.skins'::regclass AND conname = 'skins_rarity_allowed') THEN
    ALTER TABLE public.skins ADD CONSTRAINT skins_rarity_allowed
      CHECK (rarity IN ('common','uncommon','rare','epic','legendary'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.skins'::regclass AND conname = 'skins_edition_limit_valid') THEN
    ALTER TABLE public.skins ADD CONSTRAINT skins_edition_limit_valid
      CHECK (edition_limit IS NULL OR edition_limit > 0);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.skins'::regclass AND conname = 'skins_edition_minted_valid') THEN
    ALTER TABLE public.skins ADD CONSTRAINT skins_edition_minted_valid
      CHECK (edition_minted >= 0 AND (edition_limit IS NULL OR edition_minted <= edition_limit));
  END IF;
END $$;

UPDATE public.skins SET rarity='common', edition_limit=NULL WHERE id='classic';
UPDATE public.skins SET rarity='uncommon', edition_limit=NULL WHERE id='grass';
UPDATE public.skins SET rarity='rare', edition_limit=50 WHERE id='diamond';
UPDATE public.skins SET rarity='rare', edition_limit=25 WHERE id='nether';
UPDATE public.skins SET rarity='epic', edition_limit=10 WHERE id='ender';
UPDATE public.skins SET rarity='legendary', edition_limit=1 WHERE id='gold';

CREATE UNIQUE INDEX IF NOT EXISTS skin_requests_one_pending_per_user_skin
  ON public.skin_requests(user_id, skin_id) WHERE status='pending';

-- Paid-skin requests must go through the price-checked RPC; approvals are also RPC-only.
DROP POLICY IF EXISTS skin_requests_insert_own ON public.skin_requests;
DROP POLICY IF EXISTS skin_requests_update_host ON public.skin_requests;
REVOKE INSERT, UPDATE ON public.skin_requests FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.skin_requests TO authenticated;

CREATE TABLE IF NOT EXISTS public.mob_multiplayer_catalog (
  mob_name text PRIMARY KEY,
  color_name text NOT NULL,
  hostile boolean NOT NULL,
  large boolean NOT NULL,
  flies boolean NOT NULL,
  glows boolean NOT NULL,
  night boolean NOT NULL,
  power text NOT NULL
);

INSERT INTO public.mob_multiplayer_catalog(mob_name,color_name,hostile,large,flies,glows,night,power) VALUES
  ('Creeper','green',true,false,false,false,false,'Explodes when players get close'),
  ('Zombie','sickly green',true,false,false,false,true,'Can break wooden doors on hard difficulty'),
  ('Skeleton','bony white',true,false,false,false,true,'Shoots arrows from a bow'),
  ('Spider','black',true,false,false,false,true,'Can climb up walls'),
  ('Cave Spider','dark blue',true,false,false,false,true,'Has a poisonous bite'),
  ('Enderman','pitch black',false,true,false,false,true,'Teleports around and picks up blocks'),
  ('Witch','purple',true,false,false,false,false,'Throws splash potions'),
  ('Slime','lime green',true,false,false,false,false,'Bounces and splits when hit'),
  ('Drowned','teal',true,false,false,false,true,'Carries a trident'),
  ('Husk','sandy brown',true,false,false,false,true,'Its hits can make you hungry'),
  ('Stray','pale gray',true,false,false,false,true,'Shoots arrows that slow players down'),
  ('Phantom','blue-gray',true,false,true,false,true,'Swoops from the sky after nights without sleep'),
  ('Ghast','white',true,true,true,false,false,'Shoots fireballs from the Nether'),
  ('Blaze','orange',true,false,true,true,false,'Shoots fireballs in bursts of three'),
  ('Pig','pink',false,false,false,false,false,'Can be ridden with a saddle'),
  ('Cow','brown',false,true,false,false,false,'Gives milk when you use a bucket'),
  ('Iron Golem','iron gray',false,true,false,false,false,'Protects villagers from hostile mobs')
ON CONFLICT (mob_name) DO UPDATE SET
  color_name=EXCLUDED.color_name, hostile=EXCLUDED.hostile, large=EXCLUDED.large,
  flies=EXCLUDED.flies, glows=EXCLUDED.glows, night=EXCLUDED.night, power=EXCLUDED.power;

CREATE TABLE IF NOT EXISTS public.mob_multiplayer_rooms (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  room_code text NOT NULL UNIQUE CHECK (room_code ~ '^[A-Z0-9]{12}$'),
  created_by uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  player1_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  player2_id uuid REFERENCES auth.users(id) ON DELETE CASCADE,
  status text NOT NULL DEFAULT 'waiting' CHECK (status IN ('waiting','ready','playing','complete')),
  round_number integer NOT NULL DEFAULT 0 CHECK (round_number >= 0),
  question_count integer NOT NULL DEFAULT 0 CHECK (question_count BETWEEN 0 AND 5),
  question_log jsonb NOT NULL DEFAULT '[]'::jsonb,
  used_questions text[] NOT NULL DEFAULT ARRAY[]::text[],
  guesses jsonb NOT NULL DEFAULT '{}'::jsonb,
  turn_user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  winner_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  revision integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '12 hours')
);

CREATE TABLE IF NOT EXISTS public.mob_multiplayer_secrets (
  room_id uuid PRIMARY KEY REFERENCES public.mob_multiplayer_rooms(id) ON DELETE CASCADE,
  mob_name text NOT NULL REFERENCES public.mob_multiplayer_catalog(mob_name),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.mob_multiplayer_rooms ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mob_multiplayer_secrets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mob_multiplayer_catalog ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS mob_multiplayer_room_members_read ON public.mob_multiplayer_rooms;
CREATE POLICY mob_multiplayer_room_members_read ON public.mob_multiplayer_rooms
  FOR SELECT TO authenticated
  USING (player1_id = auth.uid() OR player2_id = auth.uid());

REVOKE ALL ON public.mob_multiplayer_rooms FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.mob_multiplayer_rooms TO authenticated;
REVOKE ALL ON public.mob_multiplayer_secrets FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.mob_multiplayer_catalog FROM PUBLIC, anon, authenticated;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname='supabase_realtime')
     AND NOT EXISTS (
       SELECT 1 FROM pg_publication_tables
       WHERE pubname='supabase_realtime' AND schemaname='public' AND tablename='mob_multiplayer_rooms'
     ) THEN
    EXECUTE 'ALTER PUBLICATION supabase_realtime ADD TABLE public.mob_multiplayer_rooms';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.ensure_game_profile(p_display_name text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_email text := lower(coalesce(auth.jwt() ->> 'email',''));
  v_label text;
  v_custom text;
  v_is_host boolean;
  v_skin record;
  v_inserted integer;
  v_profile public.profiles%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  v_label := left(trim(coalesce(nullif(p_display_name,''), auth.jwt() -> 'user_metadata' ->> 'full_name', split_part(v_email,'@',1), 'Player')),40);
  IF v_label = '' THEN v_label := 'Player'; END IF;
  v_custom := 'p_' || left(replace(v_uid::text,'-',''),12);
  v_is_host := v_email = 'janithdenuwan252@gmail.com';

  IF v_is_host THEN
    FOR v_skin IN SELECT id,edition_limit FROM public.skins WHERE active LOOP
      INSERT INTO public.user_skins(user_id,skin_id,source)
        VALUES(v_uid,v_skin.id,'host_grant') ON CONFLICT (user_id,skin_id) DO NOTHING;
      GET DIAGNOSTICS v_inserted = ROW_COUNT;
      IF v_inserted=1 AND v_skin.edition_limit IS NOT NULL THEN
        UPDATE public.skins SET edition_minted=edition_minted+1 WHERE id=v_skin.id AND edition_minted<edition_limit;
      END IF;
    END LOOP;
  ELSE
    INSERT INTO public.user_skins(user_id,skin_id,source)
      SELECT v_uid,s.id,'free' FROM public.skins s WHERE s.active AND s.tier='free'
      ON CONFLICT (user_id,skin_id) DO NOTHING;
  END IF;

  INSERT INTO public.profiles(user_id,custom_id,display_name,bio,equipped_skin_id)
    VALUES(v_uid,v_custom,v_label,'','classic')
    ON CONFLICT (user_id) DO NOTHING;

  SELECT * INTO v_profile FROM public.profiles WHERE user_id=v_uid;
  RETURN jsonb_build_object(
    'user_id',v_profile.user_id,'custom_id',v_profile.custom_id,'display_name',v_profile.display_name,
    'bio',v_profile.bio,'avatar_url',v_profile.avatar_url,'equipped_skin_id',v_profile.equipped_skin_id,
    'is_host',v_is_host
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.validate_equipped_robot_skin()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
BEGIN
  IF auth.uid() IS DISTINCT FROM NEW.user_id THEN RAISE EXCEPTION 'profile_owner_only'; END IF;
  IF NEW.equipped_skin_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.skins s JOIN public.user_skins u ON u.skin_id=s.id
    WHERE s.id=NEW.equipped_skin_id AND s.active AND u.user_id=NEW.user_id
  ) THEN RAISE EXCEPTION 'skin_not_owned'; END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS validate_equipped_robot_skin ON public.profiles;
CREATE TRIGGER validate_equipped_robot_skin
  BEFORE INSERT OR UPDATE OF equipped_skin_id ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.validate_equipped_robot_skin();

CREATE OR REPLACE FUNCTION public.claim_free_robot_skin(p_skin_id text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid(); v_tier text; v_email text := lower(coalesce(auth.jwt() ->> 'email',''));
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT tier INTO v_tier FROM public.skins WHERE id=p_skin_id AND active FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'skin_not_available'; END IF;
  IF v_email='janithdenuwan252@gmail.com' THEN
    INSERT INTO public.user_skins(user_id,skin_id,source) VALUES(v_uid,p_skin_id,'host_grant') ON CONFLICT DO NOTHING;
    RETURN true;
  END IF;
  IF v_tier <> 'free' THEN RAISE EXCEPTION 'skin_not_free'; END IF;
  INSERT INTO public.user_skins(user_id,skin_id,source) VALUES(v_uid,p_skin_id,'free') ON CONFLICT DO NOTHING;
  RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION public.equip_robot_skin(p_skin_id text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid(); v_email text := lower(coalesce(auth.jwt() ->> 'email',''));
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.skins WHERE id=p_skin_id AND active) THEN RAISE EXCEPTION 'skin_not_available'; END IF;
  IF v_email='janithdenuwan252@gmail.com' THEN
    INSERT INTO public.user_skins(user_id,skin_id,source) VALUES(v_uid,p_skin_id,'host_grant') ON CONFLICT DO NOTHING;
  ELSIF NOT EXISTS (SELECT 1 FROM public.user_skins WHERE user_id=v_uid AND skin_id=p_skin_id) THEN
    RAISE EXCEPTION 'skin_not_owned';
  END IF;
  UPDATE public.profiles SET equipped_skin_id=p_skin_id,updated_at=now() WHERE user_id=v_uid;
  IF NOT FOUND THEN RAISE EXCEPTION 'profile_not_found'; END IF;
  RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION public.purchase_skin_with_points(p_skin_id text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_email text := lower(coalesce(auth.jwt() ->> 'email',''));
  v_tier text; v_price integer; v_limit integer; v_minted integer;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext(v_uid::text || ':' || p_skin_id));
  SELECT tier,price_points,edition_limit,edition_minted INTO v_tier,v_price,v_limit,v_minted
    FROM public.skins WHERE id=p_skin_id AND active FOR UPDATE;
  IF NOT FOUND OR v_tier <> 'points' THEN RAISE EXCEPTION 'skin_not_available'; END IF;
  IF EXISTS (SELECT 1 FROM public.user_skins WHERE user_id=v_uid AND skin_id=p_skin_id) THEN RETURN true; END IF;
  IF v_email='janithdenuwan252@gmail.com' THEN
    INSERT INTO public.user_skins(user_id,skin_id,source) VALUES(v_uid,p_skin_id,'host_grant') ON CONFLICT DO NOTHING;
    RETURN true;
  END IF;
  IF v_limit IS NOT NULL AND v_minted >= v_limit THEN RAISE EXCEPTION 'skin_sold_out'; END IF;
  UPDATE public.player_scores SET points=points-v_price,updated_at=now()
    WHERE user_id=v_uid AND points>=v_price;
  IF NOT FOUND THEN RETURN false; END IF;
  INSERT INTO public.user_skins(user_id,skin_id,source) VALUES(v_uid,p_skin_id,'points');
  IF v_limit IS NOT NULL THEN UPDATE public.skins SET edition_minted=edition_minted+1 WHERE id=p_skin_id; END IF;
  RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION public.request_premium_skin(p_skin_id text,p_note text DEFAULT '')
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_email text := lower(coalesce(auth.jwt() ->> 'email',''));
  v_tier text; v_limit integer; v_minted integer; v_id uuid;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext(v_uid::text || ':' || p_skin_id));
  SELECT tier,edition_limit,edition_minted INTO v_tier,v_limit,v_minted
    FROM public.skins WHERE id=p_skin_id AND active FOR UPDATE;
  IF NOT FOUND OR v_tier <> 'premium' THEN RAISE EXCEPTION 'skin_not_available'; END IF;
  IF v_email='janithdenuwan252@gmail.com' THEN
    INSERT INTO public.user_skins(user_id,skin_id,source) VALUES(v_uid,p_skin_id,'host_grant') ON CONFLICT DO NOTHING;
    RETURN NULL;
  END IF;
  IF v_limit IS NOT NULL AND v_minted >= v_limit THEN RAISE EXCEPTION 'skin_sold_out'; END IF;
  IF EXISTS (SELECT 1 FROM public.skin_requests WHERE user_id=v_uid AND skin_id=p_skin_id AND status='pending') THEN
    RAISE EXCEPTION 'request_already_pending';
  END IF;
  INSERT INTO public.skin_requests(user_id,skin_id,price_lkr,note)
    SELECT v_uid,s.id,s.price_lkr,left(coalesce(p_note,''),240) FROM public.skins s WHERE s.id=p_skin_id
    RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.review_skin_request(p_request_id uuid,p_approve boolean)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE v_user uuid; v_skin text; v_limit integer; v_minted integer; v_already boolean;
BEGIN
  IF lower(coalesce(auth.jwt() ->> 'email','')) <> 'janithdenuwan252@gmail.com' THEN RAISE EXCEPTION 'host_only'; END IF;
  SELECT user_id,skin_id INTO v_user,v_skin FROM public.skin_requests WHERE id=p_request_id AND status='pending' FOR UPDATE;
  IF NOT FOUND THEN RETURN false; END IF;
  IF p_approve THEN
    SELECT edition_limit,edition_minted INTO v_limit,v_minted FROM public.skins WHERE id=v_skin AND active FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'skin_not_available'; END IF;
    SELECT EXISTS (SELECT 1 FROM public.user_skins WHERE user_id=v_user AND skin_id=v_skin) INTO v_already;
    IF NOT v_already AND v_limit IS NOT NULL AND v_minted >= v_limit THEN
      UPDATE public.skin_requests SET status='rejected',note=left(coalesce(note,'') || ' (sold out before approval)',240),reviewed_by=auth.uid(),reviewed_at=now() WHERE id=p_request_id;
      RETURN false;
    END IF;
    UPDATE public.skin_requests SET status='approved',reviewed_by=auth.uid(),reviewed_at=now() WHERE id=p_request_id;
    IF NOT v_already THEN
      INSERT INTO public.user_skins(user_id,skin_id,source) VALUES(v_user,v_skin,'host_approved');
      IF v_limit IS NOT NULL THEN UPDATE public.skins SET edition_minted=edition_minted+1 WHERE id=v_skin; END IF;
    END IF;
  ELSE
    UPDATE public.skin_requests SET status='rejected',reviewed_by=auth.uid(),reviewed_at=now() WHERE id=p_request_id;
  END IF;
  RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_mob_room_state(p_room_code text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path = public, auth, pg_temp
AS $$
DECLARE v_room public.mob_multiplayer_rooms%ROWTYPE; v_secret text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms WHERE room_code=upper(trim(p_room_code));
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF auth.uid() <> v_room.player1_id AND auth.uid() IS DISTINCT FROM v_room.player2_id THEN RAISE EXCEPTION 'not_room_member'; END IF;
  IF v_room.status='complete' THEN SELECT mob_name INTO v_secret FROM public.mob_multiplayer_secrets WHERE room_id=v_room.id; END IF;
  RETURN jsonb_build_object(
    'protocol_version',1,'room_id',v_room.id,'room_code',v_room.room_code,'created_by',v_room.created_by,
    'status',v_room.status,'round_number',v_room.round_number,'question_count',v_room.question_count,
    'question_log',v_room.question_log,'used_questions',to_jsonb(v_room.used_questions),
    'guesses',v_room.guesses,'turn_user_id',v_room.turn_user_id,'winner_id',v_room.winner_id,
    'revision',v_room.revision,'expires_at',v_room.expires_at,'expired',v_room.expires_at<=now(),
    'player1',(SELECT jsonb_build_object('id',p.user_id,'custom_id',p.custom_id,'display_name',p.display_name,'equipped_skin_id',p.equipped_skin_id) FROM public.profiles p WHERE p.user_id=v_room.player1_id),
    'player2',(SELECT jsonb_build_object('id',p.user_id,'custom_id',p.custom_id,'display_name',p.display_name,'equipped_skin_id',p.equipped_skin_id) FROM public.profiles p WHERE p.user_id=v_room.player2_id),
    'hidden_mob',v_secret
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.create_mob_room()
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid(); v_code text; v_id uuid; i integer;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext(v_uid::text));
  PERFORM public.ensure_game_profile(NULL);
  DELETE FROM public.mob_multiplayer_rooms WHERE expires_at<now()-interval '1 day';
  SELECT room_code INTO v_code FROM public.mob_multiplayer_rooms
    WHERE (player1_id=v_uid OR player2_id=v_uid) AND status IN ('waiting','ready','playing') AND expires_at>now()
    ORDER BY created_at DESC LIMIT 1;
  IF FOUND THEN RETURN public.get_mob_room_state(v_code); END IF;
  FOR i IN 1..8 LOOP
    v_code := upper(substr(replace(gen_random_uuid()::text,'-',''),1,12));
    BEGIN
      INSERT INTO public.mob_multiplayer_rooms(room_code,created_by,player1_id)
        VALUES(v_code,v_uid,v_uid) RETURNING id INTO v_id;
      EXIT;
    EXCEPTION WHEN unique_violation THEN
      IF i=8 THEN RAISE; END IF;
    END;
  END LOOP;
  RETURN public.get_mob_room_state(v_code);
END;
$$;

CREATE OR REPLACE FUNCTION public.join_mob_room(p_room_code text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid(); v_room public.mob_multiplayer_rooms%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext(v_uid::text));
  PERFORM public.ensure_game_profile(NULL);
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms
    WHERE room_code=upper(trim(p_room_code)) AND expires_at>now() FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found_or_expired'; END IF;
  IF v_uid=v_room.player1_id OR v_uid=v_room.player2_id THEN RETURN public.get_mob_room_state(v_room.room_code); END IF;
  IF v_room.status<>'waiting' OR v_room.player2_id IS NOT NULL THEN RAISE EXCEPTION 'room_full'; END IF;
  IF EXISTS (SELECT 1 FROM public.mob_multiplayer_rooms r WHERE r.id<>v_room.id
    AND (r.player1_id=v_uid OR r.player2_id=v_uid) AND r.status IN ('waiting','ready','playing') AND r.expires_at>now()) THEN
    RAISE EXCEPTION 'already_in_active_room';
  END IF;
  UPDATE public.mob_multiplayer_rooms SET player2_id=v_uid,status='ready',updated_at=now(),revision=revision+1 WHERE id=v_room.id;
  RETURN public.get_mob_room_state(v_room.room_code);
END;
$$;

CREATE OR REPLACE FUNCTION public.start_mob_round(p_room_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE v_room public.mob_multiplayer_rooms%ROWTYPE; v_mob text; v_code text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF auth.uid()<>v_room.created_by THEN RAISE EXCEPTION 'host_only'; END IF;
  IF v_room.player2_id IS NULL OR v_room.expires_at<=now() THEN RAISE EXCEPTION 'room_not_ready'; END IF;
  IF v_room.status NOT IN ('ready','complete') THEN RAISE EXCEPTION 'round_in_progress'; END IF;
  SELECT mob_name INTO v_mob FROM public.mob_multiplayer_catalog ORDER BY random() LIMIT 1;
  INSERT INTO public.mob_multiplayer_secrets(room_id,mob_name,updated_at) VALUES(v_room.id,v_mob,now())
    ON CONFLICT(room_id) DO UPDATE SET mob_name=EXCLUDED.mob_name,updated_at=now();
  UPDATE public.mob_multiplayer_rooms SET
    status='playing',round_number=round_number+1,question_count=0,question_log='[]'::jsonb,
    used_questions=ARRAY[]::text[],guesses='{}'::jsonb,winner_id=NULL,
    turn_user_id=CASE WHEN round_number % 2=0 THEN player1_id ELSE player2_id END,
    updated_at=now(),expires_at=now()+interval '12 hours',revision=revision+1
    WHERE id=v_room.id RETURNING room_code INTO v_code;
  RETURN public.get_mob_room_state(v_code);
END;
$$;

CREATE OR REPLACE FUNCTION public.ask_mob_question(p_room_id uuid,p_question_key text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.mob_multiplayer_rooms%ROWTYPE; v_mob text; v_answer text; v_question text; v_next uuid; v_code text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF v_room.status<>'playing' OR v_room.expires_at<=now() THEN RAISE EXCEPTION 'round_not_playing'; END IF;
  IF auth.uid()<>v_room.player1_id AND auth.uid() IS DISTINCT FROM v_room.player2_id THEN RAISE EXCEPTION 'not_room_member'; END IF;
  IF auth.uid() IS DISTINCT FROM v_room.turn_user_id THEN RAISE EXCEPTION 'not_your_turn'; END IF;
  IF v_room.question_count>=5 THEN RAISE EXCEPTION 'questions_finished'; END IF;
  IF p_question_key IS NULL OR p_question_key NOT IN ('h','b','f','g','t','cn','p') THEN RAISE EXCEPTION 'invalid_question'; END IF;
  IF p_question_key=ANY(v_room.used_questions) THEN RAISE EXCEPTION 'question_already_used'; END IF;
  SELECT mob_name INTO v_mob FROM public.mob_multiplayer_secrets WHERE room_id=v_room.id;
  SELECT CASE p_question_key
    WHEN 'h' THEN CASE WHEN hostile THEN 'Yes.' ELSE 'No.' END
    WHEN 'b' THEN CASE WHEN large THEN 'Yes.' ELSE 'No.' END
    WHEN 'f' THEN CASE WHEN flies THEN 'Yes.' ELSE 'No.' END
    WHEN 'g' THEN CASE WHEN glows THEN 'Yes.' ELSE 'No.' END
    WHEN 't' THEN CASE WHEN night THEN 'Yes.' ELSE 'No.' END
    WHEN 'cn' THEN color_name
    WHEN 'p' THEN power
  END INTO v_answer FROM public.mob_multiplayer_catalog WHERE mob_name=v_mob;
  v_question := CASE p_question_key
    WHEN 'h' THEN 'Is it hostile?' WHEN 'b' THEN 'Is it bigger than a player?'
    WHEN 'f' THEN 'Can it fly?' WHEN 'g' THEN 'Does it glow?'
    WHEN 't' THEN 'Does it come out at night?' WHEN 'cn' THEN 'What color is it?'
    WHEN 'p' THEN 'What is its power?' END;
  v_next := CASE WHEN auth.uid()=v_room.player1_id THEN v_room.player2_id ELSE v_room.player1_id END;
  UPDATE public.mob_multiplayer_rooms SET
    question_count=question_count+1,
    question_log=question_log || jsonb_build_array(jsonb_build_object('player_id',auth.uid(),'question_key',p_question_key,'question',v_question,'answer',v_answer)),
    used_questions=array_append(used_questions,p_question_key),turn_user_id=v_next,
    updated_at=now(),revision=revision+1
    WHERE id=v_room.id RETURNING room_code INTO v_code;
  RETURN jsonb_build_object('answer',v_answer,'state',public.get_mob_room_state(v_code));
END;
$$;

CREATE OR REPLACE FUNCTION public.guess_mob(p_room_id uuid,p_mob_name text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.mob_multiplayer_rooms%ROWTYPE; v_target text; v_guess text; v_correct boolean;
  v_guesses jsonb; v_other uuid; v_code text; v_player uuid; v_name text; v_won boolean; v_loss boolean;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms WHERE id=p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF v_room.status<>'playing' OR v_room.expires_at<=now() THEN RAISE EXCEPTION 'round_not_playing'; END IF;
  IF auth.uid()<>v_room.player1_id AND auth.uid() IS DISTINCT FROM v_room.player2_id THEN RAISE EXCEPTION 'not_room_member'; END IF;
  IF auth.uid() IS DISTINCT FROM v_room.turn_user_id THEN RAISE EXCEPTION 'not_your_turn'; END IF;
  IF v_room.question_count<5 THEN RAISE EXCEPTION 'ask_five_questions_first'; END IF;
  IF v_room.guesses ? auth.uid()::text THEN RAISE EXCEPTION 'already_guessed'; END IF;
  SELECT mob_name INTO v_guess FROM public.mob_multiplayer_catalog WHERE lower(mob_name)=lower(trim(p_mob_name));
  IF NOT FOUND THEN RAISE EXCEPTION 'invalid_mob'; END IF;
  SELECT mob_name INTO v_target FROM public.mob_multiplayer_secrets WHERE room_id=v_room.id;
  v_correct := lower(v_guess)=lower(v_target);
  v_guesses := v_room.guesses || jsonb_build_object(auth.uid()::text,jsonb_build_object('mob',v_guess,'correct',v_correct));
  v_other := CASE WHEN auth.uid()=v_room.player1_id THEN v_room.player2_id ELSE v_room.player1_id END;
  v_code := v_room.room_code;
  IF v_correct THEN
    UPDATE public.mob_multiplayer_rooms SET status='complete',winner_id=auth.uid(),guesses=v_guesses,turn_user_id=NULL,updated_at=now(),revision=revision+1 WHERE id=v_room.id;
  ELSIF jsonb_object_length(v_guesses)>=2 THEN
    UPDATE public.mob_multiplayer_rooms SET status='complete',winner_id=NULL,guesses=v_guesses,turn_user_id=NULL,updated_at=now(),revision=revision+1 WHERE id=v_room.id;
  ELSE
    UPDATE public.mob_multiplayer_rooms SET guesses=v_guesses,turn_user_id=v_other,updated_at=now(),revision=revision+1 WHERE id=v_room.id;
  END IF;

  IF v_correct OR jsonb_object_length(v_guesses)>=2 THEN
    FOREACH v_player IN ARRAY ARRAY[v_room.player1_id,v_room.player2_id] LOOP
      SELECT coalesce(p.display_name,'Player') INTO v_name FROM public.profiles p WHERE p.user_id=v_player;
      IF v_name IS NULL THEN v_name := 'Player'; END IF;
      v_won := v_correct AND v_player=auth.uid();
      v_loss := NOT v_won;
      INSERT INTO public.player_scores(user_id,display_name,points,wins,losses,updated_at)
        VALUES(v_player,v_name,CASE WHEN v_won THEN 10 ELSE 0 END,CASE WHEN v_won THEN 1 ELSE 0 END,CASE WHEN v_loss THEN 1 ELSE 0 END,now())
        ON CONFLICT(user_id) DO UPDATE SET display_name=EXCLUDED.display_name,
          points=public.player_scores.points+EXCLUDED.points,wins=public.player_scores.wins+EXCLUDED.wins,
          losses=public.player_scores.losses+EXCLUDED.losses,updated_at=now();
      INSERT INTO public.game_rounds(user_id,display_name,mob,won) VALUES(v_player,v_name,v_target,v_won);
    END LOOP;
  END IF;
  RETURN public.get_mob_room_state(v_code);
END;
$$;

REVOKE ALL ON FUNCTION public.ensure_game_profile(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.validate_equipped_robot_skin() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_free_robot_skin(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.equip_robot_skin(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.purchase_skin_with_points(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.request_premium_skin(text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.review_skin_request(uuid,boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_mob_room_state(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_mob_room() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.join_mob_room(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.start_mob_round(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ask_mob_question(uuid,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.guess_mob(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ensure_game_profile(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.claim_free_robot_skin(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.equip_robot_skin(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.purchase_skin_with_points(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.request_premium_skin(text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.review_skin_request(uuid,boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_mob_room_state(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_mob_room() TO authenticated;
GRANT EXECUTE ON FUNCTION public.join_mob_room(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.start_mob_round(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ask_mob_question(uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.guess_mob(uuid,text) TO authenticated;
