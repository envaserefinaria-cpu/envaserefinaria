BEGIN;
CREATE FUNCTION public.panel_training_plan_mine(target_sector text) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE result jsonb;
BEGIN
 IF auth.uid() IS NULL OR target_sector NOT IN ('envase','refinaria') THEN RAISE EXCEPTION 'Conta necessária' USING ERRCODE='42501';END IF;
 IF target_sector='envase' THEN
 SELECT coalesce(jsonb_agg(x || jsonb_build_object('actualCourseId',p.actual_course_id)),'[]'::jsonb) INTO result FROM jsonb_array_elements(public.panel_monitor_plan_mine()) x JOIN public.panel_monitor_planned_courses p ON p.id::text=x->>'id';
 ELSE
 SELECT coalesce(jsonb_agg(x || jsonb_build_object('actualCourseId',p.actual_course_id)),'[]'::jsonb) INTO result FROM jsonb_array_elements(public.panel_ref_monitor_plan_mine()) x JOIN public.panel_ref_monitor_planned_courses p ON p.id::text=x->>'id';
 END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.panel_training_plan_mine(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.panel_training_plan_mine(text) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;