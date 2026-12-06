(() => {
"use strict";
const SUPABASE_URL="https://qzjkoyqmjueosevzhxqa.supabase.co";
const SUPABASE_KEY="sb_publishable_jtcdZj5GJlxsbjUzKlLoFQ_u2IqjtuS";
const db=window.supabase.createClient(SUPABASE_URL,SUPABASE_KEY);
const $=s=>document.querySelector(s);
const box=$("#view-content");
let currentUser=null,currentProfile=null;
const one=x=>Array.isArray(x)?x[0]:x;
const esc=s=>String(s??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
const date=s=>s?new Date(s).toLocaleString("pt-BR"):"—";
const money=n=>Number(n||0).toLocaleString("pt-BR",{maximumFractionDigits:3});
function node(tag,attrs={},children=[]){const n=document.createElement(tag);Object.entries(attrs).forEach(([k,v])=>{if(k==="class")n.className=v;else if(k==="text")n.textContent=v;else if(k==="html")n.innerHTML=v;else if(k==="style")n.style.cssText=v;else n.setAttribute(k,v)});(Array.isArray(children)?children:[children]).forEach(c=>{if(c!=null)n.append(c.nodeType?c:document.createTextNode(String(c)))});return n;}
function button(label,fn,cls="btn btn-primary"){const b=node("button",{type:"button",class:cls,text:label});b.addEventListener("click",fn);return b;}
function field(label,type="text",placeholder="",name=""){const wrap=node("label",{class:"field"});wrap.append(node("span",{text:label}));const input=node(type==="select"?"select":"input",{name,placeholder});if(type!=="select")input.type=type;wrap.append(input);return [wrap,input];}
function setView(title,subtitle){$("#view-title").textContent=title;$("#view-subtitle").textContent=subtitle;box.replaceChildren();}
function notice(text){return node("div",{class:"notice",text});}
function table(headers,rows){const t=node("table",{style:"width:100%;border-collapse:collapse;font-size:12px;text-align:left"});const th=node("thead"),tr=node("tr");headers.forEach(h=>tr.append(node("th",{text:h,style:"padding:10px;border-bottom:1px solid #dce8e8;color:#526a70"})));th.append(tr);t.append(th);const tb=node("tbody");rows.forEach(row=>{const r=node("tr");row.forEach(cell=>r.append(node("td",{style:"padding:10px;border-bottom:1px solid #edf1f2;vertical-align:top"},cell)));tb.append(r)});t.append(tb);return t;}
function panel(title,subtitle){const p=node("section",{style:"background:#f8fbfb;border:1px solid #e0ebeb;border-radius:12px;padding:15px;margin:12px 0"});p.append(node("h4",{text:title,style:"margin:0 0 4px;font-size:14px"}),node("p",{text:subtitle,style:"margin:0 0 12px;color:#647b80;font-size:11px"}));return p;}
async function allowed(){const {data:{user}}=await db.auth.getUser();if(!user)return false;const {data:p,error}=await db.from("profiles").select("id,display_name,role,active").eq("id",user.id).maybeSingle();if(error||!p?.active||!["master","administrador","laboratorio"].includes(p.role))return false;currentUser=user;currentProfile=p;return true;}
async function rows(q){const {data,error}=await q;if(error)throw error;return data||[];}
function err(box,e){box.append(node("p",{text:e?.message||"Não foi possível concluir a operação.",style:"color:#b42332;font-size:12px"}));}
async function dashboard(){
 setView("PAINEL INICIAL","INDICADORES E PENDÊNCIAS DO LABORATÓRIO");
 const stats=[["Solicitações hoje","today"],["Coletas pendentes","collection"],["Em processamento","processing"],["Aguardando validação","awaiting_validation"],["Resultados liberados","released"]];
 const grid=node("div",{style:"display:grid;grid-template-columns:repeat(auto-fit,minmax(145px,1fr));gap:10px"});
 const dayStart=new Date();dayStart.setHours(0,0,0,0);const dayEnd=new Date(dayStart);dayEnd.setDate(dayEnd.getDate()+1);
 for(const [label,status] of stats){let count="—";try{let q;if(status==="today")q=db.from("lab_orders").select("*",{count:"exact",head:true}).gte("requested_at",dayStart.toISOString()).lt("requested_at",dayEnd.toISOString());else if(status==="collection")q=db.from("lab_order_items").select("*",{count:"exact",head:true}).in("status",["requested","awaiting_collection"]);else q=db.from("lab_order_items").select("*",{count:"exact",head:true}).eq("status",status);const {count:c,error}=await q;if(!error)count=String(c??0)}catch{}const card=node("div",{style:"background:#fff;border:1px solid #dce8e8;border-radius:12px;padding:14px"});card.append(node("span",{text:label.toUpperCase(),style:"font-size:10px;color:#647b80;font-weight:700"}),node("strong",{text:count,style:"display:block;font-size:26px;color:#087f8c;margin-top:5px"}));grid.append(card)}
 box.append(grid,notice("Fluxo protegido: resultados só ficam disponíveis ao paciente após validação técnica e liberação formal."));
 const recent=panel("ÚLTIMAS SOLICITAÇÕES","ACOMPANHAMENTO DO FLUXO");
 try{const data=await rows(db.from("lab_orders").select("id,order_number,status,priority,requested_at,patient_source_id,favmed_patient_directory(full_name)").order("created_at",{ascending:false}).limit(8));recent.append(data.length?table(["Nº","PACIENTE","STATUS","PRIORIDADE","DATA"],data.map(o=>[o.order_number,o.favmed_patient_directory?.full_name||"Paciente",o.status,o.priority,date(o.requested_at)])):node("p",{text:"Nenhuma solicitação cadastrada."}));}catch(e){err(recent,e)}
 box.append(recent);
}
async function patientSearch(term){const digits=term.replace(/\D/g,"");const numericOnly=/^[0-9. -]+$/.test(term);let q=db.from("favmed_patient_directory").select("source_queue_id,cpf,full_name,birth_date,insurance,job_title,registered_on").order("registered_on",{ascending:false}).limit(50);q=numericOnly&&digits.length>=2?q.ilike("cpf","%"+digits+"%"):q.ilike("full_name","%"+term.replace(/[%_,]/g," ")+"%");return rows(q);}
async function patients(){
 setView("PACIENTES","CONSULTA SOMENTE DE LEITURA DO CADASTRO DA RECEPÇÃO");
 const p=panel("LOCALIZAR PACIENTE","O CADASTRO ORIGINAL NÃO PODE SER ALTERADO NESTE MÓDULO.");
 const [w,input]=field("NOME OU CPF","search","Digite o nome ou CPF");const results=node("div");
 p.append(w,button("PESQUISAR",async()=>{results.replaceChildren();try{const data=await patientSearch(input.value.trim());if(!data.length){results.append(node("p",{text:"Nenhum paciente encontrado."}));return;}results.append(table(["PACIENTE","CPF","NASCIMENTO","CONVÊNIO","CADASTRO"],data.map(x=>[x.full_name,x.cpf||"—",x.birth_date||"—",x.insurance||"—",x.registered_on])))}catch(e){err(results,e)}}),results);box.append(p);
}
async function exams(){
 setView("CADASTRO DE EXAMES","CATÁLOGO, SETORES E PARÂMETROS TÉCNICOS");
 const canManage=["master","administrador"].includes(currentProfile.role);
 const formPanel=panel("CADASTRO DO EXAME","CADASTRE E MANTENHA O CATÁLOGO LABORATORIAL. CAMPOS COM * SÃO OBRIGATÓRIOS.");
 const [codeWrap,code]=field("CÓDIGO INTERNO","text","Ex.: HEM-001");
 const [nameWrap,name]=field("NOME DO EXAME *","text","Ex.: Hemograma completo");
 const [specWrap,specimen]=field("TIPO DE AMOSTRA","text","Sangue total, soro, urina...");
 const [hoursWrap,hours]=field("PRAZO ESTIMADO (HORAS)","number","24");hours.min="1";hours.max="8760";hours.value="24";
 const [deptWrap,department]=field("SETOR TÉCNICO","select");
 department.append(node("option",{value:"",text:"Sem setor definido"}));
 const [collectWrap,collect]=field("ORIENTAÇÕES DE COLETA","text","Jejum, horário, recipiente...");
 const [processWrap,process]=field("ORIENTAÇÕES DE PROCESSAMENTO","text","Condições técnicas e observações...");
 const [activeWrap,active]=field("SITUAÇÃO","select");
 active.append(node("option",{value:"true",text:"Ativo"}),node("option",{value:"false",text:"Inativo"}));
 const instructions=node("p",{text:"As orientações serão exibidas para a equipe nas próximas etapas de solicitação e coleta.",style:"font-size:11px;color:#647b80;margin:0 0 10px"});
 const feedback=node("p",{style:"font-size:12px;min-height:18px;margin:8px 0;color:#b42332"});
 const save=button("CADASTRAR EXAME",async()=>{
  const examName=name.value.trim(), examCode=code.value.trim();
  const estimated=Number(hours.value);
  feedback.textContent="";
  if(!examName){feedback.textContent="INFORME O NOME DO EXAME.";name.focus();return;}
  if(!Number.isInteger(estimated)||estimated<1||estimated>8760){feedback.textContent="INFORME UM PRAZO ENTRE 1 E 8760 HORAS.";hours.focus();return;}
  save.disabled=true;
  try{
   const payload={name:examName,code:examCode||null,department_id:department.value||null,specimen_type:specimen.value.trim()||null,collection_instructions:collect.value.trim()||null,processing_instructions:process.value.trim()||null,estimated_hours:estimated,active:active.value==="true"};
   const result=editingId
    ?await db.from("lab_exams").update(payload).eq("id",editingId)
    :await db.from("lab_exams").insert({...payload,created_by:currentUser.id});
   if(result.error)throw result.error;
   editingId=null;formPanel.querySelectorAll("input,select").forEach(x=>{if(x===hours)x.value="24";else if(x===active)x.value="true";else x.value=""});
   save.textContent="CADASTRAR EXAME";cancelEdit.classList.add("hidden");feedback.style.color="#087f8c";feedback.textContent="EXAME SALVO COM SUCESSO.";
   await loadCatalog();
  }catch(e){
   feedback.style.color="#b42332";
   feedback.textContent=/duplicate key|lab_exams_code_key/i.test(e.message||"")?"JÁ EXISTE UM EXAME COM ESSE CÓDIGO. INFORME OUTRO CÓDIGO.":(e.message||"NÃO FOI POSSÍVEL SALVAR O EXAME.");
  }finally{save.disabled=false;}
 });
 let editingId=null;
 const cancelEdit=button("CANCELAR EDIÇÃO",()=>{editingId=null;[code,name,specimen,department,collect,process].forEach(x=>x.value="");hours.value="24";active.value="true";save.textContent="CADASTRAR EXAME";cancelEdit.classList.add("hidden");feedback.textContent="";}, "btn btn-light");
 cancelEdit.classList.add("hidden");
 formPanel.append(node("div",{style:"display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:0 12px"},[codeWrap,nameWrap,specWrap,hoursWrap,deptWrap,activeWrap]),node("div",{style:"display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:0 12px"},[collectWrap,processWrap]),instructions,node("div",{style:"display:flex;gap:8px;flex-wrap:wrap"},[save,cancelEdit]),feedback);
 if(canManage)box.append(formPanel);
 else {formPanel.querySelectorAll("input,select,button").forEach(el=>el.disabled=true);formPanel.append(node("p",{text:"SOMENTE MASTER E ADMINISTRADOR PODEM CADASTRAR, EDITAR OU ATIVAR EXAMES.",style:"font-size:12px;color:#946200"}));box.append(formPanel);}
 const list=panel("CATÁLOGO DE EXAMES","PESQUISE POR NOME OU CÓDIGO E FILTRE POR SETOR E SITUAÇÃO.");
 const filters=node("div",{style:"display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:8px;margin-bottom:12px"});
 const [searchWrap,search]=field("PESQUISAR EXAME","search","Nome ou código");
 const [filterDeptWrap,filterDept]=field("SETOR","select");filterDept.append(node("option",{value:"",text:"Todos os setores"}));
 const [filterActiveWrap,filterActive]=field("SITUAÇÃO","select");filterActive.append(node("option",{value:"all",text:"Todas"}),node("option",{value:"true",text:"Ativos"}),node("option",{value:"false",text:"Inativos"}));
 const output=node("div");
 filters.append(searchWrap,filterDeptWrap,filterActiveWrap);
 list.append(filters,output);box.append(list);
 let departmentsData=[];
 try{
  departmentsData=await rows(db.from("lab_departments").select("id,name").eq("active",true).order("name"));
  departmentsData.forEach(d=>{department.append(node("option",{value:d.id,text:d.name}));filterDept.append(node("option",{value:d.id,text:d.name}));});
 }catch(e){err(list,e);}
 async function loadCatalog(){
  output.replaceChildren(node("p",{text:"CARREGANDO CATÁLOGO...",style:"font-size:12px;color:#647b80"}));
  try{
   let q=db.from("lab_exams").select("id,code,name,department_id,specimen_type,collection_instructions,processing_instructions,estimated_hours,active,lab_departments(name)").order("name").limit(500);
   if(filterDept.value)q=q.eq("department_id",filterDept.value);
   if(filterActive.value!=="all")q=q.eq("active",filterActive.value==="true");
   const term=search.value.trim();
   if(term)q=q.or("name.ilike.%"+term.replace(/[,%()]/g," ")+"%,code.ilike.%"+term.replace(/[,%()]/g," ")+"%");
   const data=await rows(q);
   output.replaceChildren();
   if(!data.length){output.append(node("p",{text:"NENHUM EXAME ENCONTRADO COM ESSES FILTROS.",style:"font-size:12px;color:#647b80;padding:12px"}));return;}
   const rowsData=data.map(x=>{
    const actions=node("div",{style:"display:flex;gap:6px;flex-wrap:wrap"});
    if(canManage){
     actions.append(button("EDITAR",()=>{
      editingId=x.id;code.value=x.code||"";name.value=x.name;specimen.value=x.specimen_type||"";hours.value=String(x.estimated_hours||24);department.value=x.department_id||"";collect.value=x.collection_instructions||"";process.value=x.processing_instructions||"";active.value=String(x.active);
      save.textContent="SALVAR ALTERAÇÕES";cancelEdit.classList.remove("hidden");feedback.style.color="#087f8c";feedback.textContent="EDITANDO: "+x.name;formPanel.scrollIntoView({behavior:"smooth",block:"start"});
     },"btn btn-light"));
     actions.append(button(x.active?"DESATIVAR":"ATIVAR",async()=>{
      if(!confirm((x.active?"DESATIVAR":"ATIVAR")+" O EXAME "+x.name+"?"))return;
      try{const {error}=await db.from("lab_exams").update({active:!x.active}).eq("id",x.id);if(error)throw error;await loadCatalog();}
      catch(e){output.append(node("p",{text:e.message||"Não foi possível atualizar o exame.",style:"color:#b42332"}));}
     },"btn btn-light"));
    }
    return [x.code||"—",x.name,x.lab_departments?.name||"—",x.specimen_type||"—",String(x.estimated_hours)+" h",x.active?"ATIVO":"INATIVO",actions];
   });
   output.append(table(["CÓDIGO","EXAME","SETOR","AMOSTRA","PRAZO","SITUAÇÃO",...(canManage?["AÇÕES"]:[])],rowsData));
   output.append(node("p",{text:data.length+" EXAME(S) LISTADO(S).",style:"font-size:10px;color:#71878b;margin-top:8px"}));
  }catch(e){output.replaceChildren();err(output,e);}
 }
 search.addEventListener("input",()=>{clearTimeout(searchTimer);searchTimer=setTimeout(loadCatalog,250)});
 filterDept.addEventListener("change",loadCatalog);filterActive.addEventListener("change",loadCatalog);
 let searchTimer=null;
 await loadCatalog();
}
async function sha256(value){const bytes=new TextEncoder().encode(value);const hash=await crypto.subtle.digest("SHA-256",bytes);return [...new Uint8Array(hash)].map(x=>x.toString(16).padStart(2,"0")).join("");}
async function issueExternalAccess(order,patient,container){
 if(order.status!=="released"){err(container,{message:"O acesso externo só pode ser gerado após a liberação de todos os exames."});return;}
 const cpf=(patient?.cpf||"").replace(/\D/g,"");if(cpf.length!==11){err(container,{message:"O cadastro do paciente não possui CPF válido. Atualize o cadastro na Recepção antes de gerar o acesso."});return;}
 const bytes=crypto.getRandomValues(new Uint8Array(18));const code=btoa(String.fromCharCode(...bytes)).replace(/\+/g,"-").replace(/\//g,"_").replace(/=+$/g,"").toUpperCase();
 try{const {error}=await db.from("lab_result_access").insert({order_id:order.id,access_code_hash:await sha256(code.toLowerCase()),cpf_hash:await sha256(cpf+":"+code.toLowerCase()),created_by:currentUser.id});if(error)throw error;
 const card=node("div",{style:"background:#eaf7f4;border:1px solid #b9dfda;border-radius:9px;padding:12px;margin-top:10px"});
 card.append(node("b",{text:"CÓDIGO DE ACESSO GERADO"}),node("p",{text:code,style:"font-size:19px;font-weight:800;letter-spacing:1px;word-break:break-all;margin:8px 0"}),node("p",{text:"Entregue este código ao paciente. Ele precisará informar também o CPF cadastrado.",style:"font-size:11px"}),button("COPIAR CÓDIGO",()=>navigator.clipboard?.writeText(code).then(()=>{card.append(node("small",{text:"Código copiado."}))}).catch(()=>{}),"btn btn-light"));
 container.append(card);
 }catch(e){err(container,e)}
}
async function orders(){
 setView("SOLICITAÇÕES","ABERTURA DE PEDIDOS E ACOMPANHAMENTO DE EXAMES");
 const p=panel("NOVA SOLICITAÇÃO","SELECIONE O PACIENTE CADASTRADO NA RECEPÇÃO E OS EXAMES.");
 const [pw,pi]=field("BUSCAR PACIENTE POR NOME OU CPF","search","Digite ao menos 2 caracteres");const patientSelect=node("select",{style:"width:100%;padding:10px;border:1px solid #cbdcde;border-radius:9px"});patientSelect.append(node("option",{value:"",text:"Selecione o paciente"}));
 const searchBtn=button("LOCALIZAR",async()=>{patientSelect.replaceChildren(node("option",{value:"",text:"Selecione o paciente"}));try{const data=await patientSearch(pi.value.trim());data.forEach(x=>patientSelect.append(node("option",{value:x.source_queue_id,text:x.full_name+" · CPF "+(x.cpf||"não informado")})));}catch(e){err(p,e)}});
 const examList=node("div",{style:"display:grid;grid-template-columns:repeat(auto-fit,minmax(220px,1fr));gap:7px;margin:10px 0"});
 let examData=[];try{examData=await rows(db.from("lab_exams").select("id,name,specimen_type").eq("active",true).order("name"));}catch(e){err(p,e)}
 examData.forEach(x=>{const label=node("label",{style:"display:flex;gap:8px;align-items:center;background:#fff;border:1px solid #dce8e8;border-radius:8px;padding:9px;font-size:12px"});const cb=node("input",{type:"checkbox",value:x.id});label.append(cb,node("span",{text:x.name}));examList.append(label)});
 const [nw,notes]=field("OBSERVAÇÕES CLÍNICAS","text","Informações relevantes");
 const [priorityWrap,priority]=field("PRIORIDADE","select");priority.append(node("option",{value:"normal",text:"Normal"}),node("option",{value:"urgent",text:"Urgente"}));
 p.append(pw,searchBtn,patientSelect,examList,nw,priorityWrap,button("CRIAR SOLICITAÇÃO",async()=>{const selected=[...examList.querySelectorAll("input:checked")].map(x=>x.value);if(!patientSelect.value||!selected.length){err(p,{message:"Selecione o paciente e pelo menos um exame."});return;}try{const {data:o,error}=await db.from("lab_orders").insert({patient_source_id:patientSelect.value,clinical_notes:notes.value,priority:priority.value,created_by:currentUser.id,requested_by:currentUser.id}).select("id").single();if(error)throw error;const {error:ie}=await db.from("lab_order_items").insert(selected.map(id=>({order_id:o.id,exam_id:id})));if(ie)throw ie;await orders();}catch(e){err(p,e)}}));
 box.append(p);
 const list=panel("SOLICITAÇÕES REGISTRADAS","PEDIDOS MAIS RECENTES");
 try{const data=await rows(db.from("lab_orders").select("id,order_number,status,priority,requested_at,patient_source_id,favmed_patient_directory(full_name,cpf),lab_order_items(id,status,lab_exams(name))").order("created_at",{ascending:false}).limit(100));list.append(data.length?table(["Nº / PACIENTE","EXAMES","STATUS","DATA","CONSULTA EXTERNA"],data.map(o=>[node("div",{},[node("b",{text:"#"+o.order_number}),node("div",{text:o.favmed_patient_directory?.full_name||"Paciente"})]),(o.lab_order_items||[]).map(i=>i.lab_exams?.name).join(", "),o.status,date(o.requested_at),button("GERAR ACESSO",()=>issueExternalAccess(o,o.favmed_patient_directory,list),"btn btn-light")])):node("p",{text:"Nenhuma solicitação cadastrada."}));}catch(e){err(list,e)}box.append(list);
}
async function collections(){
 setView("COLETAS E AMOSTRAS","REGISTRO E RASTREABILIDADE DE AMOSTRAS");
 const p=panel("ITENS AGUARDANDO COLETA","REGISTRE A IDENTIFICAÇÃO DA AMOSTRA E A COLETA.");
 try{const items=await rows(db.from("lab_order_items").select("id,status,lab_exams(name,specimen_type),lab_orders(order_number,favmed_patient_directory(full_name)),lab_specimens(id,barcode,status)").in("status",["requested","awaiting_collection","collected"]).order("created_at",{ascending:false}).limit(100));
 if(!items.length)p.append(node("p",{text:"Nenhum exame aguardando coleta."}));
 items.forEach(i=>{const row=node("div",{style:"display:flex;gap:8px;align-items:center;flex-wrap:wrap;background:#fff;border:1px solid #dce8e8;border-radius:9px;padding:10px;margin:8px 0"});row.append(node("div",{style:"flex:1;min-width:180px"},[node("b",{text:i.lab_orders?.favmed_patient_directory?.full_name||"Paciente"}),node("div",{text:"#"+i.lab_orders?.order_number+" · "+i.lab_exams?.name+" · "+(i.lab_exams?.specimen_type||"Amostra não definida"),style:"font-size:11px;color:#647b80"})]));if(!i.lab_specimens?.length){row.append(button("REGISTRAR COLETA",async()=>{const barcode="FAV-"+Date.now().toString(36).toUpperCase();try{const {error}=await db.from("lab_specimens").insert({order_item_id:i.id,barcode,specimen_type:i.lab_exams?.specimen_type||"Não informado",status:"collected",collected_at:new Date().toISOString(),collected_by:currentUser.id});if(error)throw error;await db.from("lab_order_items").update({status:"collected"}).eq("id",i.id);await collections()}catch(e){err(p,e)}}));}else row.append(node("span",{text:"AMOSTRA "+i.lab_specimens[0].barcode+" · "+i.lab_specimens[0].status,style:"font-size:11px;font-weight:700;color:#087f8c"}));p.append(row)}
 }catch(e){err(p,e)}box.append(p);
}
async function departments(){
 setView("SETORES E PROCESSAMENTO","SETORES TÉCNICOS E ETAPAS DE PROCESSAMENTO");
 const p=panel("CADASTRAR SETOR","GESTÃO RESTRITA A MASTER E ADMINISTRADOR.");
 if(["master","administrador"].includes(currentProfile.role)){const [w,n]=field("NOME DO SETOR","text","Ex.: Hematologia");p.append(w,button("ADICIONAR SETOR",async()=>{try{const {error}=await db.from("lab_departments").insert({name:n.value.trim(),created_by:currentUser.id});if(error)throw error;await departments()}catch(e){err(p,e)}}));}
 const list=panel("SETORES CADASTRADOS","ORGANIZAÇÃO DA ROTINA LABORATORIAL");
 try{const data=await rows(db.from("lab_departments").select("id,name,description,active").order("display_order").order("name"));list.append(data.length?table(["SETOR","DESCRIÇÃO","STATUS"],data.map(x=>[x.name,x.description||"—",x.active?"Ativo":"Inativo"])):node("p",{text:"Nenhum setor cadastrado."}));}catch(e){err(list,e)}box.append(p,list);
 const proc=panel("PROCESSAMENTO","REGISTRE O ANDAMENTO DOS EXAMES COLETADOS.");
 try{const data=await rows(db.from("lab_order_items").select("id,status,lab_exams(name),lab_orders(order_number,favmed_patient_directory(full_name))").in("status",["collected","processing"]).limit(100));data.forEach(i=>{const row=node("div",{style:"display:flex;gap:8px;align-items:center;flex-wrap:wrap;padding:9px;border-bottom:1px solid #e5eeee"});row.append(node("span",{text:"#"+i.lab_orders?.order_number+" · "+i.lab_orders?.favmed_patient_directory?.full_name+" · "+i.lab_exams?.name,style:"flex:1;font-size:12px"}));row.append(button(i.status==="processing"?"FINALIZAR PROCESSAMENTO":"INICIAR PROCESSAMENTO",async()=>{try{const next=i.status==="processing"?"awaiting_validation":"processing";const {error}=await db.from("lab_order_items").update({status:next}).eq("id",i.id);if(error)throw error;await db.from("lab_processing_events").insert({order_item_id:i.id,status:i.status==="processing"?"completed":"in_progress",performed_by:currentUser.id});await departments()}catch(e){err(proc,e)}}));proc.append(row)});if(!data.length)proc.append(node("p",{text:"Não há exames nesta etapa."}));}catch(e){err(proc,e)}box.append(proc);
}
function printReport(orderItem,result){
 const patient=orderItem.lab_orders?.favmed_patient_directory?.full_name||"Paciente";
 const exam=orderItem.lab_exams?.name||"Exame";
 const win=window.open("","_blank");if(!win){alert("Permita a abertura de pop-ups para imprimir o laudo.");return;}
 const html="<!doctype html><html lang='pt-BR'><meta charset='utf-8'><title>Laudo laboratorial</title><style>body{font:14px Arial,sans-serif;color:#20343a;margin:40px}h1{font-size:20px;color:#087f8c}table{width:100%;border-collapse:collapse;margin-top:20px}td{padding:10px;border:1px solid #dce8e8}small{color:#647b80}.signature{margin-top:65px;border-top:1px solid #7b8c8f;padding-top:8px;width:320px}</style><h1>FAVMED · LAUDO LABORATORIAL</h1><small>Documento gerado pelo módulo Laboratório</small><table><tr><td><b>Paciente</b></td><td>"+esc(patient)+"</td></tr><tr><td><b>Solicitação</b></td><td>#"+esc(orderItem.lab_orders?.order_number)+"</td></tr><tr><td><b>Exame</b></td><td>"+esc(exam)+"</td></tr><tr><td><b>Resultado</b></td><td>"+esc(result.result_text||result.result_numeric||"—")+" "+esc(result.result_unit||"")+"</td></tr><tr><td><b>Referência</b></td><td>"+esc(result.reference_text||"—")+"</td></tr><tr><td><b>Classificação</b></td><td>"+esc(result.abnormal_flag||"—")+"</td></tr><tr><td><b>Liberação</b></td><td>"+esc(date(result.released_at))+"</td></tr></table><div class='signature'>Responsável técnico · assinatura / registro</div><script>window.onload=()=>window.print()<\/script></html>";
 win.document.open();win.document.write(html);win.document.close();
}
async function results(){
 setView("RESULTADOS E LAUDOS","LANÇAMENTO, VALIDAÇÃO TÉCNICA E LIBERAÇÃO");
 const tech=!!(await rows(db.from("lab_team_members").select("id").eq("profile_id",currentUser.id).eq("active",true).eq("is_technical_responsible",true).limit(1))).length;
 const list=panel("EXAMES AGUARDANDO RESULTADO OU VALIDAÇÃO","A LIBERAÇÃO EXIGE RESPONSÁVEL TÉCNICO ATIVO.");
 try{const items=await rows(db.from("lab_order_items").select("id,status,lab_exams(name),lab_orders(id,order_number,status,favmed_patient_directory(full_name)),lab_results(id,result_text,result_numeric,result_unit,reference_text,abnormal_flag,status,validated_by,released_by)").not("status","eq","cancelled").order("created_at",{ascending:false}).limit(100));
 items.forEach(i=>{const r=one(i.lab_results)||null;const row=node("div",{style:"background:#fff;border:1px solid #dce8e8;border-radius:10px;padding:12px;margin:8px 0"});row.append(node("b",{text:"#"+i.lab_orders?.order_number+" · "+i.lab_orders?.favmed_patient_directory?.full_name+" · "+i.lab_exams?.name}),node("div",{text:"STATUS: "+(r?.status||i.status),style:"font-size:11px;color:#647b80;margin:4px 0 8px"}));
 if(!r&&i.status!=="awaiting_validation"){row.append(node("small",{text:"AGUARDANDO COLETA E CONCLUSÃO DO PROCESSAMENTO."}));}
 if((!r&&i.status==="awaiting_validation")||["draft","entered"].includes(r?.status)){const [w,v]=field("RESULTADO","text","Digite o resultado");if(r?.result_text)v.value=r.result_text;const [uw,u]=field("UNIDADE (SE APLICÁVEL)","text","");if(r?.result_unit)u.value=r.result_unit;const [rw,refText]=field("VALORES DE REFERÊNCIA","text","Ex.: 70 a 99 mg/dL");if(r?.reference_text)refText.value=r.reference_text;row.append(w,uw,rw,button("SALVAR RESULTADO",async()=>{try{const payload={order_item_id:i.id,result_text:v.value,result_unit:u.value,reference_text:refText.value,status:"entered",entered_by:currentUser.id,entered_at:new Date().toISOString()};const {error}=r?await db.from("lab_results").update(payload).eq("id",r.id):await db.from("lab_results").insert(payload);if(error)throw error;await db.from("lab_order_items").update({status:"awaiting_validation"}).eq("id",i.id);await results()}catch(e){err(row,e)}}));}
 if(r?.status==="entered"||r?.status==="draft"){if(tech)row.append(button("VALIDAR TECNICAMENTE",async()=>{try{const {error}=await db.from("lab_results").update({status:"validated",validated_by:currentUser.id,validated_at:new Date().toISOString()}).eq("id",r.id);if(error)throw error;await db.from("lab_order_items").update({status:"validated"}).eq("id",i.id);await results()}catch(e){err(row,e)}}));else row.append(node("small",{text:"AGUARDANDO VALIDAÇÃO DO RESPONSÁVEL TÉCNICO."}));}
 if(r?.status==="validated"||r?.status==="released"){if(r.status==="validated"&&(tech||["master","administrador"].includes(currentProfile.role)))row.append(button("LIBERAR RESULTADO",async()=>{try{const {error}=await db.from("lab_results").update({status:"released",released_by:currentUser.id,released_at:new Date().toISOString()}).eq("id",r.id);if(error)throw error;await db.from("lab_order_items").update({status:"released"}).eq("id",i.id);const all=await rows(db.from("lab_order_items").select("status").eq("order_id",i.lab_orders.id));if(all.every(x=>x.status==="released"))await db.from("lab_orders").update({status:"released"}).eq("id",i.lab_orders.id);await results()}catch(e){err(row,e)}}));else {row.append(node("small",{text:r.status==="released"?"RESULTADO LIBERADO.":"VALIDADO — PRONTO PARA LIBERAÇÃO."}));if(r.status==="released")row.append(button("IMPRIMIR LAUDO / SALVAR PDF",()=>printReport(i,r),"btn btn-light"));}}
 list.append(row);
 });if(!items.length)list.append(node("p",{text:"Nenhum exame registrado."}));
 }catch(e){err(list,e)}box.append(list);
}
async function history(){
 setView("HISTÓRICO DO PACIENTE","HISTÓRICO DE SOLICITAÇÕES, EXAMES E RESULTADOS");
 const p=panel("LOCALIZAR HISTÓRICO","PESQUISE PELO NOME OU CPF DO PACIENTE.");
 const [w,input]=field("NOME OU CPF","search","Nome ou CPF");const out=node("div");
 p.append(w,button("PESQUISAR HISTÓRICO",async()=>{out.replaceChildren();try{const people=await patientSearch(input.value.trim());if(!people.length){out.append(node("p",{text:"Paciente não encontrado."}));return;}const ids=people.map(x=>x.source_queue_id);const orders=await rows(db.from("lab_orders").select("order_number,status,requested_at,lab_order_items(status,lab_exams(name),lab_results(status,result_text,result_numeric,result_unit,released_at))").in("patient_source_id",ids).order("requested_at",{ascending:false}));out.append(table(["SOLICITAÇÃO","DATA","EXAME","STATUS","RESULTADO"],orders.flatMap(o=>(o.lab_order_items||[]).map(i=>[o.order_number,date(o.requested_at),i.lab_exams?.name,i.status,one(i.lab_results)?.status==="released"?(one(i.lab_results).result_text||one(i.lab_results).result_numeric+" "+(one(i.lab_results).result_unit||"")):"Restrito até liberação"]))));}catch(e){err(out,e)}}),out);box.append(p);
}
async function consultation(){
 setView("CONSULTA DE RESULTADOS","ACESSO EXTERNO POR CÓDIGO E CPF");
 const p=panel("CONSULTAR RESULTADO","SOMENTE RESULTADOS FORMALMENTE LIBERADOS SERÃO EXIBIDOS.");
 const [cw,code]=field("CÓDIGO DE ACESSO","text","Código recebido pelo paciente");const [pw,cpf]=field("CPF DO PACIENTE","text","Somente números");const out=node("div");
 p.append(cw,pw,button("CONSULTAR RESULTADOS",async()=>{out.replaceChildren();const {data,error}=await db.rpc("lab_public_result_lookup",{p_access_code:code.value.trim(),p_cpf:cpf.value.replace(/\D/g,"")});if(error||!data?.length){out.append(node("p",{text:"Não foi possível localizar resultados liberados com esses dados.",style:"color:#b42332"}));return;}out.append(table(["PACIENTE","EXAME","RESULTADO","UNIDADE","REFERÊNCIA","SITUAÇÃO","LIBERADO EM"],data.map(x=>[x.patient_name,x.exam_name,x.result_text||x.result_numeric,x.result_unit||"—",x.reference_text||"—",x.abnormal_flag,date(x.released_at)])))}),out);const publicLink=node("a",{href:"/consulta-resultados.html",target:"_blank",rel:"noopener",text:"ABRIR PÁGINA PÚBLICA DE CONSULTA",style:"display:inline-block;margin-top:12px;color:#087f8c;font-weight:800"});p.append(publicLink);box.append(p);
}
async function team(){
 setView("EQUIPE E RESPONSÁVEIS","USUÁRIOS DO LABORATÓRIO E RESPONSABILIDADE TÉCNICA");
 const p=panel("VINCULAR PROFISSIONAL","MASTER E ADMINISTRADOR DEFINEM QUEM PODE VALIDAR E LIBERAR.");
 if(["master","administrador"].includes(currentProfile.role)){
  const [pw,profile]=field("PERFIL DO SISTEMA","select");try{const people=await rows(db.from("profiles").select("id,display_name,role").eq("active",true).in("role",["laboratorio","administrador","master"]).order("display_name"));people.forEach(x=>profile.append(node("option",{value:x.id,text:x.display_name+" · "+x.role})));}catch(e){err(p,e)}
  const [tw,title]=field("CARGO / FUNÇÃO","text","Biomédico, técnico...");
  const [rw,reg]=field("REGISTRO PROFISSIONAL","text","CRBM, CRF...");
  const [dw,resp]=field("RESPONSÁVEL TÉCNICO","select");resp.append(node("option",{value:"false",text:"Não"}),node("option",{value:"true",text:"Sim"}));
  p.append(pw,tw,rw,dw,button("SALVAR VÍNCULO",async()=>{try{const {error}=await db.from("lab_team_members").upsert({profile_id:profile.value,professional_title:title.value,registration_number:reg.value,is_technical_responsible:resp.value==="true",active:true,created_by:currentUser.id},{onConflict:"profile_id"});if(error)throw error;await team()}catch(e){err(p,e)}}));
 }else p.append(node("p",{text:"Somente Master e Administrador podem gerenciar a equipe e os responsáveis técnicos."}));
 const list=panel("EQUIPE VINCULADA","PERMISSÕES E RESPONSABILIDADES ATIVAS");
 try{const data=await rows(db.from("lab_team_members").select("professional_title,registration_number,is_technical_responsible,active,profiles(display_name,role)").order("created_at"));list.append(data.length?table(["PROFISSIONAL","PERFIL","REGISTRO","RESPONSABILIDADE","STATUS"],data.map(x=>[x.profiles?.display_name||"—",x.profiles?.role||"—",x.registration_number||"—",x.is_technical_responsible?"Responsável técnico":"Equipe",x.active?"Ativo":"Inativo"])):node("p",{text:"Nenhum profissional vinculado."}));}catch(e){err(list,e)}box.append(p,list);
}

const authPanel=$("#auth"),loginForm=$("#login-form"),authMessage=$("#auth-message"),loginButton=$("#login-button");
async function syncAuth(){
 const ok=await allowed();
 if(ok){
  authPanel.classList.add("hidden");
  $("#profile-name").textContent=(currentProfile.display_name||"USUÁRIO")+" · "+currentProfile.role.toUpperCase();
  await render("inicio");
 }else{
  authPanel.classList.remove("hidden");
 }
 return ok;
}
loginForm.addEventListener("submit",async event=>{
 event.preventDefault();loginButton.disabled=true;authMessage.textContent="";
 try{
  const {error}=await db.auth.signInWithPassword({email:loginForm.elements.email.value.trim(),password:loginForm.elements.password.value});
  if(error)throw error;
  if(!(await syncAuth())){
   await db.auth.signOut();
   authMessage.textContent="ACESSO RESTRITO. ESTA CONTA NÃO POSSUI PERMISSÃO PARA O LABORATÓRIO.";
  }
 }catch(error){authMessage.textContent=error.message||"NÃO FOI POSSÍVEL ENTRAR.";}
 finally{loginButton.disabled=false;}
});
$("#logout").addEventListener("click",async()=>{
 const {error}=await db.auth.signOut();
 if(error){authMessage.textContent=error.message||"NÃO FOI POSSÍVEL ENCERRAR A SESSÃO.";return;}
 currentUser=null;currentProfile=null;authPanel.classList.remove("hidden");authMessage.textContent="SESSÃO ENCERRADA.";
});

const renderers={inicio:dashboard,pacientes,solicitacoes:orders,exames,coletas:collections,setores:departments,resultados,historico:history,consulta:consultation,equipe:team};
async function render(key){if(!(await allowed()))return;try{await (renderers[key]||dashboard)()}catch(e){setView("ERRO","NÃO FOI POSSÍVEL CARREGAR O MÓDULO");err(box,e)}}
document.querySelectorAll("#lab-nav button[data-view]").forEach(b=>b.addEventListener("click",()=>{document.querySelectorAll("#lab-nav button").forEach(x=>x.classList.toggle("active",x===b));render(b.dataset.view);}));
db.auth.getSession().then(()=>syncAuth()).catch(error=>{authPanel.classList.remove("hidden");authMessage.textContent=error.message||"NÃO FOI POSSÍVEL VALIDAR A SESSÃO.";});
})();