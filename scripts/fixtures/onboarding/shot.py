"""Reads a window screenshot of the setup.

shot.py swing <png>            height in points of the white line on the stage
shot.py paper <png>            "light" or "dark", the colour of the page
shot.py stage <png>            "blue" or "paper", the right half
"""
import sys
from PIL import Image

image = Image.open(sys.argv[2]).convert("RGB")
scale = image.width / 960


def at(x, y):
    return image.getpixel((int(x * scale), int(y * scale)))


if sys.argv[1] == "swing":
    rows = [
        y
        for y in range(150, 500)
        if any(min(at(x, y)) > 225 for x in range(470, 930, 3))
    ]
    print(max(rows) - min(rows) + 1 if rows else 0)
elif sys.argv[1] == "paper":
    print("light" if sum(at(20, 600)) > 600 else "dark" if sum(at(20, 600)) < 150 else at(20, 600))
elif sys.argv[1] == "stage":
    r, g, b = at(930, 20)
    print("blue" if b - r > 100 else "paper")
