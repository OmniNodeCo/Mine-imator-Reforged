/// action_toolbar_import_mocap_video()
/// @desc Imports a video of a moving person as motion capture: the
/// person is tracked in-app with the bundled pose model and the result
/// is baked onto every selected character exactly like a BVH import
/// (joint mapping, baking, undo, multi-rig - the same mocap_import_
/// bake path). The conversion blocks the app while it runs, like world
/// generation. The motion is captured in place (relative to the
/// person's hips), one person per video - crop or trim the clip to the
/// person you want, and prefer bright, clear footage.

function action_toolbar_import_mocap_video()
{
	var fn, moc;
	var rigroots, total;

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
			else if (type = e_tl_type.MODEL_PART && part_of != null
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

	// Pick the video before touching the history (the formats the
	// bundled FFmpeg can read)
	fn = file_dialog_open(text_get("filedialogopenmocapvideo") + " (*.mp4;*.m4v;*.mov;*.webm;*.mkv)|*.mp4;*.m4v;*.mov;*.webm;*.mkv", "", "", text_get("filedialogopenmocapvideocaption"))
	if (fn = "" || !file_exists_lib(fn))
		return false

	// Native conversion: track the pose, build the skeleton, return
	// the same ds_map shape mocap_read_bvh produces
	moc = mocap_video_convert(fn,
		data_directory + "Models/pose_landmark_full.tflite",
		data_directory + "Models/pose_detection.tflite",
		0, 0, 1, 0.35, 0.35, 4)
	if (moc = -1 || moc[? "frames"] <= 0)
	{
		toast_new(e_toast.NEGATIVE, text_get("mocapvideofailed"))
		return false
	}
	if (mocap_joints_map(moc) = -1)
	{
		toast_new(e_toast.NEGATIVE, text_get("mocapnoskeleton"))
		return false
	}

	return mocap_import_bake(moc)
}
