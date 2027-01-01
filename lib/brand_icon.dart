import 'package:flutter/material.dart';
import 'package:koto_ui/koto_ui.dart';

/// Maps a speech provider, LLM provider, or MCP connector ID to its bundled
/// offline brand icon asset name (without the `brand_` prefix or `.png` suffix).
/// Returns `null` for `custom` or unknown third-party hosts.
String? brandAssetIdFor(String id) {
  final normalized = id.trim().toLowerCase();
  if (normalized.isEmpty || normalized == 'custom') return null;
  return switch (normalized) {
    'qwen' || 'qwen_cn' || 'bailian' || 'dashscope' || 'aliyun' => 'aliyun',
    'doubao' || 'volcengine' => 'volcengine',
    'chatgpt' || 'openai' => 'openai',
    'anthropic' ||
    'asana' ||
    'clickup' ||
    'codex' ||
    'confluence' ||
    'deepseek' ||
    'feishu' ||
    'fireworks' ||
    'gemini' ||
    'github' ||
    'groq' ||
    'hubspot' ||
    'hunyuan' ||
    'jira' ||
    'lark' ||
    'linear' ||
    'lmstudio' ||
    'mimo' ||
    'minimax' ||
    'mistral' ||
    'monday' ||
    'moonshot' ||
    'moss' ||
    'notion' ||
    'ollama' ||
    'omlx' ||
    'openrouter' ||
    'siliconflow' ||
    'soniox' ||
    'stepfun' ||
    'todoist' ||
    'together' ||
    'xai' ||
    'zhipu' =>
      normalized,
    _ => null,
  };
}

/// Crisp offline brand icon tile with a calm monochrome fallback glyph for
/// custom endpoints or unknown hosts.
class BrandIcon extends StatelessWidget {
  const BrandIcon({
    super.key,
    required this.id,
    this.fallbackGlyph = '?',
    this.size = 24,
    this.radius = 6,
  });

  final String id;
  final String fallbackGlyph;
  final double size;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final assetId = brandAssetIdFor(id);
    if (assetId == null) {
      return _GlyphFallback(
        glyph: fallbackGlyph,
        size: size,
        radius: radius,
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Image.asset(
        'assets/brands/brand_$assetId.png',
        width: size,
        height: size,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.high,
        errorBuilder: (_, _, _) => _GlyphFallback(
          glyph: fallbackGlyph,
          size: size,
          radius: radius,
        ),
      ),
    );
  }
}

class _GlyphFallback extends StatelessWidget {
  const _GlyphFallback({
    required this.glyph,
    required this.size,
    required this.radius,
  });

  final String glyph;
  final double size;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final label = glyph.trim().isEmpty ? '?' : glyph.trim();
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: c.line, width: uiHairline),
      ),
      child: Text(
        label.length > 2 ? label.substring(0, 2) : label,
        maxLines: 1,
        style: TextStyle(
          fontSize: (size * 0.44).clamp(8.5, 13.0),
          fontWeight: FontWeight.w600,
          color: c.muted,
          height: 1.0,
        ),
      ),
    );
  }
}
