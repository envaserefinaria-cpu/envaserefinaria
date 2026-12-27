BEGIN;
CREATE VIEW public.panel_ref_monitor_activities AS
SELECT DISTINCT ON(v->>'id') v->>'id' id,v->>'label' label,v->>'area' area
FROM public.panel_checklist_versions t CROSS JOIN LATERAL jsonb_array_elements(t.items) v
WHERE t.sector='refinaria' AND t.effective_day IS NOT NULL ORDER BY v->>'id',t.effective_day DESC,t.created_at DESC,t.id DESC;
REVOKE ALL ON public.panel_ref_monitor_activities FROM PUBLIC,anon,authenticated;
DO $clone$ DECLARE n text; BEGIN FOREACH n IN ARRAY ARRAY['training','courses','course_activities','course_people','training_templates','planned_courses','planned_people','training_notice_links','capacity_events','checklist_delegates'] LOOP
 EXECUTE format('CREATE TABLE public.%I (LIKE public.%I INCLUDING ALL)','panel_ref_monitor_'||n,'panel_monitor_'||n);
 EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY','panel_ref_monitor_'||n);
 EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC,anon,authenticated','panel_ref_monitor_'||n);
END LOOP; END $clone$;
ALTER TABLE public.panel_ref_monitor_training ADD FOREIGN KEY(registration) REFERENCES public.panel_staff(registration);
ALTER TABLE public.panel_ref_monitor_course_activities ADD FOREIGN KEY(course_id) REFERENCES public.panel_ref_monitor_courses(id);
ALTER TABLE public.panel_ref_monitor_course_people ADD FOREIGN KEY(course_id) REFERENCES public.panel_ref_monitor_courses(id),ADD FOREIGN KEY(registration) REFERENCES public.panel_staff(registration);
ALTER TABLE public.panel_ref_monitor_planned_courses ADD FOREIGN KEY(actual_course_id) REFERENCES public.panel_ref_monitor_courses(id);
ALTER TABLE public.panel_ref_monitor_planned_people ADD FOREIGN KEY(plan_id) REFERENCES public.panel_ref_monitor_planned_courses(id),ADD FOREIGN KEY(registration) REFERENCES public.panel_staff(registration);
ALTER TABLE public.panel_ref_monitor_training_notice_links ADD FOREIGN KEY(course_id) REFERENCES public.panel_ref_monitor_courses(id),ADD FOREIGN KEY(plan_id) REFERENCES public.panel_ref_monitor_planned_courses(id),ADD FOREIGN KEY(registration) REFERENCES public.panel_staff(registration);
ALTER TABLE public.panel_ref_monitor_capacity_events ADD FOREIGN KEY(registration) REFERENCES public.panel_staff(registration);
DO $func$ DECLARE n text; f oid; def text; args text; public_calls text[]:=ARRAY['roster','training_history','training_catalog','training_template_save','course_create','course_list','course_mine','course_notice','course_reply','plan_notice','plan_create','plan_complete','plan_cancel','training_ack','plan_list','plan_mine','capacity_data','capacity_write','capacity_history']; BEGIN
FOREACH n IN ARRAY ARRAY['lead','inspector','roster','schedule_absence','course_account','training_notice_read','course_seen_on_reply','course_notice','training_catalog','training_template_save','plan_notice','course_create','plan_create','plan_complete','plan_cancel','training_ack','plan_list','plan_mine','course_list','course_mine','course_reply','training_history','capacity_catalog','capacity_data','capacity_write','capacity_history'] LOOP
 SELECT p.oid,pg_get_function_identity_arguments(p.oid) INTO STRICT f,args FROM pg_proc p JOIN pg_namespace ns ON ns.oid=p.pronamespace WHERE ns.nspname='public' AND p.proname='panel_monitor_'||n;
 def:=replace(replace(pg_get_functiondef(f),'panel_monitor_','panel_ref_monitor_'),''''||'envase'||'''',''''||'refinaria'||'''');
 def:=regexp_replace(def,'area[[:space:]]+in[[:space:]]*\([[:space:]]*''limpa''[[:space:]]*,[[:space:]]*''seca''[[:space:]]*\)','area in (''limpa'',''seca'',''utilidades'',''geral'')','gi');
 EXECUTE def;
 EXECUTE format('REVOKE ALL ON FUNCTION public.%I(%s) FROM PUBLIC,anon,authenticated','panel_ref_monitor_'||n,args);
 IF n=ANY(public_calls) THEN EXECUTE format('GRANT EXECUTE ON FUNCTION public.%I(%s) TO authenticated','panel_ref_monitor_'||n,args);END IF;
END LOOP; END $func$;
CREATE TRIGGER panel_ref_monitor_training_notice_read AFTER UPDATE OF read_at ON public.panel_notices FOR EACH ROW EXECUTE FUNCTION public.panel_ref_monitor_training_notice_read();
CREATE TRIGGER panel_ref_monitor_course_seen_on_reply BEFORE UPDATE OF response_at ON public.panel_ref_monitor_course_people FOR EACH ROW EXECUTE FUNCTION public.panel_ref_monitor_course_seen_on_reply();
DO $fix$ DECLARE f oid; d text; changed text; BEGIN
 SELECT p.oid INTO STRICT f FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.proname='panel_checklist_config_month';
 d:=pg_get_functiondef(f);
 changed:=replace(d,'EXISTS(SELECT 1 FROM public.panel_monitor_training t WHERE t.registration=x->>''responsibleId'' AND t.activity=x->>''activity'' AND t.completed_at<=(x->>''inspectionAt'')::timestamptz)','(CASE WHEN r.sector=''envase'' THEN EXISTS(SELECT 1 FROM public.panel_monitor_training t WHERE t.registration=x->>''responsibleId'' AND t.activity=x->>''activity'' AND t.completed_at<=(x->>''inspectionAt'')::timestamptz) ELSE EXISTS(SELECT 1 FROM public.panel_ref_monitor_training t WHERE t.registration=x->>''responsibleId'' AND t.activity=x->>''activity'' AND t.completed_at<=(x->>''inspectionAt'')::timestamptz) END)');
 IF changed=d THEN RAISE EXCEPTION 'Checklist training expression mismatch';END IF;EXECUTE changed;
END $fix$;
NOTIFY pgrst,'reload schema';COMMIT;