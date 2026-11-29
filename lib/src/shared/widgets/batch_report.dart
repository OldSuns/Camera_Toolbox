import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

Future<void> saveBatchReport(
  BuildContext context,
  String fileName,
  Iterable<({String input, String status, String? output, String? error})> rows,
) async {
  final text = StringBuffer();
  for (final row in rows) {
    text.writeln('${row.status}\t${row.input}');
    if (row.output != null) text.writeln('  输出 ${row.output}');
    if (row.error != null) text.writeln('  错误 ${row.error}');
  }
  try {
    final path = await FilePicker.platform.saveFile(
      fileName: fileName,
      bytes: utf8.encode(text.toString()),
    );
    if (path == null || !context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('报告已保存')));
  } catch (error) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('保存报告失败：$error')));
  }
}
