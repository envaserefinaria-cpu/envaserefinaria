-- Matriz de capacitação por máquina. Avaliações práticas são eventos imutáveis.
BEGIN;
CREATE TABLE public.panel_machine_knowledge_events (
 id uuid PRIMARY KEY,
 sector text NOT NULL CHECK(sector IN ('envase','refinaria')),
 registration text NOT NULL CHECK(length(registration) BETWEEN 1 AND 100),
 machine_id text NOT NULL,
 level smallint NOT NULL CHECK(level BETWEEN 1 AND 4),
 assessment_day date NOT NULL CHECK(isfinite(assessment_day)),
 evidence text NOT NULL CHECK(length(btrim(evidence)) BETWEEN 1 AND 1000),
 assessor uuid NOT NULL,
 assessor_name text NOT NULL,
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 FOREIGN KEY(sector,machine_id) REFERENCES public.panel_training_machines(sector,id)
);
ALTER TABLE public.panel_machine_knowledge_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.panel_machine_knowledge_events FROM PUBLIC,anon,authenticated;
CREATE INDEX panel_machine_knowledge_lookup_idx ON public.panel_machine_knowledge_events(sector,registration,machine_id,assessment_day DESC,recorded_at DESC,id DESC);

CREATE FUNCTION public.panel_machine_knowledge_allowed(target_sector text,target_machine text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT coalesce(target_sector IN ('envase','refinaria') AND EXISTS (
 SELECT 1 FROM public.panel_training_machines m WHERE m.sector=target_sector AND m.id=target_machine
 AND (target_sector<>'envase' OR m.id IN ('sopradora','enchedora','rotuladora','encaixotadora','paletizador','robopac'))),false)
$$;
REVOKE ALL ON FUNCTION public.panel_machine_knowledge_allowed(text,text) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.panel_machine_knowledge_matrix(target_sector text,target_month date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE matrix jsonb; events jsonb; actor uuid:=auth.uid();
BEGIN
 IF actor IS NULL OR coalesce(public.panel_management_actor_scope(actor)->>'role','')<>'management' THEN
  RAISE EXCEPTION 'Acesso de Gestão necessário' USING ERRCODE='42501';
 END IF;
 matrix:=public.panel_training_machine_matrix(target_sector,target_month);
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

CREATE FUNCTION public.panel_machine_knowledge_save(request_id uuid,target_sector text,target_staff text,target_machine text,level_value smallint,assessment_day date,evidence_text text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid(); staff_shift text; existing public.panel_machine_knowledge_events%rowtype; actor_name text;
BEGIN
 IF actor IS NULL OR NOT public.panel_management_actor_can_write(actor,target_sector) THEN
  RAISE EXCEPTION 'Somente a Gestão autorizada do setor pode avaliar' USING ERRCODE='42501';
 END IF;
 SELECT s.shift INTO staff_shift FROM public.panel_staff s WHERE s.registration=target_staff AND s.sector=target_sector;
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
