import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:path/path.dart' as path;

import 'package:oldsun_camera_toolbox/src/features/photo_watermark/photo_watermark_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'renders a smaller preview and publishes the full-resolution JPEG',
    () async {
      final sandbox = await Directory.systemTemp.createTemp(
        'watermark_export_',
      );
      addTearDown(() => sandbox.delete(recursive: true));
      final output = await Directory(path.join(sandbox.path, 'out')).create();
      final photo = await File(
        path.join(sandbox.path, 'photo.jpg'),
      ).writeAsBytes(image.encodeJpg(image.Image(width: 1800, height: 240)));
      final provider = PhotoWatermarkProvider();
      addTearDown(provider.dispose);
      await provider.setOutputDirectory(output.path);

      await provider.loadImage(photo);
      expect(provider.previewErrorMessage, isNull);
      expect(provider.currentImage!.originalWidth, 1800);
      final previewWidth = provider.previewImage!.width;
      expect(previewWidth, lessThan(1800));

      await provider.saveCurrentImage();
      expect(provider.saveErrorMessage, isNull);
      final saved =
          await output.list().where((entity) => entity is File).first as File;
      final decoded = image.JpegDecoder().startDecode(
        await saved.readAsBytes(),
      );
      expect(decoded!.width, greaterThan(previewWidth));
      expect(decoded.width, greaterThanOrEqualTo(1800));
    },
    skip: Platform.isAndroid || Platform.isIOS,
  );

  test(
    'reports a batch finished only after output is saved',
    () async {
      final sandbox = await Directory.systemTemp.createTemp('watermark_batch_');
      addTearDown(() => sandbox.delete(recursive: true));
      final output = await Directory(path.join(sandbox.path, 'out')).create();
      final source = await File(
        path.join(sandbox.path, 'photo.jpg'),
      ).writeAsBytes(image.encodeJpg(image.Image(width: 320, height: 240)));
      final damaged = await File(
        path.join(sandbox.path, 'damaged.jpg'),
      ).writeAsString('invalid JPG');
      final provider = PhotoWatermarkProvider();
      addTearDown(provider.dispose);
      await provider.setOutputDirectory(output.path);
      await provider.addBatchFiles([source, damaged]);
      expect(provider.batchTasks.map((task) => task.outputPath), [null, null]);
      await provider.startBatchProcessing();

      expect(provider.batchStatus, ProcessingStatus.completed);
      expect(provider.completedCount, 1);
      expect(provider.failedCount, 1);
      expect(provider.batchTasks.last.outputPath, isNull);
      expect(provider.overallProgress, 1);
      final originalOutput = provider.batchTasks.first.outputPath!;
      expect(await File(originalOutput).length(), greaterThan(0));

      await source.copy(damaged.path);
      await provider.retryFailed();
      expect(provider.completedCount, 2);
      expect(provider.batchTasks.first.outputPath, originalOutput);
      expect(await output.list().length, 2);
    },
    skip: Platform.isAndroid || Platform.isIOS,
  );
}
