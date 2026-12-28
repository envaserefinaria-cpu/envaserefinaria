-- Excluir a Gestão da matriz operacional sem apagar treinamento ou histórico.
BEGIN;
CREATE FUNCTION public.panel_machine_knowledge_staff_eligible(target_sector text,target_staff text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT EXISTS(
  SELECT 1 FROM public.panel_staff s
  WHERE s.sector=target_sector AND s.registration=target_staff AND s.shift IN ('A','B','C')
   AND NOT (translate(lower(btrim(coalesce(s.position,''))),'áàãâäéèêëíìîïóòõôöúùûüç','aaaaaeeeeiiiiooooouuuuc') ~ '^(assistente|encarregad[oa]|gestor(a)?|supervisor(a)?|coordenador(a)?|gerente|lider|chefe|chefia)([[:space:]/-]|$)')
   AND NOT EXISTS(SELECT 1 FROM public.panel_profiles p WHERE p.user_id=s.user_id AND p.role='management')
   AND NOT EXISTS(SELECT 1 FROM public.panel_team_members m WHERE m.registration=s.registration AND m.role='management')
   AND NOT EXISTS(SELECT 1 FROM public.panel_roster_slots r WHERE r.sector=s.sector AND r.registration=s.registration AND r.slot IN ('A','B','C','G'))
 )
$$;
REVOKE ALL ON FUNCTION public.panel_machine_knowledge_staff_eligible(text,text) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.panel_machine_knowledge_matrix(target_sector text,target_month date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE matrix jsonb; events jsonb; actor uuid:=auth.uid();
BEGIN
 IF actor IS NULL OR coalesce(public.panel_management_actor_scope(actor)->>'role','')<>'management' THEN
  RAISE EXCEPTION 'Acesso de Gestão necessário' USING ERRCODE='42501';
 END IF;
 matrix:=public.panel_training_machine_matrix(target_sector,target_month);
 matrix:=jsonb_set(matrix,'{people}',coalesce((SELECT jsonb_agg(p.value ORDER BY p.n) FROM jsonb_array_elements(matrix->'people') WITH ORDINALITY p(value,n)
 WHERE public.panel_machine_knowledge_staff_eligible(target_sector,p.value->>'registration')),'[]'::jsonb));
 matrix:=jsonb_set(matrix,'{records}',coalesce((SELECT jsonb_agg(r.value ORDER BY r.n) FROM jsonb_array_elements(matrix->'records') WITH ORDINALITY r(value,n)
 WHERE EXISTS(SELECT 1 FROM jsonb_array_elements(matrix->'people') p WHERE p->>'registration'=r.value->>'registration')),'[]'::jsonb));
 SELECT coalesce(jsonb_agg(jsonb_build_object(
 'id',e.id,'registration',e.registration,'machineId',e.machine_id,'level',e.level,
 'assessmentDay',e.assessment_day,'evidence',e.evidence,'assessor',e.assessor_name,'recordedAt',e.recorded_at)
 ORDER BY e.assessment_day DESC,e.recorded_at DESC,e.id DESC),'[]'::jsonb) INTO events
 FROM public.panel_machine_knowledge_events e
 WHERE e.sector=target_sector AND e.assessment_day < (target_month+interval '1 month')::date
 AND public.panel_machine_knowledge_allowed(target_sector,e.machine_id)
 AND EXISTS(SELECT 1 FROM jsonb_array_elements(matrix->'people') p WHERE p->>'registration'=e.registration);
 RETURN matrix||jsonb_build_object('assessments',events,'canWrite',public.panel_management_actor_can_write(actor,target_sector));
END $$;

CREATE OR REPLACE FUNCTION public.panel_machine_knowledge_save(request_id uuid,target_sector text,target_staff text,target_machine text,level_value smallint,assessment_day date,evidence_text text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid(); staff_shift text; existing public.panel_machine_knowledge_events%rowtype; actor_name text;
BEGIN
 IF actor IS NULL OR NOT public.panel_management_actor_can_write(actor,target_sector) THEN
  RAISE EXCEPTION 'Somente a Gestão autorizada do setor pode avaliar' USING ERRCODE='42501';
 END IF;
 SELECT s.shift INTO staff_shift FROM public.panel_staff s WHERE s.registration=target_staff AND s.sector=target_sector;
 IF NOT public.panel_machine_knowledge_staff_eligible(target_sector,target_staff) THEN
  RAISE EXCEPTION 'Gestores não participam da avaliação operacional' USING ERRCODE='42501';
 END IF;
 IF NOT coalesce(public.panel_training_machine_lead(target_sector,staff_shift),false) THEN
  RAISE EXCEPTION 'Colaborador não pertence ao setor ou turno autorizado' USING ERRCODE='42501';
 END IF;
 IF request_id IS NULL OR NOT public.panel_machine_knowledge_allowed(target_sector,target_machine)
 OR level_value IS NULL OR level_value NOT BETWEEN 1 AND 4
 OR assessment_day IS NULL OR NOT isfinite(assessment_day)
 OR assessment_day>(clock_timestamp() AT TIME ZONE 'America/Campo_Grande')::date
 OR length(coalesce(btrim(evidence_text),'')) NOT BETWEEN 1 AND 1000 THEN
  RAISE EXCEPTION 'Confira máquina, nível, data e evidência' USING ERRCODE='22023';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(target_sector||chr(31)||target_staff||chr(31)||target_machine,0));
 SELECT * INTO existing FROM public.panel_machine_knowledge_events e WHERE e.id=request_id;
 IF FOUND THEN
  IF existing.sector<>target_sector OR existing.registration<>target_staff OR existing.machine_id<>target_machine
    OR existing.level<>level_value OR existing.assessment_day<>assessment_day OR existing.evidence<>btrim(evidence_text) OR existing.assessor<>actor
  THEN RAISE EXCEPTION 'Solicitação já utilizada' USING ERRCODE='22023';END IF;
  RETURN request_id;
 END IF;
 actor_name:=public.panel_training_document_actor_name(actor);
 INSERT INTO public.panel_machine_knowledge_events(id,sector,registration,machine_id,level,assessment_day,evidence,assessor,assessor_name)
 VALUES(request_id,target_sector,target_staff,target_machine,level_value,assessment_day,btrim(evidence_text),actor,actor_name);
 RETURN request_id;
END $$;
REVOKE ALL ON FUNCTION public.panel_machine_knowledge_matrix(text,date),public.panel_machine_knowledge_save(uuid,text,text,text,smallint,date,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_machine_knowledge_matrix(text,date),public.panel_machine_knowledge_save(uuid,text,text,text,smallint,date,text) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
