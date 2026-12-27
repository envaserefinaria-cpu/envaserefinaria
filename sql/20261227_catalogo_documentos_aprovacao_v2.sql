BEGIN;
ALTER TABLE public.panel_training_document_requests ADD COLUMN submitted_shift text CHECK(submitted_shift IN ('A','B','C','G')), ADD COLUMN approved_machine_ids text[], ADD COLUMN approved_general boolean;
CREATE FUNCTION public.panel_training_document_snapshot_shift()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 SELECT CASE WHEN count(DISTINCT m.shift)=1 THEN min(m.shift) END INTO NEW.submitted_shift FROM public.panel_team_members m WHERE m.user_id=NEW.submitted_by AND m.sector=NEW.sector AND m.shift IN ('A','B','C','G');
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.panel_training_document_snapshot_shift() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER panel_training_document_shift BEFORE INSERT ON public.panel_training_document_requests FOR EACH ROW EXECUTE FUNCTION public.panel_training_document_snapshot_shift();
CREATE FUNCTION public.panel_training_document_notify()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NEW.status='pending' THEN
 INSERT INTO public.panel_notices(recipient_id,sender_id,kind,sector,subject,body,expires_at)
 SELECT p.user_id,NEW.submitted_by,'message',NULL,'Documento aguardando aprovação',
 left(NEW.title,150)||' · '||CASE NEW.sector WHEN 'envase' THEN 'Envase' ELSE 'Refinaria' END||coalesce(' · Turno '||NEW.submitted_shift,'')||'. Abra Gestão > Treinamentos > Catálogo para conferir o PDF, selecionar a máquina e decidir. A primeira decisão é definitiva.',clock_timestamp()+interval '3 days'
 FROM public.panel_profiles p
 WHERE public.panel_management_actor_can_write(p.user_id,NEW.sector)
 AND (public.panel_management_actor_scope(NEW.submitted_by)->>'role'<>'management' OR public.panel_management_actor_can_write(NEW.submitted_by,public.panel_scope_resolve_profile(p.user_id)));
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.panel_training_document_notify() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER panel_training_document_notify AFTER INSERT ON public.panel_training_document_requests FOR EACH ROW EXECUTE FUNCTION public.panel_training_document_notify();
CREATE FUNCTION public.panel_training_document_review_v2(target uuid,decision text,reason text,target_machines text[],general_training boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE row public.panel_training_document_requests%rowtype; actor uuid:=auth.uid(); canonical text[]; merged text[]; rec_key text; prior public.panel_training_machine_links%rowtype;
BEGIN
 SELECT * INTO row FROM public.panel_training_document_requests WHERE id=target FOR UPDATE;
 IF row.id IS NULL OR NOT public.panel_management_actor_can_write(actor,row.sector) THEN RAISE EXCEPTION 'Gestão do setor necessária' USING ERRCODE='42501';END IF;
 IF decision NOT IN ('approved','rejected') OR decision IS NULL OR length(coalesce(reason,''))>1000 OR (decision='rejected' AND nullif(btrim(reason),'') IS NULL) THEN RAISE EXCEPTION 'Informe a decisão e justificativa para rejeição' USING ERRCODE='22023';END IF;
 IF row.status=decision AND row.decided_by=actor THEN RETURN jsonb_build_object('id',row.id,'status',row.status,'decidedName',row.decided_name);END IF;
 IF row.status<>'pending' THEN RAISE EXCEPTION 'Solicitação já revisada' USING ERRCODE='22023';END IF;
 IF decision='approved' THEN
  IF target_machines IS NULL OR general_training IS NULL THEN RAISE EXCEPTION 'Selecione as máquinas ou treinamento geral' USING ERRCODE='22023';END IF;
  canonical:=public.panel_training_machine_canonical(row.sector,target_machines);
  IF row.sector='envase' AND EXISTS(SELECT 1 FROM unnest(canonical) x WHERE x NOT IN ('sopradora','enchedora','rotuladora','encaixotadora','paletizador','robopac')) THEN RAISE EXCEPTION 'Selecione uma das seis máquinas de treinamento do Envase' USING ERRCODE='22023';END IF;
  IF (general_training AND cardinality(canonical)<>0) OR (NOT general_training AND cardinality(canonical)=0) THEN RAISE EXCEPTION 'Selecione a máquina ou confirme treinamento geral' USING ERRCODE='22023';END IF;
  rec_key:=public.panel_training_machine_key(row.title,row.activity_ids);
  PERFORM pg_advisory_xact_lock(hashtextextended(row.sector||':template:'||rec_key,0));
  SELECT * INTO prior FROM public.panel_training_machine_links l WHERE l.sector=row.sector AND l.kind='template' AND l.record_key=rec_key FOR UPDATE;
  IF prior.record_key IS NOT NULL AND (prior.title IS DISTINCT FROM row.title OR prior.activities IS DISTINCT FROM row.activity_ids) THEN RAISE EXCEPTION 'Identificador de treinamento reutilizado' USING ERRCODE='22023';END IF;
  SELECT coalesce(array_agg(DISTINCT x ORDER BY x),'{}') INTO merged FROM unnest(coalesce(prior.machines,'{}')||canonical) x;
  IF cardinality(merged)>50 THEN RAISE EXCEPTION 'Limite de máquinas por treinamento atingido' USING ERRCODE='22023';END IF;
  INSERT INTO public.panel_training_machine_links(sector,kind,record_key,title,activities,machines,updated_by) VALUES(row.sector,'template',rec_key,row.title,row.activity_ids,merged,actor)
  ON CONFLICT(sector,kind,record_key) DO UPDATE SET machines=EXCLUDED.machines,updated_at=clock_timestamp(),updated_by=EXCLUDED.updated_by WHERE public.panel_training_machine_links.machines IS DISTINCT FROM EXCLUDED.machines;
  UPDATE public.panel_training_document_requests SET approved_machine_ids=canonical,approved_general=general_training WHERE id=target;
  -- Approval adds only a reusable catalog title, never links competencies, changes a prior template or creates attendance.
  IF row.sector='envase' THEN INSERT INTO public.panel_monitor_training_templates(title,activities,created_by) VALUES(row.title,row.activity_ids,actor) ON CONFLICT(title,activities) DO NOTHING;
  ELSE INSERT INTO public.panel_ref_monitor_training_templates(title,activities,created_by) VALUES(row.title,row.activity_ids,actor) ON CONFLICT(title,activities) DO NOTHING;END IF;
 END IF;
 UPDATE public.panel_training_document_requests SET status=decision,decided_by=actor,decided_name=public.panel_training_document_actor_name(actor),decided_at=clock_timestamp(),decision_note=nullif(btrim(reason),''),pdf=CASE WHEN decision='rejected' THEN NULL ELSE pdf END WHERE id=target;
 RETURN jsonb_build_object('id',target,'status',decision,'decidedName',public.panel_training_document_actor_name(actor));
END $$;

CREATE OR REPLACE FUNCTION public.panel_training_document_list(target_sector text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NOT public.panel_training_document_manager() OR target_sector NOT IN ('envase','refinaria') THEN RAISE EXCEPTION 'Gestão necessária' USING ERRCODE='42501';END IF;
 RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('id',d.id,'source',d.source,'title',d.title,'activityIds',d.activity_ids,'fileName',d.file_name,'byteCount',d.byte_count,'status',d.status,'submittedName',d.submitted_name,'submittedShift',d.submitted_shift,'machineIds',d.approved_machine_ids,'generalTraining',d.approved_general,'canReview',d.status='pending' AND public.panel_management_actor_can_write(auth.uid(),d.sector),'submittedAt',d.submitted_at,'decidedName',d.decided_name,'decidedAt',d.decided_at,'decisionNote',d.decision_note) ORDER BY d.submitted_at DESC) FROM public.panel_training_document_requests d WHERE d.sector=target_sector),'[]');
END $$;

REVOKE ALL ON FUNCTION public.panel_training_document_review(uuid,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.panel_training_document_review_v2(uuid,text,text,text[],boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_training_document_review_v2(uuid,text,text,text[],boolean) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
