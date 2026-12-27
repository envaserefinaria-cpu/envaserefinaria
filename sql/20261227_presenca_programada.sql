BEGIN;
-- A leitura do aviso não equivale à participação. Resposta autenticada e explícita após o horário programado.

CREATE FUNCTION public.panel_monitor_plan_reply_sync() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE plan uuid;
BEGIN
 IF NEW.status NOT IN ('confirmed','contested') OR NEW.response_at IS NULL OR NEW.response_by IS NULL THEN RETURN NEW; END IF;
 SELECT id INTO plan FROM public.panel_monitor_planned_courses WHERE actual_course_id=NEW.course_id AND status='scheduled' FOR UPDATE;
 IF plan IS NULL THEN RETURN NEW; END IF;
 UPDATE public.panel_monitor_planned_people SET status=CASE WHEN NEW.status='confirmed' THEN 'present' ELSE 'absent' END,
  seen_at=CASE WHEN public.panel_monitor_course_account(NEW.registration)=NEW.response_by THEN coalesce(seen_at,NEW.response_at) ELSE seen_at END,seen_by=CASE WHEN public.panel_monitor_course_account(NEW.registration)=NEW.response_by THEN coalesce(seen_by,NEW.response_by) ELSE seen_by END
 WHERE plan_id=plan AND registration=NEW.registration;
 IF NOT EXISTS(SELECT 1 FROM public.panel_monitor_planned_people WHERE plan_id=plan AND status='scheduled') THEN
  UPDATE public.panel_monitor_planned_courses SET status='closed',completed_at=clock_timestamp(),completed_by=NEW.response_by WHERE id=plan;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER panel_monitor_plan_reply_sync AFTER UPDATE OF status ON public.panel_monitor_course_people FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status) EXECUTE FUNCTION public.panel_monitor_plan_reply_sync();
-- Block stale legacy screens from replacing a linked course or cancelling its already-started attendance.
CREATE FUNCTION public.panel_monitor_plan_link_guard() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF OLD.actual_course_id IS NOT NULL AND (NEW.actual_course_id IS DISTINCT FROM OLD.actual_course_id OR NEW.status='cancelled') THEN
  RAISE EXCEPTION 'Programação já possui respostas de participação' USING ERRCODE='22023';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER panel_monitor_plan_link_guard BEFORE UPDATE ON public.panel_monitor_planned_courses FOR EACH ROW EXECUTE FUNCTION public.panel_monitor_plan_link_guard();
CREATE FUNCTION public.panel_monitor_plan_attendance_reply(target uuid,staff text,answer text,reason text DEFAULT NULL)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid(); c public.panel_monitor_planned_courses%rowtype; person public.panel_monitor_planned_people%rowtype; actual uuid; machines text[]; result text;
BEGIN
 IF actor IS NULL OR public.panel_monitor_course_account(staff) IS DISTINCT FROM actor THEN RAISE EXCEPTION 'Somente o próprio colaborador pode confirmar' USING ERRCODE='42501'; END IF;
 IF answer IS NULL OR answer NOT IN ('confirmed','contested') OR length(coalesce(reason,''))>1000 OR (answer='contested' AND nullif(btrim(reason),'') IS NULL) THEN RAISE EXCEPTION 'Resposta inválida' USING ERRCODE='22023';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('envase:plan:'||target::text,0));
 SELECT * INTO c FROM public.panel_monitor_planned_courses WHERE id=target;
 -- Lock a plan row only when creating its first course. Existing course replies lock participant first,
 -- then sync plan in trigger; avoid inverse lock order with direct course_reply.
 IF c.actual_course_id IS NULL AND c.status='scheduled' THEN SELECT * INTO c FROM public.panel_monitor_planned_courses WHERE id=target FOR UPDATE; END IF;
 SELECT * INTO person FROM public.panel_monitor_planned_people WHERE plan_id=target AND registration=staff;
 IF c.id IS NULL OR person.plan_id IS NULL OR c.leader_id=actor THEN RAISE EXCEPTION 'Participação indisponível' USING ERRCODE='42501'; END IF;
 IF c.status='cancelled' OR c.planned_at>now() THEN RAISE EXCEPTION 'Aguarde o horário do treinamento' USING ERRCODE='22023';END IF;
 actual:=c.actual_course_id;
 IF c.status='closed' THEN
   IF actual IS NULL OR NOT EXISTS(SELECT 1 FROM public.panel_monitor_course_people WHERE course_id=actual AND registration=staff) THEN RAISE EXCEPTION 'Programação encerrada' USING ERRCODE='22023';END IF;
   RETURN public.panel_monitor_course_reply(actual,staff,answer,reason);
 END IF;
 IF actual IS NULL THEN
   actual:=gen_random_uuid();
   INSERT INTO public.panel_monitor_courses(id,title,shift,held_at,leader_id,leader_name,sent_at) VALUES(actual,c.title,c.shift,c.planned_at,c.leader_id,c.leader_name,c.created_at);
   INSERT INTO public.panel_monitor_course_activities(course_id,activity) SELECT actual,a FROM unnest(c.activities) a;
   INSERT INTO public.panel_monitor_course_people(course_id,registration,person_name,notified_at,notified_to,notice_seen_at,notice_seen_by)
    SELECT actual,registration,person_name,notified_at,notified_to,seen_at,seen_by FROM public.panel_monitor_planned_people WHERE plan_id=target;
   SELECT l.machines INTO machines FROM public.panel_training_machine_links l WHERE l.sector='envase' AND l.kind='plan' AND l.record_key=target::text;
   INSERT INTO public.panel_training_machine_links(sector,kind,record_key,machines,updated_by) VALUES('envase','course',actual::text,coalesce(machines,'{}'),c.leader_id);
   UPDATE public.panel_monitor_planned_courses SET actual_course_id=actual WHERE id=target;
 END IF;
 RETURN public.panel_monitor_course_reply(actual,staff,answer,reason);
END $$;
REVOKE ALL ON FUNCTION public.panel_monitor_plan_reply_sync(),public.panel_monitor_plan_link_guard(),public.panel_monitor_plan_attendance_reply(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_monitor_plan_attendance_reply(uuid,text,text,text) TO authenticated;


CREATE FUNCTION public.panel_ref_monitor_plan_reply_sync() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE plan uuid;
BEGIN
 IF NEW.status NOT IN ('confirmed','contested') OR NEW.response_at IS NULL OR NEW.response_by IS NULL THEN RETURN NEW; END IF;
 SELECT id INTO plan FROM public.panel_ref_monitor_planned_courses WHERE actual_course_id=NEW.course_id AND status='scheduled' FOR UPDATE;
 IF plan IS NULL THEN RETURN NEW; END IF;
 UPDATE public.panel_ref_monitor_planned_people SET status=CASE WHEN NEW.status='confirmed' THEN 'present' ELSE 'absent' END,
  seen_at=CASE WHEN public.panel_ref_monitor_course_account(NEW.registration)=NEW.response_by THEN coalesce(seen_at,NEW.response_at) ELSE seen_at END,seen_by=CASE WHEN public.panel_ref_monitor_course_account(NEW.registration)=NEW.response_by THEN coalesce(seen_by,NEW.response_by) ELSE seen_by END
 WHERE plan_id=plan AND registration=NEW.registration;
 IF NOT EXISTS(SELECT 1 FROM public.panel_ref_monitor_planned_people WHERE plan_id=plan AND status='scheduled') THEN
  UPDATE public.panel_ref_monitor_planned_courses SET status='closed',completed_at=clock_timestamp(),completed_by=NEW.response_by WHERE id=plan;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER panel_ref_monitor_plan_reply_sync AFTER UPDATE OF status ON public.panel_ref_monitor_course_people FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status) EXECUTE FUNCTION public.panel_ref_monitor_plan_reply_sync();
-- Block stale legacy screens from replacing a linked course or cancelling its already-started attendance.
CREATE FUNCTION public.panel_ref_monitor_plan_link_guard() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF OLD.actual_course_id IS NOT NULL AND (NEW.actual_course_id IS DISTINCT FROM OLD.actual_course_id OR NEW.status='cancelled') THEN
  RAISE EXCEPTION 'Programação já possui respostas de participação' USING ERRCODE='22023';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER panel_ref_monitor_plan_link_guard BEFORE UPDATE ON public.panel_ref_monitor_planned_courses FOR EACH ROW EXECUTE FUNCTION public.panel_ref_monitor_plan_link_guard();
CREATE FUNCTION public.panel_ref_monitor_plan_attendance_reply(target uuid,staff text,answer text,reason text DEFAULT NULL)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid(); c public.panel_ref_monitor_planned_courses%rowtype; person public.panel_ref_monitor_planned_people%rowtype; actual uuid; machines text[]; result text;
BEGIN
 IF actor IS NULL OR public.panel_ref_monitor_course_account(staff) IS DISTINCT FROM actor THEN RAISE EXCEPTION 'Somente o próprio colaborador pode confirmar' USING ERRCODE='42501'; END IF;
 IF answer IS NULL OR answer NOT IN ('confirmed','contested') OR length(coalesce(reason,''))>1000 OR (answer='contested' AND nullif(btrim(reason),'') IS NULL) THEN RAISE EXCEPTION 'Resposta inválida' USING ERRCODE='22023';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('refinaria:plan:'||target::text,0));
 SELECT * INTO c FROM public.panel_ref_monitor_planned_courses WHERE id=target;
 -- Lock a plan row only when creating its first course. Existing course replies lock participant first,
 -- then sync plan in trigger; avoid inverse lock order with direct course_reply.
 IF c.actual_course_id IS NULL AND c.status='scheduled' THEN SELECT * INTO c FROM public.panel_ref_monitor_planned_courses WHERE id=target FOR UPDATE; END IF;
 SELECT * INTO person FROM public.panel_ref_monitor_planned_people WHERE plan_id=target AND registration=staff;
 IF c.id IS NULL OR person.plan_id IS NULL OR c.leader_id=actor THEN RAISE EXCEPTION 'Participação indisponível' USING ERRCODE='42501'; END IF;
 IF c.status='cancelled' OR c.planned_at>now() THEN RAISE EXCEPTION 'Aguarde o horário do treinamento' USING ERRCODE='22023';END IF;
 actual:=c.actual_course_id;
 IF c.status='closed' THEN
   IF actual IS NULL OR NOT EXISTS(SELECT 1 FROM public.panel_ref_monitor_course_people WHERE course_id=actual AND registration=staff) THEN RAISE EXCEPTION 'Programação encerrada' USING ERRCODE='22023';END IF;
   RETURN public.panel_ref_monitor_course_reply(actual,staff,answer,reason);
 END IF;
 IF actual IS NULL THEN
   actual:=gen_random_uuid();
   INSERT INTO public.panel_ref_monitor_courses(id,title,shift,held_at,leader_id,leader_name,sent_at) VALUES(actual,c.title,c.shift,c.planned_at,c.leader_id,c.leader_name,c.created_at);
   INSERT INTO public.panel_ref_monitor_course_activities(course_id,activity) SELECT actual,a FROM unnest(c.activities) a;
   INSERT INTO public.panel_ref_monitor_course_people(course_id,registration,person_name,notified_at,notified_to,notice_seen_at,notice_seen_by)
    SELECT actual,registration,person_name,notified_at,notified_to,seen_at,seen_by FROM public.panel_ref_monitor_planned_people WHERE plan_id=target;
   SELECT l.machines INTO machines FROM public.panel_training_machine_links l WHERE l.sector='refinaria' AND l.kind='plan' AND l.record_key=target::text;
   INSERT INTO public.panel_training_machine_links(sector,kind,record_key,machines,updated_by) VALUES('refinaria','course',actual::text,coalesce(machines,'{}'),c.leader_id);
   UPDATE public.panel_ref_monitor_planned_courses SET actual_course_id=actual WHERE id=target;
 END IF;
 RETURN public.panel_ref_monitor_course_reply(actual,staff,answer,reason);
END $$;
REVOKE ALL ON FUNCTION public.panel_ref_monitor_plan_reply_sync(),public.panel_ref_monitor_plan_link_guard(),public.panel_ref_monitor_plan_attendance_reply(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_ref_monitor_plan_attendance_reply(uuid,text,text,text) TO authenticated;

-- Catalog assignments propagate to matching older records only if no session link exists. Nonempty explicit session mappings are preserved; old empty links inherit the exact catalogue mapping.
CREATE FUNCTION public.panel_training_template_propagate() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NEW.kind<>'template' OR cardinality(NEW.machines)=0 THEN RETURN NEW; END IF;
 IF NEW.sector='envase' THEN
 INSERT INTO public.panel_training_machine_links(sector,kind,record_key,machines,updated_by)
 SELECT NEW.sector,'course',c.id::text,NEW.machines,NEW.updated_by FROM public.panel_monitor_courses c
 WHERE public.panel_training_machine_key(c.title,coalesce((SELECT array_agg(a.activity ORDER BY a.activity) FROM public.panel_monitor_course_activities a WHERE a.course_id=c.id),'{}'))=NEW.record_key
 ON CONFLICT(sector,kind,record_key) DO UPDATE SET machines=excluded.machines,updated_by=excluded.updated_by,updated_at=clock_timestamp() WHERE cardinality(public.panel_training_machine_links.machines)=0;
 INSERT INTO public.panel_training_machine_links(sector,kind,record_key,machines,updated_by)
 SELECT NEW.sector,'plan',c.id::text,NEW.machines,NEW.updated_by FROM public.panel_monitor_planned_courses c WHERE public.panel_training_machine_key(c.title,c.activities)=NEW.record_key ON CONFLICT(sector,kind,record_key) DO UPDATE SET machines=excluded.machines,updated_by=excluded.updated_by,updated_at=clock_timestamp() WHERE cardinality(public.panel_training_machine_links.machines)=0;
 ELSE
 INSERT INTO public.panel_training_machine_links(sector,kind,record_key,machines,updated_by)
 SELECT NEW.sector,'course',c.id::text,NEW.machines,NEW.updated_by FROM public.panel_ref_monitor_courses c
 WHERE public.panel_training_machine_key(c.title,coalesce((SELECT array_agg(a.activity ORDER BY a.activity) FROM public.panel_ref_monitor_course_activities a WHERE a.course_id=c.id),'{}'))=NEW.record_key
 ON CONFLICT(sector,kind,record_key) DO UPDATE SET machines=excluded.machines,updated_by=excluded.updated_by,updated_at=clock_timestamp() WHERE cardinality(public.panel_training_machine_links.machines)=0;
 INSERT INTO public.panel_training_machine_links(sector,kind,record_key,machines,updated_by)
 SELECT NEW.sector,'plan',c.id::text,NEW.machines,NEW.updated_by FROM public.panel_ref_monitor_planned_courses c WHERE public.panel_training_machine_key(c.title,c.activities)=NEW.record_key ON CONFLICT(sector,kind,record_key) DO UPDATE SET machines=excluded.machines,updated_by=excluded.updated_by,updated_at=clock_timestamp() WHERE cardinality(public.panel_training_machine_links.machines)=0;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER panel_training_template_propagate AFTER INSERT OR UPDATE OF machines ON public.panel_training_machine_links FOR EACH ROW EXECUTE FUNCTION public.panel_training_template_propagate();
REVOKE ALL ON FUNCTION public.panel_training_template_propagate() FROM PUBLIC,anon,authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;