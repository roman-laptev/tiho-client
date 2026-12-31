import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

import '../services/avatar_service.dart';

/// Свой кроп-виджет для аватарки (без image_cropper — работает на всех
/// платформах, включая Linux).
///
/// Показывает картинку с квадратной рамкой по центру; пользователь двигает
/// и масштабирует картинку. По «Готово» возвращает байты квадратного JPEG
/// [kAvatarSize]×[kAvatarSize] (через `Navigator.pop`).
class AvatarCropper extends StatefulWidget {
  const AvatarCropper({super.key, required this.file});

  final File file;

  @override
  State<AvatarCropper> createState() => _AvatarCropperState();
}

class _AvatarCropperState extends State<AvatarCropper> {
  img.Image? _decoded;
  bool _busy = false;

  // Смещение и масштаб картинки относительно рамки.
  Offset _offset = Offset.zero;
  double _scale = 1.0;

  // Размер квадратной рамки на экране.
  double _frameSize = 300;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final bytes = await widget.file.readAsBytes();
      final decoded = img.decodeImage(bytes);
      if (!mounted) return;
      setState(() => _decoded = decoded);
    } catch (_) {
      if (mounted) Navigator.pop(context);
    }
  }

  /// Минимальный масштаб, при котором картинка полностью закрывает рамку.
  double _minScale() {
    final d = _decoded;
    if (d == null) return 1;
    final cover = _frameSize / (d.width < d.height ? d.width : d.height);
    return cover;
  }

  /// Ограничить смещение, чтобы рамка не выходила за пределы картинки.
  Offset _clampOffset(Offset offset, double scale) {
    final d = _decoded;
    if (d == null) return offset;
    final w = d.width * scale;
    final h = d.height * scale;
    // Меньшая сторона при старте равна рамке лишь приблизительно: из-за
    // округления double w может оказаться на 1 ulp меньше _frameSize.
    // Тогда maxX < 0 и clamp(-maxX, maxX) бросает ArgumentError
    // («Invalid argument(s): 2.8e-14» — красный экран). Жмём снизу к нулю.
    final maxX = ((w - _frameSize) / 2).clamp(0.0, double.infinity);
    final maxY = ((h - _frameSize) / 2).clamp(0.0, double.infinity);
    return Offset(offset.dx.clamp(-maxX, maxX), offset.dy.clamp(-maxY, maxY));
  }

  Future<void> _done() async {
    final d = _decoded;
    if (d == null || _busy) return;
    setState(() => _busy = true);

    // Переводим экранные координаты в координаты исходной картинки.
    final scale = _scale;
    final cropSize = _frameSize / scale; // сторона кропа в пикселях картинки
    final centerX = d.width / 2 - _offset.dx / scale;
    final centerY = d.height / 2 - _offset.dy / scale;
    var x = (centerX - cropSize / 2).round();
    var y = (centerY - cropSize / 2).round();
    var side = cropSize.round();
    // Защита от выхода за границы.
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x + side > d.width) side = d.width - x;
    if (y + side > d.height) side = d.height - y;
    if (side <= 0) {
      setState(() => _busy = false);
      return;
    }

    final cropped = img.copyCrop(d, x: x, y: y, width: side, height: side);
    final resized = img.copyResize(
      cropped,
      width: kAvatarSize,
      height: kAvatarSize,
      interpolation: img.Interpolation.average,
    );
    // Качество подбирается под лимит сервера (см. AvatarService.encodeAvatarJpeg).
    final jpeg = AvatarService.encodeAvatarJpeg(resized);
    if (!mounted) return;
    Navigator.pop(context, jpeg);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Аватарка'),
        actions: [
          TextButton(
            onPressed: _busy ? null : _done,
            child: const Text('Готово'),
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          _frameSize = constraints.biggest.shortestSide * 0.8;
          final d = _decoded;
          if (d == null) {
            return const Center(child: CircularProgressIndicator());
          }
          // Стартовый масштаб — «вписать по меньшей стороне».
          if (_scale == 1.0) {
            _scale = _minScale();
            _offset = _clampOffset(_offset, _scale);
          }
          final w = d.width * _scale;
          final h = d.height * _scale;

          return Center(
            child: SizedBox(
              width: _frameSize,
              height: _frameSize,
              child: ClipRect(
                child: Stack(
                  children: [
                    Positioned(
                      left: (_frameSize - w) / 2 + _offset.dx,
                      top: (_frameSize - h) / 2 + _offset.dy,
                      width: w,
                      height: h,
                      child: GestureDetector(
                        onScaleStart: (_) {},
                        onScaleUpdate: (details) {
                          setState(() {
                            final newScale = (_scale * details.scale).clamp(
                              _minScale(),
                              8.0,
                            );
                            // Масштабируем относительно центра рамки.
                            _scale = newScale;
                            _offset = _clampOffset(
                              _offset + details.focalPointDelta,
                              _scale,
                            );
                          });
                        },
                        child: Image.file(
                          widget.file,
                          fit: BoxFit.fill,
                          filterQuality: FilterQuality.medium,
                        ),
                      ),
                    ),
                    // Рамка-подсказка (квадрат по центру).
                    IgnorePointer(
                      child: Container(
                        decoration: BoxDecoration(
                          border: Border.all(color: Colors.white70, width: 2),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
