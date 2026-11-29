import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:oldsun_camera_toolbox/src/features/local_picker/local_picker_provider.dart';
import 'package:oldsun_camera_toolbox/src/features/local_picker/local_picker_screen.dart';
import 'package:path/path.dart' as path;
import 'package:provider/provider.dart';

void main() {
  testWidgets('small wheel steps load the original after cumulative zoom', (
    tester,
  ) async {
    final sandbox = Directory.systemTemp.createTempSync('toolbox_zoom_');
    addTearDown(() => sandbox.deleteSync(recursive: true));
    final photo = File(path.join(sandbox.path, 'photo.jpg'))
      ..writeAsBytesSync(image.encodeJpg(image.Image(width: 48, height: 32)));
    final provider = LocalPickerProvider(
      cacheDirectoryProvider: () async => sandbox,
    );
    addTearDown(provider.dispose);
    await tester.runAsync(() => provider.loadDirectory(sandbox.path));
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: provider,
        child: const MaterialApp(home: Scaffold(body: ImageViewerDialog())),
      ),
    );
    await tester.pump();

    final viewer = find.byType(InteractiveViewer);
    final viewerImage = find.descendant(
      of: viewer,
      matching: find.byType(Image),
    );
    expect(tester.widget<Image>(viewerImage).image, isA<ResizeImage>());
    final center = tester.getCenter(viewer);
    for (var step = 0; step < 6; step++) {
      await tester.sendEventToBinding(
        PointerScrollEvent(position: center, scrollDelta: const Offset(0, -20)),
      );
      await tester.pump();
    }

    expect(tester.widget<Image>(viewerImage).image, FileImage(photo));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
