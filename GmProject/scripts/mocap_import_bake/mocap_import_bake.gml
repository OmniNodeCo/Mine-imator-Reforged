/// mocap_import_bake(moc)
/// @arg moc
/// @desc Bakes a parsed motion capture map (mocap_read_bvh or
/// mocap_video_convert output, both the same shape) onto every selected
/// character and records the undo history. Shared by the BVH file
/// import and the video import; the history action is
/// action_toolbar_import_mocap, whose undo/redo branches know this
/// protocol (moc, char_ids, grp_kf, reuse_*, tl_*).

function mocap_import_bake(moc)
{
	var hobj, rigroots, i, tl;
	var count, frames;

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
