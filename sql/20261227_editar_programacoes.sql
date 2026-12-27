
BEGIN;
-- Audit retained before an edit changes schedule/participants. Not exposed to client roles.
CREATE TABLE IF NOT EXISTS public.panel_training_plan_edits (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 sector text NOT NULL CHECK (sector IN ('envase','refinaria')),
 plan_id uuid NOT NULL,
 actor uuid NOT NULL,
 edited_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 prior_plan jsonb NOT NULL,
 prior_people jsonb NOT NULL,
 superseded_notice_links jsonb NOT NULL,
 new_shift text NOT NULL,
 new_planned_at timestamptz NOT NULL,
 new_staff_ids text[] NOT NULL
);
ALTER TABLE public.panel_training_plan_edits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.panel_training_plan_edits FROM PUBLIC,anon,authenticated;
CREATE INDEX IF NOT EXISTS panel_training_plan_edits_plan ON public.panel_training_plan_edits(sector,plan_id,edited_at DESC);

CREATE OR REPLACE FUNCTION public.panel_monitor_plan_edit(
 target uuid,target_shift text,new_planned_at timestamptz,staff_ids text[],
 expected_shift text,expected_planned_at timestamptz,expected_staff_ids text[]
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid(); c public.panel_monitor_planned_courses%rowtype;
 canonical text[]; previous text[]; expected text[]; invalidated text[]; added text[]; removed text[];
 date_changed boolean; staff text; recipient uuid; notice uuid; notice_stamp timestamptz; person public.panel_monitor_planned_people%rowtype;
BEGIN
 IF actor IS NULL OR target IS NULL OR target_shift IS NULL OR target_shift NOT IN ('A','B','C')
  OR NOT coalesce(public.panel_monitor_lead(target_shift),false) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501'; END IF;
 -- Shared with individual attendance. An edit and a real attendance response cannot cross each other.
 PERFORM pg_advisory_xact_lock(hashtextextended('envase:plan:'||target::text,0));
 SELECT * INTO c FROM public.panel_monitor_planned_courses WHERE id=target FOR UPDATE;
 IF c.id IS NULL OR NOT coalesce(public.panel_monitor_lead(c.shift),false) THEN RAISE EXCEPTION 'Gestão do turno original necessária' USING ERRCODE='42501'; END IF;
 IF c.status<>'scheduled' OR c.actual_course_id IS NOT NULL OR EXISTS(SELECT 1 FROM public.panel_monitor_planned_people WHERE plan_id=target AND status<>'scheduled') THEN
  RAISE EXCEPTION 'Programação já possui participação vinculada ou foi encerrada; histórico preservado' USING ERRCODE='22023'; END IF;
 IF new_planned_at IS NULL OR NOT isfinite(new_planned_at) OR new_planned_at<=clock_timestamp()
  OR coalesce(cardinality(staff_ids),0) NOT BETWEEN 1 AND 100
  OR (SELECT count(*) FROM public.panel_staff s WHERE s.registration=ANY(staff_ids) AND s.sector='envase' AND s.shift=target_shift)<>cardinality(staff_ids)
  OR EXISTS(SELECT 1 FROM unnest(staff_ids) AS u(registration) WHERE public.panel_monitor_course_account(u.registration) IN (actor,c.leader_id))
 THEN RAISE EXCEPTION 'Confira a data futura, o turno e os participantes' USING ERRCODE='22023'; END IF;
 canonical:=(SELECT array_agg(x ORDER BY x) FROM unnest(staff_ids) x);
 previous:=coalesce((SELECT array_agg(p.registration ORDER BY p.registration) FROM public.panel_monitor_planned_people p WHERE p.plan_id=target),'{}'::text[]);
 expected:=coalesce((SELECT array_agg(x ORDER BY x) FROM unnest(expected_staff_ids) x),'{}'::text[]);
 -- A successful retry with the same final state is a no-op: no duplicate audit or notification.
 IF c.shift=target_shift AND c.planned_at=new_planned_at AND previous=canonical THEN
  RETURN jsonb_build_object('id',c.id,'status','scheduled','changed',false); END IF;
 IF c.shift IS DISTINCT FROM expected_shift OR c.planned_at IS DISTINCT FROM expected_planned_at OR previous IS DISTINCT FROM expected THEN
  RAISE EXCEPTION 'Programação alterada por outra sessão. Atualize a lista antes de editar.' USING ERRCODE='40001'; END IF;
 date_changed:=c.shift<>target_shift OR c.planned_at<>new_planned_at;
 added:=ARRAY(SELECT x FROM unnest(canonical) x WHERE NOT (x=ANY(previous)));
 removed:=ARRAY(SELECT x FROM unnest(previous) x WHERE NOT (x=ANY(canonical)));
 invalidated:=CASE WHEN date_changed THEN previous ELSE removed END;
 -- Preserve historical schedule, participants (previous notice acknowledgements) and obsolete link IDs before editing.
 INSERT INTO public.panel_training_plan_edits(sector,plan_id,actor,prior_plan,prior_people,superseded_notice_links,new_shift,new_planned_at,new_staff_ids)
 VALUES('envase',target,actor,to_jsonb(c),
  coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.registration) FROM public.panel_monitor_planned_people p WHERE p.plan_id=target),'[]'::jsonb),
  coalesce((SELECT jsonb_agg(to_jsonb(l) ORDER BY l.notice_id) FROM public.panel_monitor_training_notice_links l WHERE l.plan_id=target AND l.registration=ANY(invalidated)),'[]'::jsonb),
  target_shift,new_planned_at,canonical);
 -- Existing messages remain in each profile/history, but an obsolete message cannot count as receipt of the new schedule.
 DELETE FROM public.panel_monitor_training_notice_links l WHERE l.plan_id=target AND l.registration=ANY(invalidated);
 FOR person IN SELECT * FROM public.panel_monitor_planned_people p WHERE p.plan_id=target AND p.registration=ANY(removed) LOOP
  recipient:=public.panel_monitor_course_account(person.registration);
  IF recipient IS NOT NULL THEN
   INSERT INTO public.panel_notices(recipient_id,sender_id,kind,sector,subject,body)
   VALUES(recipient,actor,'message',NULL,'Treinamento — programação atualizada',c.title||' · Você não consta mais entre os participantes da programação de '
    ||to_char(c.planned_at AT TIME ZONE 'America/Campo_Grande','DD/MM/YYYY HH24:MI')||' (Dourados). A Gestão atualizou a lista.');
  END IF;
 END LOOP;
 DELETE FROM public.panel_monitor_planned_people p WHERE p.plan_id=target AND p.registration=ANY(removed);
 UPDATE public.panel_monitor_planned_courses SET shift=target_shift,planned_at=new_planned_at WHERE id=target;
 INSERT INTO public.panel_monitor_planned_people(plan_id,registration,person_name)
 SELECT target,s.registration,s.full_name FROM public.panel_staff s WHERE s.registration=ANY(added);
 IF date_changed THEN
  UPDATE public.panel_monitor_planned_people SET notified_at=NULL,notified_to=NULL,seen_at=NULL,seen_by=NULL
   WHERE plan_id=target AND registration=ANY(previous);
 END IF;
 -- Notify only newly added participants and retained participants whose date/turn changed.
 FOREACH staff IN ARRAY (CASE WHEN date_changed THEN canonical ELSE added END) LOOP
  recipient:=public.panel_monitor_course_account(staff);
  IF recipient IS NULL THEN CONTINUE; END IF;
  INSERT INTO public.panel_notices(recipient_id,sender_id,kind,sector,subject,body)
  VALUES(recipient,actor,'message',NULL,CASE WHEN staff=ANY(previous) THEN 'Treinamento reprogramado' ELSE 'Treinamento programado' END,
   c.title||' · '||to_char(new_planned_at AT TIME ZONE 'America/Campo_Grande','DD/MM/YYYY HH24:MI')||' (Dourados) · Turno '||target_shift
   ||'. Abra Minha conta → Treinamentos para conferir a programação. A confirmação de presença só estará disponível após o horário marcado.')
  RETURNING id INTO notice;
  INSERT INTO public.panel_monitor_training_notice_links(notice_id,plan_id,registration,recipient) VALUES(notice,target,staff,recipient);
  UPDATE public.panel_monitor_planned_people SET notified_at=clock_timestamp(),notified_to=recipient WHERE plan_id=target AND registration=staff;
 END LOOP;
 RETURN jsonb_build_object('id',target,'status','scheduled','changed',true,'added',cardinality(added),'removed',cardinality(removed),'changedSchedule',date_changed);
END $$;
REVOKE ALL ON FUNCTION public.panel_monitor_plan_edit(uuid,text,timestamptz,text[],text,timestamptz,text[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_monitor_plan_edit(uuid,text,timestamptz,text[],text,timestamptz,text[]) TO authenticated;

-- Preserve the existing cancel API and historical plan rows. Allow cancellation even after the planned hour
-- only when there is no course/participation linked. Serialize with edit and individual response.
CREATE OR REPLACE FUNCTION public.panel_monitor_plan_cancel(target uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE c public.panel_monitor_planned_courses%rowtype; p record; recipient uuid; actor uuid:=auth.uid();
BEGIN
 IF actor IS NULL OR target IS NULL THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('envase:plan:'||target::text,0));
 SELECT * INTO c FROM public.panel_monitor_planned_courses WHERE id=target FOR UPDATE;
 IF c.id IS NULL OR NOT coalesce(public.panel_monitor_lead(c.shift),false) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501'; END IF;
 IF c.status='cancelled' THEN RETURN true; END IF;
 IF c.status<>'scheduled' OR c.actual_course_id IS NOT NULL OR EXISTS(SELECT 1 FROM public.panel_monitor_planned_people WHERE plan_id=target AND status<>'scheduled') THEN
  RAISE EXCEPTION 'Programação já possui participação vinculada ou foi encerrada; histórico preservado' USING ERRCODE='22023'; END IF;
 UPDATE public.panel_monitor_planned_courses SET status='cancelled',completed_at=clock_timestamp(),completed_by=actor WHERE id=target;
 FOR p IN SELECT registration FROM public.panel_monitor_planned_people WHERE plan_id=target LOOP
  recipient:=public.panel_monitor_course_account(p.registration);
  IF recipient IS NOT NULL THEN
   INSERT INTO public.panel_notices(recipient_id,sender_id,kind,sector,subject,body)
   VALUES(recipient,actor,'message',NULL,'Treinamento cancelado',c.title||' · '
    ||to_char(c.planned_at AT TIME ZONE 'America/Campo_Grande','DD/MM/YYYY HH24:MI')||' (Dourados). A programação foi cancelada pela Gestão.');
  END IF;
 END LOOP;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.panel_monitor_plan_cancel(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_monitor_plan_cancel(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.panel_ref_monitor_plan_edit(
 target uuid,target_shift text,new_planned_at timestamptz,staff_ids text[],
 expected_shift text,expected_planned_at timestamptz,expected_staff_ids text[]
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid(); c public.panel_ref_monitor_planned_courses%rowtype;
 canonical text[]; previous text[]; expected text[]; invalidated text[]; added text[]; removed text[];
 date_changed boolean; staff text; recipient uuid; notice uuid; notice_stamp timestamptz; person public.panel_ref_monitor_planned_people%rowtype;
BEGIN
 IF actor IS NULL OR target IS NULL OR target_shift IS NULL OR target_shift NOT IN ('A','B','C')
  OR NOT coalesce(public.panel_ref_monitor_lead(target_shift),false) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501'; END IF;
 -- Shared with individual attendance. An edit and a real attendance response cannot cross each other.
 PERFORM pg_advisory_xact_lock(hashtextextended('refinaria:plan:'||target::text,0));
 SELECT * INTO c FROM public.panel_ref_monitor_planned_courses WHERE id=target FOR UPDATE;
 IF c.id IS NULL OR NOT coalesce(public.panel_ref_monitor_lead(c.shift),false) THEN RAISE EXCEPTION 'Gestão do turno original necessária' USING ERRCODE='42501'; END IF;
 IF c.status<>'scheduled' OR c.actual_course_id IS NOT NULL OR EXISTS(SELECT 1 FROM public.panel_ref_monitor_planned_people WHERE plan_id=target AND status<>'scheduled') THEN
  RAISE EXCEPTION 'Programação já possui participação vinculada ou foi encerrada; histórico preservado' USING ERRCODE='22023'; END IF;
 IF new_planned_at IS NULL OR NOT isfinite(new_planned_at) OR new_planned_at<=clock_timestamp()
  OR coalesce(cardinality(staff_ids),0) NOT BETWEEN 1 AND 100
  OR (SELECT count(*) FROM public.panel_staff s WHERE s.registration=ANY(staff_ids) AND s.sector='refinaria' AND s.shift=target_shift)<>cardinality(staff_ids)
  OR EXISTS(SELECT 1 FROM unnest(staff_ids) AS u(registration) WHERE public.panel_ref_monitor_course_account(u.registration) IN (actor,c.leader_id))
 THEN RAISE EXCEPTION 'Confira a data futura, o turno e os participantes' USING ERRCODE='22023'; END IF;
 canonical:=(SELECT array_agg(x ORDER BY x) FROM unnest(staff_ids) x);
 previous:=coalesce((SELECT array_agg(p.registration ORDER BY p.registration) FROM public.panel_ref_monitor_planned_people p WHERE p.plan_id=target),'{}'::text[]);
 expected:=coalesce((SELECT array_agg(x ORDER BY x) FROM unnest(expected_staff_ids) x),'{}'::text[]);
 -- A successful retry with the same final state is a no-op: no duplicate audit or notification.
 IF c.shift=target_shift AND c.planned_at=new_planned_at AND previous=canonical THEN
  RETURN jsonb_build_object('id',c.id,'status','scheduled','changed',false); END IF;
 IF c.shift IS DISTINCT FROM expected_shift OR c.planned_at IS DISTINCT FROM expected_planned_at OR previous IS DISTINCT FROM expected THEN
  RAISE EXCEPTION 'Programação alterada por outra sessão. Atualize a lista antes de editar.' USING ERRCODE='40001'; END IF;
 date_changed:=c.shift<>target_shift OR c.planned_at<>new_planned_at;
 added:=ARRAY(SELECT x FROM unnest(canonical) x WHERE NOT (x=ANY(previous)));
 removed:=ARRAY(SELECT x FROM unnest(previous) x WHERE NOT (x=ANY(canonical)));
 invalidated:=CASE WHEN date_changed THEN previous ELSE removed END;
 -- Preserve historical schedule, participants (previous notice acknowledgements) and obsolete link IDs before editing.
 INSERT INTO public.panel_training_plan_edits(sector,plan_id,actor,prior_plan,prior_people,superseded_notice_links,new_shift,new_planned_at,new_staff_ids)
 VALUES('refinaria',target,actor,to_jsonb(c),
  coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.registration) FROM public.panel_ref_monitor_planned_people p WHERE p.plan_id=target),'[]'::jsonb),
  coalesce((SELECT jsonb_agg(to_jsonb(l) ORDER BY l.notice_id) FROM public.panel_ref_monitor_training_notice_links l WHERE l.plan_id=target AND l.registration=ANY(invalidated)),'[]'::jsonb),
  target_shift,new_planned_at,canonical);
 -- Existing messages remain in each profile/history, but an obsolete message cannot count as receipt of the new schedule.
 DELETE FROM public.panel_ref_monitor_training_notice_links l WHERE l.plan_id=target AND l.registration=ANY(invalidated);
 FOR person IN SELECT * FROM public.panel_ref_monitor_planned_people p WHERE p.plan_id=target AND p.registration=ANY(removed) LOOP
  recipient:=public.panel_ref_monitor_course_account(person.registration);
  IF recipient IS NOT NULL THEN
   INSERT INTO public.panel_notices(recipient_id,sender_id,kind,sector,subject,body)
   VALUES(recipient,actor,'message',NULL,'Treinamento — programação atualizada',c.title||' · Você não consta mais entre os participantes da programação de '
    ||to_char(c.planned_at AT TIME ZONE 'America/Campo_Grande','DD/MM/YYYY HH24:MI')||' (Dourados). A Gestão atualizou a lista.');
  END IF;
 END LOOP;
 DELETE FROM public.panel_ref_monitor_planned_people p WHERE p.plan_id=target AND p.registration=ANY(removed);
 UPDATE public.panel_ref_monitor_planned_courses SET shift=target_shift,planned_at=new_planned_at WHERE id=target;
 INSERT INTO public.panel_ref_monitor_planned_people(plan_id,registration,person_name)
 SELECT target,s.registration,s.full_name FROM public.panel_staff s WHERE s.registration=ANY(added);
 IF date_changed THEN
  UPDATE public.panel_ref_monitor_planned_people SET notified_at=NULL,notified_to=NULL,seen_at=NULL,seen_by=NULL
   WHERE plan_id=target AND registration=ANY(previous);
 END IF;
 -- Notify only newly added participants and retained participants whose date/turn changed.
 FOREACH staff IN ARRAY (CASE WHEN date_changed THEN canonical ELSE added END) LOOP
  recipient:=public.panel_ref_monitor_course_account(staff);
  IF recipient IS NULL THEN CONTINUE; END IF;
  INSERT INTO public.panel_notices(recipient_id,sender_id,kind,sector,subject,body)
  VALUES(recipient,actor,'message',NULL,CASE WHEN staff=ANY(previous) THEN 'Treinamento reprogramado' ELSE 'Treinamento programado' END,
   c.title||' · '||to_char(new_planned_at AT TIME ZONE 'America/Campo_Grande','DD/MM/YYYY HH24:MI')||' (Dourados) · Turno '||target_shift
   ||'. Abra Minha conta → Treinamentos para conferir a programação. A confirmação de presença só estará disponível após o horário marcado.')
  RETURNING id INTO notice;
  INSERT INTO public.panel_ref_monitor_training_notice_links(notice_id,plan_id,registration,recipient) VALUES(notice,target,staff,recipient);
  UPDATE public.panel_ref_monitor_planned_people SET notified_at=clock_timestamp(),notified_to=recipient WHERE plan_id=target AND registration=staff;
 END LOOP;
 RETURN jsonb_build_object('id',target,'status','scheduled','changed',true,'added',cardinality(added),'removed',cardinality(removed),'changedSchedule',date_changed);
END $$;
REVOKE ALL ON FUNCTION public.panel_ref_monitor_plan_edit(uuid,text,timestamptz,text[],text,timestamptz,text[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_ref_monitor_plan_edit(uuid,text,timestamptz,text[],text,timestamptz,text[]) TO authenticated;

-- Preserve the existing cancel API and historical plan rows. Allow cancellation even after the planned hour
-- only when there is no course/participation linked. Serialize with edit and individual response.
CREATE OR REPLACE FUNCTION public.panel_ref_monitor_plan_cancel(target uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE c public.panel_ref_monitor_planned_courses%rowtype; p record; recipient uuid; actor uuid:=auth.uid();
BEGIN
 IF actor IS NULL OR target IS NULL THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('refinaria:plan:'||target::text,0));
 SELECT * INTO c FROM public.panel_ref_monitor_planned_courses WHERE id=target FOR UPDATE;
 IF c.id IS NULL OR NOT coalesce(public.panel_ref_monitor_lead(c.shift),false) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501'; END IF;
 IF c.status='cancelled' THEN RETURN true; END IF;
 IF c.status<>'scheduled' OR c.actual_course_id IS NOT NULL OR EXISTS(SELECT 1 FROM public.panel_ref_monitor_planned_people WHERE plan_id=target AND status<>'scheduled') THEN
  RAISE EXCEPTION 'Programação já possui participação vinculada ou foi encerrada; histórico preservado' USING ERRCODE='22023'; END IF;
 UPDATE public.panel_ref_monitor_planned_courses SET status='cancelled',completed_at=clock_timestamp(),completed_by=actor WHERE id=target;
 FOR p IN SELECT registration FROM public.panel_ref_monitor_planned_people WHERE plan_id=target LOOP
  recipient:=public.panel_ref_monitor_course_account(p.registration);
  IF recipient IS NOT NULL THEN
   INSERT INTO public.panel_notices(recipient_id,sender_id,kind,sector,subject,body)
   VALUES(recipient,actor,'message',NULL,'Treinamento cancelado',c.title||' · '
    ||to_char(c.planned_at AT TIME ZONE 'America/Campo_Grande','DD/MM/YYYY HH24:MI')||' (Dourados). A programação foi cancelada pela Gestão.');
  END IF;
 END LOOP;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.panel_ref_monitor_plan_cancel(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_ref_monitor_plan_cancel(uuid) TO authenticated;

NOTIFY pgrst,'reload schema';
COMMIT;

