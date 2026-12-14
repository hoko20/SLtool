import Foundation

/// 局域网文件传输网页（单文件静态页 + JSON API）。
///
/// 服务端只吐这一份 HTML，目录数据由 /list 返回，所有操作通过 fetch 完成，
/// 不刷新页面。CSS / JS / SVG 全部内联，不请求任何外部资源。
/// 布局与交互参考 LCSign 传输页，品牌、配色、图标、文案均为 SLtool 自有。
enum SLWiFiWebUI {

    // MARK: - 图标

    static let iconSun = #"""<svg viewBox="0 0 24 24" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41"/></svg>"""#

    static let iconAuto = #"""<svg viewBox="0 0 24 24" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="3" width="20" height="14" rx="2"/><path d="M8 21h8M12 17v4"/></svg>"""#

    static let iconMoon = #"""<svg viewBox="0 0 24 24" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z"/></svg>"""#

    static let iconUpload = #"""<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/></svg>"""#

    static let iconFolderPlus = #"""<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z"/><line x1="12" y1="10" x2="12" y2="16"/><line x1="9" y1="13" x2="15" y2="13"/></svg>"""#

    static let iconRefresh = #"""<svg viewBox="0 0 24 24" width="14" height="14" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 12a9 9 0 1 0 9-9 9.75 9.75 0 0 0-6.74 2.74L3 8"/><path d="M3 3v5h5"/></svg>"""#

    // MARK: - 样式

    static let css = #"""
    :root{
      --bg:#F5F6F8;--card:#FFFFFF;--text:#1C1C1E;--muted:#8A8E8A;
      --border:#E7E9E7;--accent:#2E6B54;--accent-soft:#EAF3EE;
      --hover:#F3F5F3;--track:#E9EBE9;--shadow:0 1px 2px rgba(20,40,30,.05);
      --danger:#D64545;
    }
    html[data-theme="dark"]{
      --bg:#1A1C1A;--card:#262926;--text:#EDEFEC;--muted:#98A098;
      --border:#383C38;--accent:#5DBB95;--accent-soft:#263B31;
      --hover:#313531;--track:#3B3F3B;--shadow:none;--danger:#FF6B6B;
    }
    *{box-sizing:border-box}
    html,body{margin:0;padding:0}
    body{background:var(--bg);color:var(--text);min-height:100vh;
      font:14px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,"PingFang SC","Microsoft YaHei",sans-serif;
      -webkit-font-smoothing:antialiased}
    a{color:var(--accent);text-decoration:none}
    .container{max-width:920px;margin:0 auto;padding:30px 20px 48px}
    .header{margin-bottom:26px}
    .header-top{display:flex;align-items:center;justify-content:space-between;gap:16px}
    .header-brand{display:flex;align-items:center;gap:11px}
    .app-icon{width:36px;height:36px;border-radius:10px;display:flex;align-items:center;justify-content:center;
      background:linear-gradient(145deg,#43A984,#1D5A44);color:#fff;font-weight:800;font-size:14px;
      letter-spacing:-.5px;box-shadow:0 3px 10px rgba(46,107,84,.22)}
    h1{font-size:21px;font-weight:650;margin:0;letter-spacing:-.3px}
    .theme-switcher{display:flex;align-items:center;gap:2px;padding:3px;background:var(--card);
      border:1px solid var(--border);border-radius:999px;box-shadow:var(--shadow)}
    .theme-btn{width:32px;height:30px;border:0;background:transparent;color:var(--muted);
      border-radius:999px;display:flex;align-items:center;justify-content:center;cursor:pointer;transition:.18s}
    .theme-btn:hover{background:var(--hover);color:var(--text)}
    .theme-btn.active{background:var(--text);color:var(--card)}
    .prologue{margin-top:16px;color:var(--muted);font-size:13px}
    .prologue code{background:var(--card);border:1px solid var(--border);border-radius:5px;
      padding:1px 6px;font-size:12px;color:var(--text)}
    .toolbar{display:flex;align-items:center;justify-content:space-between;gap:12px;
      margin-bottom:14px;flex-wrap:wrap}
    .breadcrumb{font-size:15px;font-weight:600;display:flex;align-items:center;
      min-width:0;flex-wrap:wrap}
    .breadcrumb-item{cursor:pointer;color:var(--accent);white-space:nowrap}
    .breadcrumb-item.active{color:var(--text);cursor:default}
    .breadcrumb-sep{color:var(--muted);margin:0 6px;font-weight:400}
    .toolbar-right{display:flex;gap:8px;flex-wrap:wrap}
    .btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;height:34px;
      padding:0 12px;border-radius:9px;font-size:13px;font-weight:500;cursor:pointer;
      border:1px solid var(--border);background:var(--card);color:var(--text);
      transition:.15s;white-space:nowrap}
    .btn:hover{background:var(--hover);border-color:var(--accent)}
    .btn-primary{background:var(--accent);border-color:var(--accent);color:#fff}
    .btn-primary:hover{filter:brightness(1.06)}
    .btn:disabled{opacity:.5;cursor:not-allowed}
    .file-list-container{background:var(--card);border:1px solid var(--border);
      border-radius:14px;overflow:hidden;box-shadow:var(--shadow)}
    .file-table{width:100%;border-collapse:collapse;table-layout:fixed}
    .file-table tr{border-bottom:1px solid var(--border)}
    .file-table tr:last-child{border-bottom:0}
    .file-table td{padding:0 14px;height:52px;vertical-align:middle;font-size:14px}
    .cell-icon{width:46px;text-align:center;color:var(--muted)}
    .cell-icon svg{width:18px;height:18px;vertical-align:middle}
    .cell-name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;cursor:pointer;font-weight:500}
    .cell-name:hover{color:var(--accent)}
    .cell-size{text-align:right;color:var(--muted);font-size:12px;width:90px}
    .cell-actions{width:116px;text-align:right;white-space:nowrap}
    .action-btn{width:28px;height:28px;border:0;background:transparent;color:var(--muted);
      border-radius:7px;display:inline-flex;align-items:center;justify-content:center;
      cursor:pointer;margin-left:2px;transition:.15s}
    .action-btn svg{width:15px;height:15px}
    .action-btn:hover{background:var(--hover);color:var(--accent)}
    .action-btn.danger:hover{background:rgba(214,69,69,.12);color:var(--danger)}
    .empty-state{padding:52px 20px;text-align:center;color:var(--muted);font-size:13px}
    .footer{margin-top:26px;padding-top:18px;border-top:1px solid var(--border);
      text-align:center;color:var(--muted);font-size:12px;letter-spacing:.3px}
    .upload-progress{margin-bottom:14px;padding:12px 14px;background:var(--card);
      border:1px solid var(--border);border-radius:12px}
    .progress-info{display:flex;justify-content:space-between;font-size:12px;
      margin-bottom:8px;color:var(--muted)}
    .percentage-mono{font-variant-numeric:tabular-nums;color:var(--accent);font-weight:600}
    .progress-bar-bg{height:5px;background:var(--track);border-radius:99px;overflow:hidden}
    .progress-bar-fill{height:100%;width:0;background:var(--accent);
      border-radius:99px;transition:width .15s}
    .modal-overlay{position:fixed;inset:0;background:rgba(0,0,0,.35);display:none;
      align-items:center;justify-content:center;padding:20px;z-index:50;backdrop-filter:blur(2px)}
    .modal-overlay.show{display:flex}
    .modal{width:100%;max-width:360px;background:var(--card);border-radius:16px;
      overflow:hidden;box-shadow:0 20px 60px rgba(0,0,0,.2)}
    .modal-header{padding:18px 20px 4px;font-size:15px;font-weight:650}
    .modal-body{padding:12px 20px 18px}
    .form-input{width:100%;height:38px;padding:0 12px;border:1px solid var(--border);
      border-radius:9px;background:var(--bg);color:var(--text);font-size:14px;outline:none}
    .form-input:focus{border-color:var(--accent)}
    .modal-footer{display:flex;justify-content:flex-end;gap:8px;
      padding:12px 20px 18px;border-top:1px solid var(--border)}
    .toast{position:fixed;left:50%;bottom:28px;transform:translate(-50%,20px);
      background:var(--text);color:var(--bg);padding:10px 18px;border-radius:10px;
      font-size:13px;opacity:0;pointer-events:none;transition:.25s;z-index:80;
      max-width:80vw;text-align:center}
    .toast.show{opacity:1;transform:translate(-50%,0)}
    .toast.error{background:var(--danger);color:#fff}
    .drop-overlay{position:fixed;inset:0;background:rgba(46,107,84,.18);
      backdrop-filter:blur(3px);display:none;align-items:center;justify-content:center;z-index:60;
      pointer-events:none}
    body.dragging .drop-overlay{display:flex}
    .drop-card{background:var(--card);border:2px dashed var(--accent);border-radius:20px;
      padding:40px 52px;text-align:center;color:var(--accent);box-shadow:0 20px 50px rgba(0,0,0,.15)}
    .drop-title{font-size:17px;font-weight:650;margin-top:12px;color:var(--text)}
    .drop-sub{font-size:12px;color:var(--muted);margin-top:6px}
    @media (max-width:560px){
      .container{padding:20px 14px 36px}
      .cell-size{display:none}
      .cell-actions{width:104px}
      .toolbar-right{width:100%;order:2}
    }
    """#

    // MARK: - 脚本

    static let js = #"""
    const ICON_FILE = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M14.5 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7.5L14.5 2z"/><polyline points="14 2 14 8 20 8"/></svg>`;
    const ICON_FOLDER = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z"/></svg>`;
    const ICON_EDIT = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M17 3a2.85 2.83 0 1 1 4 4L7.5 20.5 2 22l1.5-5.5Z"/><path d="m15 5 4 4"/></svg>`;
    const ICON_MOVE = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="9 17 4 12 9 7"/><path d="M20 18v-2a4 4 0 0 0-4-4H4"/></svg>`;
    const ICON_DELETE = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 6h18M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2M10 11v6M14 11v6"/></svg>`;

    const $ = id => document.getElementById(id);
    let currentPath = '/';
    const deviceName = window._device || 'iPhone';
    let toastTimer;

    function esc(s){
      return String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
    }
    function formatSize(b){
      if(b >= 1e9) return (b/1e9).toFixed(2)+' GB';
      if(b >= 1e6) return (b/1e6).toFixed(2)+' MB';
      if(b >= 1e3) return (b/1e3).toFixed(2)+' KB';
      return b+' B';
    }
    function showToast(msg, isError){
      const t = $('toast');
      t.textContent = msg;
      t.classList.toggle('error', !!isError);
      t.classList.add('show');
      clearTimeout(toastTimer);
      toastTimer = setTimeout(() => t.classList.remove('show'), 2800);
    }

    // 主题：日间 / 跟随系统 / 夜间
    const THEME_KEY = 'sl-theme';
    function applyTheme(t){
      const actual = t === 'auto'
        ? (window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light')
        : t;
      document.documentElement.setAttribute('data-theme', actual);
      ['light','auto','dark'].forEach(k => $('theme-'+k).classList.toggle('active', k === t));
    }
    applyTheme(localStorage.getItem(THEME_KEY) || 'auto');
    ['light','auto','dark'].forEach(k => {
      $('theme-'+k).onclick = () => { localStorage.setItem(THEME_KEY, k); applyTheme(k); };
    });
    if(window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').addEventListener){
      window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => {
        if((localStorage.getItem(THEME_KEY) || 'auto') === 'auto') applyTheme('auto');
      });
    }

    async function apiCall(endpoint, method, data){
      const opts = { method: method || 'GET' };
      if(data){
        const body = new URLSearchParams();
        for(const k in data) body.append(k, data[k]);
        opts.body = body;
        opts.headers = {'Content-Type':'application/x-www-form-urlencoded'};
      }
      const res = await fetch(endpoint, opts);
      if(!res.ok){
        let message = res.statusText;
        try { const j = await res.json(); if(j.error) message = j.error; } catch(e){}
        throw new Error(message);
      }
      return res.json();
    }

    async function loadPath(path){
      try {
        const data = await apiCall('list?path=' + encodeURIComponent(path), 'GET');
        currentPath = path;
        renderBreadcrumb();
        renderFiles(data.items || []);
      } catch(err) {
        showToast('获取目录失败：' + err.message, true);
      }
    }

    function renderBreadcrumb(){
      const el = $('breadcrumb');
      el.innerHTML = '';
      const parts = currentPath.split('/').filter(Boolean);
      const root = document.createElement('div');
      root.className = 'breadcrumb-item' + (parts.length === 0 ? ' active' : '');
      root.textContent = deviceName;
      root.onclick = () => loadPath('/');
      el.appendChild(root);
      let acc = '';
      parts.forEach((p, i) => {
        const sep = document.createElement('span');
        sep.className = 'breadcrumb-sep'; sep.textContent = '/';
        el.appendChild(sep);
        acc += '/' + p;
        const item = document.createElement('div');
        item.className = 'breadcrumb-item' + (i === parts.length-1 ? ' active' : '');
        item.textContent = p;
        item.onclick = () => loadPath(acc + '/');
        el.appendChild(item);
      });
      $('drop-hint-path').textContent = parts.length ? parts[parts.length-1] : deviceName;
    }

    function renderFiles(files){
      const list = $('file-list');
      list.innerHTML = '';
      $('empty-state').style.display = files.length ? 'none' : 'block';
      files.forEach(f => {
        const isDir = f.size == null;
        const tr = document.createElement('tr');
        tr.innerHTML =
          '<td class="cell-icon">' + (isDir ? ICON_FOLDER : ICON_FILE) + '</td>' +
          '<td class="cell-name">' + esc(f.name) + '</td>' +
          '<td class="cell-size">' + (isDir ? '--' : formatSize(f.size)) + '</td>' +
          '<td class="cell-actions">' +
            '<button class="action-btn" title="重命名" data-act="rename">' + ICON_EDIT + '</button>' +
            '<button class="action-btn" title="移动" data-act="move">' + ICON_MOVE + '</button>' +
            '<button class="action-btn danger" title="删除" data-act="delete">' + ICON_DELETE + '</button>' +
          '</td>';
        tr.querySelector('.cell-name').onclick = () => {
          if(isDir) loadPath(f.path);
          else window.location.href = 'download?path=' + encodeURIComponent(f.path);
        };
        tr.querySelectorAll('.action-btn').forEach(btn => {
          btn.onclick = e => {
            e.stopPropagation();
            const act = btn.dataset.act;
            if(act === 'rename'){
              openModal('重命名', f.name, async v => {
                await apiCall('move','POST',{oldPath:f.path,newPath:currentPath+v});
                loadPath(currentPath);
              });
            } else if(act === 'move'){
              openModal('移动到（绝对路径，以 / 开头）', f.path, async v => {
                if(!v.startsWith('/')) { showToast('路径必须以 / 开头', true); return; }
                await apiCall('move','POST',{oldPath:f.path,newPath:v});
                loadPath(currentPath + (v.endsWith('/') ? '' : ''));
              });
            } else if(act === 'delete'){
              if(confirm('确定删除「' + f.name + '」？此操作不可撤销。')){
                apiCall('delete','POST',{path:f.path}).then(() => loadPath(currentPath));
              }
            }
          };
        });
        list.appendChild(tr);
      });
    }

    let modalCb = null;
    function openModal(title, value, cb){
      $('modal-title').textContent = title;
      $('modal-input').value = value;
      modalCb = cb;
      $('modal-overlay').classList.add('show');
      setTimeout(() => { $('modal-input').focus(); $('modal-input').select(); }, 80);
    }
    function closeModal(){
      $('modal-overlay').classList.remove('show');
      $('modal-input').blur();
      modalCb = null;
    }
    $('modal-cancel').onclick = closeModal;
    $('modal-overlay').onclick = e => { if(e.target === $('modal-overlay')) closeModal(); };
    $('modal-confirm').onclick = async () => {
      const v = $('modal-input').value.trim();
      if(!v) return;
      const cb = modalCb;
      $('modal-confirm').disabled = true;
      try { if(cb) await cb(v); closeModal(); }
      catch(err){ showToast(err.message, true); }
      finally { $('modal-confirm').disabled = false; }
    };
    $('modal-input').onkeydown = e => { if(e.key === 'Enter') $('modal-confirm').click(); if(e.key === 'Escape') closeModal(); };

    $('btn-refresh').onclick = () => loadPath(currentPath);
    $('btn-new-folder').onclick = () => openModal('新建文件夹', '新建文件夹', async name => {
      await apiCall('create','POST',{path:currentPath + name});
      loadPath(currentPath);
    });

    let uploading = false;
    async function uploadFiles(files){
      if(!files || !files.length || uploading) return;
      uploading = true;
      $('upload-progress-container').style.display = 'block';
      for(let i=0;i<files.length;i++){
        const file = files[i];
        $('upload-filename').textContent = '上传中：' + file.name + '（' + (i+1) + '/' + files.length + '）';
        $('upload-progress-bar').style.width = '0%';
        $('upload-percentage').textContent = '0%';
        await new Promise((resolve, reject) => {
          const xhr = new XMLHttpRequest();
          xhr.upload.onprogress = e => {
            if(e.lengthComputable){
              const p = Math.round(e.loaded*100/e.total);
              $('upload-progress-bar').style.width = p + '%';
              $('upload-percentage').textContent = p + '%';
            }
          };
          xhr.onload = () => xhr.status === 200 ? resolve() : reject(new Error('上传失败'));
          xhr.onerror = () => reject(new Error('网络错误'));
          const fd = new FormData();
          fd.append('path', currentPath);
          fd.append('files[]', file);
          xhr.open('POST','upload?path=' + encodeURIComponent(currentPath));
          xhr.send(fd);
        }).catch(err => showToast('上传 ' + file.name + ' 失败：' + err.message, true));
      }
      $('upload-progress-container').style.display = 'none';
      $('upload-input').value = '';
      uploading = false;
      loadPath(currentPath);
    }
    $('upload-input').onchange = e => uploadFiles(e.target.files);

    // 拖拽上传（计数器避免子元素闪烁，hasFiles 过滤文字拖选）
    const drop = $('drop-overlay');
    let dragDepth = 0;
    function hasFiles(e){
      if(!e.dataTransfer || !e.dataTransfer.types) return false;
      return Array.prototype.indexOf.call(e.dataTransfer.types, 'Files') !== -1;
    }
    window.addEventListener('dragenter', e => {
      if(!hasFiles(e)) return;
      e.preventDefault(); dragDepth++; document.body.classList.add('dragging');
    });
    window.addEventListener('dragover', e => {
      if(!hasFiles(e)) return;
      e.preventDefault(); e.dataTransfer.dropEffect = 'copy';
    });
    window.addEventListener('dragleave', e => {
      if(!hasFiles(e)) return;
      e.preventDefault(); dragDepth = Math.max(0, dragDepth-1);
      if(dragDepth === 0) document.body.classList.remove('dragging');
    });
    window.addEventListener('drop', e => {
      if(!hasFiles(e)) return;
      e.preventDefault(); dragDepth = 0;
      document.body.classList.remove('dragging');
      if(e.dataTransfer.files.length) uploadFiles(e.dataTransfer.files);
    });

    loadPath('/');
    """#

    // MARK: - 页面

    static func page(deviceName: String) -> String {
        """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <meta http-equiv="Cache-Control" content="no-cache, no-store, must-revalidate">
        <title>SLtool · 局域网文件传输</title>
        <script>window._device = \(jsString(deviceName));</script>
        <style>
        \(css)
        </style>
        </head>
        <body>
        <div class="container">
          <div class="header">
            <div class="header-top">
              <div class="header-brand">
                <div class="app-icon">SL</div>
                <h1>SLtool</h1>
              </div>
              <div class="theme-switcher">
                <button id="theme-light" class="theme-btn" title="日间模式">\(iconSun)</button>
                <button id="theme-auto" class="theme-btn" title="跟随系统">\(iconAuto)</button>
                <button id="theme-dark" class="theme-btn" title="夜间模式">\(iconMoon)</button>
              </div>
            </div>
            <div class="prologue">本机 Documents 目录。支持上传、下载、重命名、删除、移动。</div>
          </div>

          <div class="toolbar">
            <div class="breadcrumb" id="breadcrumb"></div>
            <div class="toolbar-right">
              <label class="btn btn-outline" title="上传文件">
                \(iconUpload)上传文件
                <input type="file" id="upload-input" multiple style="display:none">
              </label>
              <button class="btn btn-outline" id="btn-new-folder">\(iconFolderPlus)新建文件夹</button>
              <button class="btn btn-outline" id="btn-refresh" title="刷新">\(iconRefresh)</button>
            </div>
          </div>

          <div class="upload-progress" id="upload-progress-container" style="display:none">
            <div class="progress-info">
              <span id="upload-filename">准备上传…</span>
              <span id="upload-percentage" class="percentage-mono">0%</span>
            </div>
            <div class="progress-bar-bg"><div class="progress-bar-fill" id="upload-progress-bar"></div></div>
          </div>

          <div class="file-list-container">
            <table class="file-table"><tbody id="file-list"></tbody></table>
            <div id="empty-state" class="empty-state" style="display:none">当前目录为空</div>
          </div>

          <div class="footer">SLtool · 局域网文件传输</div>
        </div>

        <div class="modal-overlay" id="modal-overlay">
          <div class="modal">
            <div class="modal-header" id="modal-title">标题</div>
            <div class="modal-body">
              <input type="text" id="modal-input" class="form-input" autocomplete="off" spellcheck="false">
            </div>
            <div class="modal-footer">
              <button class="btn btn-text" id="modal-cancel">取消</button>
              <button class="btn btn-primary" id="modal-confirm">确定</button>
            </div>
          </div>
        </div>

        <div class="toast" id="toast"></div>
        <div class="drop-overlay" id="drop-overlay">
          <div class="drop-card">
            \(iconUpload)
            <div class="drop-title">松开即可上传</div>
            <div class="drop-sub">上传到 <span id="drop-hint-path">iPhone</span></div>
          </div>
        </div>

        <script>
        \(js)
        </script>
        </body>
        </html>
        """
    }

    /// 生成 JS 字符串字面量（带引号），防止设备名里的引号/换行破坏脚本。
    static func jsString(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "</", with: "<\\/")
        return "\"\(escaped)\""
    }
}
