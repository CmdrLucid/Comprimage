import 'dart:typed_data';

/// Lossless MP3 trimming at frame boundaries.
///
/// Pure Dart, no platform calls: the audio frames are copied as they are,
/// nothing is decoded or re-encoded. Tags (ID3v2 at the start, ID3v1 at the
/// end) are kept. A Xing/Info/VBRI header frame is rebuilt for the trimmed
/// stream so players show the correct duration.

/// Thrown when the data is not a supported MP3 stream.
class Mp3FormatException implements Exception {
  const Mp3FormatException(this.message);
  final String message;
  @override
  String toString() => 'Mp3FormatException: $message';
}

/// One parsed MPEG audio frame header.
class Mp3FrameHeader {
  const Mp3FrameHeader({
    required this.version,
    required this.layer,
    required this.bitrateKbps,
    required this.sampleRate,
    required this.padding,
    required this.mono,
  });

  /// 1 = MPEG-1, 2 = MPEG-2, 25 = MPEG-2.5.
  final int version;

  /// 1, 2 or 3.
  final int layer;
  final int bitrateKbps;
  final int sampleRate;
  final bool padding;
  final bool mono;

  int get samplesPerFrame {
    if (layer == 1) return 384;
    if (layer == 2) return 1152;
    return version == 1 ? 1152 : 576;
  }

  int get frameLength {
    final pad = padding ? 1 : 0;
    if (layer == 1) return (12000 * bitrateKbps ~/ sampleRate + pad) * 4;
    if (layer == 3 && version != 1) {
      return 72000 * bitrateKbps ~/ sampleRate + pad;
    }
    return 144000 * bitrateKbps ~/ sampleRate + pad;
  }

  /// Offset of the Xing/Info tag inside a Layer III frame.
  int get xingOffset {
    if (version == 1) return mono ? 21 : 36;
    return mono ? 13 : 21;
  }

  static const _bitratesV1 = [
    [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
    [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
    [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
  ];
  static const _bitratesV2 = [
    [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
    [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
    [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
  ];
  static const _sampleRates = {
    1: [44100, 48000, 32000],
    2: [22050, 24000, 16000],
    25: [11025, 12000, 8000],
  };

  /// Parses the 4 header bytes at [offset], or returns null if they are not
  /// a valid header. Free-format bitrate is not supported.
  static Mp3FrameHeader? parse(Uint8List data, int offset) {
    if (offset < 0 || offset + 4 > data.length) return null;
    final b1 = data[offset + 1];
    final b2 = data[offset + 2];
    final b3 = data[offset + 3];
    if (data[offset] != 0xFF || (b1 & 0xE0) != 0xE0) return null;
    final versionBits = (b1 >> 3) & 0x3;
    final layerBits = (b1 >> 1) & 0x3;
    final bitrateIndex = (b2 >> 4) & 0xF;
    final rateIndex = (b2 >> 2) & 0x3;
    if (versionBits == 1 || layerBits == 0) return null;
    if (bitrateIndex == 0 || bitrateIndex == 15 || rateIndex == 3) return null;
    if ((b3 & 0x3) == 2) return null; // reserved emphasis
    final version = switch (versionBits) {
      3 => 1,
      2 => 2,
      _ => 25,
    };
    final layer = 4 - layerBits;
    final table = version == 1 ? _bitratesV1 : _bitratesV2;
    return Mp3FrameHeader(
      version: version,
      layer: layer,
      bitrateKbps: table[layer - 1][bitrateIndex],
      sampleRate: _sampleRates[version]![rateIndex],
      padding: (b2 & 0x2) != 0,
      mono: ((b3 >> 6) & 0x3) == 3,
    );
  }

  bool sameStreamAs(Mp3FrameHeader o) =>
      version == o.version && layer == o.layer && sampleRate == o.sampleRate;
}

/// A frame located in the file.
class Mp3Frame {
  const Mp3Frame(this.offset, this.header);
  final int offset;
  final Mp3FrameHeader header;
  int get length => header.frameLength;
}

/// Parsed structure of an MP3 file.
class Mp3File {
  Mp3File._(this.data, this.id3v2End, this.frames, this.infoFrame, this.id3v1);

  /// Parses [data]. Throws [Mp3FormatException] if no MPEG audio is found.
  factory Mp3File.parse(Uint8List data) {
    var pos = _id3v2Size(data);
    final id3v2End = pos;

    // ID3v1 tag: last 128 bytes starting with "TAG".
    var audioEnd = data.length;
    Uint8List? id3v1;
    if (data.length - id3v2End >= 128 &&
        data[data.length - 128] == 0x54 &&
        data[data.length - 127] == 0x41 &&
        data[data.length - 126] == 0x47) {
      audioEnd = data.length - 128;
      id3v1 = Uint8List.sublistView(data, audioEnd);
    }

    final frames = <Mp3Frame>[];
    Mp3FrameHeader? ref;
    while (pos + 4 <= audioEnd) {
      final h = Mp3FrameHeader.parse(data, pos);
      final ok =
          h != null &&
          pos + h.frameLength <= audioEnd &&
          (ref == null
              ? _confirmSync(data, pos, h, audioEnd)
              : h.sameStreamAs(ref));
      if (ok) {
        ref ??= h;
        frames.add(Mp3Frame(pos, h));
        pos += h.frameLength;
      } else {
        pos++; // resync on junk bytes
      }
    }
    if (frames.isEmpty) {
      throw const Mp3FormatException('No MPEG audio frames found');
    }

    Mp3Frame? info;
    if (_infoTagOffset(data, frames.first) != null) {
      info = frames.removeAt(0);
      if (frames.isEmpty) {
        throw const Mp3FormatException('No MPEG audio frames found');
      }
    }
    return Mp3File._(data, id3v2End, frames, info, id3v1);
  }

  final Uint8List data;

  /// End of the ID3v2 tag (0 if there is none).
  final int id3v2End;

  /// Audio frames, without the Xing/Info/VBRI header frame.
  final List<Mp3Frame> frames;

  /// The Xing/Info/VBRI header frame, if present.
  final Mp3Frame? infoFrame;
  final Uint8List? id3v1;

  int get sampleRate => frames.first.header.sampleRate;

  /// Total number of PCM samples (per channel).
  int get totalSamples =>
      frames.fold(0, (sum, f) => sum + f.header.samplesPerFrame);

  Duration get duration => _samplesToDuration(totalSamples);

  Duration _samplesToDuration(int samples) =>
      Duration(microseconds: samples * 1000000 ~/ sampleRate);

  /// Index of the frame boundary closest to [time], from 0 to frames.length.
  int frameIndexAt(Duration time) {
    final target = time.inMicroseconds * sampleRate / 1000000;
    var samples = 0;
    for (var i = 0; i < frames.length; i++) {
      final next = samples + frames[i].header.samplesPerFrame;
      if (target < (samples + next) / 2) return i;
      samples = next;
    }
    return frames.length;
  }

  /// Time at which frame [index] starts.
  Duration timeAtFrame(int index) {
    var samples = 0;
    for (var i = 0; i < index && i < frames.length; i++) {
      samples += frames[i].header.samplesPerFrame;
    }
    return _samplesToDuration(samples);
  }

  /// Returns a new MP3 file holding the audio from [start] to [end].
  /// Both are snapped to the nearest frame boundary.
  Uint8List trim(Duration start, Duration end) {
    final first = frameIndexAt(start);
    final last = frameIndexAt(end);
    if (last <= first) {
      throw const Mp3FormatException('Selection is empty');
    }
    final kept = frames.sublist(first, last);
    final audioBytes = kept.fold(0, (sum, f) => sum + f.length);

    final out = BytesBuilder(copy: false);
    if (id3v2End > 0) out.add(Uint8List.sublistView(data, 0, id3v2End));
    final info = infoFrame;
    if (info != null) {
      final rebuilt = _buildXingFrame(info, kept, audioBytes);
      if (rebuilt != null) out.add(rebuilt);
    }
    for (final f in kept) {
      out.add(Uint8List.sublistView(data, f.offset, f.offset + f.length));
    }
    if (id3v1 != null) out.add(id3v1!);
    return out.takeBytes();
  }

  /// Writes a fresh Xing/Info frame for [kept]: frame count, byte count and
  /// seek table. Encoder data (LAME tag, gapless delay) is dropped because it
  /// no longer matches the trimmed audio. Returns null for non-Layer-III
  /// streams or when the frame is too small.
  Uint8List? _buildXingFrame(
    Mp3Frame info,
    List<Mp3Frame> kept,
    int audioBytes,
  ) {
    final h = info.header;
    final tagAt = h.xingOffset;
    if (h.layer != 3 || info.length < tagAt + 120) return null;
    final frame = Uint8List(info.length);
    frame.setRange(0, 4, data, info.offset); // original header, side info 0
    final vbr = kept.any(
      (f) => f.header.bitrateKbps != kept.first.header.bitrateKbps,
    );
    frame.setAll(tagAt, (vbr ? 'Xing' : 'Info').codeUnits);
    final bd = ByteData.sublistView(frame);
    bd.setUint32(tagAt + 4, 0x7); // frames, bytes, TOC present
    bd.setUint32(tagAt + 8, kept.length);
    final totalBytes = info.length + audioBytes;
    bd.setUint32(tagAt + 12, totalBytes);

    // TOC: for each percent of the duration, the byte position as 0..255.
    final totalSamples = kept.fold(0, (s, f) => s + f.header.samplesPerFrame);
    var samples = 0;
    var bytes = info.length;
    var i = 0;
    for (var p = 0; p < 100; p++) {
      final targetSamples = totalSamples * p / 100;
      while (i < kept.length &&
          samples + kept[i].header.samplesPerFrame <= targetSamples) {
        samples += kept[i].header.samplesPerFrame;
        bytes += kept[i].length;
        i++;
      }
      frame[tagAt + 16 + p] = (bytes * 256 ~/ totalBytes).clamp(0, 255);
    }
    return frame;
  }

  static int _id3v2Size(Uint8List d) {
    if (d.length < 10 || d[0] != 0x49 || d[1] != 0x44 || d[2] != 0x33) {
      return 0;
    }
    final size =
        (d[6] & 0x7F) << 21 |
        (d[7] & 0x7F) << 14 |
        (d[8] & 0x7F) << 7 |
        (d[9] & 0x7F);
    final footer = (d[5] & 0x10) != 0 ? 10 : 0;
    final end = 10 + size + footer;
    return end <= d.length ? end : 0;
  }

  /// A first header only counts if the next frame also starts with a matching
  /// header (or the frame ends exactly at the end of the audio).
  static bool _confirmSync(Uint8List d, int pos, Mp3FrameHeader h, int end) {
    final next = pos + h.frameLength;
    if (next == end) return true;
    final h2 = Mp3FrameHeader.parse(d, next);
    return h2 != null && h2.sameStreamAs(h);
  }

  /// Offset of a "Xing", "Info" or "VBRI" tag in [f], or null.
  static int? _infoTagOffset(Uint8List d, Mp3Frame f) {
    bool tagAt(int o, String tag) {
      if (o + 4 > f.offset + f.length) return false;
      for (var i = 0; i < 4; i++) {
        if (d[o + i] != tag.codeUnitAt(i)) return false;
      }
      return true;
    }

    final x = f.offset + f.header.xingOffset;
    if (tagAt(x, 'Xing') || tagAt(x, 'Info')) return x;
    final v = f.offset + 36;
    if (tagAt(v, 'VBRI')) return v;
    return null;
  }
}

/// Formats [d] as m:ss.t (or h:mm:ss.t from one hour on).
String formatClock(Duration d) {
  final tenths = (d.inMilliseconds % 1000) ~/ 100;
  final s = d.inSeconds % 60;
  final m = d.inMinutes % 60;
  final h = d.inHours;
  String two(int v) => v.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}.$tenths' : '$m:${two(s)}.$tenths';
}

/// Output file name for a trimmed copy: "song.mp3" -> "song_trimmed.mp3".
String trimmedFileName(String original) {
  final dot = original.lastIndexOf('.');
  final base = dot > 0 ? original.substring(0, dot) : original;
  return '${base}_trimmed.mp3';
}
