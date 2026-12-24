/* Settings extension: the taskbar display. Status text is always rendered as text. */
(() => {
  let busy = false, taskbar = {mode:'off',supported:true};
  const el = id => document.getElementById(id);
  const t = (en, pt, ko, tr) => typeof uiLang === 'undefined' ? en : uiLang === 'pt-BR' ? pt : uiLang === 'ko' ? ko : uiLang === 'tr' ? tr : en;
  async function refresh(){
    try { taskbar=await invoke('get_taskbar_options')||taskbar; drawTaskbar(); }
    catch(error){ strip(errText(error)); }
  }
  function drawTaskbar(){
    if(typeof applyTaskbarAppearance==='function')applyTaskbarAppearance(taskbar.mode);
    el('taskbar-position').value=taskbar.mode;el('taskbar-position').disabled=!taskbar.supported||busy;
    const statusMessages={
      'No free space on the taskbar. Try the other side.':'Sem espaço livre na barra. Tente o outro lado.',
      'Windows did not expose the taskbar buttons. Use the tray to open Settings.':'Não foi possível identificar os botões da barra. Abra as configurações pelo ícone perto do relógio.',
      'Waiting for the Windows taskbar':'Aguardando a barra de tarefas do Windows',
      'Waiting for the taskbar child window':'Preparando a exibição na barra de tarefas',
      'Windows taskbar accessibility is unavailable':'Não foi possível acessar a barra de tarefas do Windows',
      'Unable to create the taskbar panel':'Não foi possível abrir a faixa na barra de tarefas',
      'Taskbar integration is unavailable because Windows DPI contexts differ. Use the tray to open Settings.':'O Windows não permitiu a exibição na barra devido às configurações de escala. Abra as configurações pelo ícone perto do relógio.',
      'Windows did not expose the taskbar child window.':'Não foi possível acessar a exibição na barra de tarefas do Windows.',
      'Unable to create the taskbar child window. Use the tray to open Settings.':'Não foi possível abrir a exibição na barra. Abra as configurações pelo ícone perto do relógio.',
      'Unable to schedule taskbar child creation.':'Não foi possível iniciar a exibição na barra de tarefas.'
    };
    const koStatusMessages={
      'No free space on the taskbar. Try the other side.':'작업 표시줄에 빈 공간이 없어요. 반대쪽을 선택해 보세요.',
      'Windows did not expose the taskbar buttons. Use the tray to open Settings.':'Windows에서 작업 표시줄 버튼을 확인할 수 없어요. 시계 옆 아이콘에서 설정을 여세요.',
      'Waiting for the Windows taskbar':'Windows 작업 표시줄 대기 중',
      'Waiting for the taskbar child window':'작업 표시줄 표시 준비 중',
      'Windows taskbar accessibility is unavailable':'Windows 작업 표시줄에 접근할 수 없음',
      'Unable to create the taskbar panel':'작업 표시줄 패널을 열 수 없음',
      'Taskbar integration is unavailable because Windows DPI contexts differ. Use the tray to open Settings.':'Windows 배율 설정 때문에 작업 표시줄에 표시할 수 없어요. 시계 옆 아이콘에서 설정을 여세요.',
      'Windows did not expose the taskbar child window.':'Windows 작업 표시줄의 표시 영역에 접근할 수 없어요.',
      'Unable to create the taskbar child window. Use the tray to open Settings.':'작업 표시줄에 표시할 수 없어요. 시계 옆 아이콘에서 설정을 여세요.',
      'Unable to schedule taskbar child creation.':'작업 표시줄 표시를 시작할 수 없어요.'
    };
    const trStatusMessages={
      'No free space on the taskbar. Try the other side.':'Görev çubuğunda boş yer yok. Diğer tarafı deneyin.',
      'Windows did not expose the taskbar buttons. Use the tray to open Settings.':"Windows görev çubuğu düğmelerini bildirmedi. Ayarlar'ı tepsiden açın.",
      'Waiting for the Windows taskbar':'Windows görev çubuğu bekleniyor',
      'Waiting for the taskbar child window':'Görev çubuğu penceresi bekleniyor',
      'Windows taskbar accessibility is unavailable':'Windows görev çubuğu erişilebilirliği kullanılamıyor',
      'Unable to create the taskbar panel':'Görev çubuğu paneli oluşturulamadı',
      'Taskbar integration is unavailable because Windows DPI contexts differ. Use the tray to open Settings.':"Windows DPI bağlamları farklı olduğu için görev çubuğu entegrasyonu kullanılamıyor. Ayarlar'ı tepsiden açın.",
      'Windows did not expose the taskbar child window.':'Windows görev çubuğu penceresini bildirmedi.',
      'Unable to create the taskbar child window. Use the tray to open Settings.':"Görev çubuğu penceresi oluşturulamadı. Ayarlar'ı tepsiden açın.",
      'Unable to schedule taskbar child creation.':'Görev çubuğu penceresinin oluşturulması zamanlanamadı.'
    };
    const status=taskbar.status||'';
    const messages=t(null,statusMessages,koStatusMessages,trStatusMessages);
    const text=!taskbar.supported?t('Available on Windows.','Disponível no Windows.','Windows에서 사용할 수 있어요.',"Windows'ta kullanılabilir."):(messages?(messages[status]||status):status);
    el('taskbar-status').hidden=!text;el('taskbar-status').textContent=text;
    el('taskbar-title').textContent=t('Taskbar','Barra de tarefas','작업 표시줄','Görev çubuğu');el('taskbar-position-label').textContent=t('Show rings in','Mostrar os anéis em','링 표시 위치','Halkaların yeri');
    const labels=[t('Notch','Notch','노치','Çentik'),t('Taskbar, left','Barra de tarefas, à esquerda','작업 표시줄 왼쪽','Görev çubuğu, solda'),t('Taskbar, right','Barra de tarefas, à direita','작업 표시줄 오른쪽','Görev çubuğu, sağda')];
    [...el('taskbar-position').options].forEach((o,i)=>o.textContent=labels[i]);
    el('taskbar-help').textContent=t('On the taskbar, the rings use its free space: hover one for its card, click it to refresh, right-click for Settings. They hide when there is no room, the taskbar is hidden or an app is full screen.','Na barra de tarefas, os anéis usam o espaço livre: passe o mouse sobre um para ver o cartão, clique para atualizar e clique com o botão direito para abrir as configurações. Eles somem quando falta espaço, quando a barra está oculta ou quando um app está em tela cheia.','작업 표시줄에서는 링이 빈 공간에 표시돼요. 링에 포인터를 올리면 카드가 표시되고 링을 클릭하면 측정값을 새로 고치며 마우스 오른쪽 버튼을 클릭하면 설정이 열려요. 공간이 부족하거나 작업 표시줄이 숨겨져 있거나 앱이 전체 화면이면 링이 사라져요.',"Görev çubuğunda halkalar boş alanı kullanır: kartını görmek için birinin üzerine gelin, yenilemek için tıklayın, Ayarlar için sağ tıklayın. Yer kalmadığında, görev çubuğu gizliyken veya bir uygulama tam ekranken gizlenirler.");
  }
  async function saveTaskbar(){
    busy=true;
    try{taskbar=await invoke('set_taskbar_options',{mode:el('taskbar-position').value});toast();}
    catch(error){strip(errText(error));}
    finally{busy=false;await refresh();}
  }
  el('taskbar-position').addEventListener('change',saveTaskbar);
  window.addEventListener('focus',refresh);
  refresh();setInterval(()=>{if(!document.hidden&&!busy)refresh();},2500);
})();
