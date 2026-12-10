/// action_toolbar_import_mocap()
/// @desc Imports a BVH motion capture file and bakes it onto every
/// selected character (a selected body part counts as its rig) as
/// keyframes: the root motion and rotation onto the character itself,
/// the pose onto body, head, arms and legs with the forearms and shins
/// driving the elbow and knee bends. Fully undoable: undo removes
/// exactly the keyframes the import created and restores any keyframes
/// it overwrote - the user's own keyframes are never touched.

function action_toolbar_import_mocap()
{
	var fn, moc, frames, count, total;
	var hobj, rigroots, i, tl;
	
	if (history_undo)
	{
		with (history_data)
		{
			// Remove exactly the keyframes this import created
			// (recorded instance ids - no searching by position, which
			// could hit a keyframe the user made themselves)
			for (var g = 0; g < grp_amount; g++)
			{
				if (instance_exists(grp_kf[g]))
				{
					with (grp_kf[g])
						instance_destroy()
				}
			}
			
			// Restore the values the import overwrote in pre-existing
			// keyframes
			for (var o = 0; o < reuse_amount; o++)
			{
				if (instance_exists(reuse_kf[o]))
				{
					with (reuse_kf[o])
						value[other.reuse_vi[o]] = other.reuse_old[o]
				}
			}
			
			// Recompute the current values of every affected timeline
			for (var t = 0; t < tl_amount; t++)
			{
				var tl_undo;
				tl_undo = save_id_find(tl_ids[t])
				if (tl_undo = null)
					continue
				
				with (tl_undo)
					tl_update_values()
			}
		}
	}
	else if (history_redo)
	{
		with (history_data)
		{
			// Re-run the bake onto the same characters: the same
			// pre-existing keyframes are overwritten again, the
			// keyframes the import created are re-created and their
			// new ids recorded so the next undo removes exactly those
			grp_amount = 0
			reuse_amount = 0
			tl_amount = 0
			
			for (var c = 0; c < char_amount; c++)
			{
				var tl_redo;
				tl_redo = save_id_find(char_ids[c])
				if (tl_redo = null)
					continue
				
				mocap_apply(tl_redo, moc, id)
			}
		}
	}
	else
	{
		// Selection check: any selected rig (a selected body part
		// counts as its rig root) can receive the motion capture
		rigroots = ds_list_create()
		with (obj_timeline)
		{
			if (selected)
			{
				if (type = e_tl_type.CHARACTER || type = e_tl_type.SPECIAL_BLOCK || type = e_tl_type.MODEL)
				{
					if (ds_list_find_index(rigroots, id) < 0)
						ds_list_add(rigroots, id)
				}
				else if (type = e_tl_type.BODYPART && part_of != null
					&& (part_of.type = e_tl_type.CHARACTER || part_of.type = e_tl_type.SPECIAL_BLOCK || part_of.type = e_tl_type.MODEL)
					&& ds_list_find_index(rigroots, part_of) < 0)
				{
					ds_list_add(rigroots, part_of)
				}
			}
		}
		total = ds_list_size(rigroots)
		ds_list_destroy(rigroots)
		if (total = 0)
		{
			toast_new(e_toast.INFO, text_get("mocapnocharacter"))
			return false
		}
		
		// Pick and parse the file before touching the history
		fn = file_dialog_open(text_get("filedialogopenmocap") + " (*.bvh)|*.bvh", "", "", text_get("filedialogopenmocapcaption"))
		if (fn = "" || !file_exists_lib(fn))
			return false
		
		moc = mocap_read_bvh(fn)
		if (moc = -1 || moc[? "frames"] <= 0)
		{
			toast_new(e_toast.NEGATIVE, text_get("mocapreadfailed"))
			return false
		}
		if (mocap_joints_map(moc) = -1)
		{
			toast_new(e_toast.NEGATIVE, text_get("mocapnoskeleton"))
			return false
		}
		
		hobj = history_set(action_toolbar_import_mocap)
		
		hobj.moc = moc
		hobj.char_ids = array()
		hobj.char_amount = 0
		hobj.grp_kf = array()
		hobj.grp_amount = 0
		hobj.reuse_kf = array()
		hobj.reuse_vi = array()
		hobj.reuse_old = array()
		hobj.reuse_amount = 0
		hobj.tl_ids = array()
		hobj.tl_amount = 0
		
		// Bake onto every selected rig
		rigroots = ds_list_create()
		with (obj_timeline)
		{
			if (selected)
			{
				if (type = e_tl_type.CHARACTER || type = e_tl_type.SPECIAL_BLOCK || type = e_tl_type.MODEL)
				{
					if (ds_list_find_index(rigroots, id) < 0)
						ds_list_add(rigroots, id)
				}
				else if (type = e_tl_type.BODYPART && part_of != null
					&& (part_of.type = e_tl_type.CHARACTER || part_of.type = e_tl_type.SPECIAL_BLOCK || part_of.type = e_tl_type.MODEL)
					&& ds_list_find_index(rigroots, part_of) < 0)
				{
					ds_list_add(rigroots, part_of)
				}
			}
		}
		count = 0
		frames = 0
		for (i = 0; i < ds_list_size(rigroots); i++)
		{
			tl = rigroots[|i]
			hobj.char_ids[hobj.char_amount] = save_id_get(tl)
			hobj.char_amount++
			frames = mocap_apply(tl, moc, hobj)
			if (frames > 0)
				count++
		}
		ds_list_destroy(rigroots)
		
		toast_new(e_toast.POSITIVE, text_get("mocapimported", frames, count))
		return true
	}
}
