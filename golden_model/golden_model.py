import argparse
import glob
import os
import sys
import numpy as np

# quantization
QMIN, QMAX = -127, 127

Q_IN = [7, 5, 5, 5, 5, 5, 5]
Q_W = [7, 0, 8, 8, 8, 0, 6]
Q_OUT = [5, 5, 5, 5, 5, 5, 5]


def quantize(acc, shift):
    q = np.right_shift(acc, shift) # arithmetic shift is floor division
    np.clip(q, QMIN, QMAX, out=q)
    return q.astype(np.int8)


def conv2d(x, w, stride, pad, shift):
    """
    x: int8 (C, H, W)
    w: int8 (O, C, KH, KW)
    y: int8 (O, OH, OW)
    """
    C, H, W = x.shape
    O, _, KH, KW = w.shape

    xp = np.zeros((C, H + 2 * pad, W + 2 * pad), dtype=np.int32)
    xp[:, pad:pad+H, pad:pad+W] = x # set the inner part (without padding to the input map)

    # calculate the output dimensions
    OH = (H + 2 * pad - KH) // stride + 1
    OW = (W + 2 * pad - KW) // stride + 1
    acc = np.zeros((O, OH, OW), dtype=np.int32)

    w32 = w.astype(np.int32)
    for ky in range(KH):
        for kx in range(KW):
            # dot aligned to axis 1 and 0 respectively
            # (O, C) * (C, OH, OW) -> (O, OH, OW)
            acc += np.tensordot(w32[:, :, ky, kx], 
                                xp[:, ky:ky+stride * OH:stride, kx:kx + stride * OW:stride],
                                axes = ([1], [0]))
    return quantize(acc, shift)

def relu(x):
    return np.maximum(x, np.int8(0))

def maxpool_2x2(x):
    C, H, W = x.shape
    return x.reshape(C, H // 2, 2, W // 2, 2).max(axis=(2, 4))

def avgpool(x):
    C, _, _ = x.shape
    # average of each channel
    flat = x.reshape(C, -1).astype(np.int32)
    return np.floor_divide(flat.sum(axis=1), flat.shape[1]).astype(np.int8)

def linear(x, w, shift):
    acc = np.tensordot(w.astype(np.int32), x.astype(np.int32), axes=([1], [0]))
    return quantize(acc, shift)

def check(name, got, expected):
    """
    check between `got` and `expected`
    return the bad count
    """
    got = np.asarray(got, dtype=np.int32).reshape(-1)
    expected = np.asarray(expected, dtype=np.int32).reshape(-1)

    # compare the size
    total = expected.size
    if got.size != total:
        print(f"{name:<26} SIZE MISMATCH: got {got.size}, expected {total}")
        return max(got.size, total)

    # calculate the inequalitites
    bad = np.flatnonzero(got != expected)
    if bad.size == 0:
        print(f"{name:<26} {total:>7} / {total:<7} OK")
        return 0
    print(f"{name:<26} {total - bad.size:>7}/{total:<7} OK "
          f"{bad.size} MISMATCH")
    # print the inequalities
    for k in bad:
        print(f" [{k}] got={got[k]:>4} expected={expected[k]:>4}")
    return int(bad.size)

def run(dir, w1, w2, w3, w4, wf):
    name = os.path.basename(dir)
    bad = 0
    print(f"[{name}]")

    # layer1: conv1 
    # channel 1->32, kernel 5*5, stride 1 padding 2, 32*32 -> 32*32
    x = np.fromfile(os.path.join(dir, "conv1.input.dat"), dtype=np.int8).reshape(1, 32, 32)
    y1 = conv2d(x, w1, stride=1, pad=2, shift=Q_IN[0] + Q_W[0] - Q_OUT[0])
    bad += check("conv1.output", y1, 
                np.fromfile(os.path.join(dir, "conv1.output.dat"), dtype=np.int8))

    # layer2: relu + maxpool -> 16 * 16
    p1 = maxpool_2x2(relu(y1))
    bad += check("conv2.input", p1,
                 np.fromfile(os.path.join(dir, "conv2.input.dat"), dtype=np.int8))

    # layer3: conv2 -> relu
    # chnnel 32 -> 64, kernel 3 * 3, stride1, padding 1, 16*16 -> 16 * 16
    y2 = conv2d(p1, w2, stride=1, pad=1, shift=Q_IN[2] + Q_W[2] - Q_OUT[2])
    bad += check("conv2.output", y2, 
                np.fromfile(os.path.join(dir, "conv2.output.dat"), dtype=np.int8))

    r2 = relu(y2)
    bad += check("conv3.input", r2,
                 np.fromfile(os.path.join(dir, "conv3.input.dat"), dtype=np.int8))

    # layer 4: conv3 -> relu
    # channel 64 * 64 , kernel 3 * 3, stride 2 padding 1, 16 * 16 -> 8 * 8
    y3 = conv2d(r2, w3, stride=2,pad=1, shift = Q_IN[3] + Q_W[3] - Q_OUT[3])
    bad += check("conv3.output", y3, 
                np.fromfile(os.path.join(dir, "conv3.output.dat"), dtype=np.int8))

    r3 = relu(y3)
    bad += check("conv4.input", r3,
                 np.fromfile(os.path.join(dir, "conv4.input.dat"), dtype=np.int8))

    # layer 5: conv4
    # channel 64 -> 128, 3*3, stride 2 padding 1, 8*8 -> 4 * 4
    y4 = conv2d(r3, w4, stride=2, pad=1, shift=Q_IN[4] + Q_W[4] - Q_OUT[4])
    bad += check("conv4.output", y4, 
                np.fromfile(os.path.join(dir, "conv4.output.dat"), dtype=np.int8))

    # layer 6: relu -> avgpool
    # 128 * 4 * 4 -> 128
    a = avgpool(relu(y4))
    bad += check("fc.input", a,
                  np.fromfile(os.path.join(dir, "fc.input.dat"), dtype=np.int8))

    # layer 7: fc
    # 128 -> 10
    out = linear(a, wf, Q_IN[6] + Q_W[6] - Q_OUT[6])
    bad += check("fc.output", out, 
                 np.fromfile(os.path.join(dir, "fc.output.dat"), dtype=np.int8))

    return bad

def main():
    # get data file path
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True)
    args = ap.parse_args()
    param_dir = os.path.join(args.data, "parameters")
    images = sorted(d for d in glob.glob(os.path.join(args.data, "im*")))

    w1 = np.fromfile(os.path.join(param_dir, "conv1.dat"), dtype=np.int8).reshape(32, 1, 5, 5)
    w2 = np.fromfile(os.path.join(param_dir, "conv2.dat"), dtype=np.int8).reshape(64, 32, 3, 3)
    w3 = np.fromfile(os.path.join(param_dir, "conv3.dat"), dtype=np.int8).reshape(64, 64, 3, 3)
    w4 = np.fromfile(os.path.join(param_dir, "conv4.dat"), dtype=np.int8).reshape(128, 64, 3, 3)
    wf = np.fromfile(os.path.join(param_dir, "fc.dat"), dtype=np.int8).reshape(10, 128)

    total_bad = 0
    for im_dir in images:
        total_bad += run(im_dir, w1, w2, w3, w4, wf)
        print()

    if(total_bad == 0):
        print("ALL PASS!")
        return 0
    print(f"FAIL - {total_bad} mismatched values.")
    return 1

if __name__ == "__main__":
    sys.exit(main())
    
