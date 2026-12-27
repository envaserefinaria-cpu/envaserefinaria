-- Vínculos de máquinas independentes dos registros e confirmações já existentes.
BEGIN;
CREATE TABLE public.panel_training_machines (
 sector text NOT NULL CHECK(sector IN ('envase','refinaria')),
 id text NOT NULL CHECK(length(id) BETWEEN 1 AND 100),
 name text NOT NULL CHECK(length(btrim(name)) BETWEEN 1 AND 150),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 created_by uuid,
 PRIMARY KEY(sector,id)
);
CREATE UNIQUE INDEX panel_training_machines_sector_name ON public.panel_training_machines(sector,lower(btrim(name)));
CREATE TABLE public.panel_training_machine_links (
 sector text NOT NULL CHECK(sector IN ('envase','refinaria')),
 kind text NOT NULL CHECK(kind IN ('template','plan','course')),
 record_key text NOT NULL CHECK(length(record_key) BETWEEN 1 AND 100),
 title text,
 activities text[],
 machines text[] NOT NULL DEFAULT '{}' CHECK(cardinality(machines)<=50),
 updated_by uuid NOT NULL,updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(sector,kind,record_key),
 CHECK((kind='template' AND title IS NOT NULL AND activities IS NOT NULL) OR (kind<>'template' AND title IS NULL AND activities IS NULL))
);
ALTER TABLE public.panel_training_machines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.panel_training_machine_links ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.panel_training_machines,public.panel_training_machine_links FROM PUBLIC,anon,authenticated;
INSERT INTO public.panel_training_machines(sector,id,name) VALUES
 ('envase','sopradora','Sopradora'),('envase','enchedora','Enchedora'),('envase','rotuladora','Rotuladora'),
 ('envase','contifeed','Contifeed'),('envase','checkmat','Checkmat'),('envase','transporte-garrafas-rotuladas','Transporte de garrafas rotuladas'),('envase','transporte-garrafas-nao-rotuladas','Transporte de garrafas não rotuladas'),
 ('envase','encaixotadora','Encaixotadora'),('envase','variopac','Variopac'),('envase','paletizador','Paletizador'),('envase','robopac','Robopac'),
 ('envase','transporte-caixas','Transporte de caixas'),('envase','transporte-paletes','Transporte de paletes'),('envase','resfriamento','Resfriamento');
-- Nenhuma máquina da Refinaria é presumida: a gestão cadastra os equipamentos reais.
CREATE FUNCTION public.panel_training_machine_lead(target_sector text,target_shift text)
RETURNS boolean LANGUAGE SQL STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT coalesce(auth.uid() IS NOT NULL AND target_shift IN ('A','B','C') AND
 CASE target_sector WHEN 'envase' THEN public.panel_monitor_lead(target_shift) WHEN 'refinaria' THEN public.panel_ref_monitor_lead(target_shift) ELSE false END,false)
$$;
CREATE FUNCTION public.panel_training_machine_manage(target_sector text)
RETURNS boolean LANGUAGE SQL STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT public.panel_training_machine_lead(target_sector,'A') OR public.panel_training_machine_lead(target_sector,'B') OR public.panel_training_machine_lead(target_sector,'C')
$$;
CREATE FUNCTION public.panel_training_machine_key(training_title text,target_activities text[])
RETURNS text LANGUAGE SQL IMMUTABLE SET search_path='' AS $$
 SELECT md5(jsonb_build_array(btrim(training_title),coalesce((SELECT array_agg(x ORDER BY x) FROM unnest(target_activities) x),'{}'::text[]))::text)
$$;
CREATE FUNCTION public.panel_training_machine_canonical(target_sector text,machine_ids text[])
RETURNS text[] LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE result text[];
BEGIN
 IF machine_ids IS NULL OR cardinality(machine_ids)>50 OR (SELECT count(*) FROM public.panel_training_machines m WHERE m.sector=target_sector AND m.id=ANY(machine_ids))<>cardinality(machine_ids) THEN RAISE EXCEPTION 'Selecione máquinas válidas e sem duplicidade do setor' USING ERRCODE='22023';END IF;
 SELECT coalesce(array_agg(x ORDER BY x),'{}'::text[]) INTO result FROM unnest(machine_ids) x;RETURN result;
END $$;
CREATE FUNCTION public.panel_training_machine_put(target_sector text,target_kind text,target_key text,training_title text,target_activities text[],machine_ids text[],editable boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE normalized text[]; prev public.panel_training_machine_links%rowtype;
BEGIN
 IF NOT public.panel_training_machine_manage(target_sector) THEN RAISE EXCEPTION 'Gestão do setor necessária' USING ERRCODE='42501';END IF;
 normalized:=public.panel_training_machine_canonical(target_sector,machine_ids);
 PERFORM pg_advisory_xact_lock(hashtextextended(target_sector||':'||target_kind||':'||target_key,0));
 SELECT * INTO prev FROM public.panel_training_machine_links l WHERE l.sector=target_sector AND l.kind=target_kind AND l.record_key=target_key FOR UPDATE;
 IF prev.record_key IS NOT NULL AND (prev.title IS DISTINCT FROM training_title OR prev.activities IS DISTINCT FROM target_activities) THEN RAISE EXCEPTION 'Identificador de treinamento reutilizado' USING ERRCODE='22023';END IF;
 IF prev.record_key IS NOT NULL AND NOT editable AND prev.machines IS DISTINCT FROM normalized THEN RAISE EXCEPTION 'Solicitação já utilizada com outra máquina' USING ERRCODE='22023';END IF;
 INSERT INTO public.panel_training_machine_links(sector,kind,record_key,title,activities,machines,updated_by) VALUES(target_sector,target_kind,target_key,training_title,target_activities,normalized,auth.uid())
 ON CONFLICT(sector,kind,record_key) DO UPDATE SET machines=EXCLUDED.machines,updated_at=clock_timestamp(),updated_by=EXCLUDED.updated_by WHERE public.panel_training_machine_links.machines IS DISTINCT FROM EXCLUDED.machines;
 RETURN true;
END $$;
-- Nome real de equipamento cadastrado pela gestão; não atribui treinamento a ninguém.
CREATE FUNCTION public.panel_training_machine_add(target_sector text,machine_name text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE row public.panel_training_machines%rowtype;
BEGIN
 IF NOT public.panel_training_machine_manage(target_sector) THEN RAISE EXCEPTION 'Gestão do setor necessária' USING ERRCODE='42501';END IF;
 IF length(coalesce(btrim(machine_name),'')) NOT BETWEEN 1 AND 150 THEN RAISE EXCEPTION 'Informe o nome da máquina' USING ERRCODE='22023';END IF;
 INSERT INTO public.panel_training_machines(sector,id,name,created_by) VALUES(target_sector,'m:'||gen_random_uuid()::text,btrim(machine_name),auth.uid()) ON CONFLICT DO NOTHING;
 SELECT * INTO row FROM public.panel_training_machines WHERE sector=target_sector AND lower(btrim(name))=lower(btrim(machine_name));
 RETURN jsonb_build_object('id',row.id,'name',row.name);
END $$;
CREATE FUNCTION public.panel_training_machine_context(target_sector text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NOT public.panel_training_machine_manage(target_sector) THEN RAISE EXCEPTION 'Gestão do setor necessária' USING ERRCODE='42501';END IF;
 RETURN jsonb_build_object(
 'machines',coalesce((SELECT jsonb_agg(jsonb_build_object('id',m.id,'name',m.name) ORDER BY m.name,m.id) FROM public.panel_training_machines m WHERE m.sector=target_sector),'[]'),
 'templates',coalesce((SELECT jsonb_agg(jsonb_build_object('title',l.title,'activityIds',l.activities,'machineIds',l.machines)) FROM public.panel_training_machine_links l WHERE l.sector=target_sector AND l.kind='template'),'[]'),
 'courses',coalesce((SELECT jsonb_agg(jsonb_build_object('id',l.record_key,'machineIds',l.machines)) FROM public.panel_training_machine_links l WHERE l.sector=target_sector AND l.kind='course' AND
   (CASE target_sector WHEN 'envase' THEN EXISTS(SELECT 1 FROM public.panel_monitor_courses c WHERE c.id::text=l.record_key AND public.panel_training_machine_lead(target_sector,c.shift)) ELSE EXISTS(SELECT 1 FROM public.panel_ref_monitor_courses c WHERE c.id::text=l.record_key AND public.panel_training_machine_lead(target_sector,c.shift)) END)),'[]'),
 'plans',coalesce((SELECT jsonb_agg(jsonb_build_object('id',l.record_key,'machineIds',l.machines)) FROM public.panel_training_machine_links l WHERE l.sector=target_sector AND l.kind='plan' AND
   (CASE target_sector WHEN 'envase' THEN EXISTS(SELECT 1 FROM public.panel_monitor_planned_courses c WHERE c.id::text=l.record_key AND public.panel_training_machine_lead(target_sector,c.shift)) ELSE EXISTS(SELECT 1 FROM public.panel_ref_monitor_planned_courses c WHERE c.id::text=l.record_key AND public.panel_training_machine_lead(target_sector,c.shift)) END)),'[]')
 );
END $$;
CREATE FUNCTION public.panel_training_machine_template_save(target_sector text,training_title text,target_activities text[],machine_ids text[])
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE canonical text[]; saved boolean;
BEGIN
 IF NOT public.panel_training_machine_manage(target_sector) THEN RAISE EXCEPTION 'Gestão do setor necessária' USING ERRCODE='42501';END IF;
 PERFORM public.panel_training_machine_canonical(target_sector,machine_ids);
 SELECT coalesce(array_agg(x ORDER BY x),'{}'::text[]) INTO canonical FROM unnest(target_activities) x;
 IF target_sector='envase' THEN saved:=public.panel_monitor_training_template_save(training_title,target_activities);ELSE saved:=public.panel_ref_monitor_training_template_save(training_title,target_activities);END IF;
 IF saved IS DISTINCT FROM true THEN RAISE EXCEPTION 'Treinamento não salvo';END IF;
 RETURN public.panel_training_machine_put(target_sector,'template',public.panel_training_machine_key(training_title,canonical),btrim(training_title),canonical,machine_ids,true);
END $$;
CREATE FUNCTION public.panel_training_machine_course_create(target_sector text,request_id uuid,target_shift text,course_title text,done_at timestamptz,activities text[],staff_ids text[],machine_ids text[])
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE saved uuid;
BEGIN
 IF NOT public.panel_training_machine_lead(target_sector,target_shift) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501';END IF;
 PERFORM public.panel_training_machine_canonical(target_sector,machine_ids);
 IF target_sector='envase' THEN saved:=public.panel_monitor_course_create(request_id,target_shift,course_title,done_at,activities,staff_ids);ELSE saved:=public.panel_ref_monitor_course_create(request_id,target_shift,course_title,done_at,activities,staff_ids);END IF;
 IF saved IS DISTINCT FROM request_id THEN RAISE EXCEPTION 'Treinamento não salvo';END IF;
 PERFORM public.panel_training_machine_put(target_sector,'course',saved::text,NULL,NULL,machine_ids,false);
 RETURN saved;
END $$;
CREATE FUNCTION public.panel_training_machine_plan_create(target_sector text,request_id uuid,target_shift text,course_title text,planned_at timestamptz,activities text[],staff_ids text[],machine_ids text[])
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE saved uuid;
BEGIN
 IF NOT public.panel_training_machine_lead(target_sector,target_shift) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501';END IF;
 PERFORM public.panel_training_machine_canonical(target_sector,machine_ids);
 IF target_sector='envase' THEN saved:=public.panel_monitor_plan_create(request_id,target_shift,course_title,planned_at,activities,staff_ids);ELSE saved:=public.panel_ref_monitor_plan_create(request_id,target_shift,course_title,planned_at,activities,staff_ids);END IF;
 IF saved IS DISTINCT FROM request_id THEN RAISE EXCEPTION 'Programação não salva';END IF;
 PERFORM public.panel_training_machine_put(target_sector,'plan',saved::text,NULL,NULL,machine_ids,false);RETURN saved;
END $$;
CREATE FUNCTION public.panel_training_machine_plan_complete(target_sector text,target uuid,actual_at timestamptz,present_ids text[])
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE saved jsonb; shift_value text; linked_machines text[]; course_id text;
BEGIN
 IF target_sector='envase' THEN SELECT shift INTO shift_value FROM public.panel_monitor_planned_courses WHERE id=target;ELSIF target_sector='refinaria' THEN SELECT shift INTO shift_value FROM public.panel_ref_monitor_planned_courses WHERE id=target;END IF;
 IF NOT public.panel_training_machine_lead(target_sector,shift_value) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(target_sector||':plan:'||target::text,0));
 SELECT machines INTO linked_machines FROM public.panel_training_machine_links WHERE sector=target_sector AND kind='plan' AND record_key=target::text;
 IF target_sector='envase' THEN saved:=public.panel_monitor_plan_complete(target,actual_at,present_ids);ELSE saved:=public.panel_ref_monitor_plan_complete(target,actual_at,present_ids);END IF;
 course_id:=saved->>'courseId';
 IF course_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.panel_training_machine_links WHERE sector=target_sector AND kind='course' AND record_key=course_id) THEN
  PERFORM public.panel_training_machine_put(target_sector,'course',course_id,NULL,NULL,coalesce(linked_machines,'{}'),false);
 END IF;
 RETURN saved;
END $$;
-- Corrigir a máquina de um registro antigo não reenvia aviso, não altera presença, data, participantes ou confirmação.
CREATE FUNCTION public.panel_training_machine_update(target_sector text,target_kind text,target_id uuid,training_title text,target_activities text[],machine_ids text[])
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE shift_value text; canonical text[]; catalogue jsonb; rec_key text;
BEGIN
 IF NOT public.panel_training_machine_manage(target_sector) THEN RAISE EXCEPTION 'Gestão do setor necessária' USING ERRCODE='42501';END IF;
 IF target_kind='template' THEN
  SELECT coalesce(array_agg(x ORDER BY x),'{}'::text[]) INTO canonical FROM unnest(target_activities) x;
  IF target_sector='envase' THEN catalogue:=public.panel_monitor_training_catalog();ELSE catalogue:=public.panel_ref_monitor_training_catalog();END IF;
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(catalogue) x WHERE x->>'title'=btrim(training_title) AND x->'activityIds'=to_jsonb(canonical)) THEN RAISE EXCEPTION 'Treinamento não encontrado no catálogo' USING ERRCODE='22023';END IF;
  RETURN public.panel_training_machine_put(target_sector,'template',public.panel_training_machine_key(training_title,canonical),btrim(training_title),canonical,machine_ids,true);
 ELSIF target_kind='course' THEN
  IF target_sector='envase' THEN SELECT shift INTO shift_value FROM public.panel_monitor_courses WHERE id=target_id;ELSE SELECT shift INTO shift_value FROM public.panel_ref_monitor_courses WHERE id=target_id;END IF;
 ELSIF target_kind='plan' THEN
  IF target_sector='envase' THEN SELECT shift INTO shift_value FROM public.panel_monitor_planned_courses WHERE id=target_id;ELSE SELECT shift INTO shift_value FROM public.panel_ref_monitor_planned_courses WHERE id=target_id;END IF;
 ELSE RAISE EXCEPTION 'Tipo inválido' USING ERRCODE='22023';END IF;
 IF NOT public.panel_training_machine_lead(target_sector,shift_value) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501';END IF;
 RETURN public.panel_training_machine_put(target_sector,target_kind,target_id::text,NULL,NULL,machine_ids,true);
END $$;
-- A matriz não lê níveis de proficiência nem cria competências. Usa cursos realizados com resposta individual.
-- Mês selecionado é a data de corte do histórico acumulado, não reinicia capacitação a cada mês.
CREATE FUNCTION public.panel_training_machine_matrix(target_sector text,target_month date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE cutoff timestamptz;
BEGIN
 IF NOT public.panel_training_machine_manage(target_sector) THEN RAISE EXCEPTION 'Gestão do setor necessária' USING ERRCODE='42501';END IF;
 IF target_month IS NULL OR NOT isfinite(target_month) OR extract(day FROM target_month)<>1 OR target_month>date_trunc('month',now() AT TIME ZONE 'America/Campo_Grande')::date THEN RAISE EXCEPTION 'Mês inválido' USING ERRCODE='22023';END IF;
 cutoff:=((target_month+interval '1 month')::timestamp AT TIME ZONE 'America/Campo_Grande');
 RETURN (WITH roster AS (
 SELECT s.registration,s.full_name,s.shift,s.position,coalesce(l.full_name,r.contact_name,'Sem gestor cadastrado') manager
 FROM public.panel_staff s LEFT JOIN public.panel_roster_slots r ON r.sector=target_sector AND r.slot=s.shift LEFT JOIN public.panel_staff l ON l.registration=r.registration
 WHERE s.sector=target_sector AND public.panel_training_machine_lead(target_sector,s.shift)
 ),participation AS (
 SELECT p.registration,c.id,c.title,c.held_at,p.status,p.response_at,p.response_note FROM public.panel_monitor_courses c JOIN public.panel_monitor_course_people p ON p.course_id=c.id JOIN roster r ON r.registration=p.registration WHERE target_sector='envase' AND c.held_at<cutoff
 UNION ALL SELECT p.registration,c.id,c.title,c.held_at,p.status,p.response_at,p.response_note FROM public.panel_ref_monitor_courses c JOIN public.panel_ref_monitor_course_people p ON p.course_id=c.id JOIN roster r ON r.registration=p.registration WHERE target_sector='refinaria' AND c.held_at<cutoff
 ),actual AS (
 SELECT p.*,CASE WHEN p.response_at IS NOT NULL AND p.response_at<cutoff THEN p.status ELSE 'pending' END final_status,
 coalesce(l.machines,'{}'::text[]) machine_ids FROM participation p LEFT JOIN public.panel_training_machine_links l ON l.sector=target_sector AND l.kind='course' AND l.record_key=p.id::text
 )
 SELECT jsonb_build_object(
 'people',coalesce((SELECT jsonb_agg(jsonb_build_object('registration',registration,'name',full_name,'shift',shift,'position',position,'manager',manager) ORDER BY full_name,registration) FROM roster),'[]'),
 'machines',coalesce((SELECT jsonb_agg(jsonb_build_object('id',m.id,'name',m.name) ORDER BY m.name,m.id) FROM public.panel_training_machines m WHERE m.sector=target_sector),'[]'),
 'records',coalesce((SELECT jsonb_agg(jsonb_build_object('registration',registration,'id',id,'title',title,'heldAt',held_at,'status',final_status,'validation',CASE WHEN final_status='confirmed' THEN CASE WHEN response_note LIKE 'Validado pela Gestão (%' THEN 'management' ELSE 'individual' END END,'responseAt',CASE WHEN response_at<cutoff THEN response_at END,'machineIds',machine_ids) ORDER BY held_at DESC,id) FROM actual),'[]')
 ));
END $$;
REVOKE ALL ON FUNCTION public.panel_training_machine_lead(text,text),public.panel_training_machine_manage(text),public.panel_training_machine_key(text,text[]),public.panel_training_machine_canonical(text,text[]),public.panel_training_machine_put(text,text,text,text,text[],text[],boolean) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.panel_training_machine_add(text,text),public.panel_training_machine_context(text),public.panel_training_machine_template_save(text,text,text[],text[]),public.panel_training_machine_course_create(text,uuid,text,text,timestamptz,text[],text[],text[]),public.panel_training_machine_plan_create(text,uuid,text,text,timestamptz,text[],text[],text[]),public.panel_training_machine_plan_complete(text,uuid,timestamptz,text[]),public.panel_training_machine_update(text,text,uuid,text,text[],text[]),public.panel_training_machine_matrix(text,date) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_training_machine_add(text,text),public.panel_training_machine_context(text),public.panel_training_machine_template_save(text,text,text[],text[]),public.panel_training_machine_course_create(text,uuid,text,text,timestamptz,text[],text[],text[]),public.panel_training_machine_plan_create(text,uuid,text,text,timestamptz,text[],text[],text[]),public.panel_training_machine_plan_complete(text,uuid,timestamptz,text[]),public.panel_training_machine_update(text,text,uuid,text,text[],text[]),public.panel_training_machine_matrix(text,date) TO authenticated;
NOTIFY pgrst,'reload schema';COMMIT;