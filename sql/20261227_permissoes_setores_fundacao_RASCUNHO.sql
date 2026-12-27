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
COMMIT;