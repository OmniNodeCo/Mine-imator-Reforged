#!/usr/bin/env python3
"""video_to_bvh.py - convert a video of a moving person into a BVH motion
capture file for Mine-imator Reforged's motion capture import.

The person is tracked with MediaPipe Pose (33 landmarks, 3D world
coordinates in meters around the hip center). Those points are turned
into a Mixamo-convention BVH skeleton (Hips/Spine/Spine1/Spine2/Neck/
Head, shoulders, arms, forearms, hands, legs, shins, feet, toes) whose
per-frame joint rotations reproduce the observed body geometry. The
resulting .bvh goes straight into File > Import motion capture.

Usage:
    python3 Tools/video_to_bvh.py clip.mp4
    python3 Tools/video_to_bvh.py clip.mp4 -o walk.bvh --start 2 --end 8
    python3 Tools/video_to_bvh.py clip.mp4 --every 2   # halve the framerate
    python3 Tools/video_to_bvh.py --self-test          # no deps needed

Dependencies (only for converting, not for --self-test):
    pip install "mediapipe==0.10.*" opencv-python-headless

Notes and limits:
    * One person per video - the tracker locks onto the most visible
      one. Crop or trim the clip to the person you want.
    * The motion is imported IN PLACE: MediaPipe's 3D points are
      relative to the person's hips, so global travel through the
      scene is not captured (walking shows as walking on a treadmill).
    * Frame timing keeps the video's real duration; Mine-imator's
      import rescales it onto the project tempo anyway.
    * Dark, blurry or heavily occluded footage degrades the pose -
      run on the clearest section you have.
"""

import argparse
import math
import os
import sys

# ---------------------------------------------------------------------------
# MediaPipe Pose landmark indices (anatomical left/right)
# ---------------------------------------------------------------------------

LM = {
    "nose": 0, "ear_l": 7, "ear_r": 8,
    "sho_l": 11, "sho_r": 12, "elb_l": 13, "elb_r": 14,
    "wri_l": 15, "wri_r": 16,
    "hip_l": 23, "hip_r": 24, "kne_l": 25, "kne_r": 26,
    "ank_l": 27, "ank_r": 28, "toe_l": 31, "toe_r": 32,
}

# ---------------------------------------------------------------------------
# BVH skeleton: names, parents, and the T-pose rest positions (cm, Y up,
# +Z forward, +X = the person's LEFT side - Mixamo convention). A joint's
# offset is rest(child) - rest(parent), expressed in the parent's frame,
# and every rest joint frame is axis-aligned to the world.
# ---------------------------------------------------------------------------

SKEL = [
    # (name, parent, rest position [cm])
    ("Hips",          None,  (0.0, 0.0, 0.0)),
    ("Spine",         "Hips",        (0.0, 9.0, 0.0)),
    ("Spine1",        "Spine",       (0.0, 19.0, 0.0)),
    ("Spine2",        "Spine1",      (0.0, 30.0, 0.0)),
    ("Neck",          "Spine2",      (0.0, 36.0, 0.0)),
    ("Head",          "Neck",        (0.0, 43.0, 0.0)),
    ("LeftShoulder",  "Spine2",      (2.0, 34.0, 0.0)),
    ("LeftArm",       "LeftShoulder",  (17.0, 34.0, 0.0)),
    ("LeftForeArm",   "LeftArm",     (45.0, 34.0, 0.0)),
    ("LeftHand",      "LeftForeArm", (73.0, 34.0, 0.0)),
    ("RightShoulder", "Spine2",      (-2.0, 34.0, 0.0)),
    ("RightArm",      "RightShoulder", (-17.0, 34.0, 0.0)),
    ("RightForeArm",  "RightArm",    (-45.0, 34.0, 0.0)),
    ("RightHand",     "RightForeArm", (-73.0, 34.0, 0.0)),
    ("LeftUpLeg",     "Hips",        (9.0, -1.0, 0.0)),
    ("LeftLeg",       "LeftUpLeg",   (9.0, -43.0, 0.0)),
    ("LeftFoot",      "LeftLeg",     (9.0, -85.0, 0.0)),
    ("LeftToeBase",   "LeftFoot",    (9.0, -92.0, 15.0)),
    ("RightUpLeg",    "Hips",        (-9.0, -1.0, 0.0)),
    ("RightLeg",      "RightUpLeg",  (-9.0, -43.0, 0.0)),
    ("RightFoot",     "RightLeg",    (-9.0, -85.0, 0.0)),
    ("RightToeBase",  "RightFoot",   (-9.0, -92.0, 15.0)),
]

END_SITES = {  # leaf terminators (name -> (parent, offset [cm]))
    "HeadTop":      ("Head", (0.0, 11.0, 0.0)),
    "LeftHandEnd":  ("LeftHand", (0.0, 0.0, 8.0)),
    "RightHandEnd": ("RightHand", (0.0, 0.0, 8.0)),
    "LeftToeEnd":   ("LeftToeBase", (0.0, -1.0, 8.0)),
    "RightToeEnd":  ("RightToeBase", (0.0, -1.0, 8.0)),
}

NAMES = [s[0] for s in SKEL]
PARENT = {s[0]: s[1] for s in SKEL}
REST = {s[0]: s[2] for s in SKEL}

# ---------------------------------------------------------------------------
# Small vector / matrix helpers (row-major 3x3, plain lists - no numpy
# needed for the math; MediaPipe/OpenCV are only used to read the video).
# ---------------------------------------------------------------------------

def vsub(a, b):
    return [a[0] - b[0], a[1] - b[1], a[2] - b[2]]

def vadd(a, b):
    return [a[0] + b[0], a[1] + b[1], a[2] + b[2]]

def vscale(a, s):
    return [a[0] * s, a[1] * s, a[2] * s]

def vdot(a, b):
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]

def vcross(a, b):
    return [a[1] * b[2] - a[2] * b[1],
            a[2] * b[0] - a[0] * b[2],
            a[0] * b[1] - a[1] * b[0]]

def vlen(a):
    return math.sqrt(vdot(a, a))

def vnorm(a):
    l = vlen(a)
    if l < 1e-9:
        return None
    return [a[0] / l, a[1] / l, a[2] / l]

def vlerp(a, b, t):
    return [a[0] + (b[0] - a[0]) * t,
            a[1] + (b[1] - a[1]) * t,
            a[2] + (b[2] - a[2]) * t]

def mat_mul(a, b):
    return [a[0]*b[0] + a[1]*b[3] + a[2]*b[6],
            a[0]*b[1] + a[1]*b[4] + a[2]*b[7],
            a[0]*b[2] + a[1]*b[5] + a[2]*b[8],
            a[3]*b[0] + a[4]*b[3] + a[5]*b[6],
            a[3]*b[1] + a[4]*b[4] + a[5]*b[7],
            a[3]*b[2] + a[4]*b[5] + a[5]*b[8],
            a[6]*b[0] + a[7]*b[3] + a[8]*b[6],
            a[6]*b[1] + a[7]*b[4] + a[8]*b[7],
            a[6]*b[2] + a[7]*b[5] + a[8]*b[8]]

def mat_t(a):
    return [a[0], a[3], a[6], a[1], a[4], a[7], a[2], a[5], a[8]]

def mat_vec(m, v):
    return [m[0]*v[0] + m[1]*v[1] + m[2]*v[2],
            m[3]*v[0] + m[4]*v[1] + m[5]*v[2],
            m[6]*v[0] + m[7]*v[1] + m[8]*v[2]]

def mat_cols(m):
    """Matrix columns as vectors (the images of x, y, z basis vectors)."""
    return ([m[0], m[3], m[6]], [m[1], m[4], m[7]], [m[2], m[5], m[8]])

def mat_from_cols(x, y, z):
    return [x[0], y[0], z[0],
            x[1], y[1], z[1],
            x[2], y[2], z[2]]

def axis_rot(axis, deg):
    """Same convention as mocap_read_bvh/joint_world: L = Rz Rx Ry for
    the 'ZXY' order used in this file's channels."""
    c, s = math.cos(math.radians(deg)), math.sin(math.radians(deg))
    if axis == "X":
        return [1, 0, 0, 0, c, -s, 0, s, c]
    if axis == "Y":
        return [c, 0, s, 0, 1, 0, -s, 0, c]
    return [c, -s, 0, s, c, 0, 0, 0, 1]

def rot_align(a, b):
    """Minimal proper rotation taking unit vector a to unit vector b."""
    c = vdot(a, b)
    if c > 1.0 - 1e-12:
        return [1, 0, 0, 0, 1, 0, 0, 0, 1]
    if c < -1.0 + 1e-12:
        # 180 degrees: any axis perpendicular to a
        n = vcross(a, [0.0, 0.0, 1.0])
        if vdot(n, n) < 1e-6:
            n = vcross(a, [1.0, 0.0, 0.0])
        n = vnorm(n)
        return mat_from_axis(n, 180.0)
    ax = vnorm(vcross(a, b))
    return mat_from_axis(ax, math.degrees(math.acos(max(-1.0, min(1.0, c)))))

def mat_from_axis(axis, deg):
    """Rodrigues rotation about a unit axis."""
    x, y, z = axis
    r = math.radians(deg)
    c, s = math.cos(r), math.sin(r)
    t = 1.0 - c
    return [t*x*x + c,    t*x*y - s*z, t*x*z + s*y,
            t*x*y + s*z,  t*y*y + c,   t*y*z - s*x,
            t*x*z - s*y,  t*y*z + s*x, t*z*z + c]

def frame_from_up_lat(up, lat):
    """Orientation whose +Y is `up` and whose +X is `lat` projected
    perpendicular to up (the rest skeleton has +Y = up, +X = lateral)."""
    y = vnorm(up)
    if y is None:
        return None
    lx = vdot(lat, y)
    x = vnorm(vsub(lat, vscale(y, lx)))
    if x is None:
        # lateral parallel to up: pick any perpendicular x
        n = vcross(y, [0.0, 0.0, 1.0])
        if vdot(n, n) < 1e-6:
            n = vcross(y, [1.0, 0.0, 0.0])
        x = vnorm(n)
    z = vcross(x, y)
    return mat_from_cols(x, y, z)

def decompose_zxy(m):
    """Angles (z, x, y) in degrees with
    m = axis_rot('Z', z) * axis_rot('X', x) * axis_rot('Y', y),
    matching joint_world's composition for the channel order
    'Zrotation Xrotation Yrotation'."""
    sx = max(-1.0, min(1.0, m[7]))
    x = math.asin(sx)
    cx = math.cos(x)
    if abs(cx) > 1e-6:
        y = math.atan2(-m[6], m[8])
        z = math.atan2(-m[1], m[4])
    else:
        # gimbal: x = +-90, y and z share the same axis
        y = 0.0
        z = math.atan2(m[3], m[0]) if sx > 0 else math.atan2(-m[3], m[0])
    return [math.degrees(z), math.degrees(x), math.degrees(y)]

def compose_zxy(z, x, y):
    return mat_mul(axis_rot("Z", z), mat_mul(axis_rot("X", x), axis_rot("Y", y)))

# ---------------------------------------------------------------------------
# Landmarks -> observed body points (BVH world: cm, Y up, proper mapping
# (x, -y, -z) from MediaPipe's (x right, y down, z toward camera), which
# preserves the person's chirality)
# ---------------------------------------------------------------------------

def observed_points(wl):
    """The joint anchor points + guide points derived from one frame's
    world landmarks (dict index -> (x, y, z) already in BVH cm)."""
    def p(name):
        q = wl[LM[name]]
        return [q.x * 100.0, -q.y * 100.0, -q.z * 100.0]

    pts = {name: p(name) for name in
           ("sho_l", "sho_r", "elb_l", "elb_r", "wri_l", "wri_r",
            "hip_l", "hip_r", "kne_l", "kne_r",
            "ank_l", "ank_r", "toe_l", "toe_r",
            "nose", "ear_l", "ear_r")}

    pts["hip_c"] = vscale(vadd(pts["hip_l"], pts["hip_r"]), 0.5)
    pts["sho_mid"] = vscale(vadd(pts["sho_l"], pts["sho_r"]), 0.5)
    pts["ear_mid"] = vscale(vadd(pts["ear_l"], pts["ear_r"]), 0.5)

    # Torso guide points along the hips -> shoulders line
    pts["spine"] = vlerp(pts["hip_c"], pts["sho_mid"], 0.22)
    pts["spine1"] = vlerp(pts["hip_c"], pts["sho_mid"], 0.48)
    pts["spine2"] = vlerp(pts["hip_c"], pts["sho_mid"], 0.82)
    pts["neck"] = vlerp(pts["sho_mid"], pts["ear_mid"], 0.35)
    pts["head"] = pts["ear_mid"]
    return pts

def joint_world_rotations(pts):
    """World orientation of every skeleton joint from the observed points.
    Multi-child joints (Hips, Spine2) get an up+lateral frame (captures
    twist); single-bone joints get the minimal rotation aligning their
    rest bone direction with the observed one; leaves inherit or are
    synthesized (Head from up + forward)."""
    W = {}

    # Hips: +Y = toward the spine, +X = toward the left hip
    W["Hips"] = frame_from_up_lat(vsub(pts["spine"], pts["hip_c"]),
                                  vsub(pts["hip_l"], pts["hip_r"]))
    # Spine chain: bones point up (+Y at rest)
    W["Spine"] = rot_align([0.0, 1.0, 0.0], vnorm(vsub(pts["spine1"], pts["spine"])) or [0, 1, 0])
    W["Spine1"] = rot_align([0.0, 1.0, 0.0], vnorm(vsub(pts["spine2"], pts["spine1"])) or [0, 1, 0])
    # Chest: +Y = toward the neck, +X = toward the left shoulder (twist!)
    W["Spine2"] = frame_from_up_lat(vsub(pts["neck"], pts["spine2"]),
                                     vsub(pts["sho_l"], pts["sho_r"]))
    W["Neck"] = rot_align([0.0, 1.0, 0.0], vnorm(vsub(pts["head"], pts["neck"])) or [0, 1, 0])

    # Head: synthesized from up (neck -> ears) and forward (ears -> nose)
    up = vnorm(vsub(pts["head"], pts["neck"])) or [0.0, 1.0, 0.0]
    fwd = vsub(pts["nose"], pts["head"])
    f = vnorm(vsub(fwd, vscale(up, vdot(fwd, up))))
    if f is None:
        f = [0.0, 0.0, 1.0]
    x = vnorm(vcross(up, f)) or [1.0, 0.0, 0.0]
    W["Head"] = mat_from_cols(x, up, f)

    for side, sgn in (("Left", 1.0), ("Right", -1.0)):
        sho = pts["sho_l" if side == "Left" else "sho_r"]
        elb = pts["elb_l" if side == "Left" else "elb_r"]
        wri = pts["wri_l" if side == "Left" else "wri_r"]
        # Clavicle: +X (left) / -X (right) at rest -> chest to shoulder
        W[side + "Shoulder"] = rot_align([sgn, 0.0, 0.0],
                                         vnorm(vsub(sho, pts["spine2"])) or [sgn, 0, 0])
        # Upper arm: rest T-pose direction +/-X
        W[side + "Arm"] = rot_align([sgn, 0.0, 0.0], vnorm(vsub(elb, sho)) or [sgn, 0, 0])
        W[side + "ForeArm"] = rot_align([sgn, 0.0, 0.0], vnorm(vsub(wri, elb)) or [sgn, 0, 0])
        W[side + "Hand"] = W[side + "ForeArm"]

        hip = pts["hip_l" if side == "Left" else "hip_r"]
        kne = pts["kne_l" if side == "Left" else "kne_r"]
        ank = pts["ank_l" if side == "Left" else "ank_r"]
        toe = pts["toe_l" if side == "Left" else "toe_r"]
        # Legs: bones point down (-Y at rest)
        W[side + "UpLeg"] = rot_align([0.0, -1.0, 0.0], vnorm(vsub(kne, hip)) or [0, -1, 0])
        W[side + "Leg"] = rot_align([0.0, -1.0, 0.0], vnorm(vsub(ank, kne)) or [0, -1, 0])
        # Foot: rest ankle -> toe direction (forward and down)
        rest_toe = vnorm([0.0, -7.0, 15.0])
        W[side + "Foot"] = rot_align(rest_toe, vnorm(vsub(toe, ank)) or [0.0, -7.0, 15.0])
        W[side + "ToeBase"] = W[side + "Foot"]

    return W

def scale_rest(pts):
    """Uniform scale of the rest skeleton to the observed torso size."""
    obs = vlen(vsub(pts["sho_mid"], pts["hip_c"]))
    rest = vlen(vsub(REST["Spine2"], REST["Hips"])) + \
        vlen(vsub(REST["Neck"], REST["Spine2"]))
    obs_full = vlen(vsub(pts["neck"], pts["hip_c"]))
    if obs_full < 1e-6:
        return 1.0
    return max(0.6, min(1.6, obs_full / rest))

# ---------------------------------------------------------------------------
# BVH writing
# ---------------------------------------------------------------------------

HEADER_TOP = "HIERARCHY"

def write_bvh(frames_data, ftime, scale):
    """frames_data: list of dicts name -> [z, x, y] degrees (local).
    Returns the BVH text. Offsets are rest positions scaled by `scale`."""
    out = [HEADER_TOP]
    out.append("ROOT Hips")
    out.append("{")
    out.append("\tOFFSET 0.0 0.0 0.0")
    out.append("\tCHANNELS 6 Xposition Yposition Zposition "
               "Zrotation Xrotation Yrotation")

    def rest_offset(child, parent):
        off = vsub(vscale(REST[child], scale), vscale(REST[parent], scale))
        return "%.2f %.2f %.2f" % tuple(off)

    def emit(name, indent):
        pad = "\t" * indent
        out.append(pad + "JOINT " + name)
        out.append(pad + "{")
        out.append(pad + "\tOFFSET " + rest_offset(name, PARENT[name]))
        out.append(pad + "\tCHANNELS 3 Zrotation Xrotation Yrotation")

        kids = [n for n in NAMES if PARENT[n] == name]
        ends = [e for e, (par, _) in END_SITES.items() if par == name]
        for k in kids:
            emit(k, indent + 1)
        for e in ends:
            par, off = END_SITES[e]
            out.append(pad + "\tEnd Site")
            out.append(pad + "\t{")
            out.append(pad + "\t\tOFFSET %.2f %.2f %.2f" % tuple(vscale(off, scale)))
            out.append(pad + "\t}")
        out.append(pad + "}")

    for k in [n for n in NAMES if PARENT[n] == "Hips"]:
        emit(k, 1)
    out.append("}")
    out.append("MOTION")
    out.append("Frames: %d" % len(frames_data))
    out.append("Frame Time: %.6f" % ftime)

    for fr in frames_data:
        vals = ["%.2f" % v for v in fr.get("__pos", [0.0, 0.0, 0.0])]
        vals += ["%.3f" % v for v in fr["Hips"]]
        for n in NAMES[1:]:
            vals += ["%.3f" % v for v in fr[n]]
        out.append(" ".join(vals))
    return "\n".join(out) + "\n"

# ---------------------------------------------------------------------------
# Conversion pipeline
# ---------------------------------------------------------------------------

def convert_points(frames_pts, scale, ftime):
    """frames_pts: list of observed_points dicts. Returns BVH text and a
    validation report (FK reconstruction error against the inputs)."""
    W0 = joint_world_rotations(frames_pts[0])
    sc = scale or scale_rest(frames_pts[0])

    frames_data = []
    for pts in frames_pts:
        W = joint_world_rotations(pts)
        fr = {}
        for n in NAMES:
            if PARENT[n] is None:
                L = W[n] if W.get(n) else W0.get(n) or [1, 0, 0, 0, 1, 0, 0, 0, 1]
            else:
                pw = W.get(PARENT[n]) or [1, 0, 0, 0, 1, 0, 0, 0, 1]
                w = W.get(n) or [1, 0, 0, 0, 1, 0, 0, 0, 1]
                L = mat_mul(mat_t(pw), w)
            fr[n] = decompose_zxy(L)
        # Root motion: the observed hip center. MediaPipe world points
        # are hip-centered, so for real video this is ~0 (in-place
        # motion); it keeps the frame-to-frame travel for synthetic
        # input and gives the import a true scale reference.
        fr["__pos"] = pts["hip_c"]
        frames_data.append(fr)

    text = write_bvh(frames_data, ftime, sc)
    report = validate_fk(text, frames_pts)
    return text, report

def validate_fk(text, frames_pts):
    """Re-run forward kinematics over the emitted channel data (the same
    math mocap_read_bvh + mocap_apply use) and compare the reconstructed
    anchor positions with the observed landmark points."""
    # Minimal parser of our own output (the real import path is covered
    # by the fixture tests in mocap_reference.py)
    lines = text.strip().split("\n")
    motion = []
    ftime = 0.0
    frames_hdr = 0
    in_motion = False
    for ln in lines:
        if ln.startswith("Frame Time:"):
            ftime = float(ln.split(":")[1])
        elif ln.startswith("Frames:"):
            frames_hdr = int(ln.split(":")[1])
        elif in_motion and ln and ln[0].isdigit() or (in_motion and ln[:1] == "-"):
            motion += [float(t) for t in ln.split()]
        if ln.startswith("MOTION"):
            in_motion = True

    offs = {}
    # offsets from the text (skipping End Site blocks, whose offsets
    # do not belong to the joint they follow)
    cur = None
    in_endsite = 0
    for ln in lines:
        s = ln.strip()
        if s == "End Site":
            in_endsite += 1
        elif s == "{":
            if in_endsite:
                in_endsite += 1
        elif s == "}":
            if in_endsite:
                in_endsite -= 1
        elif in_endsite == 0 and s.startswith("OFFSET"):
            if cur:
                offs[cur] = [float(t) for t in s.split()[1:4]]
        elif s.startswith("ROOT") or s.startswith("JOINT"):
            cur = s.split()[1]
        elif s.startswith("MOTION"):
            break
    totalch = 6 + 3 * (len(NAMES) - 1)
    frames = min(frames_hdr, len(motion) // totalch)

    errors = []
    per_joint = {}
    order = ["Hips"] + [n for n in NAMES[1:]]
    for f in range(frames):
        base = f * totalch
        pos = {}
        rot = {}
        for i, n in enumerate(order):
            if i == 0:
                pos[n] = [motion[base], motion[base + 1], motion[base + 2]]
                ai = base + 3
            else:
                ai = base + 6 + 3 * (i - 1)
            L = compose_zxy(motion[ai], motion[ai + 1], motion[ai + 2])
            if PARENT[n] is None:
                rot[n] = L
            else:
                rot[n] = mat_mul(rot[PARENT[n]], L)
                p = vadd(pos[PARENT[n]], mat_vec(rot[PARENT[n]],
                                                 offs.get(n, [0, 0, 0])))
                pos[n] = p
        pts = frames_pts[f]
        check = {
            "Spine": pts["spine"], "Spine1": pts["spine1"],
            "Spine2": pts["spine2"], "Neck": pts["neck"], "Head": pts["head"],
            "LeftArm": pts["sho_l"], "LeftForeArm": pts["elb_l"],
            "LeftHand": pts["wri_l"], "RightArm": pts["sho_r"],
            "RightForeArm": pts["elb_r"], "RightHand": pts["wri_r"],
            "LeftUpLeg": pts["hip_l"], "LeftLeg": pts["kne_l"],
            "LeftFoot": pts["ank_l"], "RightUpLeg": pts["hip_r"],
            "RightLeg": pts["kne_r"], "RightFoot": pts["ank_r"],
        }
        for n, target in check.items():
            e = vlen(vsub(pos[n], target))
            errors.append(e)
            per_joint.setdefault(n, []).append(e)
    if not errors:
        return {"median": -1, "max": -1, "frames": 0}
    errors.sort()
    med = errors[len(errors) // 2]
    return {"median": med, "max": errors[-1],
            "frames": frames, "worst_joint": max(per_joint, key=lambda k: max(per_joint[k]))}

def smooth_points(frames_pts, alpha):
    """Exponential smoothing per landmark point."""
    if alpha >= 1.0 or not frames_pts:
        return frames_pts
    out = [frames_pts[0]]
    prev = dict(frames_pts[0])
    for pts in frames_pts[1:]:
        cur = {}
        for k, v in pts.items():
            pv = prev.get(k, v)
            cur[k] = [pv[i] + (v[i] - pv[i]) * (1.0 - alpha) for i in range(3)]
        out.append(cur)
        prev = cur
    return out

def read_video_poses(path, args):
    """Run MediaPipe Pose over the video; returns (fps, frames of
    observed_points)."""
    import cv2
    import mediapipe as mp

    cap = cv2.VideoCapture(path)
    if not cap.isOpened():
        sys.exit("error: cannot open video: %s" % path)
    fps = cap.get(cv2.CAP_PROP_FPS)
    if fps <= 1e-3:
        fps = 30.0
    total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))

    start_f = int(round(args.start * fps))
    end_f = int(round(args.end * fps * 1)) if args.end else total
    every = max(1, args.every)

    mp_pose = mp.solutions.pose
    with mp_pose.Pose(static_image_mode=False, model_complexity=args.model,
                      smooth_landmarks=True) as pose:
        frames_pts = []
        last = None
        detected = 0
        f = 0
        skipped = 0
        while True:
            ok, frame = cap.read()
            if not ok or f >= end_f:
                break
            if f >= start_f and (f - start_f) % every == 0:
                res = pose.process(cv2.cvtColor(frame, cv2.COLOR_BGR2RGB))
                pts = None
                if res.pose_world_landmarks:
                    wl = res.pose_world_landmarks.landmark
                    core = [LM[k] for k in
                            ("sho_l", "sho_r", "hip_l", "hip_r",
                             "kne_l", "kne_r", "ank_l", "ank_r")]
                    vis = sum(wl[i].visibility for i in core) / len(core)
                    if vis >= args.min_visibility:
                        pts = observed_points(wl)
                if pts is None:
                    if last is not None:
                        frames_pts.append(dict(last))
                        skipped += 1
                else:
                    frames_pts.append(pts)
                    last = pts
                    detected += 1
            f += 1
    cap.release()

    if detected == 0:
        sys.exit("error: no usable pose found in %s (is a person clearly "
                 "visible?)" % path)
    if skipped:
        print("note: %d frame(s) without a usable pose were frozen at the "
              "last good one" % skipped, file=sys.stderr)

    eff_fps = fps / every
    return eff_fps, frames_pts

# ---------------------------------------------------------------------------
# Self-test (no external dependencies)
# ---------------------------------------------------------------------------

def synthetic_walk(frames):
    """A procedural walking person: hip sway, knee flexion, arm swing.
    Returns a list of observed_points-style dicts (BVH cm coords).
    Proportions follow the rest skeleton so the rigid-bone FK can
    reconstruct positions exactly (directions are what matter)."""
    out = []
    hip_y = 90.0
    for f in range(frames):
        t = f * (2.0 * math.pi / 48.0)
        sway = 4.0 * math.sin(t)
        dip = 2.0 * math.sin(2.0 * t)
        hip_c = [sway, hip_y - dip, 0.0]
        pelvis_roll = 6.0 * math.sin(t + 0.5)
        hip_l = [hip_c[0] + 9.0 * math.cos(math.radians(pelvis_roll)),
                 hip_c[1] - 1.0, 3.0 * math.sin(t)]
        hip_r = [hip_c[0] - 9.0 * math.cos(math.radians(pelvis_roll)),
                 hip_c[1] + 1.0, -3.0 * math.sin(t)]

        lean = [0.0, 33.0, 2.0]
        sho_mid = vadd(hip_c, lean)
        sho_l = [sho_mid[0] + 17.0, sho_mid[1] + 1.0, sho_mid[2] + 1.5]
        sho_r = [sho_mid[0] - 17.0, sho_mid[1] - 1.0, sho_mid[2] - 1.5]

        # spine points follow the rest skeleton's heights (plus lean)
        spine = vadd(hip_c, [0.0, 9.0, 0.6])
        spine1 = vadd(hip_c, [0.0, 19.0, 1.1])
        spine2 = vadd(hip_c, [0.0, 30.0, 1.5])
        ear_mid = [sho_mid[0], sho_mid[1] + 10.0, sho_mid[2] + 1.0]
        neck = vadd(hip_c, [0.0, 36.0, 1.7])
        nose = [ear_mid[0], ear_mid[1] + 3.0, ear_mid[2] + 9.0]
        ear_l = [ear_mid[0] + 7.0, ear_mid[1], ear_mid[2]]
        ear_r = [ear_mid[0] - 7.0, ear_mid[1], ear_mid[2]]

        thigh, shin, ulen, flen = 42.0, 42.0, 28.0, 28.0

        def leg(hip, phase):
            # thigh swings forward/back; shin folds behind the swing
            ang = 22.0 * math.sin(t + phase)
            kne = [hip[0], hip[1] - thigh, hip[2] + 10.0 * math.sin(math.radians(ang))]
            fold = 15.0 + 30.0 * max(0.0, -math.sin(t + phase))
            ank = [kne[0] - 2.0 * math.sin(math.radians(fold)),
                   kne[1] - shin * math.cos(math.radians(fold * 0.6)),
                   kne[2] + 10.0 * math.sin(math.radians(ang - fold)) - 4.0]
            toe = [ank[0] + 2.0, ank[1] - 7.0, ank[2] + 14.0]
            return kne, ank, toe

        kne_l, ank_l, toe_l = leg(hip_l, 0.0)
        kne_r, ank_r, toe_r = leg(hip_r, math.pi)

        def arm(sho, phase):
            swing = 18.0 * math.sin(t + phase)
            elb = [sho[0] + 4.0 * math.sin(math.radians(swing)),
                   sho[1] - ulen, sho[2] + 3.0 * math.sin(math.radians(swing))]
            wri = [elb[0] + 3.0 * math.sin(math.radians(swing)),
                   elb[1] - flen - 2.0 * math.sin(math.radians(swing)),
                   elb[2] + 2.0]
            return elb, wri

        elb_l, wri_l = arm(sho_l, math.pi)
        elb_r, wri_r = arm(sho_r, 0.0)

        out.append({
            "sho_l": sho_l, "sho_r": sho_r, "elb_l": elb_l, "elb_r": elb_r,
            "wri_l": wri_l, "wri_r": wri_r,
            "hip_l": hip_l, "hip_r": hip_r, "kne_l": kne_l, "kne_r": kne_r,
            "ank_l": ank_l, "ank_r": ank_r, "toe_l": toe_l, "toe_r": toe_r,
            "nose": nose, "ear_l": ear_l, "ear_r": ear_r,
            "hip_c": hip_c, "sho_mid": sho_mid, "ear_mid": ear_mid,
            "spine": spine, "spine1": spine1, "spine2": spine2,
            "neck": neck, "head": ear_mid,
        })
    return out

def self_test():
    ok = True

    # 1. Euler decomposition round-trip on random rotations
    import random
    random.seed(7)
    worst = 0.0
    for _ in range(500):
        # random rotation = align random a to random b
        def rnd():
            v = [random.gauss(0, 1) for _ in range(3)]
            n = vnorm(v)
            return n or [1.0, 0.0, 0.0]
        m = rot_align(rnd(), rnd())
        z, x, y = decompose_zxy(m)
        r = compose_zxy(z, x, y)
        err = 0.0
        for i in range(9):
            err = max(err, abs(m[i] - r[i]))
        worst = max(worst, err)
    print("euler zxy round-trip: 500 rotations, worst element error %.2e: %s"
          % (worst, "OK" if worst < 1e-6 else "FAIL"))
    ok = ok and worst < 1e-6

    # 2. rot_align correctness
    a, b = [1.0, 0.0, 0.0], [0.0, 1.0, 0.0]
    m = rot_align(a, b)
    got = mat_vec(m, a)
    err = vlen(vsub(got, b))
    print("rot_align: x->y maps exactly: %s" % ("OK" if err < 1e-9 else "FAIL"))
    ok = ok and err < 1e-9

    # 3. frame_from_up_lat: +Y = up, +X ~ lateral, orthonormal, det +1
    up = vnorm([0.2, 1.0, 0.1])
    lat = vnorm([1.0, -0.1, 0.3])
    m = frame_from_up_lat(up, lat)
    x, y, z = mat_cols(m)
    e1 = vlen(vsub(y, up))
    e2 = abs(vdot(x, y))
    det = vdot(x, vcross(y, z))
    print("frame_from_up_lat: y=up %.2e, ortho %.2e, det %+.3f: %s"
          % (e1, e2, det, "OK" if e1 < 1e-9 and e2 < 1e-9 and det > 0.99 else "FAIL"))
    ok = ok and e1 < 1e-9 and e2 < 1e-9 and det > 0.99

    # 4. End-to-end on a synthetic walk: BVH text -> FK -> positions
    pts_frames = synthetic_walk(96)
    text, report = convert_points(pts_frames, None, 1.0 / 24.0)
    print("synthetic walk: %d frames, FK median error %.2f cm, max %.2f cm "
          "(worst: %s): %s"
          % (report["frames"], report["median"], report["max"],
             report.get("worst_joint", "?"),
             "OK" if report["median"] < 4.0 and report["max"] < 12.0 else "FAIL"))
    ok = ok and report["median"] < 4.0 and report["max"] < 12.0

    # 5. The importer maps this skeleton 11/11 (mocap_reference mirror)
    try:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import mocap_reference as mr
        moc = mr.parse_bvh(text)
        mapj = mr.joints_map(moc)
        if mapj == -1:
            print("importer joint mapping: FAILED (mapj == -1)")
            ok = False
        else:
            missing = [mr.ALIASES[i][0] for i, j in enumerate(mapj) if j < 0]
            print("importer joint mapping: %d/11 mapped%s: %s"
                  % (sum(1 for j in mapj if j >= 0),
                     (", missing: " + ", ".join(missing)) if missing else "",
                     "OK" if not missing else "FAIL"))
            ok = ok and not missing

        # 6. Bake through the importer mirror: the rendered limb
        # directions must track the BVH skeleton's own directions
        # (the same comparison the real-Mixamo fixture test uses)
        moc = mr.parse_bvh(text)
        frames, keys = mr.apply(mr.make_char(), moc)
        W0 = mr.joint_world(moc, mapj[0], 0)
        Xh0T = mr.mat_transpose(mr.mat_root_world(W0))
        totalch = moc["totalch"]
        max_upper = 0.0
        for frame in range(0, frames, 5):
            base = frame * totalch
            pos = round(frame * moc["ftime"] * 60.0)
            for name, iup, ilo in (("right_arm", 3, 4), ("left_arm", 5, 6),
                                   ("right_leg", 7, 8), ("left_leg", 9, 10)):
                Wj = mr.joint_world(moc, mapj[iup], base)
                Wl = mr.joint_world(moc, mapj[ilo], base)
                d1 = mr.vec_normalize([Wl[9] - Wj[9], Wl[11] - Wj[11],
                                       Wl[10] - Wj[10]])
                got = mr.limb_world_direction(keys, name, pos)
                want = mr.mat_vec(Xh0T, d1)
                dot = max(-1.0, min(1.0, mr.vec_dot(got, want)))
                max_upper = max(max_upper, math.degrees(math.acos(dot)))
        print("baked limb directions vs BVH limbs: worst %.2f deg: %s"
              % (max_upper, "OK" if max_upper < 3.0 else "FAIL"))
        ok = ok and max_upper < 3.0
    except ImportError as e:
        print("mocap_reference not importable (%s) - mapping tests skipped"
              % e)

    print()
    print("ALL SELF-TESTS PASSED" if ok else "SELF-TESTS FAILED")
    return 0 if ok else 1

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(
        description="Convert a video of a person into a BVH motion capture "
                    "file for Mine-imator Reforged's mocap import.")
    ap.add_argument("video", nargs="?", help="input video (.mp4, .avi, ...)")
    ap.add_argument("-o", "--output", help="output .bvh (default: <video>.bvh)")
    ap.add_argument("--start", type=float, default=0.0,
                    help="seconds to skip at the start")
    ap.add_argument("--end", type=float, default=0.0,
                    help="seconds to stop at (0 = to the end)")
    ap.add_argument("--every", type=int, default=1,
                    help="use every Nth frame (default 1)")
    ap.add_argument("--smoothing", type=float, default=0.35,
                    help="0 = raw, 0.5 = strong EMA smoothing (default 0.35)")
    ap.add_argument("--min-visibility", type=float, default=0.35,
                    help="mean visibility of core landmarks to accept a "
                         "frame (default 0.35)")
    ap.add_argument("--model", type=int, default=1, choices=(0, 1),
                    help="pose model: 0 = fast/lite, 1 = accurate/full "
                         "(default 1)")
    ap.add_argument("--self-test", action="store_true",
                    help="run the built-in tests and exit")
    args = ap.parse_args()

    if args.self_test:
        sys.exit(self_test())
    if not args.video:
        ap.print_help()
        sys.exit(2)

    fps, frames_pts = read_video_poses(args.video, args)
    frames_pts = smooth_points(frames_pts, args.smoothing)
    text, report = convert_points(frames_pts, None, 1.0 / fps)

    out = args.output or os.path.splitext(args.video)[0] + ".bvh"
    with open(out, "w", encoding="utf-8") as fh:
        fh.write(text)

    print("wrote %s: %d frames @ %.2f fps (%.1f s)"
          % (out, report["frames"], fps, report["frames"] / fps))
    print("pose reconstruction: median error %.1f cm, max %.1f cm "
          "(worst joint: %s)"
          % (report["median"], report["max"], report.get("worst_joint", "?")))
    print("next: File > Import motion capture in Mine-imator Reforged, "
          "select %s" % out)

if __name__ == "__main__":
    main()
