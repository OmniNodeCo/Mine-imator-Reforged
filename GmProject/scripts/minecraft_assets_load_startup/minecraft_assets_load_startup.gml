/// @desc Starts to load the Minecraft assets. Character/block/item data is
/// stored in mc_assets, while the textures are put in the mc_res resource.

function minecraft_assets_load_startup()
{
	globalvar mc_assets, mc_builder, mc_res;
	globalvar load_assets_stage, load_assets_progress, load_assets_block_index, load_assets_splash, load_assets_credits;
	globalvar load_assets_startup_dir, load_assets_dir, load_assets_file, load_assets_zip_file, load_assets_state_file_map, load_assets_model_file_map, load_assets_map, load_assets_type_map;
	globalvar asset_load_stage_logged;	globalvar load_assets_block_preview_buffer, load_assets_block_preview_ani_buffer;
	globalvar pattern_update, armor_update;
	globalvar pack_image_map;
	
	asset_load_stage_logged = ""
	log("Assets startup")
	mc_assets = new_obj(obj_minecraft_assets)
	mc_builder = new_obj(obj_builder)
	mc_res = new_obj(obj_resource)
	
	window_state = "load_assets"
	current_step = 0
	load_assets_stage = "unzip"
	load_assets_progress = 0
	load_assets_map = null
	load_assets_type_map = null
	load_assets_block_index = 0
	load_assets_block_preview_buffer = array_create(e_block_sheet.static_amount, null)
	
	window_set_min_height(load_assets_height)
	window_set_size(load_assets_width, load_assets_height)
	alarm[0] = 1
	
	pattern_update = []
	armor_update = []
	
	// Create default resource
	with (mc_res)
	{
		save_id = "minecraft"
		type = e_res_type.PACK
		display_name = "Minecraft"
		
		font_minecraft = true
		font = new_minecraft_font()
		font_preview = font
		font_no_aa = font
		
		material_format = e_material.FORMAT_NONE
		
		pack_texture_page = texture_page_create()
	}
	
	// Load assets from version in settings, if it fails, reset to default
	if (!minecraft_assets_load_startup_version())
	{
		log("Could not load " + string(app.setting_minecraft_assets_version) + " assets. Resetting to default", minecraft_assets_version)
		app.setting_minecraft_assets_version = minecraft_assets_version
		if (!minecraft_assets_load_startup_version())
		{
			// Default is missing too (e.g. development build without the
			// release assets) - fall back to the newest available version
			var newest, versionslist;
			newest = ""
			versionslist = file_find(minecraft_directory, ".midata")
			for (var v = 0; v < array_length(versionslist); v++)
			{
				var version;
				version = filename_new_ext(filename_name(versionslist[v]), "")
				
				if (version = "versions" || version = "languages" || version = "legacy")
					continue
				
				if (version_newer(version, newest))
					newest = version
			}
			
			if (newest != "")
			{
				log("Falling back to newest available assets", newest)
				app.setting_minecraft_assets_version = newest
				if (!minecraft_assets_load_startup_version())
					return false
			}
			else
				return false
		}
	}
	
	// Packs
	pack_image_map = ds_map_create()
	project_pack = mc_res
	
	return true
}
