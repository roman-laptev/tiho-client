import 'dart:io';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/link_preview_store.dart';
import '../theme/bubble_colors.dart';

/// Карточка превью ссылки под текстом сообщения.
///
/// Стилизована как в Телеграме: блок в стиле цитирования (вертикальная линия
/// слева), внутри сверху вниз — имя сайта, заголовок, описание и картинка внизу.
/// Сам URL в карточке не дублируется — он остаётся в тексте сообщения над ней.
/// Вся карточка кликабельна (и картинка, и текст) — открывает ссылку
/// в системном браузере. Крестик справа от имени сайта выключает превью
/// для этого домена.
class LinkPreviewCard extends StatelessWidget {
  const LinkPreviewCard({
    super.key,
    required this.preview,
    required this.colors,
    this.maxWidth = 320,
    this.onDismiss,
  });

  final LinkPreview preview;

  /// Палитра пузыря, внутри которого нарисована карточка: свой пузырь в
  /// тёмной теме — тил (или выцветший графит в глубине истории), поэтому
  /// цвета карточки берутся из палитры, а не из констант «тёмной темы».
  final BubbleColors colors;
  final double maxWidth;

  /// Вызывается по клику на крестик: выключить превью для этого домена.
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final titleColor = colors.previewTitle;
    final subColor = colors.previewSub;
    final siteColor = colors.previewSite;
    // Цвет вертикальной линии цитаты — как у reply-блока.
    final quoteColor = colors.quoteStrip ?? Colors.black54;

    final host = Uri.tryParse(preview.url)?.host ?? '';
    final site = (preview.siteName?.isNotEmpty ?? false)
        ? preview.siteName!
        : host;

    final hasImage =
        preview.imagePath != null && File(preview.imagePath!).existsSync();

    return Container(
      constraints: BoxConstraints(maxWidth: maxWidth),
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.only(left: 8),
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: quoteColor, width: 3)),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          // Вся карточка — гиперссылка: тап по картинке или тексту открывает URL.
          onTap: () => _open(context),
          borderRadius: BorderRadius.circular(8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // 1) Имя сайта + крестик «выключить превью» справа.
              Row(
                children: [
                  Expanded(
                    child: Text(
                      site,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: siteColor,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (onDismiss != null)
                    Tooltip(
                      message: 'Выключить превью с $site',
                      child: InkResponse(
                        onTap: onDismiss,
                        radius: 14,
                        child: Padding(
                          padding: const EdgeInsets.only(left: 4),
                          child: Icon(Icons.close, size: 14, color: subColor),
                        ),
                      ),
                    ),
                ],
              ),
              // 2) Заголовок страницы.
              if (preview.title != null && preview.title!.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  preview.title!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: titleColor,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              // 3) Описание / контент.
              if (preview.description != null &&
                  preview.description!.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  preview.description!,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: subColor, fontSize: 12),
                ),
              ],
              // 4) Картинка — внизу.
              if (hasImage) ...[
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: AspectRatio(
                    aspectRatio: 16 / 9,
                    child: Image.file(
                      File(preview.imagePath!),
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _open(BuildContext context) async {
    final uri = Uri.tryParse(preview.url);
    if (uri == null) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      // Не удалось открыть — молча игнорируем.
    }
  }
}

/// Заглушка для домена, которого нет в белом списке:
/// «Включить превью с example.com» — тап по всей строке добавляет домен.
class LinkPreviewPrompt extends StatelessWidget {
  const LinkPreviewPrompt({
    super.key,
    required this.host,
    required this.colors,
    required this.onAdd,
    this.maxWidth = 320,
  });

  final String host;

  /// Палитра пузыря (см. [LinkPreviewCard.colors]).
  final BubbleColors colors;
  final VoidCallback onAdd;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final bg = colors.previewBg;
    final color = colors.previewSub;

    return Container(
      constraints: BoxConstraints(maxWidth: maxWidth),
      margin: const EdgeInsets.only(top: 6),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          // Тап по всей строке включает превью для домена.
          onTap: onAdd,
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    'Включить превью с $host',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: color, fontSize: 12),
                  ),
                ),
                const SizedBox(width: 6),
                Icon(Icons.add_link, size: 16, color: color),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
