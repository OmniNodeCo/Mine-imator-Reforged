#!/usr/bin/env python3
"""Reference mirror of the GML mocap importer (Mine-imator Reforged).

Each function mirrors its GML counterpart one-to-one so the math can be
validated offline:

    parse_bvh          <-> mocap_read_bvh.gml
    mat_* / axis_rot   <-> mocap_math.gml
    joints_map, apply  <-> mocap_apply.gml

Frame conventions (resolved from the Mine-imator source and rig data):
  * BVH is Y-up facing +Z; Mine-imator's world is Z-up facing +Y.
    mat_root_world (S * R * S) and the [9..11] position shuffle map
    BVH world vectors into Mine-imator's frame.
  * Mine-imator part-local frames are world-aligned at rest (Z up,
    Y forward, X lateral); limb geometry hangs along part-local -Z,
    and the elbow/knee bend (BEND_ANGLE_X) rotates the lower half
    about part-local X. model_part_get_bend_matrix + the steve rig
    (bend pivots on pos[Z], arm "invert") prove: POSITIVE stored
    BEND_ANGLE_X = anatomical flexion on BOTH arms and legs.
  * Limbs are baked look-at: the part rotation is built from the
    world direction the BVH limb points (d1) and a lateral axis
    (the elbow/knee hinge for normally posed characters), so any
    rest pose and joint naming works. The lower half bend is the
    fold angle of the lower limb direction, projected on that axis.
  * The character's anatomical forward is resolved once from the
    toes (they point forward); some rigs' hips bones face backward,
    which would flip every flexion sign. Without feet, the knee
    fold direction votes (flexion-weighted).
  * All matrices use the mathematical (counter-clockwise,
    right-handed) convention; GameMaker euler angles are NEGATED on
    extraction because GameMaker rotates clockwise-positive.
  * Real-data validation: Tools/testdata/tpose.bvh and output.bvh
    (Swandive1/three-bvh-mixamo-retarget-v1, no license - kept
    untracked). The end-to-end check rebuilds the rendered part
    matrices from the baked GameMaker eulers and compares the limb
    directions with the BVH skeleton's directions.

Run `python3 Tools/mocap_reference.py` to execute the test suite.
"""

import math
import os
import sys

# ---------------------------------------------------------------------------
# mocap_read_bvh.gml mirror
# ---------------------------------------------------------------------------

def parse_bvh(text):
    """Parser like mocap_read_bvh.gml: the file is read line by line and
    the tokens of each line collected into one flat list (splitting the
    whole file at once would be quadratic in the file size on large
    captures; the flat list keeps the token stream identical to a
    whole-file whitespace split), a brace stack for the hierarchy, end
    sites as zero-channel joints named "EndSite<j>", and the motion
    block read as flat frame-major channel data (tokens gated to
    numbers, frames = min(header, data actually present))."""
    def is_number(tok):
        try:
            float(tok)
            return True
        except ValueError:
            return False

    toks = []
    for line in text.split("\n"):
        for t in line.replace("\r", " ").replace("\t", " ").split(" "):
            if t != "":
                toks.append(t)
    n = len(toks)
    names, parents, offx, offy, offz = [], [], [], [], []
    posch, rotorder, chanstart = [], [], []
    chan_total = 0
    stack = []
    j = -1  # last declared joint
    frames_hdr = 0
    ftime = 0.0
    motion = []
    i = 0
    in_motion = False
    while i < n:
        t = toks[i]
        if in_motion and is_number(t):
            motion.append(float(t))
            i += 1
            continue
        if t == "HIERARCHY":
            i += 1
        elif t == "ROOT" or t == "JOINT":
            if i + 1 >= n:
                break
            j = len(names)
            names.append(toks[i + 1])
            parents.append(stack[-1] if stack else -1)
            offx.append(0.0); offy.append(0.0); offz.append(0.0)
            posch.append(0); rotorder.append("")
            chanstart.append(chan_total)
            i += 2
        elif t == "End" and i + 1 < n and toks[i + 1] == "Site":
            j = len(names)
            names.append("EndSite" + str(j))
            parents.append(stack[-1] if stack else -1)
            offx.append(0.0); offy.append(0.0); offz.append(0.0)
            posch.append(0); rotorder.append("")
            chanstart.append(chan_total)
            i += 2
        elif t == "OFFSET" and j >= 0:
            if i + 3 >= n:
                break
            offx[j] = float(toks[i + 1])
            offy[j] = float(toks[i + 2])
            offz[j] = float(toks[i + 3])
            i += 4
        elif t == "CHANNELS" and j >= 0:
            if i + 1 >= n:
                break
            cnt = int(float(toks[i + 1]))
            if cnt < 0 or i + 2 + cnt > n:
                break
            npos = 0
            rot = ""
            for c in range(cnt):
                ch = toks[i + 2 + c]
                if "position" in ch:
                    npos += 1
                elif "rotation" in ch:
                    rot += ch[0]
            posch[j] = npos
            rotorder[j] = rot
            chan_total += cnt
            i += 2 + cnt
        elif t == "{":
            stack.append(j)
            i += 1
        elif t == "}":
            if stack:
                stack.pop()
            i += 1
        elif t == "MOTION":
            in_motion = True
            i += 1
        elif t == "Frames:" and i + 1 < n:
            frames_hdr = int(float(toks[i + 1]))
            i += 2
        elif t == "Frame" and i + 1 < n and toks[i + 1] == "Time:":
            if i + 2 < n:
                ftime = float(toks[i + 2])
            i += 3
        else:
            i += 1
    frames = min(frames_hdr, len(motion) // chan_total) if chan_total else 0
    motion = motion[:frames * chan_total]
    return {
        "name": names, "parent": parents,
        "offx": offx, "offy": offy, "offz": offz,
        "posch": posch, "rotorder": rotorder, "chanstart": chanstart,
        "frames": frames, "ftime": ftime,
        "motion": motion, "totalch": chan_total, "joints": len(names),
    }


# ---------------------------------------------------------------------------
# mocap_math.gml mirror
# ---------------------------------------------------------------------------


I = [1, 0, 0, 0, 1, 0, 0, 0, 1]


def mat_mul(a, b):
    return [a[0]*b[0]+a[1]*b[3]+a[2]*b[6], a[0]*b[1]+a[1]*b[4]+a[2]*b[7],
            a[0]*b[2]+a[1]*b[5]+a[2]*b[8],
            a[3]*b[0]+a[4]*b[3]+a[5]*b[6], a[3]*b[1]+a[4]*b[4]+a[5]*b[7],
            a[3]*b[2]+a[4]*b[5]+a[5]*b[8],
            a[6]*b[0]+a[7]*b[3]+a[8]*b[6], a[6]*b[1]+a[7]*b[4]+a[8]*b[7],
            a[6]*b[2]+a[7]*b[5]+a[8]*b[8]]


def mat_transpose(a):
    return [a[0], a[3], a[6], a[1], a[4], a[7], a[2], a[5], a[8]]


def mat_rot(W):
    return W[0:9]


def mat_char(m):
    # P * m * P with P the Y<->Z swap: entry shuffle
    return [m[0], m[2], m[1], m[6], m[8], m[7], m[3], m[5], m[4]]


P = [1, 0, 0, 0, 0, 1, 0, 1, 0]  # Y<->Z swap (a reflection)


def mat_root_world(W):
    # S * R * S with S = P
    R = mat_rot(W)
    return mat_mul(P, mat_mul(R, P))


def mat_to_gm(m, comp):
    """Euler component (0=X, 1=Y, 2=Z), X->Y->Z extrinsic (M = Rz Ry Rx),
    negated into GameMaker's clockwise-positive sense."""
    cy = math.sqrt(m[0]*m[0] + m[3]*m[3])
    if cy > 1e-6:
        ax = math.degrees(math.atan2(m[7], m[8]))
        ay = math.degrees(math.asin(max(-1, min(1, -m[6]))))
        az = math.degrees(math.atan2(m[3], m[0]))
    else:
        sgn = -1.0 if m[6] > 0 else 1.0  # sign(-m[6])
        ax = math.degrees(math.atan2(m[1] * sgn, m[4]))
        ay = math.degrees(math.asin(max(-1, min(1, -m[6]))))
        az = 0.0
    return (-ax, -ay, -az)[comp]


def axis_rot(axis, angle):
    c, s = math.cos(math.radians(angle)), math.sin(math.radians(angle))
    if axis == "X":
        return [1, 0, 0, 0, c, -s, 0, s, c]
    if axis == "Y":
        return [c, 0, s, 0, 1, 0, -s, 0, c]
    return [c, -s, 0, s, c, 0, 0, 0, 1]


def joint_world(moc, ji, base):
    """Forward kinematics: the world rotation (as the math matrix R) and
    position of joint ji at the frame whose channel data starts at
    motion[base]. First rotation channel is the outermost (BVH order);
    a root joint's position channels replace the position, a child's
    add along the parent's local axes (column form). Returns
    [m0..m8, px, py, pz]."""
    parents = moc["parent"]
    offx, offy, offz = moc["offx"], moc["offy"], moc["offz"]
    posch, rotorder = moc["posch"], moc["rotorder"]
    chanstart, motion = moc["chanstart"], moc["motion"]

    chain, j = [], ji
    while j >= 0:
        chain.append(j)
        j = parents[j]

    R = I
    Rprev = I
    px = py = pz = 0.0

    for k in range(len(chain) - 1, -1, -1):
        j = chain[k]
        L = I
        ai = chanstart[j] + posch[j] + base
        for c in range(1, len(rotorder[j]) + 1):
            v = motion[ai + c - 1]
            L = mat_mul(L, axis_rot(rotorder[j][c - 1], v))
        R = mat_mul(L, Rprev)

        if parents[j] < 0:
            px = py = pz = 0.0
            for c in range(posch[j]):
                v = motion[chanstart[j] + base + c]
                if c == 0:
                    px = v
                elif c == 1:
                    py = v
                else:
                    pz = v
        else:
            px += Rprev[0]*offx[j] + Rprev[1]*offy[j] + Rprev[2]*offz[j]
            py += Rprev[3]*offx[j] + Rprev[4]*offy[j] + Rprev[5]*offz[j]
            pz += Rprev[6]*offx[j] + Rprev[7]*offy[j] + Rprev[8]*offz[j]
            for c in range(posch[j]):
                v = motion[chanstart[j] + base + c]
                px += Rprev[c] * v
                py += Rprev[3 + c] * v
                pz += Rprev[6 + c] * v

        Rprev = R

    return R + [px, py, pz]


def vec_cross(a, b):
    return [a[1]*b[2] - a[2]*b[1], a[2]*b[0] - a[0]*b[2], a[0]*b[1] - a[1]*b[0]]


def vec_dot(a, b):
    return a[0]*b[0] + a[1]*b[1] + a[2]*b[2]


def vec_normalize(v):
    l = math.sqrt(vec_dot(v, v))
    if l < 0.000001:
        return [0.0, 0.0, 0.0]
    return [v[0] / l, v[1] / l, v[2] / l]


def mat_vec(m, v):
    return [m[0]*v[0] + m[1]*v[1] + m[2]*v[2],
            m[3]*v[0] + m[4]*v[1] + m[5]*v[2],
            m[6]*v[0] + m[7]*v[1] + m[8]*v[2]]


def gm_rot_to_mat(gx, gy, gz):
    """Inverse of mat_to_gm: GameMaker euler angles (clockwise-positive,
    extrinsic X->Y->Z) as a math rotation matrix M = Rz(-gz) Ry(-gy) Rx(-gx)."""
    return mat_mul(axis_rot("Z", -gz), mat_mul(axis_rot("Y", -gy), axis_rot("X", -gx)))


def limb_axis(d1, face, nprev):
    """Lateral axis of a limb: perpendicular to the limb direction d1,
    on the side the character's facing rotates around the limb towards
    (the elbow/knee hinge axis for normally posed characters)."""
    n = vec_cross(d1, face)
    if vec_dot(n, n) < 0.0025:
        n = vec_cross(d1, [0, 0, 1])
    if vec_dot(n, n) < 0.0025:
        n = nprev
    if vec_dot(n, n) < 0.0025:
        n = [1, 0, 0]
    d = vec_dot(n, d1)
    n = vec_normalize([n[0] - d1[0]*d, n[1] - d1[1]*d, n[2] - d1[2]*d])
    if vec_dot(n, n) == 0:
        return nprev
    return n


def limb_lookat(n, d1):
    """Part rotation matrix for a limb part: the part's local X axis maps
    to n (the hinge), the local -Z axis (where the geometry hangs at
    rest) maps to the limb direction d1. Both must be normalized."""
    z = [-d1[0], -d1[1], -d1[2]]
    y = vec_cross(z, n)
    return [n[0], y[0], z[0], n[1], y[1], z[1], n[2], y[2], z[2]]


# ---------------------------------------------------------------------------
# mocap_apply.gml mirror (look-at limb baking, v3)
# ---------------------------------------------------------------------------

ALIASES = [
    ("hips", ("hips", "hip", "pelvis", "root", "bip01pelvis")),
    ("spine", ("spine2", "spine1", "spine", "chest", "torso", "lowerback",
               "abdomen", "upperback")),
    ("head", ("head", "neck1", "neck")),
    ("rarm", ("rightarm", "rightshoulder", "rshoulder", "ruparm", "arm_r",
              "rarm", "r_arm", "rightupperarm")),
    ("rfarm", ("rightforearm", "rightelbow", "relbow", "forearm_r",
               "rforearm", "rightlowerarm")),
    ("larm", ("leftarm", "leftshoulder", "lshoulder", "luparm", "arm_l",
              "larm", "l_arm", "leftupperarm")),
    ("lfarm", ("leftforearm", "leftelbow", "lelbow", "forearm_l", "lforearm",
               "leftlowerarm")),
    ("rleg", ("rightupleg", "righthip", "rhip", "rleg", "r_leg", "rightleg",
              "thigh_r", "rupleg")),
    ("rshin", ("rightknee", "rknee", "shin_r", "rshin", "r_shin", "rightshin",
               "rightlowerleg", "rightleg")),
    ("lleg", ("leftupleg", "lefthip", "lhip", "lleg", "l_leg", "leftleg",
              "thigh_l", "lupleg")),
    ("lshin", ("leftknee", "lknee", "shin_l", "lshin", "l_shin", "leftshin",
               "leftlowerleg", "leftleg")),
]


def joints_map(moc):
    names = [n.lower() for n in moc["name"]]
    njoints = moc["joints"]
    mapj = [-1] * 11
    for i, (_, alias) in enumerate(ALIASES):
        # exact key
        for j in range(njoints):
            if names[j] == ALIASES[i][0]:
                mapj[i] = j
                break
        if mapj[i] >= 0:
            continue
        # exact alias
        for a in alias:
            if mapj[i] >= 0:
                break
            for j in range(njoints):
                if names[j] == a:
                    mapj[i] = j
                    break
        if mapj[i] >= 0:
            continue
        # substring
        for a in alias:
            if mapj[i] >= 0:
                break
            for j in range(njoints):
                if a in names[j]:
                    mapj[i] = j
                    break
    if mapj[0] < 0 or mapj[1] < 0 or all(mapj[i] < 0 for i in (3, 5, 7, 9)):
        return -1
    return mapj


def child_joint(moc, j):
    """First child joint of joint j (real joints before end sites, which
    sit at the segment tip), or -1."""
    if j < 0:
        return -1
    names, parents = moc["name"], moc["parent"]
    for i in range(moc["joints"]):
        if parents[i] == j and not names[i].startswith("EndSite"):
            return i
    for i in range(moc["joints"]):
        if parents[i] == j:
            return i
    return -1


STEVE_PARTS = {
    "body": {},
    "head": {"part_of": "body"},
    "right_arm": {"part_of": "body", "invert": True},
    "left_arm": {"part_of": "body", "invert": True},
    "right_leg": {},
    "left_leg": {},
}


def make_char(value=(0, 0, 0), parts=None):
    return {"value": list(value), "parts":
            {k: dict(v) for k, v in (parts or STEVE_PARTS).items()}}


def apply(char, moc):
    """Bakes the motion; `char` is a dict with value[] and part timelines
    by name, mirroring mocap_apply's structure. Returns (frames, keys)
    with keys = {part: {pos: {field: value}}}."""
    mapj = joints_map(moc)
    if mapj == -1:
        return 0, None

    parts = {name: dict(tl) for name, tl in char["parts"].items()}
    frames, totalch, ftime = moc["frames"], moc["totalch"], moc["ftime"]

    W0 = joint_world(moc, mapj[0], 0)
    hy = W0[10]
    if hy < 0.05:
        hy = 90.0
    s = 0.75 / hy
    Xh0 = mat_root_world(W0)
    Rinit = gm_rot_to_mat(char["value"][3], char["value"][4], char["value"][5]) \
        if len(char["value"]) > 5 else I
    K = mat_mul(Rinit, mat_transpose(Xh0))
    rootx, rooty, rootz = char["value"][0], char["value"][1], char["value"][2]

    tipr = child_joint(moc, mapj[4])
    tipl = child_joint(moc, mapj[6])
    tiprl = child_joint(moc, mapj[8])
    tippll = child_joint(moc, mapj[10])

    # The hips' local Z axis tracks the character's facing, but bone
    # frames are a rig convention: some rigs have it pointing backward.
    # The toes settle the sign (toes point forward); without feet, the
    # knee fold direction does (knees fold backward, and real motions
    # flex far more than they hyperextend)
    fsign = 0.0
    fstep = max(1, frames // 12)
    for frame in range(0, frames, fstep):
        base = frame * totalch
        Wh = joint_world(moc, mapj[0], base)
        Xh = mat_root_world(Wh)
        hf = [Xh[1], Xh[4], Xh[7]]
        for tip in (tiprl, tippll):
            if tip >= 0:
                toe = child_joint(moc, tip)
                if toe >= 0:
                    Wf = joint_world(moc, tip, base)
                    Wt = joint_world(moc, toe, base)
                    fsign += vec_dot([Wt[9] - Wf[9], Wt[11] - Wf[11],
                                      Wt[10] - Wf[10]], hf)
    if abs(fsign) < 0.05:
        for frame in range(0, frames, fstep):
            base = frame * totalch
            Wh = joint_world(moc, mapj[0], base)
            Xh = mat_root_world(Wh)
            hf = [Xh[1], Xh[4], Xh[7]]
            for iup, ilo, tip in ((7, 8, tiprl), (9, 10, tippll)):
                if mapj[iup] < 0 or mapj[ilo] < 0 or tip < 0:
                    continue
                Wj = joint_world(moc, mapj[iup], base)
                Wl = joint_world(moc, mapj[ilo], base)
                Wt = joint_world(moc, tip, base)
                d1 = vec_normalize([Wl[9] - Wj[9], Wl[11] - Wj[11],
                                    Wl[10] - Wj[10]])
                d2 = vec_normalize([Wt[9] - Wl[9], Wt[11] - Wl[11],
                                    Wt[10] - Wl[10]])
                dd = vec_dot(d1, d2)
                comp = [d2[0] - d1[0]*dd, d2[1] - d1[1]*dd, d2[2] - d1[2]*dd]
                cn = math.sqrt(vec_dot(comp, comp))
                if cn > 0.000001:
                    fsign -= vec_dot(comp, hf) * cn
    if abs(fsign) < 0.05:
        fsign = 1.0
    fsign = 1.0 if fsign >= 0 else -1.0

    keys = {name: {} for name in
            ("root", "body", "head", "right_arm", "left_arm",
             "right_leg", "left_leg")}
    nprev = {"right_arm": [0, 0, 0], "left_arm": [0, 0, 0],
             "right_leg": [0, 0, 0], "left_leg": [0, 0, 0]}

    limbs = (
        ("right_arm", 3, 4, tipr, +1),
        ("left_arm", 5, 6, tipl, +1),
        ("right_leg", 7, 8, tiprl, -1),
        ("left_leg", 9, 10, tippll, -1),
    )

    for frame in range(frames):
        base = frame * totalch
        pos = round(frame * ftime * 60.0)  # project_tempo 60

        # Root: hips world rotation (relative to frame 0, on top of the
        # character's current rotation) and root motion
        Wh = joint_world(moc, mapj[0], base)
        Xh = mat_root_world(Wh)
        Rrel = mat_mul(K, Xh)
        ax, ay, az = (mat_to_gm(Rrel, c) for c in range(3))
        disp = mat_vec(K, [(Wh[9] - W0[9]) * s, (Wh[11] - W0[11]) * s,
                           (Wh[10] - W0[10]) * s])
        keys["root"][pos] = dict(pos_x=rootx + disp[0], pos_y=rooty + disp[1],
                                 pos_z=rootz + disp[2],
                                 rot_x=ax, rot_y=ay, rot_z=az)

        # The character's anatomical facing (Mine-imator frame)
        face = [fsign * Xh[1], fsign * Xh[4], fsign * Xh[7]]

        # Body: spine relative to the hips
        Xs = None
        if "body" in parts and mapj[1] >= 0:
            Wj = joint_world(moc, mapj[1], base)
            Xs = mat_root_world(Wj)
            L = mat_mul(mat_transpose(Xh), Xs)
            keys["body"][pos] = dict(rot_x=mat_to_gm(L, 0),
                                     rot_y=mat_to_gm(L, 1),
                                     rot_z=mat_to_gm(L, 2))

        # Head: relative to the body (or the root)
        if "head" in parts and mapj[2] >= 0:
            Wj = joint_world(moc, mapj[2], base)
            Xp = Xs if Xs is not None else Xh
            L = mat_mul(mat_transpose(Xp), mat_root_world(Wj))
            keys["head"][pos] = dict(rot_x=mat_to_gm(L, 0),
                                     rot_y=mat_to_gm(L, 1),
                                     rot_z=mat_to_gm(L, 2))

        # Limbs: look-at the upper limb direction, bend by the fold of
        # the lower limb (positive = flexion on both arms and legs)
        for name, iup, ilo, tip, sign in limbs:
            if name not in parts or mapj[iup] < 0:
                continue
            Xpar = Xs if (Xs is not None and
                          parts[name].get("part_of") == "body") else Xh
            if mapj[ilo] >= 0:
                Wj = joint_world(moc, mapj[iup], base)
                Wl = joint_world(moc, mapj[ilo], base)
                d1 = vec_normalize([Wl[9] - Wj[9], Wl[11] - Wj[11],
                                    Wl[10] - Wj[10]])
                n = limb_axis(d1, face, nprev[name])
                M = limb_lookat(n, d1)
                L = mat_mul(mat_transpose(Xpar), M)
                flex = 0.0
                if tip >= 0 and vec_dot(d1, d1) > 0:
                    Wt = joint_world(moc, tip, base)
                    d2 = vec_normalize([Wt[9] - Wl[9], Wt[11] - Wl[11],
                                        Wt[10] - Wl[10]])
                    raw = math.degrees(math.atan2(
                        vec_dot(vec_cross(d1, d2), n), vec_dot(d1, d2)))
                    flex = sign * raw
                nprev[name] = n
                keys[name][pos] = dict(rot_x=mat_to_gm(L, 0),
                                       rot_y=mat_to_gm(L, 1),
                                       rot_z=mat_to_gm(L, 2), bend_x=flex)
            else:
                Wj = joint_world(moc, mapj[iup], base)
                L = mat_mul(mat_transpose(Xpar), mat_root_world(Wj))
                keys[name][pos] = dict(rot_x=mat_to_gm(L, 0),
                                       rot_y=mat_to_gm(L, 1),
                                       rot_z=mat_to_gm(L, 2), bend_x=0.0)

    return frames, keys


def part_matrix(keys, name, pos):
    """The baked GameMaker eulers of a part as its local math matrix."""
    k = keys[name][pos]
    return gm_rot_to_mat(k["rot_x"], k["rot_y"], k["rot_z"])


def root_matrix(keys, pos):
    k = keys["root"][pos]
    return gm_rot_to_mat(k["rot_x"], k["rot_y"], k["rot_z"])


def limb_world_direction(keys, name, pos, lower=False, invert=False):
    """The direction the rendered part (or its bent lower half) points,
    rebuilt from the baked eulers: root * body? * part * bend. Matches
    tl_update_matrix's frame chain (part local -Z is the hang axis,
    bend rotates the lower half about local X; arms invert the bend)."""
    m = root_matrix(keys, pos)
    if keys["body"].get(pos) is not None and name not in ("right_leg", "left_leg"):
        m = mat_mul(m, part_matrix(keys, "body", pos))
    m = mat_mul(m, part_matrix(keys, name, pos))
    v = [0.0, 0.0, -1.0]
    if lower:
        bend = keys[name][pos]["bend_x"]
        # model_part_get_bend_matrix: matrix_build bend angles are
        # GameMaker sense; arms apply the bend inverted
        bm = axis_rot("X", -bend if not invert else bend)
        v = mat_vec(bm, v)
    return mat_vec(m, v)


def mat_angle(a, b):
    """Angle in degrees between two rotation matrices' actions."""
    r = mat_mul(mat_transpose(a), b)
    c = (r[0] + r[4] + r[8] - 1.0) / 2.0
    return math.degrees(math.acos(max(-1.0, min(1.0, c))))


# ---------------------------------------------------------------------------
# Test BVH data
# ---------------------------------------------------------------------------

MIXAMO_BVH = """HIERARCHY
ROOT mixamorig:Hips
{
\tOFFSET 0 88.0 0
\tCHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation
\tJOINT mixamorig:Spine
\t{
\t\tOFFSET 0 6.0 0
\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\tJOINT mixamorig:Spine1
\t\t{
\t\t\tOFFSET 0 6.0 0
\t\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\t\tJOINT mixamorig:Head
\t\t\t{
\t\t\t\tOFFSET 0 24.0 0
\t\t\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\t\t\tEnd Site
\t\t\t\t{
\t\t\t\t\tOFFSET 0 8.0 0
\t\t\t\t}
\t\t\t}
\t\t}
\t}
\tJOINT mixamorig:RightArm
\t{
\t\tOFFSET -18.0 0 0
\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\tJOINT mixamorig:RightForeArm
\t\t{
\t\t\tOFFSET 0 -26.0 0
\t\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\t\tEnd Site
\t\t\t{
\t\t\t\tOFFSET 0 -26.0 0
\t\t\t}
\t\t}
\t}
\tJOINT mixamorig:LeftArm
\t{
\t\tOFFSET 18.0 0 0
\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\tJOINT mixamorig:LeftForeArm
\t\t{
\t\t\tOFFSET 0 -26.0 0
\t\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\t\tEnd Site
\t\t\t{
\t\t\t\tOFFSET 0 -26.0 0
\t\t\t}
\t\t}
\t}
\tJOINT mixamorig:RightUpLeg
\t{
\t\tOFFSET -9.0 -8.0 0
\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\tJOINT mixamorig:RightLeg
\t\t{
\t\t\tOFFSET 0 -44.0 0
\t\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\t\tJOINT mixamorig:RightFoot
\t\t\t{
\t\t\t\tOFFSET 0 -8.0 0
\t\t\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\t\t\tEnd Site
\t\t\t\t{
\t\t\t\t\tOFFSET 0 0 8.0
\t\t\t\t}
\t\t\t}
\t\t}
\t}
\tJOINT mixamorig:LeftUpLeg
\t{
\t\tOFFSET 9.0 -8.0 0
\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\tJOINT mixamorig:LeftLeg
\t\t{
\t\t\tOFFSET 0 -44.0 0
\t\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\t\tJOINT mixamorig:LeftFoot
\t\t\t{
\t\t\t\tOFFSET 0 -8.0 0
\t\t\t\tCHANNELS 3 Zrotation Xrotation Yrotation
\t\t\t\tEnd Site
\t\t\t\t{
\t\t\t\t\tOFFSET 0 0 8.0
\t\t\t\t}
\t\t\t}
\t\t}
\t}
}
MOTION
Frames: 3
Frame Time: 0.0416667
{motion}
"""


def tpose_forearm_block(side):
    # The runtime MIXAMO_BVH contains real tabs and newlines (the
    # template escapes decode when the module loads)
    t = chr(9)
    n = chr(10)
    return (t*2 + "JOINT mixamorig:%sForeArm" % side + n
            + t*2 + "{" + n
            + t*3 + "OFFSET 0 -26.0 0" + n
            + t*3 + "CHANNELS 3 Zrotation Xrotation Yrotation" + n
            + t*3 + "End Site" + n
            + t*3 + "{" + n
            + t*4 + "OFFSET 0 -26.0 0" + n
            + t*3 + "}" + n
            + t*2 + "}")


# A variant of the template with the arms out sideways (a T-pose): the
# elbow sits at shoulder + (±26, 0, 0) and the wrist end site continues
# along the arm
def tpose_bvh():
    b = MIXAMO_BVH
    for side, x in (("Right", "-26.0"), ("Left", "26.0")):
        blk = tpose_forearm_block(side)
        assert b.count(blk) == 1, side
        b = b.replace(blk, blk.replace("OFFSET 0 -26.0 0", "OFFSET %s 0 0" % x))
    return b


def parse_tpose(motion_text):
    return parse_bvh(tpose_bvh().replace("{motion}", motion_text))


def motion_lines(rows):
    out = []
    for row in rows:
        out.append(" ".join(str(v) for v in row))
    return "\n".join(out)


# ---------------------------------------------------------------------------
# Test suite
# ---------------------------------------------------------------------------

def approx(a, b, eps=1e-6):
    return abs(a - b) < eps


def mat_approx(a, b, eps=1e-6):
    return all(abs(a[i] - b[i]) < eps for i in range(9))


FIXTURE_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "testdata")
FIXTURE_TPOSE = os.path.join(FIXTURE_DIR, "tpose.bvh")
FIXTURE_WALK = os.path.join(FIXTURE_DIR, "output.bvh")
# Output of Tools/video_to_bvh.py run on a pedestrian video: validates
# the video converter end-to-end through the real import math.
FIXTURE_VIDEO = os.path.join(FIXTURE_DIR, "videowalk.bvh")

ALL_PARTS = ("body", "head", "right_arm", "left_arm", "right_leg", "left_leg")


def rest_motion():
    return motion_lines([[0, 88, 0, 0, 0, 0] + [0] * 39] * 3)


def parse_template(motion_text):
    return parse_bvh(MIXAMO_BVH.replace("{motion}", motion_text))


def test_parse():
    moc = parse_template(motion_lines([
        [0, 88, 0, 0, 0, 0] + [0] * 39,
        [1, 89, 2, 0, 0, 0] + [0] * 39,
        [2, 90, 4, 0, 0, 0] + [0] * 39,
    ]))
    names = moc["name"]
    assert names[0] == "mixamorig:Hips" and moc["parent"][0] == -1
    hips = names.index("mixamorig:Hips")
    spine = names.index("mixamorig:Spine")
    spine1 = names.index("mixamorig:Spine1")
    head = names.index("mixamorig:Head")
    rarm = names.index("mixamorig:RightArm")
    rleg = names.index("mixamorig:RightLeg")
    rfoot = names.index("mixamorig:RightFoot")
    assert moc["parent"][spine] == hips
    assert moc["parent"][spine1] == spine
    assert moc["parent"][head] == spine1
    assert moc["parent"][rarm] == hips
    assert moc["parent"][rleg] == names.index("mixamorig:RightUpLeg")
    assert moc["parent"][rfoot] == rleg
    assert moc["posch"][hips] == 3 and moc["posch"][spine] == 0
    assert moc["rotorder"][hips] == "ZXY"
    assert moc["chanstart"][hips] == 0
    # End sites have no channels and do not consume channel indices
    assert moc["frames"] == 3
    assert abs(moc["ftime"] - 0.0416667) < 1e-9
    expected_ch = 6 + 3 * 13  # hips + 13 three-channel joints (ends 0)
    assert moc["totalch"] == expected_ch, moc["totalch"]
    assert len(moc["motion"]) == expected_ch * 3
    print("parse: OK (joints=%d totalch=%d frames=%d)"
          % (moc["joints"], moc["totalch"], moc["frames"]))


def test_rest_pose_zero_rotations():
    # The template's arms hang down (Mine-imator's rest pose), so
    # everything bakes to zero
    moc = parse_template(rest_motion())
    frames, keys = apply(make_char(), moc)
    assert frames == 3
    for name in keys:
        for pos in keys[name]:
            k = keys[name][pos]
            for field, v in k.items():
                if field.startswith(("rot_", "bend_")):
                    assert approx(v, 0), (name, pos, field, v)
    for pos in keys["root"]:
        assert keys["root"][pos]["pos_x"] == 0
        assert keys["root"][pos]["pos_y"] == 0
        assert keys["root"][pos]["pos_z"] == 0
    print("rest pose (hanging arms): all rotations 0, root unmoved: OK")


def test_root_turn():
    # Hips Y-rotation +90 (BVH up axis) on a later frame; the first
    # frame is the rest reference, so frame 0 itself bakes zero. A
    # whole-body turn must leave every part at zero rotation.
    moc = parse_template(motion_lines([
        [0, 88, 0, 0, 0, 0] + [0] * 39,
        [0, 88, 0, 0, 0, 90] + [0] * 39,
        [0, 88, 0, 0, 0, 90] + [0] * 39]))
    frames, keys = apply(make_char(), moc)
    assert approx(keys["root"][0]["rot_z"], 0)
    k = keys["root"][max(keys["root"])]
    # Math-CCW +90 about BVH Y (a left turn) conjugates to math rotZ(-90)
    # about the world up axis, which is GM rot_z +90 (clockwise-positive)
    assert approx(k["rot_z"], 90), k
    assert approx(k["rot_x"], 0) and approx(k["rot_y"], 0), k
    for name in ALL_PARTS:
        kk = keys[name][max(keys[name])]
        for field, v in kk.items():
            if field.startswith(("rot_", "bend_")):
                assert approx(v, 0), (name, field, v)
    print("root turn: hips Y+90 -> GM rot_z +90, all parts stay 0: OK")


def test_root_translation_and_scale():
    # hip height 88 BVH units = 0.75 MI blocks; +17.6 z (forward in
    # BVH) on a later frame = +0.15 MI world Y at scale 0.75/88
    moc = parse_template(motion_lines([
        [0, 88, 0, 0, 0, 0] + [0] * 39,
        [0, 88, 17.6, 0, 0, 0] + [0] * 39,
        [0, 88, 17.6, 0, 0, 0] + [0] * 39]))
    frames, keys = apply(make_char(), moc)
    k = keys["root"][max(keys["root"])]
    assert approx(k["pos_y"], 0.15), k
    assert approx(k["pos_z"], 0), k
    print("root motion: forward 17.6 -> +0.15 world Y at s=0.75/88: OK")


def test_limb_flexion_signs():
    # Knee: shin X+90 (math CCW) swings the shin BACKWARD = flexion,
    # which is POSITIVE BEND_ANGLE_X in Mine-imator (the leg bend has
    # no invert). Shin X-90 (forward) is a hyperextension: -90.
    moc = parse_template(rest_motion())
    rleg = moc["name"].index("mixamorig:RightLeg")
    moc["motion"][moc["chanstart"][rleg] + 1] = 90.0  # X is the 2nd channel
    frames, keys = apply(make_char(), moc)
    assert approx(keys["right_leg"][0]["bend_x"], 90), keys["right_leg"][0]
    moc["motion"][moc["chanstart"][rleg] + 1] = -90.0
    frames, keys = apply(make_char(), moc)
    assert approx(keys["right_leg"][0]["bend_x"], -90), keys["right_leg"][0]

    # Elbow (template T-pose arms): forearm X-90 (math) swings the hand
    # FORWARD = flexion, POSITIVE bend_x (the arm's bend_invert exists
    # precisely so flexion is positive like the knee). X+90 is
    # extension: -90 (Mine-imator clamps that to 0 when rendering).
    moc = parse_template(rest_motion())
    rfarm = moc["name"].index("mixamorig:RightForeArm")
    moc["motion"][moc["chanstart"][rfarm] + 1] = -90.0
    frames, keys = apply(make_char(), moc)
    assert approx(keys["right_arm"][0]["bend_x"], 90), keys["right_arm"][0]
    moc["motion"][moc["chanstart"][rfarm] + 1] = 90.0
    frames, keys = apply(make_char(), moc)
    assert approx(keys["right_arm"][0]["bend_x"], -90), keys["right_arm"][0]
    print("limb flexion signs: knee +, elbow + (flexion positive): OK")


def test_tpose_arms():
    # T-pose arms point sideways: right arm -X (character right),
    # left +X. The part must rotate Y so its local -Z hang axis points
    # along the arm: GM rot_y -90 (right) / +90 (left); no bend.
    moc = parse_tpose(rest_motion())
    frames, keys = apply(make_char(), moc)
    for name, want in (("right_arm", -90), ("left_arm", 90)):
        k = keys[name][0]
        assert approx(k["rot_y"], want), (name, k)
        assert approx(k["rot_x"], 0) and approx(k["rot_z"], 0), (name, k)
        assert approx(k["bend_x"], 0), (name, k)
    # and the arms actually point sideways in the world
    for name, want in (("right_arm", [-1, 0, 0]), ("left_arm", [1, 0, 0])):
        d = limb_world_direction(keys, name, 0)
        for c in range(3):
            assert approx(d[c], want[c], 1e-4), (name, d)
    print("T-pose arms: rot_y -/+90, point sideways, no bend: OK")


def test_fk_chain():
    # 90 deg X-rotation of Spine1 pitches the head forward; verify the
    # head world position moved by the rotated offset
    moc = parse_template(rest_motion())
    idx = {n: i for i, n in enumerate(moc["name"])}
    spine1 = idx["mixamorig:Spine1"]
    # Zrotation Xrotation Yrotation: X is the second channel
    moc["motion"][moc["chanstart"][spine1] + 1] = 90.0

    W = joint_world(moc, idx["mixamorig:Head"], 0)
    # Head offset from spine1: (0, 24, 0), rotated 90 deg CCW about X:
    # y -> z, z -> -y  => position (0, 0, 24) relative to spine1
    # spine1 is at (0, 100, 0) (hips 88 + spine 6 + spine1 6), so the
    # head lands at (0, 100, 24)
    assert approx(W[9], 0) and approx(W[10], 100) and approx(W[11], 24), W[9:12]
    print("forward kinematics: head at (0, 100, 24) after spine1 X+90: OK")


def test_euler_roundtrip():
    # For random rotations, the extracted eulers must rebuild the
    # matrix through the GameMaker path (gm_rot_to_mat), including at
    # exact gimbal lock
    import random
    random.seed(7)
    cases = [(random.uniform(-170, 170), random.uniform(-80, 80),
              random.uniform(-170, 170)) for _ in range(200)]
    # exact gimbal lock in both directions
    cases += [(20, 90, -35), (20, -90, -35), (0, 90, 90), (45, -90, 45)]
    for ax, ay, az in cases:
        m = mat_mul(mat_mul(axis_rot("Z", az), axis_rot("Y", ay)),
                    axis_rot("X", ax))
        gx, gy, gz = (mat_to_gm(m, 0), mat_to_gm(m, 1), mat_to_gm(m, 2))
        # gm angles are negated math angles; rebuild through the GM path
        rebuilt = gm_rot_to_mat(gx, gy, gz)
        assert mat_approx(m, rebuilt, 1e-4), (ax, ay, az)
    print("euler roundtrip: 204 rotations (incl. gimbal) through GM: OK")


def test_mat_char_is_conjugation():
    # P * m * P must stay a proper rotation (det +1, orthonormal)
    import random
    random.seed(11)
    for _ in range(100):
        m = mat_mul(mat_mul(axis_rot("Z", random.uniform(-180, 180)),
                            axis_rot("Y", random.uniform(-80, 80))),
                    axis_rot("X", random.uniform(-170, 170)))
        c = mat_char(m)
        for r in range(3):
            row = c[r*3:r*3+3]
            n = math.sqrt(sum(v*v for v in row))
            assert approx(n, 1, 1e-9)
        det = (c[0]*(c[4]*c[8]-c[5]*c[7]) - c[1]*(c[3]*c[8]-c[5]*c[6])
               + c[2]*(c[3]*c[7]-c[4]*c[6]))
        assert approx(det, 1, 1e-9), det
    print("mat_char conjugation: 100 rotations stay proper: OK")


def test_joints_map():
    moc = parse_template(rest_motion())
    mapj = joints_map(moc)
    idx = {n.lower(): i for i, n in enumerate(moc["name"])}
    assert mapj[0] == idx["mixamorig:hips"]
    # no Spine2 in this template, so "spine1" is the topmost match
    assert mapj[1] == idx["mixamorig:spine1"]
    assert mapj[2] == idx["mixamorig:head"]
    # RightArm exact; RightLeg maps the SHIN because the thigh
    # (RightUpLeg) is matched first by the leg group and the knee
    # group then takes RightLeg (Mixamo names the shin "RightLeg")
    assert mapj[3] == idx["mixamorig:rightarm"]
    assert mapj[4] == idx["mixamorig:rightforearm"]
    assert mapj[5] == idx["mixamorig:leftarm"]
    assert mapj[6] == idx["mixamorig:leftforearm"]
    assert mapj[7] == idx["mixamorig:rightupleg"]
    assert mapj[8] == idx["mixamorig:rightleg"]
    assert mapj[9] == idx["mixamorig:leftupleg"]
    assert mapj[10] == idx["mixamorig:leftleg"]
    print("joint mapping (Mixamo names, incl. RightLeg=shin): OK")


def test_missing_skeleton():
    bvh = MIXAMO_BVH.replace("mixamorig:Spine", "mixamorig:Nope")
    moc = parse_bvh(bvh.replace("{motion}", rest_motion()))
    assert joints_map(moc) == -1
    print("unusable skeleton rejected: OK")


def test_real_bvh():
    # Real Mixamo exports (Swandive1/three-bvh-mixamo-retarget-v1;
    # untracked fixtures - skip when absent). Validates the whole
    # pipeline: parsing, mapping, and that what Mine-imator will
    # render (rebuilt from the baked GameMaker eulers + bend) points
    # the same way the BVH skeleton does.
    if not (os.path.exists(FIXTURE_TPOSE) and os.path.exists(FIXTURE_WALK)):
        print("real BVH fixtures not present (Tools/testdata): SKIPPED")
        return

    # --- T-pose: a static pose; every frame must bake identically and
    # the straight limbs must not bend
    moc = parse_bvh(open(FIXTURE_TPOSE).read())
    assert moc["frames"] == 180 and moc["totalch"] == 240
    mapj = joints_map(moc)
    idx = {n: i for i, n in enumerate(moc["name"])}
    assert mapj == [idx["Hips"], idx["Spine2"], idx["Head"],
                    idx["RightArm"], idx["RightForeArm"],
                    idx["LeftArm"], idx["LeftForeArm"],
                    idx["RightLeg"], idx["RightShin"],
                    idx["LeftLeg"], idx["LeftShin"]], mapj
    frames, keys = apply(make_char(), moc)
    assert frames == 180
    poses = list(keys["root"])
    for name in ("root",) + ALL_PARTS:
        first = keys[name][0]
        for pos in poses[1:]:
            assert keys[name][pos] == first, (name, pos)
    for name in ALL_PARTS:
        if "bend_x" in keys[name][0]:
            assert abs(keys[name][0]["bend_x"]) < 15, (name, keys[name][0])
    print("real T-pose: static, mapped 11/11, straight limbs: OK")

    # --- Walk clip: root/spine/head rotations and limb directions are
    # verified against the BVH skeleton on every sampled frame
    moc = parse_bvh(open(FIXTURE_WALK).read())
    assert moc["frames"] == 180
    mapj = joints_map(moc)
    frames, keys = apply(make_char(), moc)
    W0 = joint_world(moc, mapj[0], 0)
    Xh0 = mat_root_world(W0)
    Xh0T = mat_transpose(Xh0)
    totalch = moc["totalch"]

    max_root = max_body = max_head = 0.0
    max_upper = max_lower = max_twist = 0.0
    n_samples = 0
    for frame in range(0, 180, 7):
        base = frame * totalch
        pos = round(frame * moc["ftime"] * 60.0)
        n_samples += 1
        # root: K * Xh (char at origin, rot 0)
        Wh = joint_world(moc, mapj[0], base)
        Xh = mat_root_world(Wh)
        max_root = max(max_root, mat_angle(root_matrix(keys, pos),
                                           mat_mul(Xh0T, Xh)))
        # body: Xh^T * Xs; head: Xs^T * Xhead
        Xs = mat_root_world(joint_world(moc, mapj[1], base))
        max_body = max(max_body, mat_angle(
            mat_mul(root_matrix(keys, pos), part_matrix(keys, "body", pos)),
            mat_mul(Xh0T, Xs)))
        Xhead = mat_root_world(joint_world(moc, mapj[2], base))
        max_head = max(max_head, mat_angle(
            mat_mul(mat_mul(root_matrix(keys, pos), part_matrix(keys, "body", pos)),
                    part_matrix(keys, "head", pos)),
            mat_mul(Xh0T, Xhead)))
        # limbs: rendered directions vs the BVH limb directions
        for name, iup, ilo, tip, invert in (
                ("right_arm", 3, 4, child_joint(moc, mapj[4]), True),
                ("left_arm", 5, 6, child_joint(moc, mapj[6]), True),
                ("right_leg", 7, 8, child_joint(moc, mapj[8]), False),
                ("left_leg", 9, 10, child_joint(moc, mapj[10]), False)):
            Wj = joint_world(moc, mapj[iup], base)
            Wl = joint_world(moc, mapj[ilo], base)
            d1 = vec_normalize([Wl[9] - Wj[9], Wl[11] - Wj[11], Wl[10] - Wj[10]])
            got = limb_world_direction(keys, name, pos)
            want = mat_vec(Xh0T, d1)
            max_upper = max(max_upper, math.degrees(math.acos(
                max(-1.0, min(1.0, vec_dot(got, want))))))
            # The lower half: the rig bends about one axis (the part's
            # local X), so the fold is compared on the projected lower
            # direction; the twist of the lower limb around its own
            # axis is discarded by design and reported instead
            Wt = joint_world(moc, tip, base)
            d2 = vec_normalize([Wt[9] - Wl[9], Wt[11] - Wl[11], Wt[10] - Wl[10]])
            want2 = mat_vec(Xh0T, d2)
            chain = root_matrix(keys, pos)
            if (keys["body"].get(pos) is not None
                    and name not in ("right_leg", "left_leg")):
                chain = mat_mul(chain, part_matrix(keys, "body", pos))
            naxis = mat_vec(mat_mul(chain, part_matrix(keys, name, pos)),
                            [1.0, 0.0, 0.0])
            dd = vec_dot(want2, naxis)
            want2p = vec_normalize([want2[i] - naxis[i]*dd for i in range(3)])
            got2 = limb_world_direction(keys, name, pos, lower=True,
                                        invert=invert)
            max_lower = max(max_lower, math.degrees(math.acos(
                max(-1.0, min(1.0, vec_dot(got2, want2p))))))
            max_twist = max(max_twist, abs(math.degrees(math.asin(
                max(-1.0, min(1.0, dd))))))
    assert max_root < 0.5, max_root
    assert max_body < 0.5, max_body
    assert max_head < 0.5, max_head
    assert max_upper < 0.5, max_upper
    assert max_lower < 0.5, max_lower
    assert max_twist < 15.0, max_twist
    # knee and elbow flexions stay in the anatomical range (positive
    # flexion, small hyperextension slop allowed for this clip)
    for name in ("right_arm", "left_arm", "right_leg", "left_leg"):
        flexes = [keys[name][p]["bend_x"] for p in keys[name]]
        lo, hi = min(flexes), max(flexes)
        assert lo > -25 and hi < 175, (name, lo, hi)
        print("    %-10s flexion range [%6.1f, %6.1f]" % (name, lo, hi))
    print("real walk: %d frames, root/body/head < %.2f deg, "
          "upper < %.2f deg, lower fold < %.2f deg "
          "(discarded twist < %.2f): OK"
          % (n_samples, max(max_root, max_body, max_head),
             max_upper, max_lower, max_twist))


def test_video_bvh():
    # BVH produced by Tools/video_to_bvh.py (MediaPipe Pose) from a
    # pedestrian clip - untracked fixture, skip when absent. The whole
    # import path must treat it like any other capture: map all joints
    # and bake limb directions that point exactly the way the
    # converted skeleton's limbs do.
    if not os.path.exists(FIXTURE_VIDEO):
        print("video-converter BVH not present (Tools/testdata): SKIPPED")
        return
    moc = parse_bvh(open(FIXTURE_VIDEO).read())
    assert moc["joints"] == 27 and moc["totalch"] == 69, (moc["joints"], moc["totalch"])
    mapj = joints_map(moc)
    assert mapj != -1 and all(j >= 0 for j in mapj), mapj
    frames, keys = apply(make_char(), moc)
    assert frames == moc["frames"]
    W0 = joint_world(moc, mapj[0], 0)
    Xh0T = mat_transpose(mat_root_world(W0))
    totalch = moc["totalch"]
    max_upper = max_lower = 0.0
    for frame in range(0, frames, 5):
        base = frame * totalch
        pos = round(frame * moc["ftime"] * 60.0)
        for name, iup, ilo, invert in (
                ("right_arm", 3, 4, True), ("left_arm", 5, 6, True),
                ("right_leg", 7, 8, False), ("left_leg", 9, 10, False)):
            Wj = joint_world(moc, mapj[iup], base)
            Wl = joint_world(moc, mapj[ilo], base)
            tip = child_joint(moc, mapj[ilo])
            d1 = vec_normalize([Wl[9] - Wj[9], Wl[11] - Wj[11],
                                Wl[10] - Wj[10]])
            got = limb_world_direction(keys, name, pos)
            want = mat_vec(Xh0T, d1)
            max_upper = max(max_upper, math.degrees(math.acos(
                max(-1.0, min(1.0, vec_dot(got, want))))))
            if tip >= 0:
                Wt = joint_world(moc, tip, base)
                d2 = vec_normalize([Wt[9] - Wl[9], Wt[11] - Wl[11],
                                    Wt[10] - Wl[10]])
                want2 = mat_vec(Xh0T, d2)
                chain = root_matrix(keys, pos)
                if (keys["body"].get(pos) is not None
                        and name not in ("right_leg", "left_leg")):
                    chain = mat_mul(chain, part_matrix(keys, "body", pos))
                naxis = mat_vec(mat_mul(chain, part_matrix(keys, name, pos)),
                                [1.0, 0.0, 0.0])
                dd = vec_dot(want2, naxis)
                want2p = vec_normalize(
                    [want2[i] - naxis[i] * dd for i in range(3)])
                got2 = limb_world_direction(keys, name, pos, lower=True,
                                            invert=invert)
                max_lower = max(max_lower, math.degrees(math.acos(
                    max(-1.0, min(1.0, vec_dot(got2, want2p))))))
    assert max_upper < 0.5, max_upper
    assert max_lower < 0.5, max_lower
    # knees stay in the anatomical range for a walking clip
    for name in ("right_leg", "left_leg"):
        flexes = [keys[name][p]["bend_x"] for p in keys[name]]
        assert min(flexes) > -12 and max(flexes) < 90, (name, min(flexes), max(flexes))
    print("video-converted walk: %d frames, mapped 11/11, "
          "limb directions exact (upper < %.2f deg, lower < %.2f deg): OK"
          % (frames, max_upper, max_lower))


def main():
    test_parse()
    test_rest_pose_zero_rotations()
    test_root_turn()
    test_root_translation_and_scale()
    test_limb_flexion_signs()
    test_tpose_arms()
    test_fk_chain()
    test_euler_roundtrip()
    test_mat_char_is_conjugation()
    test_joints_map()
    test_missing_skeleton()
    test_real_bvh()
    test_video_bvh()
    print("\nAll mocap reference tests passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
