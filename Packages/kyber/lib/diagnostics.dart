// Apply before writing diagnostics, including legacy helper output and log exports.
final _url = RegExp(r'https?://[^\s]+', caseSensitive: false);
final _secret = RegExp(
  r'\b(?:ea_eadmtoken|ea_password|ea_email|ea_persona|requestToken|machineHash|nonce|access_token|refresh_token|authorization|bearer|got denuvo token)\b["\t :=]+[^\r\n]*',
  caseSensitive: false,
);
final _jwt = RegExp(r'eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*');

bool containsSensitiveDiagnostic(String text) =>
    _secret.hasMatch(text) || _jwt.hasMatch(text);

String safeDiagnostic(Object? value) => value
    .toString()
    .replaceAll(_url, '[url]')
    .replaceAll(_secret, '[redacted]')
    .replaceAll(_jwt, '[redacted]');

// Old PowerShell errors wrapped signed URLs across several unmarked lines.
// Drop the complete affected record, including all continuation lines.
final _recordStart =
    RegExp(r'(?=^\[\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d)', multiLine: true);

String safeLogExport(String text) => text.split(_recordStart).map((record) {
      if (containsSensitiveDiagnostic(record) ||
          record.contains('proxy.novafusion.ea.com') ||
          record.contains('error sending request for url')) {
        return '[redacted diagnostic record]\n';
      }
      return safeDiagnostic(record);
    }).join();
