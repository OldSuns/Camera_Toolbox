import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:oldsun_camera_toolbox/src/features/rename/rename_engine.dart';
import 'package:oldsun_camera_toolbox/src/features/rename/rename_models.dart';
import 'package:oldsun_camera_toolbox/src/features/rename/replace_rule.dart';

void main() {
  FileDetail createFile(String path) {
    return FileDetail(
      file: File(path),
      size: 1,
      lastModified: DateTime(2024, 1, 1),
    );
  }

  RenamePlanRequest createRequest({
    required List<FileDetail> files,
    required RenameMode mode,
    List<ReplaceRule> replaceRules = const [],
    String exifTemplate = '',
    Map<String, Map<String, String>> exifData = const {},
    ExifMissingPolicy exifMissingPolicy =
        ExifMissingPolicy.keepOriginalNameWarning,
    RenameConflictPolicy conflictPolicy = RenameConflictPolicy.strict,
  }) {
    return RenamePlanRequest(
      files: files,
      mode: mode,
      replaceRules: replaceRules,
      appendPrefix: '',
      appendSuffix: '',
      appendMode: AppendMode.aroundBaseName,
      numberingPrefix: '',
      numberingSuffix: '',
      startNumber: 1,
      numberingType: NumberingType.arabic,
      fixedDigits: 0,
      keepOriginalName: false,
      mergeSameName: false,
      exifTemplate: exifTemplate,
      exifData: exifData,
      pendingExifPaths: const {},
      conflictPolicy: conflictPolicy,
      exifMissingPolicy: exifMissingPolicy,
      isWindowsLike: Platform.isWindows,
    );
  }

  test('skip propagates through a chain of occupied targets', () async {
    final folder = await Directory.systemTemp.createTemp('rename_skip_');
    addTearDown(() => folder.delete(recursive: true));
    final paths = [
      for (final name in ['A', 'AA', 'AAAA']) p.join(folder.path, '$name.jpg'),
    ];
    for (final filePath in paths) {
      await File(filePath).writeAsString(filePath);
    }
    final plan = RenameEngine.buildPlan(
      createRequest(
        files: paths.take(2).map(createFile).toList(),
        mode: RenameMode.replace,
        replaceRules: [ReplaceRule(findText: 'A', replaceText: 'AA')],
        conflictPolicy: RenameConflictPolicy.skipConflicts,
      ),
    );

    expect(plan.items.first.action, RenamePlanAction.skip);
    expect(plan.items.last.action, RenamePlanAction.skip);
    for (final filePath in paths) {
      expect(await File(filePath).readAsString(), filePath);
    }
  });

  test(
    'undo preserves an unrelated file occupying the original name',
    () async {
      final folder = await Directory.systemTemp.createTemp('rename_undo_');
      addTearDown(() => folder.delete(recursive: true));
      final oldPath = p.join(folder.path, 'old.jpg');
      final newPath = p.join(folder.path, 'new.jpg');
      await File(oldPath).writeAsString('original photo');
      final plan = RenameEngine.buildPlan(
        createRequest(
          files: [createFile(oldPath)],
          mode: RenameMode.replace,
          replaceRules: [ReplaceRule(findText: 'old', replaceText: 'new')],
        ),
      );
      final executed = await RenameEngine.executePlan(plan);
      expect(executed.successCount, 1);
      await File(oldPath).writeAsString('unrelated photo');

      final undone = await RenameEngine.undo(executed.renameLog);

      expect(undone.failedCount, 1);
      expect(await File(oldPath).readAsString(), 'unrelated photo');
      expect(await File(newPath).readAsString(), 'original photo');
      expect(await folder.list().length, 2);
    },
  );

  test(
    'failed transaction restores every file in a completed rename cycle',
    () async {
      final folder = await Directory.systemTemp.createTemp('rename_cycle_');
      addTearDown(() => folder.delete(recursive: true));
      final files = [
        for (final name in ['a', 'b', 'c', 'extra'])
          File(p.join(folder.path, '$name.jpg')),
      ];
      for (final file in files) {
        await file.writeAsString(p.basename(file.path));
      }
      final plan = RenameEngine.buildPlan(
        createRequest(
          files: files.map((file) => createFile(file.path)).toList(),
          mode: RenameMode.exif,
          exifTemplate: '[相机型号]',
          exifData: {
            files[0].path: {'相机型号': 'b'},
            files[1].path: {'相机型号': 'c'},
            files[2].path: {'相机型号': 'a'},
            files[3].path: {'相机型号': 'occupied'},
          },
        ),
      );
      expect(plan.canExecute, isTrue);
      final occupied = await File(
        p.join(folder.path, 'occupied.jpg'),
      ).writeAsString('keep');

      final result = await RenameEngine.executePlan(plan);

      expect(result.failedCount, files.length);
      for (final file in files) {
        expect(await file.readAsString(), p.basename(file.path));
      }
      expect(await occupied.readAsString(), 'keep');
      expect(await folder.list().length, 5);
    },
  );

  test('empty replace find text is ignored and reported as warning', () {
    final file = createFile('/photos/IMG_0001.jpg');
    final plan = RenameEngine.buildPlan(
      createRequest(
        files: [file],
        mode: RenameMode.replace,
        replaceRules: [ReplaceRule(findText: '', replaceText: 'trip_')],
      ),
    );

    expect(plan.items.single.targetName, 'IMG_0001.jpg');
    expect(plan.items.single.action, RenamePlanAction.unchanged);
    expect(plan.items.single.issues, isNotEmpty);
    expect(plan.items.single.issues.single.code, 'empty_replace_find_text');
  });

  test('keep original name warning stays unchanged instead of skipped', () {
    final file = createFile('/photos/IMG_0001.jpg');
    final plan = RenameEngine.buildPlan(
      createRequest(
        files: [file],
        mode: RenameMode.exif,
        exifTemplate: '[拍摄时间]',
        exifData: const {},
        exifMissingPolicy: ExifMissingPolicy.keepOriginalNameWarning,
      ),
    );

    expect(plan.items.single.targetName, 'IMG_0001.jpg');
    expect(plan.items.single.action, RenamePlanAction.unchanged);
    expect(plan.summary.unchangedCount, 1);
    expect(plan.summary.skippedCount, 0);
    expect(plan.items.single.issues.single.code, 'missing_exif_keep_original');
  });
}
