import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Phase 5 image handling: normalize any clipboard/share image into
/// the syncable form (plan §5): long edge 2048, JPEG (no alpha) or
/// PNG (alpha), at most 5MB, plus a small thumbnail for the history
/// list.
///
/// Everything here is pure Dart so it is unit-testable; the platform
/// channel only hands over raw clipboard bytes (PNG/TIFF on macOS,
/// CF_DIB on Windows, PNG/JPEG on mobile) and this file turns them
/// into one canonical form before encryption.
class ImageClip {
  /// Server cap (server.py MAX_IMAGE_BYTES): a prepared image over
  /// this is refused, never pushed.
  static const int maxImageBytes = 5000000;

  /// Plan: compress at the sending side to long edge 2048.
  static const int maxLongEdge = 2048;

  /// Thumbnail for the history list: long edge 320, JPEG q70.
  static const int thumbLongEdge = 320;

  /// Thumbnails are best-effort and must stay well under the server's
  /// thumb cap (200000 base64 chars ≈ 150KB of thumb bytes).
  static const int maxThumbBytes = 100000;

  /// Container format from magic bytes. 'unknown' when the bytes are
  /// not an image this app knows — the caller treats that as "no
  /// image on the clipboard", never as an error to show.
  static String detectFormat(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'jpeg';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 && // R
        bytes[1] == 0x49 && // I
        bytes[2] == 0x46 && // F
        bytes[3] == 0x46 && // F
        bytes[8] == 0x57 && // W
        bytes[9] == 0x45 && // E
        bytes[10] == 0x42 && // B
        bytes[11] == 0x50) {
      // P
      return 'webp';
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x47 && // G
        bytes[1] == 0x49 && // I
        bytes[2] == 0x46 && // F
        bytes[3] == 0x38) {
      return 'gif';
    }
    if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      return 'bmp';
    }
    if (bytes.length >= 4 &&
        ((bytes[0] == 0x49 && bytes[1] == 0x49) ||
            (bytes[0] == 0x4D && bytes[1] == 0x4D)) &&
        bytes[2] == 0x2A &&
        bytes[3] == 0x00) {
      return 'tiff';
    }
    return 'unknown';
  }

  /// Decode + downscale + re-encode for sync. Returns null when the
  /// bytes are not a decodable image or cannot be squeezed under the
  /// 5MB cap (the caller keeps the local clipboard untouched and
  /// reports "图片太大，无法同步").
  ///
  /// The returned bytes are the exact plaintext that gets encrypted
  /// (and HMAC-fingerprinted), so both sides agree on them.
  /// Animated images sync as a still (first frame).
  static PreparedImage? prepare(Uint8List bytes) {
    img.Image? decoded;
    try {
      decoded = img.decodeImage(bytes);
    } catch (_) {
      return null;
    }
    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
      return null;
    }
    // Encode ladder: downscale and/or lower JPEG quality until the
    // result fits under the cap. Alpha images stay PNG (JPEG has no
    // alpha channel) and only shrink by downscaling.
    for (final attempt in const [
      (2048, 85),
      (2048, 70),
      (1600, 70),
      (1280, 60),
      (960, 60),
    ]) {
      final edge = attempt.$1;
      final quality = attempt.$2;
      final resized = _resizeToLongEdge(decoded, edge);
      final encoded = _encode(resized, quality);
      if (encoded.length <= maxImageBytes) {
        return PreparedImage(
          bytes: encoded,
          format: resized.hasAlpha ? 'png' : 'jpeg',
          width: resized.width,
          height: resized.height,
        );
      }
    }
    return null;
  }

  /// Small preview of an already-prepared image (or any decodable
  /// image): longest edge 320. Returns null when undecodable or when
  /// it cannot fit under [maxThumbBytes] — the caller then pushes
  /// with an empty thumb and the history shows a placeholder.
  static Uint8List? thumbnail(Uint8List bytes) {
    img.Image? decoded;
    try {
      decoded = img.decodeImage(bytes);
    } catch (_) {
      return null;
    }
    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
      return null;
    }
    for (final attempt in const [(320, 70), (256, 60), (192, 60)]) {
      final resized = _resizeToLongEdge(decoded, attempt.$1);
      final encoded = _encode(resized, attempt.$2);
      if (encoded.length <= maxThumbBytes) return encoded;
    }
    return null;
  }

  static img.Image _resizeToLongEdge(img.Image image, int longEdge) {
    final longest =
        image.width > image.height ? image.width : image.height;
    if (longest <= longEdge) return image;
    final scale = longEdge / longest;
    return img.copyResize(
      image,
      width: (image.width * scale).round(),
      height: (image.height * scale).round(),
    );
  }

  static Uint8List _encode(img.Image image, int jpegQuality) {
    if (image.hasAlpha) return img.encodePng(image);
    return img.encodeJpg(image, quality: jpegQuality);
  }

  /// Convert any decodable image bytes to PNG (for writing back to
  /// the clipboard — the native side only accepts PNG). Returns null
  /// when undecodable.
  static Uint8List? toPng(Uint8List bytes) {
    img.Image? decoded;
    try {
      decoded = img.decodeImage(bytes);
    } catch (_) {
      return null;
    }
    if (decoded == null) return null;
    return img.encodePng(decoded);
  }

  /// Build CF_DIB bytes (a BMP without the file header) from any
  /// decodable image, for writing to the Windows clipboard. The DIB
  /// is 32bpp BGRA, bottom-up rows, BI_RGB. Returns null when
  /// undecodable. The per-pixel loop is fine for a user-initiated
  /// restore; it never runs on the sync hot path.
  static Uint8List? pngToDib(Uint8List bytes) {
    img.Image? decoded;
    try {
      decoded = img.decodeImage(bytes);
    } catch (_) {
      return null;
    }
    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
      return null;
    }
    final width = decoded.width;
    final height = decoded.height;
    // getBytes() returns row-major RGBA (4 channels) or RGB
    // (3 channels); the DIB wants BGRA with an alpha byte either way.
    final rgba = decoded.getBytes();
    final channels = decoded.numChannels;
    final header = ByteData(40);
    header.setUint32(0, 40, Endian.little); // BITMAPINFOHEADER
    header.setInt32(4, width, Endian.little);
    header.setInt32(8, height, Endian.little); // positive = bottom-up
    header.setUint16(12, 1, Endian.little);
    header.setUint16(14, 32, Endian.little);
    header.setUint32(16, 0, Endian.little); // BI_RGB
    header.setUint32(20, width * height * 4, Endian.little);
    final out = BytesBuilder();
    out.add(header.buffer.asUint8List());
    // RGB(A) top-down -> BGRA bottom-up.
    for (var y = height - 1; y >= 0; y--) {
      for (var x = 0; x < width; x++) {
        final i = (y * width + x) * channels;
        out.addByte(rgba[i + 2]); // B
        out.addByte(rgba[i + 1]); // G
        out.addByte(rgba[i]); // R
        out.addByte(channels == 4 ? rgba[i + 3] : 255); // A
      }
    }
    return out.toBytes();
  }

  /// Windows clipboard hands over CF_DIB bytes: a BMP without the
  /// 14-byte file header. Wrap them into a BMP the `image` package
  /// can decode. Returns null for headers this converter does not
  /// support (compressed, or bit depths other than 24/32) — the
  /// caller treats that as "no image", never as an error.
  ///
  /// DIB layout: BITMAPINFOHEADER (40 bytes) + optional palette +
  /// pixels. Only BI_RGB (compression 0) is converted; the palette
  /// (for <= 8bpp) is preserved in the file header math but the
  /// pixels are only decodable by the package for 24/32bpp.
  static Uint8List? dibToBmp(Uint8List dib) {
    if (dib.length < 40) return null;
    final view = ByteData.sublistView(dib);
    final headerSize = view.getUint32(0, Endian.little);
    if (headerSize < 40) return null;
    final bitCount = view.getUint16(14, Endian.little);
    final compression = view.getUint32(16, Endian.little);
    if (compression != 0) return null;
    if (bitCount != 24 && bitCount != 32) return null;
    final colorsUsed = view.getUint32(32, Endian.little);
    final paletteBytes = bitCount <= 8
        ? (colorsUsed == 0 ? 1 << bitCount : colorsUsed) * 4
        : 0;
    final fileSize = 14 + dib.length;
    final dataOffset = 14 + 40 + paletteBytes;
    final out = BytesBuilder();
    final header = ByteData(14);
    header.setUint8(0, 0x42); // B
    header.setUint8(1, 0x4D); // M
    header.setUint32(2, fileSize, Endian.little);
    header.setUint16(6, 0, Endian.little);
    header.setUint16(8, 0, Endian.little);
    header.setUint32(10, dataOffset, Endian.little);
    out.add(header.buffer.asUint8List());
    out.add(dib);
    return out.toBytes();
  }
}

/// A clipboard image normalized for sync: the exact bytes that get
/// encrypted, plus the metadata the server stores alongside the
/// ciphertext reference.
class PreparedImage {
  const PreparedImage({
    required this.bytes,
    required this.format,
    required this.width,
    required this.height,
  });

  /// Encoded image bytes (JPEG or PNG), at most 5MB.
  final Uint8List bytes;

  /// 'jpeg' or 'png' — what [bytes] actually are, after normalization.
  final String format;

  final int width;
  final int height;
}
