"""生成浏览器站点图标（favicon）。

口径：以 site/brand.png（D 字母 + 青色立方体品牌标）为唯一源图，
本脚本只从它派生 favicon.png 与 favicon.ico，保证浏览器标签图标与品牌位一致；
不再在脚本内手绘字符标。brand.png 为随包维护的源图，需先放入 site 目录。
"""
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
SITE = ROOT / "site"
SITE.mkdir(parents=True, exist_ok=True)

BRAND = SITE / "brand.png"
FAV_PNG = SITE / "favicon.png"
FAV_ICO = SITE / "favicon.ico"

ICO_SIZES = [
    (16, 16), (24, 24), (32, 32), (48, 48),
    (64, 64), (128, 128), (256, 256),
]

if not BRAND.exists():
    raise SystemExit(f"缺少品牌源图：{BRAND}（请先把 D 立方标 brand.png 放入 site 目录）")

src = Image.open(BRAND).convert("RGBA")

# 源图近似方形；居中裁成正方形，避免缩放后形变。
w, h = src.size
side = min(w, h)
left, top = (w - side) // 2, (h - side) // 2
src = src.crop((left, top, left + side, top + side))

# favicon.png：128×128 方形。
png_icon = src.resize((128, 128), Image.LANCZOS)
png_icon.save(FAV_PNG, "PNG")

# favicon.ico：多尺寸位图集合。
ico_icon = src.resize((256, 256), Image.LANCZOS)
ico_icon.save(FAV_ICO, sizes=ICO_SIZES)

print("created", FAV_PNG, FAV_ICO)
