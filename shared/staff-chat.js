(function(){
  const esc=s=>String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
  const time=s=>new Date(s).toLocaleString([], {dateStyle:'short',timeStyle:'short'});
  let db=null,profile=null,directory=[],mode='group',conversationId=null,channel=null,busy=false;
  const root=()=>document.getElementById('staffChatMount');
  async function loadDirectory(){
    const {data,error}=await db.rpc('list_staff_chat_directory');
    if(error)throw error;
    directory=data||[];
  }
  function draw(){
    const el=root();if(!el)return;
    el.innerHTML=`
      <section class="panel pc-chat-panel">
        <div class="pc-chat-head"><div><h2>Staff Chat</h2><p class="sub">Your team conversations, available in both PRIME CITY portals.</p></div>
          <div class="pc-chat-modes"><button type="button" data-chat-mode="group" class="${mode==='group'?'active':''}">Group chat</button><button type="button" data-chat-mode="direct" class="${mode==='direct'?'active':''}">Private messages</button></div>
        </div>
        <div id="pcChatDirectPicker" class="${mode==='direct'?'':'hidden'}" style="display:flex;gap:9px;flex-wrap:wrap;margin:10px 0">
          <select id="pcChatPerson" aria-label="Choose a staff member"><option value="">Choose staff member</option>${directory.filter(x=>x.user_id!==profile.user_id).map(x=>'<option value="'+esc(x.user_id)+'">'+esc(x.display_name)+' · '+esc(x.staff_role)+'</option>').join('')}</select>
          <button type="button" class="soft" id="pcChatOpenDirect">Open conversation</button>
        </div>
        <div class="pc-chat-feed" id="pcChatFeed" aria-live="polite"><div class="empty">Loading messages…</div></div>
        <form class="pc-chat-compose" id="pcChatForm"><input id="pcChatMessage" maxlength="2000" required placeholder="${mode==='group'?'Message the staff group…':'Write a private message…'}" autocomplete="off"><button class="primary" type="submit">Send</button></form>
        <p class="sub" id="pcChatStatus" aria-live="polite">Please keep staff conversations professional.</p>
      </section>`;
    el.querySelectorAll('[data-chat-mode]').forEach(b=>b.onclick=()=>{mode=b.dataset.chatMode;conversationId=null;draw();loadMessages();});
    const open=el.querySelector('#pcChatOpenDirect');
    if(open)open.onclick=async()=>{
      const other=el.querySelector('#pcChatPerson').value;if(!other)return setStatus('Choose a staff member first.',true);
      open.disabled=true;
      try{const {data,error}=await db.rpc('create_staff_direct_conversation',{p_other_user_id:other});if(error)throw error;conversationId=data;await loadMessages();}
      catch(e){setStatus(e.message||'Could not open this conversation.',true);}
      finally{open.disabled=false;}
    };
    el.querySelector('#pcChatForm').onsubmit=sendMessage;
  }
  function setStatus(s,bad=false){const e=root()?.querySelector('#pcChatStatus');if(e){e.textContent=s;e.style.color=bad?'#b95c67':'';}}
  async function loadMessages(){
    const feed=root()?.querySelector('#pcChatFeed');if(!feed)return;
    if(mode==='direct'&&!conversationId){feed.innerHTML='<div class="empty">Choose a colleague above to open a private conversation.</div>';return;}
    let q=db.from('staff_chat_messages').select('id,conversation_id,sender_user_id,message,created_at').order('created_at',{ascending:true}).limit(100);
    q=mode==='group'?q.is('conversation_id',null):q.eq('conversation_id',conversationId);
    const {data,error}=await q;
    if(error){feed.innerHTML='<div class="empty">Chat could not load: '+esc(error.message)+'</div>';return;}
    const names=new Map(directory.map(x=>[x.user_id,x]));
    feed.innerHTML=(data||[]).length?(data||[]).map(m=>{
      const who=names.get(m.sender_user_id),mine=m.sender_user_id===profile.user_id;
      return '<article class="pc-chat-message '+(mine?'mine':'')+'"><div class="pc-chat-by">'+esc(who?.display_name||'PRIME CITY Staff')+' · '+esc(who?.staff_role||'Staff')+' <time>'+esc(time(m.created_at))+'</time></div><div class="pc-chat-text">'+esc(m.message).replace(/\n/g,'<br>')+'</div></article>';
    }).join(''):'<div class="empty">No messages yet. Start the conversation!</div>';
    feed.scrollTop=feed.scrollHeight;
  }
  async function sendMessage(e){
    e.preventDefault();if(busy)return;
    const input=root()?.querySelector('#pcChatMessage'),button=e.submitter;
    const message=input?.value.trim();if(!message)return;
    if(mode==='direct'&&!conversationId)return setStatus('Choose a colleague and open the conversation first.',true);
    busy=true;if(button)button.disabled=true;
    try{
      const {error}=await db.from('staff_chat_messages').insert({conversation_id:mode==='group'?null:conversationId,sender_user_id:profile.user_id,message});
      if(error)throw error;input.value='';setStatus('Message sent.');await loadMessages();
    }catch(err){setStatus(err.message||'Message could not be sent.',true);}
    finally{busy=false;if(button)button.disabled=false;}
  }
  window.initPrimeCityStaffChat=async function(client,userProfile){
    if(!client||!userProfile||!['admin','agent'].includes(userProfile.role))return;
    db=client;profile=userProfile;
    try{await loadDirectory();draw();await loadMessages();
      if(channel)db.removeChannel(channel);
      channel=db.channel('prime-city-staff-chat-'+profile.user_id)
        .on('postgres_changes',{event:'INSERT',schema:'public',table:'staff_chat_messages'},()=>loadMessages())
        .subscribe();
    }catch(e){const el=root();if(el)el.innerHTML='<section class="panel"><h2>Staff Chat</h2><p class="sub">Chat setup is not complete yet: '+esc(e.message)+'</p></section>';}
  };
  window.addEventListener('beforeunload',()=>{if(channel&&db)db.removeChannel(channel);});
})();