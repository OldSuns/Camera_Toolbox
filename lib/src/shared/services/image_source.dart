import 'dart:typed_data';
import 'dart:ui' as ui;

Future<T> readImageHeader<T>(
  Future<ui.ImmutableBuffer> open,
  Future<T> Function(ui.ImageDescriptor) read,
) async {
  final buffer = await open;
  try {
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      return await read(descriptor);
    } finally {
      descriptor.dispose();
    }
  } finally {
    buffer.dispose();
  }
}

Future<ui.Size> imageFileSize(String path) => readImageHeader(
  ui.ImmutableBuffer.fromFilePath(path),
  (descriptor) async =>
      ui.Size(descriptor.width.toDouble(), descriptor.height.toDouble()),
);

Future<ui.Size> imageBytesSize(Uint8List bytes) => readImageHeader(
  ui.ImmutableBuffer.fromUint8List(bytes),
  (descriptor) async =>
      ui.Size(descriptor.width.toDouble(), descriptor.height.toDouble()),
);

Future<({ui.Image image, int width, int height})> decodeImageFile(
  String path, {
  int? maxDimension,
}) =>
    readImageHeader(ui.ImmutableBuffer.fromFilePath(path), (descriptor) async {
      final width = descriptor.width;
      final height = descriptor.height;
      final limitWidth =
          maxDimension != null && width >= height && width > maxDimension;
      final limitHeight =
          maxDimension != null && height > width && height > maxDimension;
      final codec = await descriptor.instantiateCodec(
        targetWidth: limitWidth ? maxDimension : null,
        targetHeight: limitHeight ? maxDimension : null,
      );
      try {
        return (
          image: (await codec.getNextFrame()).image,
          width: width,
          height: height,
        );
      } finally {
        codec.dispose();
      }
    });
