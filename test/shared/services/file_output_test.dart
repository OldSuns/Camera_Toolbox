import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oldsun_camera_toolbox/src/shared/services/file_output.dart';
import 'package:path/path.dart' as path;

void main() {
  test('keeps the write error if removing staging also fails', () async {
    final sandbox = await Directory.systemTemp.createTemp('toolbox_output_');
    addTearDown(() => sandbox.delete(recursive: true));
    final failure = StateError('output failed');

    await expectLater(
      withStagedOutput(path.join(sandbox.path, 'photo.jpg'), (
        staged,
        destination,
      ) async {
        await File(path.join(staged.parent.path, 'unexpected')).create();
        throw failure;
      }),
      throwsA(same(failure)),
    );
  });
}
