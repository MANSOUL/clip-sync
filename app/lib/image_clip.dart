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
  /// 5MB cap. Callers that need to tell the user WHY use
  /// [prepareDetailed] instead — a silent null here is how clipboard
  /// images used to vanish without a trace.
  ///
  /// The returned bytes are the exact plaintext that gets encrypted
  /// (and HMAC-fingerprinted), so both sides agree on them.
  /// Animated images sync as a still (first frame).
  static PreparedImage? prepare(Uint8List bytes) =>
      prepareDetailed(bytes).image;

  /// [prepare] with the failure reason: exactly one of `image` /
  /// `problem` is non-null. `problem` is plain Chinese for the status
  /// card.
  static ({PreparedImage? image, String? problem}) prepareDetailed(
      Uint8List bytes) {
    img.Image? decoded;
    try {
      decoded = img.decodeImage(bytes);
    } catch (_) {
      decoded = null;
    }
    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
      return (image: null, problem: '剪贴板里的图片格式不支持，同步不了');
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
        return (
          image: PreparedImage(
            bytes: encoded,
            format: resized.hasAlpha ? 'png' : 'jpeg',
            width: resized.width,
            height: resized.height,
          ),
          problem: null,
        );
      }
    }
    return (image: null, problem: '剪贴板里的图片太大了，同步不了');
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
  /// support (compressed, or bit depths other than 24/32).
  ///
  /// Real-world CF_DIB is messier than the textbook: Chrome and
  /// friends write BI_BITFIELDS (compression 3, channel masks after
  /// a 40-byte header) and BITMAPV4/V5 headers (108/124 bytes, masks
  /// inside the header). Both are normalized here to a plain
  /// 40-byte BI_RGB header + pixels, which is what the decoder
  /// handles. Only the standard BGRA mask layout is accepted —
  /// anything else returns null rather than decoding wrong colors.
  static Uint8List? dibToBmp(Uint8List dib) {
    if (dib.length < 40) return null;
    final view = ByteData.sublistView(dib);
    final headerSize = view.getUint32(0, Endian.little);
    if (headerSize < 40 || headerSize > dib.length) return null;
    final bitCount = view.getUint16(14, Endian.little);
    final compression = view.getUint32(16, Endian.little);
    if (bitCount != 24 && bitCount != 32) return null;
    if (compression != 0 && compression != 3) return null;
    var pixelOffset = headerSize;
    if (compression == 3) {
      // Channel masks: right after a 40-byte header, or inside a
      // V4/V5 header at offset 40 either way.
      if (dib.length < 52) return null;
      final rMask = view.getUint32(40, Endian.little);
      final gMask = view.getUint32(44, Endian.little);
      final bMask = view.getUint32(48, Endian.little);
      if (rMask != 0x00FF0000 || gMask != 0x0000FF00 || bMask != 0x000000FF) {
        return null;
      }
      if (headerSize == 40) pixelOffset = 40 + 12;
    }
    if (pixelOffset >= dib.length) return null;
    final pixels = Uint8List.sublistView(dib, pixelOffset);
    final out = BytesBuilder();
    final fileHeader = ByteData(14);
    fileHeader.setUint8(0, 0x42); // B
    fileHeader.setUint8(1, 0x4D); // M
    fileHeader.setUint32(2, 14 + 40 + pixels.length, Endian.little);
    fileHeader.setUint16(6, 0, Endian.little);
    fileHeader.setUint16(8, 0, Endian.little);
    fileHeader.setUint32(10, 14 + 40, Endian.little);
    out.add(fileHeader.buffer.asUint8List());
    // Normalized BITMAPINFOHEADER: copy the first 40 bytes, then fix
    // the fields the normalization changed.
    final info = ByteData(40);
    info.buffer.asUint8List().setRange(0, 40, dib);
    info.setUint32(0, 40, Endian.little); // header size
    info.setUint32(16, 0, Endian.little); // BI_RGB
    info.setUint32(20, pixels.length, Endian.little); // image size
    info.setUint32(32, 0, Endian.little); // colors used (no palette)
    out.add(info.buffer.asUint8List());
    out.add(pixels);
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
