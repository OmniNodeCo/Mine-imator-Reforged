/// shader_pack_apply(pack)
/// @arg [pack]
/// @desc Applies a shader pack to the camera being edited (or the project
/// camera): for every effect group the pack sets values for, a camera
/// effect timeline is found or created under the camera, all of the group's
/// values are reset to their defaults and the pack's values are written to
/// it. Groups the pack switches off get their effect timeline hidden.
/// Like 2.1's render presets this changes the settings directly rather
/// than as an undoable edit action. Pass no pack (or an invalid map) to
/// only reset every existing shader-scope value back to defaults.

function shader_pack_apply()
{
	var pack;
	pack = (argument_count > 0 ? argument[0] : undefined)
	
	// The camera the pack applies to: the camera being edited, the
	// project camera, or the app (global effects)
	var scope;
	scope = app
	if (tl_edit != null && instance_exists(tl_edit) && tl_edit.type = e_tl_type.CAMERA)
		scope = tl_edit
	else if (app.timeline_camera != null && instance_exists(app.timeline_camera))
		scope = app.timeline_camera
	
	// Find the camera effect timelines under the scope, per effect type
	// (the last one wins if several exist)
	var fx_tl, createdany;
	fx_tl = []
	createdany = false
	for (var g = 0; g < e_cam_fx.amount; g++)
		fx_tl[g] = null
	
	for (var t = 0; t < ds_list_size(scope.tree_list); t++)
	{
		var tl;
		tl = scope.tree_list[|t]
		if (tl.type != e_tl_type.CAMERA_EFFECT)
			continue
		fx_tl[tl.camera_effect_type] = tl
	}
	
	var values;
	values = -1
	if (ds_map_valid(pack))
		values = pack[?"values"]
	
	// Collect which effect groups the pack touches
	var groupset, groupoff, setcount;
	setcount = 0
	groupset = []
	groupoff = []
	for (var g = 0; g < e_cam_fx.amount; g++)
	{
		groupset[g] = false
		groupoff[g] = false
	}
	
	if (ds_map_valid(values))
	{
		var key;
		key = ds_map_find_first(values)
		repeat (ds_map_size(values))
		{
			var vid;
			vid = -1
			if (ds_map_exists(shader_value_map, key))
				vid = shader_value_map[?key]
			
			if (vid >= 0)
			{
				// Find the effect group this value belongs to
				for (var g = 0; g < e_cam_fx.amount; g++)
				{
					var range;
					range = camera_effect_value_range_list[|g]
					if (vid >= range[0] && vid <= range[1])
					{
						groupset[g] = true
						break
					}
				}
			}
			else if (ds_map_exists(shader_group_map, key) && !values[?key])
				groupoff[shader_group_map[?key]] = true
			
			key = ds_map_find_next(values, key)
		}
	}
	else
	{
		// Reset only: touch every effect group that has a timeline
		for (var g = 0; g < e_cam_fx.amount; g++)
			if (fx_tl[g] != null)
				groupset[g] = true
	}
	
	// Find or create the camera effect timeline for every touched group
	for (var g = 0; g < e_cam_fx.amount; g++)
	{
		if (!groupset[g])
			continue
		
		if (fx_tl[g] = null)
		{
			var newtl;
			newtl = new_tl(e_tl_type.CAMERA_EFFECT)
			with (newtl)
			{
				camera_effect_type = g
				tl_set_parent(scope)
				tl_update_type_name()
				tl_update_display_name()
			}
			fx_tl[g] = newtl
			createdany = true
			
			// Reveal the new effect in the camera hierarchy
			var par;
			par = scope
			while (par != app)
			{
				par.tree_extend = true
				par = par.parent
			}
		}
	}
	
	// Reset the groups' values to defaults, then write the pack's values
	for (var g = 0; g < e_cam_fx.amount; g++)
	{
		if (!groupset[g])
			continue
		
		with (fx_tl[g])
		{
			var range;
			range = camera_effect_value_range_list[|g]
			for (var v = range[0]; v <= range[1]; v++)
				value[v] = tl_value_default(v)
			
			if (ds_map_valid(values))
			{
				var key;
				key = ds_map_find_first(values)
				repeat (ds_map_size(values))
				{
					var vid, val;
					vid = -1
					if (ds_map_exists(shader_value_map, key))
						vid = shader_value_map[?key]
					
					if (vid >= range[0] && vid <= range[1])
					{
						val = values[?key]
						if (tl_value_is_color(vid) && is_string(val))
							val = hex_to_color(val)
						
						value[vid] = tl_value_clamp(vid, val)
						setcount++
					}
					
					key = ds_map_find_next(values, key)
				}
			}
			
			keyframe_value_cache_valid = false
		}
	}
	
	// Hide effect timelines for groups the pack switches off
	for (var g = 0; g < e_cam_fx.amount; g++)
	{
		if (groupoff[g] && !groupset[g] && fx_tl[g] != null)
			fx_tl[g].value_inherit[e_value.VISIBLE] = false
	}
	
	// Refresh the layered camera effect caches and the editors
	tl_camera_effects_reset()
	with (app)
	{
		tl_update_length()
		app_update_tl_edit()
	}
	if (createdany)
		app.frame_editor.camera_effects.show = true
	
	if (!ds_map_valid(pack))
		log("Shaders: reset camera effect values to defaults")
	else
		log("Shaders: applied", pack[?"name"], "-", setcount, "values")
	return true
}
