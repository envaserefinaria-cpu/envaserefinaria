function patchAttendance(s){
function rep(a,b){if(!s.includes(a))throw Error('Âncora ausente: '+a.slice(0,90));s=s.replace(a,b)}
rep("supabaseClient.rpc('panel_monitor_plan_mine')","supabaseClient.rpc('panel_training_plan_mine',{target_sector:'envase'})");
rep("supabaseClient.rpc('panel_ref_monitor_plan_mine')","supabaseClient.rpc('panel_training_plan_mine',{target_sector:'refinaria'})");
rep("plans.filter(t=>t.status==='scheduled'&&!t.seenAt).length","plans.filter(t=>t.status==='scheduled'&&t.personStatus==='scheduled'&&!data.some(c=>c._sector===t._sector&&String(c.id)===String(t.actualCourseId))&&(!t.seenAt||Date.parse(t.plannedAt)<=Date.now())).length");
rep("for(const t of plans){\n  const card=noticeElement", "for(const t of plans){\n  if(t.actualCourseId&&data.some(c=>c._sector===t._sector&&String(c.id)===String(t.actualCourseId)))continue;\n  const card=noticeElement");
rep("for(const act of t.activities)","for(const act of (t.activities||[]))");
rep("for(const activity of t.activities)","for(const activity of (t.activities||[]))");
rep("if(t.status==='scheduled'){card.append(noticeElement('p','Confirme que recebeu a programação. Isso ainda não confirma presença nem altera a nota.','training-meta'),ackButton(t,'plan'));}",`if(t.status==='scheduled'&&t.personStatus==='scheduled'){
   if(Date.parse(t.plannedAt)>Date.now())card.append(noticeElement('p','Confirme que recebeu a programação. A validação de presença estará disponível após o horário marcado.','training-meta'),ackButton(t,'plan'));
   else{
    card.append(noticeElement('p','Confirme somente se você realmente recebeu e realizou este treinamento. O aceite registra sua presença e capacitação automaticamente.','training-meta'));
    const actions=noticeElement('div','','profile-actions'),confirm=noticeElement('button','Confirmo que recebi o treinamento','btn primary'),reject=noticeElement('button','Não participei / não reconheço','btn'),feedback=noticeElement('p','');confirm.type=reject.type='button';feedback.setAttribute('role','status');
    const reason=document.createElement('textarea');reason.maxLength=1000;reason.rows=3;reason.placeholder='Informe o motivo';reason.hidden=true;reason.setAttribute('aria-label','Justificativa de não participação');reason.style.width='100%';
    const reply=async(answer,note)=>{confirm.disabled=reject.disabled=reason.disabled=true;feedback.textContent='Registrando sua resposta…';let result;
     try{result=await supabaseClient.rpc(t._sector==='refinaria'?'panel_ref_monitor_plan_attendance_reply':'panel_monitor_plan_attendance_reply',{target:t.id,staff:t.registration,answer,reason:note});}catch{result={error:true};}
     if(accessProfile!==profile||!card.isConnected)return;if(result.error||result.data!==answer){feedback.textContent='Não foi possível registrar a resposta. Atualize e tente novamente.';confirm.disabled=reject.disabled=reason.disabled=false;return;}
     await loadMyTrainings();};
    confirm.onclick=()=>{if(window.confirm('Você confirma que realmente participou e recebeu este treinamento?'))void reply('confirmed',null);};
    reject.onclick=()=>{if(reason.hidden){reason.hidden=false;reason.focus();reject.textContent='Enviar justificativa';return;}if(!reason.value.trim()){feedback.textContent='Informe a justificativa.';reason.focus();return;}void reply('contested',reason.value.trim());};
    actions.append(confirm,reject);card.append(reason,actions,feedback);
   }
  }`);
rep("groupNumber(ready,'a finalizar','a finalizar')","groupNumber(ready,'aguardando participantes','aguardando participantes')");
rep("ready?'A finalizar'","ready?(c.people.filter(p=>p.status==='present').length+'/'+c.people.length+' presenças validadas')");
rep("(ready?'<p class=\"mut\">Marque somente os colaboradores que realmente participaram.</p>':scheduled?'<p class=\"mut\">A presença será liberada após o horário programado.</p>':'')","(ready?'<p class=\"mut\">Cada colaborador confirma a própria participação pelo perfil. As presenças entram automaticamente no realizado e na capacitação.</p>':scheduled?'<p class=\"mut\">A confirmação de presença será liberada após o horário programado.</p>':'')");
rep("(ready?'<label class=\"training-choice\"><input type=\"checkbox\" data-plan-present=\"'+esc(c.id)+'\" value=\"'+esc(p.registration)+'\"><span>Participou do treinamento</span></label>':closed?'<p>'+ (p.status==='present'?'✅ Presente':'Não participou')+'</p>':'')","'<p>'+ (p.status==='present'?'✅ Presença validada':p.status==='absent'?'Não participou / contestou':ready?'Aguardando confirmação de presença':'Aguardando horário')+'</p>'");
const extraStart=s.indexOf("     (ready?'<label class=\"training-field\">Realização efetiva");
if(extraStart<0)throw Error('finalizar UI ausente');const extraEnd=s.indexOf("     (scheduled?'<button",extraStart);s=s.slice(0,extraStart)+s.slice(extraEnd);
rep("(scheduled?'<button type=\"button\" class=\"g\" data-plan-cancel=", "(scheduled&&!c.actualCourseId?'<button type=\"button\" class=\"g\" data-plan-cancel=");
const start=s.indexOf("   for(const b of plans.querySelectorAll('[data-plan-complete]'))"),end=s.indexOf("   for(const b of plans.querySelectorAll('[data-plan-cancel]'))",start);if(start<0||end<0)throw Error('handler antigo ausente');s=s.slice(0,start)+s.slice(end);
rep("Treinamento programado. Avisos enviados para confirmação de recebimento.","Treinamento programado. Cada participante confirmará a presença pelo perfil após o horário marcado.");
rep("Treinamento programado. Aguardando a confirmação de recebimento dos avisos.","Treinamento programado. Aguardando confirmação individual de presença.");
rep("void (async()=>{await loadMachineContext();if(live()){void loadCourses();void loadCatalog();}})();",`let attendanceRefreshing=false,attendanceMinute=Math.floor(Date.now()/60000);
  const safeAttendanceRefresh=()=>live()&&!document.hidden&&!home.hidden&&!saving&&listLoaded&&plansLoaded&&!home.querySelector('.training-machine-editor:not([hidden])')&&!(home.contains(document.activeElement)&&document.activeElement.matches('input,select,textarea,[contenteditable]'))&&!home.querySelector('button:disabled:not([id="mo-print-confirm"])')&&['done','plan','history'].includes(listTab);
  async function refreshAttendance(){
   if(!safeAttendanceRefresh()||attendanceRefreshing)return;
   attendanceRefreshing=true;const cv=courseTicket,pv=planTicket;
   try{
    const [courseResults,planResults]=await Promise.all([Promise.all(authorizedShifts.map(async t=>({shift:t,r:await rpc('panel_monitor_course_list',{target_shift:t})}))),Promise.all(authorizedShifts.map(async t=>({shift:t,r:await rpc('panel_monitor_plan_list',{target_shift:t})})))]);
    if(!safeAttendanceRefresh()||cv!==courseTicket||pv!==planTicket||[...courseResults,...planResults].some(x=>x.r.error||!Array.isArray(x.r.data)))return;
    const nextCourses=courseResults.flatMap(({shift,r})=>r.data.map(c=>({...c,shift}))).sort((a,b)=>Date.parse(b.sentAt)-Date.parse(a.sentAt)),nextPlans=planResults.flatMap(({shift,r})=>r.data.map(c=>({...c,shift}))).sort((a,b)=>Number(b.status==='scheduled')-Number(a.status==='scheduled')||Date.parse(b.plannedAt)-Date.parse(a.plannedAt));
    const changed=JSON.stringify(nextCourses)!==JSON.stringify(allCourses)||JSON.stringify(nextPlans)!==JSON.stringify(planRows),minute=Math.floor(Date.now()/60000);
    if(changed){await loadMachineContext();if(!safeAttendanceRefresh()||cv!==courseTicket||pv!==planTicket)return;allCourses=nextCourses;planRows=nextPlans;drawCourses();drawPlans();if(listTab==='history'&&person.value)void loadHistory();}
    else if(minute!==attendanceMinute&&listTab==='plan')drawPlans();attendanceMinute=minute;
   }finally{attendanceRefreshing=false;}
  }
  const attendanceTimer=setInterval(()=>{if(!live()){clearInterval(attendanceTimer);window.removeEventListener('focus',refreshAttendance);return;}void refreshAttendance();},15000);
  window.addEventListener('focus',refreshAttendance);
  void (async()=>{await loadMachineContext();if(live()){void loadCourses();void loadCatalog();}})();`);
return s;
}
if(require.main===module){const fs=require('fs'),[,,input,output]=process.argv;if(!input||!output)throw Error('Uso: node patch.cjs index.html novo.html');const r=patchAttendance(fs.readFileSync(input,'utf8'));for(const m of r.matchAll(/<script(?:\s[^>]*)?>([\s\S]*?)<\/script>/gi))if(m[1].trim())new Function(m[1]);fs.writeFileSync(output,r);console.log('Presença programada: patch + sintaxe OK');}
module.exports=patchAttendance;