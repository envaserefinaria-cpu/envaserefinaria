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
-- Owner explicitly approved both existing management accounts as Envase. Deployment administrator
-- must provide verified UUIDs privately, e.g. SELECT set_config('coamo.authority_envase_ids','{uuid1,uuid2}',true);
DO $$
DECLARE ids uuid[]:=nullif(current_setting('coamo.authority_envase_ids',true),'')::uuid[];
BEGIN
 IF coalesce(cardinality(ids),0)<>2 OR (SELECT count(DISTINCT x) FROM unnest(ids) x)<>2 OR
    (SELECT count(*) FROM public.panel_profiles WHERE approved AND role='management')<>2 OR
    (SELECT count(*) FROM public.panel_profiles WHERE approved AND role='management' AND sector IS NULL AND user_id=ANY(ids))<>2 THEN
  RAISE EXCEPTION 'Informe os dois UUIDs aprovados e verifique os perfis antes de migrar';
 END IF;
 INSERT INTO public.panel_management_authority(user_id,scope,sector) SELECT unnest(ids),'sector','envase';
END $$;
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
  -- Own notice receipt is a personal acknowledgement, not cross-sector management editing.
  IF TG_OP='UPDATE' AND TG_TABLE_NAME IN ('panel_monitor_course_people','panel_ref_monitor_course_people','panel_monitor_planned_people','panel_ref_monitor_planned_people') THEN
   IF TG_ARGV[0]='envase' THEN
    IF public.panel_monitor_course_account(to_jsonb(OLD)->>'registration')=actor AND (to_jsonb(OLD)-ARRAY['notice_seen_at','notice_seen_by','seen_at','seen_by'])=(to_jsonb(NEW)-ARRAY['notice_seen_at','notice_seen_by','seen_at','seen_by']) THEN RETURN NEW;END IF;
   ELSE
    IF public.panel_ref_monitor_course_account(to_jsonb(OLD)->>'registration')=actor AND (to_jsonb(OLD)-ARRAY['notice_seen_at','notice_seen_by','seen_at','seen_by'])=(to_jsonb(NEW)-ARRAY['notice_seen_at','notice_seen_by','seen_at','seen_by']) THEN RETURN NEW;END IF;
   END IF;
  END IF;
  IF TG_OP<>'INSERT' THEN old_sector:=CASE WHEN TG_ARGV[0] IN ('envase','refinaria') THEN TG_ARGV[0] ELSE to_jsonb(OLD)->>TG_ARGV[0] END;PERFORM public.panel_guard_scoped_management(actor,old_sector);END IF;
  IF TG_OP<>'DELETE' THEN new_sector:=CASE WHEN TG_ARGV[0] IN ('envase','refinaria') THEN TG_ARGV[0] ELSE to_jsonb(NEW)->>TG_ARGV[0] END;
   IF NOT(TG_TABLE_NAME='panel_staff' AND TG_OP='UPDATE' AND new_sector IS NULL AND to_jsonb(NEW)->>'shift' IS NULL AND old_sector IS NOT NULL) THEN PERFORM public.panel_guard_scoped_management(actor,new_sector);END IF;
  END IF;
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
 FOREACH t IN ARRAY ARRAY['panel_bank_requests','panel_checklist_runs','panel_checklist_versions','panel_leadership_posts','panel_operation_dispatches','panel_operation_notice_audit','panel_reached_goals','panel_records','panel_roster_slots','panel_schedule_drafts','panel_schedule_public','panel_staff','panel_team_assignments','panel_training_machine_links','panel_training_machines','panel_training_plan_edits'] LOOP
  IF NOT EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name=t AND column_name='sector') THEN RAISE EXCEPTION 'Missing sector column: %',t;END IF;
  EXECUTE format('CREATE TRIGGER panel_scoped_management_guard BEFORE INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.panel_sector_mutation_guard(%L)',t,'sector');
 END LOOP;
 IF EXISTS(SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='panel_vacation_changes' AND column_name='sector') THEN
  CREATE TRIGGER panel_scoped_management_guard BEFORE INSERT OR UPDATE OR DELETE ON public.panel_vacation_changes FOR EACH ROW EXECUTE FUNCTION public.panel_sector_mutation_guard('sector');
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

-- Access wrappers (requires foundation and barriers in same transaction).
-- Legacy account RPCs are kept for internal use only; API callers use scoped routes.
CREATE FUNCTION public.panel_manage_scoped_sector_list(target_sector text)
RETURNS TABLE(user_id uuid,email text,name text,role text,sector text,approved boolean,confirmed boolean,scope text,profile_exists boolean,verified_staff_sector text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE me jsonb:=public.panel_management_actor_scope(auth.uid());
BEGIN
 IF me->>'role' IS DISTINCT FROM 'management' OR target_sector NOT IN ('envase','refinaria') THEN RAISE EXCEPTION 'Gestão necessária' USING ERRCODE='42501';END IF;
 RETURN QUERY SELECT a.user_id,a.email,a.name,CASE WHEN p.user_id IS NULL THEN 'operator' ELSE a.role END,
 CASE WHEN p.user_id IS NULL THEN coalesce(staff.sector,a.sector) WHEN a.role='management' THEN x.sector ELSE a.sector END,
 a.approved,a.confirmed,x.scope,p.user_id IS NOT NULL,staff.sector
 FROM public.panel_manage_list() a
 LEFT JOIN public.panel_profiles p ON p.user_id=a.user_id
 LEFT JOIN public.panel_management_authority x ON x.user_id=a.user_id
 LEFT JOIN LATERAL (SELECT CASE WHEN count(*)=1 THEN min(s.sector) END AS sector FROM public.panel_staff s WHERE s.user_id=a.user_id) staff ON true
 WHERE (p.user_id IS NULL AND (staff.sector=target_sector OR (staff.sector IS NULL AND (a.sector=target_sector OR me->>'scope'='coordinator'))))
 OR (p.user_id IS NOT NULL AND ((a.role<>'management' AND p.sector=target_sector) OR x.scope='coordinator' OR x.sector=target_sector OR (a.role='management' AND x.user_id IS NULL AND me->>'scope'='coordinator')));
END $$;
CREATE FUNCTION public.panel_manage_scoped_access(target_user uuid,operation text,operator_sector text DEFAULT NULL,management_scope text DEFAULT NULL)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE me jsonb:=public.panel_management_actor_scope(auth.uid());target public.panel_profiles%rowtype;prior_sector text;chosen_sector text;verified_sector text;target_email text;target_confirmed timestamptz;actor uuid:=auth.uid();
BEGIN
 IF me->>'role' IS DISTINCT FROM 'management' OR me->>'scope' NOT IN ('sector','coordinator') OR target_user IS NULL OR target_user=actor THEN RAISE EXCEPTION 'Gestão autorizada necessária' USING ERRCODE='42501';END IF;
 IF operation NOT IN ('operator','management','revoke','delete') OR operation IS NULL THEN RAISE EXCEPTION 'Operação inválida' USING ERRCODE='22023';END IF;
 SELECT * INTO target FROM public.panel_profiles WHERE user_id=target_user FOR UPDATE;
 IF target.user_id IS NULL THEN
  -- A signup request is not proof of sector/role. Permit a first approval only as operator.
  IF operation<>'operator' THEN RAISE EXCEPTION 'Primeiro libere a conta como operador e, depois, configure a Gestão explicitamente' USING ERRCODE='42501';END IF;
  SELECT u.email,u.email_confirmed_at INTO target_email,target_confirmed FROM auth.users u WHERE id=target_user FOR UPDATE;
  IF target_confirmed IS NULL OR target_email IS NULL OR lower(target_email)!~'^[^@[:space:]]+@coamo[.]com[.]br$' THEN RAISE EXCEPTION 'Conta corporativa confirmada necessária' USING ERRCODE='42501';END IF;
  IF NOT public.panel_management_actor_can_write(actor,operator_sector) THEN RAISE EXCEPTION 'Setor fora da sua permissão' USING ERRCODE='42501';END IF;
  IF me->>'scope'='sector' THEN
   PERFORM 1 FROM public.panel_staff WHERE user_id=target_user FOR UPDATE;
   SELECT CASE WHEN count(*)=1 THEN min(s.sector) END INTO verified_sector FROM public.panel_staff s WHERE s.user_id=target_user;
   IF verified_sector IS DISTINCT FROM operator_sector THEN RAISE EXCEPTION 'Vincule primeiro a conta ao cadastro confirmado da sua equipe' USING ERRCODE='42501';END IF;
  END IF;
  PERFORM public.panel_manage_access(target_user,'operator',operator_sector);
  RETURN true;
 END IF;
 prior_sector:=public.panel_scope_resolve_profile(target_user);
 IF me->>'scope'='sector' THEN
  IF target.role='management' OR NOT public.panel_management_actor_can_write(actor,prior_sector) THEN RAISE EXCEPTION 'Conta fora da sua permissão de gestão' USING ERRCODE='42501';END IF;
 END IF;
 IF operation='operator' THEN
  IF NOT public.panel_management_actor_can_write(actor,operator_sector) THEN RAISE EXCEPTION 'Setor fora da sua permissão' USING ERRCODE='42501';END IF;
  PERFORM public.panel_manage_access(target_user,'operator',operator_sector);
  DELETE FROM public.panel_management_authority WHERE user_id=target_user;
 ELSIF operation='management' THEN
  IF management_scope NOT IN ('sector','coordinator') OR management_scope IS NULL THEN RAISE EXCEPTION 'Escolha o escopo da Gestão' USING ERRCODE='22023';END IF;
  IF management_scope='coordinator' THEN
   IF me->>'scope'<>'coordinator' THEN RAISE EXCEPTION 'Apenas Coordenação pode atribuir Coordenação' USING ERRCODE='42501';END IF;chosen_sector:=NULL;
  ELSE
   IF NOT public.panel_management_actor_can_write(actor,operator_sector) THEN RAISE EXCEPTION 'Setor fora da sua permissão' USING ERRCODE='42501';END IF;chosen_sector:=operator_sector;
  END IF;
  INSERT INTO public.panel_management_authority(user_id,scope,sector,assigned_by) VALUES(target_user,management_scope,chosen_sector,actor)
   ON CONFLICT(user_id) DO UPDATE SET scope=excluded.scope,sector=excluded.sector,assigned_by=excluded.assigned_by,assigned_at=clock_timestamp();
  PERFORM public.panel_manage_access(target_user,'management',NULL);
 ELSIF operation='revoke' THEN PERFORM public.panel_manage_access(target_user,'revoke',NULL);
 ELSE PERFORM public.panel_delete_collaborator(target_user);
 END IF;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.panel_manage_scoped_sector_list(text),public.panel_manage_scoped_access(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_manage_scoped_sector_list(text),public.panel_manage_scoped_access(uuid,text,text,text) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.panel_manage_access(uuid,text,text),public.panel_delete_collaborator(uuid) FROM PUBLIC,anon,authenticated;

-- Service-role handlers: verify acting manager against locked employee record before returning
-- an auth account candidate or mutating credentials. Protect both endpoints.
ALTER FUNCTION public.panel_staff_login_target(uuid,text,text,uuid) RENAME TO panel_staff_login_target_unscoped_internal;
REVOKE ALL ON FUNCTION public.panel_staff_login_target_unscoped_internal(uuid,text,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION public.panel_staff_login_target(manager_id uuid,employee_registration text,corporate_email text,attach_user uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE target_sector text;
BEGIN
 SELECT s.sector INTO target_sector FROM public.panel_staff s WHERE s.registration=employee_registration FOR UPDATE;
 IF NOT public.panel_management_actor_can_write(manager_id,target_sector) THEN RAISE EXCEPTION 'Setor fora da sua permissão de gestão' USING ERRCODE='42501';END IF;
 RETURN public.panel_staff_login_target_unscoped_internal(manager_id,employee_registration,corporate_email,attach_user);
END $$;
REVOKE ALL ON FUNCTION public.panel_staff_login_target(uuid,text,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.panel_staff_login_target(uuid,text,text,uuid) TO service_role;
ALTER FUNCTION public.panel_staff_activation_target(uuid,text,text,uuid) RENAME TO panel_staff_activation_target_unscoped_internal;
REVOKE ALL ON FUNCTION public.panel_staff_activation_target_unscoped_internal(uuid,text,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION public.panel_staff_activation_target(manager_id uuid,employee_registration text,corporate_email text,attach_user uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE target_sector text;
BEGIN
 SELECT s.sector INTO target_sector FROM public.panel_staff s WHERE s.registration=employee_registration FOR UPDATE;
 IF NOT public.panel_management_actor_can_write(manager_id,target_sector) THEN RAISE EXCEPTION 'Setor fora da sua permissão de gestão' USING ERRCODE='42501';END IF;
 RETURN public.panel_staff_activation_target_unscoped_internal(manager_id,employee_registration,corporate_email,attach_user);
END $$;
REVOKE ALL ON FUNCTION public.panel_staff_activation_target(uuid,text,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.panel_staff_activation_target(uuid,text,text,uuid) TO service_role;
-- A roster title must not manufacture global authority. Coordinator slot may be set only by real coordinator
-- and only to a profile with explicit coordinator authority (or removed by coordinator).
ALTER FUNCTION public.panel_roster_assign(text,text,text) RENAME TO panel_roster_assign_unscoped_internal;
REVOKE ALL ON FUNCTION public.panel_roster_assign_unscoped_internal(text,text,text) FROM PUBLIC,anon,authenticated;
CREATE FUNCTION public.panel_roster_assign(target_sector text,target_slot text,employee_registration text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM public.panel_guard_scoped_management(auth.uid(),target_sector);
 IF target_slot='coordinator' THEN
  IF public.panel_management_actor_scope(auth.uid())->>'scope' IS DISTINCT FROM 'coordinator' THEN RAISE EXCEPTION 'Somente Coordenação pode definir este vínculo' USING ERRCODE='42501';END IF;
  IF employee_registration IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.panel_staff s JOIN public.panel_management_authority a ON a.user_id=s.user_id AND a.scope='coordinator' WHERE s.registration=employee_registration) THEN
   RAISE EXCEPTION 'A conta precisa de autoridade de Coordenação explícita' USING ERRCODE='42501';
  END IF;
 END IF;
 RETURN public.panel_roster_assign_unscoped_internal(target_sector,target_slot,employee_registration);
END $$;
REVOKE ALL ON FUNCTION public.panel_roster_assign(text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_roster_assign(text,text,text) TO authenticated;

-- Explicit entry-point prechecks for operations with direct target sector or fixed legacy namespace.
-- Scope table triggers are still the authoritative backstop for indirect FK/resource targets.
CREATE FUNCTION public.panel_guard_my_sector(target_sector text) RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$ BEGIN PERFORM public.panel_guard_scoped_management(auth.uid(),target_sector); END $$;
REVOKE ALL ON FUNCTION public.panel_guard_my_sector(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_guard_my_sector(text) TO authenticated;
DO $$
DECLARE f record;definition text;patched text;expr text;guard text;name text;
BEGIN
 FOR f IN SELECT p.oid,p.proname,p.proargnames,l.lanname FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_language l ON l.oid=p.prolang
  WHERE n.nspname='public' AND p.provolatile='v' AND (
   p.proname IN ('panel_sync','panel_import','panel_recover_prices','panel_check_monthly_goals','panel_bank_request','panel_vacation_request','panel_vacation_save','panel_vacation_change','panel_leadership_send','panel_send_operation_notice','panel_send_operation_notice_priority','panel_manage_operation_notice','panel_manage_operation_notice_priority','panel_archive_operation_notice','panel_staff_auto_link','panel_remove_staff_from_sector','panel_checklist_config_finish','panel_checklist_config_publish','panel_checklist_config_review','panel_checklist_config_review_fiscal','panel_checklist_config_send','panel_checklist_config_void','panel_training_machine_add','panel_training_machine_course_create','panel_training_machine_plan_complete','panel_training_machine_plan_create','panel_training_machine_template_save','panel_training_machine_update','panel_performance_save','panel_ref_performance_save','panel_publish_schedule','panel_bank_decide','panel_staff_link_account')
   OR p.proname ~ '^panel_(ref_)?monitor_(capacity_write|course_create|course_notice|plan_cancel|plan_complete|plan_create|plan_edit|plan_notice|reset|reset_hour|review_check|review_hour|send_stage|send_stage_hour_safe|submit|submit_recovery|submit_team|training_template_save)$')
 LOOP
  expr:=NULL;
  IF 'target_sector'=ANY(f.proargnames) THEN expr:='target_sector';
  ELSIF f.proname LIKE 'panel_ref_monitor_%' OR f.proname='panel_ref_performance_save' THEN expr:=quote_literal('refinaria');
  ELSIF f.proname LIKE 'panel_monitor_%' OR f.proname='panel_performance_save' THEN expr:=quote_literal('envase');
  ELSIF f.proname='panel_publish_schedule' AND 'entry_id'=ANY(f.proargnames) THEN expr:='(SELECT sector FROM public.panel_schedule_drafts WHERE id::text=entry_id::text)';
  ELSIF f.proname='panel_bank_decide' AND 'request_id'=ANY(f.proargnames) THEN expr:='(SELECT sector FROM public.panel_bank_requests WHERE id::text=request_id::text)';
  ELSIF f.proname='panel_staff_link_account' AND 'target_registration'=ANY(f.proargnames) THEN expr:='public.panel_scope_resolve_staff(target_registration)';
  END IF;
  IF expr IS NULL OR f.lanname<>'plpgsql' THEN CONTINUE; END IF;
  definition:=pg_get_functiondef(f.oid);
  guard:='PERFORM public.panel_guard_my_sector('||expr||');';
  -- Match function block's first BEGIN on a standalone line; leave SQL wrappers protected by called function/table guard.
  patched:=regexp_replace(definition,'(^|\n)([[:blank:]]*)begin([[:blank:]]*)(\n|\r\n)',E'\\1\\2BEGIN\n '||guard||E'\n','i');
  IF patched=definition THEN RAISE NOTICE 'Scope table guard only (BEGIN style): %',f.oid::regprocedure;CONTINUE;END IF;
  EXECUTE patched;
 END LOOP;
END $$;

NOTIFY pgrst,'reload schema';COMMIT;