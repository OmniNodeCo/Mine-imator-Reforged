// mocap_video_test.cpp - standalone harness for MocapVideoCore.
//
// Compiles the conversion core alone (no app types, no Qt): decodes a
// video, tracks the pose, builds the skeleton and writes a BVH file
// that Tools/mocap_reference.py (the import mirror) can validate. This
// is the native in-app pipeline's proof of correctness.
//
// Build (Linux, sandbox; the TFLite build is Tools/build_tflite.sh):
//   g++ -std=c++17 -O2 Tools/mocap_video_test.cpp CppProject/Gml/MocapVideoCore.cpp \
//       -I CppProject -I /tmp/tensorflow-2.19.0 -I /tmp/ffmpeg-5.0 \
//       <tflite libs> <CppProject/External/Linux ffmpeg libs> -lpthread -ldl \
//       -o /tmp/mocap_video_test

#include "../CppProject/Gml/MocapVideoCore.h"

#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>

using namespace CppProject;
using CppProject::MocapVideo::Skeleton;

static const char* JOINT_NAMES[MocapVideo::Skeleton::JOINTS] = {
	"Hips", "Spine", "Spine1", "Spine2", "Neck", "Head",
	"LeftShoulder", "LeftArm", "LeftForeArm", "LeftHand",
	"RightShoulder", "RightArm", "RightForeArm", "RightHand",
	"LeftUpLeg", "LeftLeg", "LeftFoot", "LeftToeBase",
	"RightUpLeg", "RightLeg", "RightFoot", "RightToeBase",
};

// End sites under (name, offset) - same as the Python tool's writer
static const struct { const char* joint; float off[3]; } END_SITES[] = {
	{"Head", {0.0f, 11.0f, 0.0f}},
	{"LeftHand", {0.0f, 0.0f, 8.0f}},
	{"RightHand", {0.0f, 0.0f, 8.0f}},
	{"LeftToeBase", {0.0f, -1.0f, 8.0f}},
	{"RightToeBase", {0.0f, -1.0f, 8.0f}},
};

static void WriteBVH(const Skeleton& sk, const char* path)
{
	FILE* f = std::fopen(path, "w");
	if (!f)
	{
		std::printf("cannot write %s\n", path);
		return;
	}

	int rootIdx = 0;
	for (int k = 0; k < Skeleton::JOINTS; k++)
		if (sk.parent[k] < 0)
			rootIdx = k;
	std::fprintf(f, "HIERARCHY\nROOT Hips\n{\n\tOFFSET 0.0 0.0 0.0\n");
	std::fprintf(f, "\tCHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation\n");

	// Recursive emit: each joint's OFFSET is its scaled rest position
	// relative to its parent's (rest frames are world-aligned, so the
	// parent-local offset equals the world-space difference)
	struct Walker
	{
		const Skeleton& sk;
		FILE* f;
		void emit(int j, int depth)
		{
			char pad[64];
			for (int i = 0; i < depth + 1; i++)
				pad[i] = '\t';
			pad[depth + 1] = 0;

			float ox = (sk.rest[j][0] - sk.rest[sk.parent[j]][0]) * sk.scale;
			float oy = (sk.rest[j][1] - sk.rest[sk.parent[j]][1]) * sk.scale;
			float oz = (sk.rest[j][2] - sk.rest[sk.parent[j]][2]) * sk.scale;
			std::fprintf(f, "%sJOINT %s\n%s{\n", pad, JOINT_NAMES[j], pad);
			std::fprintf(f, "%s\tOFFSET %.2f %.2f %.2f\n", pad, ox, oy, oz);
			std::fprintf(f, "%s\tCHANNELS 3 Zrotation Xrotation Yrotation\n", pad);

			int kids[8], nk = 0;
			for (int k = 0; k < Skeleton::JOINTS; k++)
				if (sk.parent[k] == j)
					kids[nk++] = k;
			for (int k = 0; k < nk; k++)
				emit(kids[k], depth + 1);

			for (auto& e : END_SITES)
			{
				if (std::strcmp(e.joint, JOINT_NAMES[j]) != 0)
					continue;
				std::fprintf(f, "%s\tEnd Site\n%s\t{\n", pad, pad);
				std::fprintf(f, "%s\t\tOFFSET %.2f %.2f %.2f\n", pad,
				             e.off[0] * sk.scale, e.off[1] * sk.scale, e.off[2] * sk.scale);
				std::fprintf(f, "%s\t}\n", pad);
			}
			std::fprintf(f, "%s}\n", pad);
		}
	};

	{
		Walker w{sk, f};
		for (int k = 0; k < Skeleton::JOINTS; k++)
			if (sk.parent[k] == rootIdx)
				w.emit(k, 1);
	}
	std::fprintf(f, "}\nMOTION\nFrames: %d\nFrame Time: %.6f\n", sk.frames, 1.0 / 10.0);

	// Root motion: the observed hip center (in-place motion for real
	// video; the root rotation is part of the 6-channel root line)
	for (int fr = 0; fr < sk.frames; fr++)
	{
		const float* rootRot = &sk.rotations[((size_t)fr * Skeleton::JOINTS + rootIdx) * 3];
		std::fprintf(f, "%.2f %.2f %.2f %.3f %.3f %.3f",
		             sk.rootPos[(size_t)fr * 3 + 0],
		             sk.rootPos[(size_t)fr * 3 + 1],
		             sk.rootPos[(size_t)fr * 3 + 2],
		             rootRot[0], rootRot[1], rootRot[2]);
		for (int j = 0; j < Skeleton::JOINTS; j++)
		{
			if (j == rootIdx)
				continue;  // root rotation is part of the 6-channel root line
			const float* r = &sk.rotations[((size_t)fr * Skeleton::JOINTS + j) * 3];
			std::fprintf(f, " %.3f %.3f %.3f", r[0], r[1], r[2]);
		}
		std::fprintf(f, "\n");
	}
	std::fclose(f);
}

int main(int argc, char** argv)
{
	if (argc < 3)
	{
		std::printf("usage: %s <video> <out.bvh> [startSec stopSec every]\n", argv[0]);
		return 2;
	}

	MocapVideo::Settings st;
	if (argc >= 5)
	{
		st.startSec = std::atof(argv[3]);
		st.stopSec = std::atof(argv[4]);
	}
	if (argc >= 6)
		st.every = std::atoi(argv[5]);

	const char* model = "GmProject/datafiles/Data/Models/pose_landmark_full.tflite";
	if (const char* mp = std::getenv("MOCAP_MODEL"))
		model = mp;
	const char* detModel = "GmProject/datafiles/Data/Models/pose_detection.tflite";
	if (const char* dp = std::getenv("MOCAP_DETMODEL"))
		detModel = dp;

	MocapVideo::Result res;
	std::printf("converting %s ...\n", argv[1]);
	if (!MocapVideo::Run(argv[1], model, detModel, st, res))
	{
		std::printf("FAILED: %s\n", res.error.c_str());
		return 1;
	}
	std::printf("tracked %d frames @ %.2f fps (%dx%d), smoothing %.2f\n",
	            res.frames, res.fps, res.width, res.height, st.smoothing);

	if (const char* dump = std::getenv("MOCAP_DUMP"))
	{
		FILE* df = std::fopen(dump, "w");
		for (int fr = 0; fr < res.frames; fr++)
			for (int i = 0; i < 33; i++)
			{
				const MocapVideo::PoseFrame& pf = res.poses[(size_t)fr];
				std::fprintf(df, "%d %d %.4f %.4f %.4f %.4f\n", fr, i,
				             pf.pts[i][0], pf.pts[i][1], pf.pts[i][2], pf.visibility[i]);
			}
		std::fclose(df);
		std::printf("dumped landmarks to %s\n", dump);
	}

	MocapVideo::Skeleton sk;
	if (!MocapVideo::BuildSkeleton(res, sk))
	{
		std::printf("FAILED: cannot build skeleton\n");
		return 1;
	}
	WriteBVH(sk, argv[2]);
	std::printf("wrote %s: %d frames, scale %.3f\n", argv[2], sk.frames, sk.scale);
	return 0;
}
