import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;

import 'package:oldsun_camera_toolbox/src/features/exif_reader/exif_service.dart';

void main() {
  test('selects the larger embedded JPEG across stream boundaries', () async {
    final small = image.encodeJpg(image.Image(width: 12, height: 8));
    final large = image.encodeJpg(image.Image(width: 48, height: 32));
    final chunks = [
      [0, 1, small.first],
      small.sublist(1),
      [3, 4, large.first],
      large.sublist(1, large.length - 1),
      [large.last, 5],
    ];

    final preview = await ExifService.extractEmbeddedJpegPreviewForTesting(
      Stream.fromIterable(chunks),
    );

    expect(preview, orderedEquals(large));
  });

  test('recovers after a false JPEG start marker', () async {
    final jpeg = image.encodeJpg(image.Image(width: 48, height: 32));
    final preview = await ExifService.extractEmbeddedJpegPreviewForTesting(
      Stream.fromIterable([
        [0xff, 0xd8, 0, 0xff, 0xd8, 0xff, 0xe0, 0, 3, jpeg.first],
        jpeg.sublist(1),
      ]),
    );

    expect(preview, orderedEquals(jpeg));
  });

  test('skips nested JPEG markers inside an application segment', () async {
    final thumbnail = image.encodeJpg(image.Image(width: 12, height: 8));
    final large = image.encodeJpg(image.Image(width: 48, height: 32));
    final segmentLength = thumbnail.length + 8;
    final jpeg = Uint8List.fromList([
      ...large.take(20),
      0xff,
      0xe0,
      segmentLength >> 8,
      segmentLength & 0xff,
      ...'JFXX'.codeUnits,
      0,
      0x10,
      ...thumbnail,
      ...large.skip(20),
    ]);
    expect(image.decodeJpg(jpeg)?.width, 48);

    final preview = await ExifService.extractEmbeddedJpegPreviewForTesting(
      Stream.fromIterable(jpeg.map((byte) => [byte])),
    );

    expect(preview, orderedEquals(jpeg));
  });

  test('ignores a larger JPEG whose scan cannot be decoded', () async {
    final small = image.encodeJpg(image.Image(width: 12, height: 8));
    final large = image.encodeJpg(image.Image(width: 48, height: 32));
    var tableStart = 2;
    while (large[tableStart + 1] != 0xc4) {
      tableStart += 2 + (large[tableStart + 2] << 8) + large[tableStart + 3];
    }
    final tableEnd =
        tableStart + 2 + (large[tableStart + 2] << 8) + large[tableStart + 3];
    final invalid = Uint8List.fromList([
      ...large.take(tableStart),
      ...large.skip(tableEnd),
    ]);
    expect(image.JpegDecoder().startDecode(invalid)?.width, 48);

    final preview = await ExifService.extractEmbeddedJpegPreviewForTesting(
      Stream.fromIterable([small, invalid]),
    );

    expect(preview, orderedEquals(small));
  });

  test('formats GPS coordinates with hemisphere references', () {
    final translated = ExifService.translateAndFormatExifDataForTesting({
      'GPS GPSLatitude': const [
        [30, 1],
        [15, 1],
        [0, 1],
      ],
      'GPS GPSLatitudeRef': 'S',
      'GPS GPSLongitude': const [
        [120, 1],
        [30, 1],
        [0, 1],
      ],
      'GPS GPSLongitudeRef': 'W',
    });

    expect(translated['纬度'], '-30.250000°');
    expect(translated['经度'], '-120.500000°');
  });
}
