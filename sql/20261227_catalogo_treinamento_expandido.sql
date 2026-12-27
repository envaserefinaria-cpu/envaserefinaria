BEGIN;
CREATE TABLE public.panel_monitor_training_activity_catalog(id text PRIMARY KEY,area text NOT NULL CHECK(area IN ('limpa','seca','utilidades','geral')),label text NOT NULL);
ALTER TABLE public.panel_monitor_training_activity_catalog ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.panel_monitor_training_activity_catalog FROM PUBLIC,anon,authenticated;
INSERT INTO public.panel_monitor_training_activity_catalog SELECT id,area,label FROM public.panel_monitor_activities;
INSERT INTO public.panel_monitor_training_activity_catalog SELECT DISTINCT ON(v->>'id') v->>'id',v->>'area',v->>'label' FROM public.panel_checklist_versions t CROSS JOIN LATERAL jsonb_array_elements(t.items) v WHERE t.sector='envase' AND t.effective_day IS NOT NULL ORDER BY v->>'id',t.effective_day DESC,t.created_at DESC,t.id DESC ON CONFLICT(id) DO NOTHING;
CREATE FUNCTION public.panel_monitor_sync_training_activities() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$ BEGIN
 IF NEW.sector='envase' AND NEW.effective_day IS NOT NULL THEN INSERT INTO public.panel_monitor_training_activity_catalog SELECT v->>'id',v->>'area',v->>'label' FROM jsonb_array_elements(NEW.items) v ON CONFLICT(id) DO NOTHING;END IF;RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.panel_monitor_sync_training_activities() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER panel_monitor_sync_training_activities AFTER INSERT ON public.panel_checklist_versions FOR EACH ROW EXECUTE FUNCTION public.panel_monitor_sync_training_activities();
DO $fk$ DECLARE r record; c integer:=0; BEGIN
 FOR r IN SELECT conrelid::regclass tbl,conname FROM pg_constraint WHERE contype='f' AND confrelid='public.panel_monitor_activities'::regclass AND conrelid IN ('public.panel_monitor_training'::regclass,'public.panel_monitor_course_activities'::regclass) LOOP
 EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I',r.tbl,r.conname);c:=c+1;
 END LOOP;IF c<>2 THEN RAISE EXCEPTION 'Unexpected training foreign key count';END IF;
END $fk$;
ALTER TABLE public.panel_monitor_training ADD CONSTRAINT panel_monitor_training_activity_catalog_fkey FOREIGN KEY(activity) REFERENCES public.panel_monitor_training_activity_catalog(id);
ALTER TABLE public.panel_monitor_course_activities ADD CONSTRAINT panel_monitor_course_activity_catalog_fkey FOREIGN KEY(activity) REFERENCES public.panel_monitor_training_activity_catalog(id);
DO $upgrade$ DECLARE r record; d text; BEGIN
 FOR r IN SELECT p.oid FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.proname IN ('panel_monitor_course_create','panel_monitor_plan_create','panel_monitor_training_template_save','panel_monitor_course_list','panel_monitor_course_mine','panel_monitor_plan_list','panel_monitor_plan_mine','panel_monitor_training_history','panel_monitor_train_group','panel_monitor_train','panel_monitor_capacity_catalog') LOOP
 d:=replace(pg_get_functiondef(r.oid),'public.panel_monitor_activities','public.panel_monitor_training_activity_catalog');
 d:=regexp_replace(d,'area[[:space:]]+in[[:space:]]*\([[:space:]]*''limpa''[[:space:]]*,[[:space:]]*''seca''[[:space:]]*\)','area in (''limpa'',''seca'',''utilidades'',''geral'')','gi');EXECUTE d;
 END LOOP;
END $upgrade$;
CREATE FUNCTION public.panel_monitor_training_activity_list() RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$ BEGIN IF auth.uid() IS NULL OR NOT coalesce(public.panel_monitor_lead('A') OR public.panel_monitor_lead('B') OR public.panel_monitor_lead('C'),false) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501';END IF; RETURN coalesce((SELECT jsonb_agg(to_jsonb(a) ORDER BY a.area,a.label,a.id) FROM public.panel_monitor_training_activity_catalog a),'[]'::jsonb);END $$;
CREATE FUNCTION public.panel_ref_monitor_training_activity_list() RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$ BEGIN IF auth.uid() IS NULL OR NOT coalesce(public.panel_ref_monitor_lead('A') OR public.panel_ref_monitor_lead('B') OR public.panel_ref_monitor_lead('C'),false) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501';END IF; RETURN coalesce((SELECT jsonb_agg(to_jsonb(a) ORDER BY a.area,a.label,a.id) FROM public.panel_ref_monitor_activities a),'[]'::jsonb);END $$;
REVOKE ALL ON FUNCTION public.panel_monitor_training_activity_list(),public.panel_ref_monitor_training_activity_list() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_monitor_training_activity_list(),public.panel_ref_monitor_training_activity_list() TO authenticated;
NOTIFY pgrst,'reload schema';COMMIT;