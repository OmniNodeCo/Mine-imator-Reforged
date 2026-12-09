/// mocap_apply(character, moc, [history])
/// @arg character
/// @arg moc
/// @arg [history]
/// @desc Applies a parsed BVH motion capture (from mocap_read_bvh) to a
/// character timeline: the skeleton's joints are mapped onto the
/// character's parts (body, head, arms and legs, with forearms and
/// shins driving the elbow and knee bends), the root motion moves the
/// character itself. Limb parts are baked by looking at the direction
/// the BVH limb points and bending the lower half by the angle the
/// lower joint deviates, so any rest pose and joint naming works. The
/// character's forward is resolved from the toes (some rigs' hip bones
/// face backward, which would flip every flexion sign). Bakes one
/// keyframe per motion frame, scaled to the project tempo so the
/// motion keeps its real-world duration. When a history object is
/// submitted, every created keyframe and every value overwritten in a
/// pre-existing keyframe is recorded in it so the action can undo the
/// whole import in one step. Returns the frame count, or 0 when the
/// skeleton could not be mapped.

function mocap_apply(char, moc, hobj = null)
{
	var names, njoints;
	var motion, frames, ftime, totalch;
	var mapj, pos;
	var bodytl, headtl, armrtl, armltl, legrtl, legltl;
	var frame, base, flex;
	var W0, Wh, Wj, Wl, Wt, Xh, Xh0, Xs, Xpar, M, K, Rinit;
	var d1, d2, n, nr, nl, nrl, nll, tipr, tipl, tiprl, tippll, toe;
	var rootx, rooty, rootz, hy, s, disp;
	var ax, ay, az, fsign, fstep, f, dd, comp, cn, hf, vdot;
	var tls, vroot, vrot, vlimb, i, part, p;
	
	names = moc[? "name"]
	motion = moc[? "motion"]
	frames = moc[? "frames"]
	ftime = moc[? "ftime"]
	totalch = moc[? "totalch"]
	njoints = moc[? "joints"]
	
	// Joint mapping
	mapj = mocap_joints_map(moc)
	if (mapj = -1)
		return 0
	
	// The character's parts by model name
	bodytl = null
	headtl = null
	armrtl = null
	armltl = null
	legrtl = null
	legltl = null
	if (char.part_list != null)
	{
		for (part = 0; part < ds_list_size(char.part_list); part++)
		{
			p = char.part_list[|part]
			if (p.model_part_name = "body")
				bodytl = p
			else if (p.model_part_name = "head")
				headtl = p
			else if (p.model_part_name = "right_arm")
				armrtl = p
			else if (p.model_part_name = "left_arm")
				armltl = p
			else if (p.model_part_name = "right_leg")
				legrtl = p
			else if (p.model_part_name = "left_leg")
				legltl = p
		}
	}
	
	// Scale: the BVH hip height maps onto the character's (0.75 blocks)
	W0 = mocap_joint_world(moc, mapj[0], 0)
	hy = W0[10]
	if (hy < 0.05)
		hy = 90
	s = 0.75 / hy
	
	// The root bakes the hips' world rotation relative to the first
	// frame, on top of the character's current rotation; K maps the
	// BVH world (with Y and Z swapped into Mine-imator's part frame)
	// onto the character's initial world frame
	Xh0 = mocap_mat_root_world(W0)
	Rinit = mocap_gm_rot_to_mat(char.value[e_value.ROT_X], char.value[e_value.ROT_Y], char.value[e_value.ROT_Z])
	K = mocap_mat_mul(Rinit, mocap_mat_transpose(Xh0))
	rootx = char.value[e_value.POS_X]
	rooty = char.value[e_value.POS_Y]
	rootz = char.value[e_value.POS_Z]
	
	// The joints the limb tips are read from (wrists and ankles, or
	// whatever children the lower joints have)
	tipr = mocap_child_joint(moc, mapj[4])
	tipl = mocap_child_joint(moc, mapj[6])
	tiprl = mocap_child_joint(moc, mapj[8])
	tippll = mocap_child_joint(moc, mapj[10])
	
	// The hips' local Z axis tracks the character's facing, but bone
	// frames are a rig convention: some rigs have it pointing backward.
	// The toes settle the sign (toes point forward); without feet, the
	// knee fold direction does (knees fold backward, and real motions
	// flex far more than they hyperextend)
	fsign = 0
	fstep = max(1, floor(frames / 12))
	for (f = 0; f < frames; f += fstep)
	{
		base = f * totalch
		Wh = mocap_joint_world(moc, mapj[0], base)
		Xh = mocap_mat_root_world(Wh)
		hf = array(Xh[1], Xh[4], Xh[7])
		if (tiprl >= 0)
		{
			toe = mocap_child_joint(moc, tiprl)
			if (toe >= 0)
			{
				Wl = mocap_joint_world(moc, tiprl, base)
				Wt = mocap_joint_world(moc, toe, base)
				fsign += mocap_vec_dot(array(Wt[9] - Wl[9], Wt[11] - Wl[11], Wt[10] - Wl[10]), hf)
			}
		}
		if (tippll >= 0)
		{
			toe = mocap_child_joint(moc, tippll)
			if (toe >= 0)
			{
				Wl = mocap_joint_world(moc, tippll, base)
				Wt = mocap_joint_world(moc, toe, base)
				fsign += mocap_vec_dot(array(Wt[9] - Wl[9], Wt[11] - Wl[11], Wt[10] - Wl[10]), hf)
			}
		}
	}
	if (abs(fsign) < 0.05)
	{
		// No feet to read the forward from: the knee fold direction
		// votes instead, weighted by how far the knee is bent
		for (f = 0; f < frames; f += fstep)
		{
			base = f * totalch
			Wh = mocap_joint_world(moc, mapj[0], base)
			Xh = mocap_mat_root_world(Wh)
			hf = array(Xh[1], Xh[4], Xh[7])
			if (mapj[7] >= 0 && mapj[8] >= 0 && tiprl >= 0)
			{
				Wj = mocap_joint_world(moc, mapj[7], base)
				Wl = mocap_joint_world(moc, mapj[8], base)
				Wt = mocap_joint_world(moc, tiprl, base)
				d1 = mocap_vec_normalize(array(Wl[9] - Wj[9], Wl[11] - Wj[11], Wl[10] - Wj[10]))
				d2 = mocap_vec_normalize(array(Wt[9] - Wl[9], Wt[11] - Wl[11], Wt[10] - Wl[10]))
				dd = mocap_vec_dot(d1, d2)
				comp = array(d2[0] - d1[0] * dd, d2[1] - d1[1] * dd, d2[2] - d1[2] * dd)
				cn = sqrt(mocap_vec_dot(comp, comp))
				if (cn > 0.000001)
					fsign -= mocap_vec_dot(comp, hf) * cn
			}
			if (mapj[9] >= 0 && mapj[10] >= 0 && tippll >= 0)
			{
				Wj = mocap_joint_world(moc, mapj[9], base)
				Wl = mocap_joint_world(moc, mapj[10], base)
				Wt = mocap_joint_world(moc, tippll, base)
				d1 = mocap_vec_normalize(array(Wl[9] - Wj[9], Wl[11] - Wj[11], Wl[10] - Wj[10]))
				d2 = mocap_vec_normalize(array(Wt[9] - Wl[9], Wt[11] - Wl[11], Wt[10] - Wl[10]))
				dd = mocap_vec_dot(d1, d2)
				comp = array(d2[0] - d1[0] * dd, d2[1] - d1[1] * dd, d2[2] - d1[2] * dd)
				cn = sqrt(mocap_vec_dot(comp, comp))
				if (cn > 0.000001)
					fsign -= mocap_vec_dot(comp, hf) * cn
			}
		}
	}
	if (fsign < 0)
		fsign = -1
	else
		fsign = 1
	
	// History recording: created keyframes by instance id, overwritten
	// values with their originals. The history object's counters are
	// initialized by the caller once per import (this function only
	// appends, so several characters can share one history entry)
	tls = array(char)
	if (bodytl != null)
		tls[array_length(tls)] = bodytl
	if (headtl != null)
		tls[array_length(tls)] = headtl
	if (armrtl != null)
		tls[array_length(tls)] = armrtl
	if (armltl != null)
		tls[array_length(tls)] = armltl
	if (legrtl != null)
		tls[array_length(tls)] = legrtl
	if (legltl != null)
		tls[array_length(tls)] = legltl
	if (hobj != null)
	{
		for (i = 0; i < array_length(tls); i++)
		{
			hobj.tl_ids[hobj.tl_amount] = save_id_get(tls[i])
			hobj.tl_amount++
		}
	}
	
	// The value indices each kind of timeline bakes
	vroot = array(e_value.POS_X, e_value.POS_Y, e_value.POS_Z, e_value.ROT_X, e_value.ROT_Y, e_value.ROT_Z)
	vrot = array(e_value.ROT_X, e_value.ROT_Y, e_value.ROT_Z)
	vlimb = array(e_value.ROT_X, e_value.ROT_Y, e_value.ROT_Z, e_value.BEND_ANGLE_X)
	
	// Carried lateral axes for the limbs
	nr = array(0, 0, 0)
	nl = array(0, 0, 0)
	nrl = array(0, 0, 0)
	nll = array(0, 0, 0)
	
	// Bake one keyframe per motion frame
	for (frame = 0; frame < frames; frame++)
	{
		base = frame * totalch
		pos = round(frame * ftime * app.project_tempo)
		
		// Root: hips world rotation and position
		Wh = mocap_joint_world(moc, mapj[0], base)
		Xh = mocap_mat_root_world(Wh)
		M = mocap_mat_mul(K, Xh)
		ax = mocap_mat_to_gm(M, 0)
		ay = mocap_mat_to_gm(M, 1)
		az = mocap_mat_to_gm(M, 2)
		// Root motion, rotated into the character's initial frame
		disp = mocap_mat_vec(K, array((Wh[9] - W0[9]) * s, (Wh[11] - W0[11]) * s, (Wh[10] - W0[10]) * s))
		mocap_kf_write(char, pos, hobj, vroot, array(rootx + disp[0], rooty + disp[1], rootz + disp[2], ax, ay, az))
		
		// The character's facing (part frame: +Y forward)
		var face;
		face = array(fsign * Xh[1], fsign * Xh[4], fsign * Xh[7])
		
		// Body: spine relative to the hips
		Xs = null
		if (bodytl != null && mapj[1] >= 0)
		{
			Wj = mocap_joint_world(moc, mapj[1], base)
			Xs = mocap_mat_root_world(Wj)
			M = mocap_mat_mul(mocap_mat_transpose(Xh), Xs)
			ax = mocap_mat_to_gm(M, 0)
			ay = mocap_mat_to_gm(M, 1)
			az = mocap_mat_to_gm(M, 2)
			mocap_kf_write(bodytl, pos, hobj, vrot, array(ax, ay, az))
		}
		
		// Head: relative to the body (or the root when there is none)
		if (headtl != null && mapj[2] >= 0)
		{
			Wj = mocap_joint_world(moc, mapj[2], base)
			M = mocap_mat_mul(mocap_mat_transpose(Xs != null ? Xs : Xh), mocap_mat_root_world(Wj))
			ax = mocap_mat_to_gm(M, 0)
			ay = mocap_mat_to_gm(M, 1)
			az = mocap_mat_to_gm(M, 2)
			mocap_kf_write(headtl, pos, hobj, vrot, array(ax, ay, az))
		}
		
		// Limbs: the part is oriented along the upper limb direction
		// with its local X (bend) axis on the limb's lateral axis, and
		// the lower half bends by the deviation of the lower limb
		// (positive = flexion on both arms and legs)
		// Right arm
		if (armrtl != null && mapj[3] >= 0)
		{
			Xpar = (bodytl != null && mapj[1] >= 0 && armrtl.part_of = bodytl) ? Xs : Xh
			if (mapj[4] >= 0 && Xpar != null)
			{
				Wj = mocap_joint_world(moc, mapj[3], base)
				Wl = mocap_joint_world(moc, mapj[4], base)
				d1 = mocap_vec_normalize(array(Wl[9] - Wj[9], Wl[11] - Wj[11], Wl[10] - Wj[10]))
				nr = mocap_limb_axis(d1, face, nr)
				M = mocap_limb_lookat(nr, d1)
				M = mocap_mat_mul(mocap_mat_transpose(Xpar), M)
				flex = 0
				if (tipr >= 0 && mocap_vec_dot(d1, d1) > 0)
				{
					Wt = mocap_joint_world(moc, tipr, base)
					d2 = mocap_vec_normalize(array(Wt[9] - Wl[9], Wt[11] - Wl[11], Wt[10] - Wl[10]))
					flex = radtodeg(arctan2(mocap_vec_dot(mocap_vec_cross(d1, d2), nr), mocap_vec_dot(d1, d2)))
				}
				ax = mocap_mat_to_gm(M, 0)
				ay = mocap_mat_to_gm(M, 1)
				az = mocap_mat_to_gm(M, 2)
				mocap_kf_write(armrtl, pos, hobj, vlimb, array(ax, ay, az, flex))
			}
			else if (Xpar != null)
			{
				Wj = mocap_joint_world(moc, mapj[3], base)
				M = mocap_mat_mul(mocap_mat_transpose(Xpar), mocap_mat_root_world(Wj))
				ax = mocap_mat_to_gm(M, 0)
				ay = mocap_mat_to_gm(M, 1)
				az = mocap_mat_to_gm(M, 2)
				mocap_kf_write(armrtl, pos, hobj, vlimb, array(ax, ay, az, 0))
			}
		}
		// Left arm
		if (armltl != null && mapj[5] >= 0)
		{
			Xpar = (bodytl != null && mapj[1] >= 0 && armltl.part_of = bodytl) ? Xs : Xh
			if (mapj[6] >= 0 && Xpar != null)
			{
				Wj = mocap_joint_world(moc, mapj[5], base)
				Wl = mocap_joint_world(moc, mapj[6], base)
				d1 = mocap_vec_normalize(array(Wl[9] - Wj[9], Wl[11] - Wj[11], Wl[10] - Wj[10]))
				nl = mocap_limb_axis(d1, face, nl)
				M = mocap_limb_lookat(nl, d1)
				M = mocap_mat_mul(mocap_mat_transpose(Xpar), M)
				flex = 0
				if (tipl >= 0 && mocap_vec_dot(d1, d1) > 0)
				{
					Wt = mocap_joint_world(moc, tipl, base)
					d2 = mocap_vec_normalize(array(Wt[9] - Wl[9], Wt[11] - Wl[11], Wt[10] - Wl[10]))
					flex = radtodeg(arctan2(mocap_vec_dot(mocap_vec_cross(d1, d2), nl), mocap_vec_dot(d1, d2)))
				}
				ax = mocap_mat_to_gm(M, 0)
				ay = mocap_mat_to_gm(M, 1)
				az = mocap_mat_to_gm(M, 2)
				mocap_kf_write(armltl, pos, hobj, vlimb, array(ax, ay, az, flex))
			}
			else if (Xpar != null)
			{
				Wj = mocap_joint_world(moc, mapj[5], base)
				M = mocap_mat_mul(mocap_mat_transpose(Xpar), mocap_mat_root_world(Wj))
				ax = mocap_mat_to_gm(M, 0)
				ay = mocap_mat_to_gm(M, 1)
				az = mocap_mat_to_gm(M, 2)
				mocap_kf_write(armltl, pos, hobj, vlimb, array(ax, ay, az, 0))
			}
		}
		// Right leg
		if (legrtl != null && mapj[7] >= 0)
		{
			Xpar = (bodytl != null && mapj[1] >= 0 && legrtl.part_of = bodytl) ? Xs : Xh
			if (mapj[8] >= 0 && Xpar != null)
			{
				Wj = mocap_joint_world(moc, mapj[7], base)
				Wl = mocap_joint_world(moc, mapj[8], base)
				d1 = mocap_vec_normalize(array(Wl[9] - Wj[9], Wl[11] - Wj[11], Wl[10] - Wj[10]))
				nrl = mocap_limb_axis(d1, face, nrl)
				M = mocap_limb_lookat(nrl, d1)
				M = mocap_mat_mul(mocap_mat_transpose(Xpar), M)
				flex = 0
				if (tiprl >= 0 && mocap_vec_dot(d1, d1) > 0)
				{
					Wt = mocap_joint_world(moc, tiprl, base)
					d2 = mocap_vec_normalize(array(Wt[9] - Wl[9], Wt[11] - Wl[11], Wt[10] - Wl[10]))
					flex = -radtodeg(arctan2(mocap_vec_dot(mocap_vec_cross(d1, d2), nrl), mocap_vec_dot(d1, d2)))
				}
				ax = mocap_mat_to_gm(M, 0)
				ay = mocap_mat_to_gm(M, 1)
				az = mocap_mat_to_gm(M, 2)
				mocap_kf_write(legrtl, pos, hobj, vlimb, array(ax, ay, az, flex))
			}
			else if (Xpar != null)
			{
				Wj = mocap_joint_world(moc, mapj[7], base)
				M = mocap_mat_mul(mocap_mat_transpose(Xpar), mocap_mat_root_world(Wj))
				ax = mocap_mat_to_gm(M, 0)
				ay = mocap_mat_to_gm(M, 1)
				az = mocap_mat_to_gm(M, 2)
				mocap_kf_write(legrtl, pos, hobj, vlimb, array(ax, ay, az, 0))
			}
		}
		// Left leg
		if (legltl != null && mapj[9] >= 0)
		{
			Xpar = (bodytl != null && mapj[1] >= 0 && legltl.part_of = bodytl) ? Xs : Xh
			if (mapj[10] >= 0 && Xpar != null)
			{
				Wj = mocap_joint_world(moc, mapj[9], base)
				Wl = mocap_joint_world(moc, mapj[10], base)
				d1 = mocap_vec_normalize(array(Wl[9] - Wj[9], Wl[11] - Wj[11], Wl[10] - Wj[10]))
				nll = mocap_limb_axis(d1, face, nll)
				M = mocap_limb_lookat(nll, d1)
				M = mocap_mat_mul(mocap_mat_transpose(Xpar), M)
				flex = 0
				if (tippll >= 0 && mocap_vec_dot(d1, d1) > 0)
				{
					Wt = mocap_joint_world(moc, tippll, base)
					d2 = mocap_vec_normalize(array(Wt[9] - Wl[9], Wt[11] - Wl[11], Wt[10] - Wl[10]))
					flex = -radtodeg(arctan2(mocap_vec_dot(mocap_vec_cross(d1, d2), nll), mocap_vec_dot(d1, d2)))
				}
				ax = mocap_mat_to_gm(M, 0)
				ay = mocap_mat_to_gm(M, 1)
				az = mocap_mat_to_gm(M, 2)
				mocap_kf_write(legltl, pos, hobj, vlimb, array(ax, ay, az, flex))
			}
			else if (Xpar != null)
			{
				Wj = mocap_joint_world(moc, mapj[9], base)
				M = mocap_mat_mul(mocap_mat_transpose(Xpar), mocap_mat_root_world(Wj))
				ax = mocap_mat_to_gm(M, 0)
				ay = mocap_mat_to_gm(M, 1)
				az = mocap_mat_to_gm(M, 2)
				mocap_kf_write(legltl, pos, hobj, vlimb, array(ax, ay, az, 0))
			}
		}
	}
	
	// Restore the current values of the affected timelines (the bake
	// left them at the last motion frame)
	for (i = 0; i < array_length(tls); i++)
	{
		with (tls[i])
			tl_update_values()
	}
	
	return frames
}

/// mocap_joints_map(moc)
/// @arg moc
/// @desc Maps the skeleton of a parsed BVH onto the character's joints:
/// exact and alias names first, then substring matches. Returns an
/// array of 11 joint indices (hips, spine, head, right/left arm,
/// right/left forearm, right/left leg, right/left shin), or -1 when
/// the skeleton lacks a root, a spine and at least one limb.

function mocap_joints_map(moc)
{
	var names, njoints, keys, aliases, mapj;
	var a, i, j, nl;
	
	names = moc[? "name"]
	njoints = moc[? "joints"]
	
	// Lowercased names once
	nl = array()
	for (j = 0; j < njoints; j++)
		nl[j] = string_lower(names[j])
	
	// Joint mapping, case-insensitive with the usual aliases
	keys = array("hips", "spine", "head", "rarm", "rfarm", "larm", "lfarm", "rleg", "rshin", "lleg", "lshin")
	aliases = array(
		array("hips", "hip", "pelvis", "root", "bip01pelvis"),
		array("spine2", "spine1", "spine", "chest", "torso", "lowerback", "abdomen", "upperback"),
		array("head", "neck1", "neck"),
		array("rightarm", "rightshoulder", "rshoulder", "ruparm", "arm_r", "rarm", "r_arm", "rightupperarm"),
		array("rightforearm", "rightelbow", "relbow", "forearm_r", "rforearm", "rightlowerarm"),
		array("leftarm", "leftshoulder", "lshoulder", "luparm", "arm_l", "larm", "l_arm", "leftupperarm"),
		array("leftforearm", "leftelbow", "lelbow", "forearm_l", "lforearm", "leftlowerarm"),
		array("rightupleg", "righthip", "rhip", "rleg", "r_leg", "rightleg", "thigh_r", "rupleg"),
		array("rightknee", "rknee", "shin_r", "rshin", "r_shin", "rightshin", "rightlowerleg", "rightleg"),
		array("leftupleg", "lefthip", "lhip", "lleg", "l_leg", "leftleg", "thigh_l", "lupleg"),
		array("leftknee", "lknee", "shin_l", "lshin", "l_shin", "leftshin", "leftlowerleg", "leftleg")
	)
	mapj = array(-1, -1, -1, -1, -1, -1, -1, -1, -1, -1, -1)
	for (i = 0; i < array_length(keys); i++)
	{
		for (j = 0; j < njoints; j++)
		{
			if (nl[j] = keys[i])
			{
				mapj[i] = j
				break
			}
		}
		if (mapj[i] >= 0)
			continue
		for (a = 0; a < array_length(aliases[i]) && mapj[i] < 0; a++)
		{
			for (j = 0; j < njoints; j++)
			{
				if (nl[j] = aliases[i][a])
				{
					mapj[i] = j
					break
				}
			}
		}
		if (mapj[i] >= 0)
			continue
		for (a = 0; a < array_length(aliases[i]) && mapj[i] < 0; a++)
		{
			for (j = 0; j < njoints; j++)
			{
				if (string_pos(aliases[i][a], nl[j]) > 0)
				{
					mapj[i] = j
					break
				}
			}
		}
	}
	
	// Need a root, a spine and at least one limb
	if (mapj[0] < 0 || mapj[1] < 0 || (mapj[3] < 0 && mapj[5] < 0 && mapj[7] < 0 && mapj[9] < 0))
		return -1
	
	return mapj
}

/// mocap_child_joint(moc, j)
/// @arg moc
/// @arg j
/// @desc The first child joint of joint j (real joints before end
/// sites, which usually sit at the segment tip), or -1 when it has
/// none. Read-only.

function mocap_child_joint(moc, j)
{
	var names, parents, njoints;
	var i;
	
	if (j < 0)
		return -1
	
	names = moc[? "name"]
	parents = moc[? "parent"]
	njoints = moc[? "joints"]
	
	for (i = 0; i < njoints; i++)
	{
		if (parents[i] = j && string_pos("EndSite", names[i]) != 1)
			return i
	}
	for (i = 0; i < njoints; i++)
	{
		if (parents[i] = j)
			return i
	}
	
	return -1
}

/// mocap_kf_write(timeline, position, [history], value indices, values)
/// @arg timeline
/// @arg position
/// @arg [history]
/// @arg value indices
/// @arg values
/// @desc Bakes one keyframe's values onto a timeline. When a keyframe
/// already sits at the position its values are overwritten in place
/// (the old values recorded in the history object so undo restores
/// them) instead of stacking a second keyframe next to it; otherwise
/// the timeline's current values are set and a new keyframe is added,
/// its instance id recorded so undo removes exactly the keyframes this
/// bake created.

function mocap_kf_write(tl, pos, hobj, vi, vv)
{
	var kf, i;
	
	kf = mocap_find_keyframe(tl, pos)
	if (kf != null)
	{
		for (i = 0; i < array_length(vi); i++)
		{
			if (hobj != null)
			{
				hobj.reuse_kf[hobj.reuse_amount] = kf
				hobj.reuse_vi[hobj.reuse_amount] = vi[i]
				hobj.reuse_old[hobj.reuse_amount] = kf.value[vi[i]]
				hobj.reuse_amount++
			}
			kf.value[vi[i]] = vv[i]
		}
	}
	else
	{
		with (tl)
		{
			for (i = 0; i < array_length(vi); i++)
				value[vi[i]] = vv[i]
			kf = tl_keyframe_add(pos)
		}
		if (hobj != null)
		{
			hobj.grp_kf[hobj.grp_amount] = kf
			hobj.grp_amount++
		}
	}
}

/// mocap_find_keyframe(timeline, position)
/// @arg timeline
/// @arg position
/// @desc Returns the keyframe of the given timeline at the given
/// position, or null when there is none. Read-only.

function mocap_find_keyframe(tl, pos)
{
	var k, kflist, kfcount;
	
	with (tl)
	{
		kflist = keyframe_list
		kfcount = ds_list_size(kflist)
		for (k = 0; k < kfcount; k++)
		{
			if (kflist[|k].position = pos)
				return kflist[|k]
		}
	}
	
	return null
}
