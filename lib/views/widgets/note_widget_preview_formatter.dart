import 'package:flutter/widgets.dart';

/// Maximum number of user-perceived characters (grapheme clusters) displayed
/// in the Home Note Widget preview.
const int kNoteWidgetPreviewMaxCharacters = 250;

/// Continuation indicator appended only when the preview exceeds
/// [kNoteWidgetPreviewMaxCharacters] grapheme clusters.
const String kNoteWidgetPreviewMoreSuffix = '… More';

/// Formats a note preview string for display in the Home Note Widget.
///
/// Counts user-perceived characters (grapheme clusters via [Characters]) so
/// emojis, combining characters, and multi-code-unit Unicode sequences are
/// never split. Returns [previewText] unmodified when it contains
/// [maxCharacters] or fewer grapheme clusters, and never mutates the source
/// note content or stored preview text.
String formatNoteWidgetPreview(
  String previewText, {
  int maxCharacters = kNoteWidgetPreviewMaxCharacters,
}) {
  if (previewText.isEmpty) {
    return '';
  }
  if (maxCharacters <= 0) {
    return kNoteWidgetPreviewMoreSuffix;
  }

  // Every grapheme cluster occupies at least one UTF-16 code unit, so a
  // string within [maxCharacters] code units cannot exceed [maxCharacters]
  // grapheme clusters.
  if (previewText.length <= maxCharacters) {
    return previewText;
  }

  final truncated = previewText.characters.take(maxCharacters).string;
  if (truncated.length == previewText.length) {
    return previewText;
  }

  return '$truncated$kNoteWidgetPreviewMoreSuffix';
}
