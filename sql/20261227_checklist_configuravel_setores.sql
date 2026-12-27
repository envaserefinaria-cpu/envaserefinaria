-- Immutable versioned checklist configurations. No existing checklist or score rows are altered.
BEGIN;
CREATE TABLE public.panel_checklist_versions(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),sector text NOT NULL CHECK(sector IN ('envase','refinaria')),
 effective_day date,items jsonb NOT NULL CHECK(jsonb_typeof(items)='array'),created_by uuid,created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX panel_checklist_versions_lookup ON public.panel_checklist_versions(sector,effective_day DESC NULLS LAST,created_at DESC);
CREATE TABLE public.panel_checklist_runs(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),sector text NOT NULL CHECK(sector IN ('envase','refinaria')),day date NOT NULL,
 shift text NOT NULL CHECK(shift IN ('A','B','C')),version_id uuid NOT NULL REFERENCES public.panel_checklist_versions(id),
 finalized_at timestamptz,inspector uuid,inspector_name text,leader_name text,
 voided_at timestamptz,voided_by uuid,void_reason text,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE UNIQUE INDEX panel_checklist_runs_active ON public.panel_checklist_runs(sector,day,shift) WHERE voided_at IS NULL;
CREATE TABLE public.panel_checklist_stage_records(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),run_id uuid NOT NULL REFERENCES public.panel_checklist_runs(id),
 stage text NOT NULL CHECK(stage IN ('e','h','s')),slot integer NOT NULL,rows jsonb NOT NULL CHECK(jsonb_typeof(rows)='array' AND jsonb_array_length(rows)>0),
 inspector uuid NOT NULL,inspector_name text NOT NULL,sent_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 voided_at timestamptz,voided_by uuid,void_reason text
);
CREATE UNIQUE INDEX panel_checklist_stages_active ON public.panel_checklist_stage_records(run_id,stage,slot) WHERE voided_at IS NULL;
CREATE TABLE public.panel_checklist_decisions(
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,run_id uuid NOT NULL REFERENCES public.panel_checklist_runs(id),
 item_key text NOT NULL,decision text NOT NULL CHECK(decision IN ('apply','waive')),actor uuid NOT NULL,decided_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX panel_checklist_decisions_latest ON public.panel_checklist_decisions(run_id,item_key,id DESC);
CREATE TABLE public.panel_checklist_review_flags(
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,run_id uuid NOT NULL REFERENCES public.panel_checklist_runs(id),
 actor uuid NOT NULL,timing boolean NOT NULL,quality boolean NOT NULL,followup boolean,
 reviewed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.panel_checklist_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.panel_checklist_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.panel_checklist_stage_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.panel_checklist_decisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.panel_checklist_review_flags ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.panel_checklist_versions,public.panel_checklist_runs,public.panel_checklist_stage_records,public.panel_checklist_decisions,public.panel_checklist_review_flags FROM PUBLIC,anon,authenticated;
-- Baseline is a protected editable draft, not an activation. The current Envase route continues until a manager publishes.
INSERT INTO public.panel_checklist_versions(sector,effective_day,items) VALUES
('envase',NULL,(SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'key',id,'label',replace(replace(label,' (Entrada)',''),' (Saída)',''),'area',area,'group',split_part(id,'|',2),'stage',left(id,1),'kind','binary','goal',null,'frequency','once') ORDER BY id),'[]') FROM public.panel_monitor_activities WHERE left(id,2) IN ('e|','s|'))||$seed$[{"id":"hora|pre","key":"hora|pre","label":"Preforma (bags)","area":"limpa","group":"Insumos","stage":"h","kind":"quantity","goal":1,"frequency":"half"},{"id":"hora|tam","key":"hora|tam","label":"Tampas (caixas)","area":"limpa","group":"Insumos","stage":"h","kind":"quantity","goal":3,"frequency":"half"},{"id":"hora|rot","key":"hora|rot","label":"Rótulos (1 em cada agregado)","area":"limpa","group":"Insumos","stage":"h","kind":"quantity","goal":2,"frequency":"hour"},{"id":"hora|cx","key":"hora|cx","label":"Pallets de caixa (média de 3 a 4)","area":"seca","group":"Insumos","stage":"h","kind":"quantity","goal":3,"frequency":"hour"},{"id":"hora|insumo","key":"hora|insumo","label":"Documentos preenchidos com o insumo correto","area":"limpa","group":"Verificações da operação","stage":"h","kind":"binary","goal":null,"frequency":"half"},{"id":"hora|rasuras","key":"hora|rasuras","label":"Documentos preenchidos corretamente e sem rasuras","area":"limpa","group":"Verificações da operação","stage":"h","kind":"binary","goal":null,"frequency":"half"},{"id":"hora|manchas","key":"hora|manchas","label":"Folhas dos documentos sem manchas","area":"limpa","group":"Verificações da operação","stage":"h","kind":"binary","goal":null,"frequency":"half"},{"id":"hora|descartes","key":"hora|descartes","label":"Descartes da produção organizados","area":"limpa","group":"Verificações da operação","stage":"h","kind":"binary","goal":null,"frequency":"half"},{"id":"hora|organizacao","key":"hora|organizacao","label":"Setor organizado durante a produção","area":"limpa","group":"Verificações da operação","stage":"h","kind":"binary","goal":null,"frequency":"half"},{"id":"hora|garrafas","key":"hora|garrafas","label":"Sem garrafas no chão","area":"limpa","group":"Verificações da operação","stage":"h","kind":"binary","goal":null,"frequency":"half"},{"id":"hora|limpeza","key":"hora|limpeza","label":"Setor limpo durante a produção","area":"limpa","group":"Verificações da operação","stage":"h","kind":"binary","goal":null,"frequency":"half"},{"id":"hora|prensa","key":"hora|prensa","label":"Garrafas posicionadas na prensa para teste de qualidade","area":"limpa","group":"Verificações da operação","stage":"h","kind":"binary","goal":null,"frequency":"half"},{"id":"hora|peso","key":"hora|peso","label":"Controle de peso da enchedora realizado","area":"limpa","group":"Verificações da operação","stage":"h","kind":"binary","goal":null,"frequency":"two_hours"},{"id":"t|colaR","key":"t|colaR","label":"Cola da rotuladora (sacos) (2 no agregado 1 e 2 no agregado 2)","area":"limpa","group":"Insumos finais","stage":"s","kind":"quantity","goal":4,"frequency":"once"},{"id":"t|colaV","key":"t|colaV","label":"Cola do Variopac (sacos)","area":"seca","group":"Insumos finais","stage":"s","kind":"quantity","goal":1,"frequency":"once"},{"id":"t|str","key":"t|str","label":"Stretch do Robopac (bobinas)","area":"seca","group":"Insumos finais","stage":"s","kind":"quantity","goal":5,"frequency":"once"}]$seed$::jsonb),
('refinaria',NULL,'[]'::jsonb);
DO $$ BEGIN IF (SELECT jsonb_array_length(items) FROM public.panel_checklist_versions WHERE sector='envase')<>155 THEN RAISE EXCEPTION 'Catálogo original do Envase diverge de 155 itens; preserve e revise antes de publicar';END IF;END$$;

CREATE FUNCTION public.panel_checklist_config_lead(target_sector text,target_shift text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT coalesce(target_sector IN ('envase','refinaria') AND target_shift IN ('A','B','C') AND auth.uid() IS NOT NULL AND EXISTS(
 SELECT 1 FROM public.panel_team_members me WHERE me.user_id=auth.uid() AND
 (me.role='coordinator' OR (me.sector=target_sector AND (me.role='supervisor' OR (me.role='assistant' AND me.shift=target_shift))))),false)
$$;
CREATE FUNCTION public.panel_checklist_config_manage(target_sector text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT coalesce(target_sector IN ('envase','refinaria') AND auth.uid() IS NOT NULL AND EXISTS(
 SELECT 1 FROM public.panel_team_members me WHERE me.user_id=auth.uid() AND (me.role='coordinator' OR (me.sector=target_sector AND me.role='supervisor'))),false)
$$;
CREATE FUNCTION public.panel_checklist_config_inspect(target_sector text,target_shift text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT coalesce(target_sector IN ('envase','refinaria') AND target_shift IN ('A','B','C') AND auth.uid() IS NOT NULL AND
 (public.panel_checklist_config_lead(target_sector,target_shift) OR EXISTS(SELECT 1 FROM public.panel_team_members me
 WHERE me.user_id=auth.uid() AND me.sector=target_sector AND me.shift=target_shift AND me.role='operator'
 AND translate(upper(btrim(coalesce(me.position,''))),'ÁÀÂÃÉÊÍÓÔÕÚÇ','AAAAEEIOOOUC') ~ '^OPERADOR(A)?([[:space:]]|$)')),false)
$$;
CREATE FUNCTION public.panel_checklist_config_current_day()
RETURNS date LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT ((now() AT TIME ZONE 'America/Campo_Grande')-interval '6 hours')::date
$$;
CREATE FUNCTION public.panel_checklist_config_version(target_sector text,target_day date)
RETURNS uuid LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT id FROM public.panel_checklist_versions WHERE sector=target_sector AND effective_day<=target_day ORDER BY effective_day DESC,created_at DESC,id DESC LIMIT 1
$$;
CREATE FUNCTION public.panel_checklist_config_access(target_sector text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE allowed text[]; leadership text[]; editor boolean;
BEGIN
 SELECT coalesce(array_agg(s ORDER BY s),'{}') INTO allowed FROM unnest(ARRAY['A','B','C']) s WHERE public.panel_checklist_config_inspect(target_sector,s);
 SELECT coalesce(array_agg(s ORDER BY s),'{}') INTO leadership FROM unnest(ARRAY['A','B','C']) s WHERE public.panel_checklist_config_lead(target_sector,s);
 editor:=public.panel_checklist_config_manage(target_sector);
 IF cardinality(allowed)=0 THEN RAISE EXCEPTION 'Acesso ao checklist do setor necessário' USING ERRCODE='42501';END IF;
 RETURN jsonb_build_object('shifts',allowed,'leadShifts',leadership,'editor',editor,'today',public.panel_checklist_config_current_day(),'actor',auth.uid());
END$$;
CREATE FUNCTION public.panel_checklist_config_catalog(target_sector text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE result jsonb;
BEGIN
 IF NOT (public.panel_checklist_config_lead(target_sector,'A') OR public.panel_checklist_config_lead(target_sector,'B') OR public.panel_checklist_config_lead(target_sector,'C')) THEN RAISE EXCEPTION 'Gestão do setor necessária' USING ERRCODE='42501';END IF;
 SELECT items INTO result FROM public.panel_checklist_versions WHERE sector=target_sector ORDER BY effective_day DESC NULLS LAST,created_at DESC,id DESC LIMIT 1;
 RETURN coalesce(result,'[]'::jsonb);
END$$;
CREATE FUNCTION public.panel_checklist_config_publish(target_sector text,target_items jsonb,expected_version uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE prior public.panel_checklist_versions; created public.panel_checklist_versions; new_day date; x jsonb; old_item jsonb;
BEGIN
 IF NOT public.panel_checklist_config_manage(target_sector) THEN RAISE EXCEPTION 'Somente a gestão do setor altera o checklist' USING ERRCODE='42501';END IF;
 IF jsonb_typeof(target_items) IS DISTINCT FROM 'array' OR jsonb_array_length(target_items)>250 OR pg_column_size(target_items)>200000 THEN RAISE EXCEPTION 'Lista inválida' USING ERRCODE='22023';END IF;
 IF target_sector='envase' AND jsonb_array_length(target_items)=0 THEN RAISE EXCEPTION 'Não é possível zerar o checklist do Envase' USING ERRCODE='22023';END IF;
 PERFORM pg_advisory_xact_lock(950504,hashtext(target_sector));
 SELECT * INTO prior FROM public.panel_checklist_versions WHERE sector=target_sector ORDER BY effective_day DESC NULLS LAST,created_at DESC,id DESC LIMIT 1;
 IF prior.id IS DISTINCT FROM expected_version THEN RAISE EXCEPTION 'A configuração mudou; atualize antes de publicar' USING ERRCODE='40001';END IF;
 IF (SELECT count(DISTINCT v->>'id') FROM jsonb_array_elements(target_items) v)<>jsonb_array_length(target_items) THEN RAISE EXCEPTION 'Itens duplicados ou sem identificador' USING ERRCODE='22023';END IF;
 FOR x IN SELECT value FROM jsonb_array_elements(target_items)
 LOOP
 IF coalesce(length(x->>'id'),0) NOT BETWEEN 1 AND 220 OR x->>'key' IS DISTINCT FROM x->>'id' OR coalesce(length(btrim(x->>'label')),0) NOT BETWEEN 1 AND 500
 OR coalesce(length(btrim(x->>'group')),0) NOT BETWEEN 1 AND 100 OR coalesce(x->>'area','') NOT IN ('limpa','seca','utilidades','geral')
 OR coalesce(x->>'stage','') NOT IN ('e','h','s') OR coalesce(x->>'kind','') NOT IN ('binary','quantity')
 OR (x->>'stage'='h' AND coalesce(x->>'frequency','') NOT IN ('half','hour','two_hours')) OR (x->>'stage'<>'h' AND x->>'frequency' IS DISTINCT FROM 'once')
 OR (x->>'kind'='quantity' AND (coalesce(x->>'goal','') !~ '^[1-9][0-9]{0,3}$')) OR (x->>'kind'='binary' AND x->'goal' IS DISTINCT FROM 'null'::jsonb) THEN RAISE EXCEPTION 'Confira nome, área, etapa, frequência e meta' USING ERRCODE='22023';END IF;
 SELECT v INTO old_item FROM jsonb_array_elements(prior.items) v WHERE v->>'id'=x->>'id';
 IF old_item IS NOT NULL AND old_item<>x THEN RAISE EXCEPTION 'Para alterar um item, remova-o e cadastre um novo identificador, preservando o histórico' USING ERRCODE='22023';END IF;
 IF old_item IS NULL THEN
  IF x->>'id' !~ ('^cfg:'||target_sector||':[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') OR EXISTS(SELECT 1 FROM public.panel_checklist_versions v CROSS JOIN LATERAL jsonb_array_elements(v.items) q WHERE q->>'id'=x->>'id') THEN RAISE EXCEPTION 'Novo identificador inválido ou já utilizado' USING ERRCODE='22023';END IF;
 END IF;
 END LOOP;
 -- Refinaria can activate today only when completely blank. Subsequent alterations begin next operational day.
 new_day:=public.panel_checklist_config_current_day()+1;
 IF target_sector='refinaria' AND NOT EXISTS(SELECT 1 FROM public.panel_checklist_versions WHERE sector=target_sector AND effective_day IS NOT NULL)
 AND NOT EXISTS(SELECT 1 FROM public.panel_checklist_runs WHERE sector=target_sector AND day>=public.panel_checklist_config_current_day()) THEN new_day:=public.panel_checklist_config_current_day();END IF;
 IF EXISTS(SELECT 1 FROM public.panel_checklist_runs WHERE sector=target_sector AND day>=new_day)
 OR (target_sector='envase' AND (EXISTS(SELECT 1 FROM public.panel_monitor_checks WHERE day>=new_day) OR EXISTS(SELECT 1 FROM public.panel_monitor_stage_reports WHERE day>=new_day))) THEN RAISE EXCEPTION 'Já existem checklists para a nova vigência; não alterado' USING ERRCODE='22023';END IF;
 INSERT INTO public.panel_checklist_versions(sector,effective_day,items,created_by) VALUES(target_sector,new_day,target_items,auth.uid()) RETURNING * INTO created;
 RETURN jsonb_build_object('id',created.id,'effectiveDay',created.effective_day,'count',jsonb_array_length(created.items));
END$$;
CREATE FUNCTION public.panel_checklist_config_expect(target_version uuid,target_shift text)
RETURNS TABLE(item jsonb,slot integer,item_key text) LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT v, -1,v->>'id' FROM public.panel_checklist_versions t CROSS JOIN LATERAL jsonb_array_elements(t.items) v WHERE t.id=target_version AND v->>'stage' IN ('e','s')
 UNION ALL
 SELECT v,24+2*((CASE target_shift WHEN 'A' THEN 6 WHEN 'B' THEN 14 ELSE 22 END+n/2)%24)+n%2,
 v->>'id'||'@'||(24+2*((CASE target_shift WHEN 'A' THEN 6 WHEN 'B' THEN 14 ELSE 22 END+n/2)%24)+n%2)::text
 FROM public.panel_checklist_versions t CROSS JOIN LATERAL jsonb_array_elements(t.items) v CROSS JOIN generate_series(0,15) n
 WHERE t.id=target_version AND v->>'stage'='h' AND (v->>'frequency'='half' OR (n%2=1 AND (v->>'frequency'='hour' OR (v->>'frequency'='two_hours' AND ((CASE target_shift WHEN 'A' THEN 6 WHEN 'B' THEN 14 ELSE 22 END+n/2)%24)%2=0))))
$$;
-- Keep original legacy requests functional for old dates; prevent double submission once a configured version is live.
CREATE FUNCTION public.panel_checklist_guard_legacy()
RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF public.panel_checklist_config_version('envase',NEW.day) IS NOT NULL THEN RAISE EXCEPTION 'Checklist configurado nesta data; atualize o Portal antes de enviar' USING ERRCODE='22023';END IF;RETURN NEW;
END$$;
CREATE TRIGGER panel_checklist_guard_legacy_check BEFORE INSERT ON public.panel_monitor_checks FOR EACH ROW EXECUTE FUNCTION public.panel_checklist_guard_legacy();
CREATE TRIGGER panel_checklist_guard_legacy_stage BEFORE INSERT ON public.panel_monitor_stage_reports FOR EACH ROW EXECUTE FUNCTION public.panel_checklist_guard_legacy();

CREATE FUNCTION public.panel_checklist_config_state(target_sector text,target_day date,target_shift text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE vid uuid; prior public.panel_checklist_versions; run public.panel_checklist_runs; items jsonb; mode text; editor boolean; latest jsonb; roster jsonb;
BEGIN
 IF NOT public.panel_checklist_config_inspect(target_sector,target_shift) THEN RAISE EXCEPTION 'Operador ou gestão do turno necessária' USING ERRCODE='42501';END IF;
 IF target_day IS NULL OR NOT isfinite(target_day) OR target_day>public.panel_checklist_config_current_day()+1 THEN RAISE EXCEPTION 'Data inválida' USING ERRCODE='22023';END IF;
 editor:=public.panel_checklist_config_manage(target_sector);
 SELECT * INTO run FROM public.panel_checklist_runs WHERE sector=target_sector AND day=target_day AND shift=target_shift AND voided_at IS NULL;
 vid:=coalesce(run.version_id,public.panel_checklist_config_version(target_sector,target_day));
 mode:=CASE WHEN vid IS NULL AND target_sector='envase' THEN 'legacy' WHEN vid IS NULL THEN 'blank' ELSE 'configured' END;
 SELECT coalesce(jsonb_agg(jsonb_build_object('item',e.item,'slot',e.slot,'key',e.item_key)),'[]') INTO items FROM public.panel_checklist_config_expect(vid,target_shift) e;
 IF editor THEN
 SELECT * INTO prior FROM public.panel_checklist_versions WHERE sector=target_sector ORDER BY effective_day DESC NULLS LAST,created_at DESC,id DESC LIMIT 1;
 latest:=jsonb_build_object('id',prior.id,'effectiveDay',prior.effective_day,'items',prior.items);
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',s.registration,'name',s.full_name) ORDER BY s.full_name,s.registration),'[]') INTO roster FROM public.panel_staff s WHERE s.sector=target_sector AND s.shift=target_shift;
 RETURN jsonb_build_object('mode',mode,'version',vid,'expected',items,'editor',latest,'roster',roster,'runId',run.id,'finalizedAt',run.finalized_at,'lead',public.panel_checklist_config_lead(target_sector,target_shift),
 'stages',coalesce((SELECT jsonb_agg(jsonb_build_object('id',r.id,'stage',r.stage,'slot',r.slot,'rows',r.rows,'by',r.inspector_name,'sentAt',r.sent_at)) FROM public.panel_checklist_stage_records r WHERE r.run_id=run.id AND r.voided_at IS NULL),'[]'));
END$$;

-- Validate independently on the server: template, expected row keys, numeric goals, crew and attribution.
CREATE FUNCTION public.panel_checklist_config_send(target_sector text,target_day date,target_shift text,target_version uuid,target_stage text,target_slot integer,target_rows jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE vid uuid; run public.panel_checklist_runs; prior public.panel_checklist_stage_records; expected integer; x jsonb; def jsonb; normal jsonb:='[]'; crew jsonb; clean_crew jsonb; who text; who_name text; v numeric; goal numeric; status text; inspected timestamptz; start_at timestamptz; actor_label text; leader_label text; new_id uuid;
BEGIN
 IF NOT public.panel_checklist_config_inspect(target_sector,target_shift) THEN RAISE EXCEPTION 'Gestão ou operador do turno necessário' USING ERRCODE='42501';END IF;
 IF target_day IS NULL OR NOT isfinite(target_day) OR target_day>public.panel_checklist_config_current_day() OR target_stage NOT IN ('e','h','s') OR target_slot IS NULL OR jsonb_typeof(target_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(target_rows)>250 OR pg_column_size(target_rows)>500000 THEN RAISE EXCEPTION 'Etapa incompleta ou inválida' USING ERRCODE='22023';END IF;
 PERFORM pg_advisory_xact_lock(950504,hashtext(target_sector));
 PERFORM pg_advisory_xact_lock(950505,hashtext(target_sector||':'||target_day||':'||target_shift));
 SELECT * INTO run FROM public.panel_checklist_runs WHERE sector=target_sector AND day=target_day AND shift=target_shift AND voided_at IS NULL;
 vid:=coalesce(run.version_id,public.panel_checklist_config_version(target_sector,target_day));
 IF vid IS NULL OR vid IS DISTINCT FROM target_version THEN RAISE EXCEPTION 'Versão do checklist alterada; atualize' USING ERRCODE='40001';END IF;
 SELECT count(*) INTO expected FROM public.panel_checklist_config_expect(vid,target_shift) e WHERE e.item->>'stage'=target_stage AND e.slot=target_slot;
 IF expected=0 OR jsonb_array_length(target_rows)<>expected OR (SELECT count(DISTINCT q->>'key') FROM jsonb_array_elements(target_rows) q)<>expected THEN RAISE EXCEPTION 'Preencha todos os itens desta etapa' USING ERRCODE='22023';END IF;
 start_at:=(target_day+make_time(CASE target_shift WHEN 'A' THEN 6 WHEN 'B' THEN 14 ELSE 22 END,0,0)) AT TIME ZONE 'America/Campo_Grande';
 FOR x IN SELECT value FROM jsonb_array_elements(target_rows)
 LOOP
 SELECT e.item INTO def FROM public.panel_checklist_config_expect(vid,target_shift) e WHERE e.item->>'stage'=target_stage AND e.slot=target_slot AND e.item_key=x->>'key';
 IF def IS NULL OR length(coalesce(x->>'note',''))>1000 THEN RAISE EXCEPTION 'Item inválido' USING ERRCODE='22023';END IF;
 inspected:=(x->>'inspectionAt')::timestamptz;
 IF inspected IS NULL OR NOT isfinite(inspected) OR inspected<start_at-interval '12 hours' OR inspected>start_at+interval '24 hours' OR inspected>now()+interval '5 minutes' THEN RAISE EXCEPTION 'Horário de inspeção inválido' USING ERRCODE='22023';END IF;
 v:=NULL;goal:=NULL;
 IF def->>'kind'='quantity' THEN
  IF coalesce(x->>'value','') !~ '^[0-9]{1,15}$' THEN RAISE EXCEPTION 'Quantidade inválida' USING ERRCODE='22023';END IF;
  v:=(x->>'value')::numeric;goal:=(def->>'goal')::numeric;status:=CASE WHEN v<goal THEN 'Abaixo da meta' ELSE 'Meta atingida' END;
 ELSE status:=x->>'status';IF status IS NULL OR status NOT IN ('OK','Não OK') THEN RAISE EXCEPTION 'Resposta inválida' USING ERRCODE='22023';END IF;END IF;
 IF status IN ('Não OK','Abaixo da meta') AND nullif(btrim(x->>'note'),'') IS NULL THEN RAISE EXCEPTION 'Justificativa obrigatória' USING ERRCODE='22023';END IF;
 crew:=coalesce(x->'crew','[]');
 IF jsonb_typeof(crew) IS DISTINCT FROM 'array' OR jsonb_array_length(crew)>3 OR (def->>'area'<>'utilidades' AND jsonb_array_length(crew)<1) THEN RAISE EXCEPTION 'Equipe da área: 1 a 3 colaboradores' USING ERRCODE='22023';END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',s.registration,'name',s.full_name) ORDER BY s.registration),'[]') INTO clean_crew FROM public.panel_staff s WHERE s.sector=target_sector AND s.shift=target_shift AND s.registration IN (SELECT value FROM jsonb_array_elements_text(crew));
 IF jsonb_array_length(clean_crew)<>jsonb_array_length(crew) THEN RAISE EXCEPTION 'Colaborador não pertence ao turno ou duplicado' USING ERRCODE='22023';END IF;
 who:=NULL;who_name:=NULL;
 IF status IN ('Não OK','Abaixo da meta') AND def->>'area'<>'utilidades' THEN
  IF x->>'responsibleId' IS NULL OR x->>'responsibleId'='' THEN RAISE EXCEPTION 'Indique o responsável ou A identificar' USING ERRCODE='22023';END IF;
  IF x->>'responsibleId'<>'__a_identificar__' THEN
   who:=x->>'responsibleId';SELECT q->>'name' INTO who_name FROM jsonb_array_elements(clean_crew) q WHERE q->>'id'=who;
   IF who_name IS NULL THEN RAISE EXCEPTION 'Responsável fora da equipe' USING ERRCODE='22023';END IF;
  END IF;
 END IF;
 normal:=normal||jsonb_build_array(jsonb_build_object('key',x->>'key','activity',def->>'id','label',def->>'label','area',def->>'area','group',def->>'group','stage',target_stage,'slot',target_slot,'status',status,'value',v,'goal',goal,'note',CASE WHEN status IN ('Não OK','Abaixo da meta') THEN btrim(x->>'note') END,'responsibleId',who,'responsibleName',who_name,'crew',clean_crew,'inspectionAt',inspected));
 END LOOP;
 SELECT jsonb_agg(q ORDER BY q->>'key') INTO normal FROM jsonb_array_elements(normal) q;
 IF run.id IS NOT NULL THEN
  SELECT * INTO prior FROM public.panel_checklist_stage_records WHERE run_id=run.id AND stage=target_stage AND slot=target_slot AND voided_at IS NULL;
  IF prior.id IS NOT NULL THEN
   IF prior.rows=normal THEN RETURN jsonb_build_object('id',prior.id,'sentAt',prior.sent_at,'runId',run.id);END IF;
   RAISE EXCEPTION 'Etapa já finalizada por outro operador; atualize' USING ERRCODE='23505';
  END IF;
  IF run.finalized_at IS NOT NULL THEN RAISE EXCEPTION 'Turno já finalizado' USING ERRCODE='23505';END IF;
 END IF;
 SELECT min(me.name) INTO actor_label FROM public.panel_team_members me WHERE user_id=auth.uid();
 SELECT coalesce(s.full_name,r.contact_name) INTO leader_label FROM public.panel_roster_slots r LEFT JOIN public.panel_staff s ON s.registration=r.registration WHERE r.sector=target_sector AND r.slot=target_shift;
 IF run.id IS NULL THEN INSERT INTO public.panel_checklist_runs(sector,day,shift,version_id,leader_name) VALUES(target_sector,target_day,target_shift,vid,leader_label) RETURNING * INTO run;END IF;
 INSERT INTO public.panel_checklist_stage_records(run_id,stage,slot,rows,inspector,inspector_name) VALUES(run.id,target_stage,target_slot,normal,auth.uid(),actor_label) RETURNING id INTO new_id;
 RETURN jsonb_build_object('id',new_id,'runId',run.id);
END$$;

CREATE FUNCTION public.panel_checklist_config_finish(target_sector text,target_day date,target_shift text,target_version uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE run public.panel_checklist_runs; actor_label text;
BEGIN
 IF NOT public.panel_checklist_config_inspect(target_sector,target_shift) THEN RAISE EXCEPTION 'Operador ou gestão do turno necessária' USING ERRCODE='42501';END IF;
 PERFORM pg_advisory_xact_lock(950505,hashtext(target_sector||':'||target_day||':'||target_shift));
 SELECT * INTO run FROM public.panel_checklist_runs WHERE sector=target_sector AND day=target_day AND shift=target_shift AND voided_at IS NULL;
 IF run.id IS NULL OR run.version_id IS DISTINCT FROM target_version OR NOT EXISTS(SELECT 1 FROM public.panel_checklist_config_expect(run.version_id,target_shift)) THEN RAISE EXCEPTION 'Nenhum checklist preenchido' USING ERRCODE='22023';END IF;
 IF run.finalized_at IS NOT NULL THEN RETURN run.id;END IF;
 IF EXISTS(SELECT 1 FROM public.panel_checklist_config_expect(run.version_id,target_shift) e WHERE NOT EXISTS(SELECT 1 FROM public.panel_checklist_stage_records r WHERE r.run_id=run.id AND r.voided_at IS NULL AND r.stage=e.item->>'stage' AND r.slot=e.slot)) THEN RAISE EXCEPTION 'Finalize as etapas pendentes antes de encerrar' USING ERRCODE='22023';END IF;
 SELECT min(name) INTO actor_label FROM public.panel_team_members WHERE user_id=auth.uid();
 UPDATE public.panel_checklist_runs SET finalized_at=clock_timestamp(),inspector=auth.uid(),inspector_name=actor_label WHERE id=run.id;
 RETURN run.id;
END$$;
-- Current schedule absence, evaluated in the actual sector rather than hardcoded Envase.
CREATE FUNCTION public.panel_checklist_config_absence(target_sector text,staff_id text,op_day date)
RETURNS text LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT CASE q.payload->>'type' WHEN 'off' THEN 'Folga' WHEN 'adjustment' THEN 'Folga de ajuste' WHEN 'bank' THEN 'Banco de horas' WHEN 'vacation' THEN 'Férias' WHEN 'medical' THEN 'Afastamento' WHEN 'shift' THEN
 CASE WHEN q.payload->>'shift'='G' AND extract(dow FROM op_day) IN (0,6) THEN 'Folga' WHEN q.payload->>'shift'='G' THEN null
 WHEN q.payload->>'cycle'='5x2' AND extract(dow FROM op_day)::text IN (q.payload->>'fixedDay',q.payload->>'extraDay') THEN 'Folga'
 WHEN q.payload->>'cycle'='6x2' AND mod(op_day-q.start_day,8)>=6 THEN 'Folga'
 WHEN q.payload->>'cycle'='4x2' AND mod(op_day-q.start_day,6)>=4 THEN 'Folga'
 WHEN q.payload->>'cycle'='4x1' AND mod(op_day-q.start_day,5)>=4 THEN 'Folga'
 WHEN q.payload->>'cycle'='4x3' AND mod(op_day-q.start_day,14) IN (4,5,6,7,11,12,13) THEN 'Folga' END END
 FROM (SELECT p.payload,CASE WHEN p.payload->>'start' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN (p.payload->>'start')::date END AS start_day
 FROM public.panel_schedule_public p WHERE p.sector=target_sector AND p.payload->>'employeeId'=staff_id
 AND p.payload->>'type' IN ('shift','off','adjustment','bank','vacation','medical','training') AND p.payload->>'start'<=op_day::text AND p.payload->>'end'>=op_day::text
 ORDER BY (coalesce(p.payload->>'cycle','')='') DESC,(coalesce(p.payload->>'teamSource','')='true') DESC,p.published_at DESC NULLS LAST,p.id DESC LIMIT 1) q;
$$;
CREATE FUNCTION public.panel_checklist_config_review(target_report uuid,target_key text,decision text)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE run public.panel_checklist_runs; item jsonb; existing bigint; old_decision text;
BEGIN
 SELECT * INTO run FROM public.panel_checklist_runs WHERE id=target_report;
 IF run.id IS NULL OR run.finalized_at IS NULL OR run.voided_at IS NOT NULL OR NOT public.panel_checklist_config_lead(run.sector,run.shift) THEN RAISE EXCEPTION 'Gestão do turno necessária' USING ERRCODE='42501';END IF;
 IF decision IS NULL OR decision NOT IN ('apply','waive') THEN RAISE EXCEPTION 'Decisão inválida' USING ERRCODE='22023';END IF;
 PERFORM pg_advisory_xact_lock(950505,hashtext(run.sector||':'||run.day||':'||run.shift));
 SELECT q INTO item FROM public.panel_checklist_stage_records s CROSS JOIN LATERAL jsonb_array_elements(s.rows) q WHERE s.run_id=run.id AND s.voided_at IS NULL AND q->>'key'=target_key;
 IF item IS NULL OR item->>'status' NOT IN ('Não OK','Abaixo da meta') OR item->>'responsibleId' IS NULL OR public.panel_checklist_config_absence(run.sector,item->>'responsibleId',run.day) IS NOT NULL THEN RAISE EXCEPTION 'Desvio sem responsável elegível' USING ERRCODE='22023';END IF;
 SELECT d.id,d.decision INTO existing,old_decision FROM public.panel_checklist_decisions d WHERE run_id=run.id AND item_key=target_key ORDER BY id DESC LIMIT 1;
 IF old_decision=decision THEN RETURN existing;END IF;
 INSERT INTO public.panel_checklist_decisions(run_id,item_key,decision,actor) VALUES(run.id,target_key,decision,auth.uid()) RETURNING id INTO existing;
 RETURN existing;
END$$;
CREATE FUNCTION public.panel_checklist_config_review_fiscal(target_report uuid,on_time boolean,well_recorded boolean,followed_up boolean)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE run public.panel_checklist_runs; inserted bigint;
BEGIN
 SELECT * INTO run FROM public.panel_checklist_runs WHERE id=target_report;
 IF run.id IS NULL OR run.finalized_at IS NULL OR run.voided_at IS NOT NULL OR run.inspector=auth.uid() OR NOT public.panel_checklist_config_lead(run.sector,run.shift) THEN RAISE EXCEPTION 'Revisão deve ser feita pela liderança do turno' USING ERRCODE='42501';END IF;
 IF on_time IS NULL OR well_recorded IS NULL THEN RAISE EXCEPTION 'Avaliação incompleta' USING ERRCODE='22023';END IF;
 INSERT INTO public.panel_checklist_review_flags(run_id,actor,timing,quality,followup) VALUES(run.id,auth.uid(),on_time,well_recorded,followed_up) RETURNING id INTO inserted;
 RETURN inserted;
END$$;
CREATE FUNCTION public.panel_checklist_config_month(target_sector text,target_month date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NOT (public.panel_checklist_config_lead(target_sector,'A') OR public.panel_checklist_config_lead(target_sector,'B') OR public.panel_checklist_config_lead(target_sector,'C')) THEN RAISE EXCEPTION 'Gestão do setor necessária' USING ERRCODE='42501';END IF;
 IF target_month IS NULL OR extract(day FROM target_month)<>1 THEN RAISE EXCEPTION 'Informe o mês' USING ERRCODE='22023';END IF;
 RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('id',r.id,'sector',r.sector,'day',r.day,'shift',r.shift,'inspector',r.inspector_name,'inspectorId',r.inspector,'leaderName',r.leader_name,'finalizedAt',r.finalized_at,'voidedAt',r.voided_at,'voidReason',r.void_reason,
 'inspectorAbsence',(SELECT public.panel_checklist_config_absence(r.sector,s.registration,r.day) FROM public.panel_staff s WHERE s.user_id=r.inspector AND s.sector=r.sector AND s.shift=r.shift LIMIT 1),
 'review',(SELECT jsonb_build_object('timing',f.timing,'quality',f.quality,'followup',f.followup) FROM public.panel_checklist_review_flags f WHERE f.run_id=r.id ORDER BY f.id DESC LIMIT 1),
 'conforms',(SELECT count(*) FROM public.panel_checklist_stage_records s CROSS JOIN LATERAL jsonb_array_elements(s.rows) x WHERE s.run_id=r.id AND s.voided_at IS NULL AND x->>'status' IN ('OK','Meta atingida')),
 'nonconforms',(SELECT count(*) FROM public.panel_checklist_stage_records s CROSS JOIN LATERAL jsonb_array_elements(s.rows) x WHERE s.run_id=r.id AND s.voided_at IS NULL AND x->>'status' IN ('Não OK','Abaixo da meta')),
 'rows',coalesce((SELECT jsonb_agg(x||jsonb_build_object('decision',(SELECT d.decision FROM public.panel_checklist_decisions d WHERE d.run_id=r.id AND d.item_key=x->>'key' ORDER BY d.id DESC LIMIT 1),
 'absence',coalesce((SELECT jsonb_object_agg(p->>'id',public.panel_checklist_config_absence(r.sector,p->>'id',r.day)) FILTER(WHERE public.panel_checklist_config_absence(r.sector,p->>'id',r.day) IS NOT NULL) FROM jsonb_array_elements(x->'crew') p),'{}'),
 'double',EXISTS(SELECT 1 FROM public.panel_monitor_training t WHERE t.registration=x->>'responsibleId' AND t.activity=x->>'activity' AND t.completed_at<=(x->>'inspectionAt')::timestamptz))
 ORDER BY CASE s.stage WHEN 'e' THEN 0 WHEN 'h' THEN 1 ELSE 2 END,CASE WHEN r.shift='C' AND s.slot BETWEEN 24 AND 35 THEN s.slot+48 ELSE s.slot END,x->>'label') 
 FROM public.panel_checklist_stage_records s CROSS JOIN LATERAL jsonb_array_elements(s.rows) x WHERE s.run_id=r.id AND s.voided_at IS NULL),'[]'))
 ORDER BY r.day DESC,r.shift,r.finalized_at DESC) FROM public.panel_checklist_runs r WHERE r.sector=target_sector AND r.day>=target_month AND r.day<(target_month+interval '1 month')::date AND r.finalized_at IS NOT NULL AND public.panel_checklist_config_lead(target_sector,r.shift)),'[]');
END$$;

REVOKE ALL ON FUNCTION public.panel_checklist_config_lead(text,text),public.panel_checklist_config_manage(text),public.panel_checklist_config_inspect(text,text),public.panel_checklist_config_current_day(),public.panel_checklist_config_version(text,date),public.panel_checklist_config_expect(uuid,text),public.panel_checklist_config_absence(text,text,date),public.panel_checklist_guard_legacy(),public.panel_checklist_config_access(text),public.panel_checklist_config_catalog(text),public.panel_checklist_config_publish(text,jsonb,uuid),public.panel_checklist_config_state(text,date,text),public.panel_checklist_config_send(text,date,text,uuid,text,integer,jsonb),public.panel_checklist_config_finish(text,date,text,uuid),public.panel_checklist_config_review(uuid,text,text),public.panel_checklist_config_review_fiscal(uuid,boolean,boolean,boolean),public.panel_checklist_config_month(text,date) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_checklist_config_access(text),public.panel_checklist_config_catalog(text),public.panel_checklist_config_publish(text,jsonb,uuid),public.panel_checklist_config_state(text,date,text),public.panel_checklist_config_send(text,date,text,uuid,text,integer,jsonb),public.panel_checklist_config_finish(text,date,text,uuid),public.panel_checklist_config_review(uuid,text,text),public.panel_checklist_config_review_fiscal(uuid,boolean,boolean,boolean),public.panel_checklist_config_month(text,date) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
