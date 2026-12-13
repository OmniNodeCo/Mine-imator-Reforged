// MocapVideo - GML bridge for the in-app video-to-motion-capture
// conversion.
//
// mocap_video_convert() runs the tracking core (MocapVideoCore) and
// returns the result as a ds_map with exactly the shape
// mocap_read_bvh() produces from a BVH file, so action_toolbar_import_
// mocap can bake video imports with the same code path (joint mapping,
// baking, undo, multi-rig) as file imports.

#include "Generated/Scripts.hpp"

#include "Gml/MocapVideoCore.h"
#include "Asset/DataStructure.hpp"

#include <algorithm>
#include <cmath>

#ifdef TFLITE_AVAILABLE

namespace CppProject
{
	IntType mocap_video_convert(StringType file, StringType landmarkModel,
	                            StringType detectorModel, RealType startSec,
	                            RealType stopSec, RealType every,
	                            RealType smoothing, RealType minVis,
	                            RealType threads)
	{
		MocapVideo::Settings st;
		st.startSec = startSec;
		st.stopSec = stopSec;
		st.every = std::max(1, (int)every);
		st.threads = std::max(1, (int)threads);
		st.smoothing = (float)smoothing;
		st.minVisibility = (float)minVis;

		// Blocking conversion (same as world generation)
		MocapVideo::Result res;
		if (!MocapVideo::Run(file.ToStdString(), landmarkModel.ToStdString(),
		                     detectorModel.ToStdString(), st, res))
			return -1;

		MocapVideo::Skeleton sk;
		if (!MocapVideo::BuildSkeleton(res, sk))
			return -1;

		// The joint table exactly as mocap_read_bvh parses the BVH this
		// converter's Python reference writes: the 22 joints in enum
		// order with the five end sites interleaved right after their
		// owner joint. End sites are zero-channel joints named
		// "EndSite<index>" (they carry the hand/foot/toe offsets the
		// importer uses for the limb-fold and foot-sign logic).
		struct EndSite
		{
			int owner;
			float off[3];
		};
		static const EndSite ends[] = {
			{5, {0.0f, 11.0f, 0.0f}},    // Head
			{9, {0.0f, 0.0f, 8.0f}},     // LeftHand
			{13, {0.0f, 0.0f, 8.0f}},    // RightHand
			{17, {0.0f, -1.0f, 8.0f}},   // LeftToeBase
			{21, {0.0f, -1.0f, 8.0f}},   // RightToeBase
		};

		const int J = MocapVideo::Skeleton::JOINTS;
		int fileIdx[J];
		ArrType names, parents, offx, offy, offz, posch, rotorder, chanstart;
		IntType chanTotal = 0;

		// First pass: joints (end sites follow their owner)
		for (int j = 0; j < J; j++)
		{
			fileIdx[j] = names.Size();
			names.Append(VarType(sk.names[j]));
			parents.Append(VarType(j == 0 ? -1 : fileIdx[sk.parent[j]]));

			float ox = 0.0f, oy = 0.0f, oz = 0.0f;
			if (j != 0)
			{
				ox = (sk.rest[j][0] - sk.rest[sk.parent[j]][0]) * sk.scale;
				oy = (sk.rest[j][1] - sk.rest[sk.parent[j]][1]) * sk.scale;
				oz = (sk.rest[j][2] - sk.rest[sk.parent[j]][2]) * sk.scale;
			}
			offx.Append(VarType(ox));
			offy.Append(VarType(oy));
			offz.Append(VarType(oz));

			posch.Append(VarType(j == 0 ? 3 : 0));
			rotorder.Append(VarType("ZXY"));
			chanstart.Append(VarType(chanTotal));
			chanTotal += (j == 0) ? 6 : 3;

			// End site of this joint (at most one)
			for (const EndSite& e : ends)
			{
				if (e.owner != j)
					continue;
				names.Append(VarType(("EndSite" + std::to_string(names.Size())).c_str()));
				parents.Append(VarType(fileIdx[j]));
				offx.Append(VarType(e.off[0] * sk.scale));
				offy.Append(VarType(e.off[1] * sk.scale));
				offz.Append(VarType(e.off[2] * sk.scale));
				posch.Append(VarType(0));
				rotorder.Append(VarType(""));
				chanstart.Append(VarType(chanTotal));
			}
		}

		// Motion: per frame the 6 root channels then the 21 child
		// joints' ZXY triples, in file order (end sites contribute
		// nothing; writes past the end grow the array)
		ArrType motion;
		int stride = 6 + (J - 1) * 3;
		for (int f = 0; f < sk.frames; f++)
		{
			motion[(IntType)(f * stride) + 0] = sk.rootPos[(size_t)f * 3 + 0];
			motion[(IntType)(f * stride) + 1] = sk.rootPos[(size_t)f * 3 + 1];
			motion[(IntType)(f * stride) + 2] = sk.rootPos[(size_t)f * 3 + 2];
			const float* rootRot = &sk.rotations[((size_t)f * J + 0) * 3];
			motion[(IntType)(f * stride) + 3] = rootRot[0];
			motion[(IntType)(f * stride) + 4] = rootRot[1];
			motion[(IntType)(f * stride) + 5] = rootRot[2];
			for (int j = 1; j < J; j++)
			{
				const float* r = &sk.rotations[((size_t)f * J + j) * 3];
				motion[(IntType)(f * stride) + 6 + (j - 1) * 3 + 0] = r[0];
				motion[(IntType)(f * stride) + 6 + (j - 1) * 3 + 1] = r[1];
				motion[(IntType)(f * stride) + 6 + (j - 1) * 3 + 2] = r[2];
			}
		}

		Map* map = new Map();
		map->Set("name", {names, 0});
		map->Set("parent", {parents, 0});
		map->Set("offx", {offx, 0});
		map->Set("offy", {offy, 0});
		map->Set("offz", {offz, 0});
		map->Set("posch", {posch, 0});
		map->Set("rotorder", {rotorder, 0});
		map->Set("chanstart", {chanstart, 0});
		map->Set("frames", {VarType((double)sk.frames), 0});
		map->Set("ftime", {VarType(res.fps > 0.0 ? 1.0 / res.fps : 0.0), 0});
		map->Set("motion", {motion, 0});
		map->Set("totalch", {VarType((double)chanTotal), 0});
		map->Set("joints", {VarType((double)names.Size()), 0});
		return map->id;
	}
}

#else // !TFLITE_AVAILABLE

namespace CppProject
{
	// Built without TensorFlow Lite: fail the call so the GML layer
	// shows the regular import-failed toast
	IntType mocap_video_convert(StringType, StringType, StringType, RealType,
	                            RealType, RealType, RealType, RealType,
	                            RealType)
	{
		return -1;
	}
}

#endif
