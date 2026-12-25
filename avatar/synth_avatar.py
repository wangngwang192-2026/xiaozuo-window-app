import math, subprocess, os
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
S = 480            # output size
SRC = 720          # current.jpg size
FPS, N = 30, 150   # 5s loop
base = Image.open(os.path.join(HERE, 'current.jpg')).convert('RGB').resize((S, S), Image.LANCZOS)
k = S / SRC

# face landmarks in 720 coords (estimated from current.jpg)
EYES = [(300, 195), (410, 195)]
MOUTH = (355, 292)
PIVOT = (355, 260)

def squash_eyes(img, amt):
    """amt 0=open 1=closed: vertically compress each eye patch toward its center line."""
    if amt <= 0.01: return img
    out = img.copy()
    for cx, cy in EYES:
        cx, cy = cx*k, cy*k
        w, h = 27*k, 14*k
        box = (int(cx-w), int(cy-h), int(cx+w), int(cy+h))
        patch = img.crop(box)
        new_h = max(2, int(patch.height * (1 - 0.88*amt)))
        squashed = patch.resize((patch.width, new_h), Image.LANCZOS)
        # fill patch area with skin sampled from just above eye, then paste squashed centered
        skin = img.crop((box[0], int(cy-h-10*k), box[2], int(cy-h-1*k))).resize(patch.size).filter(ImageFilter.GaussianBlur(6))
        mask = Image.new('L', patch.size, 0)
        ImageDraw.Draw(mask).ellipse([0, 0, patch.width, patch.height], fill=255)
        mask = mask.filter(ImageFilter.GaussianBlur(7)).point(lambda v: int(v*min(1.0, amt*1.6)))
        filled = Image.composite(skin, patch, mask)
        filled.paste(squashed, (0, (patch.height-new_h)//2))
        out.paste(Image.composite(filled, out.crop(box), mask), box[:2])
    return out

def open_mouth(img, amt):
    """amt 0=closed 1=open: dark oral cavity + lower lip shifted down."""
    if amt <= 0.01: return img
    out = img.copy()
    cx, cy = MOUTH[0]*k, MOUTH[1]*k
    w, h = 18*k, (2+9*amt)*k
    overlay = Image.new('RGB', out.size, (0, 0, 0))
    draw = ImageDraw.Draw(overlay)
    draw.ellipse([cx-w, cy-h*0.55, cx+w, cy+h], fill=(130, 62, 64))
    mask = Image.new('L', out.size, 0)
    ImageDraw.Draw(mask).ellipse([cx-w, cy-h*0.55, cx+w, cy+h], fill=255)
    mask = mask.filter(ImageFilter.GaussianBlur(2.5))
    out = Image.composite(overlay, out, mask)
    # lower lip/jaw patch shifted down
    shift = int(round(7*amt*k))
    if shift:
        box = (int(cx-34*k), int(cy+4*k), int(cx+34*k), int(cy+34*k))
        patch = img.crop(box)
        m = Image.new('L', patch.size, 0)
        ImageDraw.Draw(m).ellipse([0, 0, patch.width, patch.height], fill=255)
        m = m.filter(ImageFilter.GaussianBlur(5))
        region = out.crop((box[0], box[1]+shift, box[2], box[3]+shift))
        out.paste(Image.composite(patch, region, m), (box[0], box[1]+shift))
    return out

def transform(img, scale, angle, dx, dy):
    cx, cy = PIVOT[0]*k, PIVOT[1]*k
    big = int(S*max(scale, 1.0)) + 60
    canvas = Image.new('RGB', (big, big), (246, 243, 238))
    scaled = img.resize((int(S*scale), int(S*scale)), Image.LANCZOS)
    canvas.paste(scaled, ((big-int(S*scale))//2, (big-int(S*scale))//2))
    pcx = (big-S*scale)/2 + cx*scale
    pcy = (big-S*scale)/2 + cy*scale
    if angle:
        canvas = canvas.rotate(angle, resample=Image.BICUBIC, center=(pcx, pcy), fillcolor=(246, 243, 238))
    ox = int(round((big-S)/2 - dx)); oy = int(round((big-S)/2 - dy))
    return canvas.crop((ox, oy, ox+S, oy+S))

def blink(t, centers):
    a = 0.0
    for c in centers:
        if abs(t-c) < 0.11:
            a = max(a, 0.5*(1+math.cos(math.pi*(t-c)/0.11)))
    return a

def frame(t, mode):
    if mode == 'idle':
        b = blink(t, [1.2, 2.9, 4.4]); m = 0.0
        br = math.sin(2*math.pi*2*t/5); sway = math.sin(2*math.pi*t/5)
        angle, scale, dx, dy = 1.2*sway, 1.012+0.006*br, 2.5*sway, 3.0*br
    elif mode == 'listen':
        b = blink(t, [1.7, 3.8]); m = 0.0
        hump = 0.5*(1-math.cos(2*math.pi*t/5))
        nod = max(0.0, math.sin(2*math.pi*3*t/5))**3 * hump
        angle = 2.8*hump; scale = 1.0+0.04*hump; dx = -7*hump; dy = 6*hump+3*nod
    else:
        b = blink(t, [1.0, 2.6, 4.2])
        osc = 0.55*math.sin(2*math.pi*7*t/5)+0.3*math.sin(2*math.pi*11*t/5+1.3)+0.25*math.sin(2*math.pi*3*t/5+0.5)
        m = min(1.0, max(0.0, 0.45+0.6*osc))
        bob = math.sin(2*math.pi*4*t/5+0.4)
        angle = 0.8*math.sin(2*math.pi*2*t/5)+0.25*bob
        scale = 1.014+0.004*math.sin(2*math.pi*2*t/5)
        dx = 2.0*math.sin(2*math.pi*2*t/5+0.8); dy = 3.0*bob
    img = open_mouth(squash_eyes(base, b), m)
    return transform(img, scale, angle, dx, dy)

for mode in ['idle', 'listen', 'speak']:
    out = os.path.join(HERE, f'{mode}.mp4')
    cmd = ['ffmpeg', '-y', '-v', 'error', '-f', 'rawvideo', '-pix_fmt', 'rgb24',
           '-s', f'{S}x{S}', '-r', str(FPS), '-i', '-',
           '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-crf', '20', '-preset', 'medium',
           '-movflags', '+faststart', out]
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE)
    for i in range(N):
        p.stdin.write(frame(i/FPS, mode).tobytes())
    p.stdin.close(); p.wait()
    print(mode, os.path.getsize(out))
# check frames: blink closed + mouth open
frame(1.2, 'idle').save('/tmp/check-blink.jpg')
frame(0.36, 'speak').save('/tmp/check-speak.jpg')
print('done')
