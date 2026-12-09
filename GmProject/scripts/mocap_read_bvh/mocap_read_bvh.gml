/// mocap_read_bvh(filename)
/// @arg filename
/// @desc Parses a BVH motion capture file: the joint hierarchy (with
/// end sites as zero-channel joints), the channel layout per joint and
/// the MOTION block as flat frame-major channel data. Returns a ds_map
/// with the arrays "name", "parent", "offx"/"offy"/"offz", "posch",
/// "rotorder" and "chanstart" (all indexed by joint), plus "frames",
/// "ftime", "motion", "totalch" and "joints". Returns -1 when the file
/// cannot be read.

function mocap_read_bvh(fn)
{
	var str, toks, tokn, parts, n, i, t;
	var names, parents, offx, offy, offz, posch, rotorder, chanstart;
	var j, jointsn, stack, stackd, chan_total, frames_hdr, ftime;
	var motion, motionn, in_motion, cnt, c, ch, npos, rot, v;
	var frames, map;
	
	str = file_text_contents(fn)
	if (str = "")
		return -1
	
	// Tokenize: any whitespace separates tokens
	parts = string_split(string_replace_all(string_replace_all(string_replace_all(str, chr(13), " "), chr(10), " "), chr(9), " "), " ")
	n = array_length(parts)
	toks = array()
	tokn = 0
	for (i = 0; i < n; i++)
	{
		if (string_length(parts[i]) > 0)
		{
			toks[tokn] = parts[i]
			tokn++
		}
	}
	
	names = array()
	parents = array()
	offx = array()
	offy = array()
	offz = array()
	posch = array()
	rotorder = array()
	chanstart = array()
	jointsn = 0
	j = -1
	stack = array()
	stackd = 0
	chan_total = 0
	frames_hdr = 0
	ftime = 0
	motion = array()
	motionn = 0
	in_motion = false
	
	i = 0
	while (i < tokn)
	{
		t = toks[i]
		if (in_motion)
		{
			if (mocap_is_number(t))
			{
				motion[motionn] = real(t)
				motionn++
			}
			i++
			continue
		}
		if (t = "HIERARCHY")
		{
			i++
		}
		else if (t = "ROOT" || t = "JOINT")
		{
			j = jointsn
			names[j] = toks[i + 1]
			if (stackd > 0)
				parents[j] = stack[stackd - 1]
			else
				parents[j] = -1
			offx[j] = 0
			offy[j] = 0
			offz[j] = 0
			posch[j] = 0
			rotorder[j] = ""
			chanstart[j] = chan_total
			jointsn++
			i += 2
		}
		else if (t = "End" && i + 1 < tokn && toks[i + 1] = "Site")
		{
			// End Site: a leaf marker, not an animatable joint
			j = jointsn
			names[j] = "EndSite" + string(j)
			if (stackd > 0)
				parents[j] = stack[stackd - 1]
			else
				parents[j] = -1
			offx[j] = 0
			offy[j] = 0
			offz[j] = 0
			posch[j] = 0
			rotorder[j] = ""
			chanstart[j] = chan_total
			jointsn++
			i += 2
		}
		else if (t = "OFFSET" && j >= 0)
		{
			offx[j] = real(toks[i + 1])
			offy[j] = real(toks[i + 2])
			offz[j] = real(toks[i + 3])
			i += 4
		}
		else if (t = "CHANNELS" && j >= 0)
		{
			cnt = real(toks[i + 1])
			npos = 0
			rot = ""
			for (c = 0; c < cnt; c++)
			{
				ch = toks[i + 2 + c]
				if (string_pos("position", ch) > 0)
					npos++
				else if (string_pos("rotation", ch) > 0)
					rot += string_char_at(ch, 1)
			}
			posch[j] = npos
			rotorder[j] = rot
			chan_total += cnt
			i += 2 + cnt
		}
		else if (t = "{")
		{
			// The brace stack: the joint it opens, or -1 for End Sites
			stack[stackd] = j
			stackd++
			i++
		}
		else if (t = "}")
		{
			if (stackd > 0)
				stackd--
			i++
		}
		else if (t = "MOTION")
		{
			// The MOTION header consumes exactly two numbers
			i++
			if (i < tokn && toks[i] = "Frames:")
			{
				frames_hdr = real(toks[i + 1])
				i += 2
			}
			if (i + 1 < tokn && toks[i] = "Frame" && toks[i + 1] = "Time:")
			{
				ftime = real(toks[i + 2])
				i += 3
			}
			in_motion = true
		}
		else
		{
			i++
		}
	}
	
	// The frame count is limited by the data actually present
	if (chan_total <= 0)
		return -1
	frames = min(frames_hdr, floor(motionn / chan_total))
	
	map = ds_map_create()
	ds_map_add(map, "name", names)
	ds_map_add(map, "parent", parents)
	ds_map_add(map, "offx", offx)
	ds_map_add(map, "offy", offy)
	ds_map_add(map, "offz", offz)
	ds_map_add(map, "posch", posch)
	ds_map_add(map, "rotorder", rotorder)
	ds_map_add(map, "chanstart", chanstart)
	ds_map_add(map, "frames", frames)
	ds_map_add(map, "ftime", ftime)
	ds_map_add(map, "motion", motion)
	ds_map_add(map, "totalch", chan_total)
	ds_map_add(map, "joints", jointsn)
	
	return map
}

/// mocap_is_number(token)
/// @arg token
/// @desc Whether a token is a plain number (used to gate the MOTION
/// block against trailing junk).

function mocap_is_number(tok)
{
	var l, i, ch, digit, dot, expn;
	
	l = string_length(tok)
	if (l = 0)
		return false
	
	digit = false
	dot = false
	expn = false
	for (i = 1; i <= l; i++)
	{
		ch = string_char_at(tok, i)
		if (ch = "-" || ch = "+")
		{
			if (i != 1 && string_char_at(tok, i - 1) != "e" && string_char_at(tok, i - 1) != "E")
				return false
		}
		else if (ch = ".")
		{
			if (dot || expn)
				return false
			dot = true
		}
		else if (ch = "e" || ch = "E")
		{
			if (expn || !digit)
				return false
			expn = true
		}
		else if (string_digits(ch) != "")
		{
			digit = true
		}
		else
		{
			return false
		}
	}
	return digit
}
