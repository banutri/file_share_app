import 'dart:io';
import 'dart:convert';
import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:network_info_plus/network_info_plus.dart';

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
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final uri = request.uri;
    final method = request.method.toUpperCase();

    if (uri.path == '/zip' && method == 'GET') {
      final dirPath = uri.queryParameters['path'] ?? '';
      await _serveZip(request, dirPath);
      return;
    }

    // POST /download-selected — zip beberapa file/folder yang dipilih
    if (uri.path == '/download-selected' && method == 'POST') {
      await _serveSelectedDownload(request);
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

    request.response
      ..statusCode = 404
      ..write('Not Found')
      ..close();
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
    request.response.write(jsonEncode({
      'path': 'root',
      'parent': null,
      'isRoot': true,
      'items': items,
    }));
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
        ..write(jsonEncode({'error': 'Tidak bisa membaca direktori: $e'}))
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
    final filename = p.basename(filePath);
    final encoded = Uri.encodeComponent(filename);
    request.response.headers.set('Content-Disposition', "attachment; filename*=UTF-8''$encoded");
    request.response.headers.set('Content-Type', 'application/octet-stream');
    request.response.headers.set('Content-Length', await file.length());
    await request.response.addStream(file.openRead());
    await request.response.close();
  }

  // POST body: JSON {"paths": ["/storage/...", ...]}
  Future<void> _serveSelectedDownload(HttpRequest request) async {
    String body;
    try {
      final bytes = await request.fold<List<int>>([], (a, b) => a..addAll(b));
      body = utf8.decode(bytes);
    } catch (e) {
      request.response..statusCode = 400..write('Bad request body')..close();
      return;
    }

    List<String> paths;
    try {
      final decoded = jsonDecode(body) as Map<String, dynamic>;
      paths = List<String>.from(decoded['paths'] as List);
    } catch (e) {
      request.response..statusCode = 400..write('JSON tidak valid')..close();
      return;
    }

    // Validasi semua path
    for (final path in paths) {
      if (!_isAllowedPath(path)) {
        request.response..statusCode = 403..write('Akses ditolak: $path')..close();
        return;
      }
    }

    if (paths.isEmpty) {
      request.response..statusCode = 400..write('Tidak ada file dipilih')..close();
      return;
    }

    final archive = Archive();

    for (final path in paths) {
      final file = File(path);
      final dir = Directory(path);
      if (await file.exists()) {
        // Ini file biasa — masukkan langsung dengan nama filenya
        try {
          final bytes = await file.readAsBytes();
          archive.addFile(ArchiveFile(p.basename(path), bytes.length, bytes));
        } catch (_) {}
      } else if (await dir.exists()) {
        // Ini folder — masukkan isinya secara rekursif
        await _addDirToArchive(archive, dir, p.dirname(path));
      }
    }

    final encoder = ZipEncoder();
    final zipBytes = encoder.encode(archive);
    if (zipBytes == null) {
      request.response..statusCode = 500..write('Gagal membuat zip')..close();
      return;
    }

    final filename = paths.length == 1
        ? '${p.basename(paths.first)}.zip'
        : 'selected_files.zip';
    final encoded = Uri.encodeComponent(filename);

    request.response.headers.set('Content-Disposition', "attachment; filename*=UTF-8''$encoded");
    request.response.headers.set('Content-Type', 'application/zip');
    request.response.headers.set('Content-Length', zipBytes.length);
    request.response.add(zipBytes);
    await request.response.close();
  }

  Future<void> _serveZip(HttpRequest request, String dirPath) async {
    if (!_isAllowedPath(dirPath)) {
      request.response..statusCode = 403..write('Akses ditolak')..close();
      return;
    }
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      request.response..statusCode = 404..write('Direktori tidak ditemukan')..close();
      return;
    }
    final archive = Archive();
    await _addDirToArchive(archive, dir, p.dirname(dirPath));
    final encoder = ZipEncoder();
    final zipBytes = encoder.encode(archive);
    if (zipBytes == null) {
      request.response..statusCode = 500..write('Gagal membuat zip')..close();
      return;
    }
    final folderName = p.basename(dirPath);
    final encoded = Uri.encodeComponent('$folderName.zip');
    request.response.headers.set('Content-Disposition', "attachment; filename*=UTF-8''$encoded");
    request.response.headers.set('Content-Type', 'application/zip');
    request.response.headers.set('Content-Length', zipBytes.length);
    request.response.add(zipBytes);
    await request.response.close();
  }

  Future<void> _addDirToArchive(
      Archive archive, Directory dir, String basePath) async {
    try {
      await for (final entity in dir.list(recursive: false, followLinks: false)) {
        try {
          final relativePath = p.relative(entity.path, from: basePath);
          if (entity is File) {
            final bytes = await entity.readAsBytes();
            archive.addFile(ArchiveFile(relativePath, bytes.length, bytes));
          } else if (entity is Directory) {
            await _addDirToArchive(archive, entity, basePath);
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
<title>FileShare</title>
<style>
  *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
  :root {
    --bg: #0f172a; --surface: #1e293b; --surface2: #334155;
    --border: #334155; --text: #f1f5f9; --text-muted: #94a3b8;
    --accent: #3b82f6; --accent2: #2563eb; --green: #22c55e;
    --radius: 10px;
  }
  body { background: var(--bg); color: var(--text); font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif; min-height: 100vh; padding-bottom: 90px; }

  /* HEADER */
  header { background: var(--surface); border-bottom: 1px solid var(--border); padding: 14px 20px; display: flex; align-items: center; gap: 12px; position: sticky; top: 0; z-index: 100; }
  .logo { font-size: 20px; }
  .header-title { font-size: 18px; font-weight: 700; flex: 1; }

  /* SELECT MODE TOGGLE */
  #btn-select-mode {
    background: none; border: 1px solid var(--border); color: var(--text-muted);
    padding: 6px 12px; border-radius: 8px; cursor: pointer; font-size: 13px;
    display: flex; align-items: center; gap: 6px; transition: all 0.15s;
  }
  #btn-select-mode:hover { border-color: var(--accent); color: var(--accent); }
  #btn-select-mode.active { border-color: var(--accent); color: var(--accent); background: rgba(59,130,246,0.1); }

  .container { max-width: 960px; margin: 0 auto; padding: 20px 16px; }

  /* BREADCRUMB */
  .breadcrumb { display: flex; flex-wrap: wrap; align-items: center; gap: 4px; margin-bottom: 16px; font-size: 13px; background: var(--surface); padding: 10px 14px; border-radius: var(--radius); border: 1px solid var(--border); overflow-x: auto; }
  .crumb { cursor: pointer; color: var(--accent); white-space: nowrap; }
  .crumb:hover { text-decoration: underline; }
  .crumb.active { color: var(--text); cursor: default; text-decoration: none; }
  .sep { color: var(--surface2); margin: 0 2px; }

  /* FILE LIST */
  .file-list { background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); overflow: hidden; }
  .file-list-header {
    display: grid; grid-template-columns: 32px 1fr 110px 150px;
    padding: 10px 16px; font-size: 11px; color: var(--text-muted);
    text-transform: uppercase; letter-spacing: 0.06em;
    border-bottom: 1px solid var(--border); background: rgba(0,0,0,0.2);
    align-items: center;
  }
  .file-list-header.no-check { grid-template-columns: 1fr 110px 150px; }

  .file-item {
    display: grid; grid-template-columns: 32px 1fr 110px 150px;
    padding: 10px 16px; border-bottom: 1px solid rgba(51,65,85,0.4);
    cursor: pointer; transition: background 0.1s; align-items: center;
    user-select: none;
  }
  .file-item.no-check { grid-template-columns: 1fr 110px 150px; }
  .file-item:last-child { border-bottom: none; }
  .file-item:hover { background: rgba(59,130,246,0.08); }
  .file-item.checked { background: rgba(59,130,246,0.12); }

  /* CHECKBOX */
  .item-check {
    width: 18px; height: 18px; border-radius: 5px; border: 2px solid var(--surface2);
    display: flex; align-items: center; justify-content: center;
    flex-shrink: 0; transition: all 0.15s; background: transparent;
    font-size: 11px; color: white;
  }
  .item-check.checked { background: var(--accent); border-color: var(--accent); }
  .check-all {
    width: 18px; height: 18px; border-radius: 5px; border: 2px solid var(--surface2);
    display: flex; align-items: center; justify-content: center;
    cursor: pointer; transition: all 0.15s; background: transparent; font-size: 11px; color: white;
  }
  .check-all.checked { background: var(--accent); border-color: var(--accent); }
  .check-all.partial { background: var(--surface2); border-color: var(--accent); }

  .file-name { display: flex; align-items: center; gap: 10px; font-size: 14px; overflow: hidden; }
  .file-icon { font-size: 18px; flex-shrink: 0; width: 24px; text-align: center; }
  .file-name-text { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .file-size, .file-date { font-size: 12px; color: var(--text-muted); text-align: right; }

  .empty, .loading { text-align: center; padding: 60px 20px; color: var(--text-muted); font-size: 14px; }
  .empty-icon { font-size: 40px; margin-bottom: 12px; }
  .error-msg { background: rgba(239,68,68,0.1); border: 1px solid rgba(239,68,68,0.3); color: #fca5a5; padding: 12px 16px; border-radius: var(--radius); margin-bottom: 16px; font-size: 13px; line-height: 1.5; word-break: break-all; }

  /* CONTEXT MENU */
  .ctx-menu { position: fixed; background: var(--surface); border: 1px solid var(--surface2); border-radius: 8px; padding: 6px 0; min-width: 180px; box-shadow: 0 8px 30px rgba(0,0,0,0.5); z-index: 999; display: none; }
  .ctx-menu.visible { display: block; }
  .ctx-item { padding: 9px 16px; font-size: 14px; cursor: pointer; display: flex; align-items: center; gap: 10px; color: var(--text); }
  .ctx-item:hover { background: rgba(59,130,246,0.15); color: var(--accent); }

  /* BOTTOM BAR (muncul saat ada yang dicentang) */
  #bottom-bar {
    position: fixed; bottom: 0; left: 0; right: 0;
    background: var(--surface); border-top: 1px solid var(--border);
    padding: 14px 20px; display: none;
    align-items: center; gap: 12px; z-index: 200;
    box-shadow: 0 -4px 20px rgba(0,0,0,0.3);
  }
  #bottom-bar.visible { display: flex; }
  .bar-info { flex: 1; font-size: 14px; color: var(--text-muted); }
  .bar-info strong { color: var(--text); }
  #btn-dl-selected {
    background: var(--accent); color: white; border: none;
    padding: 10px 18px; border-radius: 9px; cursor: pointer;
    font-size: 14px; font-weight: 600; display: flex; align-items: center; gap: 7px;
    transition: background 0.15s;
  }
  #btn-dl-selected:hover { background: var(--accent2); }
  #btn-dl-selected:disabled { background: var(--surface2); cursor: not-allowed; }
  #btn-clear-sel {
    background: none; border: 1px solid var(--border); color: var(--text-muted);
    padding: 10px 14px; border-radius: 9px; cursor: pointer; font-size: 13px;
    transition: all 0.15s;
  }
  #btn-clear-sel:hover { border-color: var(--text-muted); color: var(--text); }

  /* Progress overlay */
  #progress-overlay {
    position: fixed; inset: 0; background: rgba(15,23,42,0.8);
    display: none; align-items: center; justify-content: center; z-index: 500;
    backdrop-filter: blur(4px);
  }
  #progress-overlay.visible { display: flex; }
  .progress-box { background: var(--surface); border: 1px solid var(--border); border-radius: 16px; padding: 28px 32px; text-align: center; min-width: 260px; }
  .progress-box .spin { font-size: 32px; animation: spin 1s linear infinite; display: inline-block; margin-bottom: 12px; }
  @keyframes spin { to { transform: rotate(360deg); } }
  .progress-box p { font-size: 14px; color: var(--text-muted); margin-top: 8px; }

  @media (max-width: 600px) {
    .file-list-header, .file-item { grid-template-columns: 32px 1fr 80px; }
    .file-list-header.no-check, .file-item.no-check { grid-template-columns: 1fr 80px; }
    .file-date { display: none; }
  }
</style>
</head>
<body>
<header>
  <span class="logo">📁</span>
  <span class="header-title">FileShare</span>
  <button id="btn-select-mode" onclick="toggleSelectMode()">☑️ Pilih</button>
</header>

<div class="container">
  <div id="error-box" class="error-msg" style="display:none"></div>
  <div class="breadcrumb" id="breadcrumb"></div>
  <div class="file-list" id="file-list"><div class="loading">⏳ Memuat...</div></div>
</div>

<!-- Context menu klik kanan folder -->
<div class="ctx-menu" id="ctx-menu">
  <div class="ctx-item" id="ctx-zip">🗜️ Zip &amp; Download</div>
  <div class="ctx-item" id="ctx-check">☑️ Pilih folder ini</div>
</div>

<!-- Bottom bar seleksi -->
<div id="bottom-bar">
  <div class="bar-info"><strong id="sel-count">0</strong> item dipilih</div>
  <button id="btn-clear-sel" onclick="clearSelection()">✕ Batal</button>
  <button id="btn-dl-selected" onclick="downloadSelected()">⬇️ Download</button>
</div>

<!-- Progress overlay -->
<div id="progress-overlay">
  <div class="progress-box">
    <div class="spin">⚙️</div>
    <div style="font-size:15px;font-weight:600;">Membuat ZIP...</div>
    <p>Harap tunggu, sedang mengompresi file</p>
  </div>
</div>

<script>
let ctxPath = '';
let bcStack = [];
let selectMode = false;
// Set path yang dicentang: path -> {name, isDir}
let selected = new Map();

// ── MODE SELEKSI ──────────────────────────────────────────
function toggleSelectMode() {
  selectMode = !selectMode;
  const btn = document.getElementById('btn-select-mode');
  if (selectMode) {
    btn.classList.add('active');
    btn.textContent = '✕ Selesai';
  } else {
    btn.classList.remove('active');
    btn.textContent = '☑️ Pilih';
    clearSelection();
  }
  rerenderCheckboxes();
}

function clearSelection() {
  selected.clear();
  updateBottomBar();
  rerenderCheckboxes();
}

function toggleItem(path, name, isDir, el) {
  if (!selectMode) return;
  if (selected.has(path)) {
    selected.delete(path);
    el.classList.remove('checked');
    el.querySelector('.item-check').classList.remove('checked');
    el.querySelector('.item-check').textContent = '';
  } else {
    selected.set(path, {name, isDir});
    el.classList.add('checked');
    el.querySelector('.item-check').classList.add('checked');
    el.querySelector('.item-check').textContent = '✓';
  }
  updateBottomBar();
  updateCheckAll();
}

function updateBottomBar() {
  const bar = document.getElementById('bottom-bar');
  const count = selected.size;
  document.getElementById('sel-count').textContent = count;
  if (count > 0 && selectMode) {
    bar.classList.add('visible');
  } else {
    bar.classList.remove('visible');
  }
}

function updateCheckAll() {
  const allItems = document.querySelectorAll('.file-item[data-path]');
  const checkable = Array.from(allItems);
  const checkedCount = checkable.filter(el => selected.has(el.dataset.path)).length;
  const ca = document.getElementById('check-all-box');
  if (!ca) return;
  if (checkedCount === 0) {
    ca.className = 'check-all';
    ca.textContent = '';
  } else if (checkedCount === checkable.length) {
    ca.className = 'check-all checked';
    ca.textContent = '✓';
  } else {
    ca.className = 'check-all partial';
    ca.textContent = '–';
  }
}

function toggleCheckAll() {
  const allItems = document.querySelectorAll('.file-item[data-path]');
  const checkable = Array.from(allItems);
  const allChecked = checkable.every(el => selected.has(el.dataset.path));
  if (allChecked) {
    checkable.forEach(el => {
      selected.delete(el.dataset.path);
      el.classList.remove('checked');
      el.querySelector('.item-check').classList.remove('checked');
      el.querySelector('.item-check').textContent = '';
    });
  } else {
    checkable.forEach(el => {
      const path = el.dataset.path;
      selected.set(path, {name: el.dataset.name, isDir: el.dataset.isdir === 'true'});
      el.classList.add('checked');
      el.querySelector('.item-check').classList.add('checked');
      el.querySelector('.item-check').textContent = '✓';
    });
  }
  updateBottomBar();
  updateCheckAll();
}

function rerenderCheckboxes() {
  // Tambah/hapus kolom checkbox di header
  const header = document.querySelector('.file-list-header');
  if (header) {
    if (selectMode) header.classList.remove('no-check');
    else header.classList.add('no-check');
  }
  // Update semua baris
  document.querySelectorAll('.file-item[data-path]').forEach(el => {
    if (selectMode) el.classList.remove('no-check');
    else el.classList.add('no-check');
    const chk = el.querySelector('.item-check');
    if (chk) chk.style.display = selectMode ? 'flex' : 'none';
  });
}

async function downloadSelected() {
  if (selected.size === 0) return;
  const paths = Array.from(selected.keys());
  showProgress(true);
  try {
    const res = await fetch('/download-selected', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({paths})
    });
    if (!res.ok) {
      const txt = await res.text();
      throw new Error(txt || 'HTTP ' + res.status);
    }
    // Trigger download dari blob
    const blob = await res.blob();
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    const cd = res.headers.get('Content-Disposition') || '';
    const match = cd.match(/filename\*=UTF-8''(.+)/i) || cd.match(/filename="?([^"]+)"?/i);
    a.download = match ? decodeURIComponent(match[1]) : 'download.zip';
    a.href = url;
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    URL.revokeObjectURL(url);
  } catch(e) {
    showError('Gagal download: ' + e.message);
  } finally {
    showProgress(false);
  }
}

function showProgress(show) {
  const el = document.getElementById('progress-overlay');
  if (show) el.classList.add('visible');
  else el.classList.remove('visible');
}

// ── NAVIGASI ────────────────────────────────────────────
async function navigate(path, label) {
  document.getElementById('file-list').innerHTML = '<div class="loading">⏳ Memuat...</div>';
  document.getElementById('error-box').style.display = 'none';
  hideCtx();

  // Saat navigasi, clear seleksi
  selected.clear();
  updateBottomBar();

  try {
    const res = await fetch('/browse?path=' + encodeURIComponent(path));
    const text = await res.text();
    let data;
    try { data = JSON.parse(text); }
    catch(e) { throw new Error('Response tidak valid dari server'); }
    if (data.error) throw new Error(data.error);
    if (!res.ok) throw new Error('HTTP ' + res.status);

    if (path === 'root') {
      bcStack = [{label: '📱 Storage', path: 'root'}];
    } else {
      const idx = bcStack.findIndex(b => b.path === path);
      if (idx >= 0) {
        bcStack = bcStack.slice(0, idx + 1);
      } else {
        bcStack.push({label: label || path.split('/').pop() || path, path});
      }
    }

    renderBreadcrumb();
    renderFiles(data.items, data.parent);
  } catch(e) {
    showError('Gagal memuat: ' + e.message);
    document.getElementById('file-list').innerHTML =
      '<div class="empty"><div class="empty-icon">⚠️</div>Tidak dapat mengakses folder ini.</div>';
  }
}

function renderBreadcrumb() {
  const bc = document.getElementById('breadcrumb');
  bc.innerHTML = bcStack.map((item, i) => {
    const isLast = i === bcStack.length - 1;
    const sep = i > 0 ? '<span class="sep">/</span>' : '';
    const safeP = sq(item.path);
    const safeL = esc(item.label);
    if (isLast) return sep + `<span class="crumb active">${safeL}</span>`;
    return sep + `<span class="crumb" onclick="navigate('${safeP}','${safeL}')">${safeL}</span>`;
  }).join('');
}

function renderFiles(items, parent) {
  const fl = document.getElementById('file-list');
  if (!items || items.length === 0) {
    fl.innerHTML = '<div class="empty"><div class="empty-icon">📭</div>Folder kosong</div>';
    return;
  }

  const noCheck = !selectMode;

  let html = `<div class="file-list-header${noCheck ? ' no-check' : ''}">`;
  if (!noCheck) {
    html += `<div id="check-all-box" class="check-all" onclick="toggleCheckAll()"></div>`;
  }
  html += `<div>Nama</div><div style="text-align:right">Ukuran</div><div style="text-align:right">Diubah</div></div>`;

  // Tombol kembali (..) — tidak bisa dicentang
  if (parent !== null && parent !== undefined) {
    const safeP = sq(parent);
    html += `<div class="file-item${noCheck ? ' no-check' : ''}" onclick="navigate('${safeP}')">`;
    if (!noCheck) html += `<div></div>`;
    html += `<div class="file-name"><span class="file-icon">⬆️</span><span class="file-name-text">..</span></div>
      <div class="file-size">-</div><div class="file-date">-</div></div>`;
  }

  for (const item of items) {
    const icon = item.isDir ? '📂' : fileIcon(item.name);
    const sz = item.isDir ? '-' : fmtSize(item.size);
    const dt = fmtDate(item.modified);
    const safeP = sq(item.path);
    const safeLabel = sq(item.name);
    const safeName = esc(item.name);
    const isChecked = selected.has(item.path);
    const chkClass = isChecked ? 'item-check checked' : 'item-check';
    const chkTxt = isChecked ? '✓' : '';
    const rowClass = `file-item${noCheck ? ' no-check' : ''}${isChecked ? ' checked' : ''}`;

    if (item.isDir) {
      html += `<div class="${rowClass}" data-path="${esc(item.path)}" data-name="${safeName}" data-isdir="true"
        onclick="handleItemClick(event,'${safeP}','${safeLabel}',true,this)"
        oncontextmenu="showCtx(event,'${safeP}','${safeLabel}')">`;
      if (!noCheck) html += `<div class="${chkClass}" style="display:flex">${chkTxt}</div>`;
      html += `<div class="file-name"><span class="file-icon">${icon}</span><span class="file-name-text">${safeName}</span></div>
        <div class="file-size">${sz}</div><div class="file-date">${dt}</div></div>`;
    } else {
      html += `<div class="${rowClass}" data-path="${esc(item.path)}" data-name="${safeName}" data-isdir="false"
        onclick="handleItemClick(event,'${safeP}','${safeLabel}',false,this)"
        oncontextmenu="showCtx(event,'${safeP}','${safeLabel}')">`;
      if (!noCheck) html += `<div class="${chkClass}" style="display:flex">${chkTxt}</div>`;
      html += `<div class="file-name"><span class="file-icon">${icon}</span><span class="file-name-text">${safeName}</span></div>
        <div class="file-size">${sz}</div><div class="file-date">${dt}</div></div>`;
    }
  }

  fl.innerHTML = html;
  if (!noCheck) updateCheckAll();
}

function handleItemClick(event, path, label, isDir, el) {
  // Klik checkbox area
  if (selectMode) {
    toggleItem(path, label, isDir, el);
    return;
  }
  // Mode normal
  if (isDir) {
    navigate(path, label);
  } else {
    dlFile(path);
  }
}

// ── CONTEXT MENU ─────────────────────────────────────────
function showCtx(e, path, label) {
  e.preventDefault(); e.stopPropagation();
  ctxPath = path;
  const m = document.getElementById('ctx-menu');
  m.style.left = Math.min(e.clientX, window.innerWidth - 200) + 'px';
  m.style.top  = Math.min(e.clientY, window.innerHeight - 100) + 'px';
  m.classList.add('visible');
}
function hideCtx() { document.getElementById('ctx-menu').classList.remove('visible'); }

document.getElementById('ctx-zip').onclick = () => {
  if (ctxPath) window.location.href = '/zip?path=' + encodeURIComponent(ctxPath);
  hideCtx();
};
document.getElementById('ctx-check').onclick = () => {
  if (ctxPath) {
    if (!selectMode) toggleSelectMode();
    const el = document.querySelector(`.file-item[data-path="${CSS.escape(ctxPath)}"]`);
    if (el && !selected.has(ctxPath)) {
      toggleItem(ctxPath, el.dataset.name, el.dataset.isdir === 'true', el);
    }
  }
  hideCtx();
};

document.addEventListener('click', hideCtx);
document.addEventListener('contextmenu', e => {
  if (!e.target.closest('.file-item')) hideCtx();
});

// ── HELPERS ───────────────────────────────────────────────
function dlFile(path) {
  window.location.href = '/file?path=' + encodeURIComponent(path);
}

function fileIcon(name) {
  const ext = (name.split('.').pop() || '').toLowerCase();
  return ({
    pdf:'📄',doc:'📝',docx:'📝',xls:'📊',xlsx:'📊',ppt:'📑',pptx:'📑',
    txt:'📃',md:'📃',log:'📃',
    jpg:'🖼️',jpeg:'🖼️',png:'🖼️',gif:'🖼️',webp:'🖼️',svg:'🖼️',heic:'🖼️',bmp:'🖼️',
    mp4:'🎬',mkv:'🎬',avi:'🎬',mov:'🎬',webm:'🎬',
    mp3:'🎵',flac:'🎵',wav:'🎵',aac:'🎵',m4a:'🎵',ogg:'🎵',opus:'🎵',
    zip:'🗜️',rar:'🗜️','7z':'🗜️',tar:'🗜️',gz:'🗜️',
    apk:'📦',exe:'⚙️',sh:'⚙️',
    js:'💻',dart:'💻',py:'💻',java:'💻',kt:'💻',html:'💻',css:'💻',
    json:'💻',xml:'💻',yaml:'💻',yml:'💻',csv:'📊',
  })[ext] || '📄';
}

function fmtSize(b) {
  if (!b) return '0 B';
  const k=1024, u=['B','KB','MB','GB','TB'];
  const i=Math.floor(Math.log(b)/Math.log(k));
  return (b/Math.pow(k,i)).toFixed(1)+' '+u[i];
}
function fmtDate(iso) {
  try { const d=new Date(iso); return isNaN(d)?'-':d.toLocaleDateString('id-ID',{day:'2-digit',month:'short',year:'numeric'}); }
  catch{return '-';}
}
function esc(s) {
  return String(s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');
}
// single-quote safe untuk onclick string
function sq(s) { return String(s).replace(/\\/g,'\\\\').replace(/'/g,"\\'"); }

function showError(msg) {
  const el=document.getElementById('error-box');
  el.textContent='⚠️ '+msg; el.style.display='block';
}

navigate('root');
</script>
</body>
</html>''';
  }
}