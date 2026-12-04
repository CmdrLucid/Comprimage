import 'dart:typed_data';

import 'package:comprimage/services/mp3_cutter.dart';
import 'package:flutter_test/flutter_test.dart';

/// MPEG-1 Layer III, 128 kbps, 44.1 kHz, stereo, no padding: 417 bytes.
const _header = [0xFF, 0xFB, 0x90, 0x00];
const _frameLen = 417;

/// One audio frame whose payload is filled with [marker].
List<int> _frame(int marker) => [
  ..._header,
  ...List.filled(_frameLen - 4, marker),
];

/// A Xing header frame as LAME writes it (frame count only).
List<int> _xingFrame(int frames) {
  final f = Uint8List(_frameLen)..setAll(0, _header);
  f.setAll(36, 'Xing'.codeUnits);
  ByteData.sublistView(f)
    ..setUint32(40, 0x1)
    ..setUint32(44, frames);
  return f;
}

List<int> _id3v2(int payload) => [
  0x49, 0x44, 0x33, 4, 0, 0, //
  0, 0, 0, payload, // syncsafe size
  ...List.filled(payload, 0x01),
];

List<int> _id3v1() => [0x54, 0x41, 0x47, ...List.filled(125, 0x20)];

Uint8List _file({
  int frames = 100,
  bool tags = false,
  bool xing = false,
  List<int> junk = const [],
}) => Uint8List.fromList([
  if (tags) ..._id3v2(20),
  ...junk,
  if (xing) ..._xingFrame(frames),
  for (var i = 0; i < frames; i++) ..._frame(i % 250),
  if (tags) ..._id3v1(),
]);

const _frameDur = Duration(microseconds: 1152 * 1000000 ~/ 44100); // ~26.1 ms

void main() {
  group('Mp3FrameHeader', () {
    test('parses MPEG-1 Layer III', () {
      final h = Mp3FrameHeader.parse(Uint8List.fromList(_header), 0)!;
      expect(h.version, 1);
      expect(h.layer, 3);
      expect(h.bitrateKbps, 128);
      expect(h.sampleRate, 44100);
      expect(h.frameLength, _frameLen);
      expect(h.samplesPerFrame, 1152);
    });

    test('padding adds one byte', () {
      final h = Mp3FrameHeader.parse(
        Uint8List.fromList([0xFF, 0xFB, 0x92, 0x00]),
        0,
      )!;
      expect(h.frameLength, _frameLen + 1);
    });

    test('MPEG-2 Layer III uses 576 samples', () {
      // MPEG-2, Layer III, 64 kbps, 22.05 kHz.
      final h = Mp3FrameHeader.parse(
        Uint8List.fromList([0xFF, 0xF3, 0x80, 0x00]),
        0,
      )!;
      expect(h.version, 2);
      expect(h.samplesPerFrame, 576);
      expect(h.frameLength, 72000 * 64 ~/ 22050);
    });

    test('rejects invalid headers', () {
      for (final bytes in [
        [0xFF, 0xFB, 0xF0, 0x00], // bitrate index 15
        [0xFF, 0xFB, 0x9C, 0x00], // sample rate index 3
        [0xFF, 0xF9, 0x90, 0x00], // layer 0 (reserved)
        [0x00, 0xFB, 0x90, 0x00], // no sync
      ]) {
        expect(Mp3FrameHeader.parse(Uint8List.fromList(bytes), 0), isNull);
      }
    });
  });

  group('Mp3File.parse', () {
    test('finds all frames and the duration', () {
      final mp3 = Mp3File.parse(_file());
      expect(mp3.frames.length, 100);
      expect(mp3.totalSamples, 115200);
      expect(mp3.duration.inMilliseconds, 2612);
    });

    test('skips tags and junk', () {
      final mp3 = Mp3File.parse(
        _file(tags: true, junk: [0xFF, 0x00, 0x12, 0xFF, 0xFB]),
      );
      expect(mp3.frames.length, 100);
      expect(mp3.id3v2End, 30);
      expect(mp3.id3v1, isNotNull);
    });

    test('separates the Xing frame from the audio', () {
      final mp3 = Mp3File.parse(_file(xing: true));
      expect(mp3.infoFrame, isNotNull);
      expect(mp3.frames.length, 100);
    });

    test('throws on non-MP3 data', () {
      expect(
        () => Mp3File.parse(Uint8List.fromList(List.filled(5000, 0x42))),
        throwsA(isA<Mp3FormatException>()),
      );
    });
  });

  group('Mp3File.trim', () {
    test('frameIndexAt snaps to the nearest boundary', () {
      final mp3 = Mp3File.parse(_file());
      expect(mp3.frameIndexAt(Duration.zero), 0);
      expect(mp3.frameIndexAt(_frameDur * 0.4), 0);
      expect(mp3.frameIndexAt(_frameDur * 0.6), 1);
      expect(mp3.frameIndexAt(_frameDur * 10), 10);
      expect(mp3.frameIndexAt(const Duration(hours: 1)), 100);
    });

    test('keeps exactly the selected frames, unchanged', () {
      final mp3 = Mp3File.parse(_file());
      final out = mp3.trim(_frameDur * 10, _frameDur * 30);
      expect(out.length, 20 * _frameLen);
      final again = Mp3File.parse(out);
      expect(again.frames.length, 20);
      // First kept frame is frame 10: payload marker 10.
      expect(out[4], 10);
      expect(out[out.length - 1], 29);
    });

    test('keeps ID3 tags', () {
      final src = _file(tags: true);
      final mp3 = Mp3File.parse(src);
      final out = mp3.trim(Duration.zero, _frameDur * 5);
      expect(out.length, 30 + 5 * _frameLen + 128);
      expect(out.sublist(0, 30), src.sublist(0, 30));
      expect(
        String.fromCharCodes(out.sublist(out.length - 128, out.length - 125)),
        'TAG',
      );
    });

    test('rebuilds the Xing frame with the new counts', () {
      final mp3 = Mp3File.parse(_file(xing: true));
      final out = mp3.trim(_frameDur * 20, _frameDur * 60);
      expect(out.length, 41 * _frameLen);
      expect(String.fromCharCodes(out.sublist(36, 40)), 'Info'); // CBR
      final bd = ByteData.sublistView(out);
      expect(bd.getUint32(40), 0x7);
      expect(bd.getUint32(44), 40);
      expect(bd.getUint32(48), out.length);
      // TOC rises monotonically from the start.
      final toc = out.sublist(52, 152);
      expect(toc.first, lessThan(10));
      for (var i = 1; i < 100; i++) {
        expect(toc[i], greaterThanOrEqualTo(toc[i - 1]));
      }
      final again = Mp3File.parse(out);
      expect(again.infoFrame, isNotNull);
      expect(again.frames.length, 40);
    });

    test('empty selection throws', () {
      final mp3 = Mp3File.parse(_file());
      expect(
        () => mp3.trim(_frameDur * 5, _frameDur * 5),
        throwsA(isA<Mp3FormatException>()),
      );
    });
  });

  group('helpers', () {
    test('formatClock', () {
      expect(formatClock(Duration.zero), '0:00.0');
      expect(
        formatClock(const Duration(minutes: 3, seconds: 7, milliseconds: 450)),
        '3:07.4',
      );
      expect(
        formatClock(const Duration(hours: 1, minutes: 2, seconds: 3)),
        '1:02:03.0',
      );
    });

    test('trimmedFileName', () {
      expect(trimmedFileName('song.mp3'), 'song_trimmed.mp3');
      expect(trimmedFileName('my.song.MP3'), 'my.song_trimmed.mp3');
      expect(trimmedFileName('noext'), 'noext_trimmed.mp3');
    });
  });
}
