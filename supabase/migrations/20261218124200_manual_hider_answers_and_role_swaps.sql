-- Two-player protocol v2: one player selects and hides a mob; the other asks
-- up to five questions, receives the hider's manual answers, and guesses.
BEGIN;

ALTER TABLE public.mob_multiplayer_rooms
  ADD COLUMN IF NOT EXISTS target_locked boolean NOT NULL DEFAULT false;

-- Preserve active v1 rounds and their question history. The previous protocol
-- answered questions immediately, so resume those rounds on the designated
-- guesser's turn and lock their existing target. Fresh rounds remain selectable.
UPDATE public.mob_multiplayer_rooms
SET target_locked = CASE WHEN question_count > 0 THEN true ELSE target_locked END,
    turn_user_id = CASE WHEN mod(round_number, 2) = 1 THEN player1_id ELSE player2_id END,
    updated_at = now(),
    revision = revision + 1
WHERE status = 'playing' AND expires_at > now();

CREATE OR REPLACE FUNCTION public.get_mob_room_state(p_room_code text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.mob_multiplayer_rooms%ROWTYPE;
  v_secret text;
  v_hider uuid;
  v_guesser uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room
  FROM public.mob_multiplayer_rooms
  WHERE room_code = upper(trim(p_room_code));
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF auth.uid() <> v_room.player1_id AND auth.uid() IS DISTINCT FROM v_room.player2_id THEN
    RAISE EXCEPTION 'not_room_member';
  END IF;

  IF v_room.round_number > 0 THEN
    v_guesser := CASE WHEN mod(v_room.round_number, 2) = 1 THEN v_room.player1_id ELSE v_room.player2_id END;
    v_hider := CASE WHEN mod(v_room.round_number, 2) = 1 THEN v_room.player2_id ELSE v_room.player1_id END;
  END IF;

  IF v_room.status = 'complete'
     OR (v_room.status = 'playing' AND v_room.target_locked AND auth.uid() = v_hider) THEN
    SELECT mob_name INTO v_secret
    FROM public.mob_multiplayer_secrets
    WHERE room_id = v_room.id;
  END IF;

  RETURN jsonb_build_object(
    'protocol_version', 2,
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
    'hider_id', v_hider,
    'guesser_id', v_guesser,
    'target_locked', v_room.target_locked,
    'revision', v_room.revision,
    'expires_at', v_room.expires_at,
    'expired', v_room.expires_at <= now(),
    'player1', (SELECT jsonb_build_object('id', p.user_id, 'player_id', p.player_id, 'display_name', p.display_name, 'equipped_skin_id', p.equipped_skin_id) FROM public.profiles p WHERE p.user_id = v_room.player1_id),
    'player2', (SELECT jsonb_build_object('id', p.user_id, 'player_id', p.player_id, 'display_name', p.display_name, 'equipped_skin_id', p.equipped_skin_id) FROM public.profiles p WHERE p.user_id = v_room.player2_id),
    'hidden_mob', v_secret
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.start_mob_round(p_room_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.mob_multiplayer_rooms%ROWTYPE;
  v_mob text;
  v_code text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF auth.uid() <> v_room.player1_id AND auth.uid() IS DISTINCT FROM v_room.player2_id THEN
    RAISE EXCEPTION 'not_room_member';
  END IF;
  IF v_room.player2_id IS NULL OR v_room.expires_at <= now() THEN RAISE EXCEPTION 'room_not_ready'; END IF;
  IF v_room.status NOT IN ('ready', 'complete') THEN RAISE EXCEPTION 'round_in_progress'; END IF;

  SELECT mob_name INTO v_mob FROM public.mob_multiplayer_catalog ORDER BY random() LIMIT 1;
  INSERT INTO public.mob_multiplayer_secrets(room_id, mob_name, updated_at)
  VALUES (v_room.id, v_mob, now())
  ON CONFLICT (room_id) DO UPDATE SET mob_name = EXCLUDED.mob_name, updated_at = now();

  UPDATE public.mob_multiplayer_rooms SET
    status = 'playing',
    round_number = round_number + 1,
    question_count = 0,
    question_log = '[]'::jsonb,
    used_questions = ARRAY[]::text[],
    guesses = '{}'::jsonb,
    winner_id = NULL,
    target_locked = false,
    turn_user_id = CASE WHEN mod(round_number, 2) = 0 THEN player1_id ELSE player2_id END,
    updated_at = now(),
    expires_at = now() + interval '12 hours',
    revision = revision + 1
  WHERE id = v_room.id
  RETURNING room_code INTO v_code;

  RETURN public.get_mob_room_state(v_code);
END;
$$;

CREATE OR REPLACE FUNCTION public.choose_mob_target(p_room_id uuid, p_mob_name text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.mob_multiplayer_rooms%ROWTYPE;
  v_target text;
  v_hider uuid;
  v_guesser uuid;
  v_code text;
  v_updated integer;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF auth.uid() <> v_room.player1_id AND auth.uid() IS DISTINCT FROM v_room.player2_id THEN
    RAISE EXCEPTION 'not_room_member';
  END IF;
  IF v_room.status <> 'playing' OR v_room.expires_at <= now() THEN RAISE EXCEPTION 'round_not_playing'; END IF;
  IF mod(v_room.round_number, 2) = 1 THEN
    v_guesser := v_room.player1_id; v_hider := v_room.player2_id;
  ELSE
    v_guesser := v_room.player2_id; v_hider := v_room.player1_id;
  END IF;
  IF auth.uid() IS DISTINCT FROM v_hider THEN RAISE EXCEPTION 'hider_only'; END IF;
  IF v_room.target_locked THEN RAISE EXCEPTION 'target_already_selected'; END IF;

  SELECT mob_name INTO v_target
  FROM public.mob_multiplayer_catalog
  WHERE lower(mob_name) = lower(trim(coalesce(p_mob_name, '')))
  LIMIT 1;
  IF v_target IS NULL THEN RAISE EXCEPTION 'invalid_mob'; END IF;

  UPDATE public.mob_multiplayer_secrets
  SET mob_name = v_target, updated_at = now()
  WHERE room_id = v_room.id;
  GET DIAGNOSTICS v_updated = ROW_COUNT;
  IF v_updated = 0 THEN RAISE EXCEPTION 'room_secret_missing'; END IF;

  UPDATE public.mob_multiplayer_rooms
  SET target_locked = true, turn_user_id = v_guesser, updated_at = now(), revision = revision + 1
  WHERE id = v_room.id
  RETURNING room_code INTO v_code;
  RETURN public.get_mob_room_state(v_code);
END;
$$;

CREATE OR REPLACE FUNCTION public.ask_mob_question(p_room_id uuid, p_question_key text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.mob_multiplayer_rooms%ROWTYPE;
  v_question_key text := lower(trim(coalesce(p_question_key, '')));
  v_question text;
  v_hider uuid;
  v_guesser uuid;
  v_code text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF v_room.status <> 'playing' OR v_room.expires_at <= now() THEN RAISE EXCEPTION 'round_not_playing'; END IF;
  IF auth.uid() <> v_room.player1_id AND auth.uid() IS DISTINCT FROM v_room.player2_id THEN
    RAISE EXCEPTION 'not_room_member';
  END IF;
  IF NOT v_room.target_locked THEN RAISE EXCEPTION 'target_not_selected'; END IF;
  IF mod(v_room.round_number, 2) = 1 THEN
    v_guesser := v_room.player1_id; v_hider := v_room.player2_id;
  ELSE
    v_guesser := v_room.player2_id; v_hider := v_room.player1_id;
  END IF;
  IF auth.uid() IS DISTINCT FROM v_guesser THEN RAISE EXCEPTION 'guesser_only'; END IF;
  IF auth.uid() IS DISTINCT FROM v_room.turn_user_id THEN RAISE EXCEPTION 'not_your_turn'; END IF;
  IF v_room.question_count >= 5 THEN RAISE EXCEPTION 'questions_finished'; END IF;
  IF v_question_key NOT IN ('h', 'b', 'f', 'g', 't', 'cn', 'p') THEN RAISE EXCEPTION 'invalid_question'; END IF;
  IF v_question_key = ANY(v_room.used_questions) THEN RAISE EXCEPTION 'question_already_used'; END IF;

  v_question := CASE v_question_key
    WHEN 'h' THEN 'Is it hostile?'
    WHEN 'b' THEN 'Is it bigger than a player?'
    WHEN 'f' THEN 'Can it fly?'
    WHEN 'g' THEN 'Does it glow?'
    WHEN 't' THEN 'Does it come out at night?'
    WHEN 'cn' THEN 'What color is it?'
    WHEN 'p' THEN 'What is its power?'
  END;

  UPDATE public.mob_multiplayer_rooms SET
    question_count = question_count + 1,
    question_log = question_log || jsonb_build_array(jsonb_build_object(
      'player_id', auth.uid(), 'question_key', v_question_key, 'question', v_question, 'answer', NULL::text
    )),
    used_questions = array_append(used_questions, v_question_key),
    turn_user_id = v_hider,
    updated_at = now(),
    revision = revision + 1
  WHERE id = v_room.id
  RETURNING room_code INTO v_code;

  RETURN public.get_mob_room_state(v_code);
END;
$$;

CREATE OR REPLACE FUNCTION public.answer_mob_question(p_room_id uuid, p_answer text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.mob_multiplayer_rooms%ROWTYPE;
  v_hider uuid;
  v_guesser uuid;
  v_last_index integer;
  v_pending jsonb;
  v_question_key text;
  v_answer text := trim(coalesce(p_answer, ''));
  v_code text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF v_room.status <> 'playing' OR v_room.expires_at <= now() THEN RAISE EXCEPTION 'round_not_playing'; END IF;
  IF auth.uid() <> v_room.player1_id AND auth.uid() IS DISTINCT FROM v_room.player2_id THEN
    RAISE EXCEPTION 'not_room_member';
  END IF;
  IF NOT v_room.target_locked THEN RAISE EXCEPTION 'target_not_selected'; END IF;
  IF mod(v_room.round_number, 2) = 1 THEN
    v_guesser := v_room.player1_id; v_hider := v_room.player2_id;
  ELSE
    v_guesser := v_room.player2_id; v_hider := v_room.player1_id;
  END IF;
  IF auth.uid() IS DISTINCT FROM v_hider THEN RAISE EXCEPTION 'hider_only'; END IF;
  IF auth.uid() IS DISTINCT FROM v_room.turn_user_id THEN RAISE EXCEPTION 'not_your_turn'; END IF;
  IF length(v_answer) = 0 THEN RAISE EXCEPTION 'answer_required'; END IF;
  IF length(v_answer) > 160 THEN RAISE EXCEPTION 'answer_too_long'; END IF;
  IF jsonb_array_length(v_room.question_log) = 0 THEN RAISE EXCEPTION 'no_question_pending'; END IF;

  v_last_index := jsonb_array_length(v_room.question_log) - 1;
  v_pending := v_room.question_log -> v_last_index;
  IF v_pending ->> 'answer' IS NOT NULL THEN RAISE EXCEPTION 'no_question_pending'; END IF;
  v_question_key := v_pending ->> 'question_key';
  IF v_question_key IN ('h', 'b', 'f', 'g', 't') THEN
    CASE lower(v_answer)
      WHEN 'yes' THEN v_answer := 'Yes.';
      WHEN 'no' THEN v_answer := 'No.';
      WHEN 'not sure' THEN v_answer := 'Not sure.';
      ELSE RAISE EXCEPTION 'answer_yes_no_or_not_sure';
    END CASE;
  END IF;

  UPDATE public.mob_multiplayer_rooms SET
    question_log = jsonb_set(question_log, ARRAY[v_last_index::text, 'answer'], to_jsonb(v_answer), false),
    turn_user_id = v_guesser,
    updated_at = now(),
    revision = revision + 1
  WHERE id = v_room.id
  RETURNING room_code INTO v_code;

  RETURN public.get_mob_room_state(v_code);
END;
$$;

CREATE OR REPLACE FUNCTION public.guess_mob(p_room_id uuid, p_mob_name text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth, pg_temp
AS $$
DECLARE
  v_room public.mob_multiplayer_rooms%ROWTYPE;
  v_target text;
  v_guess text;
  v_correct boolean;
  v_guesses jsonb;
  v_attempts jsonb;
  v_previous jsonb;
  v_guesser uuid;
  v_code text;
  v_player uuid;
  v_name text;
  v_won boolean;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  SELECT * INTO v_room FROM public.mob_multiplayer_rooms WHERE id = p_room_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'room_not_found'; END IF;
  IF v_room.status <> 'playing' OR v_room.expires_at <= now() THEN RAISE EXCEPTION 'round_not_playing'; END IF;
  IF auth.uid() <> v_room.player1_id AND auth.uid() IS DISTINCT FROM v_room.player2_id THEN
    RAISE EXCEPTION 'not_room_member';
  END IF;
  IF NOT v_room.target_locked THEN RAISE EXCEPTION 'target_not_selected'; END IF;
  IF mod(v_room.round_number, 2) = 1 THEN v_guesser := v_room.player1_id; ELSE v_guesser := v_room.player2_id; END IF;
  IF auth.uid() IS DISTINCT FROM v_guesser THEN RAISE EXCEPTION 'guesser_only'; END IF;
  IF auth.uid() IS DISTINCT FROM v_room.turn_user_id THEN RAISE EXCEPTION 'not_your_turn'; END IF;
  IF v_room.question_count < 1 THEN RAISE EXCEPTION 'ask_at_least_one_question_first'; END IF;

  SELECT mob_name INTO v_guess
  FROM public.mob_multiplayer_catalog
  WHERE lower(mob_name) = lower(trim(coalesce(p_mob_name, '')))
  LIMIT 1;
  IF v_guess IS NULL THEN RAISE EXCEPTION 'invalid_mob'; END IF;
  SELECT mob_name INTO v_target FROM public.mob_multiplayer_secrets WHERE room_id = v_room.id;
  IF v_target IS NULL THEN RAISE EXCEPTION 'room_secret_missing'; END IF;
  v_correct := lower(v_guess) = lower(v_target);

  v_previous := coalesce(v_room.guesses -> auth.uid()::text, '{}'::jsonb);
  v_attempts := coalesce(v_previous -> 'attempts', '[]'::jsonb);
  IF jsonb_typeof(v_attempts) IS DISTINCT FROM 'array' THEN v_attempts := '[]'::jsonb; END IF;
  IF jsonb_array_length(v_attempts) = 0 AND v_previous ? 'mob' THEN
    v_attempts := v_attempts || jsonb_build_array(v_previous ->> 'mob');
  END IF;
  v_attempts := v_attempts || jsonb_build_array(v_guess);
  v_guesses := v_room.guesses || jsonb_build_object(auth.uid()::text,
    jsonb_build_object('mob', v_guess, 'correct', v_correct, 'attempts', v_attempts));
  v_code := v_room.room_code;

  IF v_correct THEN
    UPDATE public.mob_multiplayer_rooms
    SET status = 'complete', winner_id = auth.uid(), guesses = v_guesses, turn_user_id = NULL,
        updated_at = now(), revision = revision + 1
    WHERE id = v_room.id;
  ELSE
    UPDATE public.mob_multiplayer_rooms
    SET guesses = v_guesses, turn_user_id = v_guesser, updated_at = now(), revision = revision + 1
    WHERE id = v_room.id;
  END IF;

  IF v_correct THEN
    FOREACH v_player IN ARRAY ARRAY[v_room.player1_id, v_room.player2_id] LOOP
      SELECT coalesce(p.display_name, 'Player') INTO v_name
      FROM public.profiles p WHERE p.user_id = v_player;
      IF v_name IS NULL THEN v_name := 'Player'; END IF;
      v_won := v_player = auth.uid();

      INSERT INTO public.player_scores(user_id, display_name, points, wins, losses, updated_at)
      VALUES (v_player, v_name, CASE WHEN v_won THEN 10 ELSE 0 END, CASE WHEN v_won THEN 1 ELSE 0 END, 0, now())
      ON CONFLICT (user_id) DO UPDATE SET
        display_name = EXCLUDED.display_name,
        points = public.player_scores.points + EXCLUDED.points,
        wins = public.player_scores.wins + EXCLUDED.wins,
        updated_at = now();

      INSERT INTO public.game_rounds(user_id, display_name, mob, won)
      VALUES (v_player, v_name, v_target, v_won);
    END LOOP;
  END IF;

  RETURN public.get_mob_room_state(v_code);
END;
$$;

REVOKE ALL ON FUNCTION public.get_mob_room_state(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.start_mob_round(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.choose_mob_target(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ask_mob_question(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.answer_mob_question(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.guess_mob(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_mob_room_state(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.start_mob_round(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.choose_mob_target(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ask_mob_question(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.answer_mob_question(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.guess_mob(uuid, text) TO authenticated;

COMMIT;
