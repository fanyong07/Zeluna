final RegExp _hanTextPattern = RegExp(r'[\u3400-\u9fff]');
final RegExp _kanaTextPattern = RegExp(
  r'[\u3041-\u3096\u309d-\u309f\u30a1-\u30fa\u30fd-\u30ff'
  r'\u31f0-\u31ff\uff66-\uff9d]',
);
final RegExp _hangulTextPattern = RegExp(
  r'[\u1100-\u11ff\u3130-\u318f\uac00-\ud7af]',
);
final RegExp _placeholderPunctuationPattern = RegExp(
  r'[\s。.!！?？,，:：;；、·…_\-]+',
);

const _metadataPlaceholders = <String>{
  '暂无简介',
  '暂无中文简介',
  '暂无资料',
  '暂无中文资料',
  '简介待补充',
  '内容资料正在完善',
  '角色资料待bangumi返回',
};

final _placeholderInitials = {
  for (final placeholder in _metadataPlaceholders) placeholder.codeUnitAt(0),
};

bool isMetadataPlaceholder(String input) {
  final value = input.trim();
  final first = _placeholderPunctuationPattern.matchAsPrefix(value)?.end ?? 0;
  if (first == value.length) return true;
  // Every placeholder starts with Han, so the first significant character
  // can exclude real text without allocating a copy of an entire synopsis.
  if (!_placeholderInitials.contains(value.codeUnitAt(first))) return false;
  final normalized = value.toLowerCase().replaceAll(
    _placeholderPunctuationPattern,
    '',
  );
  return _metadataPlaceholders.contains(normalized);
}

/// Whether [value] is suitable for a Chinese title field.
///
/// A Han character alone is not enough: Japanese titles commonly contain
/// Kanji as well. Kana or Hangul therefore disqualifies a title from being
/// used as a Chinese localization.
bool isLikelyChineseTitle(String value) {
  final text = value.trim();
  return text.isNotEmpty &&
      !isMetadataPlaceholder(text) &&
      _hanTextPattern.hasMatch(text) &&
      !_kanaTextPattern.hasMatch(text) &&
      !_hangulTextPattern.hasMatch(text);
}

/// Whether [value] is suitable for a Chinese description.
///
/// Chinese descriptions may quote a short Japanese title, so a very small
/// amount of kana is accepted only when the surrounding Chinese text clearly
/// dominates. This still rejects normal Japanese summaries.
bool isLikelyChineseText(String value) {
  final text = value.trim();
  if (text.isEmpty || isMetadataPlaceholder(text)) return false;
  if (!_hanTextPattern.hasMatch(text) || _hangulTextPattern.hasMatch(text)) {
    return false;
  }
  if (!_kanaTextPattern.hasMatch(text)) return true;
  final hanCount = _hanTextPattern.allMatches(text).length;
  final kanaCount = _kanaTextPattern.allMatches(text).length;
  return hanCount >= 12 && hanCount >= kanaCount * 4;
}

String? verifiedChineseText(String? value, {bool title = false}) {
  final text = value?.trim() ?? '';
  final valid = title ? isLikelyChineseTitle(text) : isLikelyChineseText(text);
  return valid ? text : null;
}
