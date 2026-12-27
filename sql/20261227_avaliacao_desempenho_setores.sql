BEGIN;
CREATE FUNCTION public.panel_config_performance_points(target_sector text,target_month date,target_staff text)
RETURNS numeric LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE p public.panel_staff%rowtype; old jsonb:='{"checks":[]}'::jsonb; hr jsonb:='[]'::jsonb; cfg jsonb:='[]'::jsonb; result numeric;
BEGIN
 SELECT * INTO p FROM public.panel_staff WHERE registration=target_staff AND sector=target_sector;
 IF auth.uid() IS NULL OR p.registration IS NULL OR target_sector NOT IN ('envase','refinaria') OR NOT coalesce(CASE WHEN target_sector='envase' THEN public.panel_monitor_lead(p.shift) ELSE public.panel_ref_monitor_lead(p.shift) END,false) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501';END IF;
 IF p.shift NOT IN ('A','B','C') THEN RETURN NULL;END IF;
 IF target_sector='envase' THEN
  old:=public.panel_monitor_month(target_month);
  SELECT coalesce(jsonb_agg(to_jsonb(h)),'[]') INTO hr FROM public.panel_monitor_hour_review_month(target_month) h;
 END IF;
 cfg:=public.panel_checklist_config_month(target_sector,target_month);
 IF p.position ilike '%operador 2%' THEN
  WITH reports AS (
   SELECT c FROM jsonb_array_elements(old->'checks') c WHERE c->>'voidedAt' IS NULL
   UNION ALL SELECT c FROM jsonb_array_elements(cfg) c WHERE c->>'voidedAt' IS NULL AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(old->'checks') l WHERE l->>'voidedAt' IS NULL AND l->>'day'=c->>'day' AND l->>'shift'=c->>'shift')
  ) SELECT CASE WHEN count(*)>0 THEN round(10.0*count(*) FILTER(WHERE flag='true'::jsonb)/count(*),4) END INTO result FROM reports cross join lateral jsonb_each(CASE WHEN jsonb_typeof(c->'review')='object' THEN c->'review' ELSE '{}'::jsonb END) a(key,flag) WHERE c->>'inspectorId'=p.user_id::text AND c->>'inspectorAbsence' IS NULL AND a.key IN ('timing','quality','followup') AND jsonb_typeof(flag)='boolean';
 ELSE
  WITH legacy AS (
   SELECT c->>'day' dy,(a->>'value')::int=1 ok FROM jsonb_array_elements(old->'checks') c CROSS JOIN LATERAL (values('limpa',c->'cleanTeam',c->>'cleanId'),('seca',c->'dryTeam',c->>'dryId')) t(area,team,legacy) CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(c->'answers')='array' THEN c->'answers' ELSE '[]'::jsonb END) a WHERE c->>'voidedAt' IS NULL AND NOT coalesce((c->'absence') ? p.registration,false) AND a->>'area'=t.area AND ((jsonb_typeof(t.team)='array' AND EXISTS(SELECT 1 FROM jsonb_array_elements(t.team) member WHERE member->>'id'=p.registration) AND ((a->>'value')::int=1 OR a->>'responsibleId'=p.registration)) OR (jsonb_typeof(t.team) IS DISTINCT FROM 'array' AND t.legacy=p.registration))
   UNION ALL SELECT h->>'day',false FROM jsonb_array_elements(hr) h WHERE h->>'owner_id'=p.registration AND h->>'decision'='apply' AND h->>'absence' IS NULL
  ), configured AS (
   SELECT c->>'day' dy,a->>'status' IN ('OK','Meta atingida') ok FROM jsonb_array_elements(cfg) c CROSS JOIN LATERAL jsonb_array_elements(c->'rows') a WHERE c->>'voidedAt' IS NULL AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(old->'checks') l WHERE l->>'voidedAt' IS NULL AND l->>'day'=c->>'day' AND l->>'shift'=c->>'shift') AND EXISTS(SELECT 1 FROM jsonb_array_elements(a->'crew') m WHERE m->>'id'=p.registration) AND NOT coalesce((a->'absence') ? p.registration,false) AND (a->>'status' IN ('OK','Meta atingida') OR (a->>'status' IN ('Não OK','Abaixo da meta') AND a->>'responsibleId'=p.registration AND a->>'decision'='apply'))
  ), days AS (SELECT dy,bool_and(ok) ok FROM (SELECT * FROM legacy UNION ALL SELECT * FROM configured) x GROUP BY dy)
  SELECT CASE WHEN count(*)>0 THEN round(10.0*count(*) FILTER(WHERE ok)/count(*),4) END INTO result FROM days;
 END IF; RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.panel_config_performance_points(text,date,text) FROM PUBLIC,anon,authenticated;
DO $score$ DECLARE f oid; d text; i int; j int; BEGIN
 SELECT p.oid INTO STRICT f FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.proname='panel_performance_save';
 d:=pg_get_functiondef(f);i:=strpos(d,'mon:=public.panel_monitor_month(target_month);');j:=strpos(d,'insert into public.panel_performance_evaluations');
 IF i<=0 OR j<=i THEN RAISE EXCEPTION 'Performance source mismatch';END IF;
 d:=left(d,i-1)||'e_points:=public.panel_config_performance_points(''envase'',target_month,target_registration); '||substr(d,j);EXECUTE d;
END $score$;
CREATE TABLE public.panel_ref_performance_evaluations (LIKE public.panel_performance_evaluations INCLUDING ALL);
ALTER TABLE public.panel_ref_performance_evaluations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.panel_ref_performance_evaluations FROM PUBLIC,anon,authenticated;
DO $ref$ DECLARE n text; f oid; d text; args text; BEGIN
 FOREACH n IN ARRAY ARRAY['own','roster','save'] LOOP
 SELECT p.oid,pg_get_function_identity_arguments(p.oid) INTO STRICT f,args FROM pg_proc p JOIN pg_namespace ns ON ns.oid=p.pronamespace WHERE ns.nspname='public' AND p.proname='panel_performance_'||n;
 d:=replace(replace(replace(pg_get_functiondef(f),'panel_performance_','panel_ref_performance_'),'panel_monitor_','panel_ref_monitor_'),''''||'envase'||'''',''''||'refinaria'||''''); EXECUTE d;
 EXECUTE format('REVOKE ALL ON FUNCTION public.%I(%s) FROM PUBLIC,anon,authenticated','panel_ref_performance_'||n,args);
 EXECUTE format('GRANT EXECUTE ON FUNCTION public.%I(%s) TO authenticated','panel_ref_performance_'||n,args);
 END LOOP;
END $ref$;
NOTIFY pgrst,'reload schema';COMMIT;