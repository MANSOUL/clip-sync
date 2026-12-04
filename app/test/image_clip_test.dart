import 'dart:typed_data';

import 'package:clip_sync/image_clip.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// Build a small test image in memory (no assets needed).
Uint8List _testPng({int width = 120, int height = 80, bool alpha = false}) {
  // Note: Image defaults to 3 channels; alpha needs 4 explicitly.
  final image = img.Image(
      width: width, height: height, numChannels: alpha ? 4 : 3);
  img.fill(image,
      color: alpha
          ? img.ColorRgba8(10, 200, 90, 128)
          : img.ColorRgb8(10, 200, 90));
  return img.encodePng(image);
}

void main() {
  test('detectFormat sniffs magic bytes', () {
    expect(ImageClip.detectFormat(_testPng()), 'png');
    final jpeg = img.encodeJpg(img.Image(width: 4, height: 4));
    expect(ImageClip.detectFormat(jpeg), 'jpeg');
    expect(ImageClip.detectFormat(Uint8List.fromList([1, 2, 3])), 'unknown');
    expect(ImageClip.detectFormat(Uint8List(0)), 'unknown');
    expect(
      ImageClip.detectFormat(Uint8List.fromList(
          [0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50])),
      'webp',
    );
    expect(
      ImageClip.detectFormat(
          Uint8List.fromList([0x47, 0x49, 0x46, 0x38, 0x39, 0x61])),
      'gif',
    );
  });

  test('prepare keeps a small image, normalizing to JPEG without alpha',
      () {
    final prepared = ImageClip.prepare(_testPng());
    expect(prepared, isNotNull);
    expect(prepared!.format, 'jpeg');
    expect(prepared.width, 120);
    expect(prepared.height, 80);
    expect(prepared.bytes.length, lessThan(ImageClip.maxImageBytes));
    // The prepared bytes decode back to the same picture.
    final decoded = img.decodeImage(prepared.bytes)!;
    expect(decoded.width, 120);
    expect(decoded.height, 80);
  });

  test('prepare keeps alpha images as PNG', () {
    final prepared = ImageClip.prepare(_testPng(alpha: true));
    expect(prepared, isNotNull);
    expect(prepared!.format, 'png');
  });

  test('prepare downscales a huge image to long edge 2048', () {
    final big = _testPng(width: 4000, height: 3000);
    final prepared = ImageClip.prepare(big);
    expect(prepared, isNotNull);
    expect(prepared!.width, 2048);
    expect(prepared.height, 1536);
    expect(prepared.bytes.length, lessThan(ImageClip.maxImageBytes));
  });

  test('prepare returns null for garbage bytes', () {
    expect(ImageClip.prepare(Uint8List.fromList([1, 2, 3, 4, 5])), isNull);
    expect(ImageClip.prepare(Uint8List(0)), isNull);
  });

  test('thumbnail is small and decodable', () {
    final thumb = ImageClip.thumbnail(_testPng(width: 2000, height: 1000));
    expect(thumb, isNotNull);
    expect(thumb!.length, lessThanOrEqualTo(ImageClip.maxThumbBytes));
    final decoded = img.decodeImage(thumb)!;
    expect(decoded.width, 320);
    expect(decoded.height, 160);
  });

  test('thumbnail returns null for garbage bytes', () {
    expect(ImageClip.thumbnail(Uint8List.fromList([9, 9, 9])), isNull);
  });

  test('toPng converts a JPEG to PNG', () {
    final jpeg = img.encodeJpg(img.Image(width: 20, height: 10));
    final png = ImageClip.toPng(jpeg);
    expect(png, isNotNull);
    expect(ImageClip.detectFormat(png!), 'png');
    expect(img.decodeImage(png)!.width, 20);
  });

  test('toPng returns null for garbage bytes', () {
    expect(ImageClip.toPng(Uint8List.fromList([7, 7, 7])), isNull);
  });

  test('dibToBmp wraps a 24bpp DIB so it decodes with the same pixels',
      () {
    // Build a 2x1 24bpp bottom-up DIB by hand: red pixel, green pixel.
    // Rows are padded to a multiple of 4 bytes (2 px * 3 = 6 -> 8).
    final header = ByteData(40);
    header.setUint32(0, 40, Endian.little);
    header.setInt32(4, 2, Endian.little); // width
    header.setInt32(8, 1, Endian.little); // height (positive: bottom-up)
    header.setUint16(12, 1, Endian.little);
    header.setUint16(14, 24, Endian.little);
    header.setUint32(16, 0, Endian.little); // BI_RGB
    header.setUint32(20, 8, Endian.little);
    final pixels = Uint8List.fromList([
      0x00, 0x00, 0xFF, // BGR: red
      0x00, 0xFF, 0x00, // BGR: green
      0x00, 0x00, // row padding
    ]);
    final dib = Uint8List.fromList(
        [...header.buffer.asUint8List(), ...pixels]);
    final bmp = ImageClip.dibToBmp(dib);
    expect(bmp, isNotNull);
    expect(ImageClip.detectFormat(bmp!), 'bmp');
    final decoded = img.decodeImage(bmp)!;
    expect(decoded.width, 2);
    expect(decoded.height, 1);
    expect(decoded.getPixel(0, 0).r, 255);
    expect(decoded.getPixel(1, 0).g, 255);
  });

  test('dibToBmp returns null for compressed or odd bit depths', () {
    final header = ByteData(40);
    header.setUint32(0, 40, Endian.little);
    header.setInt32(4, 2, Endian.little);
    header.setInt32(8, 1, Endian.little);
    header.setUint16(12, 1, Endian.little);
    header.setUint16(14, 24, Endian.little);
    header.setUint32(16, 1, Endian.little); // BI_RLE8: compressed
    expect(
      ImageClip.dibToBmp(
          Uint8List.fromList(header.buffer.asUint8List())),
      isNull,
    );
    expect(ImageClip.dibToBmp(Uint8List.fromList([1, 2, 3])), isNull);
  });

  test('pngToDib round-trips through dibToBmp', () {
    final png = _testPng(width: 4, height: 3);
    final dib = ImageClip.pngToDib(png);
    expect(dib, isNotNull);
    final bmp = ImageClip.dibToBmp(dib!);
    expect(bmp, isNotNull);
    final decoded = img.decodeImage(bmp!)!;
    expect(decoded.width, 4);
    expect(decoded.height, 3);
    final pixel = decoded.getPixel(0, 0);
    expect(pixel.r, 10);
    expect(pixel.g, 200);
    expect(pixel.b, 90);
  });

  test('pngToDib returns null for garbage bytes', () {
    expect(ImageClip.pngToDib(Uint8List.fromList([5, 5, 5])), isNull);
  });
}
