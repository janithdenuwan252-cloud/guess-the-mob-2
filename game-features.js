(() => {
  const FEATURE_PANELS = ['profilePanel','shopPanel','mpPanel','friendsPanel'];
  const FEATURE_QUESTIONS = {
    h:'Is it hostile?', b:'Is it bigger than a player?', f:'Can it fly?',
    g:'Does it glow?', t:'Does it come out at night?', cn:'What color is it?', p:'What is its power?'
  };
  let featureUserId = null;
  let accountLoadVersion = 0;
  let friendLoadVersion = 0;
  let featureReturnScrollY = 0;
  let profile = null;
  let skins = [];
  let ownedSkins = new Set();
  let pendingSkins = new Set();
  let roomState = null;
  let roomChannel = null;
  let roomRefreshTimer = null;
  let roomRequestVersion = 0;

  const featureMessage = (id, text, error=false) => {
    const el = $(id);
    if (!el) return;
    el.textContent = text || '';
    el.classList.toggle('error', !!error);
  };
  const setPointsBalance = value => {
    const amount = Number(value);
    const points = Number.isFinite(amount) ? Math.max(0, Math.floor(amount)) : 0;
    $('profilePoints').textContent = points.toLocaleString() + ' points';
    const shopPoints = $('shopPoints');
    if (shopPoints) shopPoints.textContent = points.toLocaleString();
  };
  const rpc = async (name, args={}) => {
    const result = await sb.rpc(name, args);
    if (result.error) throw result.error;
    return result.data;
  };
  const closeAllFeaturePanels = () => {
    FEATURE_PANELS.forEach(panelId => $(panelId).classList.add('hidden'));
    document.body.classList.remove('feature-view-open');
  };
  window.closeGameFeatureViews = closeAllFeaturePanels;
  const showPanel = id => {
    if (!document.body.classList.contains('feature-view-open')) featureReturnScrollY=window.scrollY;
    FEATURE_PANELS.forEach(panelId => $(panelId).classList.toggle('hidden', panelId !== id));
    document.body.classList.add('feature-view-open');
    window.scrollTo({top:0,behavior:matchMedia('(prefers-reduced-motion: reduce)').matches?'auto':'smooth'});
  };
  const closePanel = id => {
    $(id).classList.add('hidden');
    document.body.classList.remove('feature-view-open');
    window.scrollTo({top:featureReturnScrollY,behavior:matchMedia('(prefers-reduced-motion: reduce)').matches?'auto':'smooth'});
  };
  const requireSignIn = id => {
    if (currentUser) return true;
    featureMessage(id, 'Sign in with Google first to use profiles, skins, friends, and online rooms.', true);
    $('accessGate').classList.remove('hidden');
    updateAccessStep();
    return false;
  };
  const cleanColor = (value, fallback) => /^#[0-9a-f]{6}$/i.test(value || '') ? value : fallback;
  const setRobotPreview = skin => {
    const palette = skin?.palette || {};
    const preview = $('skinPreview');
    if (!preview) return;
    preview.style.setProperty('--skin-body', cleanColor(palette.body, '#5ee7f0'));
    preview.style.setProperty('--skin-accent', cleanColor(palette.accent, '#ffd166'));
    preview.style.setProperty('--skin-eye', cleanColor(palette.eye, '#ffffff'));
    if (typeof applyMainRobotSkin === 'function') applyMainRobotSkin(palette);
    $('profileSkinName').textContent = skin?.name || 'Classic robot';
  };
  const skinById = id => skins.find(skin => skin.id === id) || null;

  async function loadFeatureAccount(user) {
    if (!user) {
      accountLoadVersion++;
      friendLoadVersion++;
      featureUserId = null;
      profile = null;
      skins = [];
      ownedSkins = new Set();
      pendingSkins = new Set();
      roomState = null;
      roomRequestVersion++;
      clearTimeout(roomRefreshTimer);
      if (roomChannel) { sb.removeChannel(roomChannel); roomChannel = null; }
      $('mpRoom').classList.add('hidden'); $('mpLobby').classList.remove('hidden');
      $('mpQuestionLog').replaceChildren(); $('mpActions').replaceChildren(); $('roomStatus').textContent=''; $('roomCodeDisplay').textContent='';
      $('profileBtn').textContent = '';
      $('profileBtn').innerHTML = '<svg viewBox="0 0 24 24" fill="none" aria-hidden="true"><circle cx="12" cy="8" r="4" stroke="currentColor" stroke-width="2"/><path d="M4 21c.8-4.2 3.4-6.3 8-6.3s7.2 2.1 8 6.3" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>';
      $('profileName').value = '';
      $('profileId').value = '';
      $('profileBio').value = '';
      setPointsBalance(0);
      setRobotPreview(null);
      $('skinList').replaceChildren();
      $('friendsList').replaceChildren(Object.assign(document.createElement('p'),{className:'muted',textContent:'Sign in to see your friends.'}));
      $('friendIdInput').value = '';
      featureMessage('friendsFeedback','');
      return;
    }
    if (featureUserId === user.id) {
      try { if (skins.length) await refreshShop(); }
      catch (error) { featureMessage('profileFeedback', humanError(error), true); }
      return;
    }
    featureUserId = user.id;
    const requestVersion = ++accountLoadVersion;
    friendLoadVersion++;
    roomRequestVersion++;
    clearTimeout(roomRefreshTimer);
    if (roomChannel) { sb.removeChannel(roomChannel); roomChannel=null; }
    roomState=null;
    $('mpRoom').classList.add('hidden'); $('mpLobby').classList.remove('hidden');
    $('mpQuestionLog').replaceChildren(); $('mpActions').replaceChildren(); $('roomStatus').textContent=''; $('roomCodeDisplay').textContent='';
    const isCurrentAccount = () => requestVersion === accountLoadVersion && currentUser?.id === user.id;
    profile = null;
    skins = [];
    ownedSkins = new Set();
    pendingSkins = new Set();
    $('profileName').value = '';
    $('profileId').value = '';
    $('profileBio').value = '';
    setPointsBalance(0);
    $('skinList').replaceChildren();
    setRobotPreview(null);
    $('friendsList').replaceChildren(Object.assign(document.createElement('p'),{className:'muted',textContent:'Loading friends…'}));
    try {
      const loadedProfile = await rpc('ensure_game_profile', {p_display_name:authLabel(user)});
      if (!isCurrentAccount()) return;
      profile = loadedProfile;
      $('profileName').value = profile.display_name || authLabel(user);
      $('profileId').value = profile.player_id || '';
      $('profileBio').value = profile.bio || '';
      $('profileBtn').textContent = (profile.display_name || 'P').trim().slice(0,1).toUpperCase();
      $('profileBtn').setAttribute('aria-label', 'Open profile for ' + (profile.display_name || 'player'));
      if (!$('nameInput').readOnly && (!$('nameInput').value || $('nameInput').value === authLabel(user))) {
        $('nameInput').value = profile.display_name || authLabel(user);
      }
      const [skinRes, ownedRes, scoreRes, requestRes] = await Promise.all([
        sb.from('skins').select('id,name,description,tier,price_points,price_lkr,palette,rarity,edition_limit,edition_minted,active').eq('active',true).order('id'),
        sb.from('user_skins').select('skin_id,source').eq('user_id',user.id),
        sb.from('player_scores').select('points').eq('user_id',user.id).maybeSingle(),
        sb.from('skin_requests').select('skin_id,status').eq('user_id',user.id).eq('status','pending')
      ]);
      if (!isCurrentAccount()) return;
      if (skinRes.error) throw skinRes.error;
      if (ownedRes.error) throw ownedRes.error;
      if (scoreRes.error) throw scoreRes.error;
      if (requestRes.error) throw requestRes.error;
      skins = skinRes.data || [];
      ownedSkins = new Set((ownedRes.data || []).map(row => row.skin_id));
      pendingSkins = new Set((requestRes.data || []).map(row => row.skin_id));
      setPointsBalance(scoreRes.data?.points || 0);
      const equipped = skinById(profile.equipped_skin_id) || skinById('classic');
      setRobotPreview(equipped);
      renderSkinShop();
      if (roomState) renderRoom(roomState);
      if (isHost(user)) renderHostRequests();
    } catch (error) {
      if (!isCurrentAccount()) return;
      featureUserId = null;
      featureMessage('profileFeedback', humanError(error), true);
    }
  }

  function humanError(error) {
    const message = String(error?.message || error || 'Something went wrong.');
    const known = {
      not_authenticated:'Sign in with Google first.',
      skin_not_available:'That skin is no longer available.',
      skin_not_owned:'Unlock that skin before equipping it.',
      skin_not_free:'That skin needs points or a payment request.',
      skin_sold_out:'This limited skin is sold out.',
      request_already_pending:'You already have a pending request for this skin.',
      room_full:'That room is full.',
      room_not_found:'Room not found. Check the code and try again.',
      room_not_found_or_expired:'Room not found or its invite has expired.',
      already_in_active_room:'You already have an active room. Resume it or finish it before joining another.',
      room_not_ready:'Wait for another player to join before starting.',
      round_in_progress:'This round is already in progress.',
      not_room_member:'This room is only available to its two players.',
      hider_only:'Only the hider can choose the hidden mob or answer questions.',
      guesser_only:'Only the guesser can ask questions and guess.',
      target_not_selected:'Wait for the hider to choose a mob first.',
      target_already_selected:'The hidden mob has already been locked in for this round.',
      not_your_turn:'It is the other player’s turn.',
      questions_finished:'All five questions have been asked.',
      question_already_used:'Choose a question you have not asked yet.',
      ask_at_least_one_question_first:'Ask at least one question before guessing.',
      answer_required:'Enter an answer before sending it.',
      answer_too_long:'Keep your answer under 160 characters.',
      answer_yes_no_or_not_sure:'Answer with Yes, No, or Not sure.',
      no_question_pending:'There is no unanswered question right now.',
      already_guessed:'You already guessed this round.',
      invalid_mob:'Choose a mob from the list.',
      player_not_found:'No player has that ID. Check the nine digits.',
      cannot_add_self:'You cannot add yourself.',
      friend_blocked:'This friendship cannot be created.',
      friend_not_found:'That player ID was not found.'
    };
    for (const [key,value] of Object.entries(known)) if (message.includes(key)) return value;
    if (message.includes('player_id_exhausted')) return 'No new player IDs are available right now.';
    return message.length > 180 ? message.slice(0,177) + '…' : message;
  }

  $('soloBtn').addEventListener('click', () => {
    closeAllFeaturePanels();
    $('board').classList.add('hidden'); $('creator').classList.add('hidden');
    $('boardBtn').setAttribute('aria-expanded','false'); $('creatorBtn').setAttribute('aria-expanded','false');
    const target=!$('result').classList.contains('hidden')?$('result'):(!$('game').classList.contains('hidden')?$('game'):$('intro'));
    target.scrollIntoView({behavior:matchMedia('(prefers-reduced-motion: reduce)').matches?'auto':'smooth',block:'center'});
  });
  document.addEventListener('keydown',event=>{
    if(event.key==='Escape' && document.body.classList.contains('feature-view-open')){
      const active=FEATURE_PANELS.find(id=>!$(id).classList.contains('hidden'));
      if(active) closePanel(active);
    }
  });

  $('profileBtn').addEventListener('click', () => {
    showPanel('profilePanel');
    if (requireSignIn('profileFeedback')) {
      loadFeatureAccount(currentUser);
      if (profile) $('profileName').focus({preventScroll:true});
    }
  });
  $('shopBtn').addEventListener('click', () => {
    showPanel('shopPanel');
    if (requireSignIn('shopFeedback')) loadFeatureAccount(currentUser);
  });
  $('mpBtn').addEventListener('click', () => {
    showPanel('mpPanel');
    if (requireSignIn('mpFeedback')) {
      $('resumeRoomBtn').classList.toggle('hidden', !localStorage.getItem('guessTheMobMpRoom'));
      if (localStorage.getItem('guessTheMobMpRoom') && !roomState) loadRoom(localStorage.getItem('guessTheMobMpRoom'));
    }
  });
  $('friendsBtn').addEventListener('click', () => {
    showPanel('friendsPanel');
    if (requireSignIn('friendsFeedback')) refreshFriends();
  });
  $('profileBack').onclick = () => closePanel('profilePanel');
  $('shopBack').onclick = () => closePanel('shopPanel');
  $('mpBack').onclick = () => closePanel('mpPanel');
  $('friendsBack').onclick = () => closePanel('friendsPanel');

  $('profileForm').addEventListener('submit', async event => {
    event.preventDefault();
    if (!requireSignIn('profileFeedback')) return;
    const requestUserId=currentUser.id;
    const displayName = $('profileName').value.trim();
    const bio = $('profileBio').value.trim();
    try {
      const {error} = await sb.from('profiles').update({display_name:displayName,bio}).eq('user_id',requestUserId);
      if (error) throw error;
      if (currentUser?.id !== requestUserId) return;
      profile = {...profile,display_name:displayName,bio};
      $('profileBtn').textContent = displayName.slice(0,1).toUpperCase();
      $('profileBtn').setAttribute('aria-label','Open profile for ' + displayName);
      $('nameInput').value = displayName;
      featureMessage('profileFeedback','Profile saved. Your permanent Player ID is ' + profile.player_id + '.');
      if (roomState) await loadRoom(roomState.room_code);
    } catch (error) { if (currentUser?.id === requestUserId) featureMessage('profileFeedback',humanError(error),true); }
  });

  async function refreshFriends() {
    const requestUserId=currentUser?.id;
    if (!requestUserId) return;
    const requestVersion=++friendLoadVersion;
    const isCurrentRequest=()=>currentUser?.id===requestUserId && requestVersion===friendLoadVersion;
    try {
      const friends = await rpc('list_player_friends');
      if (!isCurrentRequest()) return;
      renderFriends(Array.isArray(friends) ? friends : []);
    } catch (error) {
      if (!isCurrentRequest()) return;
      featureMessage('friendsFeedback',humanError(error),true);
    }
  }
  function renderFriends(friends) {
    const list=$('friendsList'); list.replaceChildren();
    if (!friends.length) {
      const empty=document.createElement('p'); empty.className='muted';
      empty.textContent='No friends yet. Add someone with their nine-digit Player ID.'; list.appendChild(empty); return;
    }
    for (const friend of friends) {
      const card=document.createElement('article'); card.className='friend-card';
      const avatar=document.createElement('span'); avatar.className='friend-avatar';
      avatar.style.backgroundColor=cleanColor(friend.palette?.body,'#5ee7f0');
      avatar.style.borderColor=cleanColor(friend.palette?.accent,'#ffd166');
      const info=document.createElement('div'); info.className='friend-info';
      const name=document.createElement('strong'); name.textContent=friend.display_name||'Player';
      const id=document.createElement('small'); id.textContent='ID '+(friend.player_id||'---------');
      info.append(name,id);
      const remove=document.createElement('button'); remove.type='button'; remove.className='feature-back'; remove.textContent='REMOVE';
      remove.setAttribute('aria-label','Remove '+(friend.display_name||'player')+' from friends');
      remove.onclick=()=>removeFriend(friend.player_id);
      card.append(avatar,info,remove); list.appendChild(card);
    }
  }
  $('friendForm').addEventListener('submit',async event=>{
    event.preventDefault();
    if (!requireSignIn('friendsFeedback')) return;
    const playerId=$('friendIdInput').value.trim();
    if (!/^\d{9}$/.test(playerId)) { featureMessage('friendsFeedback','Enter a nine-digit Player ID.',true); return; }
    const requestUserId=currentUser.id;
    try {
      featureMessage('friendsFeedback','Adding friend…');
      await rpc('add_friend_by_player_id',{p_player_id:playerId});
      if (currentUser?.id !== requestUserId) return;
      $('friendIdInput').value='';
      featureMessage('friendsFeedback','Friend added. You are now in each other’s friends lists.');
      await refreshFriends();
    } catch(error) { if (currentUser?.id === requestUserId) featureMessage('friendsFeedback',humanError(error),true); }
  });
  async function removeFriend(playerId) {
    if (!requireSignIn('friendsFeedback')) return;
    const requestUserId=currentUser.id;
    try {
      const removed=await rpc('remove_friend_by_player_id',{p_player_id:playerId});
      if (currentUser?.id !== requestUserId) return;
      featureMessage('friendsFeedback',removed?'Friend removed.':'That player is not in your friends list.');
      await refreshFriends();
    } catch(error) { if (currentUser?.id === requestUserId) featureMessage('friendsFeedback',humanError(error),true); }
  }

  function previewElement(palette, extraClass='') {
    const preview = document.createElement('div');
    preview.className = 'robot-skin-preview ' + extraClass;
    preview.setAttribute('aria-hidden','true');
    preview.style.setProperty('--skin-body',cleanColor(palette?.body,'#5ee7f0'));
    preview.style.setProperty('--skin-accent',cleanColor(palette?.accent,'#ffd166'));
    preview.style.setProperty('--skin-eye',cleanColor(palette?.eye,'#ffffff'));
    preview.innerHTML = '<span class="preview-antenna"></span><span class="preview-head"><i></i><i></i></span><span class="preview-body"><i></i></span><span class="preview-legs"></span>';
    return preview;
  }

  function renderSkinShop() {
    const list = $('skinList');
    list.replaceChildren();
    for (const skin of skins) {
      const card = document.createElement('article');
      card.className = 'skin-card';
      card.appendChild(previewElement(skin.palette));
      const info = document.createElement('div');
      info.className = 'skin-info';
      const title = document.createElement('h3');
      title.textContent = skin.name;
      const description = document.createElement('p');
      description.textContent = skin.description || '';
      const badges = document.createElement('div');
      badges.className = 'skin-badges';
      const rarity = document.createElement('span');
      rarity.className = 'skin-badge ' + (skin.rarity || 'common');
      rarity.textContent = String(skin.rarity || 'common').toUpperCase();
      badges.appendChild(rarity);
      if (skin.edition_limit) {
        const edition = document.createElement('span');
        edition.className = 'skin-badge ' + (skin.edition_limit === 1 ? 'legendary' : 'rare');
        edition.textContent = 'EDITION ' + Math.min(skin.edition_minted || 0,skin.edition_limit) + '/' + skin.edition_limit;
        badges.appendChild(edition);
      }
      info.append(title,description,badges);
      card.appendChild(info);
      const actions = document.createElement('div');
      actions.className = 'skin-actions';
      const alreadyOwned = ownedSkins.has(skin.id);
      const host = isHost(currentUser);
      if (alreadyOwned || host) {
        const equip = document.createElement('button');
        equip.type = 'button';
        equip.className = 'skin-action' + (profile?.equipped_skin_id === skin.id ? ' secondary' : '');
        equip.textContent = profile?.equipped_skin_id === skin.id ? 'EQUIPPED' : 'EQUIP';
        equip.disabled = profile?.equipped_skin_id === skin.id;
        equip.onclick = () => equipSkin(skin);
        actions.appendChild(equip);
      } else if (skin.tier === 'free') {
        const claim = document.createElement('button');
        claim.type='button'; claim.className='skin-action'; claim.textContent='CLAIM FREE';
        claim.onclick=()=>claimSkin(skin);
        actions.appendChild(claim);
      } else if (skin.tier === 'points') {
        const buy = document.createElement('button');
        buy.type='button'; buy.className='skin-action'; buy.textContent='UNLOCK · ' + skin.price_points + ' POINTS';
        buy.onclick=()=>buyWithPoints(skin);
        actions.appendChild(buy);
      } else {
        const isSoldOut = skin.edition_limit && skin.edition_minted >= skin.edition_limit;
        const purchase = document.createElement('button');
        purchase.type='button'; purchase.className='skin-action';
        purchase.textContent = isSoldOut ? 'SOLD OUT' : 'GIVE MONEY TO JANITH · LKR ' + skin.price_lkr;
        purchase.disabled = !!isSoldOut || pendingSkins.has(skin.id);
        if (pendingSkins.has(skin.id)) purchase.textContent='REQUEST PENDING';
        purchase.onclick=()=>requestPaidSkin(skin);
        actions.appendChild(purchase);
        const note = document.createElement('small');
        note.className='skin-note';
        note.textContent='This creates a request; it does not transfer money. Pay Janith outside the game, then wait for approval.';
        card.appendChild(note);
      }
      card.appendChild(actions);
      list.appendChild(card);
    }
    if (!skins.length) {
      const empty=document.createElement('p'); empty.className='muted'; empty.textContent='No skins are available right now.'; list.appendChild(empty);
    }
  }

  async function refreshShop() {
    const requestUserId=currentUser?.id;
    if (!requestUserId) return;
    const [ownedRes,requestRes,scoreRes] = await Promise.all([
      sb.from('user_skins').select('skin_id,source').eq('user_id',requestUserId),
      sb.from('skin_requests').select('skin_id,status').eq('user_id',requestUserId).eq('status','pending'),
      sb.from('player_scores').select('points').eq('user_id',requestUserId).maybeSingle()
    ]);
    if (currentUser?.id !== requestUserId) return;
    if (ownedRes.error) throw ownedRes.error;
    if (requestRes.error) throw requestRes.error;
    if (scoreRes.error) throw scoreRes.error;
    ownedSkins = new Set((ownedRes.data||[]).map(row=>row.skin_id));
    pendingSkins = new Set((requestRes.data||[]).map(row=>row.skin_id));
    setPointsBalance(scoreRes.data?.points||0);
    renderSkinShop();
  }

  async function claimSkin(skin) {
    if (!requireSignIn('shopFeedback')) return;
    const requestUserId=currentUser.id;
    try { await rpc('claim_free_robot_skin',{p_skin_id:skin.id}); if(currentUser?.id!==requestUserId)return; featureMessage('shopFeedback',skin.name+' added to your collection.'); await refreshShop(); }
    catch(error){if(currentUser?.id===requestUserId)featureMessage('shopFeedback',humanError(error),true);}
  }
  async function buyWithPoints(skin) {
    if (!requireSignIn('shopFeedback')) return;
    const requestUserId=currentUser.id;
    try {
      const purchased=await rpc('purchase_skin_with_points',{p_skin_id:skin.id});
      if(currentUser?.id!==requestUserId)return;
      if (!purchased) { featureMessage('shopFeedback','Not enough points yet. Win solo rounds to earn points.',true); return; }
      featureMessage('shopFeedback',skin.name+' unlocked.');
      await refreshShop();
    } catch(error){if(currentUser?.id===requestUserId)featureMessage('shopFeedback',humanError(error),true);}
  }
  async function requestPaidSkin(skin) {
    if (!requireSignIn('shopFeedback')) return;
    const requestUserId=currentUser.id;
    const ok=window.confirm('Create a request for '+skin.name+' (LKR '+skin.price_lkr+')? This game will not collect or transfer money. Pay Janith outside the game; the skin unlocks after Janith approves your request.');
    if (!ok) return;
    if(currentUser?.id!==requestUserId)return;
    try {
      await rpc('request_premium_skin',{p_skin_id:skin.id,p_note:'User requested this skin. Payment must be made outside the game.'});
      if(currentUser?.id!==requestUserId)return;
      featureMessage('shopFeedback','Request sent. No money was transferred. After paying Janith outside the game, wait for approval.');
      await refreshShop();
    } catch(error){if(currentUser?.id===requestUserId)featureMessage('shopFeedback',humanError(error),true);}
  }
  async function equipSkin(skin) {
    const requestUserId=currentUser?.id;
    if (!requestUserId) return;
    try {
      await rpc('equip_robot_skin',{p_skin_id:skin.id});
      if(currentUser?.id!==requestUserId)return;
      profile={...profile,equipped_skin_id:skin.id};
      setRobotPreview(skin);
      featureMessage('profileFeedback',skin.name+' equipped.');
      renderSkinShop();
    } catch(error){if(currentUser?.id===requestUserId)featureMessage('shopFeedback',humanError(error),true);}
  }

  async function renderHostRequests() {
    let hostBox=$('hostRequests');
    if (!hostBox) {
      hostBox=document.createElement('section');
      hostBox.id='hostRequests';
      hostBox.className='host-requests';
      $('shopPanel').appendChild(hostBox);
    }
    const {data,error}=await sb.from('skin_requests').select('id,user_id,skin_id,price_lkr,note,created_at').eq('status','pending').order('created_at',{ascending:true}).limit(50);
    if (error) { hostBox.textContent='Could not load skin requests.'; return; }
    hostBox.replaceChildren();
    const heading=document.createElement('h3'); heading.textContent='Pending skin requests'; hostBox.appendChild(heading);
    if (!data?.length) { const empty=document.createElement('p'); empty.className='muted'; empty.textContent='No pending requests.'; hostBox.appendChild(empty); return; }
    for (const request of data) {
      const skin=skinById(request.skin_id);
      const row=document.createElement('div'); row.className='host-request-row';
      const detail=document.createElement('p');
      detail.textContent=(skin?.name||request.skin_id)+' · LKR '+request.price_lkr+' · '+new Date(request.created_at).toLocaleString()+' — approve only after payment is confirmed outside the game.';
      const approve=document.createElement('button'); approve.type='button'; approve.className='skin-action'; approve.textContent='APPROVE';
      approve.onclick=()=>reviewRequest(request.id,true);
      const reject=document.createElement('button'); reject.type='button'; reject.className='feature-back'; reject.textContent='REJECT';
      reject.onclick=()=>reviewRequest(request.id,false);
      row.append(detail,approve,reject); hostBox.appendChild(row);
    }
  }
  async function reviewRequest(id,approve) {
    try {
      const ok=await rpc('review_skin_request',{p_request_id:id,p_approve:approve});
      featureMessage('shopFeedback',ok?(approve?'Request approved. Skin granted.':'Request rejected.'):'Request is no longer pending or the limited skin sold out.');
      await renderHostRequests();
    } catch(error){featureMessage('shopFeedback',humanError(error),true);}
  }

  function setRoomMessage(text,error=false){ featureMessage('mpFeedback',text,error); }
  function roomError(error){ setRoomMessage(humanError(error),true); }
  function updateRoomChannel(state) {
    if (roomChannel && roomState?.room_id===state.room_id) return;
    if (roomChannel) { sb.removeChannel(roomChannel); roomChannel=null; }
    roomChannel=sb.channel('mob-room-'+state.room_id)
      .on('postgres_changes',{event:'*',schema:'public',table:'mob_multiplayer_rooms',filter:'id=eq.'+state.room_id},()=>{
        clearTimeout(roomRefreshTimer);
        roomRefreshTimer=setTimeout(()=>loadRoom(state.room_code),180);
      })
      .subscribe(status=>{
        if (status==='SUBSCRIBED') loadRoom(state.room_code);
        if (status==='CHANNEL_ERROR' || status==='TIMED_OUT') setRoomMessage('Live sync is reconnecting. Room state will refresh when connected.',true);
      });
  }
  function setRoomState(state) {
    if (!state || state.protocol_version!==2) throw new Error('This game version cannot open that room. Refresh the page and try again.');
    if (!currentUser || (state.player1?.id!==currentUser.id && state.player2?.id!==currentUser.id)) throw new Error('This room is not available to the signed-in player.');
    const previousStatus=roomState?.status;
    roomState=state;
    localStorage.setItem('guessTheMobMpRoom',state.room_code);
    $('mpLobby').classList.add('hidden');
    $('mpRoom').classList.remove('hidden');
    $('roomCodeDisplay').textContent=state.room_code;
    $('resumeRoomBtn').classList.remove('hidden');
    updateRoomChannel(state);
    renderRoom(state);
    if (state.status==='complete' && previousStatus!=='complete') refreshShop().catch(error=>featureMessage('shopFeedback',humanError(error),true));
  }
  async function loadRoom(code) {
    if (!currentUser || !code) return;
    const requestVersion=++roomRequestVersion;
    const requestUserId=currentUser.id;
    try {
      const state=await rpc('get_mob_room_state',{p_room_code:code});
      if (requestVersion!==roomRequestVersion || currentUser?.id!==requestUserId || state?.room_code!==code) return;
      setRoomState(state);
    } catch(error) {
      if (requestVersion!==roomRequestVersion || currentUser?.id!==requestUserId) return;
      if (roomState?.room_code!==code) {
        $('mpRoom').classList.add('hidden');
        $('mpLobby').classList.remove('hidden');
      }
      roomError(error);
    }
  }
  async function roomAction(name,args={}) {
    if (!currentUser) { setRoomMessage('Sign in before taking a turn.',true); return null; }
    const requestUserId=currentUser.id;
    const expectedRoomId=args.p_room_id||null;
    try {
      const result=await rpc(name,args);
      const state=result?.state||result;
      if (currentUser?.id!==requestUserId) return null;
      if (expectedRoomId && (roomState?.room_id!==expectedRoomId || state?.room_id!==expectedRoomId)) return null;
      roomRequestVersion++;
      setRoomState(state);
      return result;
    } catch(error){
      if(currentUser?.id!==requestUserId || (expectedRoomId && roomState?.room_id!==expectedRoomId)) return null;
      roomError(error); return null;
    }
  }
  $('createRoomBtn').onclick=async()=>{
    if (!requireSignIn('mpFeedback')) return;
    setRoomMessage('Creating a private two-player room…');
    const state=await roomAction('create_mob_room');
    if (state) setRoomMessage(state.status==='waiting'?'Room created. Share the code with one signed-in player.':'Your active room was reopened.');
  };
  $('joinRoomForm').addEventListener('submit',async event=>{
    event.preventDefault();
    if (!requireSignIn('mpFeedback')) return;
    const code=$('roomCodeInput').value.trim().toUpperCase();
    if (!/^[A-Z0-9]{12}$/.test(code)) { setRoomMessage('Enter a valid 12-character room code.',true); return; }
    setRoomMessage('Joining room…');
    await roomAction('join_mob_room',{p_room_code:code});
  });
  $('resumeRoomBtn').onclick=()=>loadRoom(localStorage.getItem('guessTheMobMpRoom'));
  $('copyRoomCodeBtn').onclick=async()=>{
    try { await navigator.clipboard.writeText(roomState.room_code); setRoomMessage('Room code copied.'); }
    catch { setRoomMessage('Room code: '+roomState.room_code); }
  };
  $('leaveRoomBtn').onclick=()=>{
    roomRequestVersion++;
    if (roomChannel) { sb.removeChannel(roomChannel); roomChannel=null; }
    roomState=null;
    localStorage.removeItem('guessTheMobMpRoom');
    $('mpRoom').classList.add('hidden'); $('mpLobby').classList.remove('hidden');
    $('resumeRoomBtn').classList.add('hidden'); setRoomMessage('You left the room view. The room remains available until it expires.');
  };

  function playerDisplay(player) {
    if (!player) return 'Waiting for player…';
    return (player.display_name||'Player')+' · ID '+(player.player_id||'---------');
  }
  function renderPlayerCard(id,player) {
    const card=$(id); card.replaceChildren();
    if (!player) { card.textContent='Waiting for player…'; card.classList.remove('me'); return; }
    const equipped=skinById(player.equipped_skin_id);
    card.appendChild(previewElement(equipped?.palette,'room-robot-preview'));
    const name=document.createElement('strong'); name.textContent=player.display_name||'Player';
    const handle=document.createElement('small'); handle.textContent='ID '+(player.player_id||'---------')+(player.id===currentUser.id?' · YOU':'');
    card.append(name,handle); card.classList.toggle('me',player.id===currentUser.id);
  }
  function button(label,className,handler,disabled=false) {
    const b=document.createElement('button'); b.type='button'; b.className=className; b.textContent=label; b.disabled=disabled; b.onclick=handler; return b;
  }
  function appendMobSelect(actions,labelText,buttonText,onSubmit) {
    const form=document.createElement('form'); form.className='room-select-form';
    const label=document.createElement('label'); label.textContent=labelText; label.htmlFor='mpMobChoice';
    const select=document.createElement('select'); select.id='mpMobChoice'; select.className='input'; select.required=true;
    const placeholder=document.createElement('option'); placeholder.value=''; placeholder.textContent='Choose a mob…'; placeholder.disabled=true; placeholder.selected=true; select.appendChild(placeholder);
    for (const mob of MOBS) { const option=document.createElement('option'); option.value=mob.n; option.textContent=mob.n; select.appendChild(option); }
    const submit=button(buttonText,'btn',null); submit.type='submit';
    form.append(label,select,submit);
    form.addEventListener('submit',event=>{event.preventDefault();if(select.value)onSubmit(select.value);});
    actions.appendChild(form);
  }
  function appendGuessForm(actions,state) {
    appendMobSelect(actions,'Make your guess','SUBMIT GUESS',mobName=>roomAction('guess_mob',{p_room_id:state.room_id,p_mob_name:mobName}));
  }
  function appendAnswerControls(actions,state,pendingQuestion) {
    if (['h','b','f','g','t'].includes(pendingQuestion.question_key)) {
      for (const answer of ['Yes','No','Not sure']) {
        actions.appendChild(button(answer.toUpperCase(),'qbtn',()=>roomAction('answer_mob_question',{p_room_id:state.room_id,p_answer:answer})));
      }
      return;
    }
    const form=document.createElement('form'); form.className='room-select-form';
    const label=document.createElement('label'); label.textContent='Your answer'; label.htmlFor='mpHiderAnswer';
    const input=document.createElement('input'); input.id='mpHiderAnswer'; input.className='input'; input.type='text'; input.maxLength=160; input.required=true; input.autocomplete='off'; input.placeholder='Type a helpful answer';
    const submit=button('SEND ANSWER','btn',null); submit.type='submit';
    form.append(label,input,submit);
    form.addEventListener('submit',event=>{event.preventDefault();const answer=input.value.trim();if(answer)roomAction('answer_mob_question',{p_room_id:state.room_id,p_answer:answer});});
    actions.appendChild(form);
    input.focus({preventScroll:true});
  }
  function renderQuestionLog(state) {
    const list=$('mpQuestionLog'); list.replaceChildren();
    (state.question_log||[]).forEach((item,index)=>{
      const li=document.createElement('li');
      const actor=item.player_id===state.player1?.id?state.player1:state.player2;
      const who=document.createElement('b'); who.textContent='Q'+(index+1)+' · '+(actor?.display_name||'Player')+': ';
      li.append(who,document.createTextNode(item.question+(item.answer ? ' — '+item.answer : ' — waiting for the hider…')));
      list.appendChild(li);
    });
    for (const [id,guess] of Object.entries(state.guesses||{})) {
      const player=id===state.player1?.id?state.player1:state.player2;
      const attempts=Array.isArray(guess.attempts)?guess.attempts:(guess.mob?[guess.mob]:[]);
      attempts.forEach((mobName,index)=>{
        const li=document.createElement('li');
        const who=document.createElement('b'); who.textContent=(player?.display_name||'Player')+' · guess '+(index+1)+': ';
        const correct=!!guess.correct && index===attempts.length-1;
        li.append(who,document.createTextNode(mobName+(correct?' — correct!':' — not this one.')));
        list.appendChild(li);
      });
    }
  }
  function renderRoom(state) {
    renderPlayerCard('player1Card',state.player1);
    renderPlayerCard('player2Card',state.player2);
    renderQuestionLog(state);
    const status=$('roomStatus');
    const actions=$('mpActions'); actions.replaceChildren();
    const me=currentUser?.id;
    const isHider=state.hider_id===me;
    const isGuesser=state.guesser_id===me;
    const myTurn=state.turn_user_id===me;
    if (state.expired) {
      status.textContent='This room invite has expired. Create a new room to keep playing.';
      actions.appendChild(button('CREATE NEW ROOM','btn',()=>roomAction('create_mob_room')));
      return;
    }
    if (state.status==='waiting') {
      status.textContent='Waiting for one player to join. Share the code above.';
      return;
    }
    if (state.status==='ready') {
      status.textContent='Both players are in. Either player can start a shared round.';
      actions.appendChild(button('START SHARED ROUND','btn',()=>roomAction('start_mob_round',{p_room_id:state.room_id})));
      return;
    }
    if (state.status==='playing') {
      if (!state.target_locked) {
        if (isHider) {
          status.textContent='You are the hider. Choose the mob and keep it secret while you answer questions.';
          appendMobSelect(actions,'Choose the hidden mob','HIDE THIS MOB',mobName=>roomAction('choose_mob_target',{p_room_id:state.room_id,p_mob_name:mobName}));
        } else {
          const hider=state.hider_id===state.player1?.id?state.player1:state.player2;
          status.textContent='You are the guesser. Waiting for '+(hider?.display_name||'the hider')+' to choose a mob.';
        }
        return;
      }

      const log=state.question_log||[];
      const pendingQuestion=log.length?log[log.length-1]:null;
      const answerPending=!!pendingQuestion && (pendingQuestion.answer===null || pendingQuestion.answer===undefined);
      if (isHider) {
        status.textContent='You are the hider. Your mob is '+(state.hidden_mob||'selected')+'. Answer the guesser honestly.';
        if (myTurn && answerPending) appendAnswerControls(actions,state,pendingQuestion);
        else if (!myTurn) status.textContent+=' Waiting for the guesser to ask or guess.';
        return;
      }
      if (isGuesser) {
        const ownGuess=state.guesses?.[me];
        status.textContent='You are the guesser · '+state.question_count+' / 5 questions used.';
        if (ownGuess && !ownGuess.correct) status.textContent+=' That guess was not right; you can try again.';
        if (!myTurn) {
          const hider=state.hider_id===state.player1?.id?state.player1:state.player2;
          status.textContent+=' Waiting for '+(hider?.display_name||'the hider')+' to answer.';
          return;
        }
        if (answerPending) { status.textContent+=' Waiting for the hider to answer.'; return; }
        if (state.question_count<5) {
          for (const [key,label] of Object.entries(FEATURE_QUESTIONS)) {
            if ((state.used_questions||[]).includes(key)) continue;
            actions.appendChild(button(label,'qbtn',()=>roomAction('ask_mob_question',{p_room_id:state.room_id,p_question_key:key})));
          }
        }
        if (state.question_count>=1) {
          if (state.question_count>=5) appendGuessForm(actions,state);
          else actions.appendChild(button('GUESS NOW','btn',()=>{actions.replaceChildren();appendGuessForm(actions,state);}));
        }
        return;
      }
      status.textContent='Waiting for the other player.';
      return;
    }
    if (state.status==='complete') {
      const result=document.createElement('div'); result.className='mp-result';
      const headline=document.createElement('strong');
      headline.textContent=state.winner_id ? (state.winner_id===me?'You guessed it! +10 points':'The other player guessed it.') : 'No one guessed the mob.';
      const detail=document.createElement('p'); detail.textContent='The hidden mob was '+(state.hidden_mob||'unknown')+'.';
      result.append(headline,detail); actions.appendChild(result);
      status.textContent='Round '+state.round_number+' complete. Roles swap in the next round.';
      actions.appendChild(button('PLAY NEXT ROUND · SWAP ROLES','btn',()=>roomAction('start_mob_round',{p_room_id:state.room_id})));
      return;
    }
    status.textContent='Room state could not be read. Refresh and try again.';
  }

  // Auth events can arrive before or after this file loads; both paths converge here.
  sb.auth.onAuthStateChange((_event,session)=>loadFeatureAccount(session?.user||null));
  sb.auth.getSession().then(({data})=>loadFeatureAccount(data.session?.user||null));
})();
