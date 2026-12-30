import 'package:flutter/services.dart';

/// The app's own fonts as raw TTF bytes. Inter includes the ₦ glyph.
typedef PdfFonts = ({ByteData regular, ByteData bold, ByteData brand});

Future<PdfFonts> loadPdfFonts() async => (
  regular: await rootBundle.load('assets/fonts/Inter-Regular.ttf'),
  bold: await rootBundle.load('assets/fonts/Inter-Bold.ttf'),
  brand: await rootBundle.load('assets/fonts/FamiljenGrotesk-SemiBold.ttf'),
);
