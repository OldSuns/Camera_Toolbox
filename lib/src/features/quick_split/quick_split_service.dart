import 'dart:io';
import 'dart:async';
import 'package:path/path.dart' as path;
import '../../shared/services/file_output.dart';
import '../../shared/utils/conflict_action.dart';
import 'quick_split_exception.dart';

/// 快速分片服务 - 处理JPG-RAW文件匹配和拷贝
class QuickSplitService {
  QuickSplitService({Duration perChunkDelay = Duration.zero})
    : _perChunkDelay = perChunkDelay;

  final List<String> supportedRawFormats = [
    '.raw', '.crw', // Canon
    '.cr2', '.cr3', // Canon
    '.nef', '.nrw', // Nikon
    '.arw', '.srf', '.sr2', // Sony
    '.dng', // Adobe
    '.raf', // Fujifilm
    '.orf', // Olympus
    '.rw2', // Panasonic
    '.pef', '.ptx', // Pentax
    '.kdc', // Kodak
  ];

  bool _isCancelled = false;
  final Duration _perChunkDelay;
  bool get isCancelled => _isCancelled;

  /// 处理文件匹配和拷贝
  Future<QuickSplitResult> processFiles({
    required String imageDirectory,
    required String rawDirectory,
    required String outputDirectory,
    required Function(int processed, int total) onProgress,
    ConflictAction conflictAction = ConflictAction.rename,
  }) async {
    _isCancelled = false;

    // 扫描图片文件
    final imageFiles = await _scanImageFiles(imageDirectory);
    if (imageFiles.isEmpty) {
      throw NoImageFilesFoundException(imageDirectory);
    }

    // 匹配RAW文件
    final matches = await _matchRawFiles(imageFiles, rawDirectory);
    if (matches.isEmpty) {
      throw NoMatchingRawFilesException();
    }

    // 创建输出目录并预加载现有文件名
    final outputDir = Directory(outputDirectory);
    try {
      if (!await outputDir.exists()) {
        await outputDir.create(recursive: true);
      }
    } catch (e) {
      throw OutputDirectoryCreationException(outputDirectory);
    }

    // 处理文件拷贝
    int processed = 0;
    int copiedCount = 0;
    int skippedCount = 0;
    int renamedCount = 0;
    final copiedSources = <String>{};

    for (final match in matches) {
      if (_isCancelled) {
        throw QuickSplitCancelledException();
      }

      final fileName = path.basename(match.rawPath);
      final destPath = path.join(outputDirectory, fileName);

      final finalDestPath = copiedSources.contains(match.rawPath)
          ? null
          : await _handleFileConflict(destPath, conflictAction);
      if (finalDestPath != null &&
          !await isSameFile(match.rawPath, finalDestPath)) {
        await _copyFile(match.rawPath, finalDestPath, conflictAction);
        copiedCount++;
        copiedSources.add(match.rawPath);
        if (path.basename(finalDestPath) != fileName) renamedCount++;
      } else {
        skippedCount++;
      }

      processed++;
      onProgress(processed, matches.length);
    }

    if (_isCancelled) {
      throw QuickSplitCancelledException();
    }

    return QuickSplitResult(
      matchedCount: matches.length,
      copiedCount: copiedCount,
      skippedCount: skippedCount,
      renamedCount: renamedCount,
    );
  }

  /// 取消处理
  void cancel() {
    _isCancelled = true;
  }

  /// 扫描图片文件
  Future<List<String>> _scanImageFiles(String directory) async {
    final dir = Directory(directory);
    if (!await dir.exists()) {
      throw DirectoryNotFoundException(directory);
    }

    final files = <String>[];
    final supportedExtensions = ['.jpg', '.jpeg', '.heif', '.heic'];
    // 修复：改为非递归扫描，只扫描指定目录
    await for (final entity in dir.list(recursive: false)) {
      if (entity is File) {
        final extension = path.extension(entity.path).toLowerCase();
        if (supportedExtensions.contains(extension)) {
          files.add(entity.path);
        }
      }
    }

    return files;
  }

  /// 匹配RAW文件
  Future<List<RawMatch>> _matchRawFiles(
    List<String> imageFiles,
    String rawDirectory,
  ) async {
    final matches = <RawMatch>[];
    final rawDir = Directory(rawDirectory);

    if (!await rawDir.exists()) {
      throw DirectoryNotFoundException(rawDirectory);
    }

    // 优化: 使用Set进行O(1)复杂度的查找
    final rawFileMap = <String, String>{};
    try {
      // 修复：改为非递归扫描，只扫描rawDirectory指定的目录
      await for (final entity in rawDir.list(recursive: false)) {
        if (entity is File) {
          final extension = path.extension(entity.path).toLowerCase();
          if (supportedRawFormats.contains(extension)) {
            final rawName = path
                .basenameWithoutExtension(entity.path)
                .toLowerCase();
            final currentPath = rawFileMap[rawName];
            if (currentPath == null) {
              rawFileMap[rawName] = entity.path;
              continue;
            }

            final currentPriority = _rawPriorityForExtension(
              path.extension(currentPath).toLowerCase(),
            );
            final nextPriority = _rawPriorityForExtension(extension);
            if (nextPriority < currentPriority) {
              rawFileMap[rawName] = entity.path;
            }
          }
        }
      }
    } catch (e) {
      // 捕获列出文件时的潜在错误
      throw DirectoryNotFoundException(rawDirectory);
    }

    if (rawFileMap.isEmpty) {
      throw NoRawFilesFoundException(rawDirectory);
    }

    final rawFileNames = rawFileMap.keys.toSet();

    // 匹配文件 - O(N)
    for (final imageFile in imageFiles) {
      final imageName = path.basenameWithoutExtension(imageFile).toLowerCase();
      if (rawFileNames.contains(imageName)) {
        final rawPath = rawFileMap[imageName]!;
        matches.add(RawMatch(imagePath: imageFile, rawPath: rawPath));
      }
    }

    return matches;
  }

  /// 处理文件冲突
  Future<String?> _handleFileConflict(
    String destPath,
    ConflictAction action,
  ) async {
    if (!await outputExists(destPath)) {
      return destPath;
    }

    switch (action) {
      case ConflictAction.overwrite:
        return destPath;

      case ConflictAction.skip:
        return null;

      case ConflictAction.rename:
        final dir = path.dirname(destPath);
        final name = path.basenameWithoutExtension(destPath);
        final ext = path.extension(destPath);

        int counter = 1;
        String newFileName;
        do {
          newFileName = '${name}_$counter$ext';
          counter++;
        } while (await outputExists(path.join(dir, newFileName)));

        return path.join(dir, newFileName);
    }
  }

  /// 带进度拷贝文件
  Future<void> _copyFile(
    String sourcePath,
    String destPath,
    ConflictAction action,
  ) async {
    final sourceFile = File(sourcePath);

    // 验证源文件存在
    final sourceExists = await sourceFile.exists();
    if (!sourceExists) {
      throw SourceFileNotFoundException(sourcePath);
    }

    final sourceSize = await sourceFile.length();

    try {
      await withStagedOutput(destPath, (staged, destination) async {
        final writer = await staged.open(mode: FileMode.write);
        try {
          await for (final chunk in sourceFile.openRead()) {
            if (_isCancelled) throw QuickSplitCancelledException();
            await writer.writeFrom(chunk);
            if (_perChunkDelay > Duration.zero) {
              await Future.delayed(_perChunkDelay);
            }
          }
          await writer.flush();
        } finally {
          await writer.close();
        }
        if (await staged.length() != sourceSize) {
          throw FileCopyException(sourcePath, destPath, '文件大小不匹配');
        }
        if (_isCancelled) throw QuickSplitCancelledException();
        await moveFile(
          staged.path,
          destination.path,
          overwrite: action == ConflictAction.overwrite,
        );
      });
    } on PathNotFoundException catch (e) {
      // 专门处理PathNotFoundException
      if (e.path == sourcePath) {
        throw SourceFileNotFoundException(sourcePath);
      } else {
        throw FileCopyException(sourcePath, destPath, '路径不存在: ${e.path}');
      }
    } on FileSystemException catch (e) {
      // 处理文件系统异常
      throw FileCopyException(sourcePath, destPath, '文件系统错误: ${e.message}');
    } on QuickSplitCancelledException {
      rethrow;
    } catch (e) {
      // 处理其他异常
      throw FileCopyException(sourcePath, destPath, '未知错误: $e');
    }
  }

  int _rawPriorityForExtension(String extension) {
    final index = supportedRawFormats.indexOf(extension);
    return index == -1 ? supportedRawFormats.length : index;
  }
}

/// 文件匹配结果
class RawMatch {
  final String imagePath;
  final String rawPath;

  RawMatch({required this.imagePath, required this.rawPath});
}

class QuickSplitResult {
  final int matchedCount;
  final int copiedCount;
  final int skippedCount;
  final int renamedCount;

  const QuickSplitResult({
    required this.matchedCount,
    required this.copiedCount,
    required this.skippedCount,
    required this.renamedCount,
  });
}
