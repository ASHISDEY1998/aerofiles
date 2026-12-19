import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import '../vfs/loopback_secret.dart';
import '../vfs/transfer_cursor.dart';

/// Standard MPEG-TS stream_type constants (ISO/IEC 13818-1).
class MpegTsStreamType {
  static const int mpeg2Video = 0x02;
  static const int mp3Audio = 0x03;
  static const int mpeg2Audio = 0x04;
  static const int privateData = 0x06;
  static const int aacAdts = 0x0F;
  static const int mpeg4Video = 0x10;
  static const int aacLatm = 0x11;
  static const int h264 = 0x1B;
  static const int hevc = 0x24;
  static const int ac3 = 0x81;

  static bool isKnownVideo(int type) =>
      type == mpeg2Video || type == mpeg4Video || type == h264 || type == hevc;

  static bool isKnownAudio(int type) =>
      type == mp3Audio ||
      type == mpeg2Audio ||
      type == aacAdts ||
      type == aacLatm ||
      type == ac3;

  static String label(int type) {
    switch (type) {
      case h264:
        return 'H.264 (0x1B)';
      case hevc:
        return 'HEVC (0x24)';
      case mpeg2Video:
        return 'MPEG-2 (0x02)';
      case mpeg4Video:
        return 'MPEG-4 (0x10)';
      case aacAdts:
        return 'AAC (0x0F)';
      case aacLatm:
        return 'AAC-LATM (0x11)';
      case mp3Audio:
      case mpeg2Audio:
        return 'MPEG-Audio (0x${type.toRadixString(16).padLeft(2, '0')})';
      case ac3:
        return 'AC-3 (0x81)';
      default:
        return '0x${type.toRadixString(16).padLeft(2, '0')}';
    }
  }
}

/// Summary of inspecting the container header and initial MPEG-TS packets of a media file.
class MpegTsInspectionResult {
  final String firstBytesHex;
  final String containerHint;
  final bool isMpegTs;
  final int tsSyncOffset;
  final int packetStride;
  final int packetOffsetInStride;
  final bool patFound;
  final Set<int> pmtPids;
  final Map<int, int> pmtDeclaredStreams;
  final Map<int, int> detectedStreams;
  final int? detectedVideoPid;
  final int? detectedAudioPid;
  final bool needsRepair;
  final String repairReason;

  const MpegTsInspectionResult({
    required this.firstBytesHex,
    required this.containerHint,
    required this.isMpegTs,
    required this.tsSyncOffset,
    required this.packetStride,
    required this.packetOffsetInStride,
    required this.patFound,
    required this.pmtPids,
    required this.pmtDeclaredStreams,
    required this.detectedStreams,
    required this.detectedVideoPid,
    required this.detectedAudioPid,
    required this.needsRepair,
    required this.repairReason,
  });

  String get summaryLine {
    if (!isMpegTs) {
      return 'container=$containerHint firstHex=$firstBytesHex ts=false';
    }
    final pmtDesc = pmtDeclaredStreams.entries
        .map((e) => '0x${e.key.toRadixString(16)}=>${MpegTsStreamType.label(e.value)}')
        .join(',');
    final detDesc = detectedStreams.entries
        .map((e) => '0x${e.key.toRadixString(16)}=>${MpegTsStreamType.label(e.value)}')
        .join(',');
    return 'container=mpegts stride=$packetStride syncOff=$tsSyncOffset '
        'pat=$patFound pmt=[$pmtDesc] detected=[$detDesc] '
        'needsRepair=$needsRepair ($repairReason) firstHex=$firstBytesHex';
  }
}

/// Pure-Dart inspector for disguised MPEG-TS / broken-PMT downloader `.mp4` files.
class MpegTsContainerInspector {
  static const int _maxSyncSearchBytes = 65536;
  static const int _maxInspectBytes = 6 * 1024 * 1024;
  static const int _maxEsBytesPerPid = 512 * 1024;

  static Future<MpegTsInspectionResult> inspectFile(
    String filePath, {
    bool forceRepair = false,
  }) async {
    final file = File(filePath);
    if (!file.existsSync()) {
      return const MpegTsInspectionResult(
        firstBytesHex: '<missing>',
        containerHint: 'missing',
        isMpegTs: false,
        tsSyncOffset: -1,
        packetStride: 188,
        packetOffsetInStride: 0,
        patFound: false,
        pmtPids: {},
        pmtDeclaredStreams: {},
        detectedStreams: {},
        detectedVideoPid: null,
        detectedAudioPid: null,
        needsRepair: false,
        repairReason: 'file does not exist',
      );
    }

    final raf = file.openSync(mode: FileMode.read);
    try {
      final fileLen = raf.lengthSync();
      final probeLen = math.min(fileLen, _maxSyncSearchBytes);
      final head = raf.readSync(probeLen);
      final firstHex = _formatHex(head, math.min(head.length, 24));
      final hint = _guessContainerHint(head);

      if (hint == 'mp4' || hint == 'mkv' || hint == 'avi' || hint == 'flv') {
        return MpegTsInspectionResult(
          firstBytesHex: firstHex,
          containerHint: hint,
          isMpegTs: false,
          tsSyncOffset: -1,
          packetStride: 188,
          packetOffsetInStride: 0,
          patFound: false,
          pmtPids: const {},
          pmtDeclaredStreams: const {},
          detectedStreams: const {},
          detectedVideoPid: null,
          detectedAudioPid: null,
          needsRepair: false,
          repairReason: 'standard $hint container',
        );
      }

      final sync = _findTsSync(head);
      if (sync == null) {
        return MpegTsInspectionResult(
          firstBytesHex: firstHex,
          containerHint: hint,
          isMpegTs: false,
          tsSyncOffset: -1,
          packetStride: 188,
          packetOffsetInStride: 0,
          patFound: false,
          pmtPids: const {},
          pmtDeclaredStreams: const {},
          detectedStreams: const {},
          detectedVideoPid: null,
          detectedAudioPid: null,
          needsRepair: false,
          repairReason: 'no mpeg-ts sync found',
        );
      }

      // Read up to 6 MB starting at the detected TS sync boundary
      final startPos = sync.syncOffset;
      final toRead = math.min(fileLen - startPos, _maxInspectBytes);
      raf.setPositionSync(startPos);
      final scanBuf = raf.readSync(toRead);
      return analyzeSyncedTsBuffer(
        scanBuf,
        firstBytesHex: firstHex,
        tsSyncOffset: startPos,
        packetStride: sync.stride,
        packetOffsetInStride: sync.offsetInStride,
        forceRepair: forceRepair,
      );
    } finally {
      raf.closeSync();
    }
  }

  /// Inspects an already-loaded TS buffer (exposed directly for fast unit testing).
  static MpegTsInspectionResult inspectBytes(
    Uint8List bytes, {
    bool forceRepair = false,
  }) {
    final firstHex = _formatHex(bytes, math.min(bytes.length, 24));
    final hint = _guessContainerHint(bytes);
    if (hint == 'mp4' || hint == 'mkv' || hint == 'avi' || hint == 'flv') {
      return MpegTsInspectionResult(
        firstBytesHex: firstHex,
        containerHint: hint,
        isMpegTs: false,
        tsSyncOffset: -1,
        packetStride: 188,
        packetOffsetInStride: 0,
        patFound: false,
        pmtPids: const {},
        pmtDeclaredStreams: const {},
        detectedStreams: const {},
        detectedVideoPid: null,
        detectedAudioPid: null,
        needsRepair: false,
        repairReason: 'standard $hint container',
      );
    }

    final sync = _findTsSync(bytes);
    if (sync == null) {
      return MpegTsInspectionResult(
        firstBytesHex: firstHex,
        containerHint: hint,
        isMpegTs: false,
        tsSyncOffset: -1,
        packetStride: 188,
        packetOffsetInStride: 0,
        patFound: false,
        pmtPids: const {},
        pmtDeclaredStreams: const {},
        detectedStreams: const {},
        detectedVideoPid: null,
        detectedAudioPid: null,
        needsRepair: false,
        repairReason: 'no mpeg-ts sync found',
      );
    }

    final aligned = sync.syncOffset == 0
        ? bytes
        : Uint8List.sublistView(bytes, sync.syncOffset);
    return analyzeSyncedTsBuffer(
      aligned,
      firstBytesHex: firstHex,
      tsSyncOffset: sync.syncOffset,
      packetStride: sync.stride,
      packetOffsetInStride: sync.offsetInStride,
      forceRepair: forceRepair,
    );
  }

  /// Parses TS packets from [buffer] starting at byte 0 (`tsSyncOffset`).
  static MpegTsInspectionResult analyzeSyncedTsBuffer(
    Uint8List buffer, {
    required String firstBytesHex,
    required int tsSyncOffset,
    required int packetStride,
    required int packetOffsetInStride,
    bool forceRepair = false,
  }) {
    bool patFound = false;
    final pmtPids = <int>{};
    final pmtDeclaredStreams = <int, int>{};
    final pidEsBuffers = <int, BytesBuilder>{};
    final pidStreamIds = <int, int>{};
    final pidInPesPayload = <int, bool>{};

    final packetCount = buffer.length ~/ packetStride;
    for (int i = 0; i < packetCount; i++) {
      final pktStart = i * packetStride + packetOffsetInStride;
      if (pktStart + 188 > buffer.length) break;
      if (buffer[pktStart] != 0x47) continue;

      final pusi = (buffer[pktStart + 1] & 0x40) != 0;
      final pid = ((buffer[pktStart + 1] & 0x1F) << 8) | buffer[pktStart + 2];
      final afc = (buffer[pktStart + 3] & 0x30) >> 4;
      if (pid == 0x1FFF || afc == 0 || afc == 2) continue;

      int payloadOffset = 4;
      if (afc == 3) {
        final afLen = buffer[pktStart + 4];
        payloadOffset = 5 + afLen;
      }
      if (payloadOffset >= 188) continue;

      final payloadStart = pktStart + payloadOffset;
      final payloadLen = 188 - payloadOffset;

      // PAT (PID 0x0000)
      if (pid == 0x0000 && pusi) {
        final pointer = buffer[payloadStart];
        final secStart = payloadStart + 1 + pointer;
        if (secStart + 8 <= pktStart + 188 && buffer[secStart] == 0x00) {
          final secLen =
              ((buffer[secStart + 1] & 0x0F) << 8) | buffer[secStart + 2];
          final secEnd = math.min(secStart + 3 + secLen - 4, pktStart + 188);
          for (int p = secStart + 8; p + 4 <= secEnd; p += 4) {
            final progNum = (buffer[p] << 8) | buffer[p + 1];
            final mapPid = ((buffer[p + 2] & 0x1F) << 8) | buffer[p + 3];
            if (progNum != 0) {
              patFound = true;
              pmtPids.add(mapPid);
            }
          }
        }
        continue;
      }

      // PMT (PID in discovered pmtPids)
      if (pmtPids.contains(pid) && pusi) {
        final pointer = buffer[payloadStart];
        final secStart = payloadStart + 1 + pointer;
        if (secStart + 12 <= pktStart + 188 && buffer[secStart] == 0x02) {
          final secLen =
              ((buffer[secStart + 1] & 0x0F) << 8) | buffer[secStart + 2];
          final progInfoLen =
              ((buffer[secStart + 10] & 0x0F) << 8) | buffer[secStart + 11];
          int pos = secStart + 12 + progInfoLen;
          final secEnd = math.min(secStart + 3 + secLen - 4, pktStart + 188);
          while (pos + 5 <= secEnd) {
            final stType = buffer[pos];
            final esPid = ((buffer[pos + 1] & 0x1F) << 8) | buffer[pos + 2];
            final esInfoLen =
                ((buffer[pos + 3] & 0x0F) << 8) | buffer[pos + 4];
            pmtDeclaredStreams[esPid] = stType;
            pos += 5 + esInfoLen;
          }
        }
        continue;
      }

      // Skip standard SI/PSI PIDs (< 0x0020) when scanning PES payloads
      if (pid < 0x0020) continue;

      final existingBuilder =
          pidEsBuffers.putIfAbsent(pid, () => BytesBuilder(copy: false));
      if (existingBuilder.length >= _maxEsBytesPerPid) continue;

      int esOffset = payloadStart;
      int esLen = payloadLen;

      if (pusi &&
          payloadLen >= 6 &&
          buffer[payloadStart] == 0x00 &&
          buffer[payloadStart + 1] == 0x00 &&
          buffer[payloadStart + 2] == 0x01) {
        final streamId = buffer[payloadStart + 3];
        pidStreamIds.putIfAbsent(pid, () => streamId);
        pidInPesPayload[pid] = true;

        int pesHeaderTotal = 6;
        if (streamId != 0xBC &&
            streamId != 0xBE &&
            streamId != 0xBF &&
            streamId != 0xF0 &&
            streamId != 0xF1 &&
            streamId != 0xFF &&
            payloadLen >= 9) {
          pesHeaderTotal = 9 + buffer[payloadStart + 8];
        }
        esOffset += pesHeaderTotal;
        esLen -= pesHeaderTotal;
      }

      if (esLen > 0 &&
          esOffset < pktStart + 188 &&
          (pidInPesPayload[pid] ?? false)) {
        final safeLen = math.min(esLen, pktStart + 188 - esOffset);
        if (safeLen > 0) {
          existingBuilder.add(
            Uint8List.sublistView(buffer, esOffset, esOffset + safeLen),
          );
        }
      }
    }

    // Identify elementary codecs for every PES PID
    final detectedStreams = <int, int>{};
    int? detectedVideoPid;
    int? detectedAudioPid;

    for (final entry in pidEsBuffers.entries) {
      final pid = entry.key;
      final esBytes = entry.value.toBytes();
      final pesStreamId = pidStreamIds[pid];
      final declaredType = pmtDeclaredStreams[pid];

      int? inferred = detectElementaryCodec(
        esBytes,
        pesStreamId: pesStreamId,
        declaredStreamType: declaredType,
        forceVideoFallback: forceRepair,
      );

      // Fall back to already valid PMT declaration if ES buffer had no clear pattern
      if (inferred == null &&
          declaredType != null &&
          (MpegTsStreamType.isKnownVideo(declaredType) ||
              MpegTsStreamType.isKnownAudio(declaredType))) {
        inferred = declaredType;
      }

      if (inferred != null) {
        detectedStreams[pid] = inferred;
        if (MpegTsStreamType.isKnownVideo(inferred) && detectedVideoPid == null) {
          detectedVideoPid = pid;
        } else if (MpegTsStreamType.isKnownAudio(inferred) &&
            detectedAudioPid == null) {
          detectedAudioPid = pid;
        }
      }
    }

    // Determine whether libmpv needs TS PAT/PMT/sync repair
    bool needsRepair = false;
    final reasons = <String>[];

    if (tsSyncOffset > 0) {
      needsRepair = true;
      reasons.add('leading_junk_${tsSyncOffset}B');
    }
    if (packetStride != 188) {
      needsRepair = true;
      reasons.add('m2ts_${packetStride}B_stride');
    }
    if (!patFound || pmtPids.isEmpty || pmtDeclaredStreams.isEmpty) {
      if (detectedStreams.isNotEmpty) {
        needsRepair = true;
        reasons.add('missing_pat_pmt');
      }
    } else {
      // Check if PMT lacks or hides the video stream (causes libmpv's `probed stream 0 failed`!)
      final pmtHasKnownVideo =
          pmtDeclaredStreams.values.any(MpegTsStreamType.isKnownVideo);
      if (!pmtHasKnownVideo && detectedVideoPid != null) {
        needsRepair = true;
        reasons.add('pmt_unknown_video_stream_type');
      }
    }
    if (forceRepair && detectedStreams.isNotEmpty) {
      needsRepair = true;
      reasons.add('forced_repair');
    }

    return MpegTsInspectionResult(
      firstBytesHex: firstBytesHex,
      containerHint: 'mpegts',
      isMpegTs: true,
      tsSyncOffset: tsSyncOffset,
      packetStride: packetStride,
      packetOffsetInStride: packetOffsetInStride,
      patFound: patFound,
      pmtPids: pmtPids,
      pmtDeclaredStreams: pmtDeclaredStreams,
      detectedStreams: detectedStreams,
      detectedVideoPid: detectedVideoPid,
      detectedAudioPid: detectedAudioPid,
      needsRepair: needsRepair,
      repairReason: reasons.isEmpty ? 'clean' : reasons.join('+'),
    );
  }

  /// Identifies H.264 / HEVC / MPEG-2 / AAC / MP3 / AC-3 from raw elementary stream bytes.
  static int? detectElementaryCodec(
    Uint8List es, {
    int? pesStreamId,
    int? declaredStreamType,
    bool forceVideoFallback = false,
  }) {
    if (es.isEmpty) {
      if (forceVideoFallback &&
          pesStreamId != null &&
          pesStreamId >= 0xE0 &&
          pesStreamId <= 0xEF) {
        return MpegTsStreamType.h264;
      }
      return null;
    }

    int h264Score = 0;
    int hevcScore = 0;
    int mpeg2Score = 0;
    bool hasH264Sps = false;
    bool hasH264Pps = false;
    bool hasHevcParam = false;

    final limit = es.length - 5;
    for (int i = 0; i < limit; i++) {
      if (es[i] == 0x00 && es[i + 1] == 0x00 && es[i + 2] == 0x01) {
        final b0 = es[i + 3];
        final b1 = es[i + 4];

        // H.264: forbidden_zero_bit == 0
        if ((b0 & 0x80) == 0) {
          final h264Type = b0 & 0x1F;
          if (h264Type == 7) {
            hasH264Sps = true;
            h264Score += 6;
          } else if (h264Type == 8) {
            hasH264Pps = true;
            h264Score += 5;
          } else if (h264Type == 5) {
            h264Score += 3;
          } else if (h264Type == 9 && (b1 & 0x1F) == 0) {
            // H.264 AUD is 2 bytes where primary_pic_type occupies top 3 bits of b1
            h264Score += 2;
          } else if (h264Type == 1 || h264Type == 6) {
            h264Score += 1;
          }
        }

        // HEVC: forbidden_zero_bit == 0, nuh_layer_id == 0, temporal_id_plus1 >= 1
        final hevcLayerId = ((b0 & 0x01) << 5) | ((b1 & 0xF8) >> 3);
        final hevcTempId = b1 & 0x07;
        if ((b0 & 0x80) == 0 && hevcLayerId == 0 && hevcTempId >= 1) {
          final hevcType = (b0 >> 1) & 0x3F;
          if (hevcType == 32 || hevcType == 33 || hevcType == 34) {
            hasHevcParam = true;
            hevcScore += 7;
          } else if (hevcType == 35 || hevcType == 19 || hevcType == 20) {
            hevcScore += 4;
          }
        }

        // MPEG-2 sequence header / picture start
        if (b0 == 0xB3 || b0 == 0xB8) {
          mpeg2Score += 4;
        } else if (b0 == 0x00) {
          mpeg2Score += 1;
        }
      }
    }

    if (hasHevcParam && hevcScore > h264Score) {
      return MpegTsStreamType.hevc;
    }
    if (hasH264Sps || hasH264Pps || h264Score >= 4) {
      if (hevcScore > h264Score * 2 && hasHevcParam) {
        return MpegTsStreamType.hevc;
      }
      return MpegTsStreamType.h264;
    }
    if (hevcScore >= 6) {
      return MpegTsStreamType.hevc;
    }
    if (mpeg2Score >= 6) {
      return MpegTsStreamType.mpeg2Video;
    }

    // Check audio signatures (AAC ADTS / MP3 / AC-3)
    final isAudioPes =
        pesStreamId != null && pesStreamId >= 0xC0 && pesStreamId <= 0xDF;
    int adtsHits = 0;
    int mp3Hits = 0;
    for (int i = 0; i < es.length - 6; i++) {
      if (es[i] == 0xFF) {
        final b1 = es[i + 1];
        if ((b1 & 0xF6) == 0xF0) {
          final srIdx = (es[i + 2] >> 2) & 0x0F;
          final frameLen = ((es[i + 3] & 0x03) << 11) |
              (es[i + 4] << 3) |
              ((es[i + 5] >> 5) & 0x07);
          if (srIdx < 13 && frameLen >= 7 && i + frameLen + 1 < es.length) {
            if (es[i + frameLen] == 0xFF &&
                (es[i + frameLen + 1] & 0xF6) == 0xF0) {
              adtsHits++;
              if (adtsHits >= 2) return MpegTsStreamType.aacAdts;
            }
          }
        } else if ((b1 & 0xE0) == 0xE0 && (b1 & 0x06) == 0x02) {
          mp3Hits++;
          if (mp3Hits >= 4) return MpegTsStreamType.mp3Audio;
        }
      } else if (es[i] == 0x0B && es[i + 1] == 0x77 && pesStreamId == 0xBD) {
        return MpegTsStreamType.ac3;
      }
    }

    if (isAudioPes) {
      return declaredStreamType == MpegTsStreamType.mp3Audio ||
              declaredStreamType == MpegTsStreamType.mpeg2Audio
          ? declaredStreamType!
          : MpegTsStreamType.aacAdts;
    }

    // If PES explicitly declares an MPEG Video stream_id (0xE0..0xEF), most
    // broken VideoDownloader TS files carry H.264 even when SPS sits later.
    if (pesStreamId != null && pesStreamId >= 0xE0 && pesStreamId <= 0xEF) {
      if (forceVideoFallback || h264Score > 0 || declaredStreamType == null || !MpegTsStreamType.isKnownVideo(declaredStreamType)) {
        return MpegTsStreamType.h264;
      }
    }

    return null;
  }

  static _TsSyncMatch? _findTsSync(Uint8List bytes) {
    final limit = math.min(bytes.length, _maxSyncSearchBytes);
    // Check 188-byte stride first
    for (int off = 0; off + 188 * 5 < limit; off++) {
      if (bytes[off] == 0x47 &&
          bytes[off + 188] == 0x47 &&
          bytes[off + 376] == 0x47 &&
          bytes[off + 564] == 0x47 &&
          bytes[off + 752] == 0x47) {
        return _TsSyncMatch(syncOffset: off, stride: 188, offsetInStride: 0);
      }
    }
    // Check 192-byte M2TS stride (4-byte timestamp header before 0x47)
    for (int off = 0; off + 192 * 5 + 4 < limit; off++) {
      if (bytes[off + 4] == 0x47 &&
          bytes[off + 4 + 192] == 0x47 &&
          bytes[off + 4 + 384] == 0x47 &&
          bytes[off + 4 + 576] == 0x47 &&
          bytes[off + 4 + 768] == 0x47) {
        return _TsSyncMatch(syncOffset: off, stride: 192, offsetInStride: 4);
      }
    }
    return null;
  }

  static String _guessContainerHint(Uint8List bytes) {
    if (bytes.length < 8) return 'too_short';
    if (bytes[0] == 0x1A &&
        bytes[1] == 0x45 &&
        bytes[2] == 0xDF &&
        bytes[3] == 0xA3) {
      return 'mkv';
    }
    if (bytes[0] == 0x46 &&
        bytes[1] == 0x4C &&
        bytes[2] == 0x56 &&
        bytes[3] == 0x01) {
      return 'flv';
    }
    if (bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46) {
      return 'avi';
    }
    final boxType = String.fromCharCodes(bytes.sublist(4, 8));
    if (boxType == 'ftyp' ||
        boxType == 'moov' ||
        boxType == 'mdat' ||
        boxType == 'free' ||
        boxType == 'wide') {
      final boxSize = (bytes[0] << 24) |
          (bytes[1] << 16) |
          (bytes[2] << 8) |
          bytes[3];
      if (boxSize >= 8 && boxSize < 0x10000000) return 'mp4';
    }
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png_disguised';
    }
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
      return 'jpeg_disguised';
    }
    return 'unknown';
  }

  static String _formatHex(Uint8List bytes, int count) {
    final buf = StringBuffer();
    for (int i = 0; i < count; i++) {
      if (i > 0) buf.write(' ');
      buf.write(bytes[i].toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }
}

class _TsSyncMatch {
  final int syncOffset;
  final int stride;
  final int offsetInStride;

  const _TsSyncMatch({
    required this.syncOffset,
    required this.stride,
    required this.offsetInStride,
  });
}

/// Computes standard big-endian MPEG-2 PSI CRC32 (`0x04C11DB7`, init `0xFFFFFFFF`, no XOR out).
int mpeg2Crc32(Uint8List data) {
  int crc = 0xFFFFFFFF;
  for (final byte in data) {
    crc ^= (byte & 0xFF) << 24;
    for (int bit = 0; bit < 8; bit++) {
      if ((crc & 0x80000000) != 0) {
        crc = ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF;
      } else {
        crc = (crc << 1) & 0xFFFFFFFF;
      }
    }
  }
  return crc & 0xFFFFFFFF;
}

/// Builds a valid 188-byte MPEG-TS PAT packet mapping Program 1 -> [pmtPid].
Uint8List buildTsPatPacket({int pmtPid = 0x1000, int continuityCounter = 0}) {
  final pkt = Uint8List(188)..fillRange(0, 188, 0xFF);
  pkt[0] = 0x47;
  pkt[1] = 0x40; // PUSI=1, PID=0x0000
  pkt[2] = 0x00;
  pkt[3] = 0x10 | (continuityCounter & 0x0F);
  pkt[4] = 0x00; // pointer_field

  const secStart = 5;
  pkt[secStart + 0] = 0x00; // table_id PAT
  pkt[secStart + 1] = 0xB0;
  pkt[secStart + 2] = 0x0D; // section_length = 13
  pkt[secStart + 3] = 0x00; // TS ID high
  pkt[secStart + 4] = 0x01; // TS ID low
  pkt[secStart + 5] = 0xC1; // version 0, current_next=1
  pkt[secStart + 6] = 0x00; // section_number
  pkt[secStart + 7] = 0x00; // last_section_number
  pkt[secStart + 8] = 0x00; // program_number high
  pkt[secStart + 9] = 0x01; // program_number low
  pkt[secStart + 10] = 0xE0 | ((pmtPid >> 8) & 0x1F);
  pkt[secStart + 11] = pmtPid & 0xFF;

  final crc = mpeg2Crc32(Uint8List.sublistView(pkt, secStart, secStart + 12));
  pkt[secStart + 12] = (crc >> 24) & 0xFF;
  pkt[secStart + 13] = (crc >> 16) & 0xFF;
  pkt[secStart + 14] = (crc >> 8) & 0xFF;
  pkt[secStart + 15] = crc & 0xFF;
  return pkt;
}

/// Builds a valid 188-byte MPEG-TS PMT packet declaring [streams] (`pid -> stream_type`).
Uint8List buildTsPmtPacket({
  required Map<int, int> streams,
  int pmtPid = 0x1000,
  int? pcrPid,
  int continuityCounter = 0,
}) {
  final sortedEntries = streams.entries.toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  final effectivePcrPid =
      pcrPid ?? (sortedEntries.isNotEmpty ? sortedEntries.first.key : 0x1FFF);
  final sectionLength = 9 + (sortedEntries.length * 5) + 4;

  final pkt = Uint8List(188)..fillRange(0, 188, 0xFF);
  pkt[0] = 0x47;
  pkt[1] = 0x40 | ((pmtPid >> 8) & 0x1F);
  pkt[2] = pmtPid & 0xFF;
  pkt[3] = 0x10 | (continuityCounter & 0x0F);
  pkt[4] = 0x00; // pointer_field

  const secStart = 5;
  pkt[secStart + 0] = 0x02; // table_id PMT
  pkt[secStart + 1] = 0xB0 | ((sectionLength >> 8) & 0x0F);
  pkt[secStart + 2] = sectionLength & 0xFF;
  pkt[secStart + 3] = 0x00; // program_number high
  pkt[secStart + 4] = 0x01; // program_number low
  pkt[secStart + 5] = 0xC1; // version 0, current_next=1
  pkt[secStart + 6] = 0x00; // section_number
  pkt[secStart + 7] = 0x00; // last_section_number
  pkt[secStart + 8] = 0xE0 | ((effectivePcrPid >> 8) & 0x1F);
  pkt[secStart + 9] = effectivePcrPid & 0xFF;
  pkt[secStart + 10] = 0xF0;
  pkt[secStart + 11] = 0x00; // program_info_length = 0

  int pos = secStart + 12;
  for (final entry in sortedEntries) {
    if (pos + 9 > 188) break;
    pkt[pos++] = entry.value & 0xFF;
    pkt[pos++] = 0xE0 | ((entry.key >> 8) & 0x1F);
    pkt[pos++] = entry.key & 0xFF;
    pkt[pos++] = 0xF0;
    pkt[pos++] = 0x00; // ES_info_length = 0
  }

  final crc = mpeg2Crc32(Uint8List.sublistView(pkt, secStart, pos));
  pkt[pos++] = (crc >> 24) & 0xFF;
  pkt[pos++] = (crc >> 16) & 0xFF;
  pkt[pos++] = (crc >> 8) & 0xFF;
  pkt[pos++] = crc & 0xFF;
  return pkt;
}

/// Builds a valid 188-byte MPEG-TS NULL stuffing packet (`PID 0x1FFF`).
Uint8List buildTsNullPacket() {
  final pkt = Uint8List(188)..fillRange(0, 188, 0xFF);
  pkt[0] = 0x47;
  pkt[1] = 0x1F;
  pkt[2] = 0xFF;
  pkt[3] = 0x10;
  return pkt;
}

/// Local HTTP Byte-Range proxy that repairs missing/broken PAT/PMT or leading
/// garbage bytes in MPEG-TS videos without copying large files on disk.
class MpegTsRepairProxy {
  static const int syntheticPmtPid = 0x1000;
  static const int _prefixBytes = 376; // 1 PAT + 1 PMT packet

  HttpServer? _server;
  final _secret = LoopbackSecret();
  String? _filePath;
  int _fileLength = 0;
  late MpegTsInspectionResult _inspection;
  late Uint8List _prefixBuffer;
  late Uint8List _nullPacket;
  int _totalPacketCount = 0;
  int _virtualLength = 0;

  String? get url =>
      _server == null ? null : 'http://127.0.0.1:${_server!.port}/${_secret.value}/stream.ts';

  int get virtualLength => _virtualLength;

  Future<String> start(String filePath, MpegTsInspectionResult inspection) async {
    await stop();
    final file = File(filePath);
    _filePath = filePath;
    _fileLength = file.lengthSync();
    _inspection = inspection;

    final usableSourceBytes =
        math.max(0, _fileLength - inspection.tsSyncOffset);
    _totalPacketCount = usableSourceBytes ~/ inspection.packetStride;
    _virtualLength = _prefixBytes + (_totalPacketCount * 188);

    final streams = <int, int>{
      ...inspection.pmtDeclaredStreams,
      ...inspection.detectedStreams,
    };
    final pat = buildTsPatPacket(pmtPid: syntheticPmtPid, continuityCounter: 0);
    final pmt = buildTsPmtPacket(
      streams: streams,
      pmtPid: syntheticPmtPid,
      pcrPid: inspection.detectedVideoPid ?? inspection.detectedAudioPid,
      continuityCounter: 0,
    );
    _prefixBuffer = Uint8List(_prefixBytes)
      ..setRange(0, 188, pat)
      ..setRange(188, 376, pmt);
    _nullPacket = buildTsNullPacket();

    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handleRequest, onError: (_) {});
    return url!;
  }

  /// Transforms a virtual byte range `[start, endInclusive]` into clean 188-byte TS output.
  Uint8List readVirtualRangeSync(RandomAccessFile raf, int start, int endInclusive) {
    final totalToWrite = endInclusive - start + 1;
    if (totalToWrite <= 0) return Uint8List(0);

    final out = Uint8List(totalToWrite);
    int outCursor = 0;
    int vCursor = start;

    // 1. Serve leading synthetic PAT + PMT prefix (bytes 0..375)
    if (vCursor < _prefixBytes) {
      final avail = math.min(_prefixBytes - vCursor, totalToWrite);
      out.setRange(outCursor, outCursor + avail, _prefixBuffer, vCursor);
      outCursor += avail;
      vCursor += avail;
    }

    if (outCursor >= totalToWrite) return out;

    // 2. Serve aligned TS packets from source file while neutralizing original PAT/PMT
    final relStart = vCursor - _prefixBytes;
    final relEndInclusive = endInclusive - _prefixBytes;
    final firstPkt = relStart ~/ 188;
    final lastPkt = relEndInclusive ~/ 188;
    final numPkts = lastPkt - firstPkt + 1;

    final stride = _inspection.packetStride;
    final inStrideOff = _inspection.packetOffsetInStride;
    final srcReadStart = _inspection.tsSyncOffset + (firstPkt * stride);
    final srcReadLen =
        math.min(numPkts * stride, math.max(0, _fileLength - srcReadStart));

    if (srcReadLen <= 0) {
      return Uint8List.sublistView(out, 0, outCursor);
    }

    raf.setPositionSync(srcReadStart);
    final srcBuf = raf.readSync(srcReadLen);

    for (int idx = 0; idx < numPkts && outCursor < totalToWrite; idx++) {
      final srcOff = idx * stride + inStrideOff;
      if (srcOff + 188 > srcBuf.length) break;

      final pktVirtualStart = _prefixBytes + ((firstPkt + idx) * 188);
      final sliceStartInPkt = math.max(0, vCursor - pktVirtualStart);
      final sliceEndInPkt = math.min(
        188,
        sliceStartInPkt + (totalToWrite - outCursor),
      );
      final copyLen = sliceEndInPkt - sliceStartInPkt;
      if (copyLen <= 0) break;

      final pid =
          ((srcBuf[srcOff + 1] & 0x1F) << 8) | srcBuf[srcOff + 2];
      final shouldReplaceWithNull =
          srcBuf[srcOff] == 0x47 &&
          (pid == 0x0000 || _inspection.pmtPids.contains(pid));

      if (shouldReplaceWithNull) {
        out.setRange(outCursor, outCursor + copyLen, _nullPacket, sliceStartInPkt);
      } else {
        out.setRange(
          outCursor,
          outCursor + copyLen,
          srcBuf,
          srcOff + sliceStartInPkt,
        );
      }
      outCursor += copyLen;
      vCursor += copyLen;
    }

    return outCursor == totalToWrite
        ? out
        : Uint8List.sublistView(out, 0, outCursor);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    if (!await _secret.admit(request)) return;
    final res = request.response;
    try {
      if (_filePath == null || _virtualLength <= 0) {
        res.statusCode = HttpStatus.notFound;
        await res.close();
        return;
      }

      int start = 0;
      int end = _virtualLength - 1;
      bool isPartial = false;

      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final spec = rangeHeader.substring(6).split(',').first.trim();
        final dashIdx = spec.indexOf('-');
        if (dashIdx != -1) {
          final startStr = spec.substring(0, dashIdx).trim();
          final endStr = spec.substring(dashIdx + 1).trim();
          if (startStr.isNotEmpty) {
            start = int.tryParse(startStr) ?? 0;
            end = endStr.isNotEmpty
                ? (int.tryParse(endStr) ?? (_virtualLength - 1))
                : (_virtualLength - 1);
          } else if (endStr.isNotEmpty) {
            final suffix = int.tryParse(endStr) ?? 0;
            start = math.max(0, _virtualLength - suffix);
            end = _virtualLength - 1;
          }
          isPartial = true;
        }
      }

      if (start >= _virtualLength) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$_virtualLength');
        await res.close();
        return;
      }

      start = math.max(0, start);
      end = math.min(_virtualLength - 1, math.max(start, end));
      final contentLen = end - start + 1;

      res.statusCode = isPartial ? HttpStatus.partialContent : HttpStatus.ok;
      res.headers.set(HttpHeaders.contentTypeHeader, 'video/mp2t');
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.headers.contentLength = contentLen;
      if (isPartial) {
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$_virtualLength',
        );
      }

      if (request.method == 'HEAD') {
        await res.close();
        return;
      }

      final raf = await File(_filePath!).open(mode: FileMode.read);
      try {
        // Stream in 188*512-byte chunks (~96 KB) cleanly aligned with TS packets
        const chunkSize = 188 * 512;
        final cursor = TransferCursor(contentLen);
        int length;
        while ((length = cursor.nextLength(chunkSize)) > 0) {
          final chunkStart = start + cursor.position;
          final chunk = readVirtualRangeSync(raf, chunkStart, chunkStart + length - 1);
          if (chunk.isEmpty) break;
          res.add(chunk);
          cursor.advance(chunk.length);
          await res.flush();
        }
      } finally {
        await raf.close();
      }
      await res.close();
    } catch (_) {
      try {
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    if (s != null) {
      try {
        await s.close(force: true);
      } catch (_) {}
    }
  }
}
