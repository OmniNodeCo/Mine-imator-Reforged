// MocapVideoCore - video-to-motion-capture conversion core.
//
// Pure C++ (no app types): decodes a video with FFmpeg, tracks the
// person with the bundled MediaPipe Pose models via TensorFlow Lite,
// and turns the per-frame 3D landmarks into the same BVH-style
// skeleton data mocap_read_bvh produces from a file. The GML bridge
// (MocapVideo.cpp) wraps this into a ds_map for the existing motion
// capture import pipeline, so the import keeps every feature (joint
// mapping, baking, undo) untouched.
//
// Pose tracking follows the model's native conventions (as documented
// in MediaPipe's pose_landmark_by_roi_cpu.pbtxt): the input is a
// 256x256x3 float tensor in [0, 1], letterboxed (aspect preserved)
// into a square region of interest; the outputs include 39 image
// landmarks (x, y in tensor pixels, z, visibility/presence logits)
// and 39 hip-centered world landmarks in meters (Identity_4, 39x3).
// An optional MediaPipe pose-detection model acquires the person in
// full frames (224x224 tensor in [-1, 1], SSD decode per
// pose_detection_cpu.pbtxt).
//
// The bundled models and TensorFlow Lite are Apache-2.0
// (Data/Models/LICENSE.txt).

#pragma once

#include <functional>
#include <string>
#include <vector>

namespace CppProject
{
	namespace MocapVideo
	{
		// One tracked frame: the 33 core pose landmarks, in BVH world
		// coordinates (centimeters, Y up, +Z forward, +X = the person's
		// LEFT side - the same mapping Tools/video_to_bvh.py uses) plus
		// the per-landmark visibility.
		struct PoseFrame
		{
			float pts[33][3] = {};
			float visibility[33] = {};
		};

		struct Result
		{
			bool ok = false;
			std::string error;
			double fps = 0.0;   // effective output fps (video fps / every)
			int every = 1;      // frame stride that was used
			int width = 0, height = 0;
			int frames = 0;     // number of PoseFrames in poses
			std::vector<PoseFrame> poses;
		};

		// Conversion settings.
		struct Settings
		{
			double startSec = 0.0;
			double stopSec = 0.0;   // 0 = to the end
			int every = 1;          // use every Nth video frame
			int threads = 4;        // inference threads
			float smoothing = 0.35f;// EMA strength (0 = raw, 0.5 = strong)
			float minVisibility = 0.35f;
		};

		// Run the conversion. `progress(done, total)` is called after each
		// processed frame; returning false aborts. Returns false and fills
		// result.error on failure.
		bool Run(const std::string& videoPath, const std::string& modelPath,
		         const std::string& detectorModelPath, const Settings& settings,
		         Result& result,
		         const std::function<bool(int, int)>& progress = nullptr);

		// -----------------------------------------------------------------
		// Skeleton construction (identical math to Tools/video_to_bvh.py,
		// which is validated end-to-end against the real import pipeline)
		// -----------------------------------------------------------------

		// The Mixamo-convention skeleton the converter emits: names,
		// parents and the per-frame local ZXY rotations (degrees) plus
		// the scaled rest offsets. Roots carry the observed hip center.
		struct Skeleton
		{
			static const int JOINTS = 22;

			const char* names[JOINTS] = {
				"Hips", "Spine", "Spine1", "Spine2", "Neck", "Head",
				"LeftShoulder", "LeftArm", "LeftForeArm", "LeftHand",
				"RightShoulder", "RightArm", "RightForeArm", "RightHand",
				"LeftUpLeg", "LeftLeg", "LeftFoot", "LeftToeBase",
				"RightUpLeg", "RightLeg", "RightFoot", "RightToeBase",
			};
			// parent index (-1 for the root)
			int parent[JOINTS] = {
				-1, 0, 1, 2, 3, 4,
				3, 6, 7, 8,
				3, 10, 11, 12,
				0, 14, 15, 16,
				0, 18, 19, 20,
			};
			// rest positions (cm, Y up, +Z forward, +X = person's left)
			const float rest[JOINTS][3] = {
				{ 0.0f,  0.0f,  0.0f}, { 0.0f,  9.0f,  0.0f},
				{ 0.0f, 19.0f,  0.0f}, { 0.0f, 30.0f,  0.0f},
				{ 0.0f, 36.0f,  0.0f}, { 0.0f, 43.0f,  0.0f},
				{ 2.0f, 34.0f,  0.0f}, {17.0f, 34.0f,  0.0f},
				{45.0f, 34.0f,  0.0f}, {73.0f, 34.0f,  0.0f},
				{-2.0f, 34.0f,  0.0f}, {-17.0f, 34.0f,  0.0f},
				{-45.0f, 34.0f, 0.0f}, {-73.0f, 34.0f, 0.0f},
				{ 9.0f, -1.0f,  0.0f}, { 9.0f, -43.0f, 0.0f},
				{ 9.0f, -85.0f,  0.0f}, { 9.0f, -92.0f, 15.0f},
				{-9.0f, -1.0f,  0.0f}, {-9.0f, -43.0f, 0.0f},
				{-9.0f, -85.0f, 0.0f}, {-9.0f, -92.0f, 15.0f},
			};

			// per-frame data: root position (cm) + JOINTS * (z, x, y)
			std::vector<float> rootPos;      // frames * 3
			std::vector<float> rotations;    // frames * JOINTS * 3
			float scale = 1.0f;              // uniform scale applied to rest
			int frames = 0;
		};

		// Build the skeleton from tracked poses. Returns false when the
		// poses are unusable (all empty).
		bool BuildSkeleton(const Result& result, Skeleton& skel);
	}
}
