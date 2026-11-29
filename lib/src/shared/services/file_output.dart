import 'dart:io';

import 'package:path/path.dart' as path;

Future<bool> outputExists(String target) async =>
    await FileSystemEntity.type(target, followLinks: false) !=
    FileSystemEntityType.notFound;

Future<bool> isSameFile(String source, String target) async {
  final sourcePath = path.normalize(path.absolute(source));
  final targetPath = path.normalize(path.absolute(target));
  if (sourcePath == targetPath ||
      (Platform.isWindows &&
          sourcePath.toLowerCase() == targetPath.toLowerCase())) {
    return true;
  }
  final targetType = await FileSystemEntity.type(
    targetPath,
    followLinks: false,
  );
  if (targetType == FileSystemEntityType.notFound ||
      (targetType == FileSystemEntityType.link &&
          await FileSystemEntity.type(targetPath) ==
              FileSystemEntityType.notFound)) {
    return false;
  }
  try {
    final resolvedSource = await File(sourcePath).resolveSymbolicLinks();
    final resolvedTarget = await File(targetPath).resolveSymbolicLinks();
    return await FileSystemEntity.identical(resolvedSource, resolvedTarget);
  } on PathNotFoundException {
    return false;
  }
}

Future<T> withStagedOutput<T>(
  String target,
  Future<T> Function(File staged, File destination) action,
) async {
  final destination = File(target).absolute;
  await destination.parent.create(recursive: true);
  final staging = await destination.parent.createTemp('.toolbox-');
  final staged = File(path.join(staging.path, 'output'));
  final T result;
  try {
    result = await action(staged, destination);
  } catch (_) {
    await _tryCleanup(() => _removeStagedOutput(staged, staging));
    rethrow;
  }
  await _removeStagedOutput(staged, staging);
  return result;
}

Future<void> _removeStagedOutput(File staged, Directory staging) async {
  if (await staged.exists()) await staged.delete();
  await staging.delete();
}

Future<void> _tryCleanup(Future<void> Function() cleanup) async {
  try {
    await cleanup();
  } on FileSystemException {
    return;
  }
}

Future<void> moveFile(
  String source,
  String target, {
  bool overwrite = false,
}) async {
  final destination = File(target);
  if (overwrite) {
    await File(source).rename(target);
    return;
  }
  await destination.create(exclusive: true);
  try {
    await File(source).rename(target);
  } catch (_) {
    await _tryCleanup(destination.delete);
    rethrow;
  }
}

Future<String> publishUniqueBytes(String target, List<int> bytes) async {
  return withStagedOutput(target, (staged, destination) async {
    await staged.writeAsBytes(bytes, flush: true);
    final stem = path.basenameWithoutExtension(destination.path);
    final extension = path.extension(destination.path);
    var candidate = destination.path;
    for (var suffix = 1; ; suffix++) {
      try {
        await moveFile(staged.path, candidate);
        return candidate;
      } on PathExistsException {
        candidate = path.join(
          destination.parent.path,
          '${stem}_$suffix$extension',
        );
      }
    }
  });
}
