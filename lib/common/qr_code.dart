import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as image_lib;
import 'package:zxing_lib/common.dart';
import 'package:zxing_lib/zxing.dart';

/// What a decoded code carried. Only QR payloads are accepted, but a still
/// image can hold any barcode and the decoder reports what it found.
enum QrBarcodeFormat { qrCode, other }

class QrBarcode {
  const QrBarcode({this.format = QrBarcodeFormat.qrCode, this.rawValue});

  final QrBarcodeFormat format;
  final String? rawValue;
}

class QrCapture {
  const QrCapture({required this.barcodes});

  final List<QrBarcode> barcodes;
}

const _qrHints = DecodeHint(
  possibleFormats: [BarcodeFormat.qrCode],
  tryHarder: true,
);

// A photo's full resolution only costs time: a QR code survives the copy, and
// the detector works on a coarse grid anyway.
const _stillImageMaxSide = 1600;

/// Decodes one image's luminance plane. The camera hands over the Y plane as
/// it is, which is what a still image is reduced to as well, so both paths
/// decode the same way and neither needs a Google library to do it.
List<QrBarcode> decodeQrLuminance(Uint8List luminance, int width, int height) {
  if (width <= 0 || height <= 0 || luminance.length < width * height) {
    return const [];
  }
  try {
    final source = PlanarYUVLuminanceSource(luminance, width, height);
    final result = MultiFormatReader().decode(
      BinaryBitmap(HybridBinarizer(source)),
      _qrHints,
    );
    final text = result.text;
    return text.isEmpty ? const [] : [QrBarcode(rawValue: text)];
  } on ReaderException {
    return const [];
  }
}

/// Kept apart from the camera path because a photo is decoded on demand, and
/// paying for a full-resolution decode of every frame would not be worth it.
List<QrBarcode> decodeQrImage(Uint8List bytes) {
  final decoded = image_lib.decodeImage(bytes);
  if (decoded == null) {
    return const [];
  }
  final longest = math.max(decoded.width, decoded.height);
  final image = longest > _stillImageMaxSide
      ? image_lib.copyResize(
          decoded,
          width: decoded.width >= decoded.height ? _stillImageMaxSide : null,
          height: decoded.height > decoded.width ? _stillImageMaxSide : null,
          interpolation: image_lib.Interpolation.average,
        )
      : decoded;
  final luminance = Uint8List(image.width * image.height);
  var index = 0;
  for (final pixel in image) {
    luminance[index++] = image_lib.getLuminance(pixel).round().clamp(0, 255);
  }
  return decodeQrLuminance(luminance, image.width, image.height);
}
