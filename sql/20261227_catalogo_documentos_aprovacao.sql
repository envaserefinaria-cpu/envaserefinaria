BEGIN;
CREATE TABLE public.panel_training_document_requests(
 id uuid PRIMARY KEY, sector text NOT NULL CHECK(sector IN ('envase','refinaria')),
 source text NOT NULL CHECK(source IN ('po','lup','catalog')),
 title text NOT NULL CHECK(length(btrim(title)) BETWEEN 1 AND 150),
 activity_ids text[] NOT NULL DEFAULT '{}' CHECK(cardinality(activity_ids)<=200),
 file_name text NOT NULL CHECK(length(file_name) BETWEEN 1 AND 180),
 content_hash text NOT NULL CHECK(length(content_hash)=64),
 byte_count integer NOT NULL CHECK(byte_count BETWEEN 5 AND 6291456),
 pdf bytea,
 status text NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','approved','rejected')),
 submitted_by uuid NOT NULL, submitted_name text NOT NULL, submitted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 decided_by uuid, decided_name text, decided_at timestamptz, decision_note text,
 CHECK((status='pending' AND decided_by IS NULL AND decided_at IS NULL AND pdf IS NOT NULL) OR
 (status='approved' AND decided_by IS NOT NULL AND decided_at IS NOT NULL AND pdf IS NOT NULL) OR
 (status='rejected' AND decided_by IS NOT NULL AND decided_at IS NOT NULL AND pdf IS NULL)),
 CHECK(pdf IS NULL OR octet_length(pdf)=byte_count)
);
ALTER TABLE public.panel_training_document_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.panel_training_document_requests FROM PUBLIC,anon,authenticated;
CREATE INDEX panel_training_document_queue ON public.panel_training_document_requests(sector,status,submitted_at DESC);
CREATE TRIGGER panel_scoped_management_guard BEFORE INSERT OR UPDATE OR DELETE ON public.panel_training_document_requests FOR EACH ROW EXECUTE FUNCTION public.panel_sector_mutation_guard('sector');
CREATE FUNCTION public.panel_training_document_manager()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT coalesce(public.panel_management_actor_scope(auth.uid())->>'role'='management',false)
$$;
CREATE FUNCTION public.panel_training_document_actor_name(actor uuid)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT coalesce((SELECT min(m.name) FROM public.panel_team_members m WHERE m.user_id=actor),'Conta autenticada')
$$;
CREATE FUNCTION public.panel_training_document_submit(request_id uuid,target_sector text,source_kind text,training_title text,target_activities text[],file_name text,pdf_base64 text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid(); scope jsonb:=public.panel_management_actor_scope(actor); bytes bytea; hash text; canon text[]; normalized_title text:=btrim(training_title); normalized_file text:=btrim(file_name); prior public.panel_training_document_requests%rowtype; catalog jsonb; result_status text;
BEGIN
 IF actor IS NULL OR target_sector NOT IN ('envase','refinaria') OR scope->>'role' NOT IN ('management','operator') OR scope->>'role' IS NULL THEN RAISE EXCEPTION 'Conta aprovada necessária' USING ERRCODE='42501';END IF;
 IF scope->>'role'='management' THEN IF NOT public.panel_management_actor_can_write(actor,target_sector) THEN RAISE EXCEPTION 'Somente leitura neste setor' USING ERRCODE='42501';END IF;
 ELSIF scope->>'sector' IS DISTINCT FROM target_sector OR source_kind='catalog' THEN RAISE EXCEPTION 'Operação do próprio setor necessária' USING ERRCODE='42501';END IF;
 IF request_id IS NULL OR source_kind NOT IN ('po','lup','catalog') OR source_kind IS NULL OR length(coalesce(normalized_title,'')) NOT BETWEEN 1 AND 150 OR length(coalesce(normalized_file,'')) NOT BETWEEN 1 AND 180 OR normalized_file!~*'[.]pdf$'
 OR target_activities IS NULL OR cardinality(target_activities)>200 OR array_position(target_activities,NULL) IS NOT NULL OR
 length(coalesce(pdf_base64,'')) NOT BETWEEN 8 AND 8388608 THEN RAISE EXCEPTION 'Informe um PDF válido de até 6 MB' USING ERRCODE='22023';END IF;
 SELECT coalesce(array_agg(DISTINCT a ORDER BY a),'{}') INTO canon FROM unnest(target_activities) a;
 IF source_kind<>'catalog' AND cardinality(canon)<>0 THEN RAISE EXCEPTION 'Proposta operacional não altera vínculos de atividades' USING ERRCODE='22023';END IF;
 bytes:=decode(pdf_base64,'base64'); IF octet_length(bytes) NOT BETWEEN 5 AND 6291456 OR substring(bytes FROM 1 FOR 5)<>convert_to('%PDF-','UTF8') THEN RAISE EXCEPTION 'Arquivo não é PDF válido ou excede 6 MB' USING ERRCODE='22023';END IF;
 hash:=encode(sha256(bytes),'hex');
 PERFORM pg_advisory_xact_lock(hashtextextended('training-doc:'||request_id::text,0));
 SELECT * INTO prior FROM public.panel_training_document_requests WHERE id=request_id;
 IF prior.id IS NOT NULL THEN
  IF prior.submitted_by IS DISTINCT FROM actor OR prior.sector IS DISTINCT FROM target_sector OR prior.source IS DISTINCT FROM source_kind OR prior.title IS DISTINCT FROM normalized_title OR prior.activity_ids IS DISTINCT FROM canon OR prior.content_hash IS DISTINCT FROM hash THEN RAISE EXCEPTION 'Solicitação reutilizada com dados diferentes' USING ERRCODE='22023';END IF;
  RETURN jsonb_build_object('id',prior.id,'status',prior.status);
 END IF;
 IF source_kind='catalog' THEN
  IF NOT public.panel_training_document_manager() THEN RAISE EXCEPTION 'Gestão necessária' USING ERRCODE='42501';END IF;
  IF target_sector='envase' THEN catalog:=public.panel_monitor_training_catalog();ELSE catalog:=public.panel_ref_monitor_training_catalog();END IF;
  IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(catalog) x WHERE x->>'title'=normalized_title AND x->'activityIds'=to_jsonb(canon)) THEN RAISE EXCEPTION 'Treinamento não encontrado no catálogo' USING ERRCODE='22023';END IF;
  result_status:='approved';
 ELSE result_status:='pending';END IF;
 INSERT INTO public.panel_training_document_requests(id,sector,source,title,activity_ids,file_name,content_hash,byte_count,pdf,status,submitted_by,submitted_name,decided_by,decided_name,decided_at)
 VALUES(request_id,target_sector,source_kind,normalized_title,canon,normalized_file,hash,octet_length(bytes),bytes,result_status,actor,public.panel_training_document_actor_name(actor),
 CASE WHEN result_status='approved' THEN actor END,CASE WHEN result_status='approved' THEN public.panel_training_document_actor_name(actor) END,CASE WHEN result_status='approved' THEN clock_timestamp() END);
 RETURN jsonb_build_object('id',request_id,'status',result_status);
END $$;
CREATE FUNCTION public.panel_training_document_review(target uuid,decision text,reason text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE row public.panel_training_document_requests%rowtype; actor uuid:=auth.uid();
BEGIN
 SELECT * INTO row FROM public.panel_training_document_requests WHERE id=target FOR UPDATE;
 IF row.id IS NULL OR NOT public.panel_management_actor_can_write(actor,row.sector) THEN RAISE EXCEPTION 'Gestão do setor necessária' USING ERRCODE='42501';END IF;
 IF decision NOT IN ('approved','rejected') OR decision IS NULL OR length(coalesce(reason,''))>1000 OR (decision='rejected' AND nullif(btrim(reason),'') IS NULL) THEN RAISE EXCEPTION 'Informe a decisão e justificativa para rejeição' USING ERRCODE='22023';END IF;
 IF row.status=decision THEN RETURN jsonb_build_object('id',row.id,'status',row.status);END IF;
 IF row.status<>'pending' THEN RAISE EXCEPTION 'Solicitação já revisada' USING ERRCODE='22023';END IF;
 IF decision='approved' THEN
  -- Approval adds only a reusable catalog title, never links competencies, changes a prior template or creates attendance.
  IF row.sector='envase' THEN INSERT INTO public.panel_monitor_training_templates(title,activities,created_by) VALUES(row.title,row.activity_ids,actor) ON CONFLICT(title,activities) DO NOTHING;
  ELSE INSERT INTO public.panel_ref_monitor_training_templates(title,activities,created_by) VALUES(row.title,row.activity_ids,actor) ON CONFLICT(title,activities) DO NOTHING;END IF;
 END IF;
 UPDATE public.panel_training_document_requests SET status=decision,decided_by=actor,decided_name=public.panel_training_document_actor_name(actor),decided_at=clock_timestamp(),decision_note=nullif(btrim(reason),''),pdf=CASE WHEN decision='rejected' THEN NULL ELSE pdf END WHERE id=target;
 RETURN jsonb_build_object('id',target,'status',decision);
END $$;
CREATE FUNCTION public.panel_training_document_list(target_sector text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NOT public.panel_training_document_manager() OR target_sector NOT IN ('envase','refinaria') THEN RAISE EXCEPTION 'Gestão necessária' USING ERRCODE='42501';END IF;
 RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('id',d.id,'source',d.source,'title',d.title,'activityIds',d.activity_ids,'fileName',d.file_name,'byteCount',d.byte_count,'status',d.status,'submittedName',d.submitted_name,'submittedAt',d.submitted_at,'decidedName',d.decided_name,'decidedAt',d.decided_at,'decisionNote',d.decision_note) ORDER BY d.submitted_at DESC) FROM public.panel_training_document_requests d WHERE d.sector=target_sector),'[]');
END $$;
CREATE FUNCTION public.panel_training_document_download(target uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE row public.panel_training_document_requests%rowtype;
BEGIN
 IF NOT public.panel_training_document_manager() THEN RAISE EXCEPTION 'Gestão necessária' USING ERRCODE='42501';END IF;
 SELECT * INTO row FROM public.panel_training_document_requests WHERE id=target AND status IN ('pending','approved');
 IF row.pdf IS NULL THEN RAISE EXCEPTION 'Documento indisponível' USING ERRCODE='42501';END IF;
 RETURN jsonb_build_object('id',row.id,'fileName',row.file_name,'pdfBase64',encode(row.pdf,'base64'));
END $$;
REVOKE ALL ON FUNCTION public.panel_training_document_manager(),public.panel_training_document_actor_name(uuid),public.panel_training_document_submit(uuid,text,text,text,text[],text,text),public.panel_training_document_review(uuid,text,text),public.panel_training_document_list(text),public.panel_training_document_download(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_training_document_submit(uuid,text,text,text,text[],text,text),public.panel_training_document_review(uuid,text,text),public.panel_training_document_list(text),public.panel_training_document_download(uuid) TO authenticated;
NOTIFY pgrst,'reload schema';COMMIT;