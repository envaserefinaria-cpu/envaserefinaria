BEGIN;
-- Reset configured checklists with the existing leadership verifier, without deleting history.
CREATE FUNCTION public.panel_checklist_config_void(target_sector text,target_day date,target_shift text,target_run uuid,target_stage_id uuid,reason_text text,pin text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE v_actor uuid:=auth.uid(); run public.panel_checklist_runs; replaced public.panel_checklist_runs; stage_row public.panel_checklist_stage_records; verifier_text text; failures_now integer; ts timestamptz;
BEGIN
 IF v_actor IS NULL OR NOT public.panel_checklist_config_lead(target_sector,target_shift) THEN RAISE EXCEPTION 'Somente liderança autorizada do turno' USING ERRCODE='42501';END IF;
 IF target_day IS NULL OR target_day>public.panel_checklist_config_current_day() OR target_run IS NULL OR length(btrim(coalesce(reason_text,''))) NOT BETWEEN 4 AND 400 THEN RETURN jsonb_build_object('status','invalid');END IF;
 SELECT verifier INTO verifier_text FROM public.panel_monitor_reset_secret WHERE singleton;
 IF verifier_text IS NULL THEN RETURN jsonb_build_object('status','unavailable');END IF;
 PERFORM pg_advisory_xact_lock(950501,hashtext(v_actor::text)); ts:=clock_timestamp();
 INSERT INTO public.panel_monitor_reset_limits(actor,started_at,failures) VALUES(v_actor,ts,0) ON CONFLICT(actor) DO UPDATE SET
 started_at=CASE WHEN public.panel_monitor_reset_limits.started_at<=ts-interval '15 minutes' THEN ts ELSE public.panel_monitor_reset_limits.started_at END,
 failures=CASE WHEN public.panel_monitor_reset_limits.started_at<=ts-interval '15 minutes' THEN 0 ELSE public.panel_monitor_reset_limits.failures END RETURNING failures INTO failures_now;
 IF failures_now>=5 THEN RETURN jsonb_build_object('status','locked');END IF;
 IF pin IS NULL OR pin !~ '^[0-9]{4,12}$' OR extensions.crypt(pin,verifier_text) IS DISTINCT FROM verifier_text THEN
 UPDATE public.panel_monitor_reset_limits SET failures=failures+1 WHERE actor=auth.uid();
 RETURN jsonb_build_object('status',CASE WHEN failures_now=4 THEN 'locked' ELSE 'bad_pin' END);END IF;
 PERFORM pg_advisory_xact_lock(950505,hashtext(target_sector||':'||target_day||':'||target_shift));
 SELECT * INTO run FROM public.panel_checklist_runs WHERE sector=target_sector AND day=target_day AND shift=target_shift AND voided_at IS NULL;
 IF run.id IS DISTINCT FROM target_run THEN RETURN jsonb_build_object('status','stale');END IF;
 IF target_stage_id IS NOT NULL THEN
 SELECT * INTO stage_row FROM public.panel_checklist_stage_records WHERE id=target_stage_id AND run_id=run.id AND stage='h' AND voided_at IS NULL;
 IF stage_row.id IS NULL THEN RETURN jsonb_build_object('status','stale');END IF;
 END IF;
 ts:=clock_timestamp();
 UPDATE public.panel_checklist_runs SET voided_at=ts,voided_by=v_actor,void_reason=btrim(reason_text) WHERE id=run.id;
 IF target_stage_id IS NOT NULL THEN
 -- A new revision preserves every original row and decision except the selected hour.
 INSERT INTO public.panel_checklist_runs(sector,day,shift,version_id,leader_name) VALUES(run.sector,run.day,run.shift,run.version_id,run.leader_name) RETURNING * INTO replaced;
 INSERT INTO public.panel_checklist_stage_records(run_id,stage,slot,rows,inspector,inspector_name,sent_at)
 SELECT replaced.id,s.stage,s.slot,s.rows,s.inspector,s.inspector_name,s.sent_at FROM public.panel_checklist_stage_records s
 WHERE s.run_id=run.id AND s.voided_at IS NULL AND s.id<>target_stage_id;
 INSERT INTO public.panel_checklist_decisions(run_id,item_key,decision,actor,decided_at)
 SELECT replaced.id,d.item_key,d.decision,d.actor,d.decided_at FROM public.panel_checklist_decisions d WHERE d.run_id=run.id
 AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(stage_row.rows) q WHERE q->>'key'=d.item_key);
 END IF;
 DELETE FROM public.panel_monitor_reset_limits WHERE actor=auth.uid();
 RETURN jsonb_build_object('status','ok','resetAt',ts,'runId',replaced.id);
END$$;
REVOKE ALL ON FUNCTION public.panel_checklist_config_void(text,date,text,uuid,uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_checklist_config_void(text,date,text,uuid,uuid,text,text) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
