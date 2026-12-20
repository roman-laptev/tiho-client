#!/usr/bin/env python3
"""Монохромный (тематический) слой иконки Android 13+.

Берёт исходник 1024x1024 и строит белый силуэт кита на прозрачном фоне.
Порядок работы:
1. Горизонт ищется автоматически: первая строка сверху, где средняя
   «синева» ряда (B - (R+G)/2) больше HORIZON_BLUENESS — ниже неё море.
2. В зоне моря силуэтом считаются «холодные» пиксели (B >= R) с синевой
   ниже BLUENESS_THRESHOLD — тёмное тело кита и его светлые пятна.
   Условие B >= R отсекает оранжевое солнце и его блик.
3. Полоса солнечной дорожки на воде над спиной кита (REFLECTION_BAND)
   вырезается: её блики белые, примыкают к спине и дают «рожки».
4. Внутренние дыры (светлое брюхо, пятно за глазом) заливаются обходом
   фона от рамки, затем остаётся только крупнейшая связная компонента
   (сам кит, без мелких бликов-отщепенцев).
5. Маска обрезается квадратом по bbox с запасом, чуть ужимается и
   размывается — силуэт получается гладким.

Результат — PNG 108 dp для каждой плотности экрана в
res/mipmap-*/ic_launcher_monochrome.png.
"""
import sys
from collections import deque
from pathlib import Path

from PIL import Image, ImageFilter

# Размеры монохромного слоя (108 dp) по плотностям экрана.
SIZES = {"mdpi": 108, "hdpi": 162, "xhdpi": 216, "xxhdpi": 324, "xxxhdpi": 432}
# Порог «синевы» (0..255): у моря она ~90..110, у кита ~30..40.
BLUENESS_THRESHOLD = 55
# Средняя «синева» ряда, начиная с которой считаем, что началось море.
HORIZON_BLUENESS = 60
# Полоса солнечной дорожки над спиной кита: (x0, x1, y1) — до линии спины.
REFLECTION_BAND = (420, 613, 530)
# Запас вокруг силуэта при обрезке квадратом (в пикселях исходника).
BBOX_PADDING = 20


def blueness(r: int, g: int, b: int) -> float:
    """«Синева» пикселя: у моря высокая, у кита и тёплых тонов — низкая."""
    return b - (r + g) / 2.0


def find_horizon(px, w: int, h: int) -> int:
    """Первая строка сверху, где средняя синева ряда превышает порог моря."""
    for y in range(h):
        total = sum(blueness(*px[x, y]) for x in range(0, w, 8))
        if total / (w // 8) > HORIZON_BLUENESS:
            return y
    raise SystemExit("Не удалось найти горизонт на исходнике")


def flood_from_border(mask: bytearray, w: int, h: int) -> bytearray:
    """Обход фона (mask == 0) от рамки: 1 — фоновые пиксели снаружи."""
    outside = bytearray(w * h)
    queue = deque()
    for x in range(w):
        for y in (0, h - 1):
            if not mask[y * w + x] and not outside[y * w + x]:
                outside[y * w + x] = 1
                queue.append((x, y))
    for y in range(h):
        for x in (0, w - 1):
            if not mask[y * w + x] and not outside[y * w + x]:
                outside[y * w + x] = 1
                queue.append((x, y))
    while queue:
        x, y = queue.popleft()
        for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            nx, ny = x + dx, y + dy
            if not (0 <= nx < w and 0 <= ny < h):
                continue
            i = ny * w + nx
            if not mask[i] and not outside[i]:
                outside[i] = 1
                queue.append((nx, ny))
    return outside


def largest_component(mask: bytearray, w: int, h: int) -> bytearray:
    """Оставляет только крупнейшую связную область (самого кита)."""
    seen = bytearray(w * h)
    best = []
    for start in range(w * h):
        if not mask[start] or seen[start]:
            continue
        comp = []
        queue = deque([start])
        seen[start] = 1
        while queue:
            i = queue.popleft()
            comp.append(i)
            x, y = i % w, i // w
            for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                nx, ny = x + dx, y + dy
                if not (0 <= nx < w and 0 <= ny < h):
                    continue
                j = ny * w + nx
                if mask[j] and not seen[j]:
                    seen[j] = 1
                    queue.append(j)
        if len(comp) > len(best):
            best = comp
    out = bytearray(w * h)
    for i in best:
        out[i] = 255
    return out


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit(
            "Использование: make_monochrome.py <исходник 1024x1024> <каталог res>"
        )
    src, res = Path(sys.argv[1]), Path(sys.argv[2])

    im = Image.open(src).convert("RGB")
    if im.size != (1024, 1024):
        raise SystemExit(f"Ожидается квадрат 1024x1024, получено {im.size}")

    w, h = im.size
    px = im.load()

    horizon = find_horizon(px, w, h)

    # Силуэт: ниже горизонта «холодные» пиксели с низкой синевой.
    mask = bytearray(w * h)
    for y in range(horizon, h):
        for x in range(w):
            r, g, b = px[x, y]
            if blueness(r, g, b) < BLUENESS_THRESHOLD and b >= r:
                mask[y * w + x] = 255

    # Срезаем солнечную дорожку над спиной кита.
    bx0, bx1, by1 = REFLECTION_BAND
    for y in range(horizon, by1):
        for x in range(bx0, bx1):
            mask[y * w + x] = 0

    # Заливаем внутренние дыры: всё, что не фон снаружи, — часть силуэта.
    outside = flood_from_border(mask, w, h)
    for i in range(w * h):
        if not mask[i] and not outside[i]:
            mask[i] = 255

    # Оставляем только кита (без мелких бликов-отщепенцев).
    mask = largest_component(mask, w, h)
    silhouette = Image.frombytes("L", (w, h), bytes(mask))

    # Квадрат вокруг bbox с запасом — пропорции не искажаются при ресайзе.
    x0, y0, x1, y1 = silhouette.getbbox()
    side = max(x1 - x0, y1 - y0) + 2 * BBOX_PADDING
    cx, cy = (x0 + x1) // 2, (y0 + y1) // 2
    left, top = cx - side // 2, cy - side // 2
    crop = silhouette.crop((left, top, left + side, top + side))

    # Чуть ужимаем маску и размываем — силуэт получается гладким.
    crop = crop.filter(ImageFilter.MinFilter(3)).filter(
        ImageFilter.GaussianBlur(1.2)
    )
    mono = Image.new("RGBA", crop.size, (255, 255, 255, 0))
    mono.putalpha(crop)

    for density, size in SIZES.items():
        out_dir = res / f"mipmap-{density}"
        out_dir.mkdir(parents=True, exist_ok=True)
        mono.resize((size, size), Image.LANCZOS).save(
            out_dir / "ic_launcher_monochrome.png", optimize=True
        )
    print("Монохромный слой сгенерирован.")


if __name__ == "__main__":
    main()
