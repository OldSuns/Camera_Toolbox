import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as path;
import 'package:image/image.dart' as img;
import '../../shared/services/file_output.dart';
import 'models/watermark_config.dart';
import 'models/image_container.dart';
import 'services/watermark_processor.dart';

Uint8List _encodeWatermark((TransferableTypedData, int, int, int) request) {
  final (pixels, width, height, quality) = request;
  return img.encodeJpg(
    img.Image.fromBytes(
      width: width,
      height: height,
      bytes: pixels.materialize(),
      numChannels: 4,
    ),
    quality: quality,
  );
}

/// 处理状态
enum ProcessingStatus { idle, processing, completed, error }

/// 批处理任务
class BatchProcessTask {
  final File file;
  String? outputPath;
  ProcessingStatus status;
  String? errorMessage;
  double progress;

  BatchProcessTask({
    required this.file,
    this.outputPath,
    this.status = ProcessingStatus.idle,
    this.errorMessage,
    this.progress = 0.0,
  });
}

/// 照片水印Provider
class PhotoWatermarkProvider extends ChangeNotifier {
  // 配置
  WatermarkConfig _config = WatermarkConfig();
  WatermarkConfig get config => _config;

  // 当前处理的图像
  ImageContainer? _currentImage;
  ImageContainer? get currentImage => _currentImage;

  // 预览图像
  ui.Image? _previewImage;
  ui.Image? get previewImage {
    // 检查图像是否仍然有效
    if (_previewImage != null) {
      try {
        // 尝试访问图像属性以检查是否有效
        final width = _previewImage!.width;
        final height = _previewImage!.height;
        if (width <= 0 || height <= 0) {
          return null;
        }
      } catch (e) {
        // 图像已释放或无效
        _previewImage = null;
        return null;
      }
    }
    return _previewImage;
  }

  // 是否需要生成预览
  bool _needsPreviewGeneration = false;
  bool get needsPreviewGeneration => _needsPreviewGeneration;

  // 批处理任务列表
  final List<BatchProcessTask> _batchTasks = [];
  List<BatchProcessTask> get batchTasks => _batchTasks;

  ProcessingStatus _previewStatus = ProcessingStatus.idle;
  ProcessingStatus get previewStatus => _previewStatus;

  String? _previewErrorMessage;
  String? get previewErrorMessage => _previewErrorMessage;

  ProcessingStatus _saveStatus = ProcessingStatus.idle;
  ProcessingStatus get saveStatus => _saveStatus;

  String? _saveErrorMessage;
  String? get saveErrorMessage => _saveErrorMessage;

  ProcessingStatus _batchStatus = ProcessingStatus.idle;
  ProcessingStatus get batchStatus => _batchStatus;

  String? _batchErrorMessage;
  String? get batchErrorMessage => _batchErrorMessage;

  // 总体进度
  double _overallProgress = 0.0;
  double get overallProgress => _overallProgress;

  // 输出目录
  Directory? _outputDirectory;
  Directory? get outputDirectory => _outputDirectory;

  bool get isPreviewBusy => _previewStatus == ProcessingStatus.processing;
  bool get isSavingCurrentImage => _saveStatus == ProcessingStatus.processing;
  bool get isBatchProcessing => _batchStatus == ProcessingStatus.processing;
  bool get isBatchCancelling => isBatchProcessing && _batchProcessingCancelled;
  bool get hasSavedCurrentImage => _saveStatus == ProcessingStatus.completed;
  bool get isProcessing =>
      isPreviewBusy || isSavingCurrentImage || isBatchProcessing;

  // 已完成数量
  int get completedCount =>
      _batchTasks.where((t) => t.status == ProcessingStatus.completed).length;

  int get failedCount =>
      _batchTasks.where((t) => t.status == ProcessingStatus.error).length;

  // 总任务数
  int get totalCount => _batchTasks.length;

  // 批处理取消标志
  bool _batchProcessingCancelled = false;
  bool _disposed = false;
  int _previewGeneration = 0;
  WatermarkConfig? _renderedConfig;
  Map<WatermarkElementType, String> _renderedTexts = {};

  bool get _usesGalleryOutput => Platform.isAndroid || Platform.isIOS;
  bool get _usesDirectoryOutput =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  /// 更新配置
  void updateConfig(WatermarkConfig newConfig) {
    _config = newConfig;
    _needsPreviewGeneration = true;
    notifyListeners();
  }

  /// 更新元素配置
  void updateElement(String position, ElementConfig element) {
    WatermarkConfig newConfig;

    switch (position) {
      case 'leftTop':
        newConfig = _config.copyWith(leftTop: element);
        break;
      case 'leftBottom':
        newConfig = _config.copyWith(leftBottom: element);
        break;
      case 'rightTop':
        newConfig = _config.copyWith(rightTop: element);
        break;
      case 'rightBottom':
        newConfig = _config.copyWith(rightBottom: element);
        break;
      default:
        return;
    }

    updateConfig(newConfig);
  }

  /// 切换Logo启用状态
  void toggleLogo() {
    updateConfig(_config.copyWith(logoEnabled: !_config.logoEnabled));
  }

  /// 设置Logo位置
  void setLogoPosition(LogoPosition position) {
    updateConfig(_config.copyWith(logoPosition: position));
  }

  /// 切换白边
  void toggleWhiteMargin() {
    updateConfig(
      _config.copyWith(whiteMarginEnabled: !_config.whiteMarginEnabled),
    );
  }

  /// 更新白边宽度
  void updateWhiteMarginWidth(double width) {
    updateConfig(_config.copyWith(whiteMarginWidth: width));
  }

  /// 更新背景模糊边框大小
  void updateBackgroundBlurPaddingPercent(double percent) {
    final newSettings = Map<String, dynamic>.from(_config.extraSettings);
    newSettings['backgroundBlurPaddingPercent'] = percent;
    updateConfig(_config.copyWith(extraSettings: newSettings));
  }

  /// 切换阴影
  void toggleShadow() {
    updateConfig(_config.copyWith(shadowEnabled: !_config.shadowEnabled));
  }

  /// 切换等效焦距
  void toggleEquivalentFocalLength() {
    updateConfig(
      _config.copyWith(
        useEquivalentFocalLength: !_config.useEquivalentFocalLength,
      ),
    );
  }

  /// 更新输出质量
  void updateOutputQuality(int quality) {
    updateConfig(_config.copyWith(outputQuality: quality.clamp(1, 100)));
  }

  /// 更新自定义文本
  void updateCustomText(WatermarkElementType type, String text) {
    if (_currentImage != null) {
      _currentImage!.customTexts[type] = text;
      _needsPreviewGeneration = true;
      notifyListeners();
    }
  }

  /// 加载单个图像
  Future<void> loadImage(File file) async {
    if (isProcessing) return;
    try {
      _previewStatus = ProcessingStatus.processing;
      _previewErrorMessage = null;
      _saveStatus = ProcessingStatus.idle;
      _saveErrorMessage = null;
      notifyListeners();

      // 释放之前的资源
      final oldImage = _currentImage;
      final oldPreview = _previewImage;

      _currentImage = null;
      _previewImage = null;

      // 延迟释放旧资源
      if (oldImage != null) {
        Future.microtask(() => oldImage.dispose());
      }
      if (oldPreview != null) {
        Future.microtask(() => oldPreview.dispose());
      }

      // 加载新图像
      final generation = ++_previewGeneration;
      final loaded = await ImageContainer.fromFile(file, maxDimension: 1600);
      if (_disposed || generation != _previewGeneration) {
        loaded.dispose();
        return;
      }
      _currentImage = loaded;
      _currentImage!.useEquivalentFocalLength =
          _config.useEquivalentFocalLength;

      // 自动生成预览
      await _generatePreviewInMainThread();
    } catch (e) {
      if (_disposed) return;
      _previewStatus = ProcessingStatus.error;
      _previewErrorMessage = '加载图像失败: $e';
      notifyListeners();
    }
  }

  /// 手动生成预览 - 在主线程中异步处理
  Future<void> generatePreviewManually() async {
    if (_currentImage == null || isProcessing) return;

    if (isPreviewBusy) return;
    _previewStatus = ProcessingStatus.processing;
    _previewErrorMessage = null;
    notifyListeners();
    await _generatePreviewInMainThread();
  }

  /// 在主线程中生成预览
  Future<void> _generatePreviewInMainThread() async {
    final source = _currentImage;
    if (source == null) return;
    final config = _config;
    final generation = _previewGeneration;
    final rendering =
        ImageContainer(
            sourceFile: source.sourceFile,
            originalImage: source.originalImage.clone(),
            exifData: source.exifData,
            width: source.originalWidth,
            height: source.originalHeight,
          )
          ..useEquivalentFocalLength = config.useEquivalentFocalLength
          ..customTexts = Map.of(source.customTexts);
    try {
      debugPrint('主线程: 开始生成预览');

      // 创建水印处理器
      final processor = WatermarkProcessorFactory.create(config);

      // 处理图像
      final processedImage = await processor.process(rendering);
      if (_disposed || generation != _previewGeneration) {
        processedImage.dispose();
        return;
      }

      debugPrint(
        '主线程: 水印处理完成，尺寸: ${processedImage.width}x${processedImage.height}',
      );

      // 释放旧的预览图像
      final oldPreviewImage = _previewImage;
      _previewImage = processedImage;
      _renderedConfig = config;
      _renderedTexts = rendering.customTexts;

      if (oldPreviewImage != null) {
        Future.microtask(() => oldPreviewImage.dispose());
      }

      _previewStatus = ProcessingStatus.idle;
      _needsPreviewGeneration =
          !identical(_config, config) ||
          !mapEquals(source.customTexts, rendering.customTexts);
      _previewErrorMessage = null;
      debugPrint('主线程: 预览图像更新完成');
      notifyListeners();
    } catch (e) {
      if (_disposed || generation != _previewGeneration) return;
      debugPrint('主线程: 预览生成失败: $e');
      _previewStatus = ProcessingStatus.error;
      _previewErrorMessage = '生成预览失败: $e';
      notifyListeners();
    } finally {
      rendering.dispose();
    }
  }

  /// 保存当前图像
  Future<bool> _requestStoragePermission() async {
    return !_usesGalleryOutput ||
        await Gal.hasAccess() ||
        await Gal.requestAccess();
  }

  /// Saves the given JPG bytes to the appropriate location based on the platform.
  Future<String> _saveJpgBytes(Uint8List jpgBytes, String fileName) async {
    if (_usesGalleryOutput) {
      await Gal.putImageBytes(jpgBytes, name: fileName);
      return fileName;
    } else {
      await _ensureOutputDirectory();
      return publishUniqueBytes(
        path.join(_outputDirectory!.path, fileName),
        jpgBytes,
      );
    }
  }

  Future<void> saveCurrentImage() async {
    final source = _currentImage?.sourceFile;
    final renderedConfig = _renderedConfig;
    if (source == null ||
        _previewImage == null ||
        renderedConfig == null ||
        isProcessing) {
      return;
    }
    final config = renderedConfig.copyWith(
      outputQuality: _config.outputQuality,
    );

    try {
      _saveStatus = ProcessingStatus.processing;
      _saveErrorMessage = null;
      notifyListeners();

      final hasPermission = await _requestStoragePermission();
      if (!hasPermission) {
        throw Exception('存储权限被拒绝');
      }

      if (_disposed) return;
      final jpgBytes = await _renderJpeg(source, config, texts: _renderedTexts);
      if (_disposed) return;

      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final fileName =
          '${path.basenameWithoutExtension(source.path)}_watermark_$timestamp.jpg';

      await _saveJpgBytes(jpgBytes, fileName);
      if (_disposed) return;
      _saveStatus = ProcessingStatus.completed;
      notifyListeners();
    } catch (e) {
      if (_disposed) return;
      _saveStatus = ProcessingStatus.error;
      _saveErrorMessage = '保存图像失败: $e';
      notifyListeners();
    }
  }

  /// 添加批处理文件
  Future<void> addBatchFiles(List<File> files) async {
    if (isBatchProcessing) return;
    debugPrint('addBatchFiles 被调用，文件数量: ${files.length}');
    int addedCount = 0;
    for (final file in files) {
      if (_disposed || isBatchProcessing) return;
      debugPrint('处理文件: ${file.path}');

      if (!await file.exists()) {
        debugPrint('文件不存在: ${file.path}');
        continue;
      }
      if (_batchTasks.any((t) => t.file.path == file.path)) {
        debugPrint('文件已存在于列表中: ${file.path}');
        continue;
      }

      _batchTasks.add(BatchProcessTask(file: file));
      addedCount++;
      debugPrint('成功添加文件到批处理列表: ${file.path}');
    }

    debugPrint('总共添加了 $addedCount 个文件到批处理列表');

    notifyListeners();
  }

  /// 移除批处理任务
  void removeBatchTask(int index) {
    if (isBatchProcessing) return;
    if (index >= 0 && index < _batchTasks.length) {
      _batchTasks.removeAt(index);
      _overallProgress = _batchTasks.isEmpty
          ? 0
          : (completedCount + failedCount) / _batchTasks.length;
      notifyListeners();
    }
  }

  /// 清空批处理任务
  void clearBatchTasks() {
    if (isBatchProcessing) {
      return;
    }
    _batchTasks.clear();
    _overallProgress = 0.0;
    _batchStatus = ProcessingStatus.idle;
    _batchErrorMessage = null;
    notifyListeners();
  }

  /// 开始批处理 - 使用定时器分批处理避免阻塞UI
  /// 开始批处理 - 使用多Isolate并行处理
  Future<void> retryFailed() => startBatchProcessing(onlyFailed: true);

  Future<void> startBatchProcessing({bool onlyFailed = false}) async {
    if (_batchTasks.isEmpty || isProcessing) return;
    final tasks = _batchTasks
        .where((task) => !onlyFailed || task.status == ProcessingStatus.error)
        .toList();
    if (tasks.isEmpty) return;

    _batchStatus = ProcessingStatus.processing;
    _batchErrorMessage = null;
    _overallProgress = 0.0;
    _batchProcessingCancelled = false;
    notifyListeners();

    final config = _config;
    var finished = 0;
    try {
      if (!await _requestStoragePermission()) {
        throw StateError('存储权限被拒绝');
      }
      if (_usesDirectoryOutput) await _ensureOutputDirectory();
      if (_batchProcessingCancelled) return;
      for (final task in tasks) {
        task.status = ProcessingStatus.idle;
        task.progress = 0;
        task.errorMessage = null;
        task.outputPath = null;
      }
      for (final task in tasks) {
        if (_batchProcessingCancelled) break;
        task.status = ProcessingStatus.processing;
        notifyListeners();
        try {
          final bytes = await _renderJpeg(task.file, config);
          if (_batchProcessingCancelled) {
            task.status = ProcessingStatus.idle;
            break;
          }
          final name =
              '${path.basenameWithoutExtension(task.file.path)}_watermark.jpg';
          task.outputPath = await _saveJpgBytes(bytes, name);
          task.status = ProcessingStatus.completed;
          task.progress = 1;
        } catch (error) {
          task.status = ProcessingStatus.error;
          task.errorMessage = error.toString();
        }
        _overallProgress = ++finished / tasks.length;
        if (!_disposed) notifyListeners();
      }
      _batchStatus = _batchProcessingCancelled
          ? ProcessingStatus.idle
          : ProcessingStatus.completed;
    } catch (error) {
      _batchStatus = ProcessingStatus.error;
      _batchErrorMessage = error.toString();
    } finally {
      if (!_disposed) {
        if (_batchProcessingCancelled) _batchStatus = ProcessingStatus.idle;
        notifyListeners();
      }
    }
  }

  /// 取消批处理
  void cancelBatchProcessing() {
    if (!isBatchProcessing || _batchProcessingCancelled) return;
    _batchProcessingCancelled = true;
    notifyListeners();
  }

  /// 将UI图像转换为JPG字节数据
  Future<Uint8List> _renderJpeg(
    File file,
    WatermarkConfig config, {
    Map<WatermarkElementType, String> texts = const {},
  }) async {
    final container = await ImageContainer.fromFile(file);
    final (pixels, width, height) = await _preparePixels(
      container,
      config,
      texts,
    );
    return compute(_encodeWatermark, (
      pixels,
      width,
      height,
      config.outputQuality,
    ));
  }

  Future<(TransferableTypedData, int, int)> _preparePixels(
    ImageContainer container,
    WatermarkConfig config,
    Map<WatermarkElementType, String> texts,
  ) async {
    try {
      container.useEquivalentFocalLength = config.useEquivalentFocalLength;
      container.customTexts = Map.of(texts);
      final image = await WatermarkProcessorFactory.create(
        config,
      ).process(container);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        if (data == null) throw StateError('无法生成水印像素数据');
        return (
          TransferableTypedData.fromList([Uint8List.sublistView(data)]),
          image.width,
          image.height,
        );
      } finally {
        image.dispose();
      }
    } finally {
      container.dispose();
    }
  }

  /// 确保输出目录已设置
  Future<void> _ensureOutputDirectory() async {
    if (_outputDirectory == null) {
      Directory? baseDir;
      try {
        // 优先使用“下载”文件夹作为默认输出位置，因为它是一个标准、可靠的用户目录
        if (Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
          baseDir = await getDownloadsDirectory();
        }
      } catch (e) {
        debugPrint('获取下载目录失败: $e');
      }

      // 如果获取下载目录失败（例如在某些特殊系统或移动端），则回退到应用文档目录
      baseDir ??= await getApplicationDocumentsDirectory();

      _outputDirectory = Directory(path.join(baseDir.path, 'watermark_output'));
    }

    // 确保目录存在
    if (!await _outputDirectory!.exists()) {
      await _outputDirectory!.create(recursive: true);
    }
  }

  /// 设置输出目录
  Future<void> setOutputDirectory(String pathString) async {
    if (isProcessing) return;
    _outputDirectory = Directory(pathString);
    if (!await _outputDirectory!.exists()) {
      await _outputDirectory!.create(recursive: true);
    }

    if (!_disposed) notifyListeners();
  }

  /// 打开输出目录或最后保存的文件
  Future<void> openOutputDirectory() async {
    // On mobile, we can't open a directory or a specific file from gallery.
    // This function will only work on desktop.
    if (_usesDirectoryOutput) {
      if (_outputDirectory != null && await _outputDirectory!.exists()) {
        final directoryPath = _outputDirectory!.path;
        if (Platform.isWindows) {
          await Process.run('explorer', [directoryPath]);
        } else if (Platform.isMacOS) {
          await Process.run('open', [directoryPath]);
        } else if (Platform.isLinux) {
          await Process.run('xdg-open', [directoryPath]);
        }
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _batchProcessingCancelled = true;

    // 清理图像资源
    _currentImage?.dispose();
    _previewImage?.dispose();

    super.dispose();
  }

  void releaseTransientResources() {
    if (_disposed || isProcessing) return;
    final oldPreview = _previewImage;
    if (oldPreview == null) return;
    _previewImage = null;
    _renderedConfig = null;
    _renderedTexts = {};
    _needsPreviewGeneration = true;
    Future.microtask(oldPreview.dispose);
    notifyListeners();
  }
}
