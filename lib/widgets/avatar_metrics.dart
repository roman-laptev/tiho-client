import 'package:flutter/widgets.dart';

import '../providers/font_scale_provider.dart';

/// Метрики аватарок: размер аватарки привязывается к высоте текста рядом,
/// чтобы она следовала за масштабом шрифта из Настроек.

/// Средняя высота строки текста относительно кегля (Roboto ≈ 1.17).
const double _kLineHeightFactor = 1.2;

/// Высота строки текста кегля [fontSize] с учётом масштаба [scaler].
double textLineHeight(TextScaler scaler, double fontSize) =>
    scaler.scale(fontSize) * _kLineHeightFactor;

/// Диаметр аватарки, равный высоте текстовой ячейки из строк с кеглями
/// [fontSizes] (например, «имя 28 + превью 20» в списке чатов).
///
/// Так аватарка совпадает по высоте с текстом рядом и автоматически
/// повторяет масштаб шрифта из Настроек.
double avatarDiameterForLines(TextScaler scaler, List<double> fontSizes) {
  var height = 0.0;
  for (final sp in fontSizes) {
    height += textLineHeight(scaler, sp);
  }
  return height;
}

/// Во сколько раз шрифт крупнее «базового» вида.
///
/// База — Android «Мелкий» (0.65) и десктоп «Мелкий» (1.0). На десктопе
/// прежние размеры аватарок были малы для 1.0, поэтому там множитель 1.45
/// (≈ высота ячейки текста списка чатов при 1.0 к нынешним 40 px).
double fontGrowthFor(double factor, {required bool mobile}) =>
    mobile ? factor / 0.65 : factor * 1.45;

/// [avatarDiameterForLines] с масштабом текста из [context].
double avatarDiameterFor(BuildContext context, List<double> fontSizes) =>
    avatarDiameterForLines(MediaQuery.textScalerOf(context), fontSizes);

/// [fontGrowthFor] с масштабом текста из [context] и текущей платформой.
double fontGrowth(BuildContext context) {
  // В приложении textScaler = TextScaler.linear(factor), поэтому scale(1)
  // возвращает именно выбранный в Настройках множитель.
  final factor = MediaQuery.textScalerOf(context).scale(1);
  return fontGrowthFor(factor, mobile: isMobilePlatform);
}
