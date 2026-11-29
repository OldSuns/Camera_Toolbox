import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:exif_reader/exif_reader.dart' as exif_reader;
import 'package:image/image.dart' as img;
import 'package:random_access_source/random_access_source.dart';

import 'exif_data.dart';
import 'exif_translator.dart';

/// 一个顶层函数，用于在独立的 Isolate 中执行 EXIF 解析。
///
/// [filePath] 是要解析的图片文件的路径。
/// 这个函数包含了所有的文件 I/O 和 CPU 密集型解析工作，
/// 从而避免阻塞 UI 线程。
Future<ExifData> _parseExifDataInIsolate((String, bool) request) async {
  final (filePath, includePreview) = request;
  try {
    final file = File(filePath);
    if (!await file.exists()) {
      return ExifData.error(filePath, '文件不存在');
    }

    late exif_reader.ExifData exif;

    final source = await FileRASource.loadFile(file);
    try {
      exif = await exif_reader.readExifFromSource(source);
    } finally {
      await source.close();
    }

    final data = exif.tags;
    if (data.isEmpty) {
      return ExifData.empty(filePath);
    }

    // 获取缩略图；CR3 在 tags 中拿不到时，回退到文件内嵌 JPEG 扫描。
    final thumbnailBytes = includePreview
        ? await ExifService._resolveThumbnailBytes(
            file: file,
            imagePath: filePath,
            data: data,
          )
        : null;

    // 过滤掉不需要的标签
    final filteredData = ExifService._filterExifData(data);

    // 翻译标签并格式化值
    final translatedData = ExifService._translateAndFormatExifData(
      filteredData,
    );

    return ExifData(
      rawData: includePreview ? Map<String, dynamic>.from(data) : const {},
      translatedData: translatedData,
      imagePath: filePath,
      thumbnailBytes: thumbnailBytes,
      hasExif: true,
    );
  } catch (e) {
    // 在 Isolate 中捕获异常并返回一个错误对象
    return ExifData.error(filePath, '解析EXIF信息失败: ${e.toString()}');
  }
}

/// EXIF信息读取服务
/// 负责从图片文件中读取EXIF信息
class ExifService {
  /// 从文件路径读取EXIF信息，此操作将在一个独立的 Isolate 中执行以避免UI卡顿。
  static Future<ExifData> readExifFromFile(String filePath) async {
    return compute(_parseExifDataInIsolate, (filePath, true));
  }

  static Future<ExifData> readMetadata(String filePath) =>
      compute(_parseExifDataInIsolate, (filePath, false));

  static Future<Uint8List?> _resolveThumbnailBytes({
    required File file,
    required String imagePath,
    required Map<String, exif_reader.IfdTag> data,
  }) async {
    final fromTags = _extractThumbnailBytes(data);
    if (fromTags != null && fromTags.isNotEmpty) {
      return fromTags;
    }

    if (!_isCr3File(imagePath)) {
      return null;
    }

    return await _extractCr3EmbeddedPreview(file);
  }

  /// 从EXIF数据中安全地提取预览图字节
  static Uint8List? _extractThumbnailBytes(
    Map<String, exif_reader.IfdTag> data,
  ) {
    try {
      // 优先尝试通过 'JPEGThumbnail' 标签直接获取
      if (data.containsKey('JPEGThumbnail')) {
        final thumbnailTag = data['JPEGThumbnail'];
        if (thumbnailTag != null && thumbnailTag.values.toList().isNotEmpty) {
          return Uint8List.fromList(thumbnailTag.values.toList().cast<int>());
        }
      }

      // 其次，尝试使用偏移量和长度从 'Thumbnail' 数据块中提取
      if (data.containsKey('Thumbnail JPEGInterchangeFormat') &&
          data.containsKey('Thumbnail JPEGInterchangeFormatLength') &&
          data.containsKey('Thumbnail')) {
        final offsetTag = data['Thumbnail JPEGInterchangeFormat'];
        final lengthTag = data['Thumbnail JPEGInterchangeFormatLength'];
        final rawDataTag = data['Thumbnail'];

        if (offsetTag != null &&
            lengthTag != null &&
            rawDataTag != null &&
            offsetTag.values.toList().isNotEmpty &&
            lengthTag.values.toList().isNotEmpty &&
            rawDataTag.values.toList().isNotEmpty) {
          final offset = offsetTag.values.toList().first as int;
          final length = lengthTag.values.toList().first as int;
          final bytes = rawDataTag.values.toList().cast<int>();

          if (bytes.length >= offset + length) {
            return Uint8List.fromList(bytes.sublist(offset, offset + length));
          }
        }
      }

      // 最后，作为备用方案，直接返回 'Thumbnail' 标签的内容
      if (data.containsKey('Thumbnail')) {
        final thumbnailTag = data['Thumbnail'];
        if (thumbnailTag != null && thumbnailTag.values.toList().isNotEmpty) {
          return Uint8List.fromList(thumbnailTag.values.toList().cast<int>());
        }
      }
    } catch (e) {
      // 如果提取失败，静默处理，返回null
      return null;
    }
    return null;
  }

  static bool _isCr3File(String filePath) {
    return filePath.toLowerCase().endsWith('.cr3');
  }

  static Future<Uint8List?> _extractCr3EmbeddedPreview(File file) async {
    try {
      return await _scanEmbeddedJpeg(file.openRead());
    } catch (_) {
      return null;
    }
  }

  static Future<Uint8List?> _scanEmbeddedJpeg(Stream<List<int>> chunks) async {
    Uint8List? best;
    var bestArea = 0;
    final scanner = _EmbeddedJpegScanner();
    await for (final chunk in chunks) {
      for (final byte in chunk) {
        final bytes = scanner.addByte(byte);
        if (bytes == null) continue;
        final area = _validatedPreviewArea(bytes, bestArea, best?.length ?? 0);
        if (area != null) {
          best = bytes;
          bestArea = area;
        }
      }
    }
    return best;
  }

  static int? _validatedPreviewArea(
    Uint8List bytes,
    int bestArea,
    int bestLength,
  ) {
    try {
      final decoder = img.JpegDecoder();
      final info = decoder.startDecode(bytes);
      if (info == null) return null;
      final area = info.width * info.height;
      if (area > 64 * 1024 * 1024 ||
          area < bestArea ||
          (area == bestArea && bytes.length <= bestLength)) {
        return null;
      }
      return decoder.decodeFrame(0) == null ? null : area;
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static Future<Uint8List?> extractEmbeddedJpegPreviewForTesting(
    Stream<List<int>> chunks,
  ) {
    return _scanEmbeddedJpeg(chunks);
  }

  /// 过滤EXIF数据，移除不需要的标签
  static Map<String, dynamic> _filterExifData(
    Map<String, exif_reader.IfdTag> data,
  ) {
    final filtered = <String, dynamic>{};

    // 定义需要保留的标签
    final importantTags = {
      // 图片基本信息
      'Image ImageWidth',
      'Image ImageLength',
      'Image Make',
      'Image Model',
      'Image Software',
      'Image DateTime',
      'Image Orientation',

      // EXIF信息
      'EXIF ExposureTime',
      'EXIF FNumber',
      'EXIF ISO',
      'EXIF ISOSpeedRatings',
      'EXIF DateTimeOriginal',
      'EXIF DateTimeDigitized',
      'EXIF FocalLength',
      'EXIF Flash',
      'EXIF WhiteBalance',
      'EXIF MeteringMode',
      'EXIF ExposureProgram',
      'EXIF ExposureMode',
      'EXIF FocalLengthIn35mmFilm',

      // GPS信息
      'GPS GPSLatitudeRef',
      'GPS GPSLatitude',
      'GPS GPSLongitudeRef',
      'GPS GPSLongitude',
      'GPS GPSAltitude',
      'GPS GPSDateStamp',
      'GPS GPSTimeStamp',
    };

    for (final entry in data.entries) {
      if (importantTags.contains(entry.key)) {
        switch (entry.key) {
          case 'GPS GPSLatitude':
          case 'GPS GPSLongitude':
            filtered[entry.key] = entry.value.values.toList();
            break;
          default:
            filtered[entry.key] = entry.value.printable;
            break;
        }
      }
    }

    return filtered;
  }

  /// 翻译并格式化EXIF数据
  static Map<String, String> _translateAndFormatExifData(
    Map<String, dynamic> data,
  ) {
    final translated = <String, String>{};

    for (final entry in data.entries) {
      final key = entry.key;
      final value = entry.value;

      // 翻译标签名称
      final translatedKey = ExifTranslator.translate(key);

      // 特殊处理某些值
      String formattedValue = ExifTranslator.formatValue(value);

      // 特殊处理GPS坐标
      if (key == 'GPS GPSLatitude' || key == 'GPS GPSLongitude') {
        final gpsKey = key == 'GPS GPSLatitude'
            ? 'GPS GPSLatitude'
            : 'GPS GPSLongitude';
        final refKey = key == 'GPS GPSLatitude'
            ? 'GPS GPSLatitudeRef'
            : 'GPS GPSLongitudeRef';

        final coordinates = data[gpsKey];
        final ref = data[refKey]?.toString();

        if (coordinates is List && ref != null) {
          final formatted = ExifTranslator.formatGpsCoordinate(
            coordinates,
            ref,
          );
          if (formatted != null) {
            formattedValue = formatted;
          }
        }
      }

      // 特殊处理日期时间
      if (key.contains('DateTime')) {
        final formatted = ExifTranslator.formatDateTime(value);
        if (formatted != null) {
          formattedValue = formatted;
        }
      }

      // 特殊处理曝光时间
      if (key == 'EXIF ExposureTime') {
        formattedValue = _formatExposureTime(value);
      }

      // 特殊处理光圈值
      if (key == 'EXIF FNumber') {
        formattedValue = _formatFNumber(value);
      }

      // 特殊处理焦距
      if (key == 'EXIF FocalLength') {
        formattedValue = _formatFocalLength(value);
      }

      // 特殊处理ISO
      if (key == 'EXIF ISOSpeedRatings' || key == 'EXIF ISO') {
        formattedValue = 'ISO $value';
      }

      translated[translatedKey] = formattedValue;
    }

    return translated;
  }

  @visibleForTesting
  static Map<String, String> translateAndFormatExifDataForTesting(
    Map<String, dynamic> data,
  ) {
    return _translateAndFormatExifData(data);
  }

  /// 格式化曝光时间
  static String _formatExposureTime(dynamic value) {
    if (value == null) return '未知';

    try {
      final strValue = value.toString();

      // 处理分数格式
      if (strValue.contains('/')) {
        final parts = strValue.split('/');
        if (parts.length == 2) {
          final numerator = double.tryParse(parts[0]) ?? 0;
          final denominator = double.tryParse(parts[1]) ?? 1;
          final result = numerator / denominator;

          if (result < 1) {
            return '1/${(1 / result).round()}秒';
          } else {
            return '${result.toStringAsFixed(2)}秒';
          }
        }
      }

      // 处理小数格式
      final exposureTime = double.tryParse(strValue) ?? 0;
      if (exposureTime < 1) {
        return '1/${(1 / exposureTime).round()}秒';
      } else {
        return '${exposureTime.toStringAsFixed(2)}秒';
      }
    } catch (e) {
      return value.toString();
    }
  }

  /// 格式化光圈值
  static String _formatFNumber(dynamic value) {
    if (value == null) return '未知';

    try {
      final strValue = value.toString();

      // 处理分数格式
      if (strValue.contains('/')) {
        final parts = strValue.split('/');
        if (parts.length == 2) {
          final numerator = double.tryParse(parts[0]) ?? 0;
          final denominator = double.tryParse(parts[1]) ?? 1;
          final result = numerator / denominator;
          return 'f/${result.toStringAsFixed(1)}';
        }
      }

      // 处理小数格式
      final fNumber = double.tryParse(strValue) ?? 0;
      return 'f/${fNumber.toStringAsFixed(1)}';
    } catch (e) {
      return value.toString();
    }
  }

  /// 格式化焦距
  static String _formatFocalLength(dynamic value) {
    if (value == null) return '未知';

    try {
      final strValue = value.toString();

      // 处理分数格式
      if (strValue.contains('/')) {
        final parts = strValue.split('/');
        if (parts.length == 2) {
          final numerator = double.tryParse(parts[0]) ?? 0;
          final denominator = double.tryParse(parts[1]) ?? 1;
          final result = numerator / denominator;
          return '${result.toStringAsFixed(1)}mm';
        }
      }

      // 处理小数格式
      final focalLength = double.tryParse(strValue) ?? 0;
      return '${focalLength.toStringAsFixed(1)}mm';
    } catch (e) {
      return value.toString();
    }
  }

  /// 检查文件是否为支持的图片格式
  static bool isSupportedImage(String filePath) {
    final extension = filePath.toLowerCase().split('.').last;
    return [
      'jpg',
      'jpeg',
      'png',
      'heic',
      'heif',
      'tiff',
      'tif',
      'webp',
      'arw',
      'raw',
      'dng',
      'crw',
      'cr2',
      'cr3',
      'nrw',
      'nef',
      'raf',
      'orf',
      'rw2',
      'pef',
      'ptx',
      'srf',
      'sr2',
      'srw',
      'gpr',
      '3fr',
      'fff',
      'dcr',
      'kdc',
      'mrw',
      'mos',
      'x3f',
    ].contains(extension);
  }

  /// 获取图片基本信息
  static Future<Map<String, String>> getImageInfo(String filePath) async {
    try {
      final file = File(filePath);
      final stat = await file.stat();

      return {
        '文件大小': _formatFileSize(stat.size),
        '文件类型': filePath.split('.').last.toUpperCase(),
        '修改时间': stat.modified.toString().substring(0, 19),
      };
    } catch (e) {
      return {};
    }
  }

  /// 格式化文件大小
  static String _formatFileSize(int bytes) {
    if (bytes < 1024) {
      return '$bytes B';
    }
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}

enum _JpegScanState {
  search,
  prefix,
  marker,
  lengthHigh,
  lengthLow,
  payload,
  scan,
}

class _EmbeddedJpegScanner {
  static const _maxBytes = 32 * 1024 * 1024;

  _JpegScanState _state = _JpegScanState.search;
  BytesBuilder? _candidate;
  bool _previousWasPrefix = false;
  bool _inScan = false;
  bool _hasScan = false;
  int _segmentMarker = 0;
  int _remaining = 0;

  Uint8List? addByte(int byte) {
    final followsPrefix = _previousWasPrefix;
    _previousWasPrefix = byte == 0xff;
    final candidate = _candidate;
    if (candidate != null && candidate.length == _maxBytes) _reset();
    _candidate?.addByte(byte);

    switch (_state) {
      case _JpegScanState.search:
        if (followsPrefix && byte == 0xd8) _start();
      case _JpegScanState.prefix:
        if (byte == 0xff) {
          _state = _JpegScanState.marker;
        } else if (followsPrefix && byte == 0xd8) {
          _start();
        } else {
          _reset();
        }
      case _JpegScanState.marker:
        if (byte == 0xff) break;
        if (byte == 0xd8) {
          _start();
        } else if (byte == 0xd9) {
          final bytes = _hasScan ? _candidate!.takeBytes() : null;
          _reset();
          return bytes;
        } else if (_inScan && (byte == 0 || (byte >= 0xd0 && byte <= 0xd7))) {
          _state = _JpegScanState.scan;
        } else if (byte >= 0xc0 &&
            byte < 0xff &&
            (byte < 0xd0 || byte > 0xd9)) {
          _segmentMarker = byte;
          _state = _JpegScanState.lengthHigh;
        } else {
          _reset();
        }
      case _JpegScanState.lengthHigh:
        _remaining = byte << 8;
        _state = _JpegScanState.lengthLow;
      case _JpegScanState.lengthLow:
        _remaining += byte - 2;
        if (_remaining < 0) {
          _reset();
        } else if (_remaining == 0) {
          _endSegment();
        } else {
          _state = _JpegScanState.payload;
        }
      case _JpegScanState.payload:
        if (--_remaining == 0) _endSegment();
      case _JpegScanState.scan:
        if (byte == 0xff) _state = _JpegScanState.marker;
    }
    return null;
  }

  void _start() {
    _reset();
    _candidate = BytesBuilder()..add(const [0xff, 0xd8]);
    _state = _JpegScanState.prefix;
  }

  void _reset() {
    _candidate = null;
    _state = _JpegScanState.search;
    _inScan = false;
    _hasScan = false;
  }

  void _endSegment() {
    _inScan = _segmentMarker == 0xda || (_inScan && _segmentMarker == 0xdc);
    if (_inScan) _hasScan = true;
    _state = _inScan ? _JpegScanState.scan : _JpegScanState.prefix;
  }
}
