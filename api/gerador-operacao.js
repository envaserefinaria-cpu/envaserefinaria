'use strict';
const addBurnPictogram=require('../lib/po-burn');
const portal='https://painelenvref.vercel.app';
const models='https://gerador-envase.rusticpuppy128.chatgpt.site';
module.exports=async function handler(req,res){
 res.setHeader('Cache-Control','private, no-store, max-age=0');
 res.setHeader('X-Content-Type-Options','nosniff');
 res.setHeader('Content-Security-Policy',"default-src 'none'; frame-ancestors 'none'");
 res.setHeader('Content-Type','text/plain; charset=utf-8');
 if(req.method!=='GET')return res.status(405).end();
 const kind=req.query?.tipo;
 if(kind!=='po'&&kind!=='lup')return res.status(404).end();
 const auth=req.headers.authorization;
 if(typeof auth!=='string'||auth.length>4007||!/^Bearer [\w-]+\.[\w-]+\.[\w-]+$/.test(auth))return res.status(401).end();
 const controller=new AbortController(), timer=setTimeout(()=>controller.abort(),18000);
 try{
  const upstream=await fetch(models+'/content/'+kind,{headers:{Origin:portal,Authorization:auth},redirect:'manual',signal:controller.signal});
  if(upstream.status===401||upstream.status===403)return res.status(upstream.status).end();
  if(!upstream.ok||!(upstream.headers.get('content-type')||'').startsWith('text/plain'))return res.status(503).end();
  const html=await upstream.text();
  if(!html.startsWith('<!doctype html>')||!html.includes('name="envase-draft-owner"')||html.length>2000000)return res.status(503).end();
  return res.status(200).send(kind==='po'?addBurnPictogram(html):html);
 }catch{return res.status(503).end();}
 finally{clearTimeout(timer);}
};
