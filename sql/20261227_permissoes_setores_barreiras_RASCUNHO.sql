-- FOUNDATION ONLY. Not safe standalone: scoped roles require full write-surface guards before deployment.
BEGIN;
CREATE TABLE public.panel_management_authority(
 user_id uuid PRIMARY KEY REFERENCES public.panel_profiles(user_id) ON DELETE CASCADE,
 scope text NOT NULL CHECK(scope IN ('sector','coordinator')),
 sector text CHECK(sector IN ('envase','refinaria')),
 CONSTRAINT authority_sector_scope CHECK((scope='sector' AND sector IS NOT NULL) OR (scope='coordinator' AND sector IS NULL)),
 assigned_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 assigned_by uuid
);
ALTER TABLE public.panel_management_authority ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.panel_management_authority FROM PUBLIC,anon,authenticated;
-- Owner explicitly identified both current approved management profiles as Envase. Abort if state changed.
DO $$ BEGIN
 IF (SELECT count(*) FROM public.panel_profiles WHERE approved AND role='management')<>2 OR
    (SELECT count(*) FROM public.panel_profiles WHERE approved AND role='management' AND sector IS NULL)<>2 THEN
 RAISE EXCEPTION 'Perfis de gestão mudaram desde a aprovação: confirme contas explicitamente'; END IF;
END $$;
INSERT INTO public.panel_management_authority(user_id,scope,sector)
SELECT user_id,'sector','envase' FROM public.panel_profiles WHERE approved AND role='management';
-- Explicit actor helper is internal-only, allows service-role activation guard to resolve actual caller.
CREATE FUNCTION public.panel_management_actor_scope(actor uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT coalesce((SELECT CASE WHEN p.role='management' THEN jsonb_build_object('role','management','scope',coalesce(a.scope,'unconfigured'),'sector',a.sector)
 ELSE jsonb_build_object('role',p.role,'sector',p.sector) END FROM public.panel_profiles p JOIN auth.users u ON u.id=p.user_id AND u.email_confirmed_at IS NOT NULL LEFT JOIN public.panel_management_authority a ON a.user_id=p.user_id WHERE p.user_id=actor AND p.approved),'{}'::jsonb)
$$;
CREATE FUNCTION public.panel_my_management_scope()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$ SELECT public.panel_management_actor_scope(auth.uid()) $$;
CREATE FUNCTION public.panel_management_actor_can_write(actor uuid,target_sector text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT coalesce(target_sector IN ('envase','refinaria') AND (s->>'role')='management' AND ((s->>'scope')='coordinator' OR ((s->>'scope')='sector' AND (s->>'sector')=target_sector)),false)
 FROM (SELECT public.panel_management_actor_scope(actor) s) x
$$;
-- Restrict *legacy management* authority only. Existing operator authorization not broadened.
CREATE FUNCTION public.panel_guard_scoped_management(actor uuid,target_sector text)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE s jsonb:=public.panel_management_actor_scope(actor);
BEGIN
 IF (s->>'role')='management' AND NOT public.panel_management_actor_can_write(actor,target_sector) THEN
  RAISE EXCEPTION 'Somente leitura neste setor' USING ERRCODE='42501';
 END IF;
END $$;
-- Defense-in-depth trigger for rows with explicit sector or sector-fixed legacy domain.
-- TG_ARGV[0] literal envase/refinaria, or field name 'sector'. Must not attach to personal actions on global rows.
CREATE FUNCTION public.panel_sector_mutation_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid();old_sector text;new_sector text;s jsonb;
BEGIN
 IF actor IS NULL THEN RETURN CASE WHEN TG_OP='DELETE' THEN OLD ELSE NEW END;END IF;
 s:=public.panel_management_actor_scope(actor);
 IF s->>'role'='management' THEN
  IF TG_OP<>'INSERT' THEN old_sector:=CASE WHEN TG_ARGV[0] IN ('envase','refinaria') THEN TG_ARGV[0] ELSE to_jsonb(OLD)->>TG_ARGV[0] END;PERFORM public.panel_guard_scoped_management(actor,old_sector);END IF;
  IF TG_OP<>'DELETE' THEN new_sector:=CASE WHEN TG_ARGV[0] IN ('envase','refinaria') THEN TG_ARGV[0] ELSE to_jsonb(NEW)->>TG_ARGV[0] END;PERFORM public.panel_guard_scoped_management(actor,new_sector);END IF;
 END IF;
 RETURN CASE WHEN TG_OP='DELETE' THEN OLD ELSE NEW END;
END $$;
REVOKE ALL ON FUNCTION public.panel_management_actor_scope(uuid),public.panel_management_actor_can_write(uuid,text),public.panel_guard_scoped_management(uuid,text),public.panel_sector_mutation_guard(),public.panel_my_management_scope() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_my_management_scope() TO authenticated;
-- Coverage triggers and explicit service-role / account guards must be added in the same eventual transaction.

-- All domain writes, including legacy SECURITY DEFINER RPCs, share these table barriers.
-- To combine: remove COMMIT from authority foundation and append this part in same transaction.
CREATE FUNCTION public.panel_scope_resolve_staff(reg text)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$ SELECT sector FROM public.panel_staff WHERE registration=reg $$;
CREATE FUNCTION public.panel_scope_resolve_profile(target uuid)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT CASE WHEN p.role='management' THEN a.sector ELSE p.sector END FROM public.panel_profiles p LEFT JOIN public.panel_management_authority a ON a.user_id=p.user_id WHERE p.user_id=target
$$;
CREATE FUNCTION public.panel_related_sector(target_table text,row_data jsonb)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE result text;
BEGIN
 IF target_table IN ('panel_checklist_decisions','panel_checklist_review_flags','panel_checklist_stage_records') THEN
  SELECT sector INTO result FROM public.panel_checklist_runs WHERE id::text=row_data->>'run_id';
 ELSIF target_table IN ('panel_vacation_baseline','panel_vacation_periods') THEN
  result:=public.panel_scope_resolve_staff(row_data->>'registration');
 ELSIF target_table='panel_notices' THEN
  result:=row_data->>'sector';
  IF row_data->>'operation_dispatch_id' IS NOT NULL THEN SELECT sector INTO result FROM public.panel_operation_dispatches WHERE id::text=row_data->>'operation_dispatch_id';END IF;
  IF result IS NULL THEN result:=public.panel_scope_resolve_profile((row_data->>'recipient_id')::uuid);END IF;
 ELSE RAISE EXCEPTION 'Unclassified protected table';END IF;
 RETURN result;
END $$;
CREATE FUNCTION public.panel_related_mutation_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid();s jsonb;
BEGIN
 IF actor IS NULL THEN RETURN CASE WHEN TG_OP='DELETE' THEN OLD ELSE NEW END;END IF;
 s:=public.panel_management_actor_scope(actor);
 IF s->>'role'='management' THEN
  -- Receipt marking is personal, not editing another sector. Permit only read_at change to own notice.
  IF TG_TABLE_NAME='panel_notices' AND TG_OP='UPDATE' THEN
   IF (to_jsonb(OLD)->>'recipient_id')=actor::text AND (to_jsonb(NEW)-'read_at')=(to_jsonb(OLD)-'read_at') THEN RETURN NEW;END IF;
  END IF;
  IF TG_OP<>'INSERT' THEN
   IF TG_OP='DELETE' AND TG_TABLE_NAME<>'panel_notices' AND pg_trigger_depth()>1 AND public.panel_related_sector(TG_TABLE_NAME,to_jsonb(OLD)) IS NULL THEN RETURN OLD; END IF;
   PERFORM public.panel_guard_scoped_management(actor,public.panel_related_sector(TG_TABLE_NAME,to_jsonb(OLD)));
  END IF;
  IF TG_OP<>'DELETE' THEN PERFORM public.panel_guard_scoped_management(actor,public.panel_related_sector(TG_TABLE_NAME,to_jsonb(NEW)));END IF;
 END IF;
 RETURN CASE WHEN TG_OP='DELETE' THEN OLD ELSE NEW END;
END $$;
CREATE FUNCTION public.panel_profile_mutation_guard()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid();s jsonb;oldscope text;newscope text;
BEGIN
 IF actor IS NULL THEN RETURN CASE WHEN TG_OP='DELETE' THEN OLD ELSE NEW END;END IF;
 s:=public.panel_management_actor_scope(actor);
 IF s->>'role'='management' AND s->>'scope' IS DISTINCT FROM 'coordinator' THEN
  IF TG_OP<>'INSERT' THEN
   oldscope:=CASE WHEN OLD.role='management' THEN public.panel_scope_resolve_profile(OLD.user_id) ELSE OLD.sector END;
   PERFORM public.panel_guard_scoped_management(actor,oldscope);
   -- Existing managers' access/scope is not modifiable by peers; coordinator or explicit administrative action only.
   IF OLD.role='management' THEN RAISE EXCEPTION 'Apenas coordenação pode alterar contas da Gestão' USING ERRCODE='42501';END IF;
  END IF;
  IF TG_OP<>'DELETE' THEN
   newscope:=CASE WHEN NEW.role='management' THEN (SELECT a.sector FROM public.panel_management_authority a WHERE a.user_id=NEW.user_id AND a.scope='sector') ELSE NEW.sector END;
   PERFORM public.panel_guard_scoped_management(actor,newscope);
  END IF;
 END IF;
 RETURN CASE WHEN TG_OP='DELETE' THEN OLD ELSE NEW END;
END $$;
REVOKE ALL ON FUNCTION public.panel_scope_resolve_staff(text),public.panel_scope_resolve_profile(uuid),public.panel_related_sector(text,jsonb),public.panel_related_mutation_guard(),public.panel_profile_mutation_guard() FROM PUBLIC,anon,authenticated;
DO $$
DECLARE r record;t text;s text;
BEGIN
 FOR r IN SELECT tablename FROM pg_tables WHERE schemaname='public' AND (tablename LIKE 'panel_monitor_%' OR tablename LIKE 'panel_ref_monitor_%' OR tablename IN ('panel_performance_evaluations','panel_ref_performance_evaluations')) LOOP
  s:=CASE WHEN r.tablename LIKE 'panel_ref_%' THEN 'refinaria' ELSE 'envase' END;
  EXECUTE format('CREATE TRIGGER panel_scoped_management_guard BEFORE INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.panel_sector_mutation_guard(%L)',r.tablename,s);
 END LOOP;
 FOREACH t IN ARRAY ARRAY['panel_bank_requests','panel_checklist_runs','panel_checklist_versions','panel_leadership_posts','panel_operation_dispatches','panel_operation_notice_audit','panel_reached_goals','panel_records','panel_roster_slots','panel_schedule_drafts','panel_schedule_public','panel_staff','panel_team_assignments','panel_training_machine_links','panel_training_machines'] LOOP
  IF NOT EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name=t AND column_name='sector') THEN RAISE EXCEPTION 'Missing sector column: %',t;END IF;
  EXECUTE format('CREATE TRIGGER panel_scoped_management_guard BEFORE INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.panel_sector_mutation_guard(%L)',t,'sector');
 END LOOP;
 IF EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='panel_training_plan_edits' AND column_name='sector') THEN
  CREATE TRIGGER panel_scoped_management_guard BEFORE INSERT OR UPDATE OR DELETE ON public.panel_training_plan_edits FOR EACH ROW EXECUTE FUNCTION public.panel_sector_mutation_guard('sector');
 END IF;
 FOREACH t IN ARRAY ARRAY['panel_checklist_decisions','panel_checklist_review_flags','panel_checklist_stage_records','panel_vacation_baseline','panel_vacation_periods','panel_notices'] LOOP
  EXECUTE format('CREATE TRIGGER panel_scoped_management_guard BEFORE INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.panel_related_mutation_guard()',t);
 END LOOP;
 CREATE TRIGGER panel_scoped_management_guard BEFORE INSERT OR UPDATE OR DELETE ON public.panel_profiles FOR EACH ROW EXECUTE FUNCTION public.panel_profile_mutation_guard();
END $$;

CREATE FUNCTION public.panel_scope_rls_write(target_sector text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT CASE WHEN s->>'role'='management' THEN public.panel_management_actor_can_write(auth.uid(),target_sector) ELSE true END FROM(SELECT public.panel_management_actor_scope(auth.uid()) s)x
$$;
REVOKE ALL ON FUNCTION public.panel_scope_rls_write(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_scope_rls_write(text) TO authenticated;
DO $$DECLARE t text;
BEGIN
 FOREACH t IN ARRAY ARRAY['panel_records','panel_staff','panel_schedule_drafts','panel_schedule_public'] LOOP
 EXECUTE format('CREATE POLICY scoped_management_insert_guard ON public.%I AS RESTRICTIVE FOR INSERT TO authenticated WITH CHECK(public.panel_scope_rls_write(sector))',t);
 EXECUTE format('CREATE POLICY scoped_management_update_guard ON public.%I AS RESTRICTIVE FOR UPDATE TO authenticated USING(public.panel_scope_rls_write(sector)) WITH CHECK(public.panel_scope_rls_write(sector))',t);
 EXECUTE format('CREATE POLICY scoped_management_delete_guard ON public.%I AS RESTRICTIVE FOR DELETE TO authenticated USING(public.panel_scope_rls_write(sector))',t);
 END LOOP;
END $$;

-- Pendente: service-role and account-management guards, exact schema verification, full UI. NEVER apply incomplete.
COMMIT;