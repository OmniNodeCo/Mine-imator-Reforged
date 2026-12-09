/// mocap_mat_mul(a, b)
/// @arg a
/// @arg b
/// @desc 3x3 matrix product (row-major 9-element arrays).

function mocap_mat_mul(a, b)
{
	var r;
	r = array(9)
	r[0] = a[0]*b[0] + a[1]*b[3] + a[2]*b[6]
	r[1] = a[0]*b[1] + a[1]*b[4] + a[2]*b[7]
	r[2] = a[0]*b[2] + a[1]*b[5] + a[2]*b[8]
	r[3] = a[3]*b[0] + a[4]*b[3] + a[5]*b[6]
	r[4] = a[3]*b[1] + a[4]*b[4] + a[5]*b[7]
	r[5] = a[3]*b[2] + a[4]*b[5] + a[5]*b[8]
	r[6] = a[6]*b[0] + a[7]*b[3] + a[8]*b[6]
	r[7] = a[6]*b[1] + a[7]*b[4] + a[8]*b[7]
	r[8] = a[6]*b[2] + a[7]*b[5] + a[8]*b[8]
	return r
}

/// mocap_mat_transpose(a)
/// @arg a

function mocap_mat_transpose(a)
{
	return array(a[0], a[3], a[6], a[1], a[4], a[7], a[2], a[5], a[8])
}

/// mocap_axis_rot(axis, angle)
/// @arg axis
/// @arg angle
/// @desc Rotation matrix about "X", "Y" or "Z" by angle degrees,
/// mathematical (counter-clockwise) convention.

function mocap_axis_rot(axis, angle)
{
	var c, s;
	c = dcos(angle)
	s = dsin(angle)
	if (axis = "X")
		return array(1, 0, 0, 0, c, -s, 0, s, c)
	if (axis = "Y")
		return array(c, 0, s, 0, 1, 0, -s, 0, c)
	return array(c, -s, 0, s, c, 0, 0, 0, 1)
}

/// mocap_mat_rot(wm)
/// @arg wm
/// @desc The rotation part of a joint_world result.

function mocap_mat_rot(wm)
{
	return array(wm[0], wm[1], wm[2], wm[3], wm[4], wm[5], wm[6], wm[7], wm[8])
}

/// mocap_mat_char(m)
/// @arg m
/// @desc P * m * P with P the Y<->Z axis swap: the frame conversion
/// between BVH world axes and Mine-imator part-local axes (entry
/// shuffle; the conjugation keeps the matrix a proper rotation).

function mocap_mat_char(m)
{
	return array(m[0], m[2], m[1], m[6], m[8], m[7], m[3], m[5], m[4])
}

/// mocap_mat_root_world(wm)
/// @arg wm
/// @desc S * R * S with S = P: a joint's world rotation read in
/// Mine-imator's world axes (BVH y(up) -> Z, z(forward) -> Y).

function mocap_mat_root_world(wm)
{
	var R;
	R = mocap_mat_rot(wm)
	return mocap_mat_mul(array(1, 0, 0, 0, 0, 1, 0, 1, 0), mocap_mat_mul(R, array(1, 0, 0, 0, 0, 1, 0, 1, 0)))
}

/// mocap_mat_to_gm(m, comp)
/// @arg m
/// @arg comp
/// @desc Euler angle component (0 = X, 1 = Y, 2 = Z) of a math
/// rotation matrix, X->Y->Z extrinsic (M = Rz * Ry * Rx), negated into
/// GameMaker's clockwise-positive sense (matrix_build order).

function mocap_mat_to_gm(m, comp)
{
	var cy, ax, ay, az;
	cy = sqrt(m[0]*m[0] + m[3]*m[3])
	if (cy > 0.000001)
	{
		ax = radtodeg(arctan2(m[7], m[8]))
		ay = radtodeg(arcsin(clamp(-m[6], -1, 1)))
		az = radtodeg(arctan2(m[3], m[0]))
	}
	else
	{
		// Gimbal lock: the X and Z rotations fold together; keep X
		// and drop Z. The sign of the Y angle picks the fold
		ax = radtodeg(arctan2(m[1] * sign(-m[6]), m[4]))
		ay = radtodeg(arcsin(clamp(-m[6], -1, 1)))
		az = 0
	}
	if (comp = 0)
		return -ax
	if (comp = 1)
		return -ay
	return -az
}

/// mocap_gm_rot_to_mat(gx, gy, gz)
/// @arg gx
/// @arg gy
/// @arg gz
/// @desc GameMaker euler angles (clockwise-positive, X applied first,
/// extrinsic) as a math rotation matrix: M = Rz(-gz) * Ry(-gy) * Rx(-gx).
/// The inverse of mocap_mat_to_gm.

function mocap_gm_rot_to_mat(gx, gy, gz)
{
	return mocap_mat_mul(mocap_axis_rot("Z", -gz), mocap_mat_mul(mocap_axis_rot("Y", -gy), mocap_axis_rot("X", -gx)))
}

/// mocap_joint_world(moc, ji, base)
/// @arg moc
/// @arg ji
/// @arg base
/// @desc Forward kinematics: the world rotation and position of joint
/// ji at the frame whose channel data starts at motion[base]. Returns
/// a 12-element array [m0..m8, px, py, pz] with the math rotation
/// matrix and the BVH-world position. The first rotation channel is
/// the outermost (BVH order); a root joint's position channels replace
/// the position, a child's add along the parent's local axes (column
/// form, matching the offset translation).

function mocap_joint_world(moc, ji, base)
{
	var parents, offx, offy, offz, posch, rotorder, chanstart, motion;
	var chain, chainn, j, k, c, L, R, Rprev, px, py, pz, v, ai, ro, ron;
	
	parents = moc[? "parent"]
	offx = moc[? "offx"]
	offy = moc[? "offy"]
	offz = moc[? "offz"]
	posch = moc[? "posch"]
	rotorder = moc[? "rotorder"]
	chanstart = moc[? "chanstart"]
	motion = moc[? "motion"]
	
	// The chain from the joint up to the root
	chain = array()
	chainn = 0
	j = ji
	while (j >= 0)
	{
		chain[chainn] = j
		chainn++
		j = parents[j]
	}
	
	// A plain 9-element row-major identity (MAT_IDENTITY would be the
	// runtime's 16-element GameMaker matrix)
	R = array(1, 0, 0, 0, 1, 0, 0, 0, 1)
	Rprev = array(1, 0, 0, 0, 1, 0, 0, 0, 1)
	px = 0
	py = 0
	pz = 0
	
	for (k = chainn - 1; k >= 0; k--)
	{
		j = chain[k]
		L = array(1, 0, 0, 0, 1, 0, 0, 0, 1)
		ai = chanstart[j] + posch[j] + base
		ro = rotorder[j]
		ron = string_length(ro)
		for (c = 0; c < ron; c++)
		{
			L = mocap_mat_mul(L, mocap_axis_rot(string_char_at(ro, c + 1), motion[ai + c]))
		}
		R = mocap_mat_mul(L, Rprev)
		
		if (parents[j] < 0)
		{
			px = 0
			py = 0
			pz = 0
			for (c = 0; c < posch[j]; c++)
			{
				v = motion[chanstart[j] + base + c]
				if (c = 0)
					px = v
				else if (c = 1)
					py = v
				else
					pz = v
			}
		}
		else
		{
			px += Rprev[0]*offx[j] + Rprev[1]*offy[j] + Rprev[2]*offz[j]
			py += Rprev[3]*offx[j] + Rprev[4]*offy[j] + Rprev[5]*offz[j]
			pz += Rprev[6]*offx[j] + Rprev[7]*offy[j] + Rprev[8]*offz[j]
			for (c = 0; c < posch[j]; c++)
			{
				v = motion[chanstart[j] + base + c]
				px += Rprev[c] * v
				py += Rprev[3 + c] * v
				pz += Rprev[6 + c] * v
			}
		}
		
		Rprev = R
	}
	
	return array(R[0], R[1], R[2], R[3], R[4], R[5], R[6], R[7], R[8], px, py, pz)
}

/// mocap_vec_cross(a, b)
/// @arg a
/// @arg b

function mocap_vec_cross(a, b)
{
	var r;
	r = array(3)
	r[0] = a[1]*b[2] - a[2]*b[1]
	r[1] = a[2]*b[0] - a[0]*b[2]
	r[2] = a[0]*b[1] - a[1]*b[0]
	return r
}

/// mocap_vec_dot(a, b)
/// @arg a
/// @arg b

function mocap_vec_dot(a, b)
{
	return a[0]*b[0] + a[1]*b[1] + a[2]*b[2]
}

/// mocap_vec_normalize(v)
/// @arg v
/// @desc Returns the zero vector when the length is negligible.

function mocap_vec_normalize(v)
{
	var l;
	l = sqrt(mocap_vec_dot(v, v))
	if (l < 0.000001)
		return array(0, 0, 0)
	return array(v[0] / l, v[1] / l, v[2] / l)
}

/// mocap_mat_vec(m, v)
/// @arg m
/// @arg v

function mocap_mat_vec(m, v)
{
	var r;
	r = array(3)
	r[0] = m[0]*v[0] + m[1]*v[1] + m[2]*v[2]
	r[1] = m[3]*v[0] + m[4]*v[1] + m[5]*v[2]
	r[2] = m[6]*v[0] + m[7]*v[1] + m[8]*v[2]
	return r
}

/// mocap_limb_axis(d1, face, nprev)
/// @arg d1
/// @arg face
/// @arg nprev
/// @desc The lateral axis of a limb: perpendicular to the limb
/// direction d1, on the side the character's facing rotates around
/// the limb towards. For a normally posed character this is the
/// elbow/knee hinge axis. Falls back to the world up axis, then the
/// previous frame's axis. d1 must be normalized.

function mocap_limb_axis(d1, face, nprev)
{
	var n, d;
	
	n = mocap_vec_cross(d1, face)
	if (mocap_vec_dot(n, n) < 0.0025)
		n = mocap_vec_cross(d1, array(0, 0, 1))
	if (mocap_vec_dot(n, n) < 0.0025)
		n = nprev
	if (mocap_vec_dot(n, n) < 0.0025)
		n = array(1, 0, 0)
	
	// Keep it perpendicular to the limb
	d = mocap_vec_dot(n, d1)
	n = mocap_vec_normalize(array(n[0] - d1[0] * d, n[1] - d1[1] * d, n[2] - d1[2] * d))
	if (mocap_vec_dot(n, n) = 0)
		return nprev
	return n
}

/// mocap_limb_lookat(n, d1)
/// @arg n
/// @arg d1
/// @desc The part rotation matrix for a limb part from its direction
/// and lateral axis: the part's local X axis maps to n (the hinge),
/// the local -Z axis (the direction the limb geometry hangs at rest)
/// maps to the limb direction d1. Both must be normalized.

function mocap_limb_lookat(n, d1)
{
	var z, y;
	
	z = array(-d1[0], -d1[1], -d1[2])
	y = mocap_vec_cross(z, n)
	
	return array(n[0], y[0], z[0],  n[1], y[1], z[1],  n[2], y[2], z[2])
}
