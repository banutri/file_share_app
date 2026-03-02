import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';

/// Streaming ZIP writer menggunakan Data Descriptor (flag bit 3).
/// Setiap file hanya dibaca SEKALI — CRC32 dihitung sambil streaming data,
/// lalu ditulis di Data Descriptor setelah data selesai.
/// Tidak ada buffer besar di RAM — RAM usage konstan ~64KB per chunk.
class ZipStreamer {
  final IOSink _sink;
  final _entries = <_ZipEntry>[];
  int _offset = 0;

  ZipStreamer(this._sink);

  Future<void> addFile(File file, String entryName) async {
    final nameBytes = utf8.encode(entryName);
    final stat = await file.stat();
    final modTime = stat.modified;
    final fileSize = stat.size;

    // Local file header — CRC & sizes = 0 karena pakai Data Descriptor (flag 0x0808)
    final localHeader = _localHeader(
      nameBytes: nameBytes,
      dosTime: _dosTime(modTime),
      dosDate: _dosDate(modTime),
    );
    _sink.add(localHeader);
    int headerOffset = _offset;
    _offset += localHeader.length;

    // Stream data sambil hitung CRC32
    int crc = 0xFFFFFFFF;
    int bytesWritten = 0;
    await for (final chunk in file.openRead()) {
      _sink.add(chunk);
      bytesWritten += chunk.length;
      for (final byte in chunk) {
        crc = (_crcTable[(crc ^ byte) & 0xFF] ^ (crc >> 8)) & 0xFFFFFFFF;
      }
    }
    crc = (~crc) & 0xFFFFFFFF;
    _offset += bytesWritten;

    // Data Descriptor — tulis CRC & ukuran setelah data
    final dd = _dataDescriptor(
      crc32: crc,
      compressedSize: bytesWritten,
      uncompressedSize: bytesWritten,
    );
    _sink.add(dd);
    _offset += dd.length;

    _entries.add(_ZipEntry(
      name: nameBytes,
      offset: headerOffset,
      compressedSize: bytesWritten,
      uncompressedSize: bytesWritten,
      crc32: crc,
      dosTime: _dosTime(modTime),
      dosDate: _dosDate(modTime),
    ));
  }

  Future<void> finalize() async {
    final cdOffset = _offset;
    int cdSize = 0;
    for (final e in _entries) {
      final cd = _centralDir(e);
      _sink.add(cd);
      cdSize += cd.length;
    }
    _sink.add(_eocd(
      count: _entries.length,
      cdSize: cdSize,
      cdOffset: cdOffset,
    ));
    await _sink.flush();
  }

  // ── Builders ─────────────────────────────────────────────

  static Uint8List _localHeader({
    required List<int> nameBytes,
    required int dosTime,
    required int dosDate,
  }) {
    final b = BytesBuilder();
    b.add(_u32(0x04034b50)); // signature
    b.add(_u16(20));         // version needed
    b.add(_u16(0x0808));     // flags: UTF-8 + data descriptor
    b.add(_u16(0));          // compression: STORE
    b.add(_u16(dosTime));
    b.add(_u16(dosDate));
    b.add(_u32(0));          // CRC-32 — unknown, akan di data descriptor
    b.add(_u32(0));          // compressed size — unknown
    b.add(_u32(0));          // uncompressed size — unknown
    b.add(_u16(nameBytes.length));
    b.add(_u16(0));          // extra field length
    b.add(nameBytes);
    return b.toBytes();
  }

  static Uint8List _dataDescriptor({
    required int crc32,
    required int compressedSize,
    required int uncompressedSize,
  }) {
    final b = BytesBuilder();
    b.add(_u32(0x08074b50)); // data descriptor signature
    b.add(_u32(crc32));
    b.add(_u32(compressedSize));
    b.add(_u32(uncompressedSize));
    return b.toBytes();
  }

  static Uint8List _centralDir(_ZipEntry e) {
    final b = BytesBuilder();
    b.add(_u32(0x02014b50)); // signature
    b.add(_u16(20));         // version made by
    b.add(_u16(20));         // version needed
    b.add(_u16(0x0808));     // flags: UTF-8 + data descriptor
    b.add(_u16(0));          // compression: STORE
    b.add(_u16(e.dosTime));
    b.add(_u16(e.dosDate));
    b.add(_u32(e.crc32));
    b.add(_u32(e.compressedSize));
    b.add(_u32(e.uncompressedSize));
    b.add(_u16(e.name.length));
    b.add(_u16(0));  // extra
    b.add(_u16(0));  // comment
    b.add(_u16(0));  // disk start
    b.add(_u16(0));  // internal attr
    b.add(_u32(0));  // external attr
    b.add(_u32(e.offset));
    b.add(e.name);
    return b.toBytes();
  }

  static Uint8List _eocd({
    required int count,
    required int cdSize,
    required int cdOffset,
  }) {
    final b = BytesBuilder();
    b.add(_u32(0x06054b50));
    b.add(_u16(0)); // disk
    b.add(_u16(0)); // disk with cd
    b.add(_u16(count));
    b.add(_u16(count));
    b.add(_u32(cdSize));
    b.add(_u32(cdOffset));
    b.add(_u16(0)); // comment length
    return b.toBytes();
  }

  static int _dosTime(DateTime d) =>
      (d.second ~/ 2) | (d.minute << 5) | (d.hour << 11);
  static int _dosDate(DateTime d) =>
      d.day | (d.month << 5) | ((d.year - 1980) << 9);

  static Uint8List _u16(int v) =>
      Uint8List(2)..[0] = v & 0xFF..[1] = (v >> 8) & 0xFF;
  static Uint8List _u32(int v) => Uint8List(4)
    ..[0] = v & 0xFF
    ..[1] = (v >> 8) & 0xFF
    ..[2] = (v >> 16) & 0xFF
    ..[3] = (v >> 24) & 0xFF;

  static final List<int> _crcTable = () {
    final t = List<int>.filled(256, 0);
    for (int i = 0; i < 256; i++) {
      int c = i;
      for (int j = 0; j < 8; j++) {
        c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1);
      }
      t[i] = c;
    }
    return t;
  }();
}

class _ZipEntry {
  final List<int> name;
  final int offset, compressedSize, uncompressedSize, crc32, dosTime, dosDate;
  _ZipEntry({
    required this.name,
    required this.offset,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.crc32,
    required this.dosTime,
    required this.dosDate,
  });
}
