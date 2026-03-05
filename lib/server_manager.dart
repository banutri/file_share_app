import 'dart:io';
import 'dart:convert';
import 'package:path/path.dart' as p;
import 'package:network_info_plus/network_info_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'zip_streamer.dart';

class ServerManager {
  HttpServer? _server;

  static List<Map<String, String>> _getStorageRoots() {
    final roots = <Map<String, String>>[];
    const internal = '/storage/emulated/0';
    if (Directory(internal).existsSync()) {
      roots.add({'name': '📱 Internal Storage', 'path': internal});
    }
    try {
      final storageDir = Directory('/storage');
      if (storageDir.existsSync()) {
        for (final entity in storageDir.listSync(followLinks: false)) {
          if (entity is Directory) {
            final name = p.basename(entity.path);
            if (name == 'emulated' || name == 'self') continue;
            if (entity.existsSync()) {
              roots.add({'name': '💾 SD Card ($name)', 'path': entity.path});
            }
          }
        }
      }
    } catch (_) {}
    if (roots.isEmpty) {
      roots.add({'name': '📱 Storage', 'path': '/storage/emulated/0'});
    }
    return roots;
  }

  static final List<Map<String, String>> storageRoots = _getStorageRoots();

  static String? _cachedDeviceName;

  static Future<String> _getDeviceName() async {
    if (_cachedDeviceName != null) return _cachedDeviceName!;
    try {
      final info = DeviceInfoPlugin();
      final android = await info.androidInfo;
      // Gabungkan brand + model, hilangkan karakter tidak aman untuk filename
      final brand = android.brand.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '');
      final model = android.model.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '');
      _cachedDeviceName = '${brand}-${model}'.replaceAll(RegExp(r'-+'), '-');
    } catch (_) {
      _cachedDeviceName = 'Device';
    }
    return _cachedDeviceName!;
  }

  static bool _isAllowedPath(String path) {
    final normalized = p.normalize(path);
    for (final root in storageRoots) {
      if (normalized.startsWith(p.normalize(root['path']!))) return true;
    }
    return false;
  }

  Future<String> start(int port) async {
    _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    _handleRequests(_server!);
    final info = NetworkInfo();
    final ip = await info.getWifiIP() ?? '0.0.0.0';
    return 'http://$ip:$port';
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  void _handleRequests(HttpServer server) async {
    await for (final request in server) {
      // Setiap request di Future terpisah — tidak blocking server loop.
      // Tanpa ini ZIP streaming akan memblokir semua request lain.
      Future(() async {
        try {
          await _handleRequest(request);
        } catch (e) {
          try {
            request.response
              ..statusCode = 500
              ..write('Internal Server Error: $e')
              ..close();
          } catch (_) {}
        }
      });
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final uri = request.uri;
    final method = request.method.toUpperCase();

    // GET /zip?path=... — zip satu folder langsung stream
    if (uri.path == '/zip' && method == 'GET') {
      final dirPath = uri.queryParameters['path'] ?? '';
      await _streamZipResponse(request, [dirPath],
          zipName: '${p.basename(dirPath)}.zip');
      return;
    }

    // POST /download-selected — terima paths, langsung stream ZIP di response ini
    if (uri.path == '/download-selected' && method == 'POST') {
      await _handleSelectedDownload(request);
      return;
    }

    if (uri.path == '/browse') {
      final dirPath = uri.queryParameters['path'] ?? '';
      if (dirPath.isEmpty || dirPath == 'root') {
        await _serveStorageRoots(request);
      } else {
        await _serveBrowse(request, dirPath);
      }
      return;
    }

    if (uri.path == '/file') {
      final filePath = uri.queryParameters['path'] ?? '';
      await _serveFile(request, filePath);
      return;
    }

    if (uri.path == '/' || uri.path.isEmpty) {
      await _serveHtml(request);
      return;
    }

    request.response..statusCode = 404..write('Not Found')..close();
  }

  Future<void> _handleSelectedDownload(HttpRequest request) async {
    String body;
    try {
      final bytes = await request.fold<List<int>>([], (a, b) => a..addAll(b));
      body = utf8.decode(bytes);
    } catch (_) {
      request.response..statusCode = 400..write('Bad request')..close();
      return;
    }

    List<String> paths;
    try {
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      paths = List<String>.from(decoded['paths'] as List);
    } catch (_) {
      request.response..statusCode = 400..write('JSON tidak valid')..close();
      return;
    }

    for (final path in paths) {
      if (!_isAllowedPath(path)) {
        request.response..statusCode = 403..write('Akses ditolak')..close();
        return;
      }
    }

    if (paths.isEmpty) {
      request.response..statusCode = 400..write('Tidak ada file dipilih')..close();
      return;
    }

    final deviceName = await _getDeviceName();
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final zipName = paths.length == 1
        ? '${p.basename(paths.first)}.zip'
        : '$deviceName-$ts.zip';

    await _streamZipResponse(request, paths, zipName: zipName);
  }

  Future<void> _serveStorageRoots(HttpRequest request) async {
    final items = storageRoots
        .map((root) => {
              'name': root['name']!,
              'path': root['path']!,
              'isDir': true,
              'size': 0,
              'modified': DateTime.now().toIso8601String(),
            })
        .toList();
    request.response.headers.contentType =
        ContentType('application', 'json', charset: 'utf-8');
    request.response.write(jsonEncode(
        {'path': 'root', 'parent': null, 'isRoot': true, 'items': items}));
    await request.response.close();
  }

  Future<void> _serveBrowse(HttpRequest request, String dirPath) async {
    if (!_isAllowedPath(dirPath)) {
      request.response
        ..statusCode = 403
        ..write(jsonEncode({'error': 'Akses ditolak'}))
        ..close();
      return;
    }
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      request.response
        ..statusCode = 404
        ..write(jsonEncode({'error': 'Direktori tidak ditemukan: $dirPath'}))
        ..close();
      return;
    }
    final items = <Map<String, dynamic>>[];
    try {
      await for (final entity in dir.list(followLinks: false)) {
        try {
          final stat = await entity.stat();
          final isDir = entity is Directory;
          items.add({
            'name': p.basename(entity.path),
            'path': entity.path,
            'isDir': isDir,
            'size': isDir ? 0 : stat.size,
            'modified': stat.modified.toIso8601String(),
          });
        } catch (_) {}
      }
      items.sort((a, b) {
        if (a['isDir'] == true && b['isDir'] != true) return -1;
        if (a['isDir'] != true && b['isDir'] == true) return 1;
        return (a['name'] as String)
            .toLowerCase()
            .compareTo((b['name'] as String).toLowerCase());
      });
    } catch (e) {
      request.response
        ..statusCode = 403
        ..write(jsonEncode({'error': 'Tidak bisa membaca: $e'}))
        ..close();
      return;
    }

    String? parent;
    final normalized = p.normalize(dirPath);
    final isStorageRoot =
        storageRoots.any((r) => p.normalize(r['path']!) == normalized);
    if (isStorageRoot) {
      parent = storageRoots.length > 1 ? 'root' : null;
    } else {
      parent = p.dirname(dirPath);
    }

    request.response.headers.contentType =
        ContentType('application', 'json', charset: 'utf-8');
    request.response.write(jsonEncode({
      'path': dirPath,
      'parent': parent,
      'isRoot': false,
      'items': items,
    }));
    await request.response.close();
  }

  Future<void> _serveFile(HttpRequest request, String filePath) async {
    if (!_isAllowedPath(filePath)) {
      request.response..statusCode = 403..write('Akses ditolak')..close();
      return;
    }
    final file = File(filePath);
    if (!await file.exists()) {
      request.response..statusCode = 404..write('File tidak ditemukan')..close();
      return;
    }
    final encoded = Uri.encodeComponent(p.basename(filePath));
    request.response.headers
      ..set('Content-Disposition', "attachment; filename*=UTF-8''$encoded")
      ..set('Content-Type', 'application/octet-stream')
      ..set('Content-Length', await file.length());
    await request.response.addStream(file.openRead());
    await request.response.close();
  }

  /// Stream ZIP langsung ke HttpResponse tanpa buffer besar di RAM.
  Future<void> _streamZipResponse(
    HttpRequest request,
    List<String> paths, {
    required String zipName,
  }) async {
    for (final path in paths) {
      if (!_isAllowedPath(path)) {
        request.response..statusCode = 403..write('Akses ditolak')..close();
        return;
      }
    }

    final encoded = Uri.encodeComponent(zipName);
    request.response.headers
      ..set('Content-Disposition', "attachment; filename*=UTF-8''$encoded")
      ..set('Content-Type', 'application/zip')
      ..set('Transfer-Encoding', 'chunked');

    final zipper = ZipStreamer(request.response);

    for (final path in paths) {
      final file = File(path);
      final dir = Directory(path);
      if (await file.exists()) {
        try {
          await zipper.addFile(file, p.basename(path));
        } catch (_) {}
      } else if (await dir.exists()) {
        await _addDirStreaming(zipper, dir, p.dirname(path));
      }
    }

    await zipper.finalize();
    await request.response.close();
  }

  Future<void> _addDirStreaming(
      ZipStreamer zipper, Directory dir, String basePath) async {
    try {
      await for (final entity
          in dir.list(recursive: false, followLinks: false)) {
        try {
          if (entity is File) {
            await zipper.addFile(
                entity, p.relative(entity.path, from: basePath));
          } else if (entity is Directory) {
            await _addDirStreaming(zipper, entity, basePath);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _serveHtml(HttpRequest request) async {
    request.response.headers.contentType = ContentType.html;
    request.response.write(_htmlPage());
    await request.response.close();
  }

  String _htmlPage() {
    return r'''<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>Web File Share</title>
<style>
  *,*::before,*::after{box-sizing:border-box;margin:0;padding:0}
  :root{
    --bg:#0f172a;--surface:#1e293b;--surface2:#334155;
    --border:#334155;--text:#f1f5f9;--muted:#94a3b8;
    --accent:#3b82f6;--accent2:#2563eb;--radius:10px;
  }
  body{background:var(--bg);color:var(--text);font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;min-height:100vh;padding-bottom:80px}
  header{background:var(--surface);border-bottom:1px solid var(--border);padding:13px 20px;display:flex;align-items:center;gap:10px;position:sticky;top:0;z-index:100}
  .logo{font-size:20px}
  .header-title{font-size:17px;font-weight:700;flex:1}
  #btn-sel{background:none;border:1px solid var(--border);color:var(--muted);padding:6px 12px;border-radius:8px;cursor:pointer;font-size:13px;transition:all .15s;white-space:nowrap}
  #btn-sel:hover{border-color:var(--accent);color:var(--accent)}
  #btn-sel.on{border-color:var(--accent);color:var(--accent);background:rgba(59,130,246,.1)}
  .container{max-width:960px;margin:0 auto;padding:18px 16px}
  .bc{display:flex;flex-wrap:wrap;align-items:center;gap:3px;margin-bottom:14px;font-size:13px;background:var(--surface);padding:9px 14px;border-radius:var(--radius);border:1px solid var(--border);overflow-x:auto}
  .bc-item{cursor:pointer;color:var(--accent);white-space:nowrap}
  .bc-item:hover{text-decoration:underline}
  .bc-item.cur{color:var(--text);cursor:default;text-decoration:none}
  .bc-sep{color:var(--surface2);margin:0 2px}
  .fl{background:var(--surface);border:1px solid var(--border);border-radius:var(--radius);overflow:hidden}
  .fl-head{display:grid;padding:9px 16px;font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.06em;border-bottom:1px solid var(--border);background:rgba(0,0,0,.2);align-items:center}
  .fl-head.with-chk{grid-template-columns:36px 1fr 110px 150px}
  .fl-head.no-chk{grid-template-columns:1fr 110px 150px}
  .fi{display:grid;padding:10px 16px;border-bottom:1px solid rgba(51,65,85,.4);cursor:pointer;transition:background .1s;align-items:center;user-select:none}
  .fi.with-chk{grid-template-columns:36px 1fr 110px 150px}
  .fi.no-chk{grid-template-columns:1fr 110px 150px}
  .fi:last-child{border-bottom:none}
  .fi:hover{background:rgba(59,130,246,.07)}
  .fi.sel{background:rgba(59,130,246,.13)}
  .chk{width:18px;height:18px;border-radius:5px;border:2px solid var(--surface2);display:flex;align-items:center;justify-content:center;flex-shrink:0;transition:all .15s;font-size:11px;color:#fff;cursor:pointer}
  .chk.on{background:var(--accent);border-color:var(--accent)}
  .chk.part{background:var(--surface2);border-color:var(--accent)}
  .fn{display:flex;align-items:center;gap:9px;font-size:14px;overflow:hidden}
  .fi-icon{font-size:17px;flex-shrink:0;width:22px;text-align:center}
  .fn-text{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .fi-sz,.fi-dt{font-size:12px;color:var(--muted);text-align:right}
  .sh{cursor:pointer;display:flex;align-items:center;gap:4px;justify-content:flex-end;user-select:none;transition:color .15s}
  .sh:hover{color:var(--text)}
  .sh.asc,.sh.desc{color:var(--accent)}
  .sh-name{cursor:pointer;user-select:none;transition:color .15s;display:flex;align-items:center;gap:4px}
  .sh-name:hover{color:var(--text)}
  .sh-name.asc,.sh-name.desc{color:var(--accent)}
  .sort-arrow{font-size:10px;opacity:.7}
  .empty,.loading{text-align:center;padding:56px 20px;color:var(--muted);font-size:14px}
  .ei{font-size:38px;margin-bottom:10px}
  .err{background:rgba(239,68,68,.1);border:1px solid rgba(239,68,68,.3);color:#fca5a5;padding:11px 15px;border-radius:var(--radius);margin-bottom:14px;font-size:13px;line-height:1.5;word-break:break-all}
  .ctx{position:fixed;background:var(--surface);border:1px solid var(--surface2);border-radius:8px;padding:5px 0;min-width:170px;box-shadow:0 8px 28px rgba(0,0,0,.5);z-index:900;display:none}
  .ctx.on{display:block}
  .ctx-i{padding:9px 15px;font-size:14px;cursor:pointer;display:flex;align-items:center;gap:9px;color:var(--text)}
  .ctx-i:hover{background:rgba(59,130,246,.15);color:var(--accent)}
  #bar{position:fixed;bottom:0;left:0;right:0;background:var(--surface);border-top:1px solid var(--border);padding:12px 20px;display:none;align-items:center;gap:10px;z-index:200;box-shadow:0 -4px 18px rgba(0,0,0,.3)}
  #bar.on{display:flex}
  .bar-info{flex:1;font-size:14px;color:var(--muted)}
  .bar-info b{color:var(--text)}
  #btn-dl{background:var(--accent);color:#fff;border:none;padding:9px 18px;border-radius:9px;cursor:pointer;font-size:14px;font-weight:600;display:flex;align-items:center;gap:6px;transition:background .15s}
  #btn-dl:hover{background:var(--accent2)}
  #btn-dl:disabled{background:var(--surface2);cursor:not-allowed;opacity:.6}
  #btn-cancel{background:none;border:1px solid var(--border);color:var(--muted);padding:9px 13px;border-radius:9px;cursor:pointer;font-size:13px;transition:all .15s}
  #btn-cancel:hover{border-color:var(--muted);color:var(--text)}
  /* Progress bar download */
  #dl-status{font-size:12px;color:var(--muted);margin-left:4px;display:none}
  @media(max-width:600px){
    .fl-head.with-chk,.fi.with-chk{grid-template-columns:36px 1fr 80px}
    .fl-head.no-chk,.fi.no-chk{grid-template-columns:1fr 80px}
    .fi-dt{display:none}
  }
</style>
</head>
<body>
<header>
  <span class="logo">📁</span>
  <span class="header-title">Web File Share</span>
  <button id="btn-sel" onclick="toggleSel()">☑️ Pilih File</button>
</header>
<div class="container">
  <div id="err" class="err" style="display:none"></div>
  <div class="bc" id="bc"></div>
  <div class="fl" id="fl"><div class="loading">⏳ Memuat...</div></div>
</div>
<div class="ctx" id="ctx">
  <div class="ctx-i" id="ctx-zip">🗜️ Zip &amp; Download</div>
</div>
<div id="bar">
  <div class="bar-info"><b id="sel-n">0</b> file dipilih</div>
  <span id="dl-status"></span>
  <button id="btn-cancel" onclick="clearSel()">✕ Batal</button>
  <button id="btn-dl" onclick="downloadSel()">⬇️ Download ZIP</button>
</div>

<script>
let ctxPath='', bcStack=[], selMode=false, selMap=new Map();
let sortCol='name', sortDir='asc', currentItems=[], currentParent=null;

function toggleSel(){
  selMode=!selMode;
  const b=document.getElementById('btn-sel');
  if(selMode){b.classList.add('on');b.textContent='✕ Selesai';}
  else{b.classList.remove('on');b.textContent='☑️ Pilih File';clearSel();}
  rerender();
}

function clearSel(){
  selMap.clear(); updateBar(); rerender();
}

function setSort(col){
  if(sortCol===col) sortDir=sortDir==='asc'?'desc':'asc';
  else{sortCol=col;sortDir=col==='modified'?'desc':'asc';}
  renderFiles(currentItems, currentParent);
}

function sortItems(items){
  const dirs=items.filter(i=>i.isDir);
  const files=items.filter(i=>!i.isDir);
  const cmp=(a,b)=>{
    let av,bv;
    if(sortCol==='name'){av=a.name.toLowerCase();bv=b.name.toLowerCase();}
    else if(sortCol==='size'){av=a.size||0;bv=b.size||0;}
    else{av=a.modified||'';bv=b.modified||'';}
    if(av<bv)return sortDir==='asc'?-1:1;
    if(av>bv)return sortDir==='asc'?1:-1;
    return 0;
  };
  // Folder selalu di atas, sort internal sendiri
  return [...dirs.sort(cmp), ...files.sort(cmp)];
}

function arw(col){
  if(sortCol!==col) return '<span class="sort-arrow">⇅</span>';
  return sortDir==='asc'?'<span class="sort-arrow">↑</span>':'<span class="sort-arrow">↓</span>';
}

function toggleFile(path,name,el){
  if(selMap.has(path)){
    selMap.delete(path); el.classList.remove('sel');
    el.querySelector('.chk').classList.remove('on');
    el.querySelector('.chk').textContent='';
  } else {
    selMap.set(path,name); el.classList.add('sel');
    el.querySelector('.chk').classList.add('on');
    el.querySelector('.chk').textContent='✓';
  }
  updateBar(); updateChkAll();
}

function updateBar(){
  const bar=document.getElementById('bar');
  document.getElementById('sel-n').textContent=selMap.size;
  (selMap.size>0&&selMode)?bar.classList.add('on'):bar.classList.remove('on');
}

function updateChkAll(){
  const all=[...document.querySelectorAll('.fi[data-file]')];
  const n=all.filter(e=>selMap.has(e.dataset.file)).length;
  const ca=document.getElementById('chk-all');
  if(!ca)return;
  if(n===0){ca.className='chk';ca.textContent='';}
  else if(n===all.length){ca.className='chk on';ca.textContent='✓';}
  else{ca.className='chk part';ca.textContent='–';}
}

function toggleAll(){
  const all=[...document.querySelectorAll('.fi[data-file]')];
  const allOn=all.every(e=>selMap.has(e.dataset.file));
  all.forEach(e=>{
    if(allOn){
      selMap.delete(e.dataset.file); e.classList.remove('sel');
      e.querySelector('.chk').className='chk'; e.querySelector('.chk').textContent='';
    } else {
      selMap.set(e.dataset.file,e.dataset.name); e.classList.add('sel');
      e.querySelector('.chk').className='chk on'; e.querySelector('.chk').textContent='✓';
    }
  });
  updateBar(); updateChkAll();
}

function rerender(){
  document.querySelectorAll('.fi[data-file]').forEach(e=>{
    e.classList.toggle('with-chk',selMode); e.classList.toggle('no-chk',!selMode);
    const chk=e.querySelector('.chk'); if(chk) chk.style.display=selMode?'flex':'none';
  });
  const head=document.querySelector('.fl-head');
  if(head){head.classList.toggle('with-chk',selMode);head.classList.toggle('no-chk',!selMode);}
}

async function downloadSel(){
  if(selMap.size===0) return;
  const paths=[...selMap.keys()];
  const btn=document.getElementById('btn-dl');
  const status=document.getElementById('dl-status');

  btn.disabled=true;
  btn.textContent='⏳ Memproses...';
  status.style.display='inline';
  status.textContent='Streaming ZIP...';

  try {
    const res = await fetch('/download-selected', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({paths})
    });

    if (!res.ok) {
      throw new Error('HTTP ' + res.status + ': ' + await res.text());
    }

    // Stream response body langsung ke blob — browser buffer di disk bukan RAM
    const reader = res.body.getReader();
    const chunks = [];
    let received = 0;

    while(true) {
      const {done, value} = await reader.read();
      if(done) break;
      chunks.push(value);
      received += value.length;
      status.textContent = 'Diterima: ' + fmtSz(received);
    }

    const blob = new Blob(chunks, {type: 'application/zip'});
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    const cd = res.headers.get('Content-Disposition') || '';
    const m = cd.match(/filename\*=UTF-8''(.+)/i) || cd.match(/filename="?([^"]+)"?/i);
    a.download = m ? decodeURIComponent(m[1]) : 'download.zip';
    a.href = url;
    document.body.appendChild(a); a.click();
    document.body.removeChild(a);
    setTimeout(() => URL.revokeObjectURL(url), 10000);

    status.textContent = '✓ Selesai';
    setTimeout(() => { status.style.display='none'; }, 3000);
  } catch(e) {
    showErr('Gagal download: ' + e.message);
    status.style.display='none';
  } finally {
    btn.disabled=false;
    btn.textContent='⬇️ Download ZIP';
  }
}

async function nav(path,label){
  document.getElementById('fl').innerHTML='<div class="loading">⏳ Memuat...</div>';
  document.getElementById('err').style.display='none';
  hideCtx(); selMap.clear(); updateBar();
  try{
    const res=await fetch('/browse?path='+encodeURIComponent(path));
    const txt=await res.text(); let d;
    try{d=JSON.parse(txt);}catch{throw new Error('Response tidak valid');}
    if(d.error) throw new Error(d.error);
    if(!res.ok) throw new Error('HTTP '+res.status);
    if(path==='root'){
      bcStack=[{label:'📱 Storage',path:'root'}];
    } else {
      const i=bcStack.findIndex(b=>b.path===path);
      if(i>=0) bcStack=bcStack.slice(0,i+1);
      else bcStack.push({label:label||path.split('/').pop()||path,path});
    }
    renderBC(); renderFiles(d.items,d.parent);
  }catch(e){
    showErr('Gagal memuat: '+e.message);
    document.getElementById('fl').innerHTML=
      '<div class="empty"><div class="ei">⚠️</div>Tidak dapat mengakses folder ini.</div>';
  }
}

function renderBC(){
  document.getElementById('bc').innerHTML=bcStack.map((item,i)=>{
    const last=i===bcStack.length-1;
    const sep=i>0?'<span class="bc-sep">/</span>':'';
    const sp=sq(item.path),sl=esc(item.label);
    if(last) return sep+`<span class="bc-item cur">${sl}</span>`;
    return sep+`<span class="bc-item" onclick="nav('${sp}','${sl}')">${sl}</span>`;
  }).join('');
}

function renderFiles(items,parent){
  if(items) { currentItems=items; currentParent=parent; }
  else { items=currentItems; parent=currentParent; }
  const fl=document.getElementById('fl');
  if(!items||items.length===0){
    fl.innerHTML='<div class="empty"><div class="ei">📭</div>Folder kosong</div>'; return;
  }
  const sorted=sortItems(items);
  const nc=col=>sortCol===col?`sh-name ${sortDir}`:'sh-name';
  const sc=col=>sortCol===col?`sh ${sortDir}`:'sh';
  let html=`<div class="fl-head ${selMode?'with-chk':'no-chk'}">`;
  if(selMode) html+=`<div id="chk-all" class="chk" onclick="toggleAll()" style="cursor:pointer"></div>`;
  html+=`<div class="${nc('name')}" onclick="setSort('name')">Nama ${arw('name')}</div>`;
  html+=`<div class="${sc('size')}" onclick="setSort('size')" style="justify-content:flex-end">Ukuran ${arw('size')}</div>`;
  html+=`<div class="${sc('modified')}" onclick="setSort('modified')" style="justify-content:flex-end">Diubah ${arw('modified')}</div>`;
  html+=`</div>`;

  if(parent!=null&&parent!=undefined){
    const sp=sq(parent);
    html+=`<div class="fi no-chk" onclick="nav('${sp}')">
      <div class="fn"><span class="fi-icon">⬆️</span><span class="fn-text">..</span></div>
      <div class="fi-sz">-</div><div class="fi-dt">-</div></div>`;
  }

  for(const it of sorted){
    const icon=it.isDir?'📂':fileIcon(it.name);
    const sz=it.isDir?'-':fmtSz(it.size);
    const dt=fmtDt(it.modified);
    const sp=sq(it.path),sl=sq(it.name),sn=esc(it.name);

    if(it.isDir){
      html+=`<div class="fi no-chk" onclick="nav('${sp}','${sl}')" oncontextmenu="showCtx(event,'${sp}')">
        <div class="fn"><span class="fi-icon">${icon}</span><span class="fn-text">${sn}</span></div>
        <div class="fi-sz">${sz}</div><div class="fi-dt">${dt}</div></div>`;
    } else {
      const isSel=selMap.has(it.path);
      html+=`<div class="fi ${selMode?'with-chk':'no-chk'}${isSel?' sel':''}" data-file="${esc(it.path)}" data-name="${sn}"
        onclick="handleFile(event,'${sp}','${sl}',this)">
        <div class="chk${isSel?' on':''}" style="display:${selMode?'flex':'none'}">${isSel?'✓':''}</div>
        <div class="fn"><span class="fi-icon">${icon}</span><span class="fn-text">${sn}</span></div>
        <div class="fi-sz">${sz}</div><div class="fi-dt">${dt}</div></div>`;
    }
  }
  fl.innerHTML=html;
  if(selMode) updateChkAll();
}

function handleFile(e,path,name,el){
  if(selMode){toggleFile(path,name,el);return;}
  dlFile(path);
}

function showCtx(e,path){
  e.preventDefault(); e.stopPropagation(); ctxPath=path;
  const m=document.getElementById('ctx');
  m.style.left=Math.min(e.clientX,window.innerWidth-190)+'px';
  m.style.top=Math.min(e.clientY,window.innerHeight-80)+'px';
  m.classList.add('on');
}
function hideCtx(){document.getElementById('ctx').classList.remove('on');}
document.getElementById('ctx-zip').onclick=()=>{
  if(ctxPath) window.location.href='/zip?path='+encodeURIComponent(ctxPath);
  hideCtx();
};
document.addEventListener('click',hideCtx);
document.addEventListener('contextmenu',e=>{if(!e.target.closest('.fi')) hideCtx();});

function dlFile(path){window.location.href='/file?path='+encodeURIComponent(path);}
function fileIcon(n){
  const x=(n.split('.').pop()||'').toLowerCase();
  return({pdf:'📄',doc:'📝',docx:'📝',xls:'📊',xlsx:'📊',ppt:'📑',pptx:'📑',
    txt:'📃',md:'📃',log:'📃',jpg:'🖼️',jpeg:'🖼️',png:'🖼️',gif:'🖼️',webp:'🖼️',
    svg:'🖼️',heic:'🖼️',bmp:'🖼️',mp4:'🎬',mkv:'🎬',avi:'🎬',mov:'🎬',webm:'🎬',
    mp3:'🎵',flac:'🎵',wav:'🎵',aac:'🎵',m4a:'🎵',ogg:'🎵',opus:'🎵',
    zip:'🗜️',rar:'🗜️','7z':'🗜️',tar:'🗜️',gz:'🗜️',apk:'📦',exe:'⚙️',sh:'⚙️',
    js:'💻',dart:'💻',py:'💻',java:'💻',kt:'💻',html:'💻',css:'💻',
    json:'💻',xml:'💻',yaml:'💻',yml:'💻',csv:'📊'})[x]||'📄';
}
function fmtSz(b){
  if(!b)return'0 B'; const k=1024,u=['B','KB','MB','GB','TB'];
  const i=Math.floor(Math.log(b)/Math.log(k)); return(b/Math.pow(k,i)).toFixed(1)+' '+u[i];
}
function fmtDt(iso){
  try{const d=new Date(iso);return isNaN(d)?'-':d.toLocaleDateString('id-ID',{day:'2-digit',month:'short',year:'numeric'});}
  catch{return'-';}
}
function esc(s){return String(s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');}
function sq(s){return String(s).replace(/\\/g,'\\\\').replace(/'/g,"\\'" );}
function showErr(m){const e=document.getElementById('err');e.textContent='⚠️ '+m;e.style.display='block';}

nav('root');
</script>
</body>
</html>''';
  }
}
