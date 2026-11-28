# Measure where the virtual pointer's red ring landed in a screenshot.
#
#   python .dev/measure-pointer.py <screenshot.png> <targetX> <targetY> [window]
#
# Prints the bounding box, centroid and offset (physical pixels) of the
# strongly red pixels around the target. Used to verify the DPI conversion:
# the ring centre should sit within a couple of pixels of the requested point.

import sys
from PIL import Image

path = sys.argv[1]
target_x = int(sys.argv[2])
target_y = int(sys.argv[3])
window = int(sys.argv[4]) if len(sys.argv) > 4 else 120

image = Image.open(path).convert("RGB")
width, height = image.size
print(f"size {width}x{height}")

pixels = image.load()
reds = []
for y in range(max(0, target_y - window), min(height, target_y + window)):
    for x in range(max(0, target_x - window), min(width, target_x + window)):
        r, g, b = pixels[x, y]
        if r > 170 and g < 100 and b < 100:
            reds.append((x, y))

print(f"red pixels {len(reds)}")
if not reds:
    print("RESULT no-red-ring")
    sys.exit(2)

xs = [p[0] for p in reds]
ys = [p[1] for p in reds]
centroid_x = sum(xs) / len(xs)
centroid_y = sum(ys) / len(ys)
box_center_x = (min(xs) + max(xs)) / 2
box_center_y = (min(ys) + max(ys)) / 2
print(f"bbox {min(xs)},{min(ys)} - {max(xs)},{max(ys)}")
print(f"centroid {centroid_x:.1f},{centroid_y:.1f}")
print(f"bbox-center {box_center_x:.1f},{box_center_y:.1f}")
print(f"offset {box_center_x - target_x:+.1f},{box_center_y - target_y:+.1f}")
print(f"bbox-size {max(xs) - min(xs) + 1}x{max(ys) - min(ys) + 1}")

distance = ((box_center_x - target_x) ** 2 + (box_center_y - target_y) ** 2) ** 0.5
print(f"RESULT {'ok' if distance <= 8 else 'off'} distance={distance:.1f}px")
